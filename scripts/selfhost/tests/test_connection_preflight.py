"""Offline fixed-probe transport checks; no cloud, cluster or DB connections."""
import copy
from contextlib import nullcontext
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

SELFHOST = Path(__file__).resolve().parents[1]
ROOT = SELFHOST.parents[1]
spec = importlib.util.spec_from_file_location("connection_preflight", SELFHOST / "ci_connection_preflight.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
CANONICAL = SELFHOST / "connection-preflight/control095.job.json"


def manifest():
    job = json.loads(CANONICAL.read_text())
    runner = job["spec"]["template"]["spec"]["containers"][0]["command"][2]
    return {
        "version": 1, "kind": m.KIND, "namespace": "agent-relay-staging",
        "job_name": job["metadata"]["name"],
        "job_sha256": hashlib.sha256(CANONICAL.read_bytes()).hexdigest(),
        "runner_sha256": hashlib.sha256(runner.encode()).hexdigest(),
        "image": job["spec"]["template"]["spec"]["containers"][0]["image"],
        "secret": "agent-relay-staging", "ca": "rds-ca", "account": "299324001577",
        "region": "us-west-2", "database_instance": "agent-relay-staging-pg",
        "database_host": "agent-relay-staging-pg.clu8a8gkemp8.us-west-2.rds.amazonaws.com",
        "database_port": 5432,
    }


def fixture(path):
    env = path / "env"
    env.mkdir()
    (env / "diagnostic.json").write_text(json.dumps(manifest()))
    (env / "job.json").write_bytes(CANONICAL.read_bytes())
    return env


def good_result():
    return {
        "check": "control095_effective_connection", "ok": True,
        **{key: True for key in m.RESULT_FLAGS},
        "migration_timeouts_ms": {"lock_timeout": 1000, "statement_timeout": 10000,
                                 "transaction_timeout": 30000},
        **{key: False for key in ("ddl_executed", "advisory_lock_requested",
                                 "ledger_read", "apply_authorized")},
    }


class PreflightTest(unittest.TestCase):
    def test_reviewed_artifact_hashes(self):
        value = manifest()
        self.assertEqual(value["runner_sha256"],
                         "e6ac678fc9d64c2cac91138aeeb1c0dabc680233d56601988847d847b896c195")
        self.assertEqual(value["job_sha256"],
                         "f0a81cb4ca9176ca0cad3d5b94843d3c531c9e56ef0d3fa77f554f110cb618d2")
        with tempfile.TemporaryDirectory() as directory:
            m.validate(fixture(Path(directory)))

    def test_only_canonical_job_enters_deterministic_bundle(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            env = fixture(root)
            (env / "job.json").write_text("UNTRUSTED CALLER JOB MUST NOT ENTER BUNDLE")
            (env / "arbitrary.sh").write_text("not included")
            one, two = root / "one.tgz", root / "two.tgz"
            self.assertEqual(m.bundle(env, ROOT, one), m.bundle(env, ROOT, two))
            self.assertEqual(one.read_bytes(), two.read_bytes())
            with tarfile.open(one) as archive:
                self.assertEqual(set(archive.getnames()), {
                    "env/diagnostic.json", "env/job.json",
                    "infra/scripts/selfhost/ci-deploy.sh",
                    "infra/scripts/selfhost/ci_connection_preflight.py"})
                self.assertEqual(archive.extractfile("env/job.json").read(), CANONICAL.read_bytes())
                entry = archive.extractfile("infra/scripts/selfhost/ci-deploy.sh").read()
                self.assertIn(b"explicit diagnostic mode required", entry)
                self.assertNotIn(b"helm", entry)
                self.assertNotIn(b"snapshot", entry)

    def test_wrong_modes_never_read_inputs_or_invoke_tools(self):
        for mode in (None, "", "apply", "plan", "rollback", "diagnostic", "connection-preflight "):
            with self.subTest(mode=mode), patch.dict(os.environ, {}, clear=True), patch.object(m, "validate") as read:
                if mode is not None:
                    os.environ["MODE"] = mode
                with self.assertRaises(ValueError):
                    m.run(Path("/must-not-read"))
                read.assert_not_called()
            env = dict(os.environ)
            if mode is None:
                env.pop("MODE", None)
            else:
                env["MODE"] = mode
            result = subprocess.run(["bash", str(SELFHOST / "connection-preflight-entry.sh"),
                                     "connection-preflight", "/must-not-read"], env=env,
                                    capture_output=True)
            self.assertEqual(result.returncode, 2)
            self.assertIn(b"explicit diagnostic mode required", result.stderr)
        for argument in ("", "plan", "apply", "rollback", "unknown"):
            result = subprocess.run(
                ["bash", str(SELFHOST / "connection-preflight-entry.sh"), argument, "/must-not-read"],
                env={**os.environ, "MODE": "connection-preflight"}, capture_output=True)
            self.assertEqual(result.returncode, 2)

    def test_workflow_has_only_manual_main_first_attempt_and_shared_apply_lock(self):
        import yaml
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-connection-preflight.yml").read_text())
        triggers = workflow.get("on", workflow.get(True))
        self.assertEqual(set(triggers), {"workflow_call"})
        self.assertEqual(workflow["permissions"], {"contents": "read", "id-token": "write"})
        jobs = workflow["jobs"]
        self.assertEqual(set(jobs), {"connection-preflight"})
        job = jobs["connection-preflight"]
        self.assertEqual(job["if"],
                         "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main' && github.run_attempt == 1")
        self.assertEqual(job["concurrency"], {
            "group": "ci-deploy-" + "$" + "{{ inputs.project }}", "cancel-in-progress": False})
        self.assertEqual(job["environment"], "$" + "{{ inputs.approval-environment }}")
        steps = job["steps"]
        start = next(step["run"] for step in steps if step.get("name") == "Execute exactly one diagnostic build")
        self.assertIn("MODE=connection-preflight", start)
        self.assertNotIn("MODE=apply", start)
        check = next(step["run"] for step in steps
                     if step.get("name") == "Validate pinned inputs and build diagnostic-only bundle")
        for required in ("agentrelay-staging-deploy-apply", "agentrelay-staging",
                         "arn:aws:iam::299324001577:role/agentrelay-staging-deploy-github-apply"):
            self.assertIn(required, check)

    def test_manifest_and_job_policy_cannot_be_loosened_by_rehashing(self):
        mutations = [
            lambda j: j["spec"].update(backoffLimit=1),
            lambda j: j["spec"].update(activeDeadlineSeconds=3600),
            lambda j: j["spec"]["template"]["spec"].update(automountServiceAccountToken=True),
            lambda j: j["spec"]["template"]["spec"]["containers"][0]["env"].append(
                {"name": "PGHOST", "value": "alternate"}),
            lambda j: j["spec"]["template"]["spec"]["containers"][0]["securityContext"].update(
                allowPrivilegeEscalation=True),
            lambda j: j["spec"]["template"]["spec"]["volumes"].append(
                {"name": "host", "hostPath": {"path": "/"}}),
        ]
        for mutate in mutations:
            with tempfile.TemporaryDirectory() as directory:
                env = fixture(Path(directory))
                job = json.loads(CANONICAL.read_text())
                mutate(job)
                data = json.dumps(job).encode()
                (env / "job.json").write_bytes(data)
                value = manifest()
                value["job_sha256"] = hashlib.sha256(data).hexdigest()
                (env / "diagnostic.json").write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    m.validate(env)

    def test_manifest_unknown_target_or_fields_refused(self):
        for field, value in (("namespace", "production"), ("account", "000000000000"),
                             ("database_host", "proxy.example"), ("command", "arbitrary")):
            with tempfile.TemporaryDirectory() as directory:
                env = fixture(Path(directory))
                data = manifest()
                data[field] = value
                (env / "diagnostic.json").write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    m.validate(env)

    def test_result_requires_every_fact_and_never_preserves_extra_output(self):
        value = good_result()
        value["sensitive_extra"] = "SHOULD_NOT_APPEAR"
        self.assertNotIn("SHOULD_NOT_APPEAR", json.dumps(m.valid_result(value)))
        for key in (*m.RESULT_FLAGS, "ok"):
            value = good_result()
            value[key] = False
            with self.assertRaises(ValueError):
                m.valid_result(value)
        for number in (0, -1, 1001, True, "1000"):
            value = good_result()
            value["migration_timeouts_ms"]["lock_timeout"] = number
            with self.assertRaises(ValueError):
                m.valid_result(value)

    def drive(self, root, *, changed=False, uncertain=False, mutate_pod=False, old_job=False, progress=None):
        value = manifest()
        job = json.loads(CANONICAL.read_text())
        calls, metadata_reads = [], 0
        pod = {"metadata": {"name": "owned-probe-pod",
                           "ownerReferences": [{"kind": "Job", "uid": "owned-job-uid",
                                                "controller": True}]},
               "spec": copy.deepcopy(job["spec"]["template"]["spec"])}
        if mutate_pod:
            pod["spec"]["containers"][0]["env"].append({"name": "PGHOST", "value": "other"})
        pod["spec"]["volumes"][1]["configMap"]["defaultMode"] = 420

        def metadata(*args):
            nonlocal metadata_reads
            metadata_reads += 1
            return {"uid": "resource-uid", "resourceVersion":
                    "2" if changed and metadata_reads > 2 else "1"}

        def invoke(args, **kwargs):
            nonlocal metadata_reads
            calls.append(args)
            if args[0] == "aws":
                if args[1] == "sts":
                    return b"299324001577\n"
                return json.dumps({"DBInstances": [{
                    "Endpoint": {"Address": value["database_host"], "Port": 5432},
                    "Engine": "postgres", "EngineVersion": "17.9",
                    "DBInstanceStatus": "available"}]}).encode()
            op = args[3]
            if op == "get" and "--ignore-not-found" in args:
                return b"job/already-exists" if old_job else b""
            if op == "create":
                self.assertEqual(kwargs["data"], CANONICAL.read_bytes())
                if uncertain:
                    raise subprocess.TimeoutExpired("redacted", 20)
                return b'{"metadata":{"uid":"owned-job-uid"}}'
            if op == "wait":
                return b""
            if op == "get" and args[4] == "job":
                return json.dumps({"metadata": {"uid": "owned-job-uid",
                    "name": value["job_name"], "namespace": value["namespace"]},
                    "spec": job["spec"], "status": {"succeeded": 1}}).encode()
            if op == "get" and args[4] == "pods":
                return json.dumps({"items": [pod]}).encode()
            if op == "logs":
                return json.dumps(good_result()).encode()
            raise AssertionError("unexpected operation")

        with patch.object(m, "invoke", side_effect=invoke), patch.object(
                m, "metadata", side_effect=metadata), patch.dict(
                os.environ, {"MODE": "connection-preflight"}):
            try:
                return m.run(root, progress), calls
            except Exception as error:
                return error, calls

    def test_success_is_one_create_with_metadata_parity_and_no_deployment(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fixture(root)
            report, calls = self.drive(root)
            self.assertIsInstance(report, dict)
            self.assertTrue(report["input_stability_observed"])
            self.assertFalse(report["future_migration_authorized"])
            self.assertEqual(sum(a[3:4] == ["create"] for a in calls if a[0] == "kubectl"), 1)
            self.assertFalse(any(any(x in a for x in ("delete", "apply", "patch", "helm", "snapshot"))
                                 for a in calls))

    def test_admitted_configmap_default_and_no_extra_args(self):
        job = json.loads(CANONICAL.read_text())
        pod = {"metadata": {"ownerReferences": [{"kind": "Job", "uid": "uid", "controller": True}]},
               "spec": copy.deepcopy(job["spec"]["template"]["spec"])}
        pod["spec"]["volumes"][1]["configMap"]["defaultMode"] = 420
        m.admitted_pod(job, pod, "uid")
        for change in ("mode", "args"):
            value = copy.deepcopy(pod)
            if change == "mode":
                value["spec"]["volumes"][1]["configMap"]["defaultMode"] = 511
            else:
                value["spec"]["containers"][0]["args"] = ["extra"]
            with self.assertRaises(ValueError):
                m.admitted_pod(job, value, "uid")

    def test_metadata_requires_server_side_partial_object_no_fallback_or_annotations(self):
        from unittest.mock import MagicMock
        for kind in ("PartialObjectMetadata", "Secret"):
            opener = MagicMock()
            response = opener.open.return_value.__enter__.return_value
            response.status = 200
            payload = {
                "apiVersion": "meta.k8s.io/v1", "kind": kind,
                "metadata": {"uid": "resource-uid", "resourceVersion": "123",
                             "annotations": {"private": "MUST_NOT_OUTPUT"}}}
            if kind == "Secret":
                payload["data"] = {"private": "MUST_NOT_OUTPUT"}
            response.read.return_value = json.dumps(payload).encode()
            with patch.object(m, "metadata_proxy", return_value=nullcontext("http://127.0.0.1:1234")), \
                    patch.object(m.urllib.request, "build_opener", return_value=opener):
                if kind == "Secret":
                    with self.assertRaises(ValueError):
                        m.metadata("agent-relay-staging", "secret", "agent-relay-staging")
                else:
                    self.assertEqual(m.metadata("agent-relay-staging", "secret", "agent-relay-staging"),
                                     {"uid": "resource-uid", "resourceVersion": "123"})
            request = opener.open.call_args[0][0]
            self.assertEqual(request.get_header("Accept"),
                             "application/json;as=PartialObjectMetadata;g=meta.k8s.io;v=v1")
            self.assertEqual(opener.open.call_count, 1)

    def test_metadata_proxy_is_loopback_restricted_and_always_cleaned_up(self):
        from unittest.mock import MagicMock
        for fail in (False, True):
            with tempfile.TemporaryFile() as output:
                output.write(b"Starting to serve on 127.0.0.1:32123\n")
                output.seek(0)
                process = MagicMock(stdout=output)
                with patch.object(m.subprocess, "Popen", return_value=process) as start:
                    try:
                        with m.metadata_proxy() as origin:
                            self.assertEqual(origin, "http://127.0.0.1:32123")
                            if fail:
                                raise ValueError("fixture failure")
                    except ValueError:
                        self.assertTrue(fail)
                arguments = start.call_args[0][0]
                self.assertIn("--address=127.0.0.1", arguments)
                self.assertIn("--port=0", arguments)
                self.assertIn("--reject-methods=POST,PUT,PATCH,DELETE", arguments)
                self.assertTrue(any(a.startswith("--accept-paths=^/api/v1/namespaces/agent-relay-staging/")
                                    for a in arguments))
                process.terminate.assert_called_once()
                process.wait.assert_called_once_with(timeout=3)

    def test_fetched_report_is_required_and_bound_to_descriptor(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            env = fixture(root)
            report, _ = self.drive(root)
            out = root / "report"
            out.mkdir()
            (out / "log.txt").write_text(m.LOG_RECEIPT)
            with self.assertRaises(ValueError):
                m.verify_report(env, out)
            (out / "connection-preflight.json").write_text(json.dumps(report))
            m.verify_report(env, out)
            for change in ("diagnostic", "ok", "scope", "probe"):
                value = copy.deepcopy(report)
                if change == "diagnostic":
                    value["diagnostic"]["job_sha256"] = "f" * 64
                elif change == "ok":
                    value["ok"] = False
                elif change == "scope":
                    value["future_migration_authorized"] = True
                else:
                    value["probe"]["verified_tls"] = False
                (out / "connection-preflight.json").write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    m.verify_report(env, out)

    def test_rotation_admission_drift_uncertain_create_and_existing_job_never_retry(self):
        for options in ({"changed": True}, {"mutate_pod": True}, {"uncertain": True}, {"old_job": True}):
            with self.subTest(options=options), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                fixture(root)
                error, calls = self.drive(root, **options)
                self.assertIsInstance(error, Exception)
                creates = sum(a[3:4] == ["create"] for a in calls if a[0] == "kubectl")
                self.assertEqual(creates, 0 if options.get("old_job") else 1)
                self.assertFalse(any("delete" in a or "patch" in a for a in calls))

    def test_success_writes_shared_transport_receipt_without_raw_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with patch.object(sys, "argv", ["probe", "run", str(root)]), \
                    patch.object(m, "run", return_value={"ok": True}), \
                    patch.dict(os.environ, {"REPORT_DIR": str(root / "report")}):
                self.assertEqual(m.main(), 0)
            self.assertEqual(json.loads((root / "report/connection-preflight.json").read_text()),
                             {"ok": True})
            self.assertIn("future migration is not authorized", (root / "report/log.txt").read_text())

    def test_failure_progress_retains_only_safe_stage_and_known_uid(self):
        for uncertain in (True, False):
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                fixture(root)
                progress = m.Progress(root / "report")
                error, _ = self.drive(root, uncertain=uncertain, mutate_pod=not uncertain,
                                      progress=progress)
                self.assertIsInstance(error, Exception)
                progress.failed()
                value = json.loads((root / "report/connection-preflight-progress.json").read_text())
                self.assertEqual(value["outcome"], "failed")
                self.assertEqual(value["stage"], "create" if uncertain else "admission")
                self.assertTrue(value["job_create_attempted"])
                self.assertTrue(value["no_retry"])
                self.assertFalse(value["future_migration_authorized"])
                if uncertain:
                    self.assertNotIn("job_uid", value)
                else:
                    self.assertEqual(value["job_uid"], "owned-job-uid")
                with self.assertRaises(ValueError):
                    progress("unexpected raw exception")


if __name__ == "__main__":
    unittest.main()
