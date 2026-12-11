#!/usr/bin/env python3
"""Render and prove operator profiles; never provision IAM or print credentials."""
import argparse
import configparser
from contextlib import contextmanager
import fcntl
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

BEGIN = "# BEGIN layered-infra-ops organization profiles"
END = "# END layered-infra-ops organization profiles"
HERE = Path(__file__).resolve().parent


def inventory(path):
    data = json.loads(path.read_text())
    source = data["source_admin_role_arn"]
    match = re.fullmatch(r"arn:aws:iam::([0-9]{12}):role/layered-agent-admin-infra-ops-([a-z0-9-]+)", source)
    if not match:
        raise ValueError("invalid_source_role")
    accounts, names, ids = data["accounts"], set(), set()
    for row in accounts:
        name, account = row["profile"], row["account_id"]
        if not re.fullmatch(r"[a-z][a-z0-9-]+", name) or name in ("default", "instance") or name in names:
            raise ValueError("invalid_or_duplicate_profile")
        if not re.fullmatch(r"[0-9]{12}", account) or account in ids:
            raise ValueError("invalid_or_duplicate_account")
        if not re.fullmatch(r"[a-z]{2}-[a-z]+-[0-9]+", row["region"]):
            raise ValueError("invalid_region")
        # pippen_lease: a Sandbox OU account. Pippen's sweeper deletes non-baseline
        # roles there and quarantines the account, so no permanent operator role or
        # profile is created; access goes through a Pippen lease (agent/broker/PIPPEN.md).
        if row["provision"] not in ("source", "existing", "new", "pippen_lease"):
            raise ValueError("invalid_provision_mode")
        if row["access_level"] not in ("administrator", "read_only"):
            raise ValueError("invalid_access_level")
        if (row["provision"] == "source") != (account == match[1]):
            raise ValueError("source_account_mismatch")
        names.add(name)
        ids.add(account)
    if sum(row["provision"] == "source" for row in accounts) != 1:
        raise ValueError("one_source_account_required")
    return data


def parse(text):
    parser = configparser.RawConfigParser(strict=True)
    parser.read_string(text)
    return parser


def outside_block(text):
    if BEGIN not in text and END not in text:
        return text
    if text.count(BEGIN) != 1 or text.count(END) != 1:
        raise ValueError("ambiguous_managed_block")
    before, rest = text.split(BEGIN, 1)
    if END not in rest:
        raise ValueError("invalid_managed_block")
    _, after = rest.split(END, 1)
    return before + after


def managed(data):
    return [row for row in data["accounts"] if row["provision"] != "pippen_lease"]


def render(data):
    lines = [BEGIN]
    for row in managed(data):
        lines += ["", "[profile " + row["profile"] + "]"]
        if row["provision"] == "source":
            lines += ["role_arn = " + data["source_admin_role_arn"], "credential_source = Ec2InstanceMetadata"]
        else:
            lines += ["role_arn = arn:aws:iam::" + row["account_id"] + ":role/layered-infra-ops", "source_profile = default"]
        lines += ["role_session_name = layered-infra-ops", "duration_seconds = 3600", "region = " + row["region"]]
    return "\n".join(lines + ["", END, ""])


def merge(data, current):
    unmanaged = outside_block(current)
    parser = parse(unmanaged)
    for row in managed(data):
        if parser.has_section("profile " + row["profile"]):
            raise ValueError("profile_collision:" + row["profile"])
    return unmanaged.rstrip() + "\n\n" + render(data)


def candidates(data, config, local):
    parser = parse(config)
    if parser.get("default", "role_arn", fallback=None) != data["source_admin_role_arn"]:
        raise ValueError("default_source_role_mismatch")
    if parser.get("default", "credential_source", fallback=None) != "Ec2InstanceMetadata":
        raise ValueError("default_metadata_source_required")
    local_unmanaged = outside_block(local)
    local_parser = parse(local_unmanaged)
    if any(local_parser.has_section(section) for section in ("default", "profile instance")):
        raise ValueError("setup_owned_section_in_local_fragment")
    # Lane setup regenerates defaults and appends only config.local. Persist
    # existing unrelated profiles and their sso-session/services dependencies.
    missing = configparser.RawConfigParser()
    for section in parse(outside_block(config)).sections():
        if section in ("default", "profile instance"):
            continue
        values = dict(parser[section])
        if local_parser.has_section(section):
            if dict(local_parser[section]) != values:
                raise ValueError("conflicting_unmanaged_section:" + section)
        else:
            missing[section] = values
    if missing.sections():
        appended = io.StringIO()
        missing.write(appended)
        local_unmanaged = local_unmanaged.rstrip() + "\n\n" + appended.getvalue()
    # Both files must preserve unrelated profiles, including the legacy numeric
    # profile. setup-lane.sh appends config.local after regenerating its defaults.
    return merge(data, config), merge(data, local_unmanaged)


def verify(data, config):
    with tempfile.TemporaryDirectory(prefix="infraops-profiles-") as directory:
        path = Path(directory) / "config"
        path.write_text(config)
        path.chmod(0o600)
        env = os.environ.copy()
        if env.get("AWS_EC2_METADATA_DISABLED", "").lower() == "true":
            raise ValueError("instance_metadata_disabled")
        # Existing instance metadata is the credential source. Never accept
        # ambient SSO/static credentials as proof of the operator's access.
        for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_SECURITY_TOKEN", "AWS_PROFILE", "AWS_DEFAULT_PROFILE", "AWS_ROLE_ARN", "AWS_WEB_IDENTITY_TOKEN_FILE", "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", "AWS_CONTAINER_CREDENTIALS_FULL_URI", "AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_STS", "AWS_EC2_METADATA_SERVICE_ENDPOINT", "AWS_EC2_METADATA_SERVICE_ENDPOINT_MODE", "AWS_EC2_METADATA_DISABLED"):
            env.pop(name, None)
        empty = Path(directory) / "credentials"
        empty.write_text("")
        empty.chmod(0o600)
        env.update(AWS_CONFIG_FILE=str(path), AWS_SHARED_CREDENTIALS_FILE=str(empty), AWS_PAGER="", AWS_IGNORE_CONFIGURED_ENDPOINT_URLS="true")
        checks = [("default", data["source_admin_role_arn"].split(":")[4], data["source_admin_role_arn"].split("/")[1])]
        checks += [(row["profile"], row["account_id"], data["source_admin_role_arn"].split("/")[1] if row["provision"] == "source" else "layered-infra-ops") for row in managed(data)]
        failed = False
        for name, account, role in checks:
            try:
                result = subprocess.run(["aws", "sts", "get-caller-identity", "--profile", name, "--output", "json", "--no-cli-pager"], env=env, capture_output=True, text=True, timeout=40)
                identity = json.loads(result.stdout) if result.returncode == 0 else {}
                ok = identity.get("Account") == account and bool(re.fullmatch(r"arn:aws:sts::" + account + r":assumed-role/" + re.escape(role) + r"/[^/]+", identity.get("Arn", "")))
            except (subprocess.TimeoutExpired, json.JSONDecodeError):
                ok = False
            print(json.dumps({"profile": name, "verified": ok}), flush=True)
            failed |= not ok
        if failed:
            raise ValueError("access_incomplete_no_install")


def atomic(path, content):
    if path.is_symlink():
        raise ValueError("symlink_config_refused")
    fd, temporary = tempfile.mkstemp(prefix=".operator-config-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


@contextmanager
def config_lock(directory):
    # setup-lane.sh takes the same lock before regenerating config. Hold it
    # across the reads, STS verification, backups and both replacements.
    fd = os.open(directory / ".operator-profiles.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def install_configs(originals, config, local, updated, updated_local, existed):
    for path, old in originals.items():
        if (path.read_text() if path.exists() else "") != old:
            raise ValueError("concurrent_config_edit")
        backup = path.with_name(path.name + ".before-org-access")
        if backup.exists() or backup.is_symlink():
            raise ValueError("existing_backup_requires_review")
    for path, old in originals.items():
        atomic(path.with_name(path.name + ".before-org-access"), old)
    try:
        atomic(local, updated_local)
        atomic(config, updated)
    except (OSError, ValueError):
        rollback_failed = False
        for path in originals:
            try:
                if existed[path]:
                    atomic(path, path.with_name(path.name + ".before-org-access").read_text())
                else:
                    path.unlink(missing_ok=True)
            except (OSError, ValueError):
                rollback_failed = True
        raise ValueError("install_failed_rollback_incomplete" if rollback_failed else "install_failed_restored_originals") from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("render", "verify", "install", "tfvars"))
    parser.add_argument("--manifest", type=Path, default=HERE / "environments.json")
    parser.add_argument("--aws-dir", type=Path, default=Path.home() / ".aws")
    parser.add_argument("--output-dir", type=Path)
    args = parser.parse_args()
    data = inventory(args.manifest)
    if args.action == "render":
        print(render(data), end="")
        return
    if args.action == "tfvars":
        if args.output_dir is None:
            raise ValueError("output_dir_required")
        args.output_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        for row in data["accounts"]:
            if row["provision"] == "new":
                atomic(args.output_dir / (row["profile"] + ".tfvars.json"), json.dumps(dict(target_account_id=row["account_id"], source_admin_role_arn=data["source_admin_role_arn"], region=row["region"], access_level=row["access_level"]), indent=2) + "\n")
        return
    config, local = args.aws_dir / "config", args.aws_dir / "config.local"
    with config_lock(args.aws_dir):
        if config.is_symlink() or local.is_symlink():
            raise ValueError("symlink_config_refused")
        existed = {config: config.exists(), local: local.exists()}
        originals = {config: config.read_text(), local: local.read_text() if local.exists() else ""}
        updated, updated_local = candidates(data, originals[config], originals[local])
        verify(data, updated)
        if args.action == "install":
            install_configs(originals, config, local, updated, updated_local, existed)
            print(json.dumps({"installed": True, "accounts_verified": len(managed(data)), "pippen_lease_accounts": len(data["accounts"]) - len(managed(data))}))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, configparser.Error) as error:
        # Controlled labels only; never dump AWS stderr or credentials.
        print(json.dumps({"installed": False, "error": str(error) if isinstance(error, ValueError) else type(error).__name__}))
        raise SystemExit(2)
