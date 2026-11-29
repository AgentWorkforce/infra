"""Fake config and mocked clouds only: Azure operator custody and lifecycle."""
import contextlib
import datetime
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import tempfile
import types
import unittest
from unittest import mock


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parents[1] / "broker" / file)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


hydrate = module("azure_hydrate", "azure-hydrate.py")
provision = module("azure_provision", "azure-provision.py")
SECRET = "fake-parent-secret-not-for-the-broker"
TOKEN = "fake-ARM-token-that-must-not-be-returned"
KEY = "66666666-6666-4666-8666-666666666666"
CONFIG = {
    "version": 1,
    "applicationObjectId": "11111111-1111-4111-8111-111111111111",
    "clientId": "22222222-2222-4222-8222-222222222222",
    "principalId": "33333333-3333-4333-8333-333333333333",
    "tenantId": "44444444-4444-4444-8444-444444444444",
    "subscriptionId": "55555555-5555-4555-8555-555555555555",
    "awsAccountId": "123456789012",
    "awsRegion": "us-east-1",
    "awsAdminRoleArn": "arn:aws:iam::123456789012:role/example-azure-operator",
    "parameterName": "/example/dev/azure-operator",
}
VALUE = {key: CONFIG[key] for key in ("tenantId", "clientId", "principalId", "subscriptionId")} | {"clientSecret": SECRET, "expiresAt": "2099-11-29T06:23:40Z"}


def opener():
    result = mock.Mock()
    result.open.side_effect = [io.StringIO(json.dumps({"access_token": TOKEN})), io.StringIO(json.dumps({"subscriptionId": VALUE["subscriptionId"], "state": "Enabled"}))]
    return result


class ConfigTest(unittest.TestCase):
    def test_both_loaders_accept_fake_protected_config_and_reject_bad_fields(self):
        changes = [
            {"version": True}, {"version": 2}, {"tenantId": "not-a-uuid"},
            {"clientId": []}, {"awsAccountId": "123"}, {"awsRegion": "us-east-1 --profile other"},
            {"awsRegion": "https://example.invalid"},
            {"awsAdminRoleArn": "arn:aws:iam::999999999999:role/example-azure-operator"},
            {"awsAdminRoleArn": "arn:aws:iam::123456789012:user/example"},
            {"parameterName": "example/dev/secret"}, {"parameterName": "/example/secret,Other=path"},
            {"parameterName": "/aws/reserved"}, {"parameterName": "/ssm/reserved"},
            {"clientSecret": SECRET},
        ]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile.json"
            # Fake root ownership in unit tests, retaining actual file mode.
            real_fstat = os.fstat
            def root_stat(fd):
                actual = real_fstat(fd)
                return types.SimpleNamespace(st_uid=0, st_mode=actual.st_mode)
            for loaded in (hydrate, provision):
                with self.subTest(script=loaded.__name__), mock.patch.object(loaded.os, "fstat", side_effect=root_stat):
                    path.write_text(json.dumps(CONFIG)); path.chmod(0o600)
                    self.assertEqual(loaded.read_config(path), CONFIG)
                    for change in changes:
                        with self.subTest(change=change):
                            path.write_text(json.dumps(CONFIG | change))
                            with self.assertRaises((ValueError, RuntimeError, TypeError)):
                                loaded.read_config(path)
                    path.write_text(json.dumps({key: value for key, value in CONFIG.items() if key != "principalId"}))
                    with self.assertRaises(RuntimeError):
                        loaded.read_config(path)

    def test_both_loaders_refuse_nonroot_writable_and_symlink_configs(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile.json"
            path.write_text(json.dumps(CONFIG)); path.chmod(0o600)
            link = Path(directory) / "symlink.json"; link.symlink_to(path)
            for loaded in (hydrate, provision):
                with self.subTest(script=loaded.__name__):
                    with self.assertRaises(OSError):
                        loaded.read_config(link)
                    for owner, mode in ((1234, stat.S_IFREG | 0o600), (0, stat.S_IFREG | 0o620), (0, stat.S_IFREG | 0o602), (0, stat.S_IFDIR | 0o700)):
                        with mock.patch.object(loaded.os, "fstat", return_value=types.SimpleNamespace(st_uid=owner, st_mode=mode)):
                            with self.assertRaises(RuntimeError):
                                loaded.read_config(path)


class HydrationTest(unittest.TestCase):
    def responses(self, value=VALUE):
        return [{"Credentials": {"AccessKeyId": "fake", "SecretAccessKey": "fake", "SessionToken": "fake"}}, {"Parameter": {"Value": json.dumps(value), "Version": 1}}]

    def test_parent_secret_is_root_only_and_only_sanitized_status_reaches_broker(self):
        output = io.StringIO()
        with mock.patch.object(hydrate.os, "geteuid", return_value=0), mock.patch.object(hydrate, "read_config", return_value=CONFIG) as read, mock.patch.object(hydrate, "run", side_effect=self.responses()) as run, mock.patch.object(hydrate, "health", return_value={"ready": True, "checkedAt": "2098-01-01T00:00:00Z"}), mock.patch.object(hydrate.grp, "getgrnam", return_value=types.SimpleNamespace(gr_gid=123)), mock.patch.object(hydrate.os, "stat", return_value=types.SimpleNamespace(st_uid=0, st_mode=stat.S_IFDIR | 0o755)), mock.patch.object(hydrate.os, "unlink") as unlink, mock.patch.object(hydrate, "write_runtime") as write, contextlib.redirect_stdout(output):
            self.assertEqual(hydrate.main(), 0)
        read.assert_called_once_with("/etc/azure-operator/profile.json")
        self.assertEqual([call.args[0] for call in unlink.call_args_list], [hydrate.STATUS, hydrate.STATUS + ".new", hydrate.DESTINATION, hydrate.DESTINATION + ".new"])
        assume_args = run.call_args_list[0].args[0]
        self.assertEqual(assume_args[assume_args.index("--role-arn") + 1], CONFIG["awsAdminRoleArn"])
        inline = json.loads(assume_args[assume_args.index("--policy") + 1])
        expected_arn = "arn:aws:ssm:us-east-1:123456789012:parameter/example/dev/azure-operator"
        self.assertEqual(inline["Statement"][0]["Resource"], expected_arn)
        self.assertEqual(inline["Statement"][1]["Condition"]["StringEquals"], {"kms:ViaService": "ssm.us-east-1.amazonaws.com", "kms:EncryptionContext:PARAMETER_ARN": expected_arn})
        get_args = run.call_args_list[1].args[0]
        self.assertEqual(get_args[get_args.index("--name") + 1], CONFIG["parameterName"])
        self.assertEqual(write.call_args_list[0].args, (hydrate.DESTINATION, VALUE, 0, 0o600))
        status_call = write.call_args_list[1]
        self.assertEqual(status_call.args[0], hydrate.STATUS)
        self.assertEqual(status_call.args[2:], (123, 0o640))
        self.assertNotIn(SECRET, json.dumps(status_call.args[1]))
        self.assertNotIn(SECRET, output.getvalue())

    def test_failed_arm_check_removes_both_runtime_files_and_never_echoes_secret(self):
        error = io.StringIO()
        with mock.patch.object(hydrate.os, "geteuid", return_value=0), mock.patch.object(hydrate, "read_config", return_value=CONFIG), mock.patch.object(hydrate, "run", side_effect=self.responses()), mock.patch.object(hydrate, "health", side_effect=RuntimeError(SECRET)), mock.patch.object(hydrate.os, "unlink") as unlink, mock.patch.object(hydrate, "write_runtime") as write, contextlib.redirect_stderr(error):
            self.assertEqual(hydrate.main(), 1)
        self.assertEqual(write.call_count, 0)
        self.assertEqual([call.args[0] for call in unlink.call_args_list], [hydrate.STATUS, hydrate.STATUS + ".new", hydrate.DESTINATION, hydrate.DESTINATION + ".new", hydrate.DESTINATION, hydrate.DESTINATION + ".new", hydrate.STATUS, hydrate.STATUS + ".new"])
        self.assertNotIn(SECRET, error.getvalue())

    def test_invalid_config_invalidates_previous_state_before_reading_or_fetching(self):
        events = []
        def invalid(path):
            events.append("config"); raise RuntimeError(SECRET)
        with mock.patch.object(hydrate.os, "geteuid", return_value=0), mock.patch.object(hydrate, "read_config", side_effect=invalid), mock.patch.object(hydrate.os, "unlink", side_effect=lambda path: events.append(path)), mock.patch.object(hydrate, "run") as run, contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(hydrate.main(), 1)
        self.assertEqual(events[:5], [hydrate.STATUS, hydrate.STATUS + ".new", hydrate.DESTINATION, hydrate.DESTINATION + ".new", "config"])
        run.assert_not_called()

    def test_mismatched_or_expired_credentials_never_reach_arm_or_runtime(self):
        for changed in ({"tenantId": "99999999-9999-4999-8999-999999999999"}, {"clientId": "99999999-9999-4999-8999-999999999999"}, {"expiresAt": "2000-01-01T00:00:00Z"}):
            with self.subTest(changed=changed), mock.patch.object(hydrate.os, "geteuid", return_value=0), mock.patch.object(hydrate, "read_config", return_value=CONFIG), mock.patch.object(hydrate, "run", side_effect=self.responses(VALUE | changed)), mock.patch.object(hydrate, "health") as health, mock.patch.object(hydrate.os, "unlink"), mock.patch.object(hydrate, "write_runtime") as write, contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(hydrate.main(), 1)
            health.assert_not_called(); write.assert_not_called()

    def test_arm_health_uses_post_body_only_and_returns_no_token(self):
        cloud = opener()
        with mock.patch.object(hydrate.urllib.request, "build_opener", return_value=cloud):
            status = hydrate.health(VALUE)
        self.assertTrue(status["ready"])
        self.assertNotIn(SECRET, json.dumps(status)); self.assertNotIn(TOKEN, json.dumps(status))
        oauth_request = cloud.open.call_args_list[0].args[0]
        self.assertIn(SECRET, oauth_request.data.decode()); self.assertNotIn(SECRET, oauth_request.full_url)
        self.assertEqual(cloud.open.call_args_list[1].args[0].full_url, "https://management.azure.com/subscriptions/" + VALUE["subscriptionId"] + "?api-version=2022-12-01")

    def test_atomic_runtime_write_enforces_owner_mode_and_exclusive_tempfile(self):
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory) / "runtime.json")
            with mock.patch.object(hydrate.os, "fchown") as chown:
                hydrate.write_runtime(path, {"fake": "value"}, 0, 0o600)
            self.assertEqual(chown.call_args.args[1:], (0, 0))
            self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
            self.assertEqual(json.loads(Path(path).read_text()), {"fake": "value"})
            Path(path + ".new").write_text("existing")
            with self.assertRaises(FileExistsError):
                hydrate.write_runtime(path, {"changed": True}, 0, 0o600)
            self.assertEqual(json.loads(Path(path).read_text()), {"fake": "value"})


class ProvisioningTest(unittest.TestCase):
    def apply(self, failure=None, exists=False, wrong_identity=False, recovery="not-found", metadata_failure=False, metadata_empty=False):
        calls = []
        saved_inputs = []
        operation = {}
        def cloud(args):
            calls.append(args)
            if args[:3] == ["aws", "sts", "get-caller-identity"]:
                return {"Account": CONFIG["awsAccountId"]}
            if args[:3] == ["az", "account", "show"]:
                return {"id": CONFIG["subscriptionId"], "tenantId": CONFIG["tenantId"]}
            if args[:5] == ["az", "ad", "app", "credential", "list"]:
                if metadata_failure:
                    raise RuntimeError(SECRET)
                return [{"keyId": "77777777-7777-4777-8777-777777777777", "displayName": "unrelated-existing-key"},
                        {"keyId": "88888888-8888-4888-8888-888888888888", "displayName": operation["name"] + "-not-exact"}] + ([] if metadata_empty else [{"keyId": KEY, "displayName": operation["name"]}])
            if args[:3] == ["az", "ad", "app"]:
                return {"id": CONFIG["applicationObjectId"], "appId": "bad-client" if wrong_identity else CONFIG["clientId"]}
            if args[:3] == ["az", "ad", "sp"]:
                return {"id": CONFIG["principalId"], "appId": CONFIG["clientId"]}
            if args[:3] == ["az", "rest", "--method"]:
                url = args[args.index("--url") + 1]
                if url.endswith("/addPassword"):
                    body = json.loads(args[args.index("--body") + 1])["passwordCredential"]
                    operation.update({"name": body["displayName"], "expiry": body["endDateTime"]})
                    if failure == "create-timeout":
                        raise TimeoutError(SECRET)
                    if failure == "create-response":
                        return {"displayName": operation["name"]}
                    return {"keyId": KEY, "secretText": SECRET, "endDateTime": operation["expiry"]}
                if url.endswith("/removePassword"):
                    if failure == "remove-timeout":
                        raise TimeoutError(SECRET)
                    return None
            if args[:3] == ["aws", "ssm", "put-parameter"]:
                path = args[args.index("--cli-input-json") + 1].removeprefix("file://")
                saved_inputs.append({"doc": json.loads(Path(path).read_text()), "mode": stat.S_IMODE(os.stat(path).st_mode)})
                operation["credential"] = json.loads(saved_inputs[-1]["doc"]["Value"])
                if failure == "save":
                    raise TimeoutError(SECRET)
                if failure == "save-response":
                    return {}
                return {"Version": 1}
            raise AssertionError("unexpected mocked cloud command")
        def private_read(args, **unused):
            if args[:3] == ["aws", "ssm", "describe-parameters"]:
                return types.SimpleNamespace(returncode=0, stdout=json.dumps({"Parameters": [{"Name": CONFIG["parameterName"]}] if exists else []}))
            if args[:3] != ["aws", "ssm", "get-parameter"]:
                raise AssertionError("unexpected mocked private read")
            if recovery == "timeout":
                raise TimeoutError(SECRET)
            if recovery == "not-found":
                return types.SimpleNamespace(returncode=254, stdout="", stderr="An error occurred (ParameterNotFound) when calling the GetParameter operation: " + SECRET)
            if recovery == "malformed":
                return types.SimpleNamespace(returncode=0, stdout=SECRET, stderr="")
            stored = operation["credential"].copy()
            if recovery == "mismatch":
                stored.update({"credentialKeyId": "99999999-9999-4999-8999-999999999999", "clientId": "99999999-9999-4999-8999-999999999999"})
            if recovery == "same-key-mismatch":
                stored["clientSecret"] = "different-fake-secret"
            parameter = {"Name": CONFIG["parameterName"], "ARN": "arn:aws:ssm:us-east-1:123456789012:parameter/example/dev/azure-operator", "Type": "SecureString", "Version": 1, "Value": json.dumps(stored)}
            if recovery == "wrong-arn":
                parameter["ARN"] = "arn:aws:ssm:us-east-1:999999999999:parameter/example/dev/azure-operator"
            return types.SimpleNamespace(returncode=0, stdout=json.dumps({"Parameter": parameter}), stderr="")
        stdout, stderr = io.StringIO(), io.StringIO()
        argv = ["azure-provision.py", "apply", "--config", "/fake/operator-profile.json", "--aws-profile", "fake-admin"]
        arm = opener()
        if failure == "remove-timeout":
            arm.open.side_effect = TimeoutError(SECRET)
        with mock.patch.object(provision.sys, "argv", argv), mock.patch.object(provision, "read_config", return_value=CONFIG) as read, mock.patch.object(provision, "run", side_effect=cloud), mock.patch.object(provision.subprocess, "run", side_effect=private_read) as private_cloud, mock.patch.object(provision.urllib.request, "build_opener", return_value=arm), contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            result = provision.main()
        read.assert_called_once_with("/fake/operator-profile.json")
        self.assertNotIn(SECRET, stdout.getvalue() + stderr.getvalue() + json.dumps(calls))
        self.assertNotIn(TOKEN, stdout.getvalue() + stderr.getvalue() + json.dumps(calls))
        return result, calls, saved_inputs, private_cloud, stdout.getvalue(), stderr.getvalue()

    def removed_ids(self, calls):
        return [json.loads(args[args.index("--body") + 1])["keyId"] for args in calls if any(str(arg).endswith("/removePassword") for arg in args)]

    def test_append_one_year_save_is_private_and_never_overwrites(self):
        result, calls, saves, private_cloud, output, _ = self.apply()
        self.assertEqual(result, 0)
        self.assertEqual(json.loads(output)["parameter"], CONFIG["parameterName"])
        self.assertFalse(json.loads(output)["recovered"])
        self.assertEqual(saves[0]["mode"], 0o600)
        self.assertEqual(saves[0]["doc"]["Type"], "SecureString")
        self.assertNotIn("Overwrite", saves[0]["doc"])
        self.assertEqual(json.loads(saves[0]["doc"]["Value"])["clientSecret"], SECRET)
        created = next(args for args in calls if any(str(arg).endswith("/addPassword") for arg in args))
        body = json.loads(created[created.index("--body") + 1])["passwordCredential"]
        self.assertRegex(body["displayName"], r"^agentrelay-broker-[0-9a-f]{32}$")
        self.assertEqual(json.loads(output)["credentialDisplayName"], body["displayName"])
        expiry = datetime.datetime.fromisoformat(body["endDateTime"].replace("Z", "+00:00"))
        remaining = (expiry - datetime.datetime.now(datetime.timezone.utc)).total_seconds()
        self.assertTrue(365 * 86400 - 10 < remaining <= 365 * 86400)
        self.assertEqual(self.removed_ids(calls), [])
        self.assertIn("fake-admin", private_cloud.call_args.args[0])

    def test_existing_destination_or_mismatched_application_creates_nothing(self):
        for options in ({"exists": True}, {"wrong_identity": True}):
            with self.subTest(options=options):
                result, calls, saves, _, _, _ = self.apply(**options)
                self.assertEqual(result, 1); self.assertEqual(saves, [])
                self.assertFalse(any(any(str(arg).endswith("/addPassword") for arg in args) for args in calls))

    def test_ambiguous_graph_create_removes_only_exact_display_name_metadata_match(self):
        for failure in ("create-timeout", "create-response"):
            with self.subTest(failure=failure):
                result, calls, saves, private_cloud, _, error = self.apply(failure=failure)
                receipt = json.loads(error)
                self.assertEqual(result, 1); self.assertEqual(saves, [])
                self.assertEqual(self.removed_ids(calls), [KEY])
                self.assertTrue(receipt["newCredentialRemoved"])
                self.assertFalse(receipt["recoveryRequired"])
                self.assertEqual(receipt["credentialKeyIds"], [KEY])
                self.assertRegex(receipt["credentialDisplayName"], r"^agentrelay-broker-[0-9a-f]{32}$")
                metadata = next(args for args in calls if args[:5] == ["az", "ad", "app", "credential", "list"])
                self.assertEqual(metadata[metadata.index("--query") + 1], "[].{keyId:keyId,displayName:displayName}")
                self.assertNotIn("secretText", json.dumps(metadata))
                self.assertEqual(private_cloud.call_count, 1, "no SSM save or recovery was attempted")

    def test_unresolved_graph_create_records_unique_name_for_operator_recovery(self):
        for options in ({"metadata_failure": True}, {"metadata_empty": True}):
            with self.subTest(options=options):
                result, calls, _, _, _, error = self.apply(failure="create-timeout", **options)
                receipt = json.loads(error)
                self.assertEqual(result, 1); self.assertFalse(receipt["saved"])
                self.assertEqual(self.removed_ids(calls), [])
                self.assertTrue(receipt["recoveryRequired"])
                self.assertRegex(receipt["credentialDisplayName"], r"^agentrelay-broker-[0-9a-f]{32}$")

    def test_ambiguous_save_recovers_exact_stored_credential_without_rollback_or_repeating_put(self):
        for failure in ("save", "save-response"):
            with self.subTest(failure=failure):
                result, calls, saves, private_cloud, output, error = self.apply(failure=failure, recovery="match")
                self.assertEqual(result, 0); self.assertEqual(error, "")
                receipt = json.loads(output)
                self.assertTrue(receipt["saved"]); self.assertTrue(receipt["recovered"])
                self.assertEqual(receipt["credentialKeyId"], KEY)
                self.assertEqual(len(saves), 1)
                self.assertEqual(self.removed_ids(calls), [])
                self.assertEqual(private_cloud.call_args.args[0][:3], ["aws", "ssm", "get-parameter"])
                self.assertIn("--with-decryption", private_cloud.call_args.args[0])

    def test_different_stored_credential_confirms_rollback_is_safe_without_touching_parameter(self):
        result, calls, saves, private_cloud, _, error = self.apply(failure="save", recovery="mismatch")
        receipt = json.loads(error)
        self.assertEqual(result, 1); self.assertEqual(len(saves), 1)
        self.assertEqual(receipt["parameterCommitState"], "different-credential")
        self.assertFalse(receipt["saved"]); self.assertTrue(receipt["newCredentialRemoved"])
        self.assertFalse(receipt["recoveryRequired"])
        self.assertEqual(self.removed_ids(calls), [KEY])
        self.assertFalse(any("delete-parameter" in call.args[0] for call in private_cloud.call_args_list))

    def test_unknown_save_commit_preserves_new_key_and_requires_operator_recovery(self):
        for recovery in ("timeout", "not-found", "malformed", "wrong-arn", "same-key-mismatch"):
            with self.subTest(recovery=recovery):
                result, calls, _, _, output, error = self.apply(failure="save", recovery=recovery)
                receipt = json.loads(error)
                self.assertEqual(result, 1); self.assertEqual(output, "")
                self.assertIsNone(receipt["saved"])
                self.assertEqual(receipt["parameterCommitState"], "unknown")
                self.assertTrue(receipt["recoveryRequired"])
                self.assertEqual(receipt["credentialKeyId"], KEY)
                self.assertFalse(receipt["newCredentialRemoved"])
                self.assertEqual(self.removed_ids(calls), [])

    def test_failed_rollback_records_exact_key_and_name_without_claiming_cleanup(self):
        result, calls, _, _, _, error = self.apply(failure="remove-timeout")
        receipt = json.loads(error)
        self.assertEqual(result, 1)
        self.assertEqual(self.removed_ids(calls), [KEY])
        self.assertEqual(receipt["credentialKeyIds"], [KEY])
        self.assertEqual(receipt["removedCredentialKeyIds"], [])
        self.assertFalse(receipt["newCredentialRemoved"])
        self.assertTrue(receipt["recoveryRequired"])
        self.assertRegex(receipt["credentialDisplayName"], r"^agentrelay-broker-[0-9a-f]{32}$")

    def test_plan_uses_config_without_cloud_calls(self):
        output = io.StringIO()
        with mock.patch.object(provision.sys, "argv", ["azure-provision.py", "plan"]), mock.patch.object(provision, "read_config", return_value=CONFIG) as read, mock.patch.object(provision, "run") as cloud, contextlib.redirect_stdout(output):
            self.assertEqual(provision.main(), 0)
        read.assert_called_once_with("/etc/azure-operator/profile.json"); cloud.assert_not_called()
        self.assertEqual(json.loads(output.getvalue())["awsAccount"], CONFIG["awsAccountId"])


if __name__ == "__main__":
    unittest.main()
