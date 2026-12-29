"""Production connection-only transport under fake AWS, Kubernetes and pg clients."""
import copy
import hashlib
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

SELFHOST = Path(__file__).resolve().parents[1]
ROOT = SELFHOST.parents[1]
sys.path.insert(0, str(SELFHOST))
import ci_connection_prod as m


ACCOUNT = "100000000001"
ACCOUNT_SHA = hashlib.sha256(ACCOUNT.encode()).hexdigest()
BUILD = {"MODE": m.MODE, "CI_DEPLOY_PROJECT_MODE": "apply", "CI_DEPLOY_NAME": "example-deploy",
         "CI_DEPLOY_CLUSTER": "example-namespace", "AWS_DEFAULT_REGION": "us-west-2",
         "CI_DEPLOY_BUCKET": "example-deploy-" + ACCOUNT}


RESOURCES = {"namespace": "example-namespace", "secret": "example-secret", "ca": "example-ca"}


def canonical(purpose):
    return SELFHOST / ("connection-prod/" + purpose + ".job.json")


def fixture(root, purpose, dirname="env"):
    directory = root / dirname
    directory.mkdir()
    (directory / "diagnostic.json").write_text(json.dumps(m.descriptor(purpose, RESOURCES)))
    (directory / "job.json").write_bytes(canonical(purpose).read_bytes())
    return directory


UID = "abcde123-4567-4321-9843-0123456789ab"


def result(stage):
    return {"check": "control_connection", "ok": stage == "complete", "stage": stage,
            "retry_authorized": False, "api_promotion_authorized": False}


class ConnectionTest(unittest.TestCase):
    def setUp(self):
        def digest(*parts):
            return hashlib.sha256(json.dumps(parts, separators=(",", ":")).encode()).hexdigest()
        # Production names are never fixtures. Refuse these values before substituting test-only pins.
        with self.assertRaises(ValueError):
            m.descriptor("preflight", RESOURCES)
        self.enterContext(patch.object(m, "RESOURCE_SHA", digest(*RESOURCES.values())))
        self.enterContext(patch.object(m, "BUILD_SHA", digest(BUILD["CI_DEPLOY_NAME"], BUILD["CI_DEPLOY_CLUSTER"])))
        for purpose, policy in m.POLICIES.items():
            job_hash = hashlib.sha256(canonical(purpose).read_bytes()).hexdigest()
            self.assertNotEqual(job_hash, policy["job_sha256"])
            self.enterContext(patch.dict(policy, {"job_sha256": job_hash}))

    def test_probe(self):
        completed = subprocess.run(["node", str(SELFHOST / "tests/connection-prod.cjs")],
                                   timeout=15, capture_output=True, check=True)
        self.assertEqual(completed.stdout, b"all probe checks passed\n")

    def test_fixed_bundle_and_input_rejection(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            directory = fixture(root, "preflight", "preflight")
            output = root / "probe.tgz"
            self.assertEqual(m.bundle(directory, ROOT, output), m.bundle(directory, ROOT, output))
            with tarfile.open(output) as bundle:
                self.assertEqual(len(bundle.getnames()), 5)
                self.assertFalse(any("ledger" in name for name in bundle.getnames()))
                command = json.load(bundle.extractfile("env/job.json"))["spec"]["template"]["spec"]["containers"][0]["command"]
                self.assertEqual(command, ["node", "-e", (SELFHOST / "connection-prod/probe.cjs").read_text()])
            path = directory / "diagnostic.json"
            original = json.loads(path.read_text())
            for key in (*original, "sql", "command"):
                path.write_text(json.dumps({**original, key: "other"}))
                with self.assertRaises(ValueError):
                    m.bundle(directory, ROOT, output)
            path.write_text(json.dumps(original))
            (directory / "job.json").write_bytes(b"{}")
            with self.assertRaises(ValueError):
                m.validate(directory)

    def test_strict_output(self):
        for stage in m.FAILURES:
            self.assertEqual(m.valid_result(result(stage), False), result(stage))
            with self.assertRaises(ValueError):
                m.valid_result(result(stage))
        for value in (result("private"), result("complete"),
                      dict(result("tls"), error="private"), dict(result("tls"), ok=0)):
            with self.assertRaises(ValueError):
                m.valid_result(value, False)

    def test_wrong_modes_refuse_before_input_or_tools(self):
        for mode in (None, "", "apply", "rollback", "connection-preflight", "prod-ledger-preflight"):
            with patch.dict(os.environ, {}, clear=True), patch.object(m, "validate") as read:
                if mode is not None:
                    os.environ["MODE"] = mode
                with self.assertRaises(ValueError):
                    m.run(Path("/must-not-read"))
                read.assert_not_called()
            env = dict(os.environ)
            env["MODE"] = mode or ""
            child = subprocess.run(["bash", str(SELFHOST / "connection-prod-entry.sh"),
                                    m.MODE, "/must-not-read"], env=env, capture_output=True)
            self.assertEqual(child.returncode, 2)
        child = subprocess.run(["bash", str(SELFHOST / "connection-prod-entry.sh"),
                                "apply", "/must-not-read"],
                               env={**os.environ, "MODE": m.MODE}, capture_output=True)
        self.assertEqual(child.returncode, 2)

    def drive(self, root, purpose, completion="complete", uncertain=False, rotate=False):

        job = json.loads(canonical(purpose).read_text())
        calls = []
        ok = completion == "complete"
        pod = {"metadata": {"name": "connection-pod", "ownerReferences": [
            {"kind": "Job", "uid": "abcde123-4567-4321-9843-0123456789ab", "controller": True}]},
            "spec": copy.deepcopy(job["spec"]["template"]["spec"])}
        pod["metadata"]["namespace"] = "example-namespace"
        pod["status"] = {"phase": "Succeeded" if ok else "Failed", "containerStatuses": [
            {"name": "connection-check", "restartCount": 0, "state": {"terminated": {"exitCode": 0 if ok else 1}}}]}
        pod["spec"]["volumes"][1]["configMap"]["defaultMode"] = 420

        def invoke(args, **kwargs):
            calls.append(args)
            if args[:2] == ["aws", "sts"]:
                return json.dumps({"Account": ACCOUNT, "Arn": f"arn:aws:sts::{ACCOUNT}:assumed-role/example-deploy-build-apply/test"}).encode()
            if args == ["kubectl", "config", "current-context"]:
                return f"arn:aws:eks:us-west-2:{ACCOUNT}:cluster/example-namespace".encode()
            self.assertEqual(args[:3], ["kubectl", "-n", "example-namespace"])
            if "--ignore-not-found" in args:
                return b""
            if args[3] == "create":
                if uncertain:
                    raise subprocess.TimeoutExpired("private error", 20)
                return b'{"metadata":{"uid":"abcde123-4567-4321-9843-0123456789ab"}}'
            if args[3] == "wait":
                if not ok:
                    raise ValueError("wait deadline")
                return b""
            if args[3:5] == ["get", "job"]:
                return json.dumps({"metadata": {**job["metadata"], "uid": "abcde123-4567-4321-9843-0123456789ab"},
                                   "spec": job["spec"], "status": {"succeeded" if ok else "failed": 1,
                                   "conditions": [{"type": "Complete" if ok else "Failed", "status": "True"}]}}).encode()
            if args[3:5] == ["get", "pods"]:
                return json.dumps({"items": [pod]}).encode()
            if args[3] == "logs":
                self.assertEqual(args[-2:], ["-c", "connection-check"])
                return json.dumps(result(completion)).encode()
            raise AssertionError("unexpected operation")

        progress = m.t.Progress(root / "report", kind=m.KIND, prefix="connection-preflight")
        before = {"uid": "resource-uid", "resourceVersion": "1"}
        after = dict(before, resourceVersion="2") if rotate else before
        with patch.object(m.t, "invoke", side_effect=invoke), patch.object(m, "metadata",
                side_effect=[before, before, before, after]), patch.dict(
                    os.environ, BUILD), patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
            try:
                return m.run(root, progress), calls
            except Exception as error:
                progress.failed()
                return error, calls

    def test_controller_receipt_and_failed_job_before_ttl(self):
        for stage, uncertain in (("complete", False), ("authentication", False), ("private", False), ("tls", True)):
            with tempfile.TemporaryDirectory() as tmp, patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                root = Path(tmp)
                env = fixture(root, "preflight")
                report, calls = self.drive(root, "preflight", stage, uncertain)
                self.assertEqual(sum(a[3:4] == ["create"] for a in calls), 1)
                self.assertFalse(any("delete" in a or "patch" in a or "helm" in a for a in calls))
                out = root / "report"
                if stage == "complete":
                    self.assertIsInstance(report, dict)
                    (out / "connection-preflight.json").write_text(json.dumps(report))
                    (out / "log.txt").write_text(m.LOG_RECEIPT)
                    progress = json.loads((out / "connection-preflight-progress.json").read_text())
                    progress.update(outcome="completed", stage="completed")
                    (out / "connection-preflight-progress.json").write_text(json.dumps(progress))
                    m.receipt(env, out)
                else:
                    self.assertIsInstance(report, Exception)
                    with self.assertRaises(ValueError):
                        m.receipt(env, out)
                receipt = json.loads((root / "connection-receipt.json").read_text())
                self.assertEqual(receipt["probe_stage"], "unclassified" if uncertain or stage == "private" else stage)
                self.assertEqual(receipt["ok"], stage == "complete")
                self.assertEqual(receipt["metadata_revalidated"], not uncertain and stage != "private")
                self.assertFalse(receipt["retry_authorized"])
                self.assertNotIn("private", json.dumps(receipt))
                self.assertEqual(receipt["job_uid"], None if uncertain else UID)

    def test_failed_probe_requires_matching_metadata_for_attribution(self):
        for rotate in (True, False):
            with self.subTest(rotate=rotate), tempfile.TemporaryDirectory() as tmp, patch.dict(
                    m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                root = Path(tmp)
                env = fixture(root, "preflight")
                report, _ = self.drive(root, "preflight", "authentication", rotate=rotate)
                self.assertIsInstance(report, ValueError)
                with self.assertRaises(ValueError):
                    m.receipt(env, root / "report")
                receipt = json.loads((root / "connection-receipt.json").read_text())
                self.assertEqual(receipt["probe_stage"], "authentication")
                self.assertEqual(receipt["controller_stage"], "metadata_after" if rotate else "probe_result")
                self.assertEqual(receipt["metadata_revalidated"], not rotate)
                self.assertFalse(receipt["ok"])

    def test_wrong_identity_and_non_production_metadata_never_contact_cluster(self):
        good = {"Account": ACCOUNT, "Arn": f"arn:aws:sts::{ACCOUNT}:assumed-role/example-deploy-build-apply/test"}
        with patch.dict(os.environ, BUILD), patch.object(m.t, "invoke") as invoke:
            manifest = dict(m.TARGET, account_sha256=ACCOUNT_SHA)
            for key in ("CI_DEPLOY_PROJECT_MODE", "CI_DEPLOY_NAME", "CI_DEPLOY_CLUSTER", "AWS_DEFAULT_REGION"):
                with patch.dict(os.environ, {key: "other"}), self.assertRaises(ValueError):
                    m.verify_build(manifest)
            invoke.assert_not_called()
            for reject in (dict(good, Account="100000000002"), dict(good, Arn="other")):
                invoke.return_value = json.dumps(reject).encode()
                with self.assertRaises(ValueError):
                    m.verify_build(manifest)
            invoke.side_effect = [json.dumps(good).encode(), b"other-cluster"]
            with self.assertRaises(ValueError):
                m.verify_build(manifest)
        with patch.object(m, "metadata_proxy") as proxy:
            for key in RESOURCES:
                with self.assertRaises(ValueError):
                    m.metadata(dict(RESOURCES, **{key: "wrong"}), "secret")
            proxy.assert_not_called()

    @unittest.skipUnless(shutil.which("sha256sum"), "GitHub runner uses sha256sum")
    def test_paired_caller_gate(self):
        import yaml
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-connection-prod.yml").read_text())
        step = workflow["jobs"]["verify-caller"]["steps"][0]
        sha = "c" * 40
        gate = step["run"]
        self.assertIn("github.repository_owner_id", step["env"]["CALLER_IDS"])
        self.assertIn("github.repository_id", step["env"]["CALLER_IDS"])
        self.assertEqual(step["env"]["WORKFLOW_REF"], "${{ job.workflow_ref }}")
        for digest, value in (("81b87e252bac6bd59043c284d9fce8b4c7689914fe6294614e74589a2fb11332", "1:2"),
                              ("795a3443aeda3fa29620383be6f8953ca3e90cff48f6a35bcaf39a5883e80fa2", "example/site")):
            self.assertIn(digest, gate)
            gate = gate.replace(digest, hashlib.sha256(value.encode()).hexdigest())
        bindings = {"APPROVAL_ENV": "example-env", "AWS_REGION_INPUT": "example-region",
                    "PROJECT": "example-project", "ROLE": "example-role", "BUCKET": "example-bucket",
                    "LOG_GROUP_INPUT": "example-log-group"}
        gate = gate.replace("5056df696bd614f118d53e059ae99309dcdcbb2e0031bbe994757540bf64dfa7", hashlib.sha256(
            json.dumps(list(bindings.values()), separators=(",", ":")).encode()).hexdigest())
        for purpose in ("preflight",):
            base = dict(**bindings, PATH=os.environ["PATH"], CALLER_IDS="1:2", CALLER_REPO="example/site",
                        CALLER_REF=f"example/site/.github/workflows/prod-control-connection.yml@refs/heads/main",
                        CALLER_SHA="a" * 40, GITHUB_SHA="a" * 40, WORKFLOW_SHA=sha, TOOLS_REF=sha,
                        WORKFLOW_REF=f"AgentWorkforce/infra/.github/workflows/selfhost-ci-connection-prod.yml@{sha}",
                        DIAGNOSTIC_DIR=f"environments/example-env/diagnostics/control-connection/{purpose}")
            def status(**changes):
                return subprocess.run(["bash", "-c", gate], env={**base, **changes}, timeout=10).returncode
            self.assertEqual(status(), 0)
            for key in set(base) - {"PATH"}:
                self.assertNotEqual(status(**{key: "other"}), 0)
            other = "reconciliation" if purpose == "preflight" else "preflight"
            self.assertNotEqual(status(DIAGNOSTIC_DIR=base["DIAGNOSTIC_DIR"].replace(purpose, other)), 0)
            self.assertNotEqual(status(WORKFLOW_REF=base["WORKFLOW_REF"].replace(sha, "main")), 0)

    def test_workflow_manual_main_first_attempt_shared_lock_fixed_paths(self):
        import yaml
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-connection-prod.yml").read_text())
        self.assertEqual(set(workflow.get("on", workflow.get(True))), {"workflow_call"})
        job = workflow["jobs"]["connection-preflight"]
        self.assertEqual(job["if"], "github.event_name == 'workflow_dispatch' && "
                         "github.ref == 'refs/heads/main' && github.run_attempt == 1")
        self.assertEqual(job["concurrency"], {"group": "ci-deploy-${{ inputs.project }}",
                                            "cancel-in-progress": False})
        self.assertEqual(job["environment"], "${{ inputs.approval-environment }}")
        self.assertEqual(job["needs"], "verify-caller")
        self.assertEqual(workflow["jobs"]["verify-caller"]["permissions"], {})
        commands = "\n".join(step.get("run", "") for j in workflow["jobs"].values() for step in j["steps"])
        checkout, = [step for step in job["steps"] if step.get("with", {}).get("path") == "tools"]
        self.assertEqual(checkout["with"]["ref"], "${{ job.workflow_sha }}")
        bundle, = [step for step in job["steps"] if step.get("id") == "bundle"]
        self.assertEqual(bundle["env"]["WORKFLOW_SHA"], "${{ job.workflow_sha }}")
        self.assertEqual(bundle["env"]["TOOLS_REF"], "${{ inputs.tools-ref }}")
        self.assertLess(commands.index('[ "$TOOLS_REF" = "$WORKFLOW_SHA" ]'),
                        commands.index("ci_connection_prod.py bundle"))
        self.assertIn("MODE=prod-connection-preflight", commands)
        self.assertIn("ci_connection_prod.py verify-report", commands)
        self.assertIn("diagnostics/control-connection/preflight", commands)
        self.assertNotIn("reconciliation", commands)
        self.assertNotIn("MODE=apply", commands)
        self.assertIn('[ ! -L "site/$DIAGNOSTIC_DIR/diagnostic.json" ]', bundle["run"])
        self.assertIn('realpath "site/$DIAGNOSTIC_DIR/diagnostic.json"', bundle["run"])
        execute, = [step for step in job["steps"] if "ci-deploy-run.sh start" in step.get("run", "")]
        guard = execute["run"].split("tools/scripts/selfhost/ci-deploy-run.sh start")[0]
        self.assertIn('gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/main"', guard)
        self.assertIn("unset GH_TOKEN", guard)
        for main, ok in (("a"*40, True), ("b"*40, False), ("", False)):
            result = subprocess.run(["bash", "-c", 'gh() { printf %s "$REMOTE"; }\n' + guard],
                                    env=dict(REMOTE=main, GITHUB_SHA="a"*40, GITHUB_REPOSITORY="example/test"),
                                    timeout=5)
            self.assertEqual(result.returncode == 0, ok)


if __name__ == "__main__":
    unittest.main()
