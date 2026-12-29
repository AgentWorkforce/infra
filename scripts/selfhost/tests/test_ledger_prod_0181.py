"""Production 0181 and 0182 ledger checks, under fake AWS, Kubernetes and pg clients."""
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


def fixture(root, dirname="env", policy=m.PREFLIGHT):
    directory = root / dirname
    directory.mkdir()
    (directory / "diagnostic.json").write_text(json.dumps(m.descriptor(RESOURCES, policy)))
    (directory / "job.json").write_bytes(m.render(ROOT, policy)[1])
    return directory


UID = "abcde123-4567-4321-9843-0123456789ab"
LEDGER = {"counts": {**dict.fromkeys(m.STATES, 0), "baseline_match": 167, "pending": 6},
          "pending": m.FILES["pending"], "already_applied": []}
PARTIAL = {"counts": {**dict.fromkeys(m.STATES, 0), "baseline_match": 167, "pending": 5, "already_applied": 1},
           "pending": m.FILES["pending"][1:], "already_applied": m.FILES["pending"][:1]}
POOLER = {"kind": "session_pooler", "kind_matches": False, "host_matches": False, "project_matches": True,
          "database_matches": True, "host_sha256": "a" * 64}


APPLIED = {"counts": {**dict.fromkeys(m.STATES, 0), "baseline_match": 167, "already_applied": 6},
           "pending": [], "already_applied": m.FILES["pending"]}


def result(stage, policy=m.PREFLIGHT):
    complete, mismatch = APPLIED if policy is m.APPLIED else LEDGER, PARTIAL
    if policy in (m.PREFLIGHT_0182, m.APPLIED_0182):
        state = "pending" if policy is m.PREFLIGHT_0182 else "already_applied"
        complete = {"counts": {**dict.fromkeys(m.STATES, 0), "baseline_match": 173, state: 1},
                    "pending": [], "already_applied": []}
        complete[state] = ["0182_mcp_chat_callback_timing.sql"]
        mismatch = {"counts": {**dict.fromkeys(m.STATES, 0), "baseline_match": 173, "checksum_drift": 1},
                    "pending": [], "already_applied": []}
    return {"check": policy.check, "ok": stage == "complete", "stage": stage,
            "target": POOLER if stage == "target_mismatch" else None,
            "ledger": {"complete": complete, "ledger_mismatch": mismatch}.get(stage),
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

    def test_0182_extends_all_173_reviewed_checksums(self):
        import re
        def inventory(source):
            return re.findall(r"\('([^']+)','([0-9a-f]{64})',(true|false)\)", (ROOT / source / "ledger.sql").read_text())

        expected = [(name, digest, "true") for name, digest, _ in inventory(m.SOURCE)]
        expected.append(("0182_mcp_chat_callback_timing.sql",
                         "9215e11496d497dd96c42d6706ffe45cf418af15e565c910cad38cebd9bb2be1", "false"))
        self.assertEqual(inventory(m.SOURCE_0182), expected)

    def test_0182_pinned_bundles_and_entry_points(self):
        profiles = (m.PREFLIGHT, m.APPLIED, m.PREFLIGHT_0182, m.APPLIED_0182)
        for profile in (m.PREFLIGHT_0182, m.APPLIED_0182):
            with self.subTest(profile=profile.kind), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                site = fixture(root, profile.purpose, profile)
                out = root / "bundle.tgz"
                self.assertEqual(m.bundle(site, ROOT, out, profile), m.bundle(site, ROOT, out, profile))
                expected = {"RUNNER_SHA": profile.runner_sha, "JOB_SHA": profile.job_sha}
                pins = subprocess.check_output([sys.executable, "-B", str(SELFHOST / profile.wrapper), "pins"])
                self.assertEqual(json.loads(pins), expected)
                with tarfile.open(out) as archive:
                    prefix = "infra/scripts/selfhost/"
                    self.assertEqual(set(archive.getnames()), {"env/diagnostic.json", "env/job.json",
                        *(prefix + name for name in ("ci-deploy.sh", "ci_connection_preflight.py", "ci_connection_prod.py",
                                                    "ci_ledger_prod_0181.py", profile.wrapper))})
                    entry = archive.extractfile(prefix + "ci-deploy.sh").read()
                    self.assertIn(profile.wrapper.encode(), entry)
                    self.assertEqual(entry, (SELFHOST / profile.entry).read_bytes())
                    self.assertEqual(m.sha256(archive.extractfile("env/job.json").read()), profile.job_sha)
                for other in profiles:
                    if other is profile:
                        continue
                    with self.assertRaises(ValueError):
                        m.bundle(site, ROOT, out, other)
                    with self.assertRaises(ValueError):
                        m.valid_result(result("complete", other), policy=profile)
                    with self.assertRaises(ValueError):
                        m.valid_result(dict(result("complete", profile), check=other.check), policy=other)
                for wrong in ("", "apply", "rollback", *(x.mode for x in profiles if x is not profile)):
                    with patch.dict(os.environ, {"MODE": wrong}), self.assertRaisesRegex(ValueError, "explicit_mode_required"):
                        m.run(root, policy=profile)
                    for arg, mode in ((wrong, profile.mode), (profile.mode, wrong)):
                        failed = subprocess.run(["bash", str(SELFHOST / profile.entry), arg, "/never"],
                                                env={**os.environ, "MODE": mode}, capture_output=True)
                        self.assertEqual(failed.returncode, 2)

    def test_probe_for_each_connection_type(self):
        self.exercise_probe(m.PREFLIGHT)
        self.exercise_probe(m.APPLIED)
        self.exercise_probe(m.PREFLIGHT_0182)
        self.exercise_probe(m.APPLIED_0182)

    def exercise_probe(self, policy):
        project = "abcdefghijklmnopqrst"
        for connection, host in (("direct", "db." + project + ".supabase.co"),
                                 ("session_pooler", "aws-0-example.pooler.supabase.com"),
                                 ("transaction_pooler", "aws-0-example.pooler.supabase.com")):
            target = {"connection": connection, "database_host_sha256": m.sha256(host),
                      "project_host_sha256": m.sha256("db." + project + ".supabase.co")}
            with self.subTest(connection=connection), patch.dict(m.TARGET, target):
                data = {"runner": m.render(ROOT, policy)[0], "applied": policy in (m.APPLIED, m.APPLIED_0182),
                        "target": m.TARGET, "files": m.inventory(policy)[1], "project": project, "host": host}
                done = subprocess.run(["node", str(SELFHOST / "tests/ledger-prod-0181.cjs")], input=json.dumps(data),
                                      timeout=30, capture_output=True, text=True)
                self.assertEqual((done.returncode, done.stdout), (0, "all probe checks passed\n"), done.stderr)
        with patch.dict(m.TARGET, {"connection": "other"}), self.assertRaises(ValueError):
            m.render(ROOT)

    def test_changed_target_needs_new_pins(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(m.TARGET, {"database": "changed"}):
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
                def verify_applied(exact):
                    rows = check()
                    facts = {"counts": {k: rows.get(k, (0, None))[0] for k in m.STATES},
                             "already_applied": rows.get("already_applied", (0, []))[1],
                             "pending": rows.get("pending", (0, []))[1]}
                    m.valid_ledger(facts, exact, m.APPLIED)
                    with self.assertRaises(ValueError):
                        m.valid_ledger(facts, not exact, m.APPLIED)

                self.assertEqual(int(query("SHOW server_version_num")) // 10000, 17)
                query("CREATE TABLE control_schema_migrations(name text PRIMARY KEY, checksum text)")
                insert = lambda chosen: query("INSERT INTO control_schema_migrations VALUES " +
                                              ",".join("('%s','%s')" % row[:2] for row in chosen))
                insert(row for row in rows if row[2] == "true")
                new = m.FILES["pending"]
                self.assertEqual(check(), {"baseline_match": (167, None), "pending": (6, new)})
                verify_applied(False)
                insert(row for row in rows if row[0] == new[0])
                self.assertEqual(check(), {"already_applied": (1, new[:1]), "baseline_match": (167, None), "pending": (5, new[1:])})
                verify_applied(False)
                insert(row for row in rows if row[0] in new[1:])
                self.assertEqual(check(), {"already_applied": (6, new), "baseline_match": (167, None)})
                verify_applied(True)
                # Start the next check on the exact 173-row ledger just proven above.
                sql_0181 = sql
                sql = (ROOT / m.SOURCE_0182 / "ledger.sql").read_text()

                def verify_0182(expected):
                    observed = check()
                    facts = {"counts": {k: observed.get(k, (0, None))[0] for k in m.STATES},
                             "already_applied": observed.get("already_applied", (0, []))[1],
                             "pending": observed.get("pending", (0, []))[1]}
                    for profile in (m.PREFLIGHT_0182, m.APPLIED_0182):
                        m.valid_ledger(facts, profile is expected, profile)
                        with self.assertRaises(ValueError):
                            m.valid_ledger(facts, profile is not expected, profile)

                verify_0182(m.PREFLIGHT_0182)
                query("INSERT INTO control_schema_migrations VALUES ('0182_mcp_chat_callback_timing.sql',"
                      "'9215e11496d497dd96c42d6706ffe45cf418af15e565c910cad38cebd9bb2be1')")
                verify_0182(m.APPLIED_0182)
                query("UPDATE control_schema_migrations SET checksum='wrong' WHERE name LIKE '0182%'")
                verify_0182(None)
                query("DELETE FROM control_schema_migrations WHERE name LIKE '0182%'")
                sql = sql_0181
                query("DELETE FROM control_schema_migrations WHERE name=(SELECT min(name) FROM control_schema_migrations); "
                      "UPDATE control_schema_migrations SET checksum='wrong' WHERE name LIKE '0179%'; "
                      "INSERT INTO control_schema_migrations VALUES ('other.sql','extra')")
                self.assertEqual({state: count for state, (count, _) in check().items()},
                                 {"already_applied": 5, "baseline_match": 166, "checksum_drift": 1, "extra": 1, "missing_baseline": 1})
                verify_applied(False)
                sql = (ROOT / m.SOURCE_0182 / "ledger.sql").read_text()
                verify_0182(None)
            finally:
                subprocess.run(ctl + ["-m", "immediate", "stop"], check=True, stdout=subprocess.DEVNULL)
                if container:
                    subprocess.run(prefix + ["rm", "-rf", d], check=True)

    def test_applied_profile_does_not_accept_preflight_inputs_or_results(self):
        post = m.APPLIED
        runner, job = m.render(ROOT, post)
        self.assertEqual((m.sha256(runner), m.sha256(job)), (post.runner_sha, post.job_sha))
        self.assertNotEqual((post.runner_sha, post.job_sha), (m.RUNNER_SHA, m.JOB_SHA))
        self.assertEqual(json.loads(job)["metadata"]["name"], post.job_name)
        for policy, other in [(post, m.PREFLIGHT), (m.PREFLIGHT, post)]:
            with self.assertRaises(ValueError):
                m.valid_result(result("complete", other), policy=policy)
            with self.assertRaises(ValueError):
                m.valid_result(dict(result("complete", other), check=policy.check), policy=policy)
            with patch.dict(os.environ, {"MODE": other.mode}), self.assertRaises(ValueError):
                m.run(Path("/never"), policy=policy)
            entry = subprocess.run(["bash", str(SELFHOST / policy.entry), other.mode, "/never"],
                                   env={**os.environ, "MODE": policy.mode}, capture_output=True)
            self.assertEqual(entry.returncode, 2)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            site = fixture(root, "applied", post)
            output = root / "bundle.tgz"
            self.assertEqual(m.bundle(site, ROOT, output, post), m.bundle(site, ROOT, output, post))
            with tarfile.open(output) as archive:
                self.assertIn("infra/scripts/selfhost/ci_ledger_prod_0181_applied.py", archive.getnames())
                self.assertEqual(archive.extractfile("env/job.json").read(), job)
                self.assertEqual(archive.extractfile("infra/scripts/selfhost/ci-deploy.sh").read(),
                                 (SELFHOST / post.entry).read_bytes())
            with self.assertRaises(ValueError):
                m.bundle(site, ROOT, output)
            (site / "job.json").write_bytes(m.render(ROOT)[1])
            with self.assertRaises(ValueError):
                m.validate(site, site / "job.json", post)
            (site / "diagnostic.json").write_text(json.dumps(m.descriptor(RESOURCES)))
            with self.assertRaises(ValueError):
                m.bundle(site, ROOT, output, post)

    def test_applied_requires_all_six_exact_names_and_no_other_state(self):
        for count in range(7):
            names = m.FILES["pending"]
            observed = {"counts": {**APPLIED["counts"], "already_applied": count, "pending": 6 - count},
                        "pending": names[count:], "already_applied": names[:count]}
            m.valid_ledger(observed, count == 6, m.APPLIED)
            with self.assertRaises(ValueError):
                m.valid_ledger(observed, count != 6, m.APPLIED)
        for state in ("extra", "missing_baseline", "checksum_drift"):
            with self.assertRaises(ValueError):
                m.valid_ledger(dict(APPLIED, counts={**APPLIED["counts"], state: 1}), True, m.APPLIED)
        with self.assertRaises(ValueError):
            m.valid_ledger(dict(APPLIED, already_applied=m.FILES["pending"][:1] * 6), True, m.APPLIED)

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

    def drive(self, root, completion="complete", uncertain=False, rotate=False, policy=m.PREFLIGHT):

        job = json.loads(m.render(ROOT, policy)[1])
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
                return json.dumps(result(completion, policy)).encode()
            raise AssertionError("unexpected operation")

        progress = m.t.Progress(root / "report", kind=policy.kind, prefix="ledger-preflight")
        before = {"uid": "resource-uid", "resourceVersion": "1"}
        after = dict(before, resourceVersion="2") if rotate else before
        with patch.object(m.t, "invoke", side_effect=invoke), patch.object(m.c, "metadata",
                side_effect=[before, before, before, after]), patch.dict(
                    os.environ, {**BUILD, "MODE": policy.mode}), patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
            try:
                return m.run(root, progress, policy), calls
            except Exception as error:
                progress.failed()
                return error, calls

    def test_controller_receipt_and_failed_job_before_ttl(self):
        self.exercise_controller(m.PREFLIGHT)
        self.exercise_controller(m.APPLIED)
        self.exercise_controller(m.PREFLIGHT_0182)
        self.exercise_controller(m.APPLIED_0182)

    def exercise_controller(self, policy):
        for stage, uncertain in (("complete", False), ("authentication", False),
                                 ("target_mismatch", False), ("ledger_mismatch", False), ("private", False), ("tls", True)):
            with tempfile.TemporaryDirectory() as tmp, patch.dict(m.TARGET, {"account_sha256": ACCOUNT_SHA}):
                root = Path(tmp)
                env = fixture(root, policy=policy)
                report, calls = self.drive(root, stage, uncertain, policy=policy)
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
                    m.receipt(env, out, policy)
                else:
                    self.assertIsInstance(report, Exception)
                    with self.assertRaises(ValueError):
                        m.receipt(env, out, policy)
                receipt = json.loads((root / "ledger-receipt.json").read_text())
                self.assertEqual(receipt["probe_stage"], "unclassified" if uncertain or stage == "private" else stage)
                self.assertEqual(receipt["kind"], policy.kind)
                self.assertEqual(receipt["ok"], stage == "complete")
                self.assertEqual(receipt["metadata_revalidated"], not uncertain and stage != "private")
                reported = result(stage, policy) if stage in ("complete", "target_mismatch", "ledger_mismatch") else {}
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
        for version in ("0181", "0182"):
            self.exercise_caller("", "preflight", version)
            self.exercise_caller("-applied", "applied", version)

    def exercise_caller(self, suffix, purpose, version):
        import yaml
        workflow = yaml.safe_load((ROOT / f".github/workflows/selfhost-ci-ledger-prod-{version}{suffix}.yml").read_text())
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
        base = dict(**bindings, PATH=os.environ["PATH"], CALLER_IDS="1:2", CALLER_REPO="example/site",
                    CALLER_REF=f"example/site/.github/workflows/prod-control-ledger-{version}{suffix}.yml@refs/heads/main",
                    CALLER_SHA="a" * 40, GITHUB_SHA="a" * 40, WORKFLOW_SHA=sha, TOOLS_REF=sha,
                    WORKFLOW_REF=f"AgentWorkforce/infra/.github/workflows/selfhost-ci-ledger-prod-{version}{suffix}.yml@{sha}",
                    DIAGNOSTIC_DIR=f"environments/example-env/diagnostics/control-ledger-{version}/{purpose}")
        def status(**changes):
            return subprocess.run(["bash", "-c", gate], env={**base, **changes}, timeout=10).returncode
        self.assertEqual(status(), 0)
        for key in set(base) - {"PATH"}:
            self.assertNotEqual(status(**{key: "other"}), 0)
        for field in ("CALLER_REF", "WORKFLOW_REF", "DIAGNOSTIC_DIR"):
            self.assertNotEqual(status(**{field: base[field].replace(version, "0182" if version == "0181" else "0181")}), 0)
        if suffix:
            for field in ("CALLER_REF", "WORKFLOW_REF"):
                self.assertNotEqual(status(**{field: base[field].replace(suffix, "")}), 0)
        other = "applied" if purpose == "preflight" else "preflight"
        self.assertNotEqual(status(DIAGNOSTIC_DIR=base["DIAGNOSTIC_DIR"].replace(purpose, other)), 0)
        self.assertNotEqual(status(WORKFLOW_REF=base["WORKFLOW_REF"].replace(sha, "main")), 0)

    def test_workflow_manual_main_first_attempt_shared_lock_fixed_paths(self):
        for version in ("0181", "0182"):
            self.exercise_workflow("", "preflight", "", version)
            self.exercise_workflow("-applied", "applied", "_applied", version)

    def exercise_workflow(self, suffix, purpose, script, version):
        import yaml
        workflow = yaml.safe_load((ROOT / f".github/workflows/selfhost-ci-ledger-prod-{version}{suffix}.yml").read_text())
        self.assertEqual(set(workflow.get("on", workflow.get(True))), {"workflow_call"})
        job = workflow["jobs"]["ledger-" + purpose]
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
                        commands.index(f"ci_ledger_prod_{version}{script}.py bundle"))
        self.assertIn(f"MODE=prod-ledger-{version}-{purpose}", commands)
        self.assertIn(f"ci_ledger_prod_{version}{script}.py verify-report", commands)
        self.assertIn(f"diagnostics/control-ledger-{version}/{purpose}", commands)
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
