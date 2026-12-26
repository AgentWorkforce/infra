"""selectedFeatures renders SELFHOST_FEATURES and refuses names Control does not know."""
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]


class ControlFeatures(unittest.TestCase):
    def render(self, selected, fail=None, session_shares=None, return_env=False, omit_share=False, null_share=False, null_enabled=False):
        v = yaml.safe_load((ROOT / "charts/relay-control/ci/default-values.yaml").read_text())
        v["selectedFeatures"] = selected
        if omit_share:
            v.pop("sessionShares", None)
        if null_share:
            v["sessionShares"] = None
        if null_enabled:
            v["sessionShares"] = {"enabled": None}
        if session_shares is not None:
            v["sessionShares"] = {"enabled": session_shares}
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder) / "values.yaml"
            p.write_text(yaml.safe_dump(v))
            r = subprocess.run(["helm", "template", "ci", str(ROOT / "charts/relay-control"), "-n", "ci", "-f", str(p)],
                               text=True, capture_output=True)
        if fail:
            self.assertNotEqual(r.returncode, 0)
            self.assertIn(fail, r.stderr)
            return None
        self.assertEqual(r.returncode, 0, r.stderr)
        for doc in yaml.safe_load_all(r.stdout):
            if doc and doc.get("kind") == "Deployment":
                api = next(c for c in doc["spec"]["template"]["spec"]["containers"] if c["name"] == "api")
                env = {e["name"]: e.get("value") for e in api["env"]}
                return env if return_env else env.get("SELFHOST_FEATURES")
        self.fail("no Control Deployment rendered")

    def test_events_shim_renders(self):
        self.assertEqual(self.render(["events_shim"]), "events_shim")
        self.assertEqual(self.render(["usage", "usage_people", "events_shim"]), "usage,usage_people,events_shim")

    def test_teams_renders(self):
        self.assertEqual(self.render(["teams"]), "teams")
        self.assertEqual(self.render(["usage", "launch", "flows", "teams"]), "usage,launch,flows,teams")

    def test_assistants_is_opt_in(self):
        self.assertEqual(self.render(["assistants"]), "assistants")
        self.assertEqual(self.render(["connect", "assistants"]), "connect,assistants")
        self.assertNotIn("assistants", self.render(["usage", "connect"]))

    def test_share_and_connect_default_off(self):
        default_env = self.render(None, return_env=True)
        self.assertNotIn("SESSION_SHARES_ENABLED", default_env)
        self.assertNotIn("SELFHOST_FEATURES", default_env)
        managed_default = self.render(["usage", "usage_people"], return_env=True)
        self.assertEqual(managed_default["SELFHOST_FEATURES"], "usage,usage_people")
        self.assertNotIn("SESSION_SHARES_ENABLED", managed_default)
        self.assertEqual(self.render(None, session_shares=True, return_env=True)["SESSION_SHARES_ENABLED"], "true")
        self.assertEqual(self.render(["connect"]), "connect")
        self.assertEqual(self.render(["connect"], session_shares=True, return_env=True)["SELFHOST_FEATURES"], "connect")
        self.render(None, session_shares="yes", fail="sessionShares.enabled must be a boolean")
        self.render(["session_shares"], fail="unknown optional component")

    def test_legacy_share_value_missing_or_null_stays_off(self):
        for setting in ({"omit_share": True}, {"null_share": True}, {"null_enabled": True}):
            with self.subTest(setting=setting):
                env = self.render(None, return_env=True, **setting)
                self.assertNotIn("SESSION_SHARES_ENABLED", env)

    def test_core_and_null(self):
        self.assertEqual(self.render([]), "")
        self.assertIsNone(self.render(None))

    def test_refusals(self):
        self.render(["events-shim"], fail="unknown optional component")
        self.render(["events_shim", "events_shim"], fail="must not contain duplicates")


if __name__ == "__main__":
    unittest.main()
