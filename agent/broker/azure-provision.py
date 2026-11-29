#!/usr/bin/env python3
"""Append a one-year Azure credential and save it directly to SSM SecureString.

No secret is printed or placed in argv. A failed save removes the new Azure
credential. Existing credentials and the other Azure operator profile stay intact.
"""
import argparse
import datetime
import json
import os
import secrets
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

APP_OBJECT = "412cc934-bff5-4416-965a-68959b6c91ff"
CLIENT = "a544ef3e-421e-4cd9-981a-448552cef01f"
PRINCIPAL = "b9ccd17e-1c9c-47ae-9eeb-9ffab313376d"
TENANT = "6969e79f-d754-45ac-b4e4-ae5366b16ccb"
SUBSCRIPTION = "a5f39ad9-0259-4d39-b758-d95fbbdd3939"
PARAMETER = "/infra-ops/dev/azure-agentrelay-broker"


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
    parser.add_argument("--aws-profile", default="sessions-dev")
    args = parser.parse_args()
    if args.mode == "plan":
        print(json.dumps({"action": "append one-year client secret; verify Azure login; save SecureString", "clientId": CLIENT, "subscriptionId": SUBSCRIPTION, "parameter": PARAMETER, "awsAccount": "500268966557", "region": "us-west-2"}))
        return
    key_id = None
    saved = False
    try:
        aws_identity = run(["aws", "sts", "get-caller-identity", "--profile", args.aws_profile, "--output", "json"])
        if aws_identity.get("Account") != "500268966557":
            raise RuntimeError("wrong AWS destination account")
        azure_account = run(["az", "account", "show", "--only-show-errors", "-o", "json"])
        if azure_account.get("id") != SUBSCRIPTION or azure_account.get("tenantId") != TENANT:
            raise RuntimeError("wrong Azure source account")
        # Refuse replacement. Rotation is a separate explicit operation.
        existing = subprocess.run(["aws", "ssm", "describe-parameters", "--profile", args.aws_profile, "--region", "us-west-2", "--parameter-filters", f"Key=Name,Option=Equals,Values={PARAMETER}", "--output", "json"], capture_output=True, text=True, timeout=30)
        if existing.returncode or json.loads(existing.stdout).get("Parameters"):
            raise RuntimeError("destination exists or could not be checked")
        expiry = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=365)).replace(microsecond=0).isoformat().replace("+00:00", "Z")
        body = {"passwordCredential": {"displayName": "agentrelay-broker-" + secrets.token_hex(6), "endDateTime": expiry}}
        created = run(["az", "rest", "--method", "POST", "--url", f"https://graph.microsoft.com/v1.0/applications/{APP_OBJECT}/addPassword", "--body", json.dumps(body), "--only-show-errors", "-o", "json"])
        key_id = created["keyId"]
        credential = {"tenantId": TENANT, "clientId": CLIENT, "principalId": PRINCIPAL, "subscriptionId": SUBSCRIPTION, "clientSecret": created["secretText"], "expiresAt": created["endDateTime"], "credentialKeyId": key_id}
        opener = urllib.request.build_opener(NoRedirect)
        auth_body = urllib.parse.urlencode({"client_id": CLIENT, "client_secret": credential["clientSecret"], "grant_type": "client_credentials", "scope": "https://management.azure.com/.default"}).encode()
        with opener.open(urllib.request.Request(f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0/token", data=auth_body), timeout=30) as response:
            token = json.load(response)["access_token"]
        with opener.open(urllib.request.Request(f"https://management.azure.com/subscriptions/{SUBSCRIPTION}?api-version=2022-12-01", headers={"Authorization": "Bearer " + token}), timeout=30) as response:
            verified = json.load(response)
        if verified.get("subscriptionId") != SUBSCRIPTION:
            raise RuntimeError("Azure login verification failed")
        with tempfile.TemporaryDirectory(prefix="azure-broker-save-") as directory:
            path = os.path.join(directory, "input.json")
            parameter = {"Name": PARAMETER, "Type": "SecureString", "Value": json.dumps(credential), "Description": "Additional AgentRelay Azure broker identity; existing operator Azure profile is separate"}
            with open(path, "x", opener=lambda path, flags: os.open(path, flags, 0o600)) as output:
                json.dump(parameter, output)
            saved_result = run(["aws", "ssm", "put-parameter", "--profile", args.aws_profile, "--region", "us-west-2", "--cli-input-json", "file://" + path, "--output", "json"])
        saved = True
        print(json.dumps({"saved": True, "azureLoginVerified": True, "clientId": CLIENT, "subscriptionId": SUBSCRIPTION, "parameter": PARAMETER, "version": saved_result["Version"], "expiresAt": credential["expiresAt"], "credentialKeyId": key_id}))
    except Exception:
        removed = False
        if key_id and not saved:
            try:
                run(["az", "rest", "--method", "POST", "--url", f"https://graph.microsoft.com/v1.0/applications/{APP_OBJECT}/removePassword", "--body", json.dumps({"keyId": key_id}), "--only-show-errors", "-o", "json"])
                removed = True
            except Exception:
                pass
        print(json.dumps({"saved": saved, "newCredentialRemoved": removed, "credentialKeyId": key_id, "error": "Provisioning failed; no credential printed. Check authentication, destination, and reported key id before retrying."}), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
