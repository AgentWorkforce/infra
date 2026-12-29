"""Offline fixed production ledger checks. The only database used is a new private Unix-socket cluster."""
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
import ci_ledger_prod_0179 as m


ACCOUNT = "100000000001"
ACCOUNT_SHA = hashlib.sha256(ACCOUNT.encode()).hexdigest()
BUILD = {"MODE": m.MODE, "CI_DEPLOY_PROJECT_MODE": "apply", "CI_DEPLOY_NAME": "example-deploy",
         "CI_DEPLOY_CLUSTER": "example-namespace", "AWS_DEFAULT_REGION": "us-west-2",
         "CI_DEPLOY_BUCKET": "example-deploy-" + ACCOUNT}


RESOURCES = {"namespace": "example-namespace", "secret": "example-secret", "ca": "example-ca"}


def canonical(purpose):
    return SELFHOST / ("ledger-prod-0179/" + purpose + ".job.json")


def fixture(root, purpose, dirname="env"):
    directory = root / dirname
    directory.mkdir()
    (directory / "diagnostic.json").write_text(json.dumps(m.descriptor(purpose, RESOURCES)))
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
const pending = {state:"pending",files:"4",exceptions:["0172_human_inbox_dedupe_replays.sql", "0177_relay_task_loop_closure.sql", "0178_human_inbox_dedupe_replays_created.sql", "0179_approval_preference_shadow.sql"]};
assert.equal(classifyRows([baseline,pending]).completion, "not_applied");
assert.equal(classifyRows([{...pending,state:"already_applied"},baseline]).completion, "fully_applied");
for (const state of ["missing_baseline","extra","checksum_drift"]) {
  assert.throws(()=>classifyRows([baseline,{...pending,state}]));
  assert.throws(()=>classifyRows([baseline,pending,{...pending,state}]));
}
assert.throws(()=>classifyRows([{...baseline,files:"166"},pending]));
assert.throws(()=>classifyRows([baseline,{...pending,exceptions:["other.sql"]}]));
assert.throws(()=>classifyRows([pending,pending]));
assert.throws(()=>classifyRows([baseline,{...pending,files:3}]));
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
                added = [(name, checksum) for name, checksum, baseline in rows if baseline == "false"]
                names = "{" + ",".join(name for name, _ in added) + "}"
                self.assertEqual(query(sql).splitlines(), ["baseline_match|167|", "pending|4|" + names])
                for i, item in enumerate(added):
                    query("INSERT INTO control_schema_migrations VALUES ('%s','%s')" % item)
                    if i < 3:
                        self.assertEqual(len(query(sql).splitlines()), 3)
                self.assertEqual(query(sql).splitlines(), ["already_applied|4|" + names, "baseline_match|167|"])
                query("DELETE FROM control_schema_migrations WHERE name='0176_claude_chat_delivery_attempts.sql'; "
                      "UPDATE control_schema_migrations SET checksum='wrong' WHERE name LIKE '0179%'; "
                      "INSERT INTO control_schema_migrations VALUES ('other.sql','extra')")
                self.assertEqual({s.split("|")[0] for s in query(sql).splitlines()},
                                 {"baseline_match", "checksum_drift", "extra", "missing_baseline", "already_applied"})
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
                         ["0172_human_inbox_dedupe_replays.sql", "0177_relay_task_loop_closure.sql", "0178_human_inbox_dedupe_replays_created.sql", "0179_approval_preference_shadow.sql"])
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

    def test_target_and_tls_without_connection(self):
        runner = json.loads(canonical("preflight").read_text())["spec"]["template"]["spec"]["containers"][0]["command"][2]
        host = "db." + "a"*20 + ".supabase.co"
        config = runner[:runner.index("module.exports =")]
        self.assertIn(m.TARGET["database_host_sha256"], config)
        # Substitute only the expected digest in-memory for the synthetic positive case.
        check = """
const assert = require("node:assert/strict");
const ca="-----BEGIN CERTIFICATE-----", url="postgres://user:fake@db.aaaaaaaaaaaaaaaaaaaa.supabase.co:5432/relaycontrol";
"""
        subprocess.run(["node", "-e", config + check + "assert.throws(()=>connectionConfig(url, ca));"], check=True)
        synthetic = config.replace(m.TARGET["database_host_sha256"], hashlib.sha256(host.encode()).hexdigest())
        subprocess.run(["node", "-e", synthetic + check + """
const c = connectionConfig(url+"?sslmode=disable&host=bad",ca);
assert.equal(c.ssl.rejectUnauthorized,true);
assert.equal(c.ssl.servername,c.host);
assert.equal(c.host,"db.aaaaaaaaaaaaaaaaaaaa.supabase.co");
assert.equal(c.ssl.minVersion,"TLSv1.2");
assert.match(c.options,/default_transaction_read_only=on/);
for (const wrong of [url.replace("5432","6543"),url.replace("relaycontrol","postgres"),
                     url.replace("db.","pooler."),url.replace("aaaa","bbbb"),url+"#fragment"]) {
  assert.throws(()=>connectionConfig(wrong,ca));
}
assert.throws(()=>connectionConfig(url,""));
"""], check=True)

    def test_exact_descriptor(self):
        for purpose in m.POLICIES:
            with tempfile.TemporaryDirectory() as d:
                f = fixture(Path(d), purpose)
                self.assertEqual(m.validate(f)[0], m.descriptor(purpose, RESOURCES))
                (f / "diagnostic.json").write_text(json.dumps(dict(m.descriptor(purpose, RESOURCES),namespace="other-namespace")))
                with self.assertRaises(ValueError):
                    m.validate(f)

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
                value = m.descriptor(purpose, RESOURCES)
                value["command"] = "arbitrary"
                (env / "diagnostic.json").write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    m.bundle(env, ROOT, two)
        with tempfile.TemporaryDirectory() as directory:
            env = fixture(Path(directory), "reconciliation", "preflight")
            with self.assertRaises(ValueError):
                m.bundle(env, ROOT, Path(directory) / "wrong.tgz")

    def test_symlinked_descriptor_and_directory_are_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            env = fixture(root, "preflight", "preflight")
            descriptor = env / "diagnostic.json"
            descriptor.rename(root / "other.json")
            descriptor.symlink_to(root / "other.json")
            with self.assertRaises(ValueError):
                m.bundle(env, ROOT, root / "forbidden.tgz")
            descriptor.unlink()
            (root / "other.json").rename(descriptor)
            env.rename(root / "elsewhere")
            env.symlink_to(root / "elsewhere", target_is_directory=True)
            with self.assertRaises(ValueError):
                m.bundle(env, ROOT, root / "forbidden.tgz")

    def test_wrong_modes_refuse_before_input_or_tools(self):
        for mode in (None, "", "apply", "rollback", "connection-preflight", "ledger-preflight"):
            with patch.dict(os.environ, {}, clear=True), patch.object(m, "validate") as read:
                if mode is not None:
                    os.environ["MODE"] = mode
                with self.assertRaises(ValueError):
                    m.run(Path("/must-not-read"))
                read.assert_not_called()
            env = dict(os.environ)
            env["MODE"] = mode or ""
            child = subprocess.run(["bash", str(SELFHOST / "ledger-prod-preflight-entry.sh"),
                                    m.MODE, "/must-not-read"], env=env, capture_output=True)
            self.assertEqual(child.returncode, 2)
        child = subprocess.run(["bash", str(SELFHOST / "ledger-prod-preflight-entry.sh"),
                                "apply", "/must-not-read"],
                               env={**os.environ, "MODE": m.MODE}, capture_output=True)
        self.assertEqual(child.returncode, 2)

    def drive(self, root, purpose, completion="not_applied", uncertain=False):

        job = json.loads(canonical(purpose).read_text())
        calls = []
        pod = {"metadata": {"name": "ledger-pod", "ownerReferences": [
            {"kind": "Job", "uid": "ledger-uid", "controller": True}]},
            "spec": copy.deepcopy(job["spec"]["template"]["spec"])}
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
        with patch.object(m.t, "invoke", side_effect=invoke), patch.object(m, "metadata",
                return_value={"uid": "resource-uid", "resourceVersion": "1"}), patch.dict(
                    os.environ, BUILD), patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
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
                with patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                    env = fixture(root, purpose)
                report, calls = self.drive(root, purpose, completion)
                self.assertIsInstance(report, dict)
                self.assertEqual(report["kind"], m.KIND)
                self.assertFalse(report["future_migration_authorized"])
                self.assertFalse(report["probe"]["retry_authorized"])
                out = root / "report"
                (out / "ledger-preflight.json").write_text(json.dumps(report))
                (out / "log.txt").write_text(m.LOG_RECEIPT)
                with patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                    m.verify_report(env, out)
                self.assertEqual(sum(a[3:4] == ["create"] for a in calls), 1)
                self.assertFalse(any("delete" in a or "patch" in a or "helm" in a for a in calls))
                report["probe"]["retry_authorized"] = True
                (out / "ledger-preflight.json").write_text(json.dumps(report))
                with self.assertRaises(ValueError):
                    with patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                        m.verify_report(env, out)

    def test_preflight_applied_and_ambiguous_create_fail_without_retry(self):
        for uncertain in (True, False):
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                with patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                    fixture(root, "preflight")
                error, calls = self.drive(root, "preflight", "fully_applied", uncertain)
                self.assertIsInstance(error, Exception)
                receipt = json.loads((root / "report/ledger-preflight-progress.json").read_text())
                self.assertEqual(receipt["kind"], m.KIND)
                self.assertEqual(receipt["outcome"], "failed")
                self.assertTrue(receipt["no_retry"])
                self.assertEqual(sum(a[3:4] == ["create"] for a in calls), 1)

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
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-prod-0179.yml").read_text())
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
        for purpose in ("preflight", "reconciliation"):
            base = dict(**bindings, PATH=os.environ["PATH"], CALLER_IDS="1:2", CALLER_REPO="example/site",
                        CALLER_REF=f"example/site/.github/workflows/prod-control-ledger-0179-{purpose}.yml@refs/heads/main",
                        CALLER_SHA="a" * 40, GITHUB_SHA="a" * 40, WORKFLOW_SHA=sha, TOOLS_REF=sha,
                        WORKFLOW_REF=f"AgentWorkforce/infra/.github/workflows/selfhost-ci-ledger-prod-0179.yml@{sha}",
                        DIAGNOSTIC_DIR=f"environments/example-env/diagnostics/control-ledger-0179/{purpose}")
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
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-prod-0179.yml").read_text())
        self.assertEqual(set(workflow.get("on", workflow.get(True))), {"workflow_call"})
        job = workflow["jobs"]["ledger-preflight"]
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
                        commands.index("ci_ledger_prod_0179.py bundle"))
        self.assertIn("MODE=prod-ledger-preflight", commands)
        self.assertIn("ci_ledger_prod_0179.py verify-report", commands)
        self.assertIn("diagnostics/control-ledger-0179/preflight", commands)
        self.assertIn("diagnostics/control-ledger-0179/reconciliation", commands)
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
