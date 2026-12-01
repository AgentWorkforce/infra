#!/usr/bin/env python3
"""Unit cases for browser_signin.verdict (no browser, no Playwright).

    python3 -m unittest ci/agent-relay/okta-e2e/test_browser_signin.py
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from browser_signin import verdict  # noqa: E402

HOST = "relay.kind.agentrelay.com"
OTHER = {"name": "otherdom", "email": "x-otherdom@other-example.com", "expect": "control_refused"}
REFUSED = {"sessionStatus": 401, "finalHost": HOST, "callbacks": [["code", "state"]]}


class ControlRefusal(unittest.TestCase):
    def check(self, message):
        return verdict(OTHER, dict(REFUSED, siteMessage=message), HOST, "example.com")

    def test_exact_domain_refusal_passes(self):
        self.assertTrue(self.check("Accounts from other-example.com can't sign in here. Use your example.com account."))

    def test_generic_refusals_fail(self):
        for message in ("This account cannot sign in because the email is not verified.",
                        "You can't sign in here right now.", "Sign-in is not allowed.", None):
            self.assertFalse(self.check(message), message)

    def test_wrong_domains_fail(self):
        self.assertFalse(self.check("Accounts from evil.example can't sign in here. Use your example.com account."))
        self.assertFalse(self.check("Accounts from other-example.com can't sign in here. Use your other.example account."))

    def test_domain_case_is_ignored(self):
        message = "Accounts from other-example.com can't sign in here. Use your example.com account."
        self.assertTrue(verdict(OTHER, dict(REFUSED, siteMessage=message), HOST, "Example.com"))

    def test_no_code_from_okta_fails(self):
        result = dict(REFUSED, callbacks=[], siteMessage="Accounts from other-example.com can't sign in here. Use your example.com account.")
        self.assertFalse(verdict(OTHER, result, HOST, "example.com"))


class MemberAndOkta(unittest.TestCase):
    def test_member_needs_member_role_and_owner_only_denied(self):
        case = {"email": "m@example.com", "expect": "member"}
        good = {"sessionStatus": 200, "email": "M@example.com", "role": "member", "usageStatus": 403, "finalHost": HOST}
        self.assertTrue(verdict(case, good, HOST, "example.com"))
        self.assertFalse(verdict(case, dict(good, role="owner"), HOST, "example.com"))
        self.assertFalse(verdict(case, dict(good, email=None), HOST, "example.com"))
        self.assertFalse(verdict(case, dict(good, usageStatus=200), HOST, "example.com"))  # owner-only must be denied

    def test_okta_refusal_must_not_return_a_code(self):
        case = {"email": "o@example.com", "expect": "okta_refused"}
        stopped = {"sessionStatus": 401, "finalHost": "org.okta.com", "oktaMessage": "not assigned to the client application", "callbacks": []}
        self.assertTrue(verdict(case, stopped, HOST, "example.com"))
        self.assertFalse(verdict(case, dict(stopped, callbacks=[["code", "state"]]), HOST, "example.com"))


if __name__ == "__main__":
    unittest.main()
