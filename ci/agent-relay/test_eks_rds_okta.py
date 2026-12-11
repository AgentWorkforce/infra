"""Render the existing-cluster example with release pins and synthetic site inputs."""
import json
from pathlib import Path
import subprocess
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / "charts/agent-relay"
SECRET = "agent-relay-secrets"


class ExistingClusterTest(unittest.TestCase):
    def test_operator_secret(self):
        cmd = ["helm", "template", "agent-relay", str(CHART), "-n", "agent-relay"]
        for path in (CHART / "values-eks.yaml", CHART / "values-eks-rds-native.yaml",
                     ROOT / "releases/agent-relay-2026.12.1/values.yaml",
                     ROOT / "examples/aws/eks-rds-okta/values.yaml"):
            cmd.extend(["-f", str(path)])
        cmd.extend(["--set", "site.domain=relay.ci.company"])
        docs = list(filter(None, yaml.safe_load_all(subprocess.check_output(cmd))))
        config = next(d["data"] for d in docs if d["kind"] == "ConfigMap"
                      and "targets.json" in d["data"] and "repair.mjs" in d["data"])
        targets = json.loads(config["targets.json"])
        db_keys = {target["key"] for target in targets}
        self.assertEqual(len(db_keys), 10)
        self.assertEqual({target["secret"] for target in targets}, {SECRET})
        self.assertFalse(any(d["kind"] == "Secret" for d in docs))
        search_keys = {}
        consumed = set()
        for doc in docs:
            spec = doc.get("spec", {})
            pod = spec.get("template", {}).get("spec", spec)
            for volume in pod.get("volumes", []):
                if secret := volume.get("secret"):
                    self.assertEqual(secret["secretName"], SECRET)
                    if doc["kind"] == "Deployment" or doc["kind"] == "Job":
                        consumed.update(item["key"] for item in secret["items"])
            for container in pod.get("initContainers", []) + pod.get("containers", []):
                for env in container.get("env", []):
                    if ref := env.get("valueFrom", {}).get("secretKeyRef"):
                        self.assertEqual(ref["name"], SECRET)
                        consumed.add(ref["key"])
                        if env["name"] == "RELAYHISTORY_PIPELINE_CONSUMER_SECRET":
                            search_keys[doc["metadata"]["name"]] = ref["key"]
        self.assertEqual(search_keys.pop("agent-relay-search-indexer"),
                         "RELAYHISTORY_PIPELINE_CONSUMER_SECRET")
        bootstrap, = search_keys
        self.assertTrue(bootstrap.startswith("agent-relay-search-indexer-bootstrap-"))
        self.assertEqual(search_keys[bootstrap], "search-owner-config")
        seed_keys = {"selfhost-bootstrap-token", "selfhost-setup-key", "selfhost-encryption-key",
                     "relaycast-internal-secret", "relaycast-workspace-bootstrap-secret",
                     "relaycontrol-introspect-secret", "session-read-api-secret",
                     "SUMMARY_MASTER_KEYS", "oidc-client-secret"}
        self.assertEqual(consumed, db_keys | seed_keys)


if __name__ == "__main__":
    unittest.main()
