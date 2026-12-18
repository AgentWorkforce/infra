"""Offline checks for the direct-read isolation and private adoption sequence."""
from pathlib import Path
import subprocess
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]


def render(*args):
    return subprocess.run(
        ["helm", "template", "ci", "charts/relaygate", "-n", "ci",
         "-f", "charts/relaygate/ci/default-values.yaml", *args],
        cwd=ROOT, text=True, capture_output=True,
    )


class PrivateAdoption(unittest.TestCase):
    def manifests(self, *args):
        result = render(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [d for d in yaml.safe_load_all(result.stdout) if d]

    def test_isolate_before_enabling_admin(self):
        normal = self.manifests()
        self.assertEqual(normal, self.manifests("--set", "privateAdoption=false"))
        self.assertFalse(any(d["kind"] == "NetworkPolicy" for d in normal))
        private = self.manifests("--set", "privateAdoption=true")
        policy, = [d for d in private if d["kind"] == "NetworkPolicy"]
        self.assertEqual([d for d in private if d != policy], normal)
        deploy, = [d for d in private if d["kind"] == "Deployment"]
        selector = deploy["spec"]["selector"]
        self.assertEqual(selector["matchLabels"]["app.kubernetes.io/instance"], "ci")
        self.assertEqual(selector["matchLabels"]["app.kubernetes.io/name"], "relaygate")
        self.assertEqual(policy["spec"], {"podSelector": selector, "policyTypes": ["Ingress"], "ingress": []})
        self.assertNotIn("RELAYGATE_ADMIN_TOKEN", str(private))
        enabled = self.manifests("--set", "privateAdoption=true", "--set", "secrets.adminToken.name=existing")
        self.assertIn(policy, enabled)
        self.assertIn("RELAYGATE_ADMIN_TOKEN", str(enabled))

    def test_invalid_modes_are_rejected(self):
        for scope in ("sessions", "all"):
            result = render("--set", "privateAdoption=true", "--set", "global.relaygate.gateOnly.enabled=true",
                            "--set", "global.relaygate.gateOnly.scope=" + scope)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("privateAdoption requires direct reads", result.stderr)
        result = render("--set-string", "privateAdoption=false")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("privateAdoption must be a boolean", result.stderr)


if __name__ == "__main__":
    unittest.main()
