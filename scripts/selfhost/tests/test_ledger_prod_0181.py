"""Production ledger check before Control 0.5.102, under fake AWS, Kubernetes and pg clients."""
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
import ci_ledger_prod_0181 as m


ACCOUNT = "100000000001"
ACCOUNT_SHA = hashlib.sha256(ACCOUNT.encode()).hexdigest()
BUILD = {"MODE": m.MODE, "CI_DEPLOY_PROJECT_MODE": "apply", "CI_DEPLOY_NAME": "example-deploy",
         "CI_DEPLOY_CLUSTER": "example-namespace", "AWS_DEFAULT_REGION": "us-west-2",
         "CI_DEPLOY_BUCKET": "example-deploy-" + ACCOUNT}


RESOURCES = {"namespace": "example-namespace", "secret": "example-secret", "ca": "example-ca"}


def fixture(root, dirname="env"):
    directory = root / dirname
    directory.mkdir()
    (directory / "diagnostic.json").write_text(json.dumps(m.descriptor(RESOURCES)))
    (directory / "job.json").write_bytes(m.render(ROOT)[1])
    return directory


UID = "abcde123-4567-4321-9843-0123456789ab"
LEDGER = {"counts": {**dict.fromkeys(m.STATES, 0), "baseline_match": 167, "pending": 6},
          "pending": m.FILES["pending"], "already_applied": []}
PARTIAL = {"counts": {**dict.fromkeys(m.STATES, 0), "baseline_match": 167, "pending": 5, "already_applied": 1},
           "pending": m.FILES["pending"][1:], "already_applied": m.FILES["pending"][:1]}
POOLER = {"kind": "session_pooler", "kind_matches": False, "host_matches": False, "project_matches": True,
          "database_matches": True, "host_sha256": "a" * 64}


def result(stage):
    return {"check": "control_ledger_0181", "ok": stage == "complete", "stage": stage,
            "target": POOLER if stage == "target_mismatch" else None,
            "ledger": {"complete": LEDGER, "ledger_mismatch": PARTIAL}.get(stage),
            "retry_authorized": False, "migration_authorized": False}


class LedgerTest(unittest.TestCase):
    def setUp(self):
        def digest(*parts):
            return hashlib.sha256(json.dumps(parts, separators=(",", ":")).encode()).hexdigest()
        # Production names are never fixtures. Refuse these values before substituting test-only pins.
        with self.assertRaises(ValueError):
            m.descriptor(RESOURCES)
        self.enterContext(patch.object(m.c, "RESOURCE_SHA", digest(*RESOURCES.values())))
        self.enterContext(patch.object(m.c, "BUILD_SHA", digest(BUILD["CI_DEPLOY_NAME"], BUILD["CI_DEPLOY_CLUSTER"])))

    def test_pins_match_the_reviewed_sources(self):
        runner, job = m.render(ROOT)
        self.assertEqual((m.sha256(runner), m.sha256(job)), (m.RUNNER_SHA, m.JOB_SHA),
                         "run: python3 scripts/selfhost/ci_ledger_prod_0181.py pins")
        spec = json.loads(job)["spec"]
        self.assertEqual((spec["backoffLimit"], spec["activeDeadlineSeconds"]), (0, 45))
        self.assertNotIn("@@", job.decode())

    def test_exactly_the_six_files_of_0_5_102(self):
        import re
        rows = re.findall(r"\('([^']+)','([0-9a-f]{64})',(true|false)\)", (ROOT / m.SOURCE / "ledger.sql").read_text())
        self.assertEqual(len(rows), 173)
        self.assertEqual(len({name for name, _, _ in rows}), 173)
        self.assertEqual([name for name, _, live in rows if live == "false"], m.FILES["pending"])
        # The live 0.5.92 inventory was already reviewed for the 0179 check.
        import base64
        old = json.loads((SELFHOST / "ledger-prod-0179/preflight.job.json").read_text())
        command = old["spec"]["template"]["spec"]["containers"][0]["command"][2]
        sql = base64.b64decode(re.search(r'const SQL=Buffer.from\("([^"]+)"', command)[1]).decode()
        reviewed = re.findall(r"\('([^']+)','([0-9a-f]{64})',(true|false)\)", sql)
        self.assertEqual([r for r in rows if r[2] == "true"], [r for r in reviewed if r[2] == "true"])
        self.assertLess(set(r[:2] for r in reviewed), set(r[:2] for r in rows))

    def test_probe_for_each_connection_type(self):
        project = "abcdefghijklmnopqrst"
        for connection, host in (("direct", "db." + project + ".supabase.co"),
                                 ("session_pooler", "aws-0-example.pooler.supabase.com"),
                                 ("transaction_pooler", "aws-0-example.pooler.supabase.com")):
            target = {"connection": connection, "database_host_sha256": m.sha256(host),
                      "project_host_sha256": m.sha256("db." + project + ".supabase.co")}
            with self.subTest(connection=connection), patch.dict(m.TARGET, target):
                data = {"runner": m.render(ROOT)[0], "target": m.TARGET, "files": m.FILES, "project": project, "host": host}
                done = subprocess.run(["node", str(SELFHOST / "tests/ledger-prod-0181.cjs")], input=json.dumps(data),
                                      timeout=30, capture_output=True, text=True)
                self.assertEqual((done.returncode, done.stdout), (0, "all probe checks passed\n"), done.stderr)
        with patch.dict(m.TARGET, {"connection": "other"}), self.assertRaises(ValueError):
            m.render(ROOT)

    def test_changed_target_needs_new_pins(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(m.TARGET, {"connection": "session_pooler"}):
            with self.assertRaises(ValueError):
                m.bundle(fixture(Path(tmp), "preflight"), ROOT, Path(tmp) / "probe.tgz")
            self.assertFalse((Path(tmp) / "probe.tgz").exists())

    def test_fixed_bundle_and_input_rejection(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            directory = root / "preflight"
            directory.mkdir()
            path = directory / "diagnostic.json"
            original = m.descriptor(RESOURCES)
            path.write_text(json.dumps(original))
            output = root / "probe.tgz"
            self.assertEqual(m.bundle(directory, ROOT, output), m.bundle(directory, ROOT, output))
            with tarfile.open(output) as archive:
                self.assertEqual(sorted(archive.getnames()), [
                    "env/diagnostic.json", "env/job.json", "infra/scripts/selfhost/ci-deploy.sh",
                    "infra/scripts/selfhost/ci_connection_preflight.py", "infra/scripts/selfhost/ci_connection_prod.py",
                    "infra/scripts/selfhost/ci_ledger_prod_0181.py"])
                job = root / "job.json"
                job.write_bytes(archive.extractfile("env/job.json").read())
            rendered = m.validate(directory, job)[1]
            self.assertEqual(rendered["metadata"]["namespace"], RESOURCES["namespace"])
            volumes = rendered["spec"]["template"]["spec"]["volumes"]
            self.assertEqual((volumes[0]["secret"]["secretName"], volumes[1]["configMap"]["name"]),
                             (RESOURCES["secret"], RESOURCES["ca"]))
            for key in (*original, "sql", "command"):
                path.write_text(json.dumps({**original, key: "other"}))
                with self.subTest(key=key), self.assertRaises(ValueError):
                    m.bundle(directory, ROOT, output)
            path.write_text(json.dumps(original))
            job.write_bytes(job.read_bytes() + b" ")
            with self.assertRaises(ValueError):
                m.validate(directory, job)

    def test_strict_output(self):
        for stage in m.FAILURES:
            self.assertEqual(m.valid_result(result(stage), False), result(stage))
            with self.assertRaises(ValueError):
                m.valid_result(result(stage))
        self.assertEqual(m.valid_result(result("complete")), result("complete"))
        counts = dict(LEDGER["counts"], extra=1)
        for value, ok in (
                (result("private"), False), (result("complete"), False), (dict(result("tls"), error="private"), False),
                (dict(result("tls"), ok=0), False), (dict(result("tls"), target=POOLER), False),
                (dict(result("tls"), ledger=LEDGER), False), ("private", False),
                (dict(result("target_mismatch"), target=None), False),
                (dict(result("target_mismatch"), target=dict(POOLER, host="private")), False),
                (dict(result("target_mismatch"), target=dict(POOLER, kind="private")), False),
                (dict(result("target_mismatch"), target=dict(POOLER, kind_matches=True, host_matches=True)), False),
                (dict(result("ledger_mismatch"), ledger=LEDGER), False),
                (dict(result("ledger_mismatch"), ledger=dict(PARTIAL, already_applied=["private.sql"])), False),
                (dict(result("complete"), ledger=PARTIAL), True),
                (dict(result("complete"), ledger=dict(LEDGER, counts=counts)), True),
                (dict(result("complete"), ledger=None), True)):
            with self.subTest(value=value), self.assertRaises(ValueError):
                m.valid_result(value, ok)

    @unittest.skipUnless(os.getenv("RUN_DISPOSABLE_LEDGER_PG"), "requires isolated local PG17")
    def test_disposable_ledger_sql(self):
        sql = (ROOT / m.SOURCE / "ledger.sql").read_text()
        import re
        rows = re.findall(r"\('([^']+)','([0-9a-f]{64})',(true|false)\)", sql)
        with tempfile.TemporaryDirectory(dir="/tmp") as d:
            data = str(Path(d) / "data")
            # The CI service supplies PG17 binaries. Create an isolated cluster with a private Unix socket.
            container, prefix = os.getenv("POSTGRES_CONTAINER"), []
            if container:
                self.assertRegex(container, r"^[0-9a-f]{64}$")
                prefix = ["docker", "exec", "--user", "postgres", container]
                d = subprocess.check_output(prefix + ["mktemp", "-d"], text=True).strip()
                self.assertRegex(d, r"^/tmp/tmp[.][A-Za-z0-9]+$")
                data = d + "/data"
            subprocess.run(prefix + ["initdb", "-U", "postgres", "-D", data, "--auth-local=trust", "--auth-host=reject"],
                           check=True, stdout=subprocess.DEVNULL)
            ctl = prefix + ["pg_ctl", "-D", data, "-w"]
            subprocess.run(ctl + ["-l", d + "/pg.log", "-o", "-k " + d + " -c listen_addresses=''", "start"], check=True)
            try:
                def query(statement):
                    return subprocess.check_output(prefix + ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "postgres",
                                                             "-h", d, "-d", "postgres", "-c", statement], text=True)

                def check():
                    out = query("BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;" + sql + ";ROLLBACK")
                    return {state: (int(count), names[1:-1].split(",") if names else None)
                            for state, count, names in (line.split("|") for line in out.splitlines())}
                self.assertEqual(int(query("SHOW server_version_num")) // 10000, 17)
                query("CREATE TABLE control_schema_migrations(name text PRIMARY KEY, checksum text)")
                insert = lambda chosen: query("INSERT INTO control_schema_migrations VALUES " +
                                              ",".join("('%s','%s')" % row[:2] for row in chosen))
                insert(row for row in rows if row[2] == "true")
                new = m.FILES["pending"]
                self.assertEqual(check(), {"baseline_match": (167, None), "pending": (6, new)})
                insert(row for row in rows if row[0] == new[0])
                self.assertEqual(check(), {"already_applied": (1, new[:1]), "baseline_match": (167, None), "pending": (5, new[1:])})
                insert(row for row in rows if row[0] in new[1:])
                self.assertEqual(check(), {"already_applied": (6, new), "baseline_match": (167, None)})
                query("DELETE FROM control_schema_migrations WHERE name=(SELECT min(name) FROM control_schema_migrations); "
                      "UPDATE control_schema_migrations SET checksum='wrong' WHERE name LIKE '0179%'; "
                      "INSERT INTO control_schema_migrations VALUES ('other.sql','extra')")
                self.assertEqual({state: count for state, (count, _) in check().items()},
                                 {"already_applied": 5, "baseline_match": 166, "checksum_drift": 1, "extra": 1, "missing_baseline": 1})
            finally:
                subprocess.run(ctl + ["-m", "immediate", "stop"], check=True, stdout=subprocess.DEVNULL)
                if container:
                    subprocess.run(prefix + ["rm", "-rf", d], check=True)

    def test_wrong_modes_refuse_before_input_or_tools(self):
        for mode in (None, "", "apply", "rollback", "prod-connection-preflight", "prod-ledger-preflight"):
            with patch.dict(os.environ, {}, clear=True), patch.object(m, "validate") as read:
                if mode is not None:
                    os.environ["MODE"] = mode
                with self.assertRaises(ValueError):
                    m.run(Path("/must-not-read"))
                read.assert_not_called()
            env = dict(os.environ)
            env["MODE"] = mode or ""
            child = subprocess.run(["bash", str(SELFHOST / "ledger-prod-0181-entry.sh"),
                                    m.MODE, "/must-not-read"], env=env, capture_output=True)
            self.assertEqual(child.returncode, 2)
        child = subprocess.run(["bash", str(SELFHOST / "ledger-prod-0181-entry.sh"),
                                "apply", "/must-not-read"],
                               env={**os.environ, "MODE": m.MODE}, capture_output=True)
        self.assertEqual(child.returncode, 2)

    def drive(self, root, completion="complete", uncertain=False, rotate=False):

        job = json.loads(m.render(ROOT)[1])
        calls = []
        ok = completion == "complete"
        pod = {"metadata": {"name": "ledger-pod", "ownerReferences": [
            {"kind": "Job", "uid": "abcde123-4567-4321-9843-0123456789ab", "controller": True}]},
            "spec": copy.deepcopy(job["spec"]["template"]["spec"])}
        pod["metadata"]["namespace"] = "example-namespace"
        pod["status"] = {"phase": "Succeeded" if ok else "Failed", "containerStatuses": [
            {"name": "ledger-check", "restartCount": 0, "state": {"terminated": {"exitCode": 0 if ok else 1}}}]}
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
                self.assertEqual(args[-2:], ["-c", "ledger-check"])
                return json.dumps(result(completion)).encode()
            raise AssertionError("unexpected operation")

        progress = m.t.Progress(root / "report", kind=m.KIND, prefix="ledger-preflight")
        before = {"uid": "resource-uid", "resourceVersion": "1"}
        after = dict(before, resourceVersion="2") if rotate else before
        with patch.object(m.t, "invoke", side_effect=invoke), patch.object(m.c, "metadata",
                side_effect=[before, before, before, after]), patch.dict(
                    os.environ, BUILD), patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
            try:
                return m.run(root, progress), calls
            except Exception as error:
                progress.failed()
                return error, calls

    def test_controller_receipt_and_failed_job_before_ttl(self):
        for stage, uncertain in (("complete", False), ("authentication", False),
                                 ("target_mismatch", False), ("ledger_mismatch", False), ("private", False), ("tls", True)):
            with tempfile.TemporaryDirectory() as tmp, patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                root = Path(tmp)
                env = fixture(root)
                report, calls = self.drive(root, stage, uncertain)
                self.assertEqual(sum(a[3:4] == ["create"] for a in calls), 1)
                self.assertFalse(any("delete" in a or "patch" in a or "helm" in a for a in calls))
                out = root / "report"
                if stage == "complete":
                    self.assertIsInstance(report, dict)
                    (out / "ledger-preflight.json").write_text(json.dumps(report))
                    (out / "log.txt").write_text(m.LOG_RECEIPT)
                    progress = json.loads((out / "ledger-preflight-progress.json").read_text())
                    progress.update(outcome="completed", stage="completed")
                    (out / "ledger-preflight-progress.json").write_text(json.dumps(progress))
                    m.receipt(env, out)
                else:
                    self.assertIsInstance(report, Exception)
                    with self.assertRaises(ValueError):
                        m.receipt(env, out)
                receipt = json.loads((root / "ledger-receipt.json").read_text())
                self.assertEqual(receipt["probe_stage"], "unclassified" if uncertain or stage == "private" else stage)
                self.assertEqual(receipt["ok"], stage == "complete")
                self.assertEqual(receipt["metadata_revalidated"], not uncertain and stage != "private")
                reported = result(stage) if stage in ("complete", "target_mismatch", "ledger_mismatch") else {}
                self.assertEqual((receipt["target"], receipt["ledger"]), (reported.get("target"), reported.get("ledger")))
                self.assertFalse(receipt["retry_authorized"])
                self.assertNotIn("private", json.dumps(receipt))
                self.assertEqual(receipt["job_uid"], None if uncertain else UID)

    def test_failed_probe_requires_matching_metadata_for_attribution(self):
        for rotate in (True, False):
            with self.subTest(rotate=rotate), tempfile.TemporaryDirectory() as tmp, patch.dict(
                    m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                root = Path(tmp)
                env = fixture(root)
                report, _ = self.drive(root, "authentication", rotate=rotate)
                self.assertIsInstance(report, ValueError)
                with self.assertRaises(ValueError):
                    m.receipt(env, root / "report")
                receipt = json.loads((root / "ledger-receipt.json").read_text())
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
                    m.c.verify_build(manifest)
            invoke.assert_not_called()
            for reject in (dict(good, Account="100000000002"), dict(good, Arn="other")):
                invoke.return_value = json.dumps(reject).encode()
                with self.assertRaises(ValueError):
                    m.c.verify_build(manifest)
            invoke.side_effect = [json.dumps(good).encode(), b"other-cluster"]
            with self.assertRaises(ValueError):
                m.c.verify_build(manifest)
        with patch.object(m.c, "metadata_proxy") as proxy:
            for key in RESOURCES:
                with self.assertRaises(ValueError):
                    m.c.metadata(dict(RESOURCES, **{key: "wrong"}), "secret")
            proxy.assert_not_called()

    @unittest.skipUnless(shutil.which("sha256sum"), "GitHub runner uses sha256sum")
    def test_paired_caller_gate(self):
        import yaml
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-prod-0181.yml").read_text())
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
                        CALLER_REF=f"example/site/.github/workflows/prod-control-ledger-0181.yml@refs/heads/main",
                        CALLER_SHA="a" * 40, GITHUB_SHA="a" * 40, WORKFLOW_SHA=sha, TOOLS_REF=sha,
                        WORKFLOW_REF=f"AgentWorkforce/infra/.github/workflows/selfhost-ci-ledger-prod-0181.yml@{sha}",
                        DIAGNOSTIC_DIR=f"environments/example-env/diagnostics/control-ledger-0181/{purpose}")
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
        workflow = yaml.safe_load((ROOT / ".github/workflows/selfhost-ci-ledger-prod-0181.yml").read_text())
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
                        commands.index("ci_ledger_prod_0181.py bundle"))
        self.assertIn("MODE=prod-ledger-0181-preflight", commands)
        self.assertIn("ci_ledger_prod_0181.py verify-report", commands)
        self.assertIn("diagnostics/control-ledger-0181/preflight", commands)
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
