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
import ci_ledger_staging_four as m


def canonical(purpose):
    return SELFHOST / ("ledger-staging-four/" + purpose + ".job.json")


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
        "baseline_matches": 167, "pending_count": 4 if completion == "not_applied" else 0,
        "new_matches": 0 if completion == "not_applied" else 4,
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
const baseline = {state:"baseline_match",files:"167",exceptions:null};
const pending = {state:"pending",files:"4",exceptions:["0172_human_inbox_dedupe_replays.sql","0177_relay_task_loop_closure.sql","0178_human_inbox_dedupe_replays_created.sql","0179_approval_preference_shadow.sql"]};
assert.equal(classifyRows([baseline,pending]).completion, "not_applied");
assert.equal(classifyRows([{...pending,state:"already_applied"},baseline]).completion, "fully_applied");
for (const state of ["missing_baseline","extra","checksum_drift"]) {
  assert.throws(()=>classifyRows([baseline,{...pending,state}]));
  assert.throws(()=>classifyRows([baseline,pending,{...pending,state}]));
}
assert.throws(()=>classifyRows([{...baseline,files:"166"},pending]));
assert.throws(()=>classifyRows([baseline,{...pending,exceptions:["other.sql"]}]));
assert.throws(()=>classifyRows([pending,pending]));
assert.throws(()=>classifyRows([baseline,{...pending,files:"3"}]));
assert.throws(()=>classifyRows([baseline,{...pending,exceptions:[...pending.exceptions].reverse()}]));
assert.throws(()=>classifyRows([baseline,{...pending,exceptions:[...pending.exceptions.slice(0,3),"wrong.sql"]}]));
assert.throws(()=>classifyRows([baseline,pending,{...pending,state:"already_applied"}]));
"""], check=True, timeout=10)

    @unittest.skipUnless(os.getenv("RUN_DISPOSABLE_LEDGER_PG") == "1", "requires local initdb, pg_ctl and psql")
    def test_disposable_ledger_sql(self):
        import base64, re
        runner = json.loads(canonical("preflight").read_text())["spec"]["template"]["spec"]["containers"][0]["command"][2]
        sql = base64.b64decode(re.search(r'const SQL=Buffer.from\("([^"]+)"', runner)[1]).decode()
        rows = re.findall(r"\('([^']+)','([0-9a-f]{64})',(true|false)\)", sql)
        with tempfile.TemporaryDirectory(dir="/tmp") as d:
            data = str(Path(d) / "data")
            # The CI service supplies PG17 binaries. Create an isolated cluster
            # with a private Unix socket, separate from the service database.
            container = os.getenv("POSTGRES_CONTAINER")
            prefix = []
            if container:
                self.assertRegex(container, r"^[0-9a-f]{64}$")
                prefix = ["docker", "exec", "--user", "postgres", container]
                d = subprocess.check_output(prefix + ["mktemp", "-d"], text=True).strip()
                self.assertRegex(d, r"^/tmp/tmp[.][A-Za-z0-9]+$")
                data = d + "/data"
            subprocess.run(prefix + ["initdb", "-U", "postgres", "-D", data, "--auth-local=trust", "--auth-host=reject"],
                           check=True, stdout=subprocess.DEVNULL)
            ctl = prefix + ["pg_ctl", "-D", data, "-w"]
            subprocess.run(ctl + ["-l", d+"/pg.log", "-o", "-k "+d+" -c listen_addresses=''", "start"], check=True)
            try:
                def query(statement):
                    return subprocess.check_output(prefix + ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "postgres",
                                                    "-h", d, "-d", "postgres", "-c", statement], text=True)
                self.assertEqual(int(query("SHOW server_version_num")) // 10000, 17)
                query("CREATE TABLE control_schema_migrations(name text PRIMARY KEY, checksum text)")
                for name, checksum, baseline in rows:
                    self.assertRegex(name, r"^[a-zA-Z0-9_.-]+$")
                query("INSERT INTO control_schema_migrations VALUES " + ",".join(
                    "('%s','%s')" % (name, checksum) for name, checksum, baseline in rows if baseline == "true"))
                new = [(name, checksum) for name, checksum, baseline in rows if baseline == "false"]
                self.assertEqual(len(new), 4)
                def group(state, subset):
                    return state + "|" + str(len(subset)) + "|{" + ",".join(k for k, _ in subset) + "}"
                classifier = runner[runner.index("const EXPECTED_NEW_FILES"):runner.index("module.exports={EXPECTED_NEW_FILES")]
                cases = []
                # Exercise all 16 subsets, including the 170-file intermediate release.
                for mask in range(16):
                    done = [row for i, row in enumerate(new) if mask & (1 << i)]
                    pending = [row for row in new if row not in done]
                    query("DELETE FROM control_schema_migrations WHERE name IN (" +
                          ",".join("'%s'" % name for name, _ in new) + ")")
                    if done:
                        query("INSERT INTO control_schema_migrations VALUES " +
                              ",".join("('%s','%s')" % pair for pair in done))
                    expected = ["baseline_match|167|"]
                    if done:
                        expected.insert(0, group("already_applied", done))
                    if pending:
                        expected.append(group("pending", pending))
                    actual = query(sql).splitlines()
                    self.assertEqual(actual, expected)
                    parsed = []
                    for line in actual:
                        state, count, exceptions = line.split("|")
                        parsed.append(dict(state=state, files=count,
                                           exceptions=exceptions[1:-1].split(",") if exceptions else None))
                    cases.append(parsed)
                subprocess.run(["node", "-e", classifier + """
const assert = require("node:assert/strict");
const cases = JSON.parse(require("node:fs").readFileSync(0,"utf8"));
assert.equal(cases.length,16);
for(const [mask, rows] of cases.entries()){
  if(mask===0 || mask===15){
    assert.equal(classifyRows(rows).completion, mask===0 ? "not_applied" : "fully_applied");
  } else {
    assert.throws(()=>classifyRows(rows));
  }
}
"""], input=json.dumps(cases), text=True, check=True)
                query("DELETE FROM control_schema_migrations WHERE name=(SELECT min(name) FROM control_schema_migrations); "
                      "UPDATE control_schema_migrations SET checksum='wrong' WHERE name LIKE '0179%'; "
                      "INSERT INTO control_schema_migrations VALUES ('other.sql','extra')")
                self.assertEqual([s.split("|")[0] for s in query(sql).splitlines()],
                                 ["already_applied", "baseline_match", "checksum_drift", "extra", "missing_baseline"])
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
                         ["0172_human_inbox_dedupe_replays.sql","0177_relay_task_loop_closure.sql","0178_human_inbox_dedupe_replays_created.sql","0179_approval_preference_shadow.sql"])
        self.assertIn("BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", sql)
        self.assertTrue(sql.rstrip().endswith("ROLLBACK;"))
        old = dict(result(), baseline_matches=167, pending_count=3)
        with self.assertRaises(ValueError):
            m.valid_result(old, "preflight")

    def test_preflight_accepts_only_exact_pending_and_never_promotes(self):
        self.assertEqual(m.valid_result(result(), "preflight")["pending_count"], 4)
        self.assertEqual(m.valid_result(result("fully_applied"), "reconciliation")["new_matches"], 4)
        self.assertEqual(m.valid_result(result(), "reconciliation")["completion"], "not_applied")
        with self.assertRaises(ValueError):
            m.valid_result(result("fully_applied"), "preflight")
        for key, value in (("baseline_matches", 166), ("pending_count", True),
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

    def test_preflight_and_reconciliation_are_distinct_callers(self):
        import yaml
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-staging-four.yml").read_text())
        step, = [s for s in workflow["jobs"]["ledger-preflight"]["steps"] if s.get("id") == "bundle"]
        self.assertEqual(step["env"]["CALLER"], "${{ github.workflow_ref }}")
        start = step["run"].index('case "$CALLER:$DIAGNOSTIC_DIR"')
        guard = step["run"][start:step["run"].index("esac", start) + 4]
        for caller in ("preflight", "reconciliation", "other"):
            for folder in m.POLICIES:
                for ref in ("main", "other"):
                    env = dict(CALLER=f"AgentWorkforce/enterprise-onboarding/.github/workflows/staging-control-four-{caller}.yml@refs/heads/{ref}",
                               DIAGNOSTIC_DIR=f"environments/agentrelay-staging/diagnostics/control-ledger-staging-four/{folder}")
                    self.assertEqual(subprocess.run(["/bin/bash", "-c", guard], env=env).returncode,
                                     0 if caller == folder and ref == "main" else 2)

    def test_previous_transitions_and_untyped_counts_fail(self):
        import ci_ledger_0179
        import ci_ledger_preflight
        for purpose in m.POLICIES:
            with tempfile.TemporaryDirectory() as directory:
                env = fixture(Path(directory), purpose)
                for older in (ci_ledger_0179, ci_ledger_preflight):
                    (env / "diagnostic.json").write_text(json.dumps(older.descriptor(purpose)))
                    with self.assertRaises(ValueError):
                        m.validate(env)
                for k in ("version", "expected_transition", "expected_baseline", "database_port"):
                    descriptor = m.descriptor(purpose)
                    descriptor[k] = float(descriptor[k])
                    (env / "diagnostic.json").write_text(json.dumps(descriptor))
                    with self.assertRaises(ValueError):
                        m.validate(env)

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
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-staging-four.yml").read_text())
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
                        commands.index("ci_ledger_staging_four.py bundle"))
        self.assertIn("MODE=ledger-preflight", commands)
        self.assertIn("ci_ledger_staging_four.py verify-report", commands)
        self.assertIn("diagnostics/control-ledger-staging-four/preflight", commands)
        self.assertIn("diagnostics/control-ledger-staging-four/reconciliation", commands)
        self.assertNotIn("MODE=apply", commands)


if __name__ == "__main__":
    unittest.main()
