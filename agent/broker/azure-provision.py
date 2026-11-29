#!/usr/bin/env python3
"""Append a one-year Azure credential and save it directly to SSM SecureString.

No secret is printed or placed in argv. A failed save removes the new Azure
credential. Existing credentials and the other Azure operator profile stay intact.
"""
import argparse
import datetime
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import tempfile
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


def run(args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=60)
    if result.returncode:
        raise RuntimeError("cloud command failed; no credential printed")
    return json.loads(result.stdout) if result.stdout.strip() else None


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["plan", "apply"])
    parser.add_argument("--aws-profile")
    parser.add_argument("--config", default=CONFIG)
    args = parser.parse_args()
    key_id = None
    saved = False
    config = None
    try:
        config = read_config(args.config)
        profile = ["--profile", args.aws_profile] if args.aws_profile else []
        if args.mode == "plan":
            print(json.dumps({"action": "append one-year client secret; verify Azure login; save SecureString", "clientId": config["clientId"], "subscriptionId": config["subscriptionId"], "parameter": config["parameterName"], "awsAccount": config["awsAccountId"], "region": config["awsRegion"]}))
            return 0
        aws_identity = run(["aws", "sts", "get-caller-identity", *profile, "--output", "json"])
        if aws_identity.get("Account") != config["awsAccountId"]:
            raise RuntimeError("wrong AWS destination account")
        azure_account = run(["az", "account", "show", "--only-show-errors", "-o", "json"])
        if azure_account.get("id") != config["subscriptionId"] or azure_account.get("tenantId") != config["tenantId"]:
            raise RuntimeError("wrong Azure source account")
        app = run(["az", "ad", "app", "show", "--id", config["applicationObjectId"], "--only-show-errors", "-o", "json"])
        principal = run(["az", "ad", "sp", "show", "--id", config["principalId"], "--only-show-errors", "-o", "json"])
        if app.get("id") != config["applicationObjectId"] or app.get("appId") != config["clientId"] or principal.get("id") != config["principalId"] or principal.get("appId") != config["clientId"]:
            raise RuntimeError("Azure application and principal do not match the configured client")
        # Refuse replacement. Rotation is a separate explicit operation.
        existing = subprocess.run(["aws", "ssm", "describe-parameters", *profile, "--region", config["awsRegion"], "--parameter-filters", f'Key=Name,Option=Equals,Values={config["parameterName"]}', "--output", "json"], capture_output=True, text=True, timeout=30)
        if existing.returncode or json.loads(existing.stdout).get("Parameters"):
            raise RuntimeError("destination exists or could not be checked")
        expiry = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=365)).replace(microsecond=0).isoformat().replace("+00:00", "Z")
        body = {"passwordCredential": {"displayName": "agentrelay-broker-" + secrets.token_hex(6), "endDateTime": expiry}}
        created = run(["az", "rest", "--method", "POST", "--url", f'https://graph.microsoft.com/v1.0/applications/{config["applicationObjectId"]}/addPassword', "--body", json.dumps(body), "--only-show-errors", "-o", "json"])
        key_id = created["keyId"]
        credential = {key: config[key] for key in ("tenantId", "clientId", "principalId", "subscriptionId")} | {"clientSecret": created["secretText"], "expiresAt": created["endDateTime"], "credentialKeyId": key_id}
        opener = urllib.request.build_opener(NoRedirect)
        auth_body = urllib.parse.urlencode({"client_id": config["clientId"], "client_secret": credential["clientSecret"], "grant_type": "client_credentials", "scope": "https://management.azure.com/.default"}).encode()
        with opener.open(urllib.request.Request(f'https://login.microsoftonline.com/{config["tenantId"]}/oauth2/v2.0/token', data=auth_body), timeout=30) as response:
            token = json.load(response)["access_token"]
        with opener.open(urllib.request.Request(f'https://management.azure.com/subscriptions/{config["subscriptionId"]}?api-version=2022-12-01', headers={"Authorization": "Bearer " + token}), timeout=30) as response:
            verified = json.load(response)
        if verified.get("subscriptionId") != config["subscriptionId"] or verified.get("state") != "Enabled":
            raise RuntimeError("Azure login verification failed")
        with tempfile.TemporaryDirectory(prefix="azure-broker-save-") as directory:
            path = os.path.join(directory, "input.json")
            parameter = {"Name": config["parameterName"], "Type": "SecureString", "Value": json.dumps(credential), "Description": "Additional Azure operator identity; existing Azure profile is separate"}
            with open(path, "x", opener=lambda path, flags: os.open(path, flags, 0o600)) as output:
                json.dump(parameter, output)
            saved_result = run(["aws", "ssm", "put-parameter", *profile, "--region", config["awsRegion"], "--cli-input-json", "file://" + path, "--output", "json"])
        saved = True
        print(json.dumps({"saved": True, "azureLoginVerified": True, "clientId": config["clientId"], "subscriptionId": config["subscriptionId"], "parameter": config["parameterName"], "version": saved_result["Version"], "expiresAt": credential["expiresAt"], "credentialKeyId": key_id}))
        return 0
    except Exception:
        removed = False
        if key_id and not saved and config:
            try:
                run(["az", "rest", "--method", "POST", "--url", f'https://graph.microsoft.com/v1.0/applications/{config["applicationObjectId"]}/removePassword', "--body", json.dumps({"keyId": key_id}), "--only-show-errors", "-o", "json"])
                removed = True
            except Exception:
                pass
        print(json.dumps({"saved": saved, "newCredentialRemoved": removed, "credentialKeyId": key_id, "error": "Provisioning failed; no credential printed. Check authentication, destination, and reported key id before retrying."}), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
