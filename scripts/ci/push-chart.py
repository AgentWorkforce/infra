"""Publish one already-packaged leaf chart. Scope and release gates stay in release.yml."""
import hashlib
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


# Helm may upload a manifest by digest before GHCR can resolve it to assign
# the version tag. Retry only this exact error, never a generic 404 or denial.
TAG_MISSING = re.compile(r'Error: failed to perform "Tag" on destination: sha256:[0-9a-f]{64}: not found')
BACKOFF = (5, 15, 30)


def helm(*args):
    return subprocess.run(["helm", *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)


def digest(path):
    return hashlib.sha256(path.read_bytes()).digest()


def publish(registry, chart, version, *, directory=Path('.oci-packages')):
    if (not re.fullmatch(r"oci://ghcr\.io/[a-z0-9-]+/charts", registry)
            or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", chart) or chart in ("agent-relay", "durable-actors")
            or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?", version)):
        raise SystemExit("Invalid leaf chart target")
    package = directory / f"{chart}-{version}.tgz"
    expected = digest(package)
    repo = f"{registry}/{chart}"
    ref = repo.removeprefix("oci://") + ":" + version.replace("+", "_")

    def verified():
        # A fresh pull by version checks the *tagged* bytes, not the manifest
        # by digest (which can be readable even when the version is missing).
        with tempfile.TemporaryDirectory() as folder:
            pull = helm("pull", repo, "--version", version, "--destination", folder,
                        "--content-cache", str(Path(folder) / "cache"))
            if pull.returncode:
                if pull.stdout.strip() == f'Error: failed to perform "FetchReference" on source: {ref}: not found':
                    return False
                raise SystemExit(f"{ref}: cannot verify tag, refusing to push")
            if digest(Path(folder) / package.name) != expected:
                raise SystemExit(f"{ref}: package mismatch, refusing to overwrite")
            print(f"Verified {ref} chart sha256:{expected.hex()}")
            return True

    # The workflow's existence probe suppresses errors. Fail closed on an
    # indeterminate read or conflicting tag before any write, including retries.
    if verified():
        return
    for attempt, delay in enumerate((*BACKOFF, BACKOFF[-1]), 1):
        if digest(package) != expected:
            raise SystemExit(f"{ref}: local package changed")
        print(f"Publishing {ref} (attempt {attempt})", flush=True)
        result = helm("push", str(package), registry)
        print(result.stdout, end="")
        if not result.returncode:
            # Success: allow delayed visibility but never write again.
            for wait in (0, *BACKOFF):
                time.sleep(wait)
                if verified():
                    return
            break
        if not TAG_MISSING.fullmatch(result.stdout.strip()):
            raise SystemExit(f"{ref}: Helm push failed")
        time.sleep(delay)
        if verified():
            return
    raise SystemExit(f"{ref}: version tag unavailable after bounded retries")


if __name__ == "__main__":
    publish(*sys.argv[1:])
