"""Local target ownership, host changes, and real native Helm composition."""
import json
import io
import ipaddress
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import yaml

from local_host_setup import host_contents
import local_host_setup
import local_stack
from local_stack import LocalStack, ROOT, read_model_key, check_selection, selected_images
from stack import StackError


class LocalTests(unittest.TestCase):
    def test_dependency_graph_change_refreshes_packages_without_repeating_bootstrap(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for chart in ("agent-relay", "sessions-pipeline"):
                directory = root / "charts" / chart
                directory.mkdir(parents=True)
                for name in ("Chart.yaml", "Chart.lock"):
                    (directory / name).write_text("old metadata\n")
            stack = LocalStack.__new__(LocalStack)
            stack.state = root / "state"; stack.state.mkdir()
            completed = ["chart-dependencies", "databases", "control", "pipeline-schema"]
            (stack.state / "phases.json").write_text(json.dumps(completed))
            builds = []
            stack.dependencies = lambda: builds.append("rebuilt")
            with patch.object(local_stack, "ROOT", root):
                stack.chart_dependencies()
                stack.chart_dependencies()
                self.assertEqual(builds, ["rebuilt"])
                (root / "charts/agent-relay/Chart.lock").write_text("removed history dependency\n")
                stack.chart_dependencies()
                self.assertEqual(builds, ["rebuilt", "rebuilt"])
            self.assertTrue(set(completed) <= set(json.loads((stack.state / "phases.json").read_text())))

    def test_postgres_cast_identities_have_schema_ownership_and_dml_without_database_ownership(self):
        queries = []
        stack = object.__new__(LocalStack)
        stack.sql = lambda database, sql: queries.append((database, sql))
        stack.databases({key: "fixture-password" for key in (
            "hoop", "control_owner", "control_api_runtime", "relaycast_owner", "relaycast_runtime")})
        admin = queries[0][1]
        self.assertIn("CREATE DATABASE relaycast;", admin)
        self.assertNotIn("DATABASE relaycast OWNER", admin)
        cast = next(sql for database, sql in queries if database == "relaycast")
        for required in ("ALTER SCHEMA public OWNER TO relaycast_owner", "REVOKE CREATE ON SCHEMA public FROM PUBLIC",
                "GRANT USAGE ON SCHEMA public TO relaycast_runtime", "GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO relaycast_runtime",
                "GRANT SELECT, USAGE, UPDATE ON SEQUENCES TO relaycast_runtime", "REVOKE TEMP, CREATE ON DATABASE relaycast FROM PUBLIC",
                "GRANT TEMP ON DATABASE relaycast TO relaycast_owner"):
            self.assertIn(required, cast)
        url = local_stack.pgurl("relaycast_runtime", {"relaycast_runtime": "fixture"}, None, "relaycast")
        self.assertEqual(url.split("?", 1)[1], "sslmode=verify-full")

    def test_actor_dev_state_can_use_an_existing_pvc_without_changing_default(self):
        command = ["helm", "template", "ci", "charts/relaycast", "-n", "ci",
            "-f", "charts/relaycast/ci/durable-actors-dev-values.yaml"]
        for claim in ("", "local-relaycast-actors"):
            with self.subTest(claim=claim):
                result = subprocess.run(command + ["--set-string", "runtime.durableActors.devRuntime.existingClaim=" + claim],
                    cwd=ROOT, text=True, capture_output=True, check=True)
                deployment = next(d for d in yaml.safe_load_all(result.stdout) if d and d["kind"] == "Deployment")
                self.assertEqual(deployment["spec"]["replicas"], 1)
                self.assertEqual(deployment["spec"]["strategy"]["type"], "Recreate")
                pod = deployment["spec"]["template"]["spec"]
                state = next(v for v in pod["volumes"] if v["name"] == "dev-data")
                self.assertEqual(state, {"name": "dev-data", **({"persistentVolumeClaim": {"claimName": claim}} if claim else {"emptyDir": {}})})
                sidecar = next(c for c in pod["containers"] if c["name"] == "durable-actors-dev")
                self.assertIn({"name": "dev-data", "mountPath": "/data"}, sidecar["volumeMounts"])
        for override, expected in (("runtime.durableActors.devRuntime.existingClaim=true", "must be a string"),
                ("runtime.durableActors.devRuntime.existingClaim=../other", "must name a Kubernetes PVC"),
                ("runtime.durableActors.devRuntime.existingClaim=state,runtime.durableActors.devRuntime.enabled=false", "requires devRuntime.enabled=true")):
            with self.subTest(override=override):
                result = subprocess.run(command + ["--set", override], cwd=ROOT, text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stderr)

    def candidate_fixture(self, root):
        spec = importlib.util.spec_from_file_location("candidate_test_helper", ROOT / "scripts/release/update-release-candidate.py")
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        ledger = {"schema": 1, "version": "2026.11.1", "pins": {
            name: {"repository": entry["imageRepository"], "digest": "sha256:" + str(index) * 64,
                "sourceRepository": entry["sourceRepository"], "sourceRevision": "b" * 40}
            for index, (name, entry) in enumerate(helper.COMPONENTS.items(), 1)}}
        ledger["pins"]["sessions-pipeline"]["publishRunId"] = 11111111111
        directory = root / "releases/agent-relay-2026.11.1"
        directory.mkdir(parents=True)
        pins, values = directory / "pins.json", directory / "values.yaml"
        pins.write_text(json.dumps(ledger))
        values.write_text(helper.render_values(ledger))
        return helper, ledger, pins, values

    def test_candidate_selector_preserves_default_and_rejects_preview_mix(self):
        base = {"unchanged": True}
        self.assertIs(local_stack.candidate_profile(base, environ={}), base)
        for version in ("../2026.11.1", "2026.11.1-beta.1", "02026.11.1", " 2026.11.1"):
            with self.subTest(version=version), self.assertRaisesRegex(StackError, "strict stable"):
                local_stack.candidate_profile(base, environ={"LOCAL_RELEASE_CANDIDATE": version})
        with self.assertRaisesRegex(StackError, "cannot be combined"):
            local_stack.candidate_profile(base, environ={"LOCAL_RELEASE_CANDIDATE": "2026.11.1", "LOCAL_DESKTOP_RELEASES": "1"})

    def test_candidate_selector_refuses_missing_drifted_incomplete_and_redirected_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            environ = {"LOCAL_RELEASE_CANDIDATE": "2026.11.1"}
            with self.assertRaisesRegex(StackError, "validation failed"):
                local_stack.candidate_profile({}, root, environ)
            helper, ledger, pins, values = self.candidate_fixture(root)
            canonical = values.read_text()
            values.write_text(canonical + "unexpected: true\n")
            with self.assertRaisesRegex(StackError, "validation failed"):
                local_stack.candidate_profile({}, root, environ)
            values.write_text(canonical)
            ledger["pins"].pop("relay-control")
            pins.write_text(json.dumps(ledger))
            values.write_text(helper.render_values(ledger))
            with self.assertRaisesRegex(StackError, "validation failed"):
                local_stack.candidate_profile({}, root, environ)
            ledger["pins"]["relay-webapp"]["repository"] = "ghcr.io/unexpected/webapp"
            pins.write_text(json.dumps(ledger))
            with self.assertRaisesRegex(StackError, "validation failed"):
                local_stack.candidate_profile({}, root, environ)
            pins.unlink()
            pins.symlink_to(values)
            with self.assertRaisesRegex(StackError, "symlinks"):
                local_stack.candidate_profile({}, root, environ)

    def test_candidate_images_reach_real_native_render_without_preview_env_or_policy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, ledger, _, _ = self.candidate_fixture(root)
            base = yaml.safe_load((ROOT / "charts/agent-relay/values-eks.yaml").read_text())
            profile = local_stack.candidate_profile(base, root, {"LOCAL_RELEASE_CANDIDATE": "2026.11.1"})
            self.assertNotEqual(profile["relay-control"]["image"], base["relay-control"]["image"])
            self.assertEqual(profile["relay-control"]["selectedFeatures"], base["relay-control"]["selectedFeatures"])
            references = {name: value["repository"] + "@" + value["digest"] for name, value in ledger["pins"].items()}
            for name in ("ci/agent-relay/kind/local-values.yaml", "ci/agent-relay/kind/desktop-releases-values.yaml",
                    "charts/agent-relay/values-eks.yaml", "charts/agent-relay/values-scrub-wasm-bindgen.yaml",
                    "charts/session-read-api/values.yaml", "scripts/release/update-release-candidate.py",
                    "ci/agent-relay/kind/relaycast-actors-source.json", "ci/agent-relay/kind/relaycast-actors-dev.Dockerfile"):
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / name, target)
            program = "import sys,json;from pathlib import Path;sys.path.insert(0,'ci/agent-relay/kind');import stack;stack.ROOT=Path(sys.argv[1]);import local_stack as s;print(json.dumps(s.selected_images()))"
            environ = {**os.environ, "LOCAL_RELEASE_CANDIDATE": "2026.11.1"}
            environ.pop("LOCAL_DESKTOP_RELEASES", None)
            process = subprocess.run([sys.executable, "-c", program, str(root)], cwd=ROOT, env=environ, capture_output=True, text=True, check=True)
            actual = json.loads(process.stdout)
            self.assertEqual([actual[key] for key in ("control", "webapp", "pipeline")],
                [references[name] for name in ("relay-control", "relay-webapp", "sessions-pipeline")])
            with patch.multiple(local_stack, PROFILE_VALUES=profile, DESKTOP_RELEASES=False,
                    CONTROL=references["relay-control"], WEBAPP=references["relay-webapp"], PIPELINE=references["sessions-pipeline"]):
                selected = selected_images()
                self.assertEqual([selected[key] for key in ("control", "webapp", "pipeline")],
                    [references[name] for name in ("relay-control", "relay-webapp", "sessions-pipeline")])
                self.assert_final_render(experimental=False, profile=profile)

    def test_desktop_releases_opt_in_is_explicit_and_defaults_off(self):
        for environ in ({}, {"LOCAL_DESKTOP_RELEASES": ""}, {"LOCAL_DESKTOP_RELEASES": "0"}):
            self.assertFalse(local_stack.desktop_releases_enabled(environ))
        self.assertTrue(local_stack.desktop_releases_enabled({"LOCAL_DESKTOP_RELEASES": "1"}))
        for value in ("true", "on", "2", " 1"):
            with self.assertRaises(StackError):
                local_stack.desktop_releases_enabled({"LOCAL_DESKTOP_RELEASES": value})

    def test_fresh_process_selects_release_images_unless_explicitly_opted_in(self):
        program = "import sys,json;sys.path.insert(0,'ci/agent-relay/kind');import local_stack as s;print(json.dumps([s.DESKTOP_RELEASES,s.CONTROL,s.WEBAPP]))"
        for enabled in (False, True):
            environ = dict(os.environ)
            environ.pop("LOCAL_DESKTOP_RELEASES", None)
            if enabled:
                environ["LOCAL_DESKTOP_RELEASES"] = "1"
            result = subprocess.run([sys.executable, "-c", program], cwd=ROOT, env=environ, capture_output=True, text=True, check=True)
            self.assertEqual(json.loads(result.stdout), [enabled, *local_stack.profile_images(enabled)])

    def test_fresh_reader_uses_managed_values_when_chart_reserves_environment(self):
        reader = {"extraEnv": [{"name": "READ_API_SESSION_QUERY", "value": "true"}]}
        with patch.object(local_stack, "READER_VALUES", {"turns": {"assumeNoLegacy": False},
                "timing": {"assumeNoTurns": False}, "canonical": {"pinLaggingPointer": False}}):
            local_stack.fresh_reader(reader)
        self.assertEqual(reader, {"turns": {"assumeNoLegacy": True}, "timing": {"assumeNoTurns": True}, "canonical": {"pinLaggingPointer": True},
            "extraEnv": [{"name": "READ_API_SESSION_QUERY", "value": "true"}]})

    def test_services_jobs_keep_the_required_wasm_contract(self):
        stack = LocalStack.__new__(LocalStack)
        stack.k = lambda *args: SimpleNamespace(stdout="")
        with patch.object(stack, "apply") as apply, patch.object(stack, "wait_job"):
            stack.job("migrate", local_stack.PIPELINE, env=[{"name": "SERVICE", "value": "hoopdb-migrate"}])
            container = apply.call_args.args[0]["spec"]["template"]["spec"]["containers"][0]
            env = {e["name"]: e["value"] for e in container["env"]}
            self.assertEqual(env, {"SERVICE": "hoopdb-migrate", "SCRUB_ENGINE": "wasm-bindgen",
                "SCRUB_ENGINE_REQUIRED": "wasm-bindgen", "READER_MAX_RULESET": "10"})
            self.assertEqual(len(container["env"]), len(env))
            stack.job("control-migrate", local_stack.CONTROL)
            self.assertEqual(apply.call_args.args[0]["spec"]["template"]["spec"]["containers"][0]["env"], [])

    def test_tls_consumer_waits_for_current_mount_before_reload_and_records_success(self):
        with tempfile.TemporaryDirectory() as tmp:
            stack = LocalStack.__new__(LocalStack)
            stack.state = Path(tmp)
            stack.leaf_sha = local_stack.hashlib.sha256(b"new certificate").hexdigest()
            responses = iter(["old certificate", "new certificate"])
            loaded = {"leaf": "old certificate", "reloads": 0}
            def command(*args, **kwargs):
                loaded["leaf"] = next(responses)
                return SimpleNamespace(returncode=0, stdout=loaded["leaf"])
            def reload():
                self.assertEqual(loaded["leaf"], "new certificate")
                loaded["reloads"] += 1
            stack.k = command
            with patch.object(local_stack.time, "sleep"):
                stack.reload_leaf_consumer("postgres", "postgres-0", None, "/tls/tls.crt", reload)
                stack.reload_leaf_consumer("postgres", "postgres-0", None, "/tls/tls.crt", reload)
            self.assertEqual(loaded["reloads"], 1)
            self.assertEqual((stack.state / "postgres-tls.sha256").read_text().strip(), stack.leaf_sha)

    def test_tls_reload_failure_retains_old_success_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            stack = LocalStack.__new__(LocalStack)
            stack.state = Path(tmp)
            marker = stack.state / "collector-tls.sha256"
            marker.write_text("old")
            stack.leaf_sha = local_stack.hashlib.sha256(b"new certificate").hexdigest()
            stack.k = lambda *args, **kwargs: SimpleNamespace(returncode=0, stdout="new certificate")
            def fail():
                raise StackError("reload failed")
            with self.assertRaisesRegex(StackError, "reload failed"):
                stack.reload_leaf_consumer("collector", "deployment/telemetry-collector", "tls-proxy", "/tls/tls.crt", fail)
            self.assertEqual(marker.read_text(), "old")

    def test_trust_cleanup_covers_current_and_all_retained_ca_certificates(self):
        with tempfile.TemporaryDirectory() as tmp:
            current, old = Path(tmp) / "ca.crt", Path(tmp) / "old.crt"
            current.write_text("new certificate")
            old.write_text("old certificate")
            with patch.object(local_host_setup.ssl, "PEM_cert_to_DER_cert", side_effect=lambda text: text.encode()), patch.object(local_host_setup, "remove_ca") as remove:
                local_host_setup.remove_saved_cas([current, old])
                self.assertEqual([c.args[0] for c in remove.call_args_list], [current, old])
                remove.reset_mock()
                local_host_setup.remove_saved_cas([current, old], keep=current)
                self.assertEqual([c.args[0] for c in remove.call_args_list], [old])

    def test_teardown_discards_only_dev_config_bound_to_deleted_cluster(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stack = LocalStack.__new__(LocalStack)
            stack.name = "agent-relay-local"
            stack.kubeconfig = root / ".kind/local/kubeconfig"
            stack.env = {"DOCKER_HOST": "unix:///local/docker.sock"}
            path = root / ".kind/dev/config.json"
            path.parent.mkdir(parents=True)
            config = {"clusterUid": "owned-uid", "cluster": stack.name, "context": "kind-" + stack.name,
                "namespace": "agent-relay", "dockerHost": stack.env["DOCKER_HOST"], "kubeconfig": str(stack.kubeconfig.resolve())}
            with patch.object(local_stack, "ROOT", root):
                for key in config:
                    path.write_text(json.dumps({**config, key: "another-target"}))
                    stack.discard_dev_config({"clusterUid": "owned-uid"})
                    self.assertTrue(path.exists(), key)
                path.write_text(json.dumps(config))
                stack.discard_dev_config({"clusterUid": "owned-uid"})
                self.assertFalse(path.exists())
            self.assertTrue(path.parent.exists())

    def pipeline_shutdown_fixture(self, clears_after):
        stack = LocalStack.__new__(LocalStack)
        state = {"scaled": False, "polls": 0}
        names = ("session-native-ingest", "session-native-consumer", "session-read-api", "sessions-session-brief")
        def command(*args, **kwargs):
            if args[0] == "scale":
                state["scaled"] = True
            elif args[:2] == ("get", "deployment"):
                if state["scaled"]:
                    state["polls"] += 1
                return SimpleNamespace(stdout=json.dumps({"items": [
                    {"metadata": {"name": n, "namespace": "agent-relay", "uid": n, "generation": 2 if state["scaled"] else 1,
                        "annotations": {"meta.helm.sh/release-name": "agent-relay"}},
                     "spec": {"replicas": 0 if state["scaled"] else 1, "selector": {"matchLabels": {"app": n}}},
                     "status": {"observedGeneration": 2 if state["scaled"] else 1}} for n in names]}))
            elif args[:2] == ("get", "pods"):
                draining = args[3] == "app=session-native-ingest" and state["polls"] < clears_after
                return SimpleNamespace(stdout=json.dumps({"items": [{"metadata": {"deletionTimestamp": "still-draining"}}] if draining else []}))
            return SimpleNamespace(stdout="")
        stack.k = command
        return stack, state

    def test_migrations_wait_for_terminating_old_pod_to_disappear(self):
        stack, state = self.pipeline_shutdown_fixture(clears_after=3)
        def stage(name, callback):
            self.assertTrue(state["scaled"])
            self.assertEqual(state["polls"], 3)
            callback()
        stack.stage = stage
        with patch.object(stack, "migrate_pipeline") as migrate, patch.object(local_stack.time, "sleep"):
            stack.prepare_pipeline_generation(True)
        migrate.assert_called_once_with()

    def test_shutdown_timeout_preserves_state_and_never_starts_migrations(self):
        stack, state = self.pipeline_shutdown_fixture(clears_after=999)
        clock = {"value": 0}
        with patch.object(stack, "stage") as stage, patch.object(stack, "migrate_pipeline") as migrate, patch.object(local_stack.time, "monotonic", side_effect=lambda: clock["value"]), patch.object(local_stack.time, "sleep", side_effect=lambda seconds: clock.update(value=181)):
            with self.assertRaisesRegex(StackError, "migrations not started.*state preserved"):
                stack.prepare_pipeline_generation(True)
        self.assertTrue(state["scaled"])
        stage.assert_not_called()
        migrate.assert_not_called()

    def test_existing_exact_credential_probe_is_verified_without_reinstalling(self):
        stack = LocalStack.__new__(LocalStack)
        installer = "AS $credential_probe$\nBEGIN RETURN true; END\n$credential_probe$;"
        row = {"owner": "postgres", "definer": True, "config": ["search_path=pg_catalog"], "body": "\nBEGIN RETURN true; END\n"}
        with patch.object(stack, "k", return_value=SimpleNamespace(stdout=json.dumps(row))), patch.object(stack, "sql") as sql:
            stack.ensure_credential_probe(installer)
            sql.assert_not_called()
        for override in ({"owner": "unexpected"}, {"definer": False}, {"body": "changed"}, {"config": None}):
            with patch.object(stack, "k", return_value=SimpleNamespace(stdout=json.dumps({**row, **override}))), patch.object(stack, "sql") as sql:
                with self.assertRaisesRegex(StackError, "no function is overwritten"):
                    stack.ensure_credential_probe(installer)
                sql.assert_not_called()

    def test_missing_credential_probe_uses_official_installer(self):
        stack = LocalStack.__new__(LocalStack)
        with patch.object(stack, "k", return_value=SimpleNamespace(stdout="")), patch.object(stack, "sql") as sql:
            stack.ensure_credential_probe("official installer")
            self.assertEqual(sql.call_args.args, ("hoopdb", "official installer"))

    def test_privileged_bootstraps_include_legacy_export_privacy_role_before_migrations(self):
        # Migration 062030 refuses (42704) unless bulls96_legacy_export_privacy exists; the
        # unprivileged migrator never creates roles, so both paths run the image's bootstrap as postgres.
        # Images before that bootstrap existed (candidates up to 2026.11.15) lack the file and the
        # migration, so it is the one optional file: skipped when absent, every other file stays required.
        privileged = ["session_directory_search_worker", "session_token_verifier", "session_ingest_roles",
                      "session_read_api_roles", "legacy_export_privacy_roles"]
        legacy = "supabase/bootstrap/legacy_export_privacy_roles.sql"
        self.assertEqual(local_stack.LEGACY_EXPORT_BOOTSTRAP, legacy)
        for image_has_legacy in (True, False):
            with self.subTest(image_has_legacy=image_has_legacy):
                expected = privileged if image_has_legacy else privileged[:4]
                stack = LocalStack.__new__(LocalStack)
                stack.ca_sha = "0" * 64
                calls, requests = [], []

                def source_files(paths, optional=()):
                    requests.append(set(optional))
                    return {p: "-- " + p for p in paths if image_has_legacy or p != legacy or p not in optional}
                stack.source_files = source_files
                stack.sql = lambda database, text, variables=(): calls.append(("sql", database, text, tuple(variables)))
                stack.secret = lambda *args, **kwargs: calls.append(("secret",))
                stack.job = lambda name, *args, **kwargs: calls.append(("job", name))
                stack.pipeline_schema({"hoop": "fixture"})
                plain = [text[len("-- supabase/bootstrap/"):-len(".sql")] for kind, *rest in calls if kind == "sql"
                         for _, text, variables in [rest] if text.startswith("-- supabase/bootstrap/") and not variables]
                # Only the privileged bootstraps run as plain postgres SQL without variables, in this order.
                self.assertEqual(plain, expected)
                calls.clear()
                stack.migrate_pipeline()
                self.assertEqual([c[2] for c in calls if c[0] == "sql"], ["-- supabase/bootstrap/" + n + ".sql" for n in expected])
                self.assertEqual([c[0] for c in calls][-2:], ["job", "job"])
                self.assertEqual(requests, [{legacy}, {legacy}])

    def test_source_files_omits_only_absent_optional_paths(self):
        stack = LocalStack.__new__(LocalStack)
        stack.docker_args = ["docker"]
        seen = []
        stack.cmd = lambda argv, **kw: seen.append(argv) or SimpleNamespace(stdout="{}")
        stack.source_files(["a.sql", "b.sql"], optional=["b.sql"])
        code = seen[0][-1]
        self.assertIn('new Set(["b.sql"])', code)
        self.assertIn("!optional.has(p)||fs.existsSync('/app/'+p)", code)
        stack.source_files(["a.sql"])
        self.assertIn("new Set([])", seen[1][-1])

    def test_pipeline_only_pin_change_runs_migrations_without_adopting_another_generation(self):
        previous = {**selected_images(), "pipeline": "old"}
        self.assertFalse(check_selection(None, previous))
        self.assertFalse(check_selection(previous, previous))
        self.assertTrue(check_selection(previous, {**previous, "pipeline": "new"}))
        for selection in (*({**previous, key: "new"} for key in previous if key != "pipeline"), {"pipeline": "new"}):
            with self.assertRaisesRegex(StackError, "non-pipeline"):
                check_selection(previous, selection)

    def test_model_key_input_is_bounded_single_line_and_never_echoed_in_errors(self):
        self.assertEqual(read_model_key(io.StringIO("fixture-key\n")), "fixture-key")
        for value in ("", "\n", "secret\nsecond", "secret value", "a" * 16385, "a" * 16384 + "\nsecond", "secret\x00"):
            with self.assertRaises(StackError) as error:
                read_model_key(io.StringIO(value))
            self.assertNotIn("secret", str(error.exception))
        interactive = io.StringIO("fixture-key")
        interactive.isatty = lambda: True
        with self.assertRaisesRegex(StackError, "echo"):
            read_model_key(interactive)

    def test_model_key_install_checks_ownership_before_reading_or_writing(self):
        stack = LocalStack.__new__(LocalStack)
        stack.docker = lambda **kw: None
        stack.owned = lambda: (_ for _ in ()).throw(StackError("foreign cluster"))
        with patch.object(local_stack, "read_model_key") as read, patch.object(stack, "configure_model") as configure:
            with self.assertRaisesRegex(StackError, "foreign"):
                stack.install_model_key()
            read.assert_not_called()
            configure.assert_not_called()

    def test_repeat_without_model_override_preserves_existing_secret(self):
        stack = LocalStack.__new__(LocalStack)
        stack.k = lambda *args, **kw: SimpleNamespace(stdout=json.dumps({"data": {"OPENAI_API_KEY": "Zml4dHVyZQ=="}}))
        with patch.dict(local_stack.os.environ, {}, clear=True), patch.object(stack, "secret") as secret, patch.object(stack, "apply") as apply:
            stack.configure_model()
            secret.assert_not_called()
            self.assertEqual(apply.call_args.args[0]["kind"], "NetworkPolicy")
            spec = apply.call_args.args[0]["spec"]
            self.assertEqual(spec["podSelector"]["matchLabels"], {"app.kubernetes.io/instance": "agent-relay", "app.kubernetes.io/component": "session-brief"})
            self.assertEqual(spec["policyTypes"], ["Egress"])
            self.assertEqual(len(spec["egress"]), 1)
            rule = spec["egress"][0]
            self.assertEqual(rule["ports"], [{"protocol": "TCP", "port": 443}])
            block = rule["to"][0]["ipBlock"]
            def allows(address):
                ip = ipaddress.ip_address(address)
                return ip in ipaddress.ip_network(block["cidr"]) and not any(ip in ipaddress.ip_network(n) for n in block["except"])
            for address in ("1.1.1.1", "8.8.8.8", "172.15.255.255", "172.32.0.0", "169.253.255.255"):
                self.assertTrue(allows(address), address)
            for address in ("10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254"):
                self.assertFalse(allows(address), address)
            self.assertEqual(stack.model_key_sha, local_stack.hashlib.sha256(b"fixture").hexdigest())

    def test_explicit_empty_model_override_disables_model_calls(self):
        stack = LocalStack.__new__(LocalStack)
        with patch.dict(local_stack.os.environ, {"OPENAI_API_KEY": ""}), patch.object(stack, "secret") as secret, patch.object(stack, "k") as k:
            stack.configure_model()
            secret.assert_called_once_with("local-model", {"OPENAI_API_KEY": ""})
            self.assertEqual(k.call_args.args[:2], ("delete", "networkpolicy"))

    def test_github_releases_egress_is_control_api_only_and_excludes_private_https(self):
        stack = LocalStack.__new__(LocalStack)
        with patch.object(local_stack, "DESKTOP_RELEASES", True), patch.object(stack, "apply") as apply:
            stack.github_releases_egress()
        policy = apply.call_args.args[0]
        self.assertEqual(policy["metadata"]["name"], "local-control-github-releases-egress")
        self.assertEqual(policy["spec"]["podSelector"]["matchLabels"], {
            "app.kubernetes.io/name": "relay-control", "app.kubernetes.io/instance": "agent-relay",
            "app.kubernetes.io/component": "api"})
        self.assertEqual(policy["spec"]["policyTypes"], ["Egress"])
        self.assertEqual(len(policy["spec"]["egress"]), 1)
        rule = policy["spec"]["egress"][0]
        self.assertEqual(rule["ports"], [{"protocol": "TCP", "port": 443}])
        block = rule["to"][0]["ipBlock"]
        self.assertEqual(block["cidr"], "0.0.0.0/0")
        self.assertEqual(set(block["except"]), {"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"})

    def test_ca_removal_failure_stops_before_state_or_cluster_removal(self):
        with tempfile.TemporaryDirectory() as tmp:
            stack = LocalStack.__new__(LocalStack)
            stack.state = Path(tmp)
            stack.marker = stack.state / "cluster.json"
            (stack.state / "ca.crt").write_text("saved CA, even with an expired leaf")
            stack.name = "agent-relay-local"
            stack.docker = lambda **kw: None
            commands = []
            def command(args, **kw):
                commands.append(args)
                if args[0] == "sudo":
                    raise StackError("security failed")
                return SimpleNamespace(stdout=stack.name + "\n")
            stack.cmd = command
            stack.owned = lambda: None
            with patch.object(local_stack.sys, "platform", "darwin"), patch.object(local_stack, "managed_cas", return_value=[stack.state / "ca.crt"]), patch.object(local_stack, "certificate_present", return_value=True):
                with self.assertRaisesRegex(StackError, "security failed"):
                    stack.down_local()
            self.assertTrue((stack.state / "ca.crt").exists())
            self.assertFalse(any(cmd[:3] == ["kind", "delete", "cluster"] for cmd in commands))

    def test_trust_removal_propagates_unexpected_security_failure(self):
        failed = SimpleNamespace(returncode=1, stderr="authorization denied")
        with patch.object(local_host_setup.subprocess, "run", return_value=failed), patch.object(local_host_setup, "certificate_present") as present:
            with self.assertRaisesRegex(RuntimeError, "preserved"):
                local_host_setup.remove_ca(Path("ca.crt"), "fingerprint")
            present.assert_not_called()

    def test_already_absent_ca_is_safe_to_remove_again(self):
        absent = SimpleNamespace(returncode=1, stderr="The specified item could not be found in the keychain.")
        with patch.object(local_host_setup.subprocess, "run", return_value=absent) as run, patch.object(local_host_setup, "certificate_present", return_value=False):
            local_host_setup.remove_ca(Path("ca.crt"), "fingerprint")
            self.assertEqual(run.call_count, 1)

    def test_host_setup_removes_only_kind_aliases_and_preserves_shared_lines(self):
        original = "127.0.0.1 localhost relay.kind.agentrelay.com # shared\n::1 relay.kind.agentrelay.com other.local\n192.0.2.1 unrelated.local\n"
        installed = host_contents(original, True)
        self.assertIn("127.0.0.1 localhost # shared\n", installed)
        self.assertIn("::1 other.local\n", installed)
        self.assertIn("192.0.2.1 unrelated.local\n", installed)
        self.assertEqual(installed.count("relay.kind.agentrelay.com"), 1)
        self.assertEqual(host_contents(installed, True), installed)
        removed = host_contents(installed, False)
        self.assertNotIn("kind.agentrelay.com", removed)
        self.assertIn("unrelated.local", removed)

    def test_matching_name_with_another_cluster_uid_is_not_owned(self):
        with tempfile.TemporaryDirectory() as tmp:
            stack = LocalStack.__new__(LocalStack)
            stack.marker = Path(tmp) / "cluster.json"
            stack.kubeconfig = Path(tmp) / "kubeconfig"
            stack.env = {"DOCKER_HOST": "unix:///local/docker.sock"}
            stack.name = "agent-relay-local"
            stack.marker.write_text(json.dumps({"version": 1, "name": stack.name, "profile": "core", "clusterUid": "original", "dockerHost": stack.env["DOCKER_HOST"]}))
            stack.cluster_uid = lambda path: "replacement"
            with self.assertRaisesRegex(StackError, "identity"):
                stack.owned()

    def test_mailbox_reader_ignores_terminating_and_unready_pods(self):
        stack = LocalStack.__new__(LocalStack)
        def pod(name, date, ready, deleting=False):
            return {"metadata": {"name": name, "creationTimestamp": date, **({"deletionTimestamp": date} if deleting else {})},
                "status": {"phase": "Running", "containerStatuses": [{"ready": ready}]}}
        pods = [pod("old", "2026-11-11T01:00:00Z", True, True), pod("new", "2026-11-11T01:01:00Z", True), pod("starting", "2026-11-11T01:02:00Z", False)]
        stack.k = lambda *args: SimpleNamespace(stdout=json.dumps({"items": pods}))
        self.assertEqual(stack.pod("local-mail"), "new")

    def test_real_final_render_has_exact_core_roles_without_inline_credentials(self):
        control, webapp = local_stack.profile_images(False)
        with patch.multiple(local_stack, DESKTOP_RELEASES=False, CONTROL=control, WEBAPP=webapp):
            self.assert_final_render(experimental=False)

    def test_oidc_renders_control_sign_in_and_egress_only_when_stored(self):
        control, webapp = local_stack.profile_images(False)
        with tempfile.TemporaryDirectory() as tmp, patch.multiple(local_stack, DESKTOP_RELEASES=False, CONTROL=control, WEBAPP=webapp):
            stack = LocalStack.__new__(LocalStack)
            stack.state = Path(tmp)
            stack.ca_sha = "c" * 64
            stack.edge_ip = "10.96.0.10"
            stack.credentials = {"createdAt": "2026-11-11T00:00:00Z"}
            tenant = {"organizationId": "11111111-1111-4111-8111-111111111111", "workspaceId": "22222222-2222-4222-8222-222222222222"}
            self.assertIsNone(stack.google_oidc())
            self.assertNotIn("oidc", stack.values("serve", tenant)["relay-control"]["auth"])
            (stack.state / "google-oidc.json").write_text(json.dumps({"client_id": "1-x.apps.googleusercontent.com",
                "client_secret": "not-a-real-secret", "allowed_domains": ["agentrelay.com"]}))
            values = stack.values("serve", tenant)
            self.assertEqual(values["relay-control"]["auth"]["oidc"]["issuer"], "https://accounts.google.com")
            self.assertTrue(values["relay-control"]["auth"]["emailLink"]["enabled"])
            result = subprocess.run(["helm", "template", "agent-relay", "charts/agent-relay", "-n", "agent-relay", "-f", "-", "--is-upgrade"],
                cwd=ROOT, input=json.dumps(values), capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("not-a-real-secret", result.stdout)
            api = next(d for d in yaml.safe_load_all(result.stdout) if d and d["kind"] == "Deployment" and d["metadata"]["name"] == "relay-control")
            names = {e["name"]: e.get("value") for c in api["spec"]["template"]["spec"]["containers"] for e in c.get("env", [])}
            self.assertEqual(names["SELFHOST_OIDC_ISSUER"], "https://accounts.google.com")
            self.assertEqual(names["SELFHOST_OIDC_ALLOWED_DOMAINS"], "agentrelay.com")
            self.assertEqual(names["SELFHOST_AUTO_JOIN_DOMAINS"], "agentrelay.com")
            self.assertIn("SELFHOST_OIDC_CLIENT_SECRET_FILE", names)
            with patch.object(stack, "apply") as apply:
                stack.google_oidc_egress()
            selector = apply.call_args.args[0]["spec"]["podSelector"]["matchLabels"]
            labels = api["spec"]["template"]["metadata"]["labels"]
            self.assertTrue(all(labels.get(k) == v for k, v in selector.items()))
            (stack.state / "google-oidc.json").write_text(json.dumps({"client_id": "not-google", "client_secret": "x"}))
            with self.assertRaises(local_stack.StackError):
                stack.google_oidc()
            # Any https issuer (an Okta org here) through the same file.
            (stack.state / "google-oidc.json").write_text(json.dumps({"issuer": "https://example.okta.com/",
                "client_id": "0oaexample", "client_secret": "not-a-real-secret", "display_name": "Okta",
                "allowed_domains": ["example.com"]}))
            okta_values = stack.values("serve", tenant)
            oidc = okta_values["relay-control"]["auth"]["oidc"]
            # Kept exactly: Control compares it with the provider's published issuer.
            self.assertEqual((oidc["issuer"], oidc["clientId"], oidc["displayName"]), ("https://example.okta.com/", "0oaexample", "Okta"))
            result = subprocess.run(["helm", "template", "agent-relay", "charts/agent-relay", "-n", "agent-relay", "-f", "-", "--is-upgrade"],
                cwd=ROOT, input=json.dumps(okta_values), capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("not-a-real-secret", result.stdout)
            api = next(d for d in yaml.safe_load_all(result.stdout) if d and d["kind"] == "Deployment" and d["metadata"]["name"] == "relay-control")
            names = {e["name"]: e.get("value") for c in api["spec"]["template"]["spec"]["containers"] for e in c.get("env", [])}
            self.assertEqual((names["SELFHOST_OIDC_ISSUER"], names["SELFHOST_OIDC_CLIENT_ID"], names["SELFHOST_OIDC_DISPLAY_NAME"]),
                ("https://example.okta.com/", "0oaexample", "Okta"))
            self.assertEqual(names["SELFHOST_OIDC_ALLOWED_DOMAINS"], "example.com")
            self.assertIn("SELFHOST_OIDC_CLIENT_SECRET_FILE", names)
            (stack.state / "google-oidc.json").write_text(json.dumps({"issuer": "https://accounts.google.com/",
                "client_id": "not-google", "client_secret": "x"}))
            with self.assertRaises(local_stack.StackError):
                stack.google_oidc()  # Google's client-id check applies with a trailing slash too
            (stack.state / "google-oidc.json").write_text(json.dumps({"issuer": "https://example.okta.com",
                "client_id": "0oa", "client_secret": "x", "display_name": 7}))
            with self.assertRaises(local_stack.StackError):
                stack.google_oidc()
            for bad in ("http://example.okta.com", "https://example.okta.com:8443", "https://u:p@example.okta.com",
                        "https://.okta.com", "https://example..okta.com", "https://-x.okta.com", "https://localhost"):
                (stack.state / "google-oidc.json").write_text(json.dumps({"issuer": bad, "client_id": "0oaexample", "client_secret": "x"}))
                with self.assertRaises(local_stack.StackError):
                    stack.google_oidc()

    def test_oidc_install_rejects_bad_client_without_replacing_the_stored_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            stack = LocalStack.__new__(LocalStack)
            stack.state = Path(tmp)
            stored = stack.state / "google-oidc.json"
            good = {"client_id": "1-x.apps.googleusercontent.com", "client_secret": "kept", "allowed_domains": ["agentrelay.com"]}
            stored.write_text(json.dumps(good))
            bad = json.dumps({"issuer": "http://example.okta.com", "client_id": "0oa", "client_secret": "x"})
            with patch.object(stack, "docker"), patch.object(stack, "owned"), patch.object(stack, "up_local") as up, \
                    patch.object(local_stack.sys, "stdin", io.StringIO(bad)):
                with self.assertRaises(local_stack.StackError):
                    stack.install_google_oidc()
            up.assert_not_called()
            self.assertEqual(json.loads(stored.read_text()), good)

    def test_google_oidc_secret_reconciles_when_control_bootstrap_is_cached(self):
        with tempfile.TemporaryDirectory() as tmp:
            stack = LocalStack.__new__(LocalStack)
            stack.state = Path(tmp)
            stack.docker_args = ["docker"]
            credentials = {key: "fixture-" + key for key in (
                "control_api_runtime", "bootstrap", "encryption", "cast", "internal", "introspection", "readerIssuer")}
            credentials["createdAt"] = "2026-11-13T00:00:00Z"
            (stack.state / "credentials.json").write_text(json.dumps(credentials))
            (stack.state / "tenant.json").write_text("{}")
            for name in ("ca.crt", "tls.crt"):
                (stack.state / name).write_text("fixture-certificate")
            stored = stack.state / "google-oidc.json"
            secrets = {}
            stages = []
            stack.secret = lambda name, data: secrets.update({name: data})
            # Every bootstrap stage, especially control/migrations, is already
            # complete on this existing fixture: no callback may run again.
            stack.stage = lambda name, callback: stages.append(name)
            stack.cmd = lambda *args, **kwargs: SimpleNamespace(stdout=json.dumps({"reader": True, "consumer": True}))
            stack.k = lambda *args, **kwargs: SimpleNamespace(stdout="10.96.0.10")
            stack.values = lambda *args: {}
            for name in ("docker", "cluster", "apply", "chart_dependencies", "reload_leaf_consumer",
                    "prepare_pipeline_generation", "mail", "github_releases_egress", "sql", "support_credentials", "login_link"):
                setattr(stack, name, lambda *args, **kwargs: None)
            expected_secret = {"value": None}
            def helm(values):
                data = secrets["local-control"]
                self.assertEqual(data["bootstrap-token"], credentials["bootstrap"])
                self.assertEqual(data["encryption-key"], credentials["encryption"])
                self.assertEqual(data["reader-secret"], credentials["readerIssuer"])
                self.assertIn("database-url", data)
                if expected_secret["value"] is None:
                    self.assertNotIn("oidc-client-secret", data)
                else:
                    self.assertEqual(data["oidc-client-secret"], expected_secret["value"])
            stack.helm = helm
            with patch.multiple(local_stack, CAST_BACKEND="sqlite"), patch("local_ca.prepare", return_value=False), \
                    patch("tls.create"), patch("edge.install"), patch.object(stack, "control") as bootstrap:
                for value in ("fake-google-secret-one", "fake-google-secret-two", None):
                    with self.subTest(secret_present=value is not None):
                        if value is None:
                            stored.unlink()
                        else:
                            stored.write_text(json.dumps({"client_id": "1-x.apps.googleusercontent.com",
                                "client_secret": value, "allowed_domains": ["agentrelay.com"]}))
                        expected_secret["value"] = value
                        stack.up_local()
                bootstrap.assert_not_called()
            self.assertEqual(stages.count("control"), 3)

    def test_opt_in_final_render_selects_downloads_images_env_and_policy(self):
        control, webapp = local_stack.profile_images(True)
        with patch.multiple(local_stack, DESKTOP_RELEASES=True, CONTROL=control, WEBAPP=webapp):
            self.assert_final_render(experimental=True)

    def test_cast_opt_outs_keep_the_collector_enabled_in_real_renders(self):
        original = local_stack.reference(local_stack.PROFILE_VALUES["relaycast"]["image"])
        for backend in ("postgres", "sqlite"):
            with self.subTest(backend=backend), patch.multiple(local_stack, CAST_BACKEND=backend, CAST=original):
                self.assert_final_render(experimental=False)

    def test_postgres_companion_has_a_separate_registered_collector_credential(self):
        stack = LocalStack.__new__(LocalStack)
        stack.apply = lambda *args, **kwargs: None
        secrets = {}
        stack.secret = lambda name, data: secrets.update({name: data})
        stack.sql = lambda *args: None
        stack.configure_model = lambda: None
        credentials = {"collector": "control-token", "sessions_pipeline_runtime": "runtime",
            "locker": "locker", "encryption": "encryption",
            **{"collector_" + name: name + "-token" for name in local_stack.TELEMETRY if name != "control"}}
        stack.support_credentials(credentials)
        registry = secrets["local-telemetry-producers"]
        producers = {producer["name"]: producer for producer in json.loads(registry["producers.json"])}
        main, proof = producers["local-cast"], producers["local-cast-proof"]
        self.assertEqual(main["deployment_id"], "local-kind")
        self.assertEqual(proof["deployment_id"], local_stack.CAST_PROOF_DEPLOYMENT)
        self.assertEqual(proof["component"], "relaycast")
        self.assertNotEqual(main["token_file"], proof["token_file"])
        self.assertNotEqual(secrets["local-telemetry-cast"]["token"], secrets["local-telemetry-cast-proof"]["token"])
        self.assertEqual(registry["cast-proof"], secrets["local-telemetry-cast-proof"]["token"])

    def test_cast_backend_default_and_opt_outs_are_explicit(self):
        self.assertEqual(local_stack.cast_backend({}), "durable-actors")
        for name in ("durable-actors", "sqlite", "postgres"):
            self.assertEqual(local_stack.cast_backend({"LOCAL_RELAYCAST_BACKEND": name}), name)
        for name in ("", "actors", "false"):
            with self.assertRaises(StackError):
                local_stack.cast_backend({"LOCAL_RELAYCAST_BACKEND": name})

    def test_foreign_cluster_is_refused_before_local_actor_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            stack = LocalStack.__new__(LocalStack)
            stack.state = Path(tmp)
            stack.docker_args = ["docker"]
            stack.docker = lambda: None
            stack.cmd = lambda *args, **kwargs: SimpleNamespace(stdout=json.dumps({"reader": True, "consumer": True}))
            stack.cluster = lambda: (_ for _ in ()).throw(StackError("foreign cluster"))
            with patch("local_ca.prepare", return_value=False), patch.object(local_stack, "build_actors") as build:
                with self.assertRaisesRegex(StackError, "foreign cluster"):
                    stack.up_local()
            build.assert_not_called()

    def assert_final_render(self, experimental, profile=None):
        stack = LocalStack.__new__(LocalStack)
        stack.ca_sha = "c" * 64
        stack.edge_ip = "10.96.0.10"
        stack.credentials = {"createdAt": "2026-11-11T00:00:00Z"}
        tenant = {"organizationId": "11111111-1111-4111-8111-111111111111", "workspaceId": "22222222-2222-4222-8222-222222222222"}
        values = stack.values("serve", tenant)
        self.assertEqual(values["sessions-pipeline"]["sessionReadApi"]["cors"]["allowedOrigins"], ["https://relay.kind.agentrelay.com"])
        self.assertEqual(values["sessions-pipeline"]["sessionReadApi"]["completeSince"], "epoch")
        result = subprocess.run(["helm", "template", "agent-relay", "charts/agent-relay", "-n", "agent-relay", "-f", "-", "--is-upgrade"],
            cwd=ROOT, input=json.dumps(values), capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        docs = [d for d in yaml.safe_load_all(result.stdout) if d]
        self.assertFalse(any(d["kind"] == "Secret" for d in docs))
        # Hook Jobs (the databaseGuard preflight) are not part of the release's workloads.
        jobs = [d for d in docs if d["kind"] == "Job" and "helm.sh/hook" not in (d["metadata"].get("annotations") or {})]
        if local_stack.CAST_BACKEND == "postgres":
            self.assertEqual(len(jobs), 1)
            self.assertIn("relaycast-migrate", jobs[0]["metadata"]["name"])
        else:
            self.assertEqual(jobs, [])
        active = [d for d in docs if d["kind"] == "Deployment" and d["spec"].get("replicas", 1) > 0]
        self.assertEqual({d["metadata"]["name"] for d in active}, {"relay-control", "relay-webapp", "relaycast", "session-native-ingest",
            "session-native-consumer", "session-read-api", "sessions-session-brief", "telemetry-collector"})
        pinned = profile if profile is not None else yaml.safe_load((ROOT / "charts/agent-relay/values-eks.yaml").read_text())
        release = {name: local_stack.reference(pinned[name]["image"]) for name in ("relay-control", "relay-webapp", "relaycast")}
        release["relaycast"] = local_stack.CAST
        selected = local_stack.DESKTOP_RELEASE_VALUES if experimental else pinned
        for name in ("relay-control", "relay-webapp"):
            release[name] = local_stack.reference(selected[name]["image"])
        with patch.object(stack, "apply") as apply:
            stack.github_releases_egress()
        if experimental:
            github_selector = apply.call_args.args[0]["spec"]["podSelector"]["matchLabels"]
        else:
            apply.assert_not_called()
            github_selector = None
        release.update({name: local_stack.reference(pinned["sessions-pipeline"]["worker"]["image"])
            for name in ("session-native-ingest", "session-native-consumer", "session-read-api", "sessions-session-brief")})
        for deployment in active:
            pod = deployment["spec"]["template"]["spec"]
            labels = deployment["spec"]["template"]["metadata"]["labels"]
            if github_selector:
                self.assertEqual(all(labels.get(k) == v for k, v in github_selector.items()), deployment["metadata"]["name"] == "relay-control")
            if deployment["metadata"]["name"] in release:
                self.assertEqual(pod["containers"][0]["image"], release[deployment["metadata"]["name"]])
            if deployment["metadata"]["name"] == "relay-webapp":
                pod = deployment["spec"]["template"]["spec"]
                copy = next(c for c in pod["initContainers"] if c["name"] == "copy-dashboard")
                dashboard = next(c for c in pod["containers"] if c["name"] == "dashboard")
                self.assertEqual(copy["image"], local_stack.WEBAPP)
                self.assertEqual(dashboard["image"], copy["image"])
            for container in deployment["spec"]["template"]["spec"]["containers"]:
                if container["name"] == "durable-actors-dev":
                    self.assertEqual(container["image"], local_stack.ACTORS["actorTag"])
                    self.assertEqual(container["imagePullPolicy"], "Never")
                else:
                    self.assertIn("@sha256:", container["image"])
                self.assertIn(container["image"], selected_images().values())
                env = {e["name"]: e for e in container.get("env", [])}
                if container["image"] == local_stack.PIPELINE:
                    self.assertEqual(env["SCRUB_ENGINE"]["value"], "wasm-bindgen")
                    self.assertEqual(env["SCRUB_ENGINE_REQUIRED"]["value"], "wasm-bindgen")
                    self.assertEqual(env["READER_MAX_RULESET"]["value"], "10")
                if "OPENAI_API_KEY" in env:
                    self.assertIn("valueFrom", env["OPENAI_API_KEY"])
                name = deployment["metadata"]["name"]
                if name == "session-native-ingest":
                    self.assertEqual(env["SELFHOST_INGEST_ADMISSION"]["value"], "async")
                    self.assertIn("admission", json.dumps(container["readinessProbe"]))
                if name == "session-read-api":
                    self.assertEqual(env["READ_API_SESSION_QUERY"]["value"], "true")
                    for flag in ("READ_API_TURNS_ASSUME_NO_LEGACY", "READ_API_TIMING_ASSUME_NO_TURNS", "READ_API_CANONICAL_PIN_LAGGING_POINTER"):
                        self.assertEqual(env[flag]["value"], "true")
                        self.assertEqual(sum(e["name"] == flag for e in container["env"]), 1)
                if name == "sessions-session-brief":
                    self.assertEqual(env["SESSION_BRIEF_GLOBAL_DAILY_CAP"]["value"], "64")
                    self.assertEqual(env["SESSION_BRIEF_SESSION_DAILY_CAP"]["value"], "3")
                    self.assertEqual(env["ANALYTICS_SINK"]["value"], "collector")
                    self.assertIn("local-telemetry-brief", json.dumps(container))
                    self.assertTrue(any(m["name"] == "brief-analytics-ca" for m in container["volumeMounts"]))
                    self.assertEqual(deployment["spec"]["template"]["metadata"]["labels"]["agentworkforce.dev/analytics-producer"], "true")
                if name in ("session-native-ingest", "session-native-consumer", "session-read-api"):
                    self.assertEqual(env["ANALYTICS_SINK"]["value"], "collector")
                    self.assertIn("valueFrom", env["ANALYTICS_COLLECTOR_TOKEN"])
                    self.assertTrue(any(m["name"] == "analytics-ca" for m in container["volumeMounts"]))
                if name == "relay-control":
                    self.assertEqual(env["SELFHOST_FEATURES"]["value"], "usage,launch")
                    if experimental:
                        self.assertEqual(env["SELFHOST_DESKTOP_RELEASES_REPO"]["value"], "AgentWorkforce/relay-desktop-kind-releases")
                        self.assertEqual(sum(e["name"] == "SELFHOST_DESKTOP_RELEASES_REPO" for e in container["env"]), 1)
                    else:
                        self.assertNotIn("SELFHOST_DESKTOP_RELEASES_REPO", env)
                        for component in ("relay-control", "relay-webapp"):
                            self.assertEqual(release[component], local_stack.reference(pinned[component]["image"]))
                    self.assertEqual(env["SELFHOST_ANALYTICS_DESTINATION"]["value"], "collector")
                    self.assertTrue(any(m["name"] == "analytics-producer" for m in container["volumeMounts"]))
                if name == "relaycast":
                    if local_stack.CAST_BACKEND == "durable-actors":
                        self.assertFalse(values["relaycast"]["analytics"]["enabled"])
                        self.assertNotIn("RELAYCAST_TELEMETRY_DESTINATION", env)
                        state = next(v for v in pod["volumes"] if v["name"] == "dev-data")
                        self.assertEqual(state["persistentVolumeClaim"]["claimName"], "local-relaycast-actors")
                    else:
                        self.assertEqual(env["RELAYCAST_TELEMETRY_DESTINATION"]["value"], "collector")
                        self.assertTrue(any(m["name"] == "analytics-token" for m in container["volumeMounts"]))


if __name__ == "__main__":
    unittest.main()
