"""Offline install/upgrade renders of the EKS RDS Secret backup contract."""
from pathlib import Path
import subprocess
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / "charts/agent-relay"


def render(*args):
    command = ["helm", "template", "proof", str(CHART), "-n", "test"]
    for values in [CHART / "values-eks.yaml", CHART / "values-eks-rds-native.yaml",
                   ROOT / "ci/agent-relay/eks-rds-native-site-values.yaml"]:
        command.extend(["-f", str(values)])
    output = subprocess.check_output([*command, *args], text=True)
    return [doc for doc in yaml.safe_load_all(output) if doc]


class BackupRender(unittest.TestCase):
    def test_install_skips(self):
        self.assertFalse(any("backup-state" in str(d["metadata"].get("annotations", {}))
                             for d in render()))

    def test_upgrade(self):
        docs = render("--is-upgrade", "--set", "databaseGuard.repair.enabled=true",
                      "--set", "installSecretBackup.additionalSecrets[0]=legacy")
        backup = next(d for d in docs if d["kind"] == "Secret" and
                      "agentworkforce.dev/backup-state" in d["metadata"].get("annotations", {}))
        dest = backup["metadata"]["name"]
        self.assertRegex(dest, r"^proof-backup-\d{8}t\d{6}z-r1-[a-z0-9]+$")
        self.assertNotIn("data", backup)
        objects = {d["kind"]: d for d in docs if d["metadata"]["name"] == "proof-secret-backup"}
        sources = sorted(["agent-relay-secrets", "agent-relay-read-api", "legacy",
                          "agent-relay-ingest-edge-runtime", "search-indexer-owner", "search-indexer-runtime"])
        self.assertEqual(objects["Role"]["rules"], [
            dict(apiGroups=[""], resources=["secrets"], resourceNames=sources, verbs=["get"]),
            dict(apiGroups=[""], resources=["secrets"], resourceNames=[dest], verbs=["get", "patch"])])
        pod = objects["Job"]["spec"]["template"]["spec"]
        self.assertEqual(pod["containers"][0]["args"], ["test", dest, *sources])
        self.assertEqual(pod["serviceAccountName"], objects["ServiceAccount"]["metadata"]["name"])
        weight = int(objects["Job"]["metadata"]["annotations"]["helm.sh/hook-weight"])
        for d in docs:
            ann = d["metadata"].get("annotations", {})
            if d["kind"] == "Job" and d != objects["Job"] and "pre-upgrade" in ann.get("helm.sh/hook", ""):
                self.assertGreater(int(ann.get("helm.sh/hook-weight", 0)), weight)


if __name__ == "__main__":
    unittest.main()
