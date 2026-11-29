"""No cloud calls: verify parent-secret custody and sanitized health lifecycle."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import types
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("azure_hydrate", Path(__file__).resolve().parents[1] / "broker" / "azure-hydrate.py")
hydrate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hydrate)

SECRET = "fake-parent-secret-not-for-the-broker"
VALUE = {"tenantId": "6969e79f-d754-45ac-b4e4-ae5366b16ccb", "clientId": "a544ef3e-421e-4cd9-981a-448552cef01f", "principalId": "b9ccd17e-1c9c-47ae-9eeb-9ffab313376d", "subscriptionId": "a5f39ad9-0259-4d39-b758-d95fbbdd3939", "clientSecret": SECRET, "expiresAt": "2099-11-29T06:23:40Z"}


class HydrationTest(unittest.TestCase):
    def test_parent_secret_is_root_only_and_only_sanitized_status_reaches_broker(self):
        responses = [{"Credentials": {"AccessKeyId": "fake", "SecretAccessKey": "fake", "SessionToken": "fake"}}, {"Parameter": {"Value": json.dumps(VALUE), "Version": 1}}]
        output = io.StringIO()
        with mock.patch.object(hydrate.os, "geteuid", return_value=0), mock.patch.object(hydrate, "run", side_effect=responses), mock.patch.object(hydrate, "health", return_value={"ready": True, "checkedAt": "2098-01-01T00:00:00Z"}), mock.patch.object(hydrate.grp, "getgrnam", return_value=types.SimpleNamespace(gr_gid=123)), mock.patch.object(hydrate.os, "stat", return_value=types.SimpleNamespace(st_uid=0, st_mode=0o755)), mock.patch.object(hydrate.os, "unlink") as unlink, mock.patch.object(hydrate, "write_runtime") as write, contextlib.redirect_stdout(output):
            self.assertEqual(hydrate.main(), 0)
        self.assertEqual([call.args[0] for call in unlink.call_args_list], [hydrate.STATUS, hydrate.STATUS + ".new", hydrate.DESTINATION, hydrate.DESTINATION + ".new"])
        self.assertEqual(write.call_args_list[0].args, (hydrate.DESTINATION, VALUE, 0, 0o600))
        status_call = write.call_args_list[1]
        self.assertEqual(status_call.args[0], hydrate.STATUS)
        self.assertEqual(status_call.args[2:], (123, 0o640))
        self.assertNotIn(SECRET, json.dumps(status_call.args[1]))
        self.assertNotIn(SECRET, output.getvalue())

    def test_failed_arm_check_removes_both_runtime_files_and_never_echoes_secret(self):
        responses = [{"Credentials": {"AccessKeyId": "fake", "SecretAccessKey": "fake", "SessionToken": "fake"}}, {"Parameter": {"Value": json.dumps(VALUE), "Version": 1}}]
        error = io.StringIO()
        with mock.patch.object(hydrate.os, "geteuid", return_value=0), mock.patch.object(hydrate, "run", side_effect=responses), mock.patch.object(hydrate, "health", side_effect=RuntimeError(SECRET)), mock.patch.object(hydrate.os, "unlink") as unlink, mock.patch.object(hydrate, "write_runtime") as write, contextlib.redirect_stderr(error):
            self.assertEqual(hydrate.main(), 1)
        self.assertEqual(write.call_count, 0)
        self.assertEqual([call.args[0] for call in unlink.call_args_list], [hydrate.STATUS, hydrate.STATUS + ".new", hydrate.DESTINATION, hydrate.DESTINATION + ".new", hydrate.DESTINATION, hydrate.DESTINATION + ".new", hydrate.STATUS, hydrate.STATUS + ".new"])
        self.assertNotIn(SECRET, error.getvalue())

    def test_arm_health_uses_parent_secret_in_post_body_only_and_returns_no_token(self):
        token = "fake-ARM-token-that-must-not-be-returned"
        opener = mock.Mock()
        opener.open.side_effect = [io.StringIO(json.dumps({"access_token": token})), io.StringIO(json.dumps({"subscriptionId": VALUE["subscriptionId"], "state": "Enabled"}))]
        with mock.patch.object(hydrate.urllib.request, "build_opener", return_value=opener):
            status = hydrate.health(VALUE)
        self.assertTrue(status["ready"])
        self.assertNotIn(SECRET, json.dumps(status))
        self.assertNotIn(token, json.dumps(status))
        oauth_request = opener.open.call_args_list[0].args[0]
        self.assertIn(SECRET, oauth_request.data.decode())
        self.assertNotIn(SECRET, oauth_request.full_url)
        self.assertEqual(opener.open.call_args_list[1].args[0].full_url, "https://management.azure.com/subscriptions/" + VALUE["subscriptionId"] + "?api-version=2022-12-01")


if __name__ == "__main__":
    unittest.main()
