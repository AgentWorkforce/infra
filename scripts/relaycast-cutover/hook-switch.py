#!/usr/bin/env python3
"""Switch macOS or Linux Claude/Codex Relay hooks between prod and Alpha.

This edits production-facing hook configuration. Never run ``cut`` or
``rollback`` before the owner has approved the exact host and operation.
The preexisting stgmove-hooks backup supplies both hook variants; this tool
does not copy settings or credentials into another file.
"""

import argparse
import hashlib
import json
import re
import os
from pathlib import Path
import pwd
import shlex
import socket
import sys
import tempfile

PROD = "/Applications/Agent Relay.app/Contents/Helpers/Agent Relay Helper"
ALPHA = "/Applications/Agent Relay Alpha.app/Contents/Helpers/Agent Relay Alpha Helper"
HOOK_COMMANDS = {"claude-question-hook", "claude-session-hook", "claude-stop-hook", "codex-stop-hook"}
KINDS = {
    "claude": (".claude/settings.json", "claude-settings.json"),
    "codex": (".codex/hooks.json", "codex-hooks.json"),
}


def command_parts(entry):
    command = entry.get("command", "")
    if sys.platform.startswith("linux"):
        if not isinstance(command, str) or any(c in command for c in (";", "|", "&", ">", "<", "`", "\n", "\r", "$")):
            return None
        try:
            words = shlex.split(command)
        except ValueError:
            return None
        if len(words) < 2 or words[1] not in HOOK_COMMANDS:
            return None
        return words[0], words[1]
    if not command or command[0] not in ("'", '"'):
        return None
    closing = command.find(command[0], 1)
    if closing < 0 or (len(command) > closing + 1 and command[closing + 1] != " "):
        return None
    executable = command[1:closing]
    arguments = command[closing + 1:].strip().split()
    if not arguments or arguments[0] not in HOOK_COMMANDS:
        return None
    return executable, arguments[0]


def flavor(entry, home=None, linux_desktop=False):
    home = home or Path.home()
    parts = command_parts(entry)
    if parts is None:
        return None
    executable, _ = parts
    if sys.platform.startswith("linux"):
        alpha_probe = str(home / (".local/lib/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
                                  if linux_desktop else
                                  ".local/opt/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"))
        prod_probe = (str(home / ".local/lib/agent-relay/dev-unified-chat/agent-relay-probe")
                      if linux_desktop else "/usr/lib/agent-relay/agent-relay-probe")
        if executable == alpha_probe:
            return "alpha"
        if executable == prod_probe:
            words = shlex.split(entry["command"])
            tail = words[2:]
            alpha_profile = "--profile=alpha" in tail or any(
                tail[index:index + 2] == ["--profile", "alpha"] for index in range(len(tail) - 1))
            alpha_socket = any("/agent-relay-alpha/relay.sock" in word for word in tail)
            return "alpha" if alpha_profile or alpha_socket else "prod"
        return None
    for helper, label in ((PROD, "prod"), (ALPHA, "alpha"),
                          (str(home / "Applications" / Path(PROD).relative_to("/Applications")), "prod"),
                          (str(home / "Applications" / Path(ALPHA).relative_to("/Applications")), "alpha")):
        if executable == helper:
            return label
    return None


def signatures(data, label, home=None, linux_desktop=False):
    """Event, matcher/group metadata, and hook function for managed hooks."""
    return sorted(
        (event, json.dumps({key: value for key, value in group.items() if key != "hooks"}, sort_keys=True),
         command_parts(hook)[1])
        for event, groups in data["hooks"].items()
        for group in groups for hook in group.get("hooks", []) if flavor(hook, home, linux_desktop) == label
    )


def require_executable_helpers(data, label, home=None, linux_desktop=False):
    for groups in data["hooks"].values():
        for group in groups:
            for hook in group.get("hooks", []):
                if flavor(hook, home, linux_desktop) == label:
                    helper, _ = command_parts(hook)
                    if not os.path.isfile(helper) or not os.access(helper, os.X_OK):
                        raise ValueError(f"{label} helper is missing or not executable: {helper}")


# Verified stale site-profile hooks this switch leaves alone, by (bundle, profile): the exact
# (event, hook command) pairs observed on sf-mac-mini for the Apricot POC build.
# Each exemption is bound to the client file it was observed in and to that build's socket id.
SITE_PROFILE_EXEMPTIONS = {
    ("Agent Relay 2.app", "_408c5b034ff1"): {
        "socket_id": "com.apricothealth.desktop",
        "pairs": {
            ("claude", "SessionStart", "claude-session-hook"),
            ("codex", "PostToolUse", "codex-stop-hook"),
            ("codex", "SessionStart", "codex-stop-hook"),
            ("codex", "Stop", "codex-stop-hook"),
        },
    },
}
SITE_PROFILE_ID = re.compile(r"[A-Za-z0-9_]+")
SITE_SOCKET = re.compile(r"Library/Application Support/([A-Za-z0-9_.-]+)/run/relay\.sock")
SITE_PROFILE_ARGUMENTS = re.compile(r"[A-Za-z0-9_./=' -]+")


def site_profile_hook(entry, home=None, linux_desktop=False, event=None, client=None):
    """A verified site-profile hook listed in SITE_PROFILE_EXEMPTIONS, left untouched by the switch.

    Accepted only in the exact shape `'<Applications>/<Bundle>.app/Contents/Helpers/Agent Relay Helper'
    <hook-command> --profile <id> --socket <home>/Library/Application Support/<socket id>/run/relay.sock`,
    with no shell syntax, where (bundle, profile) is listed, (client, event, hook-command) is one of its
    pairs and <socket id> is its pinned id. The --socket argument is required.
    """
    if sys.platform.startswith("linux") or flavor(entry, home, linux_desktop) is not None:
        return False
    command = entry.get("command")
    if not isinstance(command, str) or any(c in command for c in ";|&<>`$\n\r\\"):
        return False
    parts = command_parts(entry)
    if parts is None:
        return False
    executable, hook_command = parts
    home = home or Path.home()
    suffix = "/Contents/Helpers/Agent Relay Helper"
    if ".." in executable.split("/") or not executable.endswith(suffix):
        return False
    bundle_path = executable[:-len(suffix)]
    parent, _, bundle = bundle_path.rpartition("/")
    if (parent.lower() not in ("/applications", str(home / "Applications").lower()) or
            not bundle.lower().endswith(".app") or "alpha" in bundle.lower() or
            bundle.lower() == "agent relay.app"):
        return False
    arguments = command[len(executable) + 2:]
    if not SITE_PROFILE_ARGUMENTS.fullmatch(arguments):
        return False
    try:
        words = shlex.split(arguments)
    except ValueError:
        return False
    if not words or words[0] != hook_command:
        return False
    options, index = {}, 1
    while index < len(words):
        word = words[index]
        name, equals, value = word.partition("=")
        if name not in ("--profile", "--socket") or name in options:
            return False
        if not equals:
            if index + 1 >= len(words):
                return False
            value, index = words[index + 1], index + 1
        options[name] = value
        index += 1
    profile = options.get("--profile", "")
    socket_path = options.get("--socket", "")
    exemption = SITE_PROFILE_EXEMPTIONS.get((bundle, profile))
    if (exemption is None or (client, event, hook_command) not in exemption["pairs"] or
            not SITE_PROFILE_ID.fullmatch(profile)):
        return False
    socket_prefix = str(home) + "/"
    if not socket_path.startswith(socket_prefix):
        return False
    match = SITE_SOCKET.fullmatch(socket_path[len(socket_prefix):])
    return bool(match) and match.group(1) == exemption["socket_id"]


def reject_unrecognized_relay_hooks(data, home=None, linux_desktop=False, client=None):
    """Refuse Relay-looking commands that the switch cannot safely classify."""
    helper_names = (("agent-relay-probe", "desktop.alpha") if sys.platform.startswith("linux")
                    else ("Agent Relay Helper", "Agent Relay Alpha Helper"))
    for event, groups in data["hooks"].items():
        for group in groups:
            for hook in group.get("hooks", []):
                command = hook.get("command", "")
                normalized = command.replace("'", "").replace('"', "").replace("\\ ", " ") if isinstance(command, str) else ""
                if (isinstance(command, str) and
                        any(helper in normalized for helper in helper_names) and
                        any(name in command for name in HOOK_COMMANDS) and
                        flavor(hook, home, linux_desktop) is None and
                        not site_profile_hook(hook, home, linux_desktop, event, client)):
                    raise ValueError("unrecognized Relay hook command syntax; refusing switch")


def hooks_of(data, label, home=None, linux_desktop=False):
    return sorted(
        (event, json.dumps({key: value for key, value in group.items() if key != "hooks"}, sort_keys=True),
         json.dumps(hook, sort_keys=True))
        for event, groups in data["hooks"].items()
        for group in groups for hook in group.get("hooks", []) if flavor(hook, home, linux_desktop) == label
    )


def unrelated_hooks_sha256(data, home=None, linux_desktop=False):
    """Digest unmanaged hook entries without printing their command text."""
    entries = sorted(
        (event, json.dumps({key: value for key, value in group.items() if key != "hooks"}, sort_keys=True),
         json.dumps(hook, sort_keys=True))
        for event, groups in data["hooks"].items()
        for group in groups for hook in group.get("hooks", []) if flavor(hook, home, linux_desktop) is None
    )
    return hashlib.sha256(json.dumps(entries, separators=(",", ":")).encode()).hexdigest()


def replace_hooks(current, reference, direction, home=None, linux_desktop=False):
    if not isinstance(current.get("hooks"), dict) or not isinstance(reference.get("hooks"), dict):
        raise ValueError("settings and reference must contain hooks objects")
    source = "alpha" if direction == "cut" else "prod"
    current_prod = hooks_of(current, "prod", home, linux_desktop)
    current_alpha = hooks_of(current, "alpha", home, linux_desktop)
    reference_prod = hooks_of(reference, "prod", home, linux_desktop)
    reference_alpha = hooks_of(reference, "alpha", home, linux_desktop)
    if direction == "cut" and current_prod != reference_prod and not (not current_prod and current_alpha == reference_alpha):
        raise ValueError("live production hooks differ from the preexisting backup; rollback would be unsafe")
    if direction == "rollback" and current_prod and current_prod != reference_prod:
        raise ValueError("live production hooks differ from the rollback baseline")
    if direction == "rollback" and not current_alpha and current_prod != reference_prod:
        raise ValueError("no Alpha hooks and live production hooks differ from the rollback baseline")
    result = dict(current)
    result["hooks"] = dict(current["hooks"])
    for event in set(current["hooks"]) | set(reference["hooks"]):
        existing = current["hooks"].get(event, [])
        if not isinstance(existing, list):
            raise ValueError(f"{event} is not a hook list")
        kept = []
        for group in existing:
            remaining = [hook for hook in group.get("hooks", []) if flavor(hook, home, linux_desktop) not in ("prod", "alpha")]
            if remaining:
                kept.append({**group, "hooks": remaining})
        for group in reference["hooks"].get(event, []):
            wanted = [hook for hook in group.get("hooks", []) if flavor(hook, home, linux_desktop) == source]
            if not wanted:
                continue
            metadata = {key: value for key, value in group.items() if key != "hooks"}
            destination = next((item for item in kept if
                                {key: value for key, value in item.items() if key != "hooks"} == metadata), None)
            if destination is None:
                destination = {**metadata, "hooks": []}
                kept.append(destination)
            for hook in wanted:
                if hook not in destination["hooks"]:
                    destination["hooks"].append(hook)
        if kept:
            result["hooks"][event] = kept
        else:
            result["hooks"].pop(event, None)
    return result


def write_atomic(path, payload):
    path = path.resolve(strict=True)  # Preserve a managed dotfile symlink.
    fd, temporary = tempfile.mkstemp(prefix=".relaycast-hook-", dir=path.parent)
    try:
        os.fchmod(fd, path.stat().st_mode & 0o777)
        with os.fdopen(fd, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("direction", choices=("inspect", "cut", "rollback"))
    parser.add_argument("--backup", type=Path, required=True, help="existing stgmove-hooks-* directory")
    parser.add_argument("--home", type=Path, default=Path.home())
    parser.add_argument("--expected-host", help="required for a Linux cut or rollback")
    parser.add_argument("--expected-user", help="Linux desktop account; EC2 defaults to agent")
    parser.add_argument("--linux-desktop", action="store_true", help="use the verified non-EC2 Linux hook layout")
    parser.add_argument("--apply", action="store_true", help="perform the production hook mutation")
    args = parser.parse_args()
    if args.direction != "inspect" and not args.apply:
        parser.error("cut and rollback require --apply and the runbook owner go")
    if args.linux_desktop and not sys.platform.startswith("linux"):
        raise ValueError("--linux-desktop requires Linux")
    if sys.platform.startswith("linux") and (args.direction != "inspect" or args.linux_desktop):
        account = args.expected_user if args.linux_desktop else "agent"
        if args.linux_desktop and not args.expected_user:
            raise ValueError("Linux desktop requires --expected-user")
        if not args.linux_desktop and args.expected_user not in (None, "agent"):
            raise ValueError("EC2 Linux requires OS user agent")
        try:
            account_home = Path(pwd.getpwnam(account).pw_dir).resolve()
        except KeyError:
            raise ValueError("Linux account does not exist") from None
        if (not args.expected_host or socket.gethostname().split(".")[0] != args.expected_host or
                pwd.getpwuid(os.getuid()).pw_name != account or args.home.resolve() != account_home or
                Path.home().resolve() != account_home):
            raise ValueError("Linux switch requires the expected host, account and home")
    alpha_dir = (args.home / ".local/share/com.agentrelay.desktop.alpha" if sys.platform.startswith("linux")
                 else args.home / "Library/Application Support/com.agentrelay.desktop.alpha")
    markers = [alpha_dir / name for name in
               ("claude_session_hook.alpha.desired", "codex_stop_hook.alpha.desired")]
    if args.direction != "inspect":
        for marker in markers:
            if not marker.is_file():
                raise ValueError(f"missing Alpha marker: {marker}")
    results = []
    for kind, (relative, backup_name) in KINDS.items():
        target = args.home / relative
        reference = args.backup / backup_name
        current_bytes = target.read_bytes()
        current_data = json.loads(current_bytes)
        reference_data = json.loads(reference.read_text())
        if not isinstance(current_data, dict) or not isinstance(current_data.get("hooks"), dict):
            raise ValueError(f"{target} must contain a hooks object")
        if not isinstance(reference_data, dict) or not isinstance(reference_data.get("hooks"), dict):
            raise ValueError(f"{reference} must contain a hooks object")
        reject_unrecognized_relay_hooks(current_data, args.home, args.linux_desktop, kind)
        reject_unrecognized_relay_hooks(reference_data, args.home, args.linux_desktop, kind)
        prod_signatures = signatures(reference_data, "prod", args.home, args.linux_desktop)
        alpha_signatures = signatures(reference_data, "alpha", args.home, args.linux_desktop)
        asymmetric_claude = args.linux_desktop and kind == "claude"
        if asymmetric_claude:
            expected = sorted((
                ("PreToolUse", json.dumps({"matcher": "AskUserQuestion"}, sort_keys=True), "claude-question-hook"),
                ("SessionStart", "{}", "claude-session-hook"),
                ("Stop", "{}", "claude-stop-hook"),
            ))
            if prod_signatures or alpha_signatures != expected:
                raise ValueError("Linux desktop Claude backup must match the verified three Alpha event/matcher/session-hook entries and have no production session hooks")
        elif prod_signatures != alpha_signatures:
            raise ValueError(f"{reference} has unmatched production and Alpha event/matcher/hook entries")
        source = "alpha" if args.direction in ("inspect", "cut") else "prod"
        require_executable_helpers(reference_data, source, args.home, args.linux_desktop)
        if args.direction in ("inspect", "cut"):
            require_executable_helpers(reference_data, "prod", args.home, args.linux_desktop)
        if args.direction == "inspect":
            if (not hooks_of(reference_data, "alpha", args.home, args.linux_desktop) or
                    (not asymmetric_claude and not hooks_of(reference_data, "prod", args.home, args.linux_desktop))):
                raise ValueError(f"{reference} must contain both production and Alpha hooks")
            if hooks_of(current_data, "prod", args.home, args.linux_desktop) != hooks_of(reference_data, "prod", args.home, args.linux_desktop):
                raise ValueError(f"live production hooks differ from {reference}; rollback would be unsafe")
            if hooks_of(current_data, "alpha", args.home, args.linux_desktop):
                raise ValueError("live Alpha session hooks already present before cut")
            replace_hooks(current_data, reference_data, "cut", args.home, args.linux_desktop)  # Validate without writing.
            updated = current_data
        else:
            updated = replace_hooks(current_data, reference_data, args.direction, args.home, args.linux_desktop)
            if not asymmetric_claude or source == "alpha":
                if not hooks_of(reference_data, source, args.home, args.linux_desktop):
                    raise ValueError(f"{reference} has no {source} hook entries")
        unrelated_digest = unrelated_hooks_sha256(current_data, args.home, args.linux_desktop)
        if unrelated_digest != unrelated_hooks_sha256(updated, args.home, args.linux_desktop):
            raise ValueError(f"unrelated hook entries would change in {target}")
        count = {name: sum(flavor(hook, args.home, args.linux_desktop) == name for entries in updated.get("hooks", {}).values() for group in entries for hook in group.get("hooks", []))
                 for name in ("prod", "alpha")}
        results.append((kind, target, current_bytes, updated, count, unrelated_digest))
    if args.direction != "inspect":
        originals = [(target, original) for _, target, original, _, _, _ in results]
        originals.extend((marker, marker.read_bytes()) for marker in markers)
        desired = "on" if args.direction == "cut" else "off"
        try:
            for _, target, _, updated, _, _ in results:
                write_atomic(target, (json.dumps(updated, indent=2, ensure_ascii=False) + "\n").encode())
            for marker in markers:
                write_atomic(marker, (desired + "\n").encode())
            for kind, target, _, updated, _, _ in results:
                actual = json.loads(target.read_text())
                if actual != updated:
                    raise ValueError(f"post-write verification failed: {target}")
                reference = json.loads((args.backup / KINDS[kind][1]).read_text())
                other = "prod" if source == "alpha" else "alpha"
                if (signatures(actual, source, args.home, args.linux_desktop) !=
                        signatures(reference, source, args.home, args.linux_desktop) or
                        signatures(actual, other, args.home, args.linux_desktop)):
                    raise ValueError(f"post-write event/matcher/hook verification failed: {target}")
                require_executable_helpers(actual, source, args.home, args.linux_desktop)
            if any(marker.read_text() != desired + "\n" for marker in markers):
                raise ValueError("post-write Alpha marker verification failed")
        except Exception:
            failures = []
            for target, original in reversed(originals):
                try:
                    write_atomic(target, original)
                except Exception as exc:
                    failures.append(f"{target}: {exc}")
            if failures:
                raise ValueError("cut failed; manual repair needed for " + "; ".join(failures))
            raise
    for kind, _, _, _, count, digest in results:
        print(f"{kind}: prod={count['prod']} alpha={count['alpha']} unrelated_sha256={digest}")
    print(f"direction={args.direction} applied={args.direction != 'inspect'}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"hook-switch: {exc}", file=sys.stderr)
        sys.exit(1)
