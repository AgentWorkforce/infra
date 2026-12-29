"""Fixed ledger-only workflow contracts, with cloud/cluster calls mocked."""
import copy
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
sys.path.insert(0, str(SELFHOST))
import ci_ledger_0179 as m


def canonical(purpose):
    return SELFHOST / ("ledger-0179/" + purpose + ".job.json")


def fixture(root, purpose, dirname="env"):
    directory = root / dirname
    directory.mkdir()
    (directory / "diagnostic.json").write_text(json.dumps(m.descriptor(purpose)))
    (directory / "job.json").write_bytes(canonical(purpose).read_bytes())
    return directory


def result(completion="not_applied"):
    return {
        "check": "control_ledger_reconciliation", "ok": True, "target_match": True,
        "tls_verified": True, "primary_pg17": True, "read_only": True,
        "classification_only": True, "sql_sha256": m.SQL_SHA, "completion": completion,
        "baseline_matches": 170, "pending_count": 1 if completion == "not_applied" else 0,
        "new_matches": 0 if completion == "not_applied" else 1,
        "new_names_exact_match": True, "unexpected_states": 0,
        "retry_authorized": False, "api_promotion_authorized": False,
    }


class LedgerTest(unittest.TestCase):
    def test_exact_existing_runner_sql_and_only_preflight_name_delta(self):
        before = json.loads(canonical("reconciliation").read_text())
        after = json.loads(canonical("preflight").read_text())
        before["metadata"]["name"] = after["metadata"]["name"]
        self.assertEqual(before, after)
        import base64, re
        for purpose in m.POLICIES:
            data = canonical(purpose).read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(), m.POLICIES[purpose]["job_sha256"])
            job = json.loads(data)
            runner = job["spec"]["template"]["spec"]["containers"][0]["command"][2]
            self.assertEqual(hashlib.sha256(runner.encode()).hexdigest(), m.RUNNER_SHA)
            encoded = re.search(r'const SQL=Buffer.from\("([A-Za-z0-9+/=]+)","base64"\)', runner)[1]
            self.assertEqual(hashlib.sha256(base64.b64decode(encoded)).hexdigest(), m.SQL_SHA)

    def test_embedded_classifier(self):
        # Only run the pure classifier. Never read a pod credential or open a connection.
        for purpose in m.POLICIES:
            runner = json.loads(canonical(purpose).read_text())["spec"]["template"]["spec"]["containers"][0]["command"][2]
            body = runner[runner.index("const EXPECTED_NEW_FILES"):runner.index("module.exports={EXPECTED_NEW_FILES")]
            subprocess.run(["node", "-e", body + """
const assert = require("node:assert/strict");
const baseline = {state:"baseline_match",files:"170",exceptions:null};
const pending = {state:"pending",files:"1",exceptions:["0179_approval_preference_shadow.sql"]};
assert.equal(classifyRows([baseline,pending]).completion, "not_applied");
assert.equal(classifyRows([{...pending,state:"already_applied"},baseline]).completion, "fully_applied");
for (const state of ["missing_baseline","extra","checksum_drift"]) {
  assert.throws(()=>classifyRows([baseline,{...pending,state}]));
  assert.throws(()=>classifyRows([baseline,pending,{...pending,state}]));
}
assert.throws(()=>classifyRows([{...baseline,files:"169"},pending]));
assert.throws(()=>classifyRows([baseline,{...pending,exceptions:["other.sql"]}]));
assert.throws(()=>classifyRows([pending,pending]));
"""], check=True, timeout=10)

    @unittest.skipUnless(os.getenv("RUN_DISPOSABLE_LEDGER_PG") == "1", "requires local initdb, pg_ctl and psql")
    def test_disposable_ledger_sql(self):
        import base64, re
        runner = json.loads(canonical("preflight").read_text())["spec"]["template"]["spec"]["containers"][0]["command"][2]
        sql = base64.b64decode(re.search(r'const SQL=Buffer.from\("([^"]+)"', runner)[1]).decode()
        rows = re.findall(r"\('([^']+)','([0-9a-f]{64})',(true|false)\)", sql)
        with tempfile.TemporaryDirectory(dir="/tmp") as d:
            data = str(Path(d) / "data")
            subprocess.run(["initdb", "-U", "postgres", "-D", data, "--auth-local=trust", "--auth-host=reject"],
                           check=True, stdout=subprocess.DEVNULL)
            ctl = ["pg_ctl", "-D", data, "-w"]
            subprocess.run(ctl + ["-l", d+"/pg.log", "-o", "-k "+d+" -c listen_addresses=''", "start"], check=True)
            try:
                def query(statement):
                    return subprocess.check_output(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "postgres",
                                                    "-h", d, "-d", "postgres", "-c", statement], text=True)
                query("CREATE TABLE control_schema_migrations(name text PRIMARY KEY, checksum text)")
                for name, checksum, baseline in rows:
                    self.assertRegex(name, r"^[a-zA-Z0-9_.-]+$")
                query("INSERT INTO control_schema_migrations VALUES " + ",".join(
                    "('%s','%s')" % (name, checksum) for name, checksum, baseline in rows if baseline == "true"))
                self.assertEqual(query(sql).splitlines(), ["baseline_match|170|", "pending|1|{0179_approval_preference_shadow.sql}"])
                new, = [(name, checksum) for name, checksum, baseline in rows if baseline == "false"]
                query("INSERT INTO control_schema_migrations VALUES ('%s','%s')" % new)
                self.assertEqual(query(sql).splitlines(), ["already_applied|1|{0179_approval_preference_shadow.sql}", "baseline_match|170|"])
                query("DELETE FROM control_schema_migrations WHERE name='0177_relay_task_loop_closure.sql'; "
                      "UPDATE control_schema_migrations SET checksum='wrong' WHERE name LIKE '0179%'; "
                      "INSERT INTO control_schema_migrations VALUES ('other.sql','extra')")
                self.assertEqual(query(sql).splitlines(), ["baseline_match|169|", "checksum_drift|1|{0179_approval_preference_shadow.sql}",
                                                          "extra|1|{other.sql}", "missing_baseline|1|{0177_relay_task_loop_closure.sql}"])
            finally:
                subprocess.run(ctl + ["-m", "fast", "stop"], check=True)

    def test_only_the_reviewed_transition_is_observable(self):
        import base64, re
        job = json.loads(canonical("preflight").read_bytes())
        annotations = job["metadata"]["annotations"]
        self.assertEqual(annotations["agentrelay.com/expected-source-sha"], m.TARGET["candidate_source_sha"])
        runner = job["spec"]["template"]["spec"]["containers"][0]["command"][2]
        sql = base64.b64decode(re.search(r'const SQL=Buffer.from\("([^"]+)"', runner)[1]).decode()
        self.assertIn(m.TARGET["candidate_source_sha"], sql)
        rows = re.findall(r"\('([^']+)','([0-9a-f]{64})',(true|false)\)", sql)
        self.assertEqual(len(rows), 171)
        self.assertEqual(len({name for name, _, _ in rows}), 171)
        self.assertEqual([name for name, _, baseline in rows if baseline == "false"],
                         ["0179_approval_preference_shadow.sql"])
        self.assertIn("BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", sql)
        self.assertTrue(sql.rstrip().endswith("ROLLBACK;"))
        old = dict(result(), baseline_matches=167, pending_count=3)
        with self.assertRaises(ValueError):
            m.valid_result(old, "preflight")

    def test_preflight_accepts_only_exact_pending_and_never_promotes(self):
        self.assertEqual(m.valid_result(result(), "preflight")["pending_count"], 1)
        self.assertEqual(m.valid_result(result("fully_applied"), "reconciliation")["new_matches"], 1)
        self.assertEqual(m.valid_result(result(), "reconciliation")["completion"], "not_applied")
        with self.assertRaises(ValueError):
            m.valid_result(result("fully_applied"), "preflight")
        for key, value in (("baseline_matches", 169), ("pending_count", True),
                           ("new_matches", 1), ("unexpected_states", 1),
                           ("sql_sha256", "f" * 64), ("retry_authorized", True),
                           ("api_promotion_authorized", True), ("read_only", False)):
            broken = result()
            broken[key] = value
            with self.assertRaises(ValueError):
                m.valid_result(broken, "preflight")
        value = result()
        value["raw_secret"] = "MUST_NOT_RETAIN"
        self.assertNotIn("MUST_NOT_RETAIN", json.dumps(m.valid_result(value, "preflight")))

    def test_descriptor_and_canonical_five_file_bundle(self):
        for purpose in m.POLICIES:
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                env = fixture(root, purpose, purpose)
                (env / "job.json").write_text("caller cannot supply a Job")
                one, two = root / "one.tgz", root / "two.tgz"
                self.assertEqual(m.bundle(env, ROOT, one), m.bundle(env, ROOT, two))
                with tarfile.open(one) as archive:
                    self.assertEqual(set(archive.getnames()), {
                        "env/diagnostic.json", "env/job.json",
                        "infra/scripts/selfhost/ci-deploy.sh",
                        "infra/scripts/selfhost/ci_ledger_preflight.py",
                        "infra/scripts/selfhost/ci_connection_preflight.py"})
                    self.assertEqual(archive.extractfile("env/job.json").read(),
                                     canonical(purpose).read_bytes())
                value = m.descriptor(purpose)
                value["command"] = "arbitrary"
                (env / "diagnostic.json").write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    m.bundle(env, ROOT, two)
        with tempfile.TemporaryDirectory() as directory:
            env = fixture(Path(directory), "reconciliation", "preflight")
            with self.assertRaises(ValueError):
                m.bundle(env, ROOT, Path(directory) / "wrong.tgz")

    def test_wrong_modes_refuse_before_input_or_tools(self):
        for mode in (None, "", "apply", "rollback", "connection-preflight"):
            with patch.dict(os.environ, {}, clear=True), patch.object(m, "validate") as read:
                if mode is not None:
                    os.environ["MODE"] = mode
                with self.assertRaises(ValueError):
                    m.run(Path("/must-not-read"))
                read.assert_not_called()
            env = dict(os.environ)
            env["MODE"] = mode or ""
            child = subprocess.run(["bash", str(SELFHOST / "ledger-preflight-entry.sh"),
                                    "ledger-preflight", "/must-not-read"], env=env, capture_output=True)
            self.assertEqual(child.returncode, 2)
        child = subprocess.run(["bash", str(SELFHOST / "ledger-preflight-entry.sh"),
                                "apply", "/must-not-read"],
                               env={**os.environ, "MODE": "ledger-preflight"}, capture_output=True)
        self.assertEqual(child.returncode, 2)

    def drive(self, root, purpose, completion="not_applied", uncertain=False):
        manifest = m.descriptor(purpose)
        job = json.loads(canonical(purpose).read_text())
        calls = []
        pod = {"metadata": {"name": "ledger-pod", "ownerReferences": [
            {"kind": "Job", "uid": "ledger-uid", "controller": True}]},
            "spec": copy.deepcopy(job["spec"]["template"]["spec"])}
        pod["spec"]["volumes"][1]["configMap"]["defaultMode"] = 420

        def invoke(args, **kwargs):
            calls.append(args)
            if args[:2] == ["aws", "sts"]:
                return b"299324001577"
            if args[0] == "aws":
                return json.dumps({"DBInstances": [{"Endpoint": {
                    "Address": manifest["database_host"], "Port": 5432},
                    "Engine": "postgres", "EngineVersion": "17.9",
                    "DBInstanceStatus": "available"}]}).encode()
            if "--ignore-not-found" in args:
                return b""
            if args[3] == "create":
                if uncertain:
                    raise subprocess.TimeoutExpired("private error", 20)
                return b'{"metadata":{"uid":"ledger-uid"}}'
            if args[3] == "wait":
                return b""
            if args[3:5] == ["get", "job"]:
                return json.dumps({"metadata": {**job["metadata"], "uid": "ledger-uid"},
                                   "spec": job["spec"], "status": {"succeeded": 1}}).encode()
            if args[3:5] == ["get", "pods"]:
                return json.dumps({"items": [pod]}).encode()
            if args[3] == "logs":
                self.assertEqual(args[-2:], ["-c", "ledger-check"])
                return json.dumps(result(completion)).encode()
            raise AssertionError("unexpected operation")

        progress = m.t.Progress(root / "report", kind=m.KIND, prefix="ledger-preflight")
        with patch.object(m.t, "invoke", side_effect=invoke), patch.object(m.t, "metadata",
                return_value={"uid": "resource-uid", "resourceVersion": "1"}), patch.dict(
                    os.environ, {"MODE": "ledger-preflight"}):
            try:
                return m.run(root, progress), calls
            except Exception as error:
                progress.failed()
                return error, calls

    def test_full_controller_and_fetched_report_enforce_purpose(self):
        for purpose, completion in (("preflight", "not_applied"),
                                    ("reconciliation", "not_applied"),
                                    ("reconciliation", "fully_applied")):
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                env = fixture(root, purpose)
                report, calls = self.drive(root, purpose, completion)
                self.assertIsInstance(report, dict)
                self.assertEqual(report["kind"], m.KIND)
                self.assertFalse(report["future_migration_authorized"])
                self.assertFalse(report["probe"]["retry_authorized"])
                out = root / "report"
                (out / "ledger-preflight.json").write_text(json.dumps(report))
                (out / "log.txt").write_text(m.LOG_RECEIPT)
                m.verify_report(env, out)
                self.assertEqual(sum(a[3:4] == ["create"] for a in calls), 1)
                self.assertFalse(any("delete" in a or "patch" in a or "helm" in a for a in calls))
                report["probe"]["retry_authorized"] = True
                (out / "ledger-preflight.json").write_text(json.dumps(report))
                with self.assertRaises(ValueError):
                    m.verify_report(env, out)

    def test_preflight_applied_and_ambiguous_create_fail_without_retry(self):
        for uncertain in (True, False):
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                fixture(root, "preflight")
                error, calls = self.drive(root, "preflight", "fully_applied", uncertain)
                self.assertIsInstance(error, Exception)
                receipt = json.loads((root / "report/ledger-preflight-progress.json").read_text())
                self.assertEqual(receipt["kind"], m.KIND)
                self.assertEqual(receipt["outcome"], "failed")
                self.assertTrue(receipt["no_retry"])
                self.assertEqual(sum(a[3:4] == ["create"] for a in calls), 1)

    def test_workflow_manual_main_first_attempt_shared_lock_fixed_paths(self):
        import yaml
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-0179.yml").read_text())
        self.assertEqual(set(workflow.get("on", workflow.get(True))), {"workflow_call"})
        job = workflow["jobs"]["ledger-preflight"]
        self.assertEqual(job["if"], "github.event_name == 'workflow_dispatch' && "
                         "github.ref == 'refs/heads/main' && github.run_attempt == 1")
        self.assertEqual(job["concurrency"], {"group": "ci-deploy-" + "$" + "{{ inputs.project }}",
                                            "cancel-in-progress": False})
        commands = "\n".join(step.get("run", "") for step in job["steps"])
        checkout, = [step for step in job["steps"] if step.get("with", {}).get("path") == "tools"]
        self.assertEqual(checkout["with"]["ref"], "${{ job.workflow_sha }}")
        bundle, = [step for step in job["steps"] if step.get("id") == "bundle"]
        self.assertEqual(bundle["env"]["WORKFLOW_SHA"], "${{ job.workflow_sha }}")
        self.assertEqual(bundle["env"]["TOOLS_REF"], "${{ inputs.tools-ref }}")
        self.assertLess(commands.index('[ "$TOOLS_REF" = "$WORKFLOW_SHA" ]'),
                        commands.index("ci_ledger_0179.py bundle"))
        self.assertIn("MODE=ledger-preflight", commands)
        self.assertIn("ci_ledger_0179.py verify-report", commands)
        self.assertIn("diagnostics/control-ledger-0179/preflight", commands)
        self.assertIn("diagnostics/control-ledger-0179/reconciliation", commands)
        self.assertNotIn("MODE=apply", commands)


if __name__ == "__main__":
    unittest.main()
