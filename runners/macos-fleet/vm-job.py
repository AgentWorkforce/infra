#!/usr/bin/env python3
"""Run one disposable local Tart guest, always deleting the job clone."""

import contextlib
import fcntl
import getpass
import grp
import hashlib
import os
import select
import shutil
import signal
import stat
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

T7 = Path("/Volumes/T7")
ROOT = T7 / "RelayWork" / getpass.getuser() / "ci-vm"
HOME = ROOT / "tart-home"
TART = ROOT / "bin/tart"
VM = "fleet-job"
INPUT = ROOT / "job-input"
DISK = HOME / "vms" / VM
MAC = sp.check_output(["scutil", "--get", "LocalHostName"], text=True).strip()
OS, MEMORY, SHA = {
    "SF-Mac-Mini": (
        "osx",
        8192,
        "663c02b9a236af59c56083952e19e0e8a92db6118f6dd6bb57f65bb40085d1a0",
    ),
    "dogpatch-mini": (
        "linux",
        6144,
        "e129f0ffb318df105d5bfe077981e1e064fda500be5e9f115574f490d0e21429",
    ),
}[MAC]
ARCHIVE = ROOT / f"actions-runner-{OS}-arm64-2.339.0.tar.gz"
FLAGS = ["--no-graphics", "--no-clipboard", "--no-audio", "--no-usb-accessories"]


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def tart(*args, timeout=90, check=True, **kwargs):
    if "input" not in kwargs:
        kwargs.setdefault("stdin", sp.DEVNULL)
    return sp.run([TART, *args], check=check, timeout=timeout, **kwargs)


def clean():
    if DISK.resolve() != DISK or INPUT.is_symlink():
        raise RuntimeError("Unexpected VM symlink")
    if DISK.exists():
        tart(
            "stop",
            "--timeout",
            "5",
            VM,
            timeout=25,
            check=False,
            stdout=sp.DEVNULL,
            stderr=sp.DEVNULL,
        )
        tart("delete", VM)
    if DISK.exists() or DISK.is_symlink():
        raise RuntimeError("Clone still present")
    if INPUT.exists():
        for name in ("runner.tgz", "source.tgz"):
            (INPUT / name).unlink(missing_ok=True)
        INPUT.rmdir()
    if INPUT.exists() or INPUT.is_symlink():
        raise RuntimeError("Staging directory still present")
    log("Job clone and staging directory absent")


def guest(command, **kwargs):
    return tart("exec", "-i", VM, "/bin/bash", "-ec", command, **kwargs)


SOFTNET = Path("/Library/PrivilegedHelperTools/com.agentworkforce.relayci/softnet")
SOFTNET_SHA = "2ea5572268f814317bc3944d1352032f1f4dafe00bfe453eefc64e9dc32627a3"
# Explicitly block the vmnet gateway as well as private and tailnet addresses.
BLOCKED = "out @host,in 0.0.0.0/0,out 10.0.0.0/8,out 172.16.0.0/12,out 192.168.0.0/16,out 169.254.0.0/16,out 100.64.0.0/10"


def network():
    helper = SOFTNET.stat()
    parent = SOFTNET.parent.stat()
    if (
        SOFTNET.resolve() != SOFTNET
        or not stat.S_ISREG(helper.st_mode)
        or parent.st_uid != 0
        or parent.st_mode & 0o022
        or helper.st_uid != 0
        or stat.S_IMODE(helper.st_mode) != 0o4750
        or helper.st_gid != grp.getgrnam("relayci_net").gr_gid
        or not os.access(SOFTNET, os.X_OK)
    ):
        raise RuntimeError("Unsafe or inaccessible Softnet installation")
    with SOFTNET.open("rb") as src:
        if hashlib.file_digest(src, "sha256").hexdigest() != SOFTNET_SHA:
            raise RuntimeError("Unexpected Softnet digest")
    return dict(os.environ, PATH=f"{SOFTNET.parent}:/usr/bin:/bin:/usr/sbin:/sbin")


def boot(mode):
    env = network()
    INPUT.mkdir(mode=0o700)
    os.link(ARCHIVE, INPUT / "runner.tgz")
    if mode == "build":
        with (INPUT / "source.tgz").open("xb") as dest:
            shutil.copyfileobj(sys.stdin.buffer, dest)

    base = "fleet-base"
    if OS == "linux" and mode != "template":
        base = "fleet-ubuntu-tools"
    tart("clone", base, VM)
    tart("set", VM, "--cpu", "4", "--memory", str(MEMORY))
    with (ROOT / "boot.log").open("wb") as out:
        proc = sp.Popen(
            [
                TART,
                "run",
                *FLAGS,
                "--net-softnet",
                "--net-softnet-block",
                BLOCKED,
                "--dir",
                f"input:{INPUT}:ro",
                VM,
            ],
            env=env,
            stdin=sp.DEVNULL,
            stdout=out,
            stderr=out,
        )
    for _ in range(60):
        if proc.poll() is not None:
            raise RuntimeError("Guest exited, see boot.log")
        try:
            if (
                tart(
                    "exec",
                    VM,
                    "/usr/bin/true",
                    timeout=5,
                    check=False,
                    stdout=sp.DEVNULL,
                    stderr=sp.DEVNULL,
                ).returncode
                == 0
            ):
                time.sleep(6)
                break
        except sp.TimeoutExpired:
            pass
        time.sleep(2)
    else:
        raise RuntimeError("Guest boot timed out")
    # The gateway DNS proxy is unreachable by design. Configure DNS only
    # in the disposable guest, leaving the host resolver untouched.
    if OS == "linux":
        guest(
            'sudo rm -f /etc/resolv.conf; printf "nameserver 1.1.1.1\\nnameserver 1.0.0.1\\n" | sudo tee /etc/resolv.conf >/dev/null'
        )
    else:
        guest("sudo /usr/sbin/networksetup -setdnsservers Ethernet 1.1.1.1 1.0.0.1")
    guest(
        "curl -fsS --retry 2 --connect-timeout 7 --max-time 15 https://github.com/robots.txt >/dev/null"
    )
    return proc


def share():
    return "/mnt/fleet/input" if OS == "linux" else "/Volumes/My Shared Files/input"


def prepare():
    with ARCHIVE.open("rb") as src:
        if hashlib.file_digest(src, "sha256").hexdigest() != SHA:
            raise RuntimeError("Unexpected runner digest")
    if OS == "linux":
        guest(
            "sudo mkdir -p /mnt/fleet; sudo mount -t virtiofs -o ro com.apple.virtio-fs.automount /mnt/fleet"
        )
        guest("command -v g++; command -v unzip; command -v zstd")
    guest(
        'cd "$HOME"; test ! -e .fleet-marker; touch .fleet-marker; '
        'mkdir fleet-runner; tar -xzf "' + share() + '/runner.tgz" -C fleet-runner',
        timeout=240,
    )
    check = (
        'test "$(uname -m)" = arm64; xcodebuild -version | grep -Fx "Build version 16F6"'
        if OS == "osx"
        else 'test "$(uname -m)" = aarch64; grep -Fx VERSION_ID=\\"24.04\\" /etc/os-release'
    )
    guest(
        'cd "$HOME/fleet-runner"; '
        + check
        + "; git --version; df -h .; ./bin/Runner.Listener --version"
    )


def template(proc):
    # Only run on an untouched clone. No job source, JIT data or caches.
    guest(
        'test ! -e "$HOME/.fleet-marker"; test ! -e "$HOME/source"; '
        "sudo apt-get -o Acquire::Retries=2 update -qq; "
        "sudo env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 "
        "-q -y --no-install-recommends install build-essential unzip >/tmp/ci-deps.log; "
        "sudo apt-get clean; command -v g++; command -v unzip; sync",
        timeout=1200,
    )
    tart("stop", "--timeout", "45", VM)
    proc.wait(timeout=30)
    tart("clone", VM, "fleet-ubuntu-tools")


def build():
    script = (ROOT / ("build-" + OS + ".sh")).read_text()
    guest(
        'cd "$HOME"; mkdir source; cd source; tar -xzf "'
        + share()
        + '/source.tgz"; '
        + script,
        timeout=3600,
    )


def record_failure(code):
    # Keep one private, bounded event summary. Never copy raw guest logs.
    events = (
        "Listening for Jobs",
        "Running job",
        "Job completed",
        "Unauthorized",
        "Forbidden",
        "Connection refused",
        "timed out",
    )
    seen = []
    with contextlib.suppress(OSError, sp.SubprocessError):
        result = guest(
            'cd "$HOME/fleet-runner/_diag"; tail -c 65536 Runner_*.log | tail -c 65536',
            timeout=10,
            stdout=sp.PIPE,
            stderr=sp.DEVNULL,
        )
        seen = [event for event in events if event.encode() in result.stdout]
    with tempfile.NamedTemporaryFile(dir=ROOT, delete=False, mode="w") as out:
        print(int(time.time()), "listener exit", code, *seen, file=out)
    os.replace(out.name, ROOT / "last-listener-failure.log")


def listen():
    print("READY", flush=True)
    if not select.select([sys.stdin.buffer], [], [], 90)[0]:
        raise RuntimeError("No JIT config")
    config = sys.stdin.buffer.readline(131072)
    if not config.strip() or not config.endswith(b"\n"):
        raise RuntimeError("Missing JIT config")
    # GitHub enforces each workflow's job timeout from assignment. Idle
    # time must never eat into that budget. SSH EOF means the slot stopped.
    command = (
        'cd "$HOME/fleet-runner"; IFS= read -r config; test -n "$config"; '
        'ACTIONS_RUNNER_INPUT_JITCONFIG="$config" exec ./run.sh </dev/null'
    )
    with sp.Popen(
        [TART, "exec", "-i", VM, "/bin/bash", "-ec", command],
        stdin=sp.PIPE,
        stdout=sp.DEVNULL,
        stderr=sp.DEVNULL,
    ) as runner:
        try:
            runner.stdin.write(config)
            runner.stdin.close()
            del config
            while runner.poll() is None:
                if select.select([sys.stdin.buffer], [], [], 2)[0]:
                    raise RuntimeError("Controller disconnected")
            if runner.returncode:
                record_failure(runner.returncode)
                raise RuntimeError(
                    f"Guest listener exited with status {runner.returncode}"
                )
        finally:
            if runner.poll() is None:
                runner.kill()


def interrupt(*_):
    raise SystemExit(130)


def main():
    (mode,) = sys.argv[1:]
    if mode not in ("smoke", "build", "listen", "cancel", "clean", "template"):
        raise ValueError("unexpected mode")
    if not T7.is_mount() or ROOT.resolve() != ROOT or HOME.resolve() != HOME:
        raise RuntimeError("External VM storage unavailable")
    os.umask(0o077)
    os.chdir(ROOT)
    os.environ.update(
        TART_HOME=str(HOME), TMPDIR=str(ROOT / "tmp"), TART_NO_AUTO_PRUNE="1"
    )
    with (ROOT / "job.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        clean()
        if mode == "clean":
            return
        if shutil.disk_usage(ROOT).free < 100 * 1024**3:
            raise RuntimeError("External drive below reserve")
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, interrupt)
        proc = None
        try:
            if mode == "template" and (
                OS != "linux" or (HOME / "vms/fleet-ubuntu-tools").exists()
            ):
                raise RuntimeError("Template already exists or unsupported host")
            proc = boot(mode)
            if mode == "template":
                template(proc)
                return
            if mode == "cancel":
                guest('touch "$HOME/.fleet-marker"')
                os.kill(os.getpid(), signal.SIGTERM)
            prepare()
            if mode == "build":
                build()
            elif mode == "listen":
                listen()
        finally:
            for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean()
            if proc:
                proc.wait(timeout=15)


if __name__ == "__main__":
    main()
