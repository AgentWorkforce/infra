"""sessions-pipeline on native Azure Blob: ingest edge, search indexer and worker on one container.

Runtime support is per sessions-pipeline fefbc87c (the agent-relay-2026.11.24 image): session-ingest
(buildLockerStore + conditional writes) and session-pipeline-consumer (ownLocker) read Azure; alleyoop and
the stage workers refuse it (src/shared/env.ts vendorBindings), so the chart refuses them.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / "charts/sessions-pipeline"
CI = CHART / "ci"
BASE = [CI / "ingest-edge-values.yaml", CI / "search-indexer-values.yaml"]  # what azure-blob-values.yaml merges
AZURE = CI / "azure-blob-values.yaml"


def merge(a, b):
    for k, v in b.items():
        if isinstance(v, dict) and isinstance(a.get(k), dict):
            merge(a[k], v)
        else:
            a[k] = v
    return a


class AzureBlob(unittest.TestCase):
    def render(self, files, overrides=None, fail=None):
        args = ["helm", "template", "x", str(CHART), "-n", "x"]
        for f in files:
            args += ["-f", str(f)]
        with tempfile.TemporaryDirectory() as folder:
            if overrides:
                p = Path(folder) / "overrides.yaml"
                p.write_text(yaml.safe_dump(overrides))
                args += ["-f", str(p)]
            r = subprocess.run(args, text=True, capture_output=True)
        if fail:
            self.assertNotEqual(r.returncode, 0, "rendered but should fail: " + fail)
            self.assertIn(fail, r.stderr)
            return []
        self.assertEqual(r.returncode, 0, r.stderr)
        return [d for d in yaml.safe_load_all(r.stdout) if d]

    @staticmethod
    def locker_env(docs):
        out = {}
        for d in docs:
            if d["kind"] not in ("Deployment", "Job"):
                continue
            for c in d["spec"]["template"]["spec"]["containers"]:
                env = {x["name"]: x.get("value", x.get("valueFrom")) for x in c.get("env", [])}
                if "LOCKER_BUCKET" in env:
                    out[env.get("SERVICE")] = env
        return out

    def azure(self, overrides=None, fail=None):
        return self.render(BASE + [AZURE], overrides, fail)

    def test_null_v2_uses_indexer_validation(self):
        self.azure({"searchIndexer": {"enabled": False, "v2": None}},
                   fail="searchIndexer.v2.enabled must be a boolean")

    def test_every_locker_reader_and_writer_on_the_container(self):
        services = self.locker_env(self.azure())
        self.assertEqual(set(services), {"session-ingest", "session-pipeline-consumer", "session-pipeline-consumer-bootstrap", "work-groups-producer", "hoopdb-migrate"})
        for name, env in services.items():
            with self.subTest(service=name):
                self.assertEqual(env["LOCKER_PROVIDER"], "azure")
                self.assertEqual(env["LOCKER_BUCKET"], "sessions-ci")
                self.assertEqual(env["LOCKER_AZURE_ACCOUNT"], "exampleciacct")
                self.assertIn("secretKeyRef", env["LOCKER_AZURE_ACCOUNT_KEY"])
                for k in ("LOCKER_ACCESS_KEY_ID", "LOCKER_SECRET_ACCESS_KEY", "PIPELINE_RAW_PROVIDER"):
                    self.assertNotIn(k, env)
                self.assertFalse(env.get("LOCKER_ENDPOINT"))
        self.assertEqual(services["session-ingest"]["LOCKER_AZURE_ACCOUNT_KEY"]["secretKeyRef"], {"name": "ingest-store", "key": "account-key"})
        self.assertEqual(services["session-pipeline-consumer"]["LOCKER_AZURE_ACCOUNT_KEY"]["secretKeyRef"], {"name": "search-indexer-store", "key": "account-key"})
        # An explicit https endpoint (sovereign cloud) reaches both.
        ep = "https://exampleciacct.blob.core.usgovcloudapi.net"
        services = self.locker_env(self.azure({"ingestEdge": {"locker": {"endpoint": ep}}, "searchIndexer": {"locker": {"endpoint": ep}}, "worker": {"locker": {"endpoint": ep}}}))
        self.assertEqual(services["session-ingest"]["LOCKER_ENDPOINT"], ep)
        self.assertEqual(services["session-pipeline-consumer"]["LOCKER_ENDPOINT"], ep)

    def test_s3_fixtures_unchanged(self):
        for files in ([CI / "default-values.yaml"], [CI / "ingest-edge-values.yaml"], [CI / "search-indexer-values.yaml"],
                      [CI / "ingest-edge-s3-ledger-values.yaml"], [CI / "ingest-edge-pod-identity-values.yaml"], BASE):
            with self.subTest(files=[f.name for f in files]):
                docs = self.render(files)
                self.assertNotIn("LOCKER_AZURE", yaml.safe_dump_all(docs))

    @staticmethod
    def socket_values(prefix="96bulls"):
        return {
            "worker": {"secretKeys": {"lockerAzureAccountKey": ""},
                       "locker": {"azure": {"auth": "sas-socket", "keyPrefix": prefix}},
                       "components": {name: {"enabled": True} for name in ("bob-costas", "referee", "hoopdb-indexer")}},
            "ingestEdge": {"keyRoot": prefix, "locker": {"azure": {"auth": "sas-socket"}, "existingSecret": "", "accountKeyKey": ""}},
            "searchIndexer": {"keyPrefix": prefix, "locker": {"azure": {"auth": "sas-socket"}, "existingSecret": "", "accountKeyKey": ""}},
        }

    def test_socket_stage_workers_render_exactly_one_writer_prefix(self):
        for prefix in ("96bulls", "different-writer-root"):
            with self.subTest(prefix=prefix):
                docs = self.azure(self.socket_values(prefix))
                services = self.locker_env(docs)
                self.assertEqual(services["session-ingest"]["INGEST_KEY_ROOT"], prefix)
                for service in ("bob-costas", "referee", "hoopdb-indexer"):
                    self.assertEqual(services[service]["PIPELINE_KEY_PREFIX"], prefix)
                    self.assertEqual(services[service]["LOCKER_AZURE_AUTH"], "sas-socket")
                    self.assertNotIn("LOCKER_AZURE_ACCOUNT_KEY", services[service])
                    container = next(c for d in docs if d["kind"] == "Deployment"
                                     for c in d["spec"]["template"]["spec"]["containers"]
                                     if any(e.get("name") == "SERVICE" and e.get("value") == service for e in c.get("env", [])))
                    self.assertEqual([e for e in container["env"] if e["name"] == "PIPELINE_KEY_PREFIX"],
                                     [{"name": "PIPELINE_KEY_PREFIX", "value": prefix}])
                self.assertNotIn("PIPELINE_KEY_PREFIX", services["hoopdb-migrate"])

    def test_socket_stage_prefix_must_match_configured_writer_root(self):
        values = self.socket_values("different-writer-root")
        values["worker"]["locker"]["azure"]["keyPrefix"] = "96bulls"
        self.azure(values, fail="locker.azure.keyPrefix must equal ingestEdge.keyRoot")

    @staticmethod
    def enabled_reader(prefix="96bulls", shared_key_writer=False):
        reader = yaml.safe_load((CI / "read-api-values.yaml").read_text())["sessionReadApi"]
        reader["extraEnv"] = [
            {"name": "LOCKER_BUCKET", "value": "sessions-ci"},
            {"name": "LOCKER_PROVIDER", "value": "azure"},
            {"name": "LOCKER_AZURE_ACCOUNT", "value": "exampleciacct"},
            {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"},
            {"name": "PIPELINE_KEY_PREFIX", "value": prefix},
        ]
        if shared_key_writer:
            reader["extraEnv"].append({"name": "LOCKER_AZURE_ACCOUNT_KEY", "valueFrom": {
                "secretKeyRef": {"name": "read-api-store", "key": "account-key"}}})
        else:
            reader["extraEnv"] += [{"name": "LOCKER_AZURE_AUTH", "value": "sas-socket"},
                                   {"name": "LOCKER_AZURE_SAS_SOCKET", "value": "/lease/socket/lease.sock"}]
        return reader

    def test_socket_stage_default_root_with_enabled_canonical_reader(self):
        for shared_key_writer in (False, True):
            with self.subTest(shared_key_writer=shared_key_writer):
                values = self.socket_values()
                if shared_key_writer:
                    values["ingestEdge"]["locker"] = {"azure": {"auth": ""}}
                values["sessionReadApi"] = self.enabled_reader(shared_key_writer=shared_key_writer)
                services = self.locker_env(self.azure(values))
                self.assertEqual(services["session-read-api"]["LOCKER_BUCKET"], services["session-ingest"]["LOCKER_BUCKET"])
                self.assertEqual(services["session-read-api"]["PIPELINE_KEY_PREFIX"], "96bulls")
                self.assertEqual(services["session-ingest"]["INGEST_KEY_ROOT"], "96bulls")
                for service in ("bob-costas", "referee", "hoopdb-indexer"):
                    self.assertEqual(services[service]["PIPELINE_KEY_PREFIX"], "96bulls")

    def test_socket_stage_custom_root_refused_with_enabled_canonical_reader(self):
        for shared_key_writer in (False, True):
            # Reject both an unsupported custom reader root and a misleading
            # default reader root paired with the custom writer/stage root.
            for reader_prefix in ("different-writer-root", "96bulls"):
                with self.subTest(shared_key_writer=shared_key_writer, reader_prefix=reader_prefix):
                    values = self.socket_values("different-writer-root")
                    if shared_key_writer:
                        values["ingestEdge"]["locker"] = {"azure": {"auth": ""}}
                    values["sessionReadApi"] = self.enabled_reader(reader_prefix, shared_key_writer)
                    expected = ("LOCKER_BUCKET requires literal PIPELINE_KEY_PREFIX=96bulls"
                                if reader_prefix != "96bulls" else
                                "enabled canonical sessionReadApi require ingestEdge.keyRoot=96bulls")
                    self.azure(values, fail=expected)

    def test_socket_stage_prefix_matches_even_with_shared_key_writer(self):
        values = self.socket_values("different-writer-root")
        # Authentication is per role: the writer may use Shared Key while stages use SAS.
        values["ingestEdge"]["locker"] = {"azure": {"auth": ""}}
        services = self.locker_env(self.azure(values))
        self.assertIn("secretKeyRef", services["session-ingest"]["LOCKER_AZURE_ACCOUNT_KEY"])
        for service in ("bob-costas", "referee", "hoopdb-indexer"):
            self.assertEqual(services[service]["PIPELINE_KEY_PREFIX"], "different-writer-root")
        values["worker"]["locker"]["azure"]["keyPrefix"] = "96bulls"
        self.azure(values, fail="locker.azure.keyPrefix must equal ingestEdge.keyRoot")

    def test_socket_stage_prefix_refuses_invalid_and_indirect_values(self):
        for prefix in ("", "root/org", " root", "Root", "x" * 64, True, 123, {"valueFrom": {"secretKeyRef": {"name": "fake", "key": "prefix"}}}):
            with self.subTest(prefix=prefix):
                values = self.socket_values()
                values["worker"]["locker"]["azure"]["keyPrefix"] = prefix
                self.azure(values, fail="locker.azure.keyPrefix must be a bare literal key root")

    def test_socket_stage_prefix_cannot_be_duplicated_or_overridden(self):
        for entry in ({"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"},
                      {"name": "PIPELINE_KEY_PREFIX", "value": "other-root"},
                      {"name": "PIPELINE_KEY_PREFIX", "valueFrom": {"secretKeyRef": {"name": "fake", "key": "prefix"}}}):
            for component in (None, "bob-costas", "referee", "hoopdb-indexer"):
                with self.subTest(entry=entry, component=component):
                    values = self.socket_values()
                    if component is None:
                        values["worker"]["extraEnv"] = [entry]
                    else:
                        values["worker"]["components"][component]["env"] = [entry]
                    self.azure(values, fail="Azure stage workers manage PIPELINE_KEY_PREFIX")

    def test_default_s3_stage_prefix_env_stays_unset(self):
        services = self.locker_env(self.render([CI / "default-values.yaml"]))
        for service in ("bob-costas", "referee", "hoopdb-indexer"):
            self.assertNotIn("PIPELINE_KEY_PREFIX", services[service])

    def test_refusals(self):
        peer = [{"ipBlock": {"cidr": "10.0.0.0/8"}}]
        for overrides, msg in [
            ({"alleyoop": {"deployment": {"enabled": True}}}, "requires alleyoop.deployment.enabled=false"),
            ({"ingestEdge": {"ledger": "s3"}}, "requires ingestEdge.ledger=sql"),
            ({"ingestEdge": {"replicas": 2}}, "replicas above 1 requires ingestEdge.ledger=s3"),
            ({"ingestEdge": {"locker": {"credentials": {"mode": "podIdentity"}, "existingSecret": ""}, "serviceAccountName": "sa"}}, "ingestEdge.locker.provider=azure requires locker.credentials.mode=secret"),
            ({"ingestEdge": {"locker": {"azure": {"account": ""}}}}, "requires ingestEdge.locker.azure.account"),
            ({"ingestEdge": {"locker": {"bucket": "Bad_Container"}}}, "requires ingestEdge.locker.bucket to be an Azure container name"),
            ({"ingestEdge": {"locker": {"endpoint": "http://blob.x.svc.cluster.local"}}}, "ingestEdge.locker.endpoint must be a bare HTTPS DNS origin"),
            ({"ingestEdge": {"locker": {"accountKeyKey": ""}}}, "ingestEdge Secret/CA keys must be nonempty"),
            ({"ingestEdge": {"uploadDirect": {"mode": "on"}, "admission": {"mode": "async"}}}, "uploadDirect currently requires S3-compatible storage"),
            ({"searchIndexer": {"locker": {"bucket": "other-container"}}}, "requires searchIndexer.locker on the same Azure account, container and endpoint"),
            ({"searchIndexer": {"locker": {"provider": "s3", "endpoint": "http://session-object-storage:9000", "accessKeyIdKey": "a", "secretAccessKeyKey": "b"}}}, "requires searchIndexer.locker on the same Azure account, container and endpoint"),
            ({"searchIndexer": {"locker": {"credentials": {"mode": "podIdentity"}}}}, "searchIndexer.locker.provider=azure requires locker.credentials.mode=secret"),
            ({"searchIndexer": {"locker": {"endpoint": "http://blob.example.com"}}}, "must be empty or a bare https origin"),
            ({"searchIndexer": {"extraEnv": [{"name": "LOCKER_AZURE_ACCOUNT_KEY", "value": "x"}]}}, "searchIndexer.extraEnv must not set LOCKER_AZURE_ACCOUNT_KEY"),
            ({"worker": {"locker": {"provider": "s3", "endpoint": "http://session-object-storage:9000"}, "components": {"bob-costas": {"enabled": True}, "referee": {"enabled": True}, "hoopdb-indexer": {"enabled": True}}}}, "requires worker.locker on the same Azure account, container and endpoint"),
            ({"global": {"operatorSessionErase": {"fenceEnforced": True}}}, "does not support the operator session erase"),
            # Same store means the same effective endpoint too (empty = the account's public endpoint).
            ({"ingestEdge": {"locker": {"endpoint": "https://exampleciacct.blob.core.usgovcloudapi.net"}}, "searchIndexer": {"locker": {"endpoint": "https://exampleciacct.blob.core.usgovcloudapi.net"}}}, "requires worker.locker on the same Azure account, container and endpoint"),
            ({"searchIndexer": {"locker": {"endpoint": "https://other.blob.core.windows.net"}}}, "requires searchIndexer.locker on the same Azure account, container and endpoint"),
            ({"worker": {"locker": {"azure": {"account": "otheracct"}}}}, "requires worker.locker on the same Azure account, container and endpoint"),
            ({"nativeConsumer": {"enabled": True}, "searchIndexer": {"enabled": False}}, "does not support nativeConsumer.enabled=true"),
        ]:
            with self.subTest(msg=msg):
                self.azure(overrides, fail=msg)
        # The read API must read the same store (its Locker settings come through extraEnv).
        key = {"name": "LOCKER_AZURE_ACCOUNT_KEY", "valueFrom": {"secretKeyRef": {"name": "read-store", "key": "account-key"}}}
        good = [{"name": "LOCKER_PROVIDER", "value": "azure"}, {"name": "LOCKER_BUCKET", "value": "sessions-ci"},
                {"name": "LOCKER_AZURE_ACCOUNT", "value": "exampleciacct"}, key,
                {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"}, {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}]
        read = [AZURE, CI / "read-api-values.yaml"]
        services = self.locker_env(self.render(read, {"sessionReadApi": {"extraEnv": good}}))
        self.assertEqual(services["session-read-api"]["LOCKER_PROVIDER"], "azure")
        self.assertEqual(services["session-read-api"]["LOCKER_AZURE_ACCOUNT"], "exampleciacct")
        drop = lambda name: [e for e in good if e["name"] != name]
        for env, msg in [
            ([], "requires sessionReadApi.extraEnv on the same store"),
            (drop("LOCKER_AZURE_ACCOUNT_KEY"), "requires sessionReadApi.extraEnv on the same store"),
            (drop("LOCKER_AZURE_ACCOUNT") + [{"name": "LOCKER_AZURE_ACCOUNT", "value": "otheracct"}], "requires sessionReadApi.extraEnv on the same store"),
            (good + [{"name": "LOCKER_ENDPOINT", "value": "https://exampleciacct.blob.core.usgovcloudapi.net"}], "requires sessionReadApi.extraEnv on the same store"),
            (good + [{"name": "LOCKER_ACCESS_KEY_ID", "valueFrom": {"secretKeyRef": {"name": "m", "key": "rootUser"}}}], "requires sessionReadApi.extraEnv without LOCKER_ACCESS_KEY_ID"),
        ]:
            with self.subTest(read_api=msg, n=len(env)):
                self.render(read, {"sessionReadApi": {"extraEnv": env}}, fail=msg)
        # The indexer cannot read Azure while the ingest edge writes S3.
        self.render(BASE, {"searchIndexer": {"locker": {"provider": "azure", "bucket": "sessions-ci", "credentials": {"mode": "secret"},
                                                        "existingSecret": "s", "azure": {"account": "exampleciacct"}, "accountKeyKey": "account-key"}}},
                    fail="searchIndexer.locker.provider=azure requires ingestEdge.locker.provider=azure")


WORKER = ROOT / "charts/sessions-pipeline-worker"
WI = CI / "azure-blob-workload-identity-values.yaml"
MI = CI / "azure-blob-managed-identity-values.yaml"
WORKER_WI = WORKER / "ci/session-analysis-azure-workload-identity-values.yaml"
WORKER_MI = WORKER / "ci/session-analysis-azure-managed-identity-values.yaml"
WEBHOOK_ENV = ("AZURE_CLIENT_ID", "AZURE_TENANT_ID", "AZURE_FEDERATED_TOKEN_FILE", "AZURE_AUTHORITY_HOST")


class AzureEntra(unittest.TestCase):
    """Microsoft Entra (workload identity, managed identity) for every Azure Locker reader and writer."""
    render = AzureBlob.render
    azure = AzureBlob.azure
    locker_env = staticmethod(AzureBlob.locker_env)

    STAGE_WORKERS = ("bob-costas", "referee", "hoopdb-indexer")  # session-brief also needs nativeBrief (not Azure-specific)

    def test_stage_workers_read_azure_in_every_auth_mode(self):
        # Every worker component reads Azure Blob: the stage workers through Node-store handlers (Entra, SAS socket)
        # or the vendored raw route (Shared Key), session-brief through its own store. None is refused any more,
        # and each enabled one renders the same Locker settings as the rest of the worker.
        image = {"digest": "sha256:5abdf255c046a95018a8b8b6c0023d5beab8fde18249b5be0a05a78525d401d0"}
        # The chart's default services image predates Azure support in these workers: refused, not crashed.
        self.render([AZURE], {"worker": {"components": {c: {"enabled": True} for c in self.STAGE_WORKERS}}},
                    fail="need a services image from relayhistory-pipeline 64d79341 or later")
        on = {"worker": {"image": image, "components": {c: {"enabled": True} for c in self.STAGE_WORKERS}}}
        for name, files, auth in [("shared-key", [AZURE], "shared-key"), ("workload-identity", [WI], "workload-identity"),
                                  ("managed-identity", [MI], "managed-identity")]:
            with self.subTest(auth=name):
                env = self.locker_env(self.render(files, on))
                for c in self.STAGE_WORKERS:
                    self.assertIn(c, env, f"{c} not rendered with {name}")
                    self.assertEqual(env[c].get("LOCKER_PROVIDER"), "azure")
                    self.assertEqual(env[c].get("LOCKER_AZURE_ACCOUNT"), "exampleciacct")
                    # lockerStorageNamespace needs the writer's bare key root in every Azure mode.
                    self.assertEqual(env[c].get("PIPELINE_KEY_PREFIX"), "96bulls")
                    if auth != "shared-key":
                        self.assertEqual(env[c].get("LOCKER_AZURE_AUTH"), auth)
                        self.assertNotIn("LOCKER_AZURE_ACCOUNT_KEY", env[c])
                    for name_ in WEBHOOK_ENV:
                        self.assertNotIn(name_, env[c])
        # Workload identity: the stage worker pods carry the webhook label like the rest of the worker.
        docs = self.render([WI], on)
        labelled = {env.get("SERVICE") for _, labels, env in self.azure_pods(docs) if labels.get("azure.workload.identity/use") == "true"}
        for c in self.STAGE_WORKERS:
            self.assertIn(c, labelled)

    def render_chart(self, chart, files, overrides=None, fail=None):
        args = ["helm", "template", "x", str(chart), "-n", "x"]
        for f in files:
            args += ["-f", str(f)]
        with tempfile.TemporaryDirectory() as folder:
            if overrides:
                p = Path(folder) / "overrides.yaml"
                p.write_text(yaml.safe_dump(overrides))
                args += ["-f", str(p)]
            r = subprocess.run(args, text=True, capture_output=True)
        if fail:
            self.assertNotEqual(r.returncode, 0, "rendered but should fail: " + fail)
            self.assertIn(fail, r.stderr)
            return []
        self.assertEqual(r.returncode, 0, r.stderr)
        return [d for d in yaml.safe_load_all(r.stdout) if d]

    @staticmethod
    def azure_pods(docs):
        """(labels, env) for every pod template whose container reads the Azure Locker."""
        out = []
        for d in docs:
            if d["kind"] not in ("Deployment", "Job"):
                continue
            tpl = d["spec"]["template"]
            for c in tpl["spec"]["containers"]:
                env = {x["name"]: x.get("value", x.get("valueFrom")) for x in c.get("env", [])}
                if env.get("LOCKER_PROVIDER") == "azure":
                    out.append((d["metadata"]["name"], tpl["metadata"].get("labels", {}), env))
        return out

    def assert_entra(self, docs, mode, auth_key="LOCKER_AZURE_AUTH"):
        pods = self.azure_pods(docs)
        self.assertTrue(pods)
        for name, labels, env in pods:
            with self.subTest(pod=name):
                want = env.get(auth_key) or env.get("SESSION_ANALYSIS_AZURE_AUTH")
                self.assertEqual(want, mode)
                for k in ("LOCKER_AZURE_ACCOUNT_KEY", "SESSION_ANALYSIS_AZURE_ACCOUNT_KEY_FILE", "LOCKER_ACCESS_KEY_ID") + WEBHOOK_ENV:
                    self.assertNotIn(k, env)
                if mode == "workload-identity":
                    self.assertEqual(labels.get("azure.workload.identity/use"), "true")
                else:
                    self.assertNotIn("azure.workload.identity/use", labels)
        for d in docs:
            if d["kind"] in ("Deployment", "Job"):
                self.assertNotIn("azure-account-key", yaml.safe_dump(d["spec"]["template"]["spec"].get("volumes", [])))
        return pods

    def test_workload_identity_fixture(self):
        docs = self.render([WI])
        self.assert_entra(docs, "workload-identity")
        sas = {d["metadata"]["name"]: (d["metadata"].get("annotations") or {}) for d in docs
               if d["kind"] == "ServiceAccount" and "helm.sh/hook" not in (d["metadata"].get("annotations") or {})}
        self.assertEqual(sas["session-ingest-edge"]["azure.workload.identity/client-id"], "00000000-0000-0000-0000-0000000000b2")
        self.assertEqual(sas["agent-relay-search-indexer"]["azure.workload.identity/client-id"], "00000000-0000-0000-0000-0000000000b3")
        self.assertIn("00000000-0000-0000-0000-0000000000b1", [a.get("azure.workload.identity/client-id") for a in sas.values()])
        # Selectors never change (immutable): the label is on the pod template only.
        for d in docs:
            if d["kind"] == "Deployment":
                self.assertNotIn("azure.workload.identity/use", d["spec"]["selector"]["matchLabels"])
        # podLabel=false leaves the label to the operator.
        docs = self.render([WI], {"ingestEdge": {"locker": {"azure": {"workloadIdentity": {"podLabel": False}}}}})
        ingest = [l for n, l, e in self.azure_pods(docs) if "INGEST_KEY_ROOT" in e]
        self.assertTrue(ingest)
        self.assertNotIn("azure.workload.identity/use", ingest[0])

    def test_managed_identity_fixture(self):
        docs = self.render([MI])
        self.assert_entra(docs, "managed-identity")
        for d in docs:
            if d["kind"] == "ServiceAccount":
                self.assertNotIn("azure.workload.identity/client-id", d["metadata"].get("annotations") or {})

    def test_worker_fixtures(self):
        docs = self.render_chart(WORKER, [WORKER_WI], {"locker": {"azure": {"selfCheck": "off"}}})
        pods = self.assert_entra(docs, "workload-identity")
        analysis = [e for n, l, e in pods if e.get("SERVICE") == "session-analysis"][0]
        self.assertEqual(analysis["AZURE_STORAGE_TOKEN_SCOPE"], "https://storage.azure.com/.default")
        self.assertEqual(analysis["AZURE_STORAGE_SELF_CHECK"], "off")
        sas = {d["metadata"]["name"]: (d["metadata"].get("annotations") or {}) for d in docs if d["kind"] == "ServiceAccount"}
        self.assertEqual(sorted(a["azure.workload.identity/client-id"] for a in sas.values()),
                         ["00000000-0000-0000-0000-0000000000a1", "00000000-0000-0000-0000-0000000000a2"])
        self.assert_entra(self.render_chart(WORKER, [WORKER_MI]), "managed-identity")

    def test_default_mode_key_optional(self):
        # default without a key: Entra at runtime, no key rendered.
        docs = self.render([MI], {"ingestEdge": {"locker": {"azure": {"auth": "default"}}},
                                  "searchIndexer": {"locker": {"azure": {"auth": "default"}}},
                                  "worker": {"locker": {"azure": {"auth": "default"}}}})
        for name, labels, env in self.azure_pods(docs):
            with self.subTest(pod=name):
                self.assertEqual(env["LOCKER_AZURE_AUTH"], "default")
                self.assertNotIn("LOCKER_AZURE_ACCOUNT_KEY", env)
        # default with a key keeps the key; shared-key pins it.
        for mode in ("default", "shared-key"):
            services = self.locker_env(self.azure({"ingestEdge": {"locker": {"azure": {"auth": mode}}},
                                                   "searchIndexer": {"locker": {"azure": {"auth": mode}}},
                                                   "worker": {"locker": {"azure": {"auth": mode}}}}))
            for name, env in services.items():
                with self.subTest(mode=mode, service=name):
                    self.assertEqual(env["LOCKER_AZURE_AUTH"], mode)
                    self.assertIn("secretKeyRef", env["LOCKER_AZURE_ACCOUNT_KEY"])

    def test_entra_refusals(self):
        for files, overrides, msg in [
            ([WI], {"ingestEdge": {"locker": {"existingSecret": "ingest-store"}}}, "ingestEdge.locker.azure.auth=workload-identity refuses a configured account key"),
            ([MI], {"ingestEdge": {"locker": {"existingSecret": "ingest-store"}}}, "ingestEdge.locker.azure.auth=managed-identity refuses a configured account key"),
            ([WI], {"searchIndexer": {"locker": {"existingSecret": "search-indexer-store"}}}, "searchIndexer.locker.azure.auth=workload-identity refuses a configured account key"),
            ([MI], {"worker": {"secretKeys": {"lockerAzureAccountKey": "LOCKER_AZURE_ACCOUNT_KEY"}}}, "locker.azure.auth=managed-identity refuses a configured account key"),
            ([WI], {"ingestEdge": {"locker": {"azure": {"workloadIdentity": {"clientId": ""}}}}}, "ingestEdge.locker.azure.auth=workload-identity needs ingestEdge.locker.azure.workloadIdentity.clientId"),
            ([WI], {"ingestEdge": {"createServiceAccount": False, "serviceAccountName": ""}}, "requires a named ServiceAccount"),
            ([WI], {"searchIndexer": {"serviceAccount": {"annotations": {"azure.workload.identity/client-id": "00000000-0000-0000-0000-0000000000b3"}}}}, "set the workload identity client id once"),
            ([MI], {"ingestEdge": {"locker": {"azure": {"workloadIdentity": {"clientId": "00000000-0000-0000-0000-0000000000b2"}}}}}, "workloadIdentity.clientId requires ingestEdge.locker.azure.auth=workload-identity or default"),
            ([WI], {"ingestEdge": {"locker": {"azure": {"workloadIdentity": {"clientId": "not-a-guid"}}}}}, "must be the managed identity or app registration client id"),
            ([MI], {"ingestEdge": {"locker": {"azure": {"auth": "entra"}}}}, "unexpected Azure authentication mode"),
            ([MI], {"searchIndexer": {"locker": {"azure": {"tokenScope": "https://storage.azure.com"}}}}, "tokenScope must be an https resource ending /.default"),
            ([MI], {"ingestEdge": {"locker": {"azure": {"selfCheck": "on"}}}}, "selfCheck must be empty or off"),
            ([MI], {"ingestEdge": {"locker": {"azure": {"authorityHost": "http://login.example"}}}}, "authorityHost must be a bare https origin"),
            ([WI], {"worker": {"extraEnv": [{"name": "AZURE_CLIENT_ID", "value": "x"}]}}, "extraEnv must not set AZURE_CLIENT_ID"),
            ([MI], {"worker": {"extraEnv": [{"name": "LOCKER_AZURE_AUTH", "value": "shared-key"}]}}, "extraEnv must not set LOCKER_AZURE_AUTH"),
            ([WI], {"searchIndexer": {"extraEnv": [{"name": "AZURE_FEDERATED_TOKEN_FILE", "value": "/x"}]}}, "searchIndexer.extraEnv must not set AZURE_FEDERATED_TOKEN_FILE"),
            ([MI], {"ingestEdge": {"locker": {"credentials": {"mode": "podIdentity"}, "azure": {"auth": "shared-key"}}, "serviceAccountName": "sa"}}, "requires locker.credentials.mode=secret unless"),
            ([AZURE], {"ingestEdge": {"locker": {"azure": {"auth": "shared-key"}, "existingSecret": ""}}}, "ingestEdge.locker.existingSecret is required"),
        ]:
            with self.subTest(msg=msg):
                self.render(BASE + files if files[0] == AZURE else files, overrides, fail=msg)
        # podIdentity is accepted with an explicit Entra mode (no Secret at all).
        self.render([MI], {"ingestEdge": {"locker": {"credentials": {"mode": "podIdentity"}}, "serviceAccountName": "sa"},
                           "searchIndexer": {"locker": {"credentials": {"mode": "podIdentity"}}}})

    def test_worker_entra_refusals(self):
        for files, overrides, msg in [
            ([WORKER_WI], {"sessionAnalysis": {"azure": {"accountKeySecret": {"name": "sessions-pipeline"}}}}, "refuses an account key file"),
            ([WORKER_MI], {"sessionAnalysis": {"azure": {"accountKeySecret": {"key": "LOCKER_AZURE_ACCOUNT_KEY"}}}}, "refuses an account key file"),
            ([WORKER_MI], {"sessionAnalysis": {"azure": {"auth": "sas-socket"}}}, "the runner refuses sas-socket"),
            ([WORKER_WI], {"locker": {"azure": {"workloadIdentity": {"clientId": ""}}}}, "locker.azure.auth=workload-identity needs locker.azure.workloadIdentity.clientId"),
            ([WORKER_WI], {"components": {"coordination-advisor": {"env": [{"name": "AZURE_TENANT_ID", "value": "x"}]}}}, "components.coordination-advisor.env must not set AZURE_TENANT_ID"),
            ([WORKER_MI], {"sessionAnalysis": {"azure": {"workloadIdentity": {"clientId": "00000000-0000-0000-0000-0000000000a2"}}}}, "requires session-analysis in workload-identity or default"),
            ([WORKER_MI], {"locker": {"azure": {"auth": "shared-key"}}}, "secretKeys.lockerAzureAccountKey is required"),
            ([WORKER_MI], {"networkPolicy": {"enabled": True, "dns": {"to": [{"ipBlock": {"cidr": "10.0.0.10/32"}}]}, "database": {"to": [{"ipBlock": {"cidr": "10.0.0.0/8"}}]}, "objectStorage": {"to": [{"ipBlock": {"cidr": "10.1.0.0/16"}}]}}}, "networkPolicy.workloadIdentity.to must list destinations"),
        ]:
            with self.subTest(msg=msg):
                self.render_chart(WORKER, files, overrides, fail=msg)
        # Locker on managed identity, runner on its own workload identity.
        docs = self.render_chart(WORKER, [WORKER_MI], {"sessionAnalysis": {"azure": {"auth": "workload-identity", "workloadIdentity": {"clientId": "00000000-0000-0000-0000-0000000000a2"}}}})
        pods = {e.get("SERVICE"): (l, e) for n, l, e in self.azure_pods(docs)}
        self.assertEqual(pods["session-analysis"][1]["SESSION_ANALYSIS_AZURE_AUTH"], "workload-identity")
        self.assertEqual(pods["session-analysis"][0]["azure.workload.identity/use"], "true")
        self.assertEqual(pods["hoopdb-migrate"][1]["LOCKER_AZURE_AUTH"], "managed-identity")
        self.assertNotIn("azure.workload.identity/use", pods["hoopdb-migrate"][0])

    CID = "00000000-0000-0000-0000-0000000000c1"
    MANUAL = "00000000-0000-0000-0000-0000000000d4"
    ROLL = "agentworkforce.dev/azure-workload-identity-client-id"
    FACTS = {"searchIndexer": {"outputFacts": {"enabled": True, "bootstrap": {"enabled": True}}, "bootstrap": {"existingSecret": "o"}}}

    @staticmethod
    def merged(*parts):
        out = {}
        for part in parts:
            merge(out, yaml.safe_load(yaml.safe_dump(part)))
        return out

    def facts_job_names(self, overrides):
        return [d["metadata"]["name"] for d in self.render([WI], self.merged(self.FACTS, overrides))
                if d["kind"] == "Job" and "output-facts" in d["metadata"]["name"]]

    def test_default_with_client_id_opts_into_webhook(self):
        docs = self.render([MI], {"ingestEdge": {"createServiceAccount": True, "serviceAccountName": "session-ingest-edge",
                                                 "locker": {"azure": {"auth": "default", "workloadIdentity": {"clientId": self.CID}}}}})
        ingest = next(d for d in docs if d["kind"] == "Deployment" and "ingest-edge" in d["metadata"]["name"])
        tpl = ingest["spec"]["template"]["metadata"]
        self.assertEqual(tpl["labels"]["azure.workload.identity/use"], "true")
        self.assertEqual(tpl["annotations"][self.ROLL], self.CID)
        sa = next(d for d in docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "session-ingest-edge")
        self.assertEqual(sa["metadata"]["annotations"]["azure.workload.identity/client-id"], self.CID)

    def test_default_without_client_id_has_no_label(self):
        docs = self.render([MI], {"ingestEdge": {"locker": {"azure": {"auth": "default"}}}})
        ingest = next(d for d in docs if d["kind"] == "Deployment" and "ingest-edge" in d["metadata"]["name"])
        self.assertNotIn("azure.workload.identity/use", ingest["spec"]["template"]["metadata"]["labels"])

    def test_client_id_rolls_deployments(self):
        for d in self.render([WI]):
            if d["kind"] == "Deployment" and d["spec"]["template"]["metadata"].get("labels", {}).get("azure.workload.identity/use"):
                self.assertIn(self.ROLL, d["spec"]["template"]["metadata"].get("annotations", {}))
        for d in self.render_chart(WORKER, [WORKER_WI]):
            if d["kind"] == "Deployment":
                self.assertIn(self.ROLL, d["spec"]["template"]["metadata"]["annotations"])

    def test_worker_client_id_renames_jobs(self):
        def migrate(overrides):
            docs = self.render_chart(WORKER, [WORKER_WI], overrides)
            job = next(d for d in docs if d["kind"] == "Job" and "migrate" in d["metadata"]["name"])
            return job["metadata"]["name"], job["spec"]["template"]["metadata"].get("annotations", {})
        name_a, ann_a = migrate(None)
        name_b, ann_b = migrate({"locker": {"azure": {"workloadIdentity": {"clientId": self.CID}}}})
        self.assertEqual(ann_a[self.ROLL], "00000000-0000-0000-0000-0000000000a1")
        self.assertEqual(ann_b[self.ROLL], self.CID)
        self.assertNotEqual(name_a, name_b)

    def test_effective_client_id_from_manual_annotation(self):
        manual = {"searchIndexer": {"locker": {"azure": {"workloadIdentity": {"clientId": ""}}},
                                    "serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.MANUAL}}}}
        docs = self.render([WI], manual)
        indexer = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("search-indexer"))
        tpl = indexer["spec"]["template"]["metadata"]
        self.assertEqual(tpl["annotations"][self.ROLL], self.MANUAL)
        self.assertEqual(tpl["labels"]["azure.workload.identity/use"], "true")
        # default + a manual annotation also opts the indexer in.
        docs = self.render([MI], self.merged(manual, {"searchIndexer": {"locker": {"azure": {"auth": "default"}}}}))
        indexer = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("search-indexer"))
        self.assertEqual(indexer["spec"]["template"]["metadata"]["annotations"][self.ROLL], self.MANUAL)
        # Worker: a manual worker or runner ServiceAccount annotation is the effective id.
        wdocs = self.render_chart(WORKER, [WORKER_WI], {
            "locker": {"azure": {"workloadIdentity": {"clientId": ""}}},
            "serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.MANUAL}},
            "sessionAnalysis": {"azure": {"workloadIdentity": {"clientId": ""}},
                                "serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.CID}}}})
        anns = {e.get("SERVICE"): d["spec"]["template"]["metadata"]["annotations"][self.ROLL]
                for d in wdocs if d["kind"] in ("Deployment", "Job")
                for c in d["spec"]["template"]["spec"]["containers"]
                for e in [{x["name"]: x.get("value") for x in c.get("env", [])}]}
        self.assertEqual(anns["session-analysis"], self.CID)
        self.assertEqual(anns["hoopdb-migrate"], self.MANUAL)

    def test_client_id_set_once_in_every_mode(self):
        for mode in ("workload-identity", "default"):
            with self.subTest(chart="sessions-pipeline", mode=mode):
                self.render([WI], {"searchIndexer": {"locker": {"azure": {"auth": mode}},
                                                     "serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.MANUAL}}}},
                            fail="set the workload identity client id once")
            with self.subTest(chart="worker", mode=mode):
                self.render_chart(WORKER, [WORKER_WI], {"locker": {"azure": {"auth": mode}},
                                                         "serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.MANUAL}}},
                                  fail="set the workload identity client id once")
                self.render_chart(WORKER, [WORKER_WI], {"locker": {"azure": {"auth": mode}},
                                                         "sessionAnalysis": {"serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.MANUAL}}}},
                                  fail="set the session-analysis workload identity client id once")

    def test_podidentity_accepted_without_key(self):
        # Managed-identity ingest in podIdentity needs no named ServiceAccount; keyless default
        # search indexer accepts podIdentity.
        self.render([MI], {"ingestEdge": {"locker": {"credentials": {"mode": "podIdentity"}}},
                           "searchIndexer": {"locker": {"credentials": {"mode": "podIdentity"}, "azure": {"auth": "default"}}}})

    def test_output_facts_job_name_follows_identity(self):
        a = self.facts_job_names({"searchIndexer": {"locker": {"azure": {"workloadIdentity": {"podLabel": True}}}}})
        b = self.facts_job_names({"searchIndexer": {"locker": {"azure": {"workloadIdentity": {"podLabel": False}}}}})
        c = self.facts_job_names({"searchIndexer": {"locker": {"azure": {"workloadIdentity": {"clientId": self.CID}}}}})
        self.assertNotEqual(a, b)
        self.assertNotEqual(a, c)

    def bootstrap_jobs(self, chart, overrides):
        return [d for d in self.render_chart(chart, [AZURE], overrides)
                if d["kind"] == "Job" and "-bootstrap-" in d["metadata"]["name"]
                and not any(t in d["metadata"]["name"] for t in ("-bootstrap-wait-", "-bootstrap-guard-", "output-facts"))]

    def test_bootstrap_job_upgrade_from_main_is_safe(self):
        # r4816114805 (immutable bootstrap Job on upgrade). The bootstrap Job's pod template is immutable, so on
        # `helm upgrade` from origin/main with unchanged values it must keep BOTH its name and its pod template (no new
        # webhook label). Shared Key plus a manual SA client-id annotation is valid on main; `default` and the Entra modes
        # do not exist there, so reaching them changes values, which the Job name already hashes.
        values = {"searchIndexer": {"serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.CID}}}}
        with tempfile.TemporaryDirectory() as folder:
            # main's chart with main's OWN file:// subcharts (worker, ingest, read API): copying this branch's built
            # subcharts would mismatch main's pinned versions, and Helm then drops the `worker` alias and its values.
            # Only the remote dependencies (cluster, minio, otel) are reused from this branch's build.
            local = ["sessions-pipeline", "sessions-pipeline-worker", "session-ingest-api", "session-read-api"]
            arc = subprocess.run(["bash", "-c", f"git -C {ROOT} archive origin/main {' '.join('charts/' + c for c in local)} | tar -x -C {folder}"],
                                 capture_output=True, text=True)
            if arc.returncode != 0:
                self.skipTest("origin/main is not available: " + arc.stderr.strip())
            deps = CHART / "charts"
            if not deps.is_dir():
                self.skipTest("dependency charts are not built (helm dependency build)")
            target = Path(folder) / "charts/sessions-pipeline/charts"
            target.mkdir()
            for tgz in deps.glob("*.tgz"):
                if not any(tgz.name.startswith(c + "-") and tgz.name[len(c) + 1:][:1].isdigit() for c in local):
                    shutil.copy(tgz, target)
            for c in local[1:]:
                pkg = subprocess.run(["helm", "package", str(Path(folder) / "charts" / c), "-d", str(target)], capture_output=True, text=True)
                self.assertEqual(pkg.returncode, 0, pkg.stderr)
            before = self.bootstrap_jobs(Path(folder) / "charts/sessions-pipeline", values)
        after = self.bootstrap_jobs(CHART, values)
        self.assertTrue(before and after)
        # The safety property is "same name implies same pod template": Helm then leaves the Job alone. A branch that
        # changes the bootstrap itself (its guard script, so its content-named ConfigMap) gets a new Job name, which
        # is a new Job, never an in-place patch. Only an unchanged name with a changed template is refused.
        if before[0]["metadata"]["name"] == after[0]["metadata"]["name"]:
            self.assertEqual(before[0]["spec"]["template"], after[0]["spec"]["template"])
        else:
            self.assertNotEqual(before[0]["spec"]["template"], after[0]["spec"]["template"])

    def test_bootstrap_job_name_follows_identity_wiring(self):
        # Adding webhook wiring (here: `default` + a manual SA client-id annotation) always yields a new bootstrap Job
        # name, never an in-place patch of an existing Job's immutable pod template.
        plain = {"searchIndexer": {"locker": {"azure": {"auth": "default"}}}}
        wired = self.merged(plain, {"searchIndexer": {"serviceAccount": {"annotations": {"azure.workload.identity/client-id": self.CID}}}})
        a, b = self.bootstrap_jobs(CHART, plain), self.bootstrap_jobs(CHART, wired)
        self.assertNotIn("azure.workload.identity/use", a[0]["spec"]["template"]["metadata"].get("labels", {}))
        self.assertEqual(b[0]["spec"]["template"]["metadata"]["labels"]["azure.workload.identity/use"], "true")
        self.assertNotEqual(a[0]["metadata"]["name"], b[0]["metadata"]["name"])

    def test_passthrough_value_refusals(self):
        for overrides, msg in [
            ({"ingestEdge": {"locker": {"azure": {"selfCheck": False}}}}, "selfCheck must be a string"),
            ({"ingestEdge": {"locker": {"azure": {"authorityHost": "https://login.example:0"}}}}, "authorityHost must be a bare https origin"),
            ({"searchIndexer": {"locker": {"azure": {"authorityHost": "https://login.example:99999"}}}}, "authorityHost must be a bare https origin"),
        ]:
            with self.subTest(msg=msg, o=overrides):
                self.render([MI], overrides, fail=msg)

    def test_worker_env_and_label_refusals(self):
        for overrides, msg in [
            ({"podLabels": {"azure.workload.identity/use": "false"}}, 'podLabels azure.workload.identity/use must be'),
            ({"components": {"coordination-advisor": {"env": [{"name": "LOCKER_AZURE_AUTH", "value": "shared-key"}]}}}, "components.coordination-advisor.env must not set LOCKER_AZURE_AUTH"),
            ({"locker": {"azure": {"selfCheck": False}}}, "selfCheck must be a string"),
            ({"locker": {"azure": {"authorityHost": "https://login.example:0"}}}, "authorityHost must be a bare https origin"),
            ({"extraEnv": [{"name": "AZURE_AUTHORITY_HOST", "value": "https://x"}]}, "extraEnv must not set AZURE_AUTHORITY_HOST"),
        ]:
            with self.subTest(msg=msg):
                self.render_chart(WORKER, [WORKER_WI], overrides, fail=msg)

    def test_worker_external_secrets_key_mapping(self):
        # Keyless Entra needs no account-key mapping; Shared Key still does.
        es = {"externalSecrets": {"enabled": True, "secretStoreRef": {"name": "store"},
                                  "data": {"HOOPDB_URL": {"key": "k", "property": "url"}}}}
        for f in (WORKER_WI, WORKER_MI):
            docs = self.render_chart(WORKER, [f], es)
            self.assertTrue([d for d in docs if d["kind"] == "ExternalSecret"])
        self.render_chart(WORKER, [WORKER / "ci/session-analysis-azure-blob-values.yaml"], es,
                          fail="externalSecrets.data must map LOCKER_AZURE_ACCOUNT_KEY")

    def test_socket_ingest_reader_modes(self):
        values = AzureBlob.socket_values()
        reader = AzureBlob.enabled_reader()
        reader["extraEnv"] = [e for e in reader["extraEnv"] if e["name"] not in ("LOCKER_AZURE_AUTH", "LOCKER_AZURE_SAS_SOCKET")]
        values["sessionReadApi"] = reader
        v = yaml.safe_load(yaml.safe_dump(values))
        v["sessionReadApi"]["extraEnv"].append({"name": "LOCKER_AZURE_AUTH", "value": "managed-identity"})
        services = self.locker_env(self.azure(v))
        self.assertEqual(services["session-read-api"]["LOCKER_AZURE_AUTH"], "managed-identity")
        # workload-identity is refused for the read API until its chart can render the webhook wiring.
        v = yaml.safe_load(yaml.safe_dump(values))
        v["sessionReadApi"]["extraEnv"].append({"name": "LOCKER_AZURE_AUTH", "value": "workload-identity"})
        self.azure(v, fail="LOCKER_AZURE_AUTH=workload-identity is not supported yet")
        v = yaml.safe_load(yaml.safe_dump(values))
        v["sessionReadApi"]["extraEnv"].append({"name": "LOCKER_AZURE_ACCOUNT_KEY", "valueFrom": {"secretKeyRef": {"name": "r", "key": "k"}}})
        self.azure(v, fail="requires sessionReadApi.extraEnv on the same store")

    def test_read_api_entra(self):
        read = [AZURE, CI / "read-api-values.yaml"]
        base = [{"name": "LOCKER_PROVIDER", "value": "azure"}, {"name": "LOCKER_BUCKET", "value": "sessions-ci"},
                {"name": "LOCKER_AZURE_ACCOUNT", "value": "exampleciacct"},
                {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"}, {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}]
        services = self.locker_env(self.render(read, {"sessionReadApi": {"extraEnv": base + [{"name": "LOCKER_AZURE_AUTH", "value": "managed-identity"}]}}))
        self.assertEqual(services["session-read-api"]["LOCKER_AZURE_AUTH"], "managed-identity")
        key = {"name": "LOCKER_AZURE_ACCOUNT_KEY", "valueFrom": {"secretKeyRef": {"name": "read-store", "key": "account-key"}}}
        self.render(read, {"sessionReadApi": {"extraEnv": base + [{"name": "LOCKER_AZURE_AUTH", "value": "managed-identity"}, key]}},
                    fail="refuses LOCKER_AZURE_ACCOUNT_KEY")
        # The session-read-api chart cannot render the workload identity pod label or SA annotation yet: refused.
        self.render(read, {"sessionReadApi": {"extraEnv": base + [{"name": "LOCKER_AZURE_AUTH", "value": "workload-identity"}]}},
                    fail="LOCKER_AZURE_AUTH=workload-identity is not supported yet")
        self.render(read, {"sessionReadApi": {"extraEnv": base + [{"name": "LOCKER_AZURE_AUTH", "value": "shared-key"}]}},
                    fail="requires sessionReadApi.extraEnv on the same store")
        # shared-key is valid for the read API only with the account key from a secretKeyRef (documented as such).
        keyed = self.locker_env(self.render(read, {"sessionReadApi": {"extraEnv": base + [{"name": "LOCKER_AZURE_AUTH", "value": "shared-key"}, key]}}))
        self.assertEqual(keyed["session-read-api"]["LOCKER_AZURE_AUTH"], "shared-key")


if __name__ == "__main__":
    unittest.main()
