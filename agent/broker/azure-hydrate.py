#!/usr/bin/env python3
"""Root-only Azure credential hydration; runtime file removed on any failure.

Uses the host's existing admin assume-role grant, intersected with an inline
policy for exactly this SSM parameter and SSM-mediated decrypt. Never writes
AWS credentials or Azure secrets into persistent files, logs or argv.
"""
import datetime
import grp
import json
import os
import re
import stat
import subprocess
import sys
import urllib.parse
import urllib.request
import uuid

CONFIG = "/etc/azure-operator/profile.json"
IDENTITY_FIELDS = ("applicationObjectId", "clientId", "principalId", "tenantId", "subscriptionId")


def read_config(path):
    """Read a protected metadata-only profile; values never include credentials."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "r") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise RuntimeError("operator config must be a root-owned regular file without group or world write access")
        value = json.load(source)
    fields = {"version", *IDENTITY_FIELDS, "awsAccountId", "awsRegion", "awsAdminRoleArn", "parameterName"}
    if not isinstance(value, dict) or set(value) != fields or type(value.get("version")) is not int or value["version"] != 1:
        raise RuntimeError("invalid operator config fields")
    for key in IDENTITY_FIELDS:
        if not isinstance(value[key], str) or str(uuid.UUID(value[key])) != value[key]:
            raise RuntimeError("operator identity must be a canonical UUID")
    account = value["awsAccountId"]
    region = value["awsRegion"]
    role = value["awsAdminRoleArn"]
    parameter = value["parameterName"]
    if not isinstance(account, str) or not re.fullmatch(r"[0-9]{12}", account):
        raise RuntimeError("invalid AWS account")
    if not isinstance(region, str) or not re.fullmatch(r"(?:af|ap|ca|eu|il|me|mx|sa|us)-[a-z]+-[1-9][0-9]?", region):
        raise RuntimeError("invalid AWS region")
    if not isinstance(role, str) or not re.fullmatch(r"arn:aws:iam::" + account + r":role/(?:[A-Za-z0-9_+=,.@-]+/)*[A-Za-z0-9_+=,.@-]{1,64}", role) or len(role) > 650:
        raise RuntimeError("admin role ARN must match the configured account")
    if not isinstance(parameter, str) or not re.fullmatch(r"(?:/[A-Za-z0-9_.-]+)+", parameter) or len(parameter) > 1000 or parameter.lower().startswith(("/aws/", "/ssm/")):
        raise RuntimeError("invalid SSM parameter name")
    return value


DESTINATION = "/run/agent-host/azure-agentrelay-broker.json"
STATUS = "/run/agent-host/azure-agentrelay-status.json"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def health(value):
    opener = urllib.request.build_opener(NoRedirect)
    data = urllib.parse.urlencode({"client_id": value["clientId"], "client_secret": value["clientSecret"], "grant_type": "client_credentials", "scope": "https://management.azure.com/.default"}).encode()
    with opener.open(urllib.request.Request(f'https://login.microsoftonline.com/{value["tenantId"]}/oauth2/v2.0/token', data=data), timeout=15) as response:
        token = json.load(response)["access_token"]
    if not isinstance(token, str) or not 20 <= len(token) <= 32768:
        raise RuntimeError("invalid OAuth response")
    with opener.open(urllib.request.Request(f'https://management.azure.com/subscriptions/{value["subscriptionId"]}?api-version=2022-12-01', headers={"Authorization": "Bearer " + token}), timeout=15) as response:
        subscription = json.load(response)
    if subscription.get("subscriptionId") != value["subscriptionId"] or subscription.get("state") != "Enabled":
        raise RuntimeError("wrong subscription")
    return {"ready": True, "tenantId": value["tenantId"], "clientId": value["clientId"], "principalId": value["principalId"], "subscriptionId": value["subscriptionId"], "expiresAt": value["expiresAt"], "subscriptionState": "Enabled", "checkedAt": datetime.datetime.now(datetime.timezone.utc).isoformat()}


def write_runtime(path, value, gid, mode):
    fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    try:
        os.fchown(fd, 0, gid)
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w") as output:
            json.dump(value, output)
        os.replace(path + ".new", path)
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        raise


def run(args, env):
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise RuntimeError("cloud read failed")
    return json.loads(result.stdout)


def main():
    if os.geteuid() != 0:
        print("azure-hydrate: root is required", file=sys.stderr)
        return 1
    try:
        # Revoke the previous proof before any cloud call. A forced process
        # termination cannot leave an old ready status or parent credential.
        for path in (STATUS, STATUS + ".new", DESTINATION, DESTINATION + ".new"):
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
        config = read_config(CONFIG)
        region = config["awsRegion"]
        account = config["awsAccountId"]
        parameter_name = config["parameterName"]
        parameter_arn = f"arn:aws:ssm:{region}:{account}:parameter{parameter_name}"
        policy = {"Version": "2012-10-17", "Statement": [
            {"Effect": "Allow", "Action": "ssm:GetParameter", "Resource": parameter_arn},
            {"Effect": "Allow", "Action": "kms:Decrypt", "Resource": "*", "Condition": {"StringEquals": {"kms:ViaService": f"ssm.{region}.amazonaws.com", "kms:EncryptionContext:PARAMETER_ARN": parameter_arn}}},
        ]}
        # Root uses instance metadata only, never an interactive user's profile.
        env = {"PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"), "HOME": "/root", "AWS_REGION": region, "AWS_DEFAULT_REGION": region, "AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null", "AWS_PAGER": "", "AWS_MAX_ATTEMPTS": "2"}
        assumed = run(["aws", "sts", "assume-role", "--role-arn", config["awsAdminRoleArn"], "--role-session-name", "azure-broker-hydrate", "--duration-seconds", "900", "--policy", json.dumps(policy), "--output", "json"], env)["Credentials"]
        env.update({"AWS_ACCESS_KEY_ID": assumed["AccessKeyId"], "AWS_SECRET_ACCESS_KEY": assumed["SecretAccessKey"], "AWS_SESSION_TOKEN": assumed["SessionToken"]})
        parameter = run(["aws", "ssm", "get-parameter", "--region", region, "--name", parameter_name, "--with-decryption", "--output", "json"], env)["Parameter"]
        value = json.loads(parameter["Value"])
        expected = {key: config[key] for key in ("tenantId", "clientId", "principalId", "subscriptionId")}
        if any(value.get(key) != exact for key, exact in expected.items()) or not isinstance(value.get("clientSecret"), str) or not 8 <= len(value["clientSecret"]) <= 4096:
            raise RuntimeError("wrong credential identity")
        expiry = datetime.datetime.fromisoformat(value["expiresAt"].replace("Z", "+00:00"))
        if expiry <= datetime.datetime.now(datetime.timezone.utc):
            raise RuntimeError("expired credential")
        status = health(value)
        status["parameterVersion"] = parameter["Version"]
        gid = grp.getgrnam("credbroker").gr_gid
        parent = os.stat("/run/agent-host", follow_symlinks=False)
        if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != 0 or parent.st_mode & 0o022:
            raise RuntimeError("unsafe runtime directory")
        # Parent subscription Owner credential is root-only. The broker user
        # receives a non-secret health snapshot, never the parent secret.
        write_runtime(DESTINATION, value, 0, 0o600)
        write_runtime(STATUS, status, gid, 0o640)
        print(json.dumps({"hydrated": True, "parameterVersion": parameter["Version"], "expiresAt": value["expiresAt"]}))
        return 0
    except Exception:
        for path in (DESTINATION, DESTINATION + ".new", STATUS, STATUS + ".new"):
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
        print("azure-hydrate: unavailable; runtime credential removed; no secret printed", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
