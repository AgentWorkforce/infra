"""Read API chart admission and real health-probe checks; no cluster calls."""
import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "charts/sessions-pipeline/ci/read-api-values.yaml"
LEGACY_READ_ASSUMPTIONS = ROOT / "ci/sessions-pipeline-read-api/fixtures/2026.11.0-pack-read-assumptions.yaml"


class ReadApi(unittest.TestCase):
    def render(self, *args, fail=False, overlay=None, fixture=True, ingest=False):
        with tempfile.TemporaryDirectory(prefix="read-api-render-") as directory:
            values = yaml.safe_load(FIXTURE.read_text())
            if ingest:
                ingest_values = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml").read_text())
                values["ingestEdge"] = ingest_values["ingestEdge"]
            if not fixture:
                values.pop("sessionReadApi", None)
            base = Path(directory) / "base.yaml"
            base.write_text(yaml.safe_dump(values))
            command = ["helm", "template", "test", str(ROOT / "charts/sessions-pipeline"), "-n", "ci", "-f", str(base)]
            if overlay:
                extra = Path(directory) / "extra.yaml"
                extra.write_text(yaml.safe_dump({"sessionReadApi": overlay}))
                command += ["-f", str(extra)]
            result = subprocess.run(command + list(args), text=True, capture_output=True, check=False)
        if fail:
            self.assertNotEqual(result.returncode, 0)
            return result.stderr
        self.assertEqual(result.returncode, 0, result.stderr)
        return [d for d in yaml.safe_load_all(result.stdout) if d and
                d.get("metadata", {}).get("labels", {}).get("app.kubernetes.io/component") == "read-api"]

    def test_standalone_chart_renders_and_installs_on_its_own(self):
        fixture = ROOT / "charts/session-read-api/ci/default-values.yaml"
        result = subprocess.run(["helm", "template", "solo", str(ROOT / "charts/session-read-api"), "-n", "ci", "-f", str(fixture)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        docs = [d for d in yaml.safe_load_all(result.stdout) if d]
        self.assertEqual(sorted(d["kind"] for d in docs), ["Deployment", "Service"])
        self.assertEqual({d["metadata"]["name"] for d in docs}, {"solo-read-api"})
        check = subprocess.run(["kubeconform", "-strict", "-summary"], input=yaml.safe_dump_all(docs), text=True, capture_output=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)

    def share_scope_above_the_cap(self, selected):
        """Ordinary reads above 32 MiB: only for the exact image declared to cap Share reads, with memory to match."""
        digest = yaml.safe_load(FIXTURE.read_text())["sessionReadApi"]["image"]["digest"]

        def overlay(scope, memory, capped=digest, **entry):
            return {**selected, "resources": {"limits": {"memory": memory}},
                    "sessionShareTranscript": {**selected["sessionShareTranscript"], "cappedImageDigest": capped},
                    "extraEnv": selected["extraEnv"] + [entry or {"name": "READ_API_CANONICAL_SCOPE_BYTES", "value": scope}]}

        for scope, memory in (("33MiB", "1548Mi"), ("64MiB", "1920Mi"), ("128MiB", "2688Mi"), ("134217728", "2688Mi"),
                              ("134217729", "2700Mi"), ("1GiB", "13440Mi"), ("2GiB", "25728Mi"), ("2147483648", "25728Mi")):
            with self.subTest(scope=scope):
                env = self.env_of(self.render(overlay=overlay(scope, memory), ingest=True))
                self.assertEqual(env["READ_API_CANONICAL_SCOPE_BYTES"]["value"], scope)
                small = f"{int(memory[:-2]) - 1}Mi"
                self.assertIn(f"at least {memory[:-2]} MiB", self.render(overlay=overlay(scope, small), fail=True, ingest=True))
        for capped in ("", "sha256:" + "b" * 64, digest.upper(), digest[7:]):
            with self.subTest(capped=capped):
                self.assertIn("cappedImageDigest to equal image.digest",
                              self.render(overlay=overlay("128MiB", "3Gi", capped), fail=True, ingest=True))
        # A new image needs a new statement; a declared one changes nothing at the default limit.
        self.assertIn("cappedImageDigest to equal image.digest",
                      self.render("--set", "sessionReadApi.image.digest=sha256:" + "c" * 64,
                                  overlay=overlay("128MiB", "3Gi"), fail=True, ingest=True))
        for scope in ("16MiB", "32MiB"):
            self.assertEqual(self.render(overlay=overlay(scope, "1536Mi"), ingest=True),
                             self.render(overlay=overlay(scope, "1536Mi", ""), ingest=True))
        for scope in ("17MiB", "31MiB", "33554431", "2049MiB", "3GiB", "2147483649", "9999999999999GiB", "0", "-1",
                      "032MiB", "64mib", "64 MiB", "64Mi", "1.5GiB", "", 134217728):
            with self.subTest(scope=scope):
                self.assertIn("at 16 MiB, or from 32 MiB to 2 GiB",
                              self.render(overlay=overlay(scope, "64Gi"), fail=True, ingest=True))
        self.assertIn("literal READ_API_CANONICAL_SCOPE_BYTES", self.render(overlay=overlay(
            None, "3Gi", name="READ_API_CANONICAL_SCOPE_BYTES",
            valueFrom={"configMapKeyRef": {"name": "limits", "key": "scope"}}), fail=True, ingest=True))

    def test_share_transcript_is_off_by_default_and_requires_proven_inputs(self):
        names = ("READ_API_SESSION_SHARE_TRANSCRIPT_ENABLED", "READ_API_SHARE_VERIFIED_WORKSPACES")
        for overlay in ({}, {"sessionShareTranscript": None}):
            env = self.env_of(self.render(overlay=overlay))
            for name in names:
                self.assertNotIn(name, env)

        selected = {"sessionShareTranscript": {"enabled": True, "verifiedWorkspaces": "org_ci/render-workspace"},
                    "resources": {"requests": {"cpu": "50m", "memory": "128Mi"}, "limits": {"memory": "1536Mi"}},
                    "extraEnv": [{"name": "LOCKER_BUCKET", "value": "pilot-sessions"},
                                 {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"},
                                 {"name": "INGEST_LEDGER", "value": "sql"},
                                 {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}]}
        docs = self.render(overlay=selected, ingest=True)
        env = self.env_of(docs)
        self.assertEqual(env[names[0]]["value"], "true")
        self.assertEqual(env[names[1]]["value"], "org_ci/render-workspace")
        self.assertNotIn("READ_API_SESSION_SHARE_CHECK_ENABLED", env)
        self.assertEqual(env["INGEST_LEDGER"]["value"], "sql")
        self.assertEqual(env["PIPELINE_KEY_PREFIX"]["value"], "96bulls")
        sql_pod = next(d for d in docs if d["kind"] == "Deployment")["spec"]["template"]
        root_selected = {**selected, "extraEnv": [
            {**e, "value": "share-ci-root"} if e["name"] == "PIPELINE_KEY_PREFIX" else e
            for e in selected["extraEnv"]]}
        root_docs = self.render("--set", "ingestEdge.keyRoot=share-ci-root", overlay=root_selected, ingest=True)
        self.assertNotEqual(sql_pod, next(d for d in root_docs if d["kind"] == "Deployment")["spec"]["template"])
        ledger_selected = {**selected, "extraEnv": [
            {**e, "value": "s3"} if e["name"] == "INGEST_LEDGER" else e
            for e in selected["extraEnv"]]}
        ledger_docs = self.render("--set", "ingestEdge.ledger=s3", overlay=ledger_selected, ingest=True)
        self.assertNotEqual(sql_pod, next(d for d in ledger_docs if d["kind"] == "Deployment")["spec"]["template"])
        s3_selected = {**selected, "extraEnv": [
            {**e, "value": {"INGEST_LEDGER": "s3", "PIPELINE_KEY_PREFIX": "share-ci-root"}.get(e["name"], e["value"])}
            for e in selected["extraEnv"]]}
        s3_docs = self.render("--set", "ingestEdge.ledger=s3", "--set", "ingestEdge.keyRoot=share-ci-root",
                              overlay=s3_selected, ingest=True)
        s3_pod = next(d for d in s3_docs if d["kind"] == "Deployment")["spec"]["template"]
        self.assertNotEqual(sql_pod, s3_pod)
        self.assertEqual(self.env_of(s3_docs)["PIPELINE_KEY_PREFIX"]["value"], "share-ci-root")
        with tempfile.TemporaryDirectory() as directory:
            values = yaml.safe_load(FIXTURE.read_text())
            ingest_values = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml").read_text())
            values["ingestEdge"] = ingest_values["ingestEdge"]
            values["ingestEdge"]["ledger"] = "s3"
            values["ingestEdge"]["keyRoot"] = "share-ci-root"
            values["sessionReadApi"].update(s3_selected)
            path = Path(directory) / "values.yaml"
            path.write_text(yaml.safe_dump(values))
            result = subprocess.run(["helm", "template", "test", str(ROOT / "charts/sessions-pipeline"), "-n", "ci", "-f", str(path)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            config = next(d for d in yaml.safe_load_all(result.stdout) if d and d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "test-share-read")
            self.assertIs(config["immutable"], True)
            self.assertEqual(config["data"], {"INGEST_LEDGER": "s3", "PIPELINE_KEY_PREFIX": "share-ci-root"})

        for bad, reason in (
            ({"sessionShareTranscript": {"enabled": True}}, "requires a verified workspace"),
            ({"sessionShareTranscript": {"enabled": True, "verifiedWorkspaces": "*"}}, "without wildcards"),
            ({"sessionShareTranscript": {"enabled": True, "verifiedWorkspaces": "render-workspace"}}, "<org id>/<workspace id>"),
            ({"sessionShareTranscript": {"enabled": "true"}}, "want boolean"),
            ({"sessionShareTranscript": {"enabled": True, "verifiedWorkspaces": "org_ci/render-workspace"}}, "requires LOCKER_BUCKET"),
            ({**selected, "extraEnv": [e for e in selected["extraEnv"] if e["name"] != "INGEST_LEDGER"]}, "literal extraEnv INGEST_LEDGER"),
            ({**selected, "extraEnv": [e for e in selected["extraEnv"] if e["name"] != "PIPELINE_KEY_PREFIX"]}, "literal nonempty extraEnv PIPELINE_KEY_PREFIX"),
            ({**selected, "extraEnv": [dict(e, value="s3") if e["name"] == "INGEST_LEDGER" else e for e in selected["extraEnv"]]}, "INGEST_LEDGER matching ingestEdge.ledger"),
            ({**selected, "extraEnv": [dict(e, value="wrong-root") if e["name"] == "PIPELINE_KEY_PREFIX" else e for e in selected["extraEnv"]]}, "PIPELINE_KEY_PREFIX matching ingestEdge.keyRoot"),
            ({**selected, "extraEnv": selected["extraEnv"] +
             [{"name": "READ_API_CANONICAL_SCOPE_BYTES", "value": "64MiB"}]}, "cappedImageDigest to equal image.digest"),
            ({**selected, "extraEnv": [{"name": "INGEST_LEDGER", "valueFrom": {"configMapKeyRef": {"name": "wrong", "key": "INGEST_LEDGER"}}} if e["name"] == "INGEST_LEDGER" else e for e in selected["extraEnv"]]}, "literal extraEnv INGEST_LEDGER"),
            ({**selected, "resources": {"limits": {"memory": "1Gi"}}}, "at least 1536 MiB"),
            ({"extraEnv": [{"name": names[0], "value": "true"}]}, "managed"),
        ):
            with self.subTest(bad=bad):
                self.assertIn(reason, self.render(overlay=bad, fail=True, ingest=True))
        compact = {**selected, "resources": {"limits": {"memory": "1Gi"}},
                   "extraEnv": selected["extraEnv"] + [{"name": "READ_API_CANONICAL_SCOPE_BYTES", "value": "16MiB"}]}
        self.assertEqual(self.env_of(self.render(overlay=compact, ingest=True))["READ_API_CANONICAL_SCOPE_BYTES"]["value"], "16MiB")
        self.share_scope_above_the_cap(selected)
        gib = {**selected, "resources": {"limits": {"memory": "1.5Gi"}}}
        self.assertEqual(self.env_of(self.render(overlay=gib, ingest=True))[names[0]]["value"], "true")
        standalone = subprocess.run(["helm", "template", "solo", str(ROOT / "charts/session-read-api"), "-n", "ci",
                                     "-f", str(ROOT / "charts/session-read-api/ci/default-values.yaml"),
                                     "--set", "global.shareTranscriptConfigFromIngest=true",
                                     "--set", "sessionShareTranscript.enabled=true",
                                     "--set", "sessionShareTranscript.verifiedWorkspaces=org_ci/render-workspace"],
                                    capture_output=True, text=True)
        self.assertNotEqual(standalone.returncode, 0)
        self.assertIn("requires the sessions-pipeline release", standalone.stderr)

    def test_gate_only_needs_a_claim_check_token_or_an_explicit_opt_out(self):
        chart = ROOT / "charts/agent-relay"
        base = ["helm", "template", "test", str(chart), "-n", "ci",
                "-f", str(chart / "values-gcp-proof.yaml"),
                "-f", str(chart / "ci/gate-sessions-gke-values.yaml")]

        def gate_env(rendered):
            gate = next(d for d in yaml.safe_load_all(rendered) if d and d.get("kind") == "Deployment" and
                        d["metadata"]["name"].endswith("relaygate"))
            return {e["name"]: e for e in gate["spec"]["template"]["spec"]["containers"][0]["env"]}

        with_token = subprocess.run(base, capture_output=True, text=True)
        self.assertEqual(with_token.returncode, 0, with_token.stderr)
        env = gate_env(with_token.stdout)
        self.assertEqual(env["SESSIONS_CLAIM_CHECK_TOKEN"]["valueFrom"]["secretKeyRef"],
                         {"name": "relaygate-claim-check", "key": "token"})
        self.assertNotIn("SESSIONS_CLAIM_CHECK", env)

        missing = subprocess.run([*base, "--set", "relaygate.secrets.claimCheckToken.name="],
                                 capture_output=True, text=True)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("requires relaygate.secrets.claimCheckToken", missing.stderr)
        self.assertIn("relaygate.claimCheck to off", missing.stderr)

        opted_out = subprocess.run([*base, "--set", "relaygate.secrets.claimCheckToken.name=",
                                    "--set-string", "relaygate.claimCheck=off"], capture_output=True, text=True)
        self.assertEqual(opted_out.returncode, 0, opted_out.stderr)
        env = gate_env(opted_out.stdout)
        self.assertEqual(env["SESSIONS_CLAIM_CHECK"]["value"], "off")
        self.assertNotIn("SESSIONS_CLAIM_CHECK_TOKEN", env)

        # The overlay names the Secret; off must not mount it, quoted or as the YAML boolean.
        for flag in (("--set-string", "relaygate.claimCheck=off"), ("--set", "relaygate.claimCheck=false")):
            with self.subTest(flag=flag):
                inherited = subprocess.run([*base, *flag], capture_output=True, text=True)
                self.assertEqual(inherited.returncode, 0, inherited.stderr)
                env = gate_env(inherited.stdout)
                self.assertEqual(env["SESSIONS_CLAIM_CHECK"]["value"], "off")
                self.assertNotIn("SESSIONS_CLAIM_CHECK_TOKEN", env)

        for flag in (("--set-string", "relaygate.claimCheck=maybe"), ("--set", "relaygate.claimCheck=0")):
            with self.subTest(flag=flag):
                invalid = subprocess.run([*base, *flag], capture_output=True, text=True)
                self.assertNotEqual(invalid.returncode, 0)
                self.assertIn("claimCheck must be", invalid.stderr)

    def test_share_is_refused_when_relaygate_fronts_history(self):
        chart = ROOT / "charts/agent-relay"
        base = ["helm", "template", "test", str(chart), "-n", "ci",
                "-f", str(chart / "values-gcp-proof.yaml"),
                "-f", str(chart / "ci/gate-only-values.yaml")]
        for setting, path in (
            ("relay-control.sessionShares.enabled=true", "relay-control.sessionShares.enabled"),
            ("sessions-pipeline.sessionReadApi.sessionShareTranscript.enabled=true",
             "sessionShareTranscript.enabled"),
        ):
            with self.subTest(setting=setting):
                result = subprocess.run([*base, "--set", setting], capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(path, result.stderr)
                self.assertIn("global.relaygate.gateOnly.enabled", result.stderr)
                self.assertIn("relaygateImageVersion >= 0.1.4", result.stderr)

        compatible = [*base, "--set", "relay-control.sessionShares.enabled=true",
                      "--set", "global.relaygate.gateOnly.relaygateImageVersion=0.1.4"]
        old_digest = subprocess.run([*compatible, "--set", "relaygate.image.digest=sha256:c3d758429b538f2f9c2abf6590ef69ba530d0c3b1de99d5882378b31a636a9a2"],
                                    capture_output=True, text=True)
        self.assertNotEqual(old_digest.returncode, 0)
        self.assertIn("chart's v0.1.3 digest does not", old_digest.stderr)
        changed_digest = subprocess.run([*compatible, "--set", "relaygate.image.digest=sha256:" + "a" * 64],
                                        capture_output=True, text=True)
        self.assertEqual(changed_digest.returncode, 0, changed_digest.stderr)
        leading_zero = subprocess.run([*base, "--set", "relay-control.sessionShares.enabled=true",
                                       "--set-string", "global.relaygate.gateOnly.relaygateImageVersion=01.1.4",
                                       "--set", "relaygate.image.digest=sha256:" + "a" * 64],
                                      capture_output=True, text=True)
        self.assertNotEqual(leading_zero.returncode, 0)
        self.assertIn("relaygateImageVersion >= 0.1.4", leading_zero.stderr)

        # The umbrella must admit the reader switch too, with both subcharts
        # receiving the same gate-only version and a compatible image digest.
        with tempfile.TemporaryDirectory(prefix="share-umbrella-render-") as directory:
            proof = yaml.safe_load((chart / "values-gcp-proof.yaml").read_text())
            pipeline = proof["sessions-pipeline"]
            reader_values = pipeline["sessionReadApi"]
            reader_values["sessionShareTranscript"] = {
                "enabled": True, "verifiedWorkspaces": "org_ci/render-workspace"}
            reader_values["resources"] = {"limits": {"memory": "1536Mi"}}
            reader_values["extraEnv"].append({"name": "INGEST_LEDGER", "value": "sql"})
            ingest_values = pipeline["ingestEdge"]
            ingest_values["ledger"] = "sql"
            ingest_values["keyRoot"] = "96bulls"
            overlay = Path(directory) / "share-reader.yaml"
            overlay.write_text(yaml.safe_dump({"sessions-pipeline": {
                "sessionReadApi": reader_values, "ingestEdge": ingest_values}}))
            admitted = subprocess.run([*base, "-f", str(overlay),
                                       "--set", "global.relaygate.gateOnly.relaygateImageVersion=0.1.4",
                                       "--set", "relaygate.image.digest=sha256:" + "a" * 64],
                                      capture_output=True, text=True)
            self.assertEqual(admitted.returncode, 0, admitted.stderr)
            deployments = [d for d in yaml.safe_load_all(admitted.stdout) if d and d["kind"] == "Deployment"]
            reader_deployment = next(d for d in deployments if d["metadata"]["name"] == "agent-relay-read-api")
            reader_env = {e["name"]: e for e in reader_deployment["spec"]["template"]["spec"]["containers"][0]["env"]}
            self.assertEqual(reader_env["READ_API_SESSION_SHARE_TRANSCRIPT_ENABLED"]["value"], "true")
            self.assertEqual(reader_env["READ_API_SHARE_VERIFIED_WORKSPACES"]["value"], "org_ci/render-workspace")

            # The umbrella passes the same declaration and limits through.
            reader_values["extraEnv"].append({"name": "READ_API_CANONICAL_SCOPE_BYTES", "value": "128MiB"})
            reader_values["resources"] = {"limits": {"memory": "2688Mi"}}
            umbrella = [*base, "-f", str(overlay),
                        "--set", "global.relaygate.gateOnly.relaygateImageVersion=0.1.4",
                        "--set", "relaygate.image.digest=sha256:" + "a" * 64]
            for capped, accepted in (("", False), ("sha256:" + "b" * 64, False), (reader_values["image"]["digest"], True)):
                reader_values["sessionShareTranscript"]["cappedImageDigest"] = capped
                overlay.write_text(yaml.safe_dump({"sessions-pipeline": {
                    "sessionReadApi": reader_values, "ingestEdge": ingest_values}}))
                result = subprocess.run(umbrella, capture_output=True, text=True)
                with self.subTest(capped=capped):
                    self.assertEqual(result.returncode == 0, accepted, result.stderr)
                    if not accepted:
                        self.assertIn("cappedImageDigest to equal image.digest", result.stderr)

        reader = {"sessionShareTranscript": {"enabled": True, "verifiedWorkspaces": "org_ci/render-workspace"},
                  "networkPolicy": {"enabled": True},
                  "resources": {"limits": {"memory": "1536Mi"}},
                  "extraEnv": [{"name": "LOCKER_BUCKET", "value": "pilot-sessions"},
                               {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"},
                               {"name": "INGEST_LEDGER", "value": "sql"},
                               {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}]}
        docs = self.render("--set", "global.relaygate.gateOnly.enabled=true",
                           "--set", "global.relaygate.gateOnly.relaygateImageVersion=0.1.4",
                           "--set", "ingestEdge.networkPolicy.enabled=true",
                           overlay=reader, ingest=True)
        self.assertEqual(self.env_of(docs)["READ_API_SESSION_SHARE_TRANSCRIPT_ENABLED"]["value"], "true")

        standalone = subprocess.run(["helm", "template", "solo", str(ROOT / "charts/session-read-api"),
                                     "-n", "ci", "-f", str(ROOT / "charts/session-read-api/ci/default-values.yaml"),
                                     "--set", "global.relaygate.gateOnly.enabled=true",
                                     "--set", "sessionShareTranscript.enabled=true"],
                                    capture_output=True, text=True)
        self.assertNotEqual(standalone.returncode, 0)
        self.assertIn("relaygateImageVersion >= 0.1.4", standalone.stderr)
        standalone_leading_zero = subprocess.run(["helm", "template", "solo", str(ROOT / "charts/session-read-api"),
                                                  "-n", "ci", "-f", str(ROOT / "charts/session-read-api/ci/default-values.yaml"),
                                                  "--set", "global.relaygate.gateOnly.enabled=true",
                                                  "--set", "sessionShareTranscript.enabled=true",
                                                  "--set-string", "global.relaygate.gateOnly.relaygateImageVersion=01.1.4"],
                                                 capture_output=True, text=True)
        self.assertNotEqual(standalone_leading_zero.returncode, 0)
        self.assertIn("relaygateImageVersion >= 0.1.4", standalone_leading_zero.stderr)

    def test_new_store_defaults_to_epoch_and_partial_import_floor_survives(self):
        # The fixtures explicitly set epoch: remove it so they cannot mask a
        # regression to an installation-time or empty default. Cover both entry points.
        for nested in (False, True):
            fixture = FIXTURE if nested else ROOT / "charts/session-read-api/ci/default-values.yaml"
            chart = ROOT / ("charts/sessions-pipeline" if nested else "charts/session-read-api")
            for floor in (None, "2001-02-03T04:05:06Z"):
                with self.subTest(nested=nested, floor=floor), tempfile.TemporaryDirectory() as directory:
                    values = yaml.safe_load(fixture.read_text())
                    config = values["sessionReadApi"] if nested else values
                    config.pop("completeSince", None)
                    if floor is not None:
                        config["completeSince"] = floor
                    base = Path(directory) / "values.yaml"
                    base.write_text(yaml.safe_dump(values))
                    result = subprocess.run(["helm", "template", "test", str(chart), "-n", "ci", "-f", str(base)],
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    docs = [d for d in yaml.safe_load_all(result.stdout) if d]
                    deploy = next(d for d in docs if d.get("kind") == "Deployment" and
                                  d.get("metadata", {}).get("labels", {}).get("app.kubernetes.io/component") == "read-api")
                    env = {e["name"]: e.get("value") for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"]}
                    self.assertEqual(env["READ_API_COMPLETE_SINCE"], floor or "epoch")
                    self.assertNotIn("SESSION_READ_COMPLETE_SINCE", env)

    def test_old_read_api_key_fails_with_a_migration_message(self):
        with tempfile.TemporaryDirectory(prefix="read-api-render-") as directory:
            legacy = Path(directory) / "old.yaml"
            legacy.write_text(yaml.safe_dump({"readApi": {"enabled": False}}))
            result = subprocess.run(["helm", "template", "test", str(ROOT / "charts/sessions-pipeline"), "-n", "ci", "-f", str(FIXTURE), "-f", str(legacy)],
                                    capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("moved to the session-read-api chart under sessionReadApi", result.stderr)

    def test_service_name_is_preserved_from_the_old_block(self):
        for doc in self.render():
            self.assertEqual(doc["metadata"]["name"], "test-read-api")

    def test_control_only_stays_the_default_and_unknown_modes_refuse(self):
        docs = self.render()
        env = self.env_of(docs)
        self.assertNotIn("READER_MAX_RULESET",env)
        self.assertEqual(env["READ_API_AUTH_MODE"]["value"], "relaycontrol_only")
        self.assertNotIn("READ_API_INTERNAL_SECRET", env)
        self.assertNotIn("READ_API_ACCESS_TOKEN_TTL_SECONDS", env)
        self.assertEqual(sorted(d["kind"] for d in docs), ["Deployment", "Service"])
        self.assertIn("auth.mode must be", self.render(overlay={"auth": {"mode": "other"}}, fail=True))
        for name in ("READ_API_AUTH_MODE", "READ_API_INTERNAL_SECRET", "READ_API_INTERNAL_SECRET_PREVIOUS", "READ_API_ACCESS_TOKEN_TTL_SECONDS", "READ_API_EVENT_MESSAGE_IDS"):
            with self.subTest(name=name):
                self.assertIn("managed", self.render(overlay={"extraEnv": [{"name": name, "valueFrom": {"secretKeyRef": {"name": "x", "key": "x"}}}]}, fail=True))

    def test_reader_ruleset_ceiling_is_exact_and_managed(self):
        for ceiling in (8, 9, 10):
            with self.subTest(ceiling=ceiling):
                self.assertEqual(self.env_of(self.render(overlay={"readerMaxRuleset": ceiling}))["READER_MAX_RULESET"]["value"], str(ceiling))
        for ceiling in (7, 11, "padded", " 8", 8.5, True):
            with self.subTest(ceiling=ceiling):
                self.assertIn("readerMaxRuleset", self.render(overlay={"readerMaxRuleset": ceiling}, fail=True))
        self.assertIn("managed", self.render(overlay={"extraEnv": [{"name": "READER_MAX_RULESET", "value": "10"}]}, fail=True))

        self.assertEqual(self.render(overlay={"readerMaxRuleset":None}),self.render())

    def test_fresh_native_timing_and_canonical_assumptions_are_typed_and_managed(self):
        names = {
            "timing": ("assumeNoTurns", "READ_API_TIMING_ASSUME_NO_TURNS"),
            "canonical": ("pinLaggingPointer", "READ_API_CANONICAL_PIN_LAGGING_POINTER"),
        }
        default_env = self.env_of(self.render())
        for parent, (leaf, env_name) in names.items():
            with self.subTest(parent=parent):
                self.assertNotIn(env_name, default_env)
                selected = self.env_of(self.render(overlay={parent: {leaf: True}}))
                self.assertEqual(selected[env_name]["value"], "true")
                for invalid in ("true", 1, [], {}):
                    self.assertIn(f"{parent}.{leaf} must be a boolean",
                                  self.render(overlay={parent: {leaf: invalid}}, fail=True))

    def test_2026_11_0_legacy_read_assumptions_normalize_without_duplicate_env(self):
        command = [
            "helm", "template", "test", str(ROOT / "charts/agent-relay"), "-n", "agent-relay-ci", "--no-hooks",
            "-f", str(ROOT / "charts/agent-relay/values-eks.yaml"),
            "-f", str(ROOT / "charts/agent-relay/values-eks-rds-native.yaml"),
            "-f", str(ROOT / "ci/agent-relay/eks-rds-native-site-values.yaml"),
            "-f", str(LEGACY_READ_ASSUMPTIONS),
            # The anonymized regression fixture intentionally copies only the
            # two legacy pack keys, so disable the profile's unrelated canonical
            # message-store assertion after its extraEnv list is replaced.
            "--set", "sessions-pipeline.sessionReadApi.events.messageIds=false",
        ]
        umbrella = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(umbrella.returncode, 0, umbrella.stderr)
        deployment = next(d for d in yaml.safe_load_all(umbrella.stdout) if d and d.get("kind") == "Deployment" and
                          d.get("metadata", {}).get("labels", {}).get("app.kubernetes.io/component") == "read-api")
        entries = deployment["spec"]["template"]["spec"]["containers"][0]["env"]
        for name in ("READ_API_TIMING_ASSUME_NO_TURNS", "READ_API_CANONICAL_PIN_LAGGING_POINTER"):
            with self.subTest(name=name):
                self.assertEqual([entry for entry in entries if entry["name"] == name], [{"name": name, "value": "true"}])

        umbrella_notes = subprocess.run([
            "helm", "install", "legacy-umbrella", str(ROOT / "charts/agent-relay"), "-n", "agent-relay-ci",
            "--dry-run=client", "--no-hooks",
            "-f", str(ROOT / "charts/agent-relay/values-eks.yaml"),
            "-f", str(ROOT / "charts/agent-relay/values-eks-rds-native.yaml"),
            "-f", str(ROOT / "ci/agent-relay/eks-rds-native-site-values.yaml"),
            "-f", str(LEGACY_READ_ASSUMPTIONS),
            "--set", "sessions-pipeline.sessionReadApi.events.messageIds=false",
        ], capture_output=True, text=True)
        self.assertEqual(umbrella_notes.returncode, 0, umbrella_notes.stderr)
        self.assertIn("DEPRECATION:", umbrella_notes.stdout)
        self.assertIn("sessions-pipeline.sessionReadApi.extraEnv", umbrella_notes.stdout)
        self.assertIn("sessions-pipeline.sessionReadApi.timing.assumeNoTurns=true", umbrella_notes.stdout)
        self.assertIn("sessions-pipeline.sessionReadApi.canonical.pinLaggingPointer=true", umbrella_notes.stdout)

        legacy = yaml.safe_load(LEGACY_READ_ASSUMPTIONS.read_text())["sessions-pipeline"]["sessionReadApi"]
        with tempfile.TemporaryDirectory(prefix="read-api-notes-") as directory:
            overlay = Path(directory) / "legacy.yaml"
            overlay.write_text(yaml.safe_dump({
                "hoopdb": {"enabled": False},
                "runtimeRole": {"bootstrapJob": {"enabled": False}},
                "functionDefaultRevoke": {"bootstrapJob": {"enabled": False}},
                "sessionReadApi": legacy,
            }))
            pipeline_notes = subprocess.run(
                ["helm", "install", "legacy-pipeline", str(ROOT / "charts/sessions-pipeline"), "-n", "ci",
                 "--dry-run=client", "-f", str(FIXTURE), "-f", str(overlay)],
                capture_output=True,
                text=True,
            )
            leaf_overlay = Path(directory) / "leaf.yaml"
            leaf_overlay.write_text(yaml.safe_dump(legacy))
            leaf_notes = subprocess.run(
                ["helm", "install", "legacy-notes", str(ROOT / "charts/session-read-api"), "-n", "ci",
                 "--dry-run=client", "-f", str(ROOT / "charts/session-read-api/ci/default-values.yaml"), "-f", str(leaf_overlay)],
                capture_output=True,
                text=True,
            )
        self.assertEqual(pipeline_notes.returncode, 0, pipeline_notes.stderr)
        self.assertIn("DEPRECATION:", pipeline_notes.stdout)
        self.assertIn("sessionReadApi.extraEnv", pipeline_notes.stdout)
        self.assertIn("sessionReadApi.timing.assumeNoTurns=true", pipeline_notes.stdout)
        self.assertIn("sessionReadApi.canonical.pinLaggingPointer=true", pipeline_notes.stdout)
        self.assertEqual(leaf_notes.returncode, 0, leaf_notes.stderr)
        self.assertIn("DEPRECATION:", leaf_notes.stdout)
        self.assertIn("duplicate was dropped", leaf_notes.stdout)
        self.assertIn("timing.assumeNoTurns=true", leaf_notes.stdout)
        self.assertIn("canonical.pinLaggingPointer=true", leaf_notes.stdout)

    def test_legacy_read_assumptions_accept_redundancy_but_refuse_conflicts(self):
        names = {
            "timing": ("assumeNoTurns", "READ_API_TIMING_ASSUME_NO_TURNS"),
            "canonical": ("pinLaggingPointer", "READ_API_CANONICAL_PIN_LAGGING_POINTER"),
        }
        for parent, (leaf, env_name) in names.items():
            legacy = {"name": env_name, "value": "true"}
            for structured in (None, True):
                with self.subTest(parent=parent, structured=structured):
                    overlay = {"extraEnv": [legacy]}
                    if structured is not None:
                        overlay[parent] = {leaf: structured}
                    env = self.env_of(self.render(overlay=overlay))
                    self.assertEqual(env[env_name], {"name": env_name, "value": "true"})
            conflict = self.render(overlay={parent: {leaf: False}, "extraEnv": [legacy]}, fail=True)
            self.assertIn(f"{env_name}=true conflicts with {parent}.{leaf}=false", conflict)
            for entry in ({"name": env_name, "value": "false"},
                          {"name": env_name, "value": True},
                          {"name": env_name, "valueFrom": {"secretKeyRef": {"name": "x", "key": "x"}}}):
                with self.subTest(parent=parent, entry=entry):
                    self.assertIn("only literal value \"true\" is compatible",
                                  self.render(overlay={"extraEnv": [entry]}, fail=True))

    def self_issued(self, **changes):
        """The fixture in self_issued mode; each change is a dotted path set on a complete overlay."""
        overlay = {
            "auth": {"mode": "self_issued", "relaycontrol": {"enabled": False, "url": "", "existingSecret": ""},
                     "selfIssued": {"internalSecret": {"existingSecret": "read-api-internal"}}},
            "networkPolicy": {"enabled": True, "controlFrom": [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-control"}}}]},
        }
        for path, value in changes.items():
            node = overlay
            *parents, leaf = path.split("__")
            for key in parents:
                node = node.setdefault(key, {})
            node[leaf] = value
        return overlay

    def test_directory_wildcard_is_only_for_self_issued(self):
        env = self.env_of(self.render(overlay=self.self_issued(directoryWorkspaces="*")))
        self.assertEqual(env["READ_API_DIRECTORY_WORKSPACES"]["value"], "*")
        self.assertIn("allowed only with auth.mode=self_issued", self.render(overlay={"directoryWorkspaces": "*"}, fail=True))

    def test_self_issued_renders_only_its_own_token_family(self):
        env = self.env_of(self.render(overlay=self.self_issued()))
        self.assertEqual(env["READ_API_AUTH_MODE"]["value"], "self_issued")
        self.assertEqual(env["READ_API_ORIGIN"]["value"], "https://history.kind.agentrelay.com:8443")
        self.assertEqual(env["READ_API_ACCESS_TOKEN_TTL_SECONDS"]["value"], "300")
        self.assertEqual(env["READ_API_INTERNAL_SECRET"]["valueFrom"]["secretKeyRef"], {"name": "read-api-internal", "key": "READ_API_INTERNAL_SECRET"})
        self.assertNotIn("READ_API_INTERNAL_SECRET_PREVIOUS", env)
        for name in ("RELAYAUTH_JWKS_URL", "RELAYAUTH_ISSUER", "RELAYCONTROL_INTROSPECT_URL", "RELAYCONTROL_INTROSPECT_SECRET",
                     "RELAYHISTORY_ACCEPT_RELAYCONTROL_TOKENS", "RELAYHISTORY_SELFHOST_LOGIN_ADVERTISES_SYNC"):
            with self.subTest(name=name):
                self.assertNotIn(name, env)

    def test_self_issued_rotation_and_ttl_bounds(self):
        env = self.env_of(self.render(overlay=self.self_issued(auth__selfIssued__previousInternalSecret={"existingSecret": "read-api-internal-old"}, auth__selfIssued__accessTokenTtlSeconds=60)))
        self.assertEqual(env["READ_API_INTERNAL_SECRET_PREVIOUS"]["valueFrom"]["secretKeyRef"], {"name": "read-api-internal-old", "key": "READ_API_INTERNAL_SECRET_PREVIOUS"})
        self.assertEqual(env["READ_API_ACCESS_TOKEN_TTL_SECONDS"]["value"], "60")
        for ttl in (59, 301, 60.5, "soon", 0):
            with self.subTest(ttl=ttl):
                self.assertIn("accessTokenTtlSeconds must be", self.render(overlay=self.self_issued(auth__selfIssued__accessTokenTtlSeconds=ttl), fail=True))

    def test_half_configured_self_issued_refuses(self):
        for changes, message in [
                ({"auth__selfIssued__internalSecret": {"existingSecret": ""}}, "requires auth.selfIssued.internalSecret.existingSecret"),
                ({"auth__selfIssued__internalSecret": {"existingSecret": "Not A Secret"}}, "requires auth.selfIssued.internalSecret.existingSecret"),
                ({"auth__selfIssued__previousInternalSecret": {"existingSecret": "read-api-internal", "key": "READ_API_INTERNAL_SECRET"}}, "different Secret key"),
                ({"auth__relaycontrol": {"enabled": True, "url": "", "existingSecret": ""}}, "requires auth.relaycontrol.enabled=false"),
                ({"auth__relaycontrol": {"enabled": False, "url": "https://control.agentrelay.com", "existingSecret": ""}}, "requires empty auth.relaycontrol.url"),
                ({"auth__relayauth": {"jwksUrl": "https://x.agentrelay.com/jwks", "issuer": ""}}, "requires empty relayauth.jwksUrl"),
                ({"login": {"advertisesSync": True}}, "requires login.advertisesSync=false"),
                ({"networkPolicy": {"enabled": False, "controlFrom": []}}, "requires networkPolicy.enabled=true"),
                ({"networkPolicy": {"enabled": True, "controlFrom": []}}, "requires networkPolicy.controlFrom")]:
            with self.subTest(changes=changes):
                self.assertIn(message, self.render(overlay=self.self_issued(**changes), fail=True))
        for overlay, message in [
                ({"auth": {"selfIssued": {"internalSecret": {"existingSecret": "x"}}}}, "require auth.mode=self_issued"),
                ({"auth": {"selfIssued": {"previousInternalSecret": {"existingSecret": "x"}}}}, "require auth.mode=self_issued"),
                ({"auth": {"selfIssued": {"accessTokenTtlSeconds": 60}}}, "requires auth.mode=self_issued")]:
            with self.subTest(overlay=overlay):
                self.assertIn(message, self.render(overlay=overlay, fail=True))

    def test_ingress_publishes_only_the_public_read_paths(self):
        docs = self.render(overlay=self.self_issued(ingress={"enabled": True, "className": "nginx"}, networkPolicy__publicFrom=[{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "ingress-nginx"}}}]))
        ingress = next(d for d in docs if d["kind"] == "Ingress")
        self.assertEqual(ingress["spec"]["ingressClassName"], "nginx")
        rule = ingress["spec"]["rules"][0]
        self.assertEqual(rule["host"], "history.kind.agentrelay.com")
        self.assertEqual([(p["path"], p["pathType"]) for p in rule["http"]["paths"]], [("/v1", "Prefix")])
        self.assertEqual(rule["http"]["paths"][0]["backend"]["service"], {"name": "test-read-api", "port": {"name": "http"}})
        self.assertNotIn("/internal", yaml.safe_dump(ingress))
        mixed_case = next(d for d in self.render(overlay=self.self_issued(origin="https://History.AgentRelay.com", ingress={"enabled": True}, networkPolicy__publicFrom=[{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "ingress-nginx"}}}])) if d["kind"] == "Ingress")
        self.assertEqual(mixed_case["spec"]["rules"][0]["host"], "history.agentrelay.com")
        self.assertNotIn("Ingress", [d["kind"] for d in self.render(overlay=self.self_issued())])
        self.assertIn("requires networkPolicy.publicFrom", self.render(overlay=self.self_issued(ingress={"enabled": True}), fail=True))

    def test_network_policy_admits_control_and_named_public_peers_only(self):
        control = [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-control"}}}]
        public = [{"ipBlock": {"cidr": "10.0.1.0/24"}}]
        policy = next(d for d in self.render(overlay=self.self_issued(networkPolicy__publicFrom=public)) if d["kind"] == "NetworkPolicy")
        self.assertEqual(policy["spec"]["policyTypes"], ["Ingress"])
        self.assertEqual([r["from"] for r in policy["spec"]["ingress"]], [control, public])
        self.assertEqual([r["ports"] for r in policy["spec"]["ingress"]], [[{"port": "http"}], [{"port": "http"}]])
        only_control = next(d for d in self.render(overlay=self.self_issued()) if d["kind"] == "NetworkPolicy")
        self.assertEqual([r["from"] for r in only_control["spec"]["ingress"]], [control])
        for changes, message in [
                ({"networkPolicy__controlFrom": [{}]}, "controlFrom entries must select Control"),
                ({"networkPolicy__controlFrom": [{"podSelector": {}}]}, "controlFrom entries must select Control"),
                ({"networkPolicy__controlFrom": [{"namespaceSelector": {"matchLabels": {"a": "b"}}}]}, "controlFrom entries must select Control"),
                ({"networkPolicy__controlFrom": [{"ipBlock": {"cidr": "10.0.0.0/8"}}]}, "controlFrom entries must select Control"),
                ({"networkPolicy__publicFrom": [{}]}, "an empty peer admits everyone"),
                ({"networkPolicy__publicFrom": [{"podSelector": {}, "namespaceSelector": {}}]}, "an empty peer admits everyone"),
                ({"networkPolicy__publicFrom": [{"ipBlock": {"cidr": "0.0.0.0/0"}}]}, "needs a specific cidr"),
                ({"networkPolicy__publicFrom": [{"ipBlock": {"cidr": "::/0"}}]}, "needs a specific cidr")]:
            with self.subTest(changes=changes):
                self.assertIn(message, self.render(overlay=self.self_issued(**changes), fail=True))

    def test_gate_only_network_policy_admits_relaygate_alone(self):
        """Locks the gate-only reader policy: relaygate is its only real caller, so a
        wider rule would let a pod read sessions without going through relaygate."""
        relaygate = [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relaygate",
                                                      "app.kubernetes.io/instance": "test"}}}]
        control = [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-control"}},
                    "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "control"}}}]
        public = [{"ipBlock": {"cidr": "10.0.1.0/24"}},
                  {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "ingress-nginx"}}}]
        gate = ("--set", "global.relaygate.gateOnly.enabled=true")

        def policy(network_policy):
            docs = self.render(*gate, overlay={"networkPolicy": network_policy})
            policies = [d for d in docs if d["kind"] == "NetworkPolicy"]
            self.assertEqual(len(policies), 1)
            # The policy guards exactly the reader pods: its selector is the Deployment's.
            deployment = next(d for d in docs if d["kind"] == "Deployment")
            self.assertEqual(policies[0]["spec"]["podSelector"], deployment["spec"]["selector"])
            return policies[0]["spec"]

        def peers(spec):
            return [peer for rule in spec["ingress"] for peer in rule["from"]]

        # (a) Exactly one rule: the release's relaygate pods, on the http port,
        # Ingress only. controlFrom and publicFrom are configured here and must
        # still be ignored, so setting them can never widen the policy.
        for network_policy in ({"enabled": True},
                               {"enabled": True, "controlFrom": control, "publicFrom": public},
                               {"enabled": True, "controlFrom": control, "publicFrom": public,
                                "gateOnlyControlDirect": False}):
            with self.subTest(networkPolicy=network_policy):
                spec = policy(network_policy)
                self.assertEqual(spec["policyTypes"], ["Ingress"])
                self.assertNotIn("egress", spec)
                self.assertEqual(spec["ingress"], [{"from": relaygate, "ports": [{"port": "http"}]}])
                # (c) No ipBlock or namespaceSelector source, and no empty (allow-all) peer.
                for peer in peers(spec):
                    self.assertEqual(set(peer), {"podSelector"})
                    self.assertTrue(peer["podSelector"].get("matchLabels"))

        # (b) The escape hatch appends controlFrom verbatim as a second rule on
        # http; publicFrom stays ignored. This is the only way to widen it.
        spec = policy({"enabled": True, "controlFrom": control, "publicFrom": public,
                       "gateOnlyControlDirect": True})
        self.assertEqual(spec["policyTypes"], ["Ingress"])
        self.assertEqual(spec["ingress"], [{"from": relaygate, "ports": [{"port": "http"}]},
                                           {"from": control, "ports": [{"port": "http"}]}])
        self.assertNotIn({"ipBlock": {"cidr": "10.0.1.0/24"}}, peers(spec))

    def test_standalone_self_issued_fixture_passes_schema(self):
        fixture = ROOT / "charts/session-read-api/ci/self-issued-values.yaml"
        result = subprocess.run(["helm", "template", "solo", str(ROOT / "charts/session-read-api"), "-n", "ci", "-f", str(fixture)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        docs = [d for d in yaml.safe_load_all(result.stdout) if d]
        self.assertEqual(sorted(d["kind"] for d in docs), ["Deployment", "Ingress", "NetworkPolicy", "Service"])
        check = subprocess.run(["kubeconform", "-strict", "-summary"], input=yaml.safe_dump_all(docs), text=True, capture_output=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)

    def test_event_message_ids_are_a_dedicated_default_off_value(self):
        self.assertNotIn("READ_API_EVENT_MESSAGE_IDS", self.env_of(self.render()))
        canonical = [{"name": "LOCKER_BUCKET", "value": "sessions"}, {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"}, {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}]
        env = self.env_of(self.render(overlay={"events": {"messageIds": True}, "extraEnv": canonical}))
        self.assertEqual(env["READ_API_EVENT_MESSAGE_IDS"]["value"], "true")
        self.assertIn("requires LOCKER_BUCKET", self.render(overlay={"events": {"messageIds": True}}, fail=True))
        self.assertIn("must be a boolean", self.render(overlay={"events": {"messageIds": "true"}}, fail=True))

    def test_list_short_summary_is_a_dedicated_default_off_boolean(self):
        self.assertNotIn("READ_API_LIST_SHORT_SUMMARY_ENABLED", self.env_of(self.render()))
        env = self.env_of(self.render(overlay={"summaries": {"listShortSummary": True}}))
        self.assertEqual(env["READ_API_LIST_SHORT_SUMMARY_ENABLED"]["value"], "true")
        self.assertNotIn("READ_API_LIST_SHORT_SUMMARY_ENABLED", self.env_of(self.render(overlay={"summaries": {"listShortSummary": False}})))
        for bad in ("false", "true"):
            self.assertIn("summaries.listShortSummary must be a boolean", self.render(overlay={"summaries": {"listShortSummary": bad}}, fail=True))

    def test_summary_search_backend_is_a_default_off_postgres_only_value(self):
        self.assertNotIn("READ_API_SUMMARY_SEARCH_BACKEND", self.env_of(self.render()))
        self.assertNotIn("READ_API_SUMMARY_SEARCH_BACKEND", self.env_of(self.render(overlay={"summaries": {"searchBackend": ""}})))
        env = self.env_of(self.render(overlay={"summaries": {"searchBackend": "postgres"}}))
        self.assertEqual(env["READ_API_SUMMARY_SEARCH_BACKEND"]["value"], "postgres")
        for bad in ("clickhouse", "Postgres", "postgres ", True):
            self.assertIn("summaries.searchBackend must be", self.render(overlay={"summaries": {"searchBackend": bad}}, fail=True))
        self.assertIn("duplicates a managed or repeated variable: READ_API_SUMMARY_SEARCH_BACKEND",
                      self.render(overlay={"extraEnv": [{"name": "READ_API_SUMMARY_SEARCH_BACKEND", "value": "postgres"}]}, fail=True))

    def test_session_partial_retryable_is_a_dedicated_default_off_boolean(self):
        self.assertNotIn("READ_API_SESSION_PARTIAL_RETRYABLE", self.env_of(self.render()))
        self.assertNotIn("READ_API_SESSION_PARTIAL_RETRYABLE", self.env_of(self.render(overlay={"search": {"sessionPartialRetryable": False}})))
        env = self.env_of(self.render(overlay={"search": {"sessionPartialRetryable": True}}))
        self.assertEqual(env["READ_API_SESSION_PARTIAL_RETRYABLE"]["value"], "true")
        for bad in ("true", "false", 1):
            self.assertIn("search.sessionPartialRetryable must be a boolean", self.render(overlay={"search": {"sessionPartialRetryable": bad}}, fail=True))
        self.assertIn("duplicates a managed or repeated variable: READ_API_SESSION_PARTIAL_RETRYABLE",
                      self.render(overlay={"extraEnv": [{"name": "READ_API_SESSION_PARTIAL_RETRYABLE", "value": "true"}]}, fail=True))

    def test_coordination_overlaps_defaults_on_in_pipeline_with_postgres_backend(self):
        env = self.env_of(self.render())
        self.assertEqual(env["READ_API_COORDINATION_OVERLAPS_ENABLED"]["value"], "true")
        self.assertEqual(env["READ_API_COORDINATION_OVERLAPS_BACKEND"]["value"], "postgres")
        disabled = self.env_of(self.render(overlay={"coordinationOverlaps": {"enabled": False}}))
        self.assertNotIn("READ_API_COORDINATION_OVERLAPS_ENABLED", disabled)
        self.assertNotIn("READ_API_COORDINATION_OVERLAPS_BACKEND", disabled)

        fixture = ROOT / "charts/session-read-api/ci/default-values.yaml"
        result = subprocess.run(
            ["helm", "template", "solo", str(ROOT / "charts/session-read-api"), "-n", "ci", "-f", str(fixture)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        standalone = self.env_of([d for d in yaml.safe_load_all(result.stdout) if d])
        self.assertNotIn("READ_API_COORDINATION_OVERLAPS_ENABLED", standalone)
        self.assertNotIn("READ_API_COORDINATION_OVERLAPS_BACKEND", standalone)

        self.assertIn(
            "coordinationOverlaps.enabled must be a boolean",
            self.render(overlay={"coordinationOverlaps": {"enabled": "true"}}, fail=True),
        )
        for name in ["READ_API_COORDINATION_OVERLAPS_ENABLED", "READ_API_COORDINATION_OVERLAPS_BACKEND"]:
            with self.subTest(name=name):
                self.assertIn(
                    "managed",
                    self.render(
                        overlay={"extraEnv": [{"name": name, "value": "true"}]},
                        fail=True,
                    ),
                )

    def test_output_and_digest_are_default_off_postgres_routes_without_a_model(self):
        names = ["READ_API_OUTPUT_ENABLED", "READ_API_OUTPUT_BACKEND", "READ_API_DIGEST_ENABLED", "READ_API_DIGEST_BACKEND",
                 "READ_API_DIGEST_NARRATIVE_MODEL", "READ_API_DIGEST_NARRATIVE_DB_URL", "OPENAI_API_KEY", "OPENAI_BASE_URL"]
        default = self.env_of(self.render())
        for name in names:
            self.assertNotIn(name, default)
        env = self.env_of(self.render(overlay={"output": {"enabled": True}, "digest": {"enabled": True}}))
        self.assertEqual(env["READ_API_OUTPUT_ENABLED"]["value"], "1")
        self.assertEqual(env["READ_API_OUTPUT_BACKEND"]["value"], "postgres")
        self.assertEqual(env["READ_API_DIGEST_ENABLED"]["value"], "1")
        self.assertEqual(env["READ_API_DIGEST_BACKEND"]["value"], "postgres")
        for name in names[4:]:
            self.assertNotIn(name, env)  # no model call, nothing leaves the cluster

        narrative = {"model": "gpt-4.1-mini", "baseUrl": "https://models.example.com/v1",
                     "apiKey": {"existingSecret": "model-key"}, "writerDatabaseUrl": {"existingSecret": "narrative-writer"}}
        env = self.env_of(self.render(overlay={"digest": {"enabled": True, "narrative": narrative}}))
        self.assertEqual(env["READ_API_DIGEST_NARRATIVE_MODEL"]["value"], "gpt-4.1-mini")
        self.assertEqual(env["OPENAI_BASE_URL"]["value"], "https://models.example.com/v1")
        self.assertEqual(env["OPENAI_API_KEY"]["valueFrom"]["secretKeyRef"], {"name": "model-key", "key": "OPENAI_API_KEY"})
        self.assertEqual(env["READ_API_DIGEST_NARRATIVE_DB_URL"]["valueFrom"]["secretKeyRef"],
                         {"name": "narrative-writer", "key": "READ_API_DIGEST_NARRATIVE_DB_URL"})

        for overlay, message in [
            ({"output": {"enabled": "true"}}, "output.enabled must be a boolean"),
            ({"digest": {"enabled": 1}}, "digest.enabled must be a boolean"),
            ({"digest": {"enabled": False, "narrative": narrative}}, "requires digest.enabled=true"),
            ({"digest": {"enabled": True, "narrative": {"model": "gpt-4.1-mini"}}}, "requires digest.narrative.apiKey"),
            ({"digest": {"enabled": True, "narrative": {**narrative, "writerDatabaseUrl": {"existingSecret": ""}}}}, "writerDatabaseUrl"),
            ({"digest": {"enabled": True, "narrative": {**narrative, "model": "bad model"}}}, "must be a model id"),
            ({"digest": {"enabled": True, "narrative": {**narrative, "baseUrl": "https://u:p@example.com"}}}, "baseUrl"),
            ({"digest": {"enabled": True, "narrative": {**narrative, "baseUrl": "http://models.example.com/v1"}}}, "plain http only to an in-cluster Service"),
            ({"digest": {"enabled": True, "narrative": {"apiKey": {"existingSecret": "model-key"}}}}, "used only with digest.narrative.model"),
        ]:
            with self.subTest(overlay=overlay):
                self.assertIn(message, self.render(overlay=overlay, fail=True))
        in_cluster = self.env_of(self.render(overlay={"digest": {"enabled": True, "narrative": {**narrative, "baseUrl": "http://gateway.models.svc.cluster.local/v1"}}}))
        self.assertEqual(in_cluster["OPENAI_BASE_URL"]["value"], "http://gateway.models.svc.cluster.local/v1")
        for name in names[:6]:
            with self.subTest(reserved=name):
                self.assertIn("managed", self.render(overlay={"extraEnv": [{"name": name, "value": "1"}]}, fail=True))
        self.assertIn("managed", self.render(overlay={"digest": {"enabled": True, "narrative": narrative},
                                                      "extraEnv": [{"name": "OPENAI_BASE_URL", "value": "https://x.example.com"}]}, fail=True))

    def test_postgres_tls_requires_an_explicit_verified_profile(self):
        self.assertEqual(self.env_of(self.render())["SESSION_POSTGRES_TLS_PROFILE"]["value"], "custom-ca")
        docs = self.render(overlay={"postgres": {"tlsProfile": "supabase"}, "postgresCa": {"enabled": False, "configMap": "", "sha256": ""}})
        env = self.env_of(docs)
        self.assertEqual(env["SESSION_POSTGRES_TLS_PROFILE"]["value"], "supabase")
        self.assertNotIn("SESSION_POSTGRES_CA_FILE", env)
        for overlay, message in [
                ({"postgres": {"tlsProfile": ""}}, "postgres.tlsProfile is required"),
                ({"postgres": {"tlsProfile": "disable"}}, "must be supabase or custom-ca"),
                ({"postgresCa": {"enabled": False, "configMap": "x", "sha256": ""}}, "requires postgresCa.enabled=true"),
                ({"postgres": {"tlsProfile": "supabase"}}, "requires postgres.tlsProfile=custom-ca"),
                ({"postgresCa": {"sha256": "abc"}}, "postgresCa.sha256"),
                ({"postgresCa": {"configMap": "a", "secret": "b"}}, "exactly one of"),
                ({"extraEnv": [{"name": "SESSION_POSTGRES_TLS_PROFILE", "value": "supabase"}]}, "managed")]:
            with self.subTest(overlay=overlay):
                self.assertIn(message, self.render(overlay=overlay, fail=True))

    def test_postgres_ca_is_mounted_and_pinned(self):
        deploy = next(d for d in self.render() if d["kind"] == "Deployment")
        spec = deploy["spec"]["template"]["spec"]
        env = self.env_of([deploy])
        self.assertEqual(env["SESSION_POSTGRES_CA_FILE"]["value"], "/etc/session-read-postgres/ca.crt")
        self.assertEqual(env["SESSION_POSTGRES_CA_SHA256"]["value"], "a" * 64)
        volume = next(v for v in spec["volumes"] if v["name"] == "postgres-ca")
        self.assertEqual(volume["configMap"]["name"], "read-api-postgres-ca")
        self.assertIn({"name": "postgres-ca", "mountPath": "/etc/session-read-postgres", "readOnly": True},
                      spec["containers"][0]["volumeMounts"])

    def test_login_sync_advertisement_is_a_dedicated_default_off_value(self):
        self.assertNotIn("RELAYHISTORY_SELFHOST_LOGIN_ADVERTISES_SYNC", self.env_of(self.render()))
        env = self.env_of(self.render(overlay={"login": {"advertisesSync": True}}))
        self.assertEqual(env["RELAYHISTORY_SELFHOST_LOGIN_ADVERTISES_SYNC"]["value"], "true")
        self.assertIn("must be a boolean", self.render(overlay={"login": {"advertisesSync": "true"}}, fail=True))
        self.assertIn("managed", self.render(overlay={"extraEnv": [{"name": "RELAYHISTORY_SELFHOST_LOGIN_ADVERTISES_SYNC", "value": "true"}]}, fail=True))

    def test_opensearch_backend_renders_sigv4_settings(self):
        search = {"backend": "opensearch", "backendId": "idx-1",
                  "opensearch": {"url": "https://search.agentrelay.com", "region": "us-east-1", "indexPrefix": "prod_"}}
        env = self.env_of(self.render(overlay={"search": search, "serviceAccountName": "agent-relay-session-read", "serviceAccountCreate": True}))
        self.assertEqual(env["SEARCH_INDEX_BACKEND"]["value"], "opensearch")
        self.assertEqual(env["SEARCH_INDEX_POSTGRES_BACKEND_ID"]["value"], "idx-1")
        self.assertEqual(env["SEARCH_INDEX_OPENSEARCH_URL"]["value"], "https://search.agentrelay.com")
        self.assertEqual(env["SEARCH_INDEX_OPENSEARCH_AUTH"]["value"], "sigv4")
        self.assertEqual(env["SEARCH_INDEX_OPENSEARCH_AWS_REGION"]["value"], "us-east-1")
        self.assertEqual(env["SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX"]["value"], "prod_")
        no_prefix = dict(search, opensearch={"url": "https://search.agentrelay.com", "region": "us-east-1", "indexPrefix": ""})
        self.assertNotIn("SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX", self.env_of(self.render(overlay={"search": no_prefix})))
        for overlay, message in [
                ({"search": {"backend": "opensearch", "backendId": ""}}, "backendId is required"),
                ({"search": {"backendId": ""}}, "backendId is required"),
                ({"search": {"backend": "opensearch", "opensearch": {"url": "http://x.agentrelay.com", "region": "us-east-1"}}}, "opensearch.url"),
                ({"search": {"backend": "opensearch", "opensearch": {"url": "https://x.agentrelay.com", "region": "nowhere"}}}, "opensearch.region"),
                ({"search": {"backend": "nope"}}, "search.backend must be"),
                ({"extraEnv": [{"name": "SEARCH_INDEX_OPENSEARCH_URL", "value": "https://x"}]}, "managed"),
                ({"serviceAccountCreate": True, "serviceAccountName": ""}, "serviceAccountCreate requires")]:
            with self.subTest(overlay=overlay):
                self.assertIn(message, self.render(overlay=overlay, fail=True))

    def test_service_account_is_created_only_when_asked(self):
        docs = self.render(overlay={"serviceAccountName": "agent-relay-session-read", "serviceAccountCreate": True})
        account = next(d for d in docs if d["kind"] == "ServiceAccount")
        self.assertEqual(account["metadata"]["name"], "agent-relay-session-read")
        self.assertFalse(account["automountServiceAccountToken"])
        deploy = next(d for d in docs if d["kind"] == "Deployment")
        self.assertEqual(deploy["spec"]["template"]["spec"]["serviceAccountName"], "agent-relay-session-read")

    def test_turns_no_legacy_is_a_dedicated_default_off_value(self):
        self.assertNotIn("READ_API_TURNS_ASSUME_NO_LEGACY", self.env_of(self.render()))
        self.assertEqual(self.env_of(self.render(overlay={"turns": {"assumeNoLegacy": True}}))["READ_API_TURNS_ASSUME_NO_LEGACY"]["value"], "true")

    def test_cors_allowlist_is_exact_and_off_by_default(self):
        self.assertNotIn("READ_API_CORS_ALLOWED_ORIGINS", self.env_of(self.render()))
        env = self.env_of(self.render(overlay={"cors": {"allowedOrigins": ["https://app.agentrelay.com", "http://localhost:3000"]}}))
        self.assertEqual(env["READ_API_CORS_ALLOWED_ORIGINS"]["value"], "https://app.agentrelay.com,http://localhost:3000")
        for origin in ("*", "https://*.agentrelay.com", "https://app.agentrelay.com/", "http://app.agentrelay.com", "HTTPS://APP.AGENTRELAY.COM"):
            with self.subTest(origin=origin):
                self.assertIn("cors.allowedOrigins", self.render(overlay={"cors": {"allowedOrigins": [origin]}}, fail=True))

    def test_image_registry_and_control_url_guards(self):
        for repository in ("session-read-api", "https://ghcr.io/a/b", "ghcr.io/a/b:tag"):
            with self.subTest(repository=repository):
                self.assertIn("image.repository", self.render(overlay={"image": {"repository": repository}}, fail=True))
        for url, allow in (("http://relaycontrol.example.com", True), ("http://relaycontrol.ci.svc.cluster.local", False),
                           ("https://user:x@relaycontrol.example.com", False), ("https://relaycontrol.example.com/path", False)):
            with self.subTest(url=url):
                self.assertIn("auth.relaycontrol.url", self.render(
                    overlay={"allowInClusterHttp": allow, "auth": {"relaycontrol": {"url": url}}}, fail=True))

    def env_of(self, documents):
        deployment = next(d for d in documents if d["kind"] == "Deployment")
        return {e["name"]: e for e in deployment["spec"]["template"]["spec"]["containers"][0]["env"]}

    def test_clickhouse_is_default_off(self):
        env = self.env_of(self.render())
        self.assertEqual(env["SEARCH_INDEX_BACKEND"]["value"], "postgres")
        self.assertEqual(env["RELAYHISTORY_READ_API_SECRET"]["valueFrom"]["secretKeyRef"]["name"], "read-api-config")

    def test_clickhouse_wires_the_read_secret_and_backend_only(self):
        enabled = {"search": {"clickhouse": {"enabled": True, "existingSecret": "read-api-clickhouse"}}}
        env = self.env_of(self.render(overlay=enabled))
        self.assertEqual(env["SEARCH_INDEX_BACKEND"]["value"], "clickhouse")
        self.assertEqual(env["RELAYHISTORY_READ_API_SECRET"]["valueFrom"]["secretKeyRef"],
                         {"name": "read-api-clickhouse", "key": "RELAYHISTORY_READ_API_SECRET"})
        self.assertFalse([name for name in env if name.startswith("CLICKHOUSE_")])

    def test_clickhouse_refuses_incomplete_settings(self):
        for overlay, message in [
                ({"search": {"clickhouse": {"enabled": True}}}, "clickhouse.existingSecret is required"),
                ({"search": {"backend": "opensearch", "clickhouse": {"enabled": True, "existingSecret": "s"}}}, "conflicts"),
                ({"search": {"clickhouse": {"enabled": "true", "existingSecret": "s"}}}, "must be a boolean"),
                ({"extraEnv": [{"name": "CLICKHOUSE_URL", "value": "https://x"}]}, "no CLICKHOUSE_")]:
            with self.subTest(overlay=overlay):
                self.assertIn(message, self.render(overlay=overlay, fail=True))

    def test_default_off_renders_no_read_api_objects(self):
        self.assertEqual(self.render(fixture=False), [])

    def test_sync_advertisement_is_typed_default_off_and_only_emits_on_the_reader(self):
        name = "RELAYHISTORY_SELFHOST_LOGIN_ADVERTISES_SYNC"
        for selected in (None, False, True):
            with self.subTest(selected=selected):
                docs = self.render(overlay=None if selected is None else {"login": {"advertisesSync": selected}})
                deploy = next(d for d in docs if d["kind"] == "Deployment")
                env = {e["name"]: e for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"]}
                if selected is True:
                    self.assertEqual(env[name], {"name": name, "value": "true"})
                else:
                    self.assertNotIn(name, env)
                self.assertEqual({d["kind"] for d in docs}, {"Deployment", "Service"})
        for selected in ("true", "false", 1, None):
            self.assertIn("session-read-api: login.advertisesSync must be a boolean", self.render(overlay={"login": {"advertisesSync": selected}}, fail=True))
        for entry in ({"value": "true"}, {"value": "false"}, {"valueFrom": {"configMapKeyRef": {"name": "legacy", "key": "sync"}}}):
            self.assertIn("extraEnv duplicates a managed or repeated variable", self.render(overlay={"extraEnv": [{"name": name, **entry}]}, fail=True))

    def test_credentials_require_secret_key_references(self):
        for name in ["CUSTOM_TOKEN", "DATABASE_URL", "PRIVATE_KEY", "LOCKER_SECRET_ACCESS_KEY", "PGPASSWORD"]:
            for entry in [{"value": "not-a-real-secret"},
                          {"valueFrom": {"configMapKeyRef": {"name": "config", "key": "token"}}},
                          {"valueFrom": {"fieldRef": {"fieldPath": "metadata.name"}}}]:
                with self.subTest(name=name, entry=entry):
                    self.assertIn("require valueFrom.secretKeyRef", self.render(
                        overlay={"extraEnv": [{"name": name, **entry}]}, fail=True))
        self.render(overlay={"extraEnv": [{"name": "CUSTOM_TOKEN", "valueFrom": {
            "secretKeyRef": {"name": "custom", "key": "token"}}}]})

    def test_both_kind_profiles_keep_read_api_disabled(self):
        # The kind base layer renders only through the native core composition.
        # The control-only bootstrap phase starts no reader; serve runs only the
        # native session-read-api, never a second (legacy readApi) reader.
        import sys
        sys.path.insert(0, str(ROOT / "ci/agent-relay/kind"))
        import test_stack as kind_profiles
        profiles = kind_profiles.Profiles()
        for phase, expected in (("control", set()), ("serve", {"session-read-api"})):
            with self.subTest(phase=phase):
                docs = profiles.render(phase)
                readers = {d["metadata"]["name"] for d in docs if d["kind"] == "Deployment" and
                           d.get("metadata", {}).get("labels", {}).get("app.kubernetes.io/component") == "read-api"}
                self.assertEqual(readers, expected)

    def test_enabled_is_internal_and_config_credentials_are_secret_refs(self):
        docs = self.render()
        self.assertEqual({d["kind"] for d in docs}, {"Service", "Deployment"})
        deploy = next(d for d in docs if d["kind"] == "Deployment")
        service = next(d for d in docs if d["kind"] == "Service")
        spec = deploy["spec"]["template"]["spec"]
        container = spec["containers"][0]
        env = {e["name"]: e for e in container["env"]}
        self.assertEqual(env["SERVICE"]["value"], "session-read-api")
        self.assertEqual(env["RELAYHISTORY_SELFHOST_READ_API"]["value"], "true")
        self.assertEqual(env["RELAYHISTORY_ACCEPT_RELAYCONTROL_TOKENS"]["value"], "true")
        self.assertEqual(env["RELAYHISTORY_READ_API_SECRET"]["valueFrom"]["secretKeyRef"],
                         {"name": "read-api-config", "key": "RELAYHISTORY_READ_API_SECRET"})
        self.assertNotIn("value", env["RELAYCONTROL_INTROSPECT_SECRET"])
        self.assertFalse(spec["automountServiceAccountToken"])
        self.assertTrue(container["securityContext"]["readOnlyRootFilesystem"])
        self.assertEqual(service["spec"]["type"], "ClusterIP")
        self.assertEqual(service["spec"]["selector"], deploy["spec"]["selector"]["matchLabels"])

    def test_missing_required_inputs_and_wildcard_workspace_are_refused(self):
        for setting in ["sessionReadApi.image.digest=", "sessionReadApi.config.existingSecret=", "sessionReadApi.origin=https://history.example.invalid/path",
                        "sessionReadApi.completeSince=", "sessionReadApi.directoryWorkspaces=*",                         "sessionReadApi.auth.relaycontrol.existingSecret=", "sessionReadApi.port=65536", "sessionReadApi.probeRuntime=sh"]:
            with self.subTest(setting=setting):
                self.render("--set", setting, fail=True)

    def test_control_only_omits_legacy_verifier_settings(self):
        docs = self.render(overlay={"auth": {"mode": "relaycontrol_only",
            "relayauth": {"jwksUrl": "", "issuer": ""}}})
        deploy = next(d for d in docs if d["kind"] == "Deployment")
        env = {e["name"]: e for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertEqual(env["READ_API_AUTH_MODE"]["value"], "relaycontrol_only")
        self.assertEqual(env["RELAYHISTORY_ACCEPT_RELAYCONTROL_TOKENS"]["value"], "true")
        self.assertNotIn("RELAYAUTH_JWKS_URL", env)
        self.assertNotIn("RELAYAUTH_ISSUER", env)
        self.assertEqual(env["RELAYCONTROL_INTROSPECT_SECRET"]["valueFrom"]["secretKeyRef"],
                         {"name": "read-api-introspection", "key": "RELAYCONTROL_INTROSPECT_SECRET"})
        result = subprocess.run(["kubeconform", "-strict", "-summary"],
            input=yaml.safe_dump_all(docs), text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        legacy = next(d for d in self.render(overlay={"auth": {"mode": "legacy", "relayauth": {"jwksUrl": "https://auth.agentrelay.com/jwks", "issuer": "https://auth.agentrelay.com"}}}) if d["kind"] == "Deployment")
        legacy_env = {e["name"] for e in legacy["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertNotIn("READ_API_AUTH_MODE", legacy_env)
        self.assertTrue({"RELAYAUTH_JWKS_URL", "RELAYAUTH_ISSUER"} <= legacy_env)

    def test_control_only_requires_introspection_and_refuses_legacy_settings(self):
        auth = {"mode": "relaycontrol_only", "relayauth": {"jwksUrl": "", "issuer": ""}}
        for setting in ["sessionReadApi.auth.relaycontrol.enabled=false", "sessionReadApi.auth.relaycontrol.url=",
                        "sessionReadApi.auth.relaycontrol.existingSecret=", "sessionReadApi.auth.relaycontrol.key=",
                        "sessionReadApi.auth.relayauth.jwksUrl=https://auth.agentrelay.com/jwks",
                        "sessionReadApi.auth.relayauth.issuer=https://auth.agentrelay.com"]:
            with self.subTest(setting=setting):
                self.render("--set", setting, overlay={"auth": auth}, fail=True)
        for mode in ["", "default", "RELAYCONTROL_ONLY", False, 1]:
            with self.subTest(mode=mode):
                self.assertIn("auth.mode must be", self.render(
                    overlay={"auth": {"mode": mode}}, fail=True))

    def test_canonical_bucket_requires_explicit_org_layout_and_bare_writer_root(self):
        correct = {"LOCKER_BUCKET": "sessions", "PIPELINE_ORG_FROM_PREFIX": "true",
                   "PIPELINE_KEY_PREFIX": "96bulls"}
        def entries(values):
            return [{"name": name, "value": value} for name, value in values.items()]
        for mode in ("legacy", "relaycontrol_only"):
            auth = {"mode": "legacy", "relayauth": {"jwksUrl": "https://auth.agentrelay.com/jwks", "issuer": "https://auth.agentrelay.com"}} if mode == "legacy" else {"mode": mode}
            with self.subTest(mode=mode):
                docs = self.render(overlay={"auth": auth, "extraEnv": entries(correct)})
                deploy = next(d for d in docs if d["kind"] == "Deployment")
                env = {e["name"]: e.get("value") for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"]}
                for name, value in correct.items():
                    self.assertEqual(env[name], value)
                invalid = [{"LOCKER_BUCKET": "sessions"}]
                for name, values in (("PIPELINE_ORG_FROM_PREFIX", (None, "", "false", False, "TRUE", 1)),
                                     ("PIPELINE_KEY_PREFIX", (None, "", "96bulls/org_ci", "other", "96bulls/"))):
                    for value in values:
                        config = dict(correct)
                        if value is None:
                            config.pop(name)
                        else:
                            config[name] = value
                        invalid.append(config)
                for config in invalid:
                    with self.subTest(config=config):
                        self.assertIn("LOCKER_BUCKET requires literal PIPELINE_", self.render(
                            overlay={"auth": auth, "extraEnv": entries(config)}, fail=True))

    def test_canonical_layout_cannot_be_deferred_to_unknown_env_references(self):
        correct = [{"name": "LOCKER_BUCKET", "value": "sessions"},
                   {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"},
                   {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}]
        for index in range(len(correct)):
            env = [dict(e) for e in correct]
            env[index] = {"name": correct[index]["name"], "valueFrom": {
                "configMapKeyRef": {"name": "unverified-layout", "key": "value"}}}
            with self.subTest(name=correct[index]["name"]):
                self.assertIn("LOCKER_BUCKET requires", self.render(
                    overlay={"extraEnv": env}, fail=True))
        for bucket in ("", " ", False, " sessions", "sessions ", "sessions\n", "\tsessions"):
            env = [dict(e) for e in correct]
            env[0]["value"] = bucket
            with self.subTest(bucket=bucket):
                self.assertIn("explicit nonempty literal", self.render(overlay={"extraEnv": env}, fail=True))

    def test_reader_service_name_and_unprivileged_container_port_boundaries(self):
        for name in ("1-reader", "UPPER", "bad.name", "a" * 64):
            with self.subTest(name=name):
                self.assertIn("DNS-1035", self.render(overlay={"fullnameOverride": name}, fail=True))
        for port in (1, 80, 1023, 65536):
            with self.subTest(port=port):
                self.assertIn("port must be an integer", self.render(overlay={"port": port}, fail=True))
        for port in (1024, 65535):
            docs = self.render(overlay={"fullnameOverride": "a-reader-1", "port": port})
            deploy = next(d for d in docs if d["kind"] == "Deployment")
            service = next(d for d in docs if d["kind"] == "Service")
            self.assertEqual(service["metadata"]["name"], "a-reader-1")
            self.assertEqual(deploy["spec"]["template"]["spec"]["containers"][0]["ports"][0]["containerPort"], port)

    def test_public_origin_rejects_credentials_private_hosts_and_invalid_ports(self):
        invalid = [
            "http://history.agentrelay.com", "https://user:example@history.agentrelay.com",
            "https://user@history.agentrelay.com", "https://127.0.0.1", "https://8.8.8.8",
            "https://[::1]", "https://[2606:4700:4700::1111]", "https://history", "https://localhost",
            *["https://history." + suffix for suffix in
              ("localhost", "local", "internal", "lan", "invalid", "test", "example", "home.arpa", "onion")],
            *["https://history.example." + suffix for suffix in ("com", "net", "org")],
            *["https://history.agentrelay.com:" + port for port in ("0", "65536", "999999", "abc", "-1", "1.5", "")],
            "https://history.agentrelay.com/", "https://history.agentrelay.com/path",
            "https://history.agentrelay.com?query=x", "https://history.agentrelay.com#fragment",
        ]
        for origin in invalid:
            with self.subTest(origin=origin):
                message = self.render(fail=True, overlay={"origin": origin})
                self.assertIn("session-read-api: origin", message)
        for origin in ["https://history.agentrelay.com", *["https://history.kind.agentrelay.com:" + str(port)
                       for port in (1, 443, 8443, 65535)]]:
            with self.subTest(origin=origin):
                deploy = next(d for d in self.render(overlay={"origin": origin}) if d["kind"] == "Deployment")
                env = {e["name"]: e for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"]}
                self.assertEqual(env["READ_API_ORIGIN"]["value"], origin)

    def test_search_backend_comes_from_config_with_postgres_default(self):
        for overlay, expected in [(None, "postgres"), ({"search": {"backend": "clickhouse", "backendId": ""}}, "clickhouse")]:
            with self.subTest(backend=expected):
                deploy = next(d for d in self.render(overlay=overlay) if d["kind"] == "Deployment")
                env = {e["name"]: e for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"]}
                self.assertEqual(env["SEARCH_INDEX_BACKEND"]["value"], expected)
        self.render("--set", "sessionReadApi.search.backend=", fail=True)

    def test_extra_env_cannot_replace_flag_or_duplicate_credentials(self):
        for env in [[{"name": "SERVICE", "value": "other"}],
                    [{"name": "READ_API_AUTH_MODE", "value": "relaycontrol_only"}],
                    [{"name": "RELAYAUTH_JWKS_URL", "valueFrom": {"secretKeyRef": {"name": "x", "key": "x"}}}],
                    [{"name": "RELAYAUTH_ISSUER", "value": "https://auth.agentrelay.com"}],
                    [{"name": "RELAYHISTORY_SELFHOST_READ_API", "value": "false"}],
                    [{"name": "SEARCH_INDEX_BACKEND", "value": "clickhouse"}],
                    [{"name": "CUSTOM", "value": "a"}, {"name": "CUSTOM", "value": "b"}],
                    [{"name": "CUSTOM", "value": "a", "valueFrom": {"secretKeyRef": {"name": "x", "key": "x"}}}]]:
            with self.subTest(names=[e["name"] for e in env]):
                self.render(fail=True, overlay={"extraEnv": env})
        docs = self.render(overlay={"extraEnv": [{"name": "CUSTOM", "value": 123}]})
        deploy = next(d for d in docs if d["kind"] == "Deployment")
        self.assertEqual(next(e["value"] for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"] if e["name"] == "CUSTOM"), "123")

    def test_standard_kubernetes_schema(self):
        result = subprocess.run(["kubeconform", "-strict", "-summary"], input=yaml.safe_dump_all(self.render()), text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Valid: 2", result.stdout)
        self.assertIn("Skipped: 0", result.stdout)

    def control(self, *args, fail=False):
        command = ["helm", "template", "test", str(ROOT / "charts/relay-control"), "-n", "ci", "-f",
                   str(ROOT / "charts/relay-control/ci/default-values.yaml"), *args]
        result = subprocess.run(command, capture_output=True, text=True)
        if fail:
            self.assertNotEqual(result.returncode, 0)
            return result.stderr
        self.assertEqual(result.returncode, 0, result.stderr)
        return [d for d in yaml.safe_load_all(result.stdout) if d]

    def test_control_keeps_legacy_default_and_can_omit_unused_auth_credentials(self):
        for disabled in (False, True):
            with self.subTest(disabled=disabled):
                args = ["--set", "services.relayauthEnabled=false", "--set", "services.relayauthUrl=",
                        "--set", "secretKeys.relayauthApiKey="] if disabled else []
                deploy = next(d for d in self.control(*args) if d["kind"] == "Deployment")
                spec = deploy["spec"]["template"]["spec"]
                env = {e["name"] for e in spec["containers"][0]["env"]}
                keys = {i["key"] for volume in spec["volumes"] if volume["name"] == "secrets" for i in volume["secret"]["items"]}
                self.assertEqual("RELAYAUTH_URL" in env, not disabled)
                self.assertEqual("RELAYAUTH_API_KEY_FILE" in env, not disabled)
                self.assertEqual("relayauth-api-key" in keys, not disabled)
                self.assertIn("database-url", keys)
                self.assertNotIn("database-migrations-url", keys)

    def test_control_no_legacy_mode_cannot_reintroduce_auth_through_extra_env(self):
        for name in ("RELAYAUTH_URL", "RELAYAUTH_API_KEY", "RELAYAUTH_API_KEY_FILE"):
            with self.subTest(name=name):
                message = self.control("--set", "services.relayauthEnabled=false", "--set", "extraEnv[0].name=" + name,
                                       "--set", "extraEnv[0].value=not-used", fail=True)
                self.assertIn("managed by structured chart values", message)
        message = self.control("--set-string", "services.relayauthEnabled=false", fail=True)
        self.assertIn("must be a boolean", message)

    def test_actual_readiness_program_rejects_dormant_and_bad_health(self):
        deploy = next(d for d in self.render() if d["kind"] == "Deployment")
        command = deploy["spec"]["template"]["spec"]["containers"][0]["readinessProbe"]["exec"]["command"]
        self.assertEqual(command[:2], ["bun", "-e"])
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                status, body = self.server.reply
                self.send_response(status); self.end_headers(); self.wfile.write(body)
            def log_message(self, *args):
                pass
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
        try:
            for status, body, expected in [(200, b'{"ok":true,"enabled":false}', 1),
                                            (200, b'{"ok":true,"enabled":true}', 0),
                                            (200, b'{"ok":false,"enabled":true}', 1),
                                            (503, b'{"ok":true,"enabled":true}', 1), (200, b'not json', 1)]:
                with self.subTest(status=status, body=body):
                    server.reply = (status, body)
                    env = dict(os.environ, RELAYHISTORY_READ_API_PORT=str(server.server_port))
                    # The emitted probe is plain JavaScript; use Node to exercise
                    # its actual network/JSON behavior without a services image.
                    result = subprocess.run(["node", "-e", command[2]], env=env, capture_output=True, timeout=8)
                    self.assertEqual(result.returncode, expected)
        finally:
            server.shutdown(); server.server_close(); thread.join(timeout=5)


class IngestEdge(unittest.TestCase):
    """Merged native ingest contract; no image, database or cluster executed."""

    def render(self, *, overlay=None, read_api=None, fail=False, all_objects=False):
        with tempfile.TemporaryDirectory(prefix="ingest-edge-render-") as directory:
            cmd = ["helm", "template", "test", str(ROOT / "charts/sessions-pipeline"), "-n", "ci",
                   "-f", str(ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml")]
            if overlay or read_api:
                f = Path(directory) / "extra.yaml"
                values = {"ingestEdge": overlay} if overlay else {}
                if read_api:
                    values["sessionReadApi"] = read_api
                f.write_text(yaml.safe_dump(values, default_style='"'))
                cmd += ["-f", str(f)]
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if fail:
            self.assertNotEqual(result.returncode, 0)
            return result.stderr
        self.assertEqual(result.returncode, 0, result.stderr)
        return [d for d in yaml.safe_load_all(result.stdout) if d and (all_objects or
                d.get("metadata", {}).get("labels", {}).get("app.kubernetes.io/component") == "ingest-edge")]

    def test_disabled_needs_no_image_secrets_or_ca(self):
        self.assertEqual(self.render(overlay={"enabled": False, "image": {"digest": ""},
                         "config": {"existingSecret": ""}, "postgres": {"caConfigMap": "", "caSha256": ""}}), [])

    def test_ingest_engine_ceiling_is_independent_and_runtime_only(self):
        for mode in ("sync", "async", "drain"):
            for ceiling in (8, 9, 10):
                with self.subTest(mode=mode, ceiling=ceiling):
                    docs = self.render(overlay={"admission": {"mode": mode}, "readerMaxRuleset": ceiling})
                    pod = next(d for d in docs if d["kind"] == "Deployment")["spec"]["template"]["spec"]
                    self.assertEqual([e for e in pod["containers"][0]["env"] if e["name"] == "READER_MAX_RULESET"],
                                     [{"name": "READER_MAX_RULESET", "value": str(ceiling)}])
                    self.assertFalse(any(d["kind"] == "Job" for d in docs))
                    self.assertFalse(any(e["name"] == "READER_MAX_RULESET"
                        for c in pod.get("initContainers", []) for e in c.get("env", [])))
        baseline = self.render(overlay={"readerMaxRuleset": 8}, all_objects=True)
        raised = self.render(overlay={"readerMaxRuleset": 10}, all_objects=True)
        for documents in (baseline, raised):
            for document in documents:
                if document["kind"] == "Deployment":
                    for c in document["spec"]["template"]["spec"]["containers"]:
                        c["env"] = [e for e in c.get("env", []) if e["name"] != "READER_MAX_RULESET"]
        self.assertEqual(baseline, raised)
        default = next(d for d in self.render() if d["kind"] == "Deployment")
        self.assertFalse(any(e["name"] == "READER_MAX_RULESET" for e in
                             default["spec"]["template"]["spec"]["containers"][0]["env"]))
        self.assertEqual(self.render(overlay={"enabled": False, "readerMaxRuleset": 10}), [])
        self.assertEqual(self.render(overlay={"readerMaxRuleset":None}),self.render())

    def test_ingest_engine_ceiling_refuses_unsupported_or_ambiguous_values_even_disabled(self):
        for ceiling in (0, 7, 11, "", "08", " 8", "8 ", "8.0", "future", True, False, [], {}):
            for enabled in (True, False):
                with self.subTest(ceiling=ceiling, enabled=enabled):
                    self.assertIn("ingestEdge.readerMaxRuleset", self.render(
                        overlay={"enabled": enabled, "readerMaxRuleset": ceiling}, fail=True))
        self.assertIn("ingestEdge.extraEnv is not supported", self.render(
            overlay={"extraEnv": [{"name": "READER_MAX_RULESET", "value": "10"}]}, fail=True))

    def test_admission_defaults_preserve_the_sync_container(self):
        def container(docs):
            return next(d for d in docs if d["kind"] == "Deployment")["spec"]["template"]["spec"]["containers"][0]
        default = container(self.render())
        self.assertEqual(default, container(self.render(overlay={"admission": {"mode": "sync"}})))
        self.assertFalse(any(e["name"].startswith("SELFHOST_ADMISSION_") or
                             e["name"] == "SELFHOST_INGEST_ADMISSION" for e in default["env"]))
        self.assertIn("httpGet", default["startupProbe"])
        self.assertIn("httpGet", default["readinessProbe"])

    def test_claim_lock_busy_defaults_on_in_every_admission_mode_and_can_be_disabled(self):
        for mode in ("sync", "async", "drain"):
            for enabled in (True, False):
                with self.subTest(mode=mode, enabled=enabled):
                    config = {"admission": {"mode": mode}}
                    if not enabled:
                        config["claimLockBusy"] = False
                    docs = self.render(overlay=config)
                    c = next(d for d in docs if d["kind"] == "Deployment")["spec"]["template"]["spec"]["containers"][0]
                    entries = [e for e in c["env"] if e["name"] == "INGEST_CLAIM_LOCK_BUSY"]
                    self.assertEqual(entries, [{"name": "INGEST_CLAIM_LOCK_BUSY", "value": "on"}] if enabled else [])
                    self.assertEqual(c["image"].split("@")[1], "sha256:" + "f" * 64)

    def test_claim_lock_busy_refuses_ambiguous_values(self):
        for value in ("on", "true", "false", 0, 1, [], {}):
            with self.subTest(value=value):
                self.assertIn("ingestEdge.claimLockBusy must be a boolean",
                              self.render(overlay={"claimLockBusy": value}, fail=True))

    def test_async_and_drain_emit_only_managed_admission_settings(self):
        for mode in ("async", "drain"):
            with self.subTest(mode=mode):
                docs = self.render(overlay={"admission": {"mode": mode, "concurrency": 2,
                    "scanIntervalMs": 1000, "maxAttempts": 7}})
                self.assertEqual({d["kind"] for d in docs}, {"Deployment", "Service"})
                c = next(d for d in docs if d["kind"] == "Deployment")["spec"]["template"]["spec"]["containers"][0]
                env = {e["name"]: e.get("value") for e in c["env"]}
                self.assertEqual({k: env[k] for k in ("SELFHOST_INGEST_ADMISSION", "SELFHOST_ADMISSION_CONCURRENCY",
                    "SELFHOST_ADMISSION_SCAN_MS", "SELFHOST_ADMISSION_MAX_ATTEMPTS")},
                    {"SELFHOST_INGEST_ADMISSION": mode, "SELFHOST_ADMISSION_CONCURRENCY": "2",
                     "SELFHOST_ADMISSION_SCAN_MS": "1000", "SELFHOST_ADMISSION_MAX_ATTEMPTS": "7"})
                self.assertEqual(c["startupProbe"]["exec"], c["readinessProbe"]["exec"])
                self.assertEqual(c["readinessProbe"]["exec"]["command"][:2], ["bun", "-e"])
                self.assertEqual(c["livenessProbe"]["httpGet"]["path"], "/healthz")
                schema = subprocess.run(["kubeconform", "-strict", "-summary"],
                    input=yaml.safe_dump_all(docs), text=True, capture_output=True)
                self.assertEqual(schema.returncode, 0, schema.stdout + schema.stderr)

    def test_admission_modes_and_numeric_bounds_refuse_typos(self):
        for mode in ("", "on", "ASYNC", True, 1):
            with self.subTest(mode=mode):
                self.assertIn("ingestEdge.admission.mode", self.render(overlay={"admission": {"mode": mode}}, fail=True))
        for field, values in (("concurrency", (0, 33, 1.5, True)),
                              ("scanIntervalMs", (999, 600001, 1000.5, False)),
                              ("maxAttempts", (0, 101, -1, "unbounded"))):
            for value in values:
                with self.subTest(field=field, value=value):
                    self.assertIn("ingestEdge.admission." + field, self.render(
                        overlay={"admission": {"mode": "async", field: value}}, fail=True))

    def test_admission_probe_refuses_legacy_or_unhealthy_responses(self):
        docs = self.render(overlay={"admission": {"mode": "async"}})
        c = next(d for d in docs if d["kind"] == "Deployment")["spec"]["template"]["spec"]["containers"][0]
        script = c["readinessProbe"]["exec"]["command"][2]
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(self.server.reply[0]); self.end_headers(); self.wfile.write(self.server.reply[1])
            def log_message(self, *args):
                pass
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
        healthy = {"ok": True, "enabled": True, "admission": "async", "consumer": {"ok": True,
            "state": "ok", "backlog": 2, "oldestAgeMs": 500, "deadLettered": 0, "inFlight": 1, "lastScanAgeMs": 10}}
        try:
            replies = [(200, healthy, 0), (503, healthy, 1),
                       (200, {"ok": True, "enabled": True}, 1),
                       (200, {**healthy, "enabled": False}, 1),
                       (200, {**healthy, "admission": "sync"}, 1),
                       (200, {**healthy, "admission": "drain"}, 1),
                       (200, {**healthy, "consumer": {**healthy["consumer"], "ok": False}}, 1),
                       (200, {**healthy, "consumer": {**healthy["consumer"], "state": "stale"}}, 1),
                       (200, {**healthy, "consumer": {**healthy["consumer"], "backlog": -1}}, 1),
                       (200, {**healthy, "consumer": {**healthy["consumer"], "deadLettered": "0"}}, 1),
                       (200, {**healthy, "consumer": {**healthy["consumer"], "lastScanAgeMs": None}}, 1),
                       (200, b"{", 1)]
            cases = [("async", status, body, expected) for status, body, expected in replies]
            cases += [("drain", 200, {**healthy, "admission": "drain", "consumer": {
                **healthy["consumer"], "backlog": 0, "oldestAgeMs": None}}, 0),
                ("drain", 200, healthy, 1), ("sync", 200, healthy, 1)]
            for mode, status, body, expected in cases:
                with self.subTest(mode=mode, status=status, body=body):
                    server.reply = (status, body if isinstance(body, bytes) else json.dumps(body).encode())
                    env = dict(os.environ, RELAYHISTORY_INGEST_PORT=str(server.server_port), SELFHOST_INGEST_ADMISSION=mode)
                    result = subprocess.run(["node", "-e", script], env=env, capture_output=True, text=True, timeout=8)
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertEqual(result.stdout, "")
        finally:
            server.shutdown(); server.server_close(); thread.join(timeout=5)

    def test_edge_service_name_and_unprivileged_container_port_boundaries(self):
        for name in ("1-edge", "UPPER", "bad.name", "a" * 64):
            with self.subTest(name=name):
                self.assertIn("DNS-1035", self.render(overlay={"fullnameOverride": name}, fail=True))
        for port in (1, 80, 1023, 65536):
            with self.subTest(port=port):
                self.assertIn("ingestEdge.port", self.render(overlay={"port": port}, fail=True))
        for port in (1024, 65535):
            docs = self.render(overlay={"fullnameOverride": "a-edge-1", "port": port})
            deploy = next(d for d in docs if d["kind"] == "Deployment")
            service = next(d for d in docs if d["kind"] == "Service")
            self.assertEqual(service["metadata"]["name"], "a-edge-1")
            self.assertEqual(deploy["spec"]["template"]["spec"]["containers"][0]["ports"][0]["containerPort"], port)

    def test_edge_is_distinct_internal_service_with_secret_refs_and_ca(self):
        docs = self.render()
        self.assertEqual({d["kind"] for d in docs}, {"Deployment", "Service"})
        deploy = next(d for d in docs if d["kind"] == "Deployment")
        service = next(d for d in docs if d["kind"] == "Service")
        pod = deploy["spec"]["template"]["spec"]
        c = pod["containers"][0]
        env = {e["name"]: e for e in c["env"]}
        self.assertEqual(deploy["metadata"]["name"], "test-ingest-edge")
        self.assertEqual(service["spec"]["type"], "ClusterIP")
        self.assertEqual(service["spec"]["selector"], deploy["spec"]["selector"]["matchLabels"])
        self.assertEqual(c["ports"][0]["containerPort"], 8081)
        self.assertEqual(env["SERVICE"]["value"], "session-ingest")
        self.assertEqual(env["RELAYHISTORY_SELFHOST_INGEST"]["value"], "true")
        self.assertEqual(env["RELAYHISTORY_INGEST_ORIGIN"]["value"], "https://history.kind.agentrelay.com:8443")
        self.assertEqual(env["RELAYCONTROL_INTROSPECT_URL"]["value"], "http://relay-control.ci.svc.cluster.local")
        self.assertEqual(env["INGEST_KEY_ROOT"]["value"], "96bulls")
        self.assertEqual(env["SESSION_POSTGRES_TLS_PROFILE"]["value"], "custom-ca")
        self.assertFalse(pod["automountServiceAccountToken"])
        self.assertTrue(c["securityContext"]["readOnlyRootFilesystem"])
        for name in ["RELAYCONTROL_INTROSPECT_SECRET", "RELAYHISTORY_INGEST_DATABASE_URL",
                     "LOCKER_ACCESS_KEY_ID", "LOCKER_SECRET_ACCESS_KEY"]:
            self.assertNotIn("value", env[name])
            self.assertIn("secretKeyRef", env[name]["valueFrom"])
        self.assertEqual(env["RELAYHISTORY_INGEST_DATABASE_URL"]["valueFrom"]["secretKeyRef"],
                         {"name": "ingest-runtime", "key": "database-url"})
        ca = next(v for v in pod["volumes"] if v["name"] == "postgres-ca")
        self.assertEqual(ca["configMap"], {"name": "postgres-ca", "items": [{"key": "ca.crt", "path": "ca.crt"}]})
        self.assertEqual(c["readinessProbe"]["httpGet"]["path"], "/readyz")
        self.assertEqual(c["livenessProbe"]["httpGet"]["path"], "/healthz")
        self.assertFalse(any(e.startswith(("RELAYAUTH_", "PG", "AWS_", "INGEST_PUBLISH")) for e in env))
        for name in ["INGEST_ACCEPTANCE_MODE", "INGEST_REPLICA_MODE", "INGEST_SIGNING_KEY",
                     "INGEST_CUSTODY_SOURCE", "INGEST_PRIVACY_AUTHORITY", "INGEST_INLINE_MAX_SESSIONS",
                     "INGEST_PUBLISH_ENABLED", "INGEST_PUBLICATION_GC_ENABLED"]:
            self.assertNotIn(name, env)

    def test_missing_qualification_and_bad_numeric_inputs_refuse(self):
        for overlay in [{"image": {"digest": ""}}, {"image": {"digest": "latest"}},
                        {"config": {"existingSecret": ""}}, {"config": {"databaseUrlKey": ""}},
                        {"config": {"existingSecret": "Bad Name"}},
                        {"locker": {"existingSecret": ""}}, {"locker": {"bucket": ""}},
                        {"postgres": {"caConfigMap": ""}}, {"postgres": {"caSha256": "not-a-hash"}},
                        {"postgres": {"caKey": "../ca.crt"}},
                        {"port": 0}, {"port": 65536}, {"port": 8081.5},
                        {"postgres": {"poolMax": 33}}, {"maxPerOrg": 1001},
                        {"enabled": "false"}, {"allowInClusterHttp": "true"}]:
            with self.subTest(overlay=overlay):
                self.assertIn("ingestEdge", self.render(overlay=overlay, fail=True))

    def test_public_origin_is_normalized_and_keeps_nondefault_port(self):
        longest_host = ".".join(["a" * 63] * 3 + ["b" * 57, "com"])
        self.assertEqual(len(longest_host), 253)
        self.render(overlay={"origin": "https://" + longest_host})
        for origin in ["http://history.agentrelay.com", "https://history.agentrelay.com/",
                       "https://history.agentrelay.com:443", "https://history.agentrelay.com:0443",
                       "https://history.agentrelay.com:08443", "https://History.agentrelay.com",
                       "https://127.0.0.1", "https://history.internal", "https://history.example.com",
                       "https://example.com", "https://example.net:8443", "https://example.org",
                       "https://" + longest_host.replace("b" * 57, "b" * 58),
                       "https://history.agentrelay.com:65536", "https://history.agentrelay.com?x=y"]:
            with self.subTest(origin=origin):
                self.assertIn("ingestEdge.origin", self.render(overlay={"origin": origin}, fail=True))

    def test_image_repository_names_its_registry_explicitly(self):
        longest_host = ".".join(["a" * 63] * 3 + ["b" * 57, "com"])
        self.render(overlay={"image": {"repository": longest_host + "/i"}})
        for repository in ["session-ingest", "agentworkforce/session-ingest", "ghcr.io/image:latest",
                           "https://ghcr.io/org/image", "ghcr.io/org/image@sha256:" + "f" * 64,
                           "registry.agentrelay.com:65536/org/image",
                           longest_host.replace("b" * 57, "b" * 58) + "/i"]:
            with self.subTest(repository=repository):
                self.assertIn("ingestEdge.image.repository", self.render(
                    overlay={"image": {"repository": repository}}, fail=True))
        for repository in ["ghcr.io/agentworkforce/96bulls-services",
                           "registry.agentrelay.com:5000/team/session_ingest"]:
            self.render(overlay={"image": {"repository": repository}})

    def test_reader_and_ingest_require_the_same_audience(self):
        reader = yaml.safe_load(FIXTURE.read_text())["sessionReadApi"]
        self.render(read_api=reader)
        for origin in ["https://other.agentrelay.com:8443", "https://history.kind.agentrelay.com:9443"]:
            with self.subTest(origin=origin):
                self.assertIn("must exactly equal sessionReadApi.origin", self.render(
                    read_api={**reader, "origin": origin}, fail=True))

    def test_reader_and_ingest_require_the_same_canonical_bucket(self):
        reader = yaml.safe_load(FIXTURE.read_text())["sessionReadApi"]
        bucket = "same-canonical-bucket"
        reader["extraEnv"] = [{"name": "LOCKER_BUCKET", "value": bucket},
                              {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"},
                              {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}]
        self.render(overlay={"locker": {"bucket": bucket}}, read_api=reader)
        error = self.render(overlay={"locker": {"bucket": "different-bucket"}}, read_api=reader, fail=True)
        self.assertIn("sessionReadApi LOCKER_BUCKET must equal ingestEdge.locker.bucket", error)
        # A standalone reader may point to its own qualified canonical bucket.
        self.render(overlay={"enabled": False, "locker": {"bucket": "different-bucket"}}, read_api=reader)

    def test_ingest_bucket_refuses_surrounding_whitespace(self):
        for bucket in (" padded", "padded ", "\tpadded", "padded\n", True):
            with self.subTest(bucket=bucket):
                self.assertIn("ingestEdge.locker.bucket", self.render(overlay={"locker": {"bucket": bucket}}, fail=True))

    def test_fixture_endpoint_names_the_rendered_storage_service(self):
        docs = self.render(all_objects=True)
        storage = next(d for d in docs if d["kind"] == "Service" and
                       d["metadata"]["name"] == "session-object-storage")
        deploy = next(d for d in docs if d["kind"] == "Deployment" and
                      d["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "ingest-edge")
        env = {e["name"]: e for e in deploy["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertEqual(env["LOCKER_ENDPOINT"]["value"],
                         f'http://{storage["metadata"]["name"]}.ci.svc.cluster.local:9000')

    def test_endpoint_policy_refuses_external_plaintext_and_duplicate_path(self):
        for group, field in [("locker", "endpoint"), ("relaycontrol", "url")]:
            for url in ["http://metadata.example.com", "http://169.254.169.254", "https://127.0.0.1",
                        "http://locker:9000", "https://user:do-not-leak@control.agentrelay.com",
                        "https://control.agentrelay.com/internal/v1/auth/introspect",
                        "https://control.agentrelay.com?query=1", "https://control.agentrelay.com:0"]:
                with self.subTest(group=group, url=url):
                    error = self.render(overlay={group: {field: url}}, fail=True)
                    self.assertIn("ingestEdge", error)
                    self.assertNotIn("do-not-leak", error)
        self.assertIn("ingestEdge", self.render(overlay={"allowInClusterHttp": False}, fail=True))
        self.render(overlay={"allowInClusterHttp": False,
                            "relaycontrol": {"url": "https://control.agentrelay.com"},
                            "locker": {"endpoint": "https://objects.agentrelay.com"}})

    def test_endpoint_host_and_service_labels_have_dns_bounds(self):
        longest_host = ".".join(["a" * 63] * 3 + ["b" * 57, "com"])
        for group, field in [("locker", "endpoint"), ("relaycontrol", "url")]:
            with self.subTest(group=group):
                self.render(overlay={group: {field: "https://" + longest_host + ":8443"}})
                self.render(overlay={group: {field: "http://" + "s" * 63 + "." + "n" * 63 + ".svc.cluster.local:8080"}})
                for url in ["https://" + longest_host.replace("b" * 57, "b" * 58),
                            "http://" + "s" * 64 + ".ns.svc:8080",
                            "http://service." + "n" * 64 + ".svc:8080"]:
                    self.assertIn("ingestEdge", self.render(overlay={group: {field: url}}, fail=True))

    def test_no_extra_env_can_replace_auth_or_transport(self):
        for name in ["SERVICE", "RELAYHISTORY_SELFHOST_INGEST", "INGEST_SIGNING_KEY",
                     "INGEST_ACCEPTANCE_MODE", "INGEST_REPLICA_MODE", "INGEST_CUSTODY_SOURCE",
                     "INGEST_PRIVACY_AUTHORITY", "INGEST_PUBLISH_ENABLED",
                     "PGOPTIONS", "SESSION_POSTGRES_TLS_PROFILE"]:
            self.assertIn("extraEnv is not supported", self.render(
                overlay={"extraEnv": [{"name": name, "value": "unsafe"}]}, fail=True))

    def test_standard_kubernetes_schema(self):
        result = subprocess.run(["kubeconform", "-strict", "-summary"], input=yaml.safe_dump_all(self.render()),
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Valid: 2", result.stdout)
        self.assertIn("Skipped: 0", result.stdout)

    def test_umbrella_default_off_and_enabled_slot_preserve_existing_specs(self):
        fixture = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml").read_text())
        command = ["helm", "template", "agent-relay", str(ROOT / "charts/agent-relay"),
                   "-n", "agent-relay", "--is-upgrade", "-f", str(ROOT / "charts/agent-relay/values-eks.yaml"),
                   "--set", "sessions-pipeline.worker.acknowledgeWorkloadRename=true"]
        before = subprocess.run(command, capture_output=True, text=True, timeout=30)
        self.assertEqual(before.returncode, 0, before.stderr)
        with tempfile.TemporaryDirectory(prefix="ingest-edge-umbrella-") as directory:
            overlay = Path(directory) / "edge.yaml"
            overlay.write_text(yaml.safe_dump({"sessions-pipeline": {"ingestEdge": fixture["ingestEdge"]}}))
            after = subprocess.run(command + ["-f", str(overlay)], capture_output=True, text=True, timeout=30)
        self.assertEqual(after.returncode, 0, after.stderr)
        def objects(raw):
            return {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(raw) if d}
        old, new = objects(before.stdout), objects(after.stdout)
        self.assertFalse(any(d.get("metadata", {}).get("labels", {}).get("app.kubernetes.io/component") == "ingest-edge"
                             for d in old.values()))
        self.assertEqual(set(new) - set(old), {("Deployment", "agent-relay-ingest-edge"),
                                              ("Service", "agent-relay-ingest-edge")})
        self.assertEqual(set(old) - set(new), set())
        for key, value in old.items():
            self.assertEqual(new[key], value, key)


if __name__ == "__main__":
    unittest.main()
