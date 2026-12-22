#!/usr/bin/env python3
"""Read-only SF admission for the operator. The host check runs outside the VM."""

import fcntl
import getpass
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

STATE = Path.home() / ".local/share/relay-ci"
LABEL = "sf-mini-relay"


def host_ready(drive=Path("/Volumes/T7")):
    def output(*args):
        return subprocess.check_output(args, text=True, timeout=5).strip()

    root = drive / "RelayWork" / getpass.getuser() / "ci-vm"
    inputs = root / "job-input"
    clone = root / "tart-home/vms/fleet-job"
    if (output("/usr/sbin/scutil", "--get", "LocalHostName") != "SF-Mac-Mini"
            or not drive.is_mount() or root.resolve() != root
            or not clone.is_dir() or clone.resolve() != clone
            or inputs.is_symlink() or list(inputs.iterdir()) != [inputs / "runner.tgz"]
            or not (inputs / "runner.tgz").is_file() or (inputs / "runner.tgz").is_symlink()):
        return False
    if not locked(root / "job.lock"):
        return False
    pressure = output("/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level")
    cpus = int(output("/usr/sbin/sysctl", "-n", "hw.ncpu"))
    stats = output("/usr/bin/vm_stat")
    size = int(re.search(r"page size of (\d+)", stats)[1])
    pages = sum(int(re.search(r"Pages " + name + r":\s+(\d+)", stats)[1])
                for name in ("free", "inactive", "speculative"))
    return (pressure == "1" and os.getloadavg()[1] <= cpus * 1.5
            and size * pages >= 3 * 2**30 and shutil.disk_usage(drive).free >= 100 * 2**30)


def locked(path):
    with path.open("rb") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False


def host_check():
    # Send only this read-only probe. No controller state or credentials.
    result = subprocess.run(
        ["/usr/bin/ssh", "-T", "-oBatchMode=yes", "-oForwardAgent=no",
         "-oClearAllForwardings=yes", "-oConnectTimeout=5", "sf-mac-mini",
         "/usr/bin/python3 - --host"],
        input=Path(__file__).read_bytes(), capture_output=True, timeout=15,
    )
    return result.returncode == 0 and result.stdout.strip() == b"ready"


def ready(pages):
    online = [row for page in pages for row in page["runners"]
              if row["status"] == "online" and any(tag["name"] == LABEL for tag in row["labels"])]
    if len(online) != 1 or online[0]["busy"] is not False:
        return False
    name = online[0]["name"]
    if not re.fullmatch(r"sf-mini-a-[a-z0-9]+", name):
        return False

    def current():
        fields = (STATE / "sf-mini.state").read_text().split()
        return fields[1:] == ["minted", name] and locked(STATE / "sf-mini.lock")

    return current() and host_check() and current()


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--host"]:
            if not host_ready():
                sys.exit(1)
            print("ready")
        else:
            print(int(ready(json.load(sys.stdin))))
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        sys.exit("SF readiness unavailable")
