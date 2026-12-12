"""PR-overlap alerts worker (overlapAlerts) chart contract: default-off and byte-identical, Pod Identity only,
secrets as files from a precreated Secret, refusals mirror the service's startup checks (service.ts, config.ts)."""
import copy
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / "charts/sessions-pipeline"
FIXTURE = CHART / "ci/overlap-alerts-values.yaml"
BASES = [CHART / "ci" / name for name in ("default-values.yaml", "pod-identity-values.yaml", "ingest-edge-s3-ledger-values.yaml", "native-consumer-values.yaml")]
DIGEST = "sha256:" + "a" * 64
SECRET_DIR = "/var/run/secrets/overlap-alerts"


def load(path):
    return yaml.safe_load(path.read_text())


def merge(base, extra):
    out = copy.deepcopy(base)
    for key, value in extra.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = merge(out[key], value)
        else:
            out[key] = value
    return out


def helm(values, *args):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "values.yaml"
        path.write_text(yaml.safe_dump(values))
        return subprocess.run(["helm", "template", "ci", str(CHART), "-n", "ci", "--no-hooks", "-f", str(path), *args],
                              text=True, capture_output=True)


def ours(docs):
    return [d for d in docs if d["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "overlap-alerts"
            or d["metadata"]["name"].endswith("overlap-alerts")]


class OverlapAlerts(unittest.TestCase):
    def render(self, values, fail=None):
        p = helm(values)
        if fail:
            self.assertNotEqual(p.returncode, 0, "rendered despite: " + fail)
            self.assertIn(fail, p.stderr)
            return None
        self.assertEqual(p.returncode, 0, p.stderr)
        return [d for d in yaml.safe_load_all(p.stdout) if d]

    @staticmethod
    def deployment(docs):
        return next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == "ci-overlap-alerts")

    def env(self, docs):
        return {e["name"]: e for e in self.deployment(docs)["spec"]["template"]["spec"]["containers"][0]["env"]}

    def test_default_off_renders_nothing_and_is_byte_identical(self):
        for base in BASES:
            with self.subTest(base=base.name):
                values = load(base)
                default = helm(values)
                self.assertEqual(default.returncode, 0, default.stderr)
                self.assertNotIn("overlap", default.stdout.lower())
                # Explicitly disabled with every other field set renders exactly the default.
                filled = merge(load(FIXTURE)["overlapAlerts"], {"enabled": False})
                self.assertEqual(default.stdout, helm(merge(values, {"overlapAlerts": filled})).stdout)

    def test_enabled_shape(self):
        docs = self.render(load(FIXTURE))
        dep = self.deployment(docs)
        spec, pod = dep["spec"], dep["spec"]["template"]["spec"]
        self.assertEqual(spec["replicas"], 1)
        self.assertEqual(spec["strategy"], {"type": "Recreate"})
        self.assertEqual(pod["serviceAccountName"], "sessions-pipeline-overlap-alerts")
        self.assertIs(pod["automountServiceAccountToken"], False)
        self.assertTrue(pod["securityContext"]["runAsNonRoot"])
        c = pod["containers"][0]
        self.assertEqual(c["image"], "ghcr.io/agentworkforce/96bulls-services@sha256:6f22ea17dff336e1431664542759fd27958649388b90a0b2f0881883caa7c6b2")
        self.assertNotIn("command", c)  # the image entrypoint dispatches SERVICE
        self.assertTrue(c["securityContext"]["readOnlyRootFilesystem"])
        self.assertEqual(c["readinessProbe"]["httpGet"], {"path": "/readyz", "port": "health"})
        self.assertEqual(c["livenessProbe"]["httpGet"], {"path": "/healthz", "port": "health"})
        self.assertEqual(c["ports"], [{"name": "health", "containerPort": 8081, "protocol": "TCP"}])
        env = {k: v.get("value") for k, v in self.env(docs).items()}
        self.assertEqual(env, {
            "SERVICE": "overlap-alerts",
            "OTEL_SERVICE_NAME": "overlap-alerts",
            "OTEL_EXPORTER_OTLP_ENDPOINT": "",
            "OVERLAP_ALERTS_ENABLED": "true",
            "OVERLAP_ALERTS_TICK_MS": "60000",
            "OVERLAP_ALERTS_S3_BUCKET": "sessions-pipeline-ci",
            "OVERLAP_ALERTS_S3_REGION": "us-west-2",
            "OVERLAP_ALERTS_WORKSPACES": "ws_ci_one,ws_ci_two",
            "OVERLAP_ALERTS_POLL_WORKSPACE": "ws_ci_one",
            "OVERLAP_ALERTS_REPOS": "example-org/service-a,example-org/service-b",
            "OVERLAP_ALERTS_RECIPIENT": "ci-person",
            "OVERLAP_ALERTS_RELAYCAST_API": "https://relaycast.example.com",
            "OVERLAP_ALERTS_NANGO_CONNECTION_ID": "github-relay",
            "OVERLAP_ALERTS_NANGO_SECRET_KEY_FILE": f"{SECRET_DIR}/nango-secret-key",
            "OVERLAP_ALERTS_OPENAI_API_KEY_FILE": f"{SECRET_DIR}/openai-api-key",
            "OVERLAP_ALERTS_RELAYCAST_TOKEN_FILE": f"{SECRET_DIR}/relaycast-token",
            "WORKER_HEALTH_PORT": "8081",
        })
        # No secret value or static AWS credential ever reaches the environment.
        for name in env:
            self.assertFalse(name.startswith("AWS_"), name)
            if any(s in name for s in ("KEY", "TOKEN")):
                self.assertTrue(name.endswith("_FILE"), name)
        vol = next(v for v in pod["volumes"] if v["name"] == "credentials")["secret"]
        self.assertEqual(vol["secretName"], "overlap-alerts-ci")
        self.assertEqual(vol["defaultMode"], 0o440)
        self.assertEqual(vol["items"], [
            {"key": "openai-api-key", "path": "openai-api-key"},
            {"key": "relaycast-token", "path": "relaycast-token"},
            {"key": "nango-secret-key", "path": "nango-secret-key"},
        ])
        mount = next(m for m in c["volumeMounts"] if m["name"] == "credentials")
        self.assertEqual(mount, {"name": "credentials", "mountPath": SECRET_DIR, "readOnly": True})
        sa = next(d for d in docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "sessions-pipeline-overlap-alerts")
        self.assertIs(sa["automountServiceAccountToken"], False)
        self.assertNotIn("annotations", sa["metadata"])  # Pod Identity binds by association, not annotation
        self.assertEqual(sorted(d["kind"] for d in ours(docs)), ["Deployment", "NetworkPolicy", "ServiceAccount"])

    def test_network_policy(self):
        docs = self.render(load(FIXTURE))
        np = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "ci-overlap-alerts")
        self.assertEqual(np["spec"]["policyTypes"], ["Ingress", "Egress"])
        self.assertEqual(np["spec"]["ingress"], [])
        self.assertEqual(np["spec"]["podSelector"]["matchLabels"], self.deployment(docs)["spec"]["selector"]["matchLabels"])
        egress = np["spec"]["egress"]
        self.assertEqual([r["ports"] for r in egress], [
            [{"protocol": "UDP", "port": 53}, {"protocol": "TCP", "port": 53}],
            [{"protocol": "TCP", "port": 443}],
            [{"protocol": "TCP", "port": 80}],
        ])
        self.assertTrue(all(r["to"] for r in egress))
        self.assertEqual(egress[2]["to"], [{"ipBlock": {"cidr": "169.254.170.23/32"}}])
        off = self.render(merge(load(FIXTURE), {"overlapAlerts": {"networkPolicy": {"enabled": False}}}))
        self.assertFalse([d for d in off if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "ci-overlap-alerts"])
        for rule in ("dns", "https", "workloadIdentity"):
            self.render(merge(load(FIXTURE), {"overlapAlerts": {"networkPolicy": {rule: {"to": []}}}}),
                        fail=f"overlapAlerts.networkPolicy.{rule}.to must list destinations")

    def test_github_app_source(self):
        values = merge(load(FIXTURE), {"overlapAlerts": {"github": {"nango": {"connectionId": ""}, "app": {"appId": "123", "installationId": "456"}},
                                                         "secret": {"githubAppKeyKey": "pem"}}})
        docs = self.render(values)
        env = {k: v.get("value") for k, v in self.env(docs).items()}
        self.assertEqual(env["OVERLAP_ALERTS_GITHUB_APP_ID"], "123")
        self.assertEqual(env["OVERLAP_ALERTS_GITHUB_INSTALLATION_ID"], "456")
        self.assertEqual(env["OVERLAP_ALERTS_GITHUB_APP_KEY_FILE"], f"{SECRET_DIR}/github-app-key")
        self.assertFalse([k for k in env if "NANGO" in k])
        items = next(v for v in self.deployment(docs)["spec"]["template"]["spec"]["volumes"] if v["name"] == "credentials")["secret"]["items"]
        self.assertEqual(items[-1], {"key": "pem", "path": "github-app-key"})
        self.assertEqual(len(items), 3)

    def test_optional_settings(self):
        docs = self.render(merge(load(FIXTURE), {"overlapAlerts": {"tickMs": None, "model": "gpt-5.6-luna",
                                                                    "github": {"nango": {"providerConfigKey": "github-relay-ro"}}}}))
        env = {k: v.get("value") for k, v in self.env(docs).items()}
        self.assertNotIn("OVERLAP_ALERTS_TICK_MS", env)
        self.assertEqual(env["OVERLAP_ALERTS_MODEL"], "gpt-5.6-luna")
        self.assertEqual(env["OVERLAP_ALERTS_NANGO_PROVIDER_CONFIG_KEY"], "github-relay-ro")
        plain = {k for k in self.env(self.render(load(FIXTURE)))}
        self.assertNotIn("OVERLAP_ALERTS_MODEL", plain)
        self.assertNotIn("OVERLAP_ALERTS_NANGO_PROVIDER_CONFIG_KEY", plain)

    def test_existing_service_account_and_pull_secrets(self):
        values = merge(load(FIXTURE), {"overlapAlerts": {"createServiceAccount": False}})
        docs = self.render(values)
        self.assertFalse([d for d in docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "sessions-pipeline-overlap-alerts"])
        pod = lambda v: self.deployment(self.render(v))["spec"]["template"]["spec"]
        inherited = merge(values, {"worker": {"imagePullSecrets": [{"name": "worker-pull"}]}})
        self.assertEqual(pod(inherited)["imagePullSecrets"], [{"name": "worker-pull"}])
        self.assertEqual(pod(merge(inherited, {"overlapAlerts": {"imagePullSecrets": [{"name": "own"}]}}))["imagePullSecrets"], [{"name": "own"}])
        self.assertNotIn("imagePullSecrets", pod(merge(inherited, {"overlapAlerts": {"imagePullSecrets": []}})))

    def rendered_service_accounts(self, values):
        """The worker, session-analysis and ingest-API ServiceAccounts as Helm actually renders them."""
        docs = self.render(values)
        pods = {d["metadata"]["name"]: d["spec"]["template"]["spec"].get("serviceAccountName")
                for d in docs if d["kind"] == "Deployment"}
        worker = {sa for name, sa in pods.items() if name.startswith(tuple(self.worker_prefixes(values))) and "session-analysis" not in name}
        analysis = {sa for name, sa in pods.items() if name.endswith("session-analysis")}
        ingest = {sa for name, sa in pods.items() if "session-ingest-api" in name or (values.get("alleyoop", {}).get("fullnameOverride") and name.startswith(values["alleyoop"]["fullnameOverride"]))}
        return worker, analysis, ingest

    @staticmethod
    def worker_prefixes(values):
        w = values.get("worker", {})
        return [w["fullnameOverride"]] if w.get("fullnameOverride") else [f"ci-{w.get('nameOverride', 'worker')}"]

    def test_refuses_effective_service_account_names(self):
        """Collisions with the names the worker, session-analysis and ingest API really use, generated or overridden.
        Each case renders the component first (overlap worker on a distinct account), reads the ServiceAccount its pods
        run as, then points overlapAlerts.serviceAccountName at it and expects the refusal."""
        analysis = {"enabled": True, "bucket": "sessions-pipeline-ci", "bucketRegion": "us-west-2", "keyPrefix": "96bulls",
                    "modelKeySecret": {"name": "analysis-model", "key": "OPENAI_API_KEY"},
                    "databaseSecret": {"name": "analysis-db", "key": "SESSION_ANALYSIS_DATABASE_URL"}}
        shapes = {
            "generated": {"worker": {"sessionAnalysis": analysis}},
            "worker fullnameOverride": {"worker": {"fullnameOverride": "pipeline-workers", "sessionAnalysis": analysis}},
            "worker nameOverride": {"worker": {"nameOverride": "wk", "sessionAnalysis": analysis}},
            "explicit names": {"worker": {"serviceAccount": {"name": "worker-sa"}, "sessionAnalysis": merge(analysis, {"serviceAccount": {"name": "analysis-sa"}})},
                               "alleyoop": {"serviceAccount": {"name": "ingest-sa"}}},
            "alleyoop fullnameOverride": {"alleyoop": {"fullnameOverride": "ingest-api"}, "worker": {"sessionAnalysis": analysis}},
        }
        expected = {
            "generated": ("ci-worker", "ci-worker-session-analysis", "ci-session-ingest-api"),
            "worker fullnameOverride": ("pipeline-workers", "pipeline-workers-session-analysis", "ci-session-ingest-api"),
            "worker nameOverride": ("ci-wk", "ci-wk-session-analysis", "ci-session-ingest-api"),
            "explicit names": ("worker-sa", "analysis-sa", "ingest-sa"),
            "alleyoop fullnameOverride": ("ci-worker", "ci-worker-session-analysis", "ingest-api"),
        }
        labels = ("the worker's ServiceAccount", "the session-analysis ServiceAccount", "the ingest API (alleyoop) ServiceAccount")
        for shape, extra in shapes.items():
            values = merge(load(FIXTURE), extra)
            worker, analysis_sa, ingest = self.rendered_service_accounts(values)
            want = expected[shape]
            with self.subTest(shape=shape, check="rendered"):
                self.assertEqual((worker, analysis_sa, ingest), ({want[0]}, {want[1]}, {want[2]}))
            for name, label in zip(want, labels):
                with self.subTest(shape=shape, collides_with=label):
                    self.render(merge(values, {"overlapAlerts": {"serviceAccountName": name}}),
                                fail=f"overlapAlerts.serviceAccountName must differ from {label} ({name})")
                    # Reusing an account without creating it is refused the same way.
                    self.render(merge(values, {"overlapAlerts": {"serviceAccountName": name, "createServiceAccount": False}}),
                                fail=f"overlapAlerts.serviceAccountName must differ from {label} ({name})")

    def test_umbrella_effective_names(self):
        """Inside agent-relay (release agent-relay) the generated worker account is agent-relay-worker."""
        umbrella = ROOT / "charts/agent-relay"
        if not (umbrella / "charts").is_dir():
            self.skipTest("agent-relay dependencies not built")
        oa = merge(load(FIXTURE)["overlapAlerts"], {"networkPolicy": {"enabled": False}})
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "values.yaml"
            for name, ok in (("agent-relay-worker", False), ("agent-relay-session-ingest-api", False), ("agent-relay-overlap-alerts", True)):
                path.write_text(yaml.safe_dump({"sessions-pipeline": {"overlapAlerts": merge(oa, {"serviceAccountName": name})}}))
                p = subprocess.run(["helm", "template", "agent-relay", str(umbrella), "-n", "ci", "--no-hooks",
                                    "-f", str(umbrella / "values-eks.yaml"), "-f", str(path)], text=True, capture_output=True)
                with self.subTest(name=name):
                    if ok:
                        self.assertEqual(p.returncode, 0, p.stderr[-2000:])
                    else:
                        self.assertNotEqual(p.returncode, 0)
                        self.assertIn(f"overlapAlerts.serviceAccountName must differ from", p.stderr)
                        self.assertIn(f"({name})", p.stderr)

    def test_secret_keys_follow_the_github_source(self):
        """Exactly the chosen source's keys are mounted: Nango never mounts the App key and the App never the Nango key."""
        def items(values):
            dep = self.deployment(self.render(values))
            return [i["key"] for i in next(v for v in dep["spec"]["template"]["spec"]["volumes"] if v["name"] == "credentials")["secret"]["items"]]
        base = merge(load(FIXTURE), {"overlapAlerts": {"secret": {"githubAppKeyKey": "app-pem", "nangoSecretKeyKey": "nango-key"}}})
        self.assertEqual(items(base), ["openai-api-key", "relaycast-token", "nango-key"])
        app = merge(base, {"overlapAlerts": {"github": {"nango": {"connectionId": ""}, "app": {"appId": "1", "installationId": "2"}}}})
        self.assertEqual(items(app), ["openai-api-key", "relaycast-token", "app-pem"])
        # The unused source's key is not validated or mounted: an empty one is fine.
        self.render(merge(base, {"overlapAlerts": {"secret": {"githubAppKeyKey": ""}}}))
        self.render(merge(app, {"overlapAlerts": {"secret": {"nangoSecretKeyKey": ""}}}))
        # The chosen source's key is required.
        self.render(merge(base, {"overlapAlerts": {"secret": {"nangoSecretKeyKey": ""}}}), fail="the nango-secret-key key must be a Secret data key")
        self.render(merge(app, {"overlapAlerts": {"secret": {"githubAppKeyKey": ""}}}), fail="the github-app-key key must be a Secret data key")
        # A key never projected may still collide with nothing: only the mounted keys must be distinct.
        self.render(merge(base, {"overlapAlerts": {"secret": {"githubAppKeyKey": "openai-api-key"}}}))

    def test_unified_services_digest(self):
        unified = merge(load(FIXTURE), {"releaseContract": {"unifiedServicesDigest": True},
                                        "worker": {"image": {"digest": DIGEST}}, "alleyoop": {"image": {"digest": DIGEST}},
                                        "sessionReadApi": {"image": {"digest": DIGEST}}, "ingestEdge": {"image": {"digest": DIGEST}},
                                        "searchIndexer": {"image": {"digest": DIGEST}}})
        self.render(unified, fail="releaseContract.unifiedServicesDigest requires overlapAlerts.image.digest to equal worker.image.digest")
        self.render(merge(unified, {"overlapAlerts": {"image": {"digest": DIGEST}}}))

    def test_refusals(self):
        base = load(FIXTURE)
        cases = [
            ({"overlapAlerts": "yes"}, "overlapAlerts must be an object"),
            ({"overlapAlerts": {"enabled": "true"}}, "overlapAlerts.enabled must be a boolean"),
            ({"overlapAlerts": {"image": {"digest": ""}}}, "overlapAlerts.image.digest must be sha256"),
            ({"overlapAlerts": {"image": {"digest": "latest"}}}, "overlapAlerts.image.digest must be sha256"),
            ({"overlapAlerts": {"serviceAccountName": ""}}, "overlapAlerts.serviceAccountName is required"),
            ({"overlapAlerts": {"serviceAccountName": "default"}}, "must not be the namespace default ServiceAccount"),
            ({"overlapAlerts": {"serviceAccountName": "Bad_Name"}}, "overlapAlerts.serviceAccountName must be a DNS label"),
            ({"overlapAlerts": {"serviceAccountName": "shared"}, "ingestEdge": {"serviceAccountName": "shared"}},
             "overlapAlerts.serviceAccountName must differ from ingestEdge.serviceAccountName"),
            ({"overlapAlerts": {"serviceAccountName": "shared"}, "rearmSweeper": {"serviceAccountName": "shared"}},
             "overlapAlerts.serviceAccountName must differ from rearmSweeper.serviceAccountName"),
            ({"overlapAlerts": {"serviceAccountName": "agent-relay-search-indexer"}},
             "overlapAlerts.serviceAccountName must differ from searchIndexer.serviceAccount.name"),
            ({"overlapAlerts": {"tickMs": 29999}}, "overlapAlerts.tickMs must be null or an integer from 30000 to 600000"),
            ({"overlapAlerts": {"tickMs": 600001}}, "overlapAlerts.tickMs must be null or an integer from 30000 to 600000"),
            ({"overlapAlerts": {"tickMs": "1m"}}, "overlapAlerts.tickMs must be null or an integer from 30000 to 600000"),
            ({"overlapAlerts": {"s3": {"bucket": ""}}}, "overlapAlerts.s3.bucket must be an S3 bucket name"),
            ({"overlapAlerts": {"s3": {"bucket": "Bad_Bucket"}}}, "overlapAlerts.s3.bucket must be an S3 bucket name"),
            ({"overlapAlerts": {"s3": {"region": ""}}}, "overlapAlerts.s3.region must be an AWS region"),
            ({"overlapAlerts": {"workspaces": []}}, "overlapAlerts.workspaces must list at least one workspace id"),
            ({"overlapAlerts": {"workspaces": "ws_ci_one"}}, "overlapAlerts.workspaces must be a list"),
            ({"overlapAlerts": {"workspaces": ["a,b"]}}, "overlapAlerts.workspaces entries must be workspace ids"),
            ({"overlapAlerts": {"pollWorkspace": "ws_other"}}, "overlapAlerts.pollWorkspace must be one of overlapAlerts.workspaces"),
            ({"overlapAlerts": {"repos": []}}, "overlapAlerts.repos must list 1 to 12"),
            ({"overlapAlerts": {"repos": [f"o/r{i}" for i in range(13)]}}, "overlapAlerts.repos must list 1 to 12"),
            ({"overlapAlerts": {"repos": ["not-a-repo"]}}, "overlapAlerts.repos entries must be owner/name"),
            ({"overlapAlerts": {"recipient": ""}}, "overlapAlerts.recipient is required"),
            ({"overlapAlerts": {"relaycastApi": "http://relaycast.example.com"}}, "overlapAlerts.relaycastApi must be the https base URL"),
            ({"overlapAlerts": {"relaycastApi": ""}}, "overlapAlerts.relaycastApi must be the https base URL"),
            ({"overlapAlerts": {"model": "bad model"}}, "overlapAlerts.model must be a model id"),
            ({"overlapAlerts": {"github": {"nango": {"connectionId": ""}}}}, "set exactly one of nango.connectionId or app.appId/app.installationId"),
            ({"overlapAlerts": {"github": {"app": {"appId": "1", "installationId": "2"}}}}, "set exactly one of nango.connectionId or app.appId/app.installationId"),
            ({"overlapAlerts": {"github": {"nango": {"connectionId": "bad id"}}}}, "overlapAlerts.github.nango.connectionId must be"),
            ({"overlapAlerts": {"github": {"nango": {"providerConfigKey": "bad/key"}}}}, "overlapAlerts.github.nango.providerConfigKey must be"),
            ({"overlapAlerts": {"github": {"nango": {"connectionId": ""}, "app": {"appId": 1, "installationId": "2"}}}}, "overlapAlerts.github.app.appId must be a string"),
            ({"overlapAlerts": {"github": {"nango": {"connectionId": ""}, "app": {"appId": "x", "installationId": "2"}}}}, "must both be numeric strings"),
            ({"overlapAlerts": {"github": {"nango": {"connectionId": ""}, "app": {"appId": "1", "installationId": ""}}}}, "must both be numeric strings"),
            ({"overlapAlerts": {"secret": {"name": ""}}}, "overlapAlerts.secret.name is required"),
            ({"overlapAlerts": {"secret": {"relaycastTokenKey": "openai-api-key"}}}, "overlapAlerts.secret keys must be distinct"),
            ({"overlapAlerts": {"secret": {"openaiApiKeyKey": "../x"}}}, "the openai-api-key key must be a Secret data key"),
            ({"overlapAlerts": {"networkPolicy": {"enabled": "true"}}}, "overlapAlerts.networkPolicy.enabled must be a boolean"),
            ({"overlapAlerts": {"imagePullSecrets": "creds"}}, "overlapAlerts.imagePullSecrets must be a list"),
        ]
        for extra, message in cases:
            with self.subTest(message=message, extra=extra):
                self.render(merge(base, extra), fail=message)

    def test_fixture_has_no_production_identifiers(self):
        text = FIXTURE.read_text()
        for marker in ("arn:aws", "agentrelay.com", "amazonaws.com"):
            self.assertNotIn(marker, text)


if __name__ == "__main__":
    unittest.main()
