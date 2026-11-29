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
import subprocess
import sys
import urllib.parse
import urllib.request

PARAMETER = "/infra-ops/dev/azure-agentrelay-broker"
DESTINATION = "/run/agent-host/azure-agentrelay-broker.json"
STATUS = "/run/agent-host/azure-agentrelay-status.json"
REGION = "us-west-2"
ACCOUNT = "500268966557"
ROLE = "arn:aws:iam::500268966557:role/layered-agent-admin-infra-ops-dev"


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
        policy = {"Version": "2012-10-17", "Statement": [
            {"Effect": "Allow", "Action": "ssm:GetParameter", "Resource": f"arn:aws:ssm:{REGION}:{ACCOUNT}:parameter{PARAMETER}"},
            {"Effect": "Allow", "Action": "kms:Decrypt", "Resource": "*", "Condition": {"StringEquals": {"kms:ViaService": f"ssm.{REGION}.amazonaws.com", "kms:EncryptionContext:PARAMETER_ARN": f"arn:aws:ssm:{REGION}:{ACCOUNT}:parameter{PARAMETER}"}}},
        ]}
        # Root uses instance metadata only, never an interactive user's profile.
        env = {"PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"), "HOME": "/root", "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION, "AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null", "AWS_PAGER": "", "AWS_MAX_ATTEMPTS": "2"}
        assumed = run(["aws", "sts", "assume-role", "--role-arn", ROLE, "--role-session-name", "azure-broker-hydrate", "--duration-seconds", "900", "--policy", json.dumps(policy), "--output", "json"], env)["Credentials"]
        env.update({"AWS_ACCESS_KEY_ID": assumed["AccessKeyId"], "AWS_SECRET_ACCESS_KEY": assumed["SecretAccessKey"], "AWS_SESSION_TOKEN": assumed["SessionToken"]})
        parameter = run(["aws", "ssm", "get-parameter", "--region", REGION, "--name", PARAMETER, "--with-decryption", "--output", "json"], env)["Parameter"]
        value = json.loads(parameter["Value"])
        expected = {"tenantId": "6969e79f-d754-45ac-b4e4-ae5366b16ccb", "clientId": "a544ef3e-421e-4cd9-981a-448552cef01f", "principalId": "b9ccd17e-1c9c-47ae-9eeb-9ffab313376d", "subscriptionId": "a5f39ad9-0259-4d39-b758-d95fbbdd3939"}
        if any(value.get(key) != exact for key, exact in expected.items()) or not isinstance(value.get("clientSecret"), str) or not 8 <= len(value["clientSecret"]) <= 4096:
            raise RuntimeError("wrong credential identity")
        expiry = datetime.datetime.fromisoformat(value["expiresAt"].replace("Z", "+00:00"))
        if expiry <= datetime.datetime.now(datetime.timezone.utc):
            raise RuntimeError("expired credential")
        status = health(value)
        status["parameterVersion"] = parameter["Version"]
        gid = grp.getgrnam("credbroker").gr_gid
        parent = os.stat("/run/agent-host", follow_symlinks=False)
        if parent.st_uid != 0 or parent.st_mode & 0o022:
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
