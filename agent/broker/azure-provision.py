#!/usr/bin/env python3
"""Append a one-year Azure credential and save it directly to SSM SecureString.

No secret is printed or placed in argv. Ambiguous cloud outcomes are reconciled
before rollback; an unknown save outcome preserves the new Azure credential for
operator recovery. Existing credentials and the other operator profile stay intact.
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


def credential_id(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value
    except ValueError:
        return False


def rollback_passwords(config, display_name, known_key_id):
    """Recover lost addPassword responses using credential metadata only.

    The random display name belongs to this attempt. Never match a prefix,
    truncate a credential list, or touch unrelated application credentials.
    """
    matches = []
    metadata_verified = False
    try:
        entries = run(["az", "ad", "app", "credential", "list", "--id", config["applicationObjectId"], "--query", "[].{keyId:keyId,displayName:displayName}", "--only-show-errors", "-o", "json"])
        if not isinstance(entries, list):
            raise RuntimeError("invalid credential metadata")
        for entry in entries:
            if isinstance(entry, dict) and entry.get("displayName") == display_name:
                if not credential_id(entry.get("keyId")):
                    raise RuntimeError("invalid credential metadata")
                matches.append(entry["keyId"])
        metadata_verified = bool(matches)
    except Exception:
        pass
    # A valid addPassword response identifies its own newly created key even
    # if the metadata read is unavailable. Its removal does not establish that
    # an ambiguous/retried create left no other same-attempt keys behind.
    candidates = sorted(set(matches + ([known_key_id] if known_key_id else [])))
    removed = []
    for key_id in candidates:
        try:
            run(["az", "rest", "--method", "POST", "--url", f'https://graph.microsoft.com/v1.0/applications/{config["applicationObjectId"]}/removePassword', "--body", json.dumps({"keyId": key_id}), "--only-show-errors", "-o", "json"])
            removed.append(key_id)
        except Exception:
            pass
    complete = metadata_verified and removed == candidates
    return {"newCredentialRemoved": complete, "credentialKeyIds": candidates, "removedCredentialKeyIds": removed, "recoveryRequired": not complete}


def reconcile_parameter(config, profile, credential):
    """Inspect one exact SecureString privately; never log its value/errors.

    An absent parameter after a timeout is still ambiguous: the original put
    may remain in flight. An existing different value cannot be overwritten by
    our no-overwrite put, so only that observation proves rollback is safe.
    """
    try:
        response = subprocess.run(["aws", "ssm", "get-parameter", *profile, "--region", config["awsRegion"], "--name", config["parameterName"], "--with-decryption", "--output", "json"], capture_output=True, text=True, timeout=30)
        if response.returncode:
            return "unknown", None
        parameter = json.loads(response.stdout)["Parameter"]
        arn = f'arn:aws:ssm:{config["awsRegion"]}:{config["awsAccountId"]}:parameter{config["parameterName"]}'
        if parameter.get("Name") != config["parameterName"] or parameter.get("ARN") != arn or parameter.get("Type") != "SecureString" or type(parameter.get("Version")) is not int or parameter["Version"] < 1:
            return "unknown", None
        stored = json.loads(parameter["Value"])
        if stored == credential:
            return "confirmed-stored", parameter["Version"]
        # Do not remove a key an existing value already references while some
        # other identity/secret field is inconsistent. That needs an operator.
        if not isinstance(stored, dict) or stored.get("credentialKeyId") == credential["credentialKeyId"]:
            return "unknown", None
        return "different-credential", None
    except Exception:
        return "unknown", None


def success(config, credential, display_name, version, recovered):
    print(json.dumps({"saved": True, "azureLoginVerified": True, "clientId": config["clientId"], "subscriptionId": config["subscriptionId"], "parameter": config["parameterName"], "version": version, "expiresAt": credential["expiresAt"], "credentialKeyId": credential["credentialKeyId"], "credentialDisplayName": display_name, "recovered": recovered}))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["plan", "apply"])
    parser.add_argument("--aws-profile")
    parser.add_argument("--config", default=CONFIG)
    args = parser.parse_args()
    key_id = None
    saved = False
    config = None
    display_name = None
    create_attempted = False
    save_attempted = False
    credential = None
    parameter_state = "not-attempted"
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
        # Assign the receipt before POST: a timeout or lost/malformed response
        # must not leave an unidentifiable one-year application password.
        display_name = "agentrelay-broker-" + secrets.token_hex(16)
        body = {"passwordCredential": {"displayName": display_name, "endDateTime": expiry}}
        create_attempted = True
        created = run(["az", "rest", "--method", "POST", "--url", f'https://graph.microsoft.com/v1.0/applications/{config["applicationObjectId"]}/addPassword', "--body", json.dumps(body), "--only-show-errors", "-o", "json"])
        if not isinstance(created, dict) or not credential_id(created.get("keyId")):
            raise RuntimeError("invalid application credential response")
        key_id = created["keyId"]
        if not isinstance(created.get("secretText"), str) or not 8 <= len(created["secretText"]) <= 4096 or datetime.datetime.fromisoformat(created["endDateTime"].replace("Z", "+00:00")) != datetime.datetime.fromisoformat(expiry.replace("Z", "+00:00")):
            raise RuntimeError("invalid application credential response")
        credential = {key: config[key] for key in ("tenantId", "clientId", "principalId", "subscriptionId")} | {"clientSecret": created["secretText"], "expiresAt": expiry, "credentialKeyId": key_id}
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
            save_attempted = True
            saved_result = run(["aws", "ssm", "put-parameter", *profile, "--region", config["awsRegion"], "--cli-input-json", "file://" + path, "--output", "json"])
            if not isinstance(saved_result, dict) or type(saved_result.get("Version")) is not int or saved_result["Version"] < 1:
                raise RuntimeError("invalid save receipt")
        saved = True
        success(config, credential, display_name, saved_result["Version"], False)
        return 0
    except Exception:
        rollback = {"newCredentialRemoved": False, "credentialKeyIds": [key_id] if key_id else [], "removedCredentialKeyIds": [], "recoveryRequired": False}
        if save_attempted and not saved:
            parameter_state, version = reconcile_parameter(config, profile, credential)
            if parameter_state == "confirmed-stored":
                success(config, credential, display_name, version, True)
                return 0
            if parameter_state == "unknown":
                saved = None
                rollback["recoveryRequired"] = True
        if create_attempted and saved is False and config:
            rollback = rollback_passwords(config, display_name, key_id)
        print(json.dumps({"saved": saved, **rollback, "credentialKeyId": key_id, "credentialDisplayName": display_name, "parameterCommitState": parameter_state, "error": "Provisioning did not complete normally; no secret printed. If recoveryRequired is true, reconcile the configured parameter and exact credential display name/key IDs before retrying; do not overwrite or delete a potentially stored key."}), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
