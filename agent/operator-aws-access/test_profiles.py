import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("profiles", Path(__file__).with_name("profiles.py"))
profiles = importlib.util.module_from_spec(spec)
spec.loader.exec_module(profiles)


class ProfilesTests(unittest.TestCase):
    def setUp(self):
        self.data = profiles.inventory(Path(__file__).with_name("environments.json"))
        self.config = "[default]\nrole_arn = " + self.data["source_admin_role_arn"] + "\ncredential_source = Ec2InstanceMetadata\n\n[profile instance]\nregion = us-west-2\n"
        self.legacy = "[profile 786098391924]\nsource_profile = default\nrole_arn = arn:aws:iam::786098391924:role/layered-infra-ops\n"

    def test_scope_is_twelve_unique_active_accounts_with_ten_new_roles(self):
        self.assertEqual(len(self.data["accounts"]), 12)
        self.assertEqual(sum(row["provision"] == "new" for row in self.data["accounts"]), 10)
        self.assertEqual(sum(row["provision"] == "existing" for row in self.data["accounts"]), 1)
        management = next(row for row in self.data["accounts"] if row["profile"] == "pippen-mgmt")
        self.assertEqual(management["access_level"], "read_only")
        self.assertEqual(sum(row["provision"] == "new" and row["access_level"] == "administrator" for row in self.data["accounts"]), 9)

    def test_render_has_no_host_direct_trust_or_static_credentials(self):
        result = profiles.parse(profiles.render(self.data))
        for row in self.data["accounts"]:
            section = result["profile " + row["profile"]]
            self.assertEqual(section["duration_seconds"], "3600")
            if row["provision"] == "source":
                self.assertEqual(section["credential_source"], "Ec2InstanceMetadata")
                self.assertEqual(section["role_arn"], self.data["source_admin_role_arn"])
            else:
                self.assertEqual(section["source_profile"], "default")
                self.assertEqual(section["role_arn"], "arn:aws:iam::" + row["account_id"] + ":role/layered-infra-ops")
            self.assertFalse(any("access_key" in name for name in section))

    def test_preserves_legacy_profile_and_replaces_only_managed_block(self):
        current, local = profiles.candidates(self.data, self.config + self.legacy, self.legacy)
        self.assertIn(self.legacy, current)
        self.assertIn(self.legacy, local)
        again, local_again = profiles.candidates(self.data, current, local)
        self.assertEqual(current, again)
        self.assertEqual(local, local_again)

    def test_refuses_profile_collision_and_wrong_source(self):
        with self.assertRaisesRegex(ValueError, "profile_collision"):
            profiles.candidates(self.data, self.config + "[profile sessions-prod]\nregion=us-east-1\n", "")
        with self.assertRaisesRegex(ValueError, "default_source_role_mismatch"):
            profiles.candidates(self.data, self.config.replace("admin-infra", "infra"), "")

    def test_refuses_ambiguous_markers(self):
        for text in (profiles.BEGIN, profiles.END, profiles.BEGIN + profiles.BEGIN + profiles.END):
            with self.assertRaises(ValueError):
                profiles.outside_block(text)

    def test_refuses_duplicate_accounts_and_wildcard_source(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "manifest.json"
            duplicate = copy.deepcopy(self.data)
            duplicate["accounts"][1]["account_id"] = duplicate["accounts"][0]["account_id"]
            path.write_text(json.dumps(duplicate))
            with self.assertRaises(ValueError):
                profiles.inventory(path)
            duplicate = copy.deepcopy(self.data)
            duplicate["source_admin_role_arn"] += "*"
            path.write_text(json.dumps(duplicate))
            with self.assertRaises(ValueError):
                profiles.inventory(path)

    def test_wrong_account_or_ambient_credentials_cannot_prove_access(self):
        checked = []
        def fake_run(argv, **kwargs):
            env = kwargs["env"]
            self.assertNotIn("AWS_ACCESS_KEY_ID", env)
            self.assertNotIn("AWS_SECRET_ACCESS_KEY", env)
            self.assertNotIn("AWS_SESSION_TOKEN", env)
            self.assertNotIn("AWS_ENDPOINT_URL_STS", env)
            self.assertEqual(env["AWS_IGNORE_CONFIGURED_ENDPOINT_URLS"], "true")
            self.assertEqual(Path(env["AWS_SHARED_CREDENTIALS_FILE"]).read_text(), "")
            checked.append(argv[argv.index("--profile") + 1])
            return type("Result", (), {"returncode": 0, "stdout": '{"Account":"000000000000", "Arn":"wrong"}'})()
        with patch.dict("os.environ", {"AWS_ACCESS_KEY_ID": "do-not-use", "AWS_SESSION_TOKEN": "do-not-use", "AWS_ENDPOINT_URL_STS": "https://wrong.example"}), patch.object(profiles.subprocess, "run", side_effect=fake_run), contextlib.redirect_stdout(io.StringIO()) as output:
            with self.assertRaisesRegex(ValueError, "access_incomplete_no_install"):
                profiles.verify(self.data, self.config + profiles.render(self.data))
        self.assertEqual(len(checked), 13)
        self.assertNotIn("do-not-use", output.getvalue())
        self.assertNotIn("000000000000", output.getvalue())

    def test_atomic_writer_preserves_private_mode_and_refuses_symlink(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config"
            profiles.atomic(path, "first")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            link = Path(directory) / "link"
            link.symlink_to(path)
            with self.assertRaisesRegex(ValueError, "symlink_config_refused"):
                profiles.atomic(link, "overwritten")
            self.assertEqual(path.read_text(), "first")


if __name__ == "__main__":
    unittest.main()
