"""Exercise a locally packaged candidate umbrella against a synthetic Azure site."""
from pathlib import Path
import subprocess
import sys

import yaml


def check(chart, base_values):
    args = ["helm", "template", "agent-relay", chart, "-n", "agent-relay", "--kube-version", "1.35.9"]
    for path in base_values:
        args.extend(["-f", path])
    baseline = subprocess.check_output(args)
    assert b"LOCKER_AZURE_SAS_SOCKET" not in baseline
    args.extend(["-f", str(Path(__file__).with_name("socket-fixture.values.yaml"))])
    docs = list(filter(None, yaml.safe_load_all(subprocess.check_output(args))))
    consumers = set()
    for doc in docs:
        if doc["kind"] != "Deployment":
            continue
        container = doc["spec"]["template"]["spec"]["containers"][0]
        env = {e["name"]: e for e in container.get("env", [])}
        if "LOCKER_AZURE_AUTH" in env:
            consumers.add(container["name"])
            assert env["LOCKER_AZURE_AUTH"]["value"] == "sas-socket"
            assert env["LOCKER_AZURE_SAS_SOCKET"]["value"] == "/lease/socket/lease.sock"
            assert not {"LOCKER_AZURE_ACCOUNT_KEY", "LOCKER_SECRET_ACCESS_KEY", "LOCKER_ACCESS_KEY_ID"} & env.keys()
    assert consumers == {"ingest-edge", "read-api", "search-indexer", "session-summary-worker",
                         "session-metadata-indexer", "session-status-worker"}
    for override in ("ingestEdge.locker.accountKeyKey=forbidden", "worker.secretKeys.lockerAzureAccountKey=forbidden",
                     "searchIndexer.locker.existingSecret=forbidden", "session-object-storage.enabled=true",
                     "worker.sessionAnalysis.enabled=true", "worker.locker.azure.auth=unrecognized"):
        denied = subprocess.run(args + ["--set", "sessions-pipeline." + override], capture_output=True)
        assert denied.returncode and b"Error:" in denied.stderr, override


if __name__ == "__main__":
    check(sys.argv[1], sys.argv[2:])
