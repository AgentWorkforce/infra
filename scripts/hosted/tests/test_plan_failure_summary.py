"""Check that public plan failure summaries omit private diagnostic fields."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


REPORT = Path(__file__).resolve().parents[1] / "summarize-plan-failure.py"


class PlanFailureSummary(unittest.TestCase):
    def render(self, diagnostics=(), stderr=""):
        with tempfile.TemporaryDirectory() as directory:
            stream = Path(directory) / "plan.jsonl"
            error = Path(directory) / "plan.err"
            events = [
                json.dumps({"type": "diagnostic", "diagnostic": {"severity": "error", **diagnostic}})
                for diagnostic in diagnostics
            ]
            stream.write_text("\n".join(["private-non-json-canary", *events]), encoding="utf-8")
            error.write_text(stderr, encoding="utf-8")
            result = subprocess.run(
                [sys.executable, "-I", str(REPORT), str(stream), str(error)],
                check=True,
                capture_output=True,
                text=True,
            )
        self.assertNotIn("canary", result.stdout)
        return result.stdout

    def test_resource_block_context(self):
        output = self.render([{
            "summary": "Cannot import non-existent remote object",
            "detail": "private-detail-canary",
            "snippet": {"context": 'data "aws_sqs_queue" "events"', "code": "private-code-canary"},
        }])
        self.assertIn("| import | `data.aws_sqs_queue.events` |", output)

    def test_nested_instances_with_escaped_keys(self):
        key = json.dumps('private-key-canary"\\]')
        output = self.render([{
            "summary": "AccessDenied",
            "address": f"module.pipeline[{key}].module.queue[1].aws_sqs_queue.events[{key}]",
        }])
        self.assertIn("| provider auth | `module.pipeline.module.queue.aws_sqs_queue.events` |", output)

    def test_auth_uses_only_the_structured_diagnostic_heading_for_backend(self):
        cases = [
            ("Error refreshing state", "backend state auth"),
            ("Error acquiring the state lock", "backend lock auth"),
            ("Error unlocking state", "backend lock auth"),
        ]
        for heading, category in cases:
            with self.subTest(heading=heading):
                output = self.render([{"summary": heading, "detail": "AccessDenied private-state-canary"}])
                self.assertIn(f"| {category} | `unavailable` |", output)

    def test_provider_configuration_auth_without_resource_address(self):
        output = self.render([{
            "summary": "Error configuring Terraform AWS Provider",
            "detail": "InvalidClientTokenId private-provider-canary",
        }])
        self.assertIn("| provider auth | `unavailable` |", output)

    def test_private_provider_configuration_address_supplies_only_classification(self):
        cases = [
            ('provider["registry.terraform.io/hashicorp/aws"]', "provider auth"),
            ('module.child["private-key-canary"].provider["registry.opentofu.org/hashicorp/aws"].private_alias', "provider auth"),
            ('provider["registry.terraform.io/hashicorp/aws"]invalid', "auth"),
            ('provider["registry.terraform.io/hashicorp/google"].private_alias', "auth"),
        ]
        for address, category in cases:
            with self.subTest(address=address):
                output = self.render([{
                    "summary": "Retrieving AWS account details: validating credentials",
                    "detail": "InvalidClientTokenId private-provider-canary",
                    "address": address,
                }])
                self.assertIn(f"| {category} | `unavailable` |", output)
                self.assertNotIn("registry.", output)
                self.assertNotIn("private_alias", output)

    def test_auth_without_layer_evidence_stays_generic(self):
        for heading in (None, "Retrieving AWS account details: validating credentials"):
            with self.subTest(heading=heading):
                output = self.render([{
                    "summary": heading,
                    "detail": "operation error S3: HeadObject, status code: 403 private-ambiguous-canary",
                }])
                self.assertIn("| auth | `unavailable` |", output)
                self.assertNotIn("backend state auth", output)
                self.assertNotIn("provider auth", output)

    def test_init_workspace_listing_auth_is_backend_state(self):
        output = self.render(stderr=(
            "│ Error: Failed to get existing workspaces: Unable to list objects\n"
            "│ operation error S3: ListObjectsV2, status code: 403 private-workspace-canary\n"
        ))
        self.assertIn("| backend state auth | `unavailable` |", output)
        self.assertNotIn("| auth |", output)

    def test_stderr_keeps_auth_in_its_own_diagnostic(self):
        output = self.render(stderr=(
            "│ Warning: Error refreshing state private-warning-canary\n"
            "│ AccessDenied private-warning-details-canary\n"
            "│ Error: Error acquiring the state lock\n"
            "│ ConditionalCheckFailedException private-contention-canary\n"
            "│ Error: Permission denied private-ambiguous-canary\n"
            "│ Error: Error loading state: status code: 403 private-state-canary\n"
            "│ Error: Configuring Terraform AWS Provider\n"
            "│ ExpiredToken private-provider-canary\n"
        ))
        self.assertIn("| state lock | `unavailable` |", output)
        self.assertIn("| auth | `unavailable` |", output)
        self.assertIn("| backend state auth | `unavailable` |", output)
        self.assertIn("| provider auth | `unavailable` |", output)
        self.assertNotIn("| backend lock auth |", output)

    def test_rejects_an_invalid_address(self):
        output = self.render([{"summary": "provider failed", "address": "aws_sqs_queue.events\nprivate-address-canary"}])
        self.assertIn("| provider | `unavailable` |", output)

    def test_plain_stderr_fallback_with_only_a_warning(self):
        output = self.render(
            [{"severity": "warning", "summary": "AccessDenied private-warning-canary"}],
            "Error acquiring the state lock\nprivate-lock-canary",
        )
        self.assertIn("| state lock | `unavailable` |", output)
        self.assertNotIn("| auth |", output)


if __name__ == "__main__":
    unittest.main()
