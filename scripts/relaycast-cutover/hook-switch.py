#!/usr/bin/env python3
"""Switch macOS Claude/Codex Relay hooks between prod and Alpha.

This edits production-facing hook configuration. Never run ``cut`` or
``rollback`` before the owner has approved the exact host and operation.
The preexisting stgmove-hooks backup supplies both hook variants; this tool
does not copy settings or credentials into another file.
"""

import argparse
import json
import os
from pathlib import Path
import sys
import tempfile

PROD = "/Applications/Agent Relay.app/Contents/Helpers/Agent Relay Helper"
ALPHA = "/Applications/Agent Relay Alpha.app/Contents/Helpers/Agent Relay Alpha Helper"
KINDS = {
    "claude": (".claude/settings.json", "claude-settings.json"),
    "codex": (".codex/hooks.json", "codex-hooks.json"),
}


def flavor(entry):
    commands = [hook.get("command", "") for hook in entry.get("hooks", [])]
    if any(PROD in command for command in commands):
        return "prod"
    if any(ALPHA in command for command in commands):
        return "alpha"
    return None


def replace_hooks(current, reference, direction):
    if not isinstance(current.get("hooks"), dict) or not isinstance(reference.get("hooks"), dict):
        raise ValueError("settings and reference must contain hooks objects")
    source = "alpha" if direction == "cut" else "prod"
    remove = "prod" if direction == "cut" else "alpha"
    result = dict(current)
    result["hooks"] = dict(current["hooks"])
    for event in set(current["hooks"]) | set(reference["hooks"]):
        existing = current["hooks"].get(event, [])
        wanted = [entry for entry in reference["hooks"].get(event, []) if flavor(entry) == source]
        if not isinstance(existing, list):
            raise ValueError(f"{event} is not a hook list")
        kept = [entry for entry in existing if flavor(entry) != remove]
        for entry in wanted:
            if entry not in kept:
                kept.append(entry)
        if kept:
            result["hooks"][event] = kept
        else:
            result["hooks"].pop(event, None)
    return result


def write_atomic(path, data):
    fd, temporary = tempfile.mkstemp(prefix=".relaycast-hook-", dir=path.parent)
    try:
        os.fchmod(fd, path.stat().st_mode & 0o777)
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream, indent=2, ensure_ascii=False)
            stream.write("\n")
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
    parser.add_argument("--apply", action="store_true", help="perform the production hook mutation")
    args = parser.parse_args()
    if args.direction != "inspect" and not args.apply:
        parser.error("cut and rollback require --apply and the runbook owner go")
    alpha_dir = args.home / "Library/Application Support/com.agentrelay.desktop.alpha"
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
        current_data = json.loads(target.read_text())
        reference_data = json.loads(reference.read_text())
        if args.direction == "inspect":
            updated = current_data
        else:
            updated = replace_hooks(current_data, reference_data, args.direction)
            source = "alpha" if args.direction == "cut" else "prod"
            if not any(flavor(item) == source for entries in reference_data["hooks"].values() for item in entries):
                raise ValueError(f"{reference} has no {source} hook entries")
        count = {name: sum(flavor(item) == name for entries in updated.get("hooks", {}).values() for item in entries)
                 for name in ("prod", "alpha")}
        results.append((kind, target, updated, count))
    if args.direction != "inspect":
        for _, target, updated, _ in results:
            write_atomic(target, updated)
        desired = "on" if args.direction == "cut" else "off"
        for marker in markers:
            marker.write_text(desired + "\n")
    for kind, _, _, count in results:
        print(f"{kind}: prod={count['prod']} alpha={count['alpha']}")
    print(f"direction={args.direction} applied={args.direction != 'inspect'}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"hook-switch: {exc}", file=sys.stderr)
        sys.exit(1)
