#!/usr/bin/env python3
"""Remove only superseded, offline, idle VM registrations for the two slots."""

import json
import re
import subprocess
import sys
from pathlib import Path

SLOTS = (
    ("sf-mini", "relay-app", "sf-mini-a-", "sf-mini-relay"),
    ("dogpatch-mini", "cloud", "dogpatch-mini-cloud-", "dogpatch-mini-cloud"),
)


def api(path, *args):
    return subprocess.run(
        ["gh", "api", path, *args],
        capture_output=True,
        check=True,
        text=True,
        timeout=20,
    ).stdout


def clean(slot, current, apply=False):
    _, repo, prefix, label = slot
    base = f"repos/AgentWorkforce/{repo}/actions/runners"

    def belongs(row):
        return re.fullmatch(prefix + "[a-z0-9]+", row["name"]) and any(
            item["name"] == label for item in row["labels"]
        )

    pages = json.loads(api(base + "?per_page=100", "--paginate", "--slurp"))
    rows = [row for page in pages for row in page["runners"]]
    active = [r for r in rows if belongs(r) and r["status"] == "online"]
    if len(active) != 1 or active[0]["name"] != current:
        return

    def stale(row):
        return (
            belongs(row)
            and row["status"] == "offline"
            and row["busy"] is False
            and row["id"] < active[0]["id"]
            and row["name"] != current
        )

    for row in filter(stale, rows):
        url = base + "/" + str(row["id"])
        checked = json.loads(api(url))
        if (
            checked["name"] == row["name"]
            and checked["id"] == row["id"]
            and stale(checked)
        ):
            print("Superseded:", repo, checked["name"])
            if apply:
                api(url, "--method", "DELETE")


if __name__ == "__main__":
    for slot in SLOTS:
        path = Path.home() / ".local/share/relay-ci" / (slot[0] + ".state")
        if path.is_file():
            fields = path.read_text().split()
            if len(fields) == 3 and fields[1] == "minted":
                clean(slot, fields[2], sys.argv[1:] == ["--apply"])
