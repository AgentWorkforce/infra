#!/usr/bin/env python3
"""Trusted operator-side controller. Forward only single-use JIT data over SSH."""

import fcntl
import json
import os
import re
import signal
import subprocess as sp
import sys
import time
from pathlib import Path
from urllib import request

SLOTS = {"sf-mini": ("a", "relay-app"), "dogpatch-mini": ("cloud", "cloud")}
BROKER = "https://fleet-runner-jit.agent-workforce.workers.dev/mint"
STATE = Path.home() / ".local/share/relay-ci"
COMMAND = "/opt/homebrew/bin/python3 ~/.local/share/relay-ci-1215/vm-job.py listen"


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def mint(host):
    auth = STATE / (host + ".auth")
    if (
        auth.is_symlink()
        or auth.stat().st_mode & 0o077
        or auth.stat().st_uid != os.getuid()
    ):
        raise RuntimeError("Invalid operator file permissions")
    slot, _ = SLOTS[host]
    body = json.dumps({"slot": slot, "host": host}).encode()
    req = request.Request(
        BROKER,
        data=body,
        headers={
            "Authorization": "Bearer " + auth.read_text().strip(),
            "Content-Type": "application/json",
            "User-Agent": "AgentWorkforce-Fleet-VM/1.0",
        },
    )
    with request.build_opener(NoRedirect).open(req, timeout=45) as response:
        name = response.headers.get("x-fleet-runner-name", "")
        data = response.read(131072)
        if not re.fullmatch(host + "-" + slot + "-[a-z0-9]+", name) or not re.fullmatch(
            b"[A-Za-z0-9+/=]+", data
        ):
            raise RuntimeError("Unexpected broker response")
        return name, data


def status(host, state):
    path = STATE / (host + ".state")
    path.write_text(time.strftime("%FT%T ") + state + "\n")


def run(host):
    os.umask(0o077)
    if host not in SLOTS:
        raise ValueError("Unknown slot")
    with (STATE / (host + ".lock")).open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        status(host, "starting")
        # Limit startup time, then let the guest watchdog own job duration.
        ssh = sp.Popen(
            [
                "/usr/bin/ssh",
                "-T",
                "-oBatchMode=yes",
                "-oForwardAgent=no",
                "-oClearAllForwardings=yes",
                "-oConnectTimeout=15",
                "-oServerAliveInterval=30",
                "-oServerAliveCountMax=3",
                "sf-mac-mini" if host == "sf-mini" else host,
                COMMAND,
            ],
            stdin=sp.PIPE,
            stdout=sp.PIPE,
        )
        try:
            signal.alarm(600)
            for line in ssh.stdout:
                if line.strip() == b"READY":
                    break
            else:
                raise RuntimeError("Guest failed readiness")
            status(host, "ready")
            name, data = mint(host)
            ssh.stdin.write(data + b"\n")
            ssh.stdin.flush()
            # Keep stdin open as a lifetime signal until the guest exits.
            del data
            signal.alarm(0)
            status(host, "minted " + name)
            if ssh.wait():
                raise RuntimeError("Guest session ended abnormally")
        finally:
            signal.alarm(0)
            if ssh.poll() is None:
                ssh.terminate()
                ssh.wait(timeout=20)


def stop(*_):
    raise SystemExit(130)


if __name__ == "__main__":
    for sig in (signal.SIGTERM, signal.SIGALRM, signal.SIGHUP):
        signal.signal(sig, stop)
    host = sys.argv[1]
    if host not in SLOTS:
        raise SystemExit(64)
    try:
        run(host)
        status(host, "finished")
    except Exception as exc:
        status(host, type(exc).__name__ + " " + str(getattr(exc, "code", "")))
        raise
