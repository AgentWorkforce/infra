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
        self.assertIn("| auth | `module.pipeline.module.queue.aws_sqs_queue.events` |", output)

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
