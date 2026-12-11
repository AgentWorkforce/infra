import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
import select
import subprocess
import sys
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
        expected = {
            ("agentrelay-dev", "154551280135", "new", "administrator"),
            ("agentrelay-prod", "786098391924", "existing", "administrator"),
            ("agentrelay-staging", "299324001577", "new", "administrator"),
            ("m5lxqm2osk-dev", "805532413586", "new", "administrator"),
            ("m5lxqm2osk-staging", "822999269219", "new", "administrator"),
            ("pippen-mgmt", "904260146565", "new", "read_only"),
            ("pippen-tooling", "537987988201", "new", "administrator"),
            ("relaycast-dev", "564612156107", "new", "administrator"),
            ("sandbox-aa-manual", "466396287358", "new", "administrator"),
            ("sandbox-automation-resources", "380254366376", "new", "administrator"),
            ("sessions-dev", "500268966557", "source", "administrator"),
            ("sessions-prod", "941433935742", "new", "administrator"),
        }
        self.assertEqual({tuple(row[key] for key in ("profile", "account_id", "provision", "access_level")) for row in self.data["accounts"]}, expected)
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
            source_key = "credential_source" if row["provision"] == "source" else "source_profile"
            self.assertEqual(set(section), {"role_arn", source_key, "role_session_name", "duration_seconds", "region"})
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

    def test_local_fragment_cannot_override_lane_defaults(self):
        for section in ("default", "profile instance"):
            with self.subTest(section=section), self.assertRaisesRegex(ValueError, "setup_owned_section_in_local_fragment"):
                profiles.candidates(self.data, self.config, "[" + section + "]\nregion=us-west-2\n")

    def test_config_only_profiles_survive_the_next_lane_regeneration(self):
        active, local = profiles.candidates(self.data, self.config + self.legacy + "\n[sso-session old-login]\nsso_region=us-east-1\n", "")
        regenerated = profiles.parse(self.config + "\n" + local)
        self.assertEqual(dict(regenerated["profile 786098391924"]), dict(profiles.parse(self.legacy)["profile 786098391924"]))
        self.assertEqual(regenerated["sso-session old-login"]["sso_region"], "us-east-1")
        self.assertIn(self.legacy, active)

    def test_correct_account_with_wrong_role_cannot_prove_access(self):
        accounts = {row["profile"]: row["account_id"] for row in self.data["accounts"]}
        accounts["default"] = "500268966557"
        def wrong_role(argv, **kwargs):
            account = accounts[argv[argv.index("--profile") + 1]]
            return type("Result", (), {"returncode": 0, "stdout": json.dumps({"Account": account, "Arn": "arn:aws:sts::" + account + ":assumed-role/other-operator/session"})})()
        with patch.dict("os.environ", {"AWS_EC2_METADATA_DISABLED": "false"}), patch.object(profiles.subprocess, "run", side_effect=wrong_role), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "access_incomplete_no_install"):
                profiles.verify(self.data, self.config + profiles.render(self.data))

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

    def test_only_sandbox_accounts_name_the_reviewed_boundary(self):
        bounded = {row["profile"] for row in self.data["accounts"] if "permissions_boundary" in row}
        self.assertEqual(bounded, {"sandbox-aa-manual", "sandbox-automation-resources"})
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "manifest.json"
            for profile, boundary in (("sandbox-aa-manual", "AdministratorAccess"), ("agentrelay-prod", "pippen-agent-session-boundary")):
                changed = copy.deepcopy(self.data)
                next(row for row in changed["accounts"] if row["profile"] == profile)["permissions_boundary"] = boundary
                path.write_text(json.dumps(changed))
                with self.subTest(profile=profile), self.assertRaisesRegex(ValueError, "invalid_permissions_boundary"):
                    profiles.inventory(path)

    def test_wrong_account_or_ambient_credentials_cannot_prove_access(self):
        checked = []
        stripped = {
            "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_SECURITY_TOKEN",
            "AWS_PROFILE", "AWS_DEFAULT_PROFILE", "AWS_ROLE_ARN", "AWS_WEB_IDENTITY_TOKEN_FILE",
            "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", "AWS_CONTAINER_CREDENTIALS_FULL_URI",
            "AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_STS", "AWS_EC2_METADATA_SERVICE_ENDPOINT",
            "AWS_EC2_METADATA_SERVICE_ENDPOINT_MODE", "AWS_EC2_METADATA_DISABLED",
        }
        def fake_run(argv, **kwargs):
            env = kwargs["env"]
            for name in stripped:
                self.assertNotIn(name, env)
            self.assertEqual(env["AWS_IGNORE_CONFIGURED_ENDPOINT_URLS"], "true")
            self.assertEqual(Path(env["AWS_SHARED_CREDENTIALS_FILE"]).read_text(), "")
            checked.append(argv[argv.index("--profile") + 1])
            return type("Result", (), {"returncode": 0, "stdout": '{"Account":"000000000000", "Arn":"wrong"}'})()
        seeded = {name: "do-not-use" for name in stripped}
        seeded["AWS_EC2_METADATA_DISABLED"] = "false"
        with patch.dict("os.environ", seeded), patch.object(profiles.subprocess, "run", side_effect=fake_run), contextlib.redirect_stdout(io.StringIO()) as output:
            with self.assertRaisesRegex(ValueError, "access_incomplete_no_install"):
                profiles.verify(self.data, self.config + profiles.render(self.data))
        self.assertEqual(len(checked), 13)
        self.assertNotIn("do-not-use", output.getvalue())
        self.assertNotIn("000000000000", output.getvalue())

    def test_disabled_metadata_refuses_before_any_identity_request(self):
        with patch.dict("os.environ", {"AWS_EC2_METADATA_DISABLED": "TRUE"}), patch.object(profiles.subprocess, "run") as request:
            with self.assertRaisesRegex(ValueError, "instance_metadata_disabled"):
                profiles.verify(self.data, self.config)
        request.assert_not_called()

    def test_second_write_failure_restores_existing_files_and_absence(self):
        for local_exists in (True, False):
            with self.subTest(local_exists=local_exists), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                config, local = root / "config", root / "config.local"
                config.write_text(self.config)
                if local_exists:
                    local.write_text(self.legacy)
                originals = {config: self.config, local: self.legacy if local_exists else ""}
                actual_atomic = profiles.atomic
                def fail_second(path, text):
                    if path == config and text == "updated-config":
                        raise OSError("simulated config replacement failure")
                    return actual_atomic(path, text)
                with patch.object(profiles, "atomic", side_effect=fail_second):
                    with self.assertRaisesRegex(ValueError, "install_failed_restored_originals"):
                        profiles.install_configs(originals, config, local, "updated-config", "updated-local", {config: True, local: local_exists})
                self.assertEqual(config.read_text(), self.config)
                self.assertEqual(local.exists(), local_exists)
                if local_exists:
                    self.assertEqual(local.read_text(), self.legacy)
                self.assertEqual(config.with_name("config.before-org-access").read_text(), self.config)

    def test_shared_lock_serializes_another_writer_without_losing_its_update(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / "config"
            config.write_text("original\n")
            writer = """import fcntl,pathlib,sys
p=pathlib.Path(sys.argv[1]);lock=(p/'.operator-profiles.lock').open('a')
print('waiting',flush=True);fcntl.flock(lock,fcntl.LOCK_EX)
c=p/'config';c.write_text(c.read_text()+'other-writer\\n')
"""
            process = None
            try:
                with profiles.config_lock(root):
                    process = subprocess.Popen([sys.executable, "-c", writer, str(root)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
                    self.assertEqual(process.stdout.readline().strip(), "waiting")
                    self.assertEqual(select.select([process.stdout], [], [], 0.1)[0], [])
                    self.assertEqual(config.read_text(), "original\n")
                    profiles.atomic(config, "installed\n")
                process.communicate(timeout=5)
                self.assertEqual(process.returncode, 0)
                self.assertEqual(config.read_text(), "installed\nother-writer\n")
            finally:
                if process and process.poll() is None:
                    process.kill()
                    process.communicate()

    def test_atomic_writer_preserves_private_mode_and_refuses_symlink(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config"
            profiles.atomic(path, "first")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            profiles.atomic(path, "replacement")
            self.assertEqual(path.read_text(), "replacement")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            link = Path(directory) / "link"
            link.symlink_to(path)
            with self.assertRaisesRegex(ValueError, "symlink_config_refused"):
                profiles.atomic(link, "overwritten")
            self.assertEqual(path.read_text(), "replacement")


if __name__ == "__main__":
    unittest.main()
