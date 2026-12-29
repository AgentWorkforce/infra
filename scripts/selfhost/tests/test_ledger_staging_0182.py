"""Fixed ledger-only workflow contracts, with cloud/cluster calls mocked."""
import copy
import hashlib
import shutil
import re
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
import ci_ledger_staging_0182 as m


def runner(purpose):
    return json.loads(m.render(ROOT, purpose))["spec"]["template"]["spec"]["containers"][0]["command"][2]


def fixture(root, purpose, dirname="env"):
    directory = root / dirname
    directory.mkdir()
    (directory / "diagnostic.json").write_text(json.dumps(m.descriptor(purpose)))
    (directory / "job.json").write_bytes(m.render(ROOT, purpose))
    return directory


def result(completion):
    return {
        "check": "control_staging_0182", "ok": True, "target_match": True,
        "tls_verified": True, "primary_pg17": True, "read_only": True,
        "sql_sha256": m.SQL_SHA, "transition": "pending" if completion == "not_applied" else "already_applied",
        "baseline_matches": 173, "pending_count": 1 if completion == "not_applied" else 0,
        "new_matches": 0 if completion == "not_applied" else 1,
        "new_names_exact_match": True, "retry_authorized": False, "api_promotion_authorized": False,
    }


SQL = (SELFHOST / "ledger-staging-0182/ledger.sql").read_text()
ROW = r"\('([^']+)','([0-9a-f]{64})',(true|false)\)"


class LedgerTest(unittest.TestCase):
    def test_inventory(self):
        prior = re.findall(ROW, (SELFHOST / "ledger-prod-0181/ledger.sql").read_text())
        rows = re.findall(ROW, SQL)
        self.assertEqual(len(set(n for n, _, _ in rows)), 174)
        self.assertEqual(len(prior), 173)
        self.assertEqual(rows, [(n, h, "true") for n, h, _ in prior] + [
            ("0182_mcp_chat_callback_timing.sql", "9215e11496d497dd96c42d6706ffe45cf418af15e565c910cad38cebd9bb2be1", "false")])
        self.assertEqual(hashlib.sha256(SQL.encode()).hexdigest(), m.SQL_SHA)

    def test_probe(self):
        for purpose in m.POLICIES:
            source = runner(purpose)
            subprocess.run(["node", "--check"], input=source, text=True, check=True)
            subprocess.run(["node", "-e", source[:source.index("function fail()")] + """
const assert = require("node:assert/strict");
const host = """ + json.dumps(m.TARGET["database_host"]) + """;
const ca = "-----BEGIN CERTIFICATE-----";
const config = connectionConfig("postgres://reader:fixture@" + host + "/relaycontrol?sslmode=disable", ca);
assert.equal(config.ssl.rejectUnauthorized, true);
assert.equal(config.ssl.servername, host);
assert.match(config.options, /default_transaction_read_only=on/);
assert.throws(() => connectionConfig("postgres://reader:fixture@other/relaycontrol", ca));
const baseline = {state:"baseline_match",files:"173",exceptions:null};
const next = {state:EXPECTED_STATE,files:"1",exceptions:["0182_mcp_chat_callback_timing.sql"]};
const rows = [baseline, next];
verifyRows(rows);
for (const bad of [[baseline], [next,next], [baseline,{...next,exceptions:["wrong.sql"]}],
    [baseline, {...next,files:"2"}], [baseline,next,{state:"extra"}], [{...baseline,files:"172"},next]]) {
  assert.throws(() => verifyRows(bad));
}
(async () => {
  for (const failure of ["tls","identity","checksum","rollback",null]) {
    const calls = [];
    const client = {
      connect:async()=>{},connection:{stream:{encrypted:true,authorized:failure!=="tls"}},
      query:async q=>{
        calls.push(q);
        if (q.startsWith("SELECT current_database")) return {rows:[{database:"relaycontrol",db_user:"reader",
          read_only:failure==="identity"?"off":"on",default_read_only:"on",in_recovery:false,version_num:"170009"}]};
        if (q===SQL) return {rows:failure==="checksum"?[]:rows};
        return {command:failure==="rollback"?"BAD":q};
      }
    };
    if (failure) await assert.rejects(observe(client,config));
    else await observe(client,config);
    if (failure==="tls") assert.deepEqual(calls,[]);
    else {
      assert.match(calls[0], /^BEGIN .*READ ONLY$/);
      assert.equal(calls.at(-1),"ROLLBACK");
      assert.equal(calls.includes(SQL),failure!=="identity");
    }
  }
})().catch(()=>process.exit(1));
"""], check=True, timeout=10)

    def test_complete_probe_output_and_redaction(self):
        # The runner uses only injected fixtures in this context. No real pg,
        # mounted files, subprocesses or network functions are available to it.
        for purpose in m.POLICIES:
            for bad in (False, True):
                harness = """
const vm = require("node:vm");
const {readFileSync} = require("node:fs");
const {script, host, bad} = JSON.parse(readFileSync(0, "utf8"));
class Client {
  constructor() { this.connection = {stream:{encrypted:true,authorized:true}}; }
  async connect() { if (bad) throw new Error("private detail"); }
  async end() {}
  async query(q) {
    if (q.startsWith("SELECT current_database")) return {rows:[{database:"relaycontrol",db_user:"reader",
      read_only:"on",default_read_only:"on",in_recovery:false,version_num:"170009"}]};
    if (q.includes("WITH expected")) return {rows:[{state:"baseline_match",files:"173",exceptions:null},
      {state:process.argv[1],files:"1",exceptions:["0182_mcp_chat_callback_timing.sql"]}]};
    return {command:q};
  }
}
const modules = {
  "node:fs": {readFileSync:path=>path.endsWith("ca.crt")?"-----BEGIN CERTIFICATE-----":
      "postgres://reader:fixture@" + host + "/relaycontrol"},
  "node:module": {createRequire:()=>()=>({Client})}, "node:crypto":require("node:crypto")
};
vm.runInNewContext(script,{URL,process,setTimeout,clearTimeout,require:name=>modules[name]});
"""
                run = subprocess.run(["node", "-e", harness, m.STATES[purpose]],
                                     input=json.dumps(dict(script=runner(purpose), host=m.TARGET["database_host"], bad=bad)),
                                     text=True, capture_output=True, timeout=10)
                self.assertEqual(run.returncode, int(bad))
                self.assertEqual(run.stderr, "")
                output = json.loads(run.stdout)
                if bad:
                    self.assertEqual(output, {"ok": False, "reason": "diagnostic_failed"})
                else:
                    m.valid_result(output, purpose)
                    for other in set(m.POLICIES) - {purpose}:
                        with self.assertRaises(ValueError):
                            m.valid_result(output, other)
                    for name, value in (("api_promotion_authorized", True), ("pending_count", True),
                                        ("sql_sha256", "0" * 64), ("other", "private detail")):
                        with self.assertRaises(ValueError):
                            m.valid_result({**output, name: value}, purpose)

    @unittest.skipUnless(os.getenv("RUN_DISPOSABLE_LEDGER_PG") == "1", "requires local initdb, pg_ctl and psql")
    def test_disposable_ledger_sql(self):
        sql = "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; " + SQL + "; ROLLBACK;"
        rows = re.findall(ROW, SQL)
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
                self.assertEqual(len(new), 1)
                cases = [query(sql)]
                query("INSERT INTO control_schema_migrations VALUES ('%s','%s')" % new[0])
                cases.append(query(sql))
                query("UPDATE control_schema_migrations SET checksum='bad' WHERE name LIKE '0182%'")
                cases.append(query(sql))
                query("DELETE FROM control_schema_migrations WHERE name LIKE '0182%' OR name LIKE '0181%'")
                cases.append(query(sql))
                query("INSERT INTO control_schema_migrations VALUES ('other.sql','extra')")
                cases.append(query(sql))
                self.assertEqual(cases[0].strip().splitlines(), ["baseline_match|173|", "pending|1|{0182_mcp_chat_callback_timing.sql}"])
                self.assertEqual(cases[1].strip().splitlines(), ["already_applied|1|{0182_mcp_chat_callback_timing.sql}", "baseline_match|173|"])
                for label, case in zip(("checksum_drift", "missing_baseline", "extra"), cases[2:]):
                    self.assertIn(label, case)
                parsed = [[dict(state=s, files=n, exceptions=e[1:-1].split(",") if e else None)
                           for s, n, e in (line.split("|") for line in case.splitlines())] for case in cases]
                for index, purpose in enumerate(("preflight", "applied")):
                    program = runner(purpose).split("function fail()")[0]
                    subprocess.run(["node", "-e", program + """
const assert = require("node:assert/strict");
const cases = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
for (const [i, rows] of cases.entries()) {
  if (i === Number(process.argv[1])) verifyRows(rows);
  else assert.throws(() => verifyRows(rows));
}
""", str(index)], input=json.dumps(parsed), text=True, check=True, timeout=10)
            finally:
                subprocess.run(ctl + ["-m", "fast", "stop"], check=True)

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
                                     m.render(ROOT, purpose))
                value = m.descriptor(purpose)
                value["command"] = "arbitrary"
                (env / "diagnostic.json").write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    m.bundle(env, ROOT, two)
        with tempfile.TemporaryDirectory() as directory:
            env = fixture(Path(directory), "applied", "preflight")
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
        job = json.loads(m.render(ROOT, purpose))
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
                                    ("applied", "fully_applied")):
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
                progress = out / "ledger-preflight-progress.json"
                state = json.loads(progress.read_text())
                state.update(stage="completed", outcome="completed")
                progress.write_text(json.dumps(state))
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
                receipt.update(error="private detail")
                (root / "report/ledger-preflight-progress.json").write_text(json.dumps(receipt))
                with self.assertRaises(ValueError):
                    m.verify_report(root / "env", root / "report")
                safe = (root / "ledger-receipt.json").read_text()
                self.assertNotIn("private detail", safe)
                self.assertFalse(json.loads(safe)["retry_authorized"])
                self.assertEqual(json.loads(safe)["stage"], "create" if uncertain else "probe_result")
                self.assertEqual(sum(a[3:4] == ["create"] for a in calls), 1)

    @unittest.skipUnless(shutil.which("sha256sum"), "GitHub runner uses sha256sum")
    def test_paired_caller_gate(self):
        self.exercise_caller("preflight")
        self.exercise_caller("applied")

    def exercise_caller(self, purpose):
        import yaml
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-staging-0182.yml").read_text())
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
        self.assertEqual(workflow["jobs"]["verify-caller"]["permissions"], {})
        job = workflow["jobs"]["ledger-preflight"]
        self.assertEqual(job["needs"], "verify-caller")
        self.assertIn("ci-deploy-", job["concurrency"]["group"])
        self.assertIn("github.run_attempt == 1", job["if"])
        self.assertIn("MODE=ledger-preflight", job["steps"][-2]["run"])
        bindings = {"APPROVAL_ENV": "agentrelay-staging", "AWS_REGION_INPUT": "us-west-2",
                    "PROJECT": "agentrelay-staging-deploy-apply",
                    "ROLE": "arn:aws:iam::299324001577:role/agentrelay-staging-deploy-github-apply",
                    "BUCKET": "agentrelay-staging-deploy-299324001577",
                    "LOG_GROUP_INPUT": "/codebuild/agentrelay-staging-deploy"}
        base = dict(**bindings, PATH=os.environ["PATH"], CALLER_IDS="1:2", CALLER_REPO="example/site",
                    CALLER_REF=f"example/site/.github/workflows/staging-control-0182-{purpose}.yml@refs/heads/main",
                    CALLER_SHA="a" * 40, GITHUB_SHA="a" * 40, WORKFLOW_SHA=sha, TOOLS_REF=sha,
                    WORKFLOW_REF=f"AgentWorkforce/infra/.github/workflows/selfhost-ci-ledger-staging-0182.yml@{sha}",
                    DIAGNOSTIC_DIR=f"environments/agentrelay-staging/diagnostics/control-ledger-staging-0182/{purpose}")
        def status(**changes):
            return subprocess.run(["bash", "-c", gate], env={**base, **changes}, timeout=10).returncode
        self.assertEqual(status(), 0)
        for key in set(base) - {"PATH"}:
            self.assertNotEqual(status(**{key: "other"}), 0)
        other = "applied" if purpose == "preflight" else "preflight"
        for key in ("CALLER_REF", "DIAGNOSTIC_DIR"):
            self.assertNotEqual(status(**{key: base[key].replace(purpose, other)}), 0)


if __name__ == "__main__":
    unittest.main()
