"""Operator session erase chart contract: default-off, secret-only, fail closed."""
import copy
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]


class OperatorSessionErase(unittest.TestCase):
    def pipeline_values(self):
        values = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/native-consumer-values.yaml").read_text())
        ingest = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml").read_text())["ingestEdge"]
        native = values["nativeConsumer"]
        ingest["image"] = copy.deepcopy(native["image"])
        ingest["locker"] = copy.deepcopy(native["locker"])
        ingest["locker"].setdefault("provider", "s3")
        ingest["locker"].setdefault("region", "us-east-1")
        native["locker"].setdefault("region", "us-east-1")
        ingest["keyRoot"] = native.get("keyPrefix", "96bulls")
        ingest["admission"] = {"mode": "sync"}
        ingest["uploadDirect"] = {"mode": "off"}
        ingest["postgres"]["poolMax"] = 2
        values["ingestEdge"] = ingest
        reader = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/read-api-values.yaml").read_text())["sessionReadApi"]
        reader["image"] = copy.deepcopy(native["image"])
        reader["origin"] = ingest["origin"]
        reader["completeSince"] = native["completeSince"]
        reader["search"]["backendId"] = native["backendId"]
        reader["postgresCa"].update(configMap=native["postgres"]["caConfigMap"], sha256=native["postgres"]["caSha256"])
        reader["extraEnv"] = [{"name": k, "value": v} for k, v in {
            "LOCKER_BUCKET": ingest["locker"]["bucket"],
            "LOCKER_ENDPOINT": ingest["locker"]["endpoint"],
            "LOCKER_REGION": ingest["locker"]["region"],
            "PIPELINE_KEY_PREFIX": ingest["keyRoot"],
            "PIPELINE_ORG_FROM_PREFIX": "true",
        }.items()]
        values["sessionReadApi"] = reader
        return values

    def enable_pipeline(self, values, *, api=True, bytes_=True):
        # The supported erase composition has no legacy writers. Establish a
        # valid baseline before individual fail-closed tests turn one back on.
        values.setdefault("alleyoop", {}).setdefault("ingest", {})["replicas"] = 0
        components = values.setdefault("worker", {}).setdefault("components", {})
        worker_defaults = yaml.safe_load((ROOT / "charts/sessions-pipeline-worker/values.yaml").read_text())["components"]
        for name in worker_defaults:
            components.setdefault(name, {})["replicas"] = 0
        values.setdefault("global", {}).setdefault("operatorSessionErase", {})["fenceEnforced"] = True
        values["operatorSessionErase"] = {
            "api": {"enabled": api, "existingSecret": "erase-api", "secretKey": "current", "previousSecretKey": "previous"},
            "bytes": {
                "enabled": bytes_,
                "s3Credentials": {"existingSecret": "erase-s3", "accessKeyIdKey": "access", "secretAccessKeyKey": "secret"},
                "postgresSearch": {"existingSecret": "erase-search", "urlKey": "url"},
                "opensearch": {"existingSecret": "", "usernameKey": "username", "passwordKey": "password"},
            },
        }

    def render(self, chart, values, *, fail=None, namespace="ci"):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "values.yaml"
            path.write_text(yaml.safe_dump(values))
            p = subprocess.run(["helm", "template", "test", str(ROOT / "charts" / chart), "-n", namespace, "-f", str(path)], text=True, capture_output=True)
        if fail:
            self.assertNotEqual(p.returncode, 0, p.stdout)
            self.assertIn(fail.lower(), p.stderr.lower())
            return None
        self.assertEqual(p.returncode, 0, p.stderr)
        return [doc for doc in yaml.safe_load_all(p.stdout) if doc]

    @staticmethod
    def deployments(docs):
        return [d for d in docs if d.get("kind") == "Deployment"]

    @staticmethod
    def env(container):
        return {item["name"]: item for item in container["env"]}

    def test_default_off_is_absent(self):
        docs = self.render("sessions-pipeline", self.pipeline_values())
        for deploy in self.deployments(docs):
            for container in deploy["spec"]["template"]["spec"].get("containers", []):
                self.assertFalse(any(name.startswith("SESSION_ERASE_") for name in self.env(container)))

    def test_full_postgres_contract_reaches_only_runtime_replicas(self):
        values = self.pipeline_values()
        self.enable_pipeline(values)
        docs = self.render("sessions-pipeline", values)
        deployments = self.deployments(docs)
        selected = {}
        for deploy in deployments:
            labels = deploy["metadata"].get("labels", {})
            component = labels.get("app.kubernetes.io/component")
            if component in {"ingest-edge", "native-consumer", "read-api"}:
                selected[component] = self.env(deploy["spec"]["template"]["spec"]["containers"][0])
        self.assertEqual(set(selected), {"ingest-edge", "native-consumer", "read-api"})
        for env in selected.values():
            self.assertEqual(env["SESSION_ERASE_FENCE_ENFORCED"]["value"], "1")
        ingest = selected["ingest-edge"]
        self.assertEqual(ingest["SESSION_ERASE_API_ENABLED"]["value"], "1")
        self.assertEqual(ingest["SESSION_ERASE_BYTES_ENABLED"]["value"], "1")
        self.assertEqual(ingest["SESSION_ERASE_API_SECRET"]["valueFrom"]["secretKeyRef"], {"name": "erase-api", "key": "current"})
        self.assertEqual(ingest["SESSION_ERASE_API_SECRET_PREVIOUS"]["valueFrom"]["secretKeyRef"], {"name": "erase-api", "key": "previous"})
        self.assertEqual(ingest["SESSION_ERASE_S3_ACCESS_KEY_ID"]["valueFrom"]["secretKeyRef"]["name"], "erase-s3")
        self.assertEqual(ingest["SESSION_ERASE_SEARCH_POSTGRES_URL"]["valueFrom"]["secretKeyRef"], {"name": "erase-search", "key": "url"})
        self.assertEqual(ingest["SESSION_ERASE_S3_BUCKET"]["value"], values["ingestEdge"]["locker"]["bucket"])
        self.assertEqual(ingest["SESSION_ERASE_S3_REGION"]["value"], values["ingestEdge"]["locker"]["region"])
        self.assertEqual(ingest["SESSION_ERASE_KEY_ROOT"]["value"], values["ingestEdge"]["keyRoot"])
        for job in (d for d in docs if d.get("kind") == "Job"):
            for container in job["spec"]["template"]["spec"].get("containers", []):
                self.assertNotIn("SESSION_ERASE_FENCE_ENFORCED", self.env(container))

    def test_share_transcript_renders_with_each_erase_mode(self):
        for api, bytes_ in ((True, False), (False, True), (True, True)):
            with self.subTest(api=api, bytes_=bytes_):
                values = self.pipeline_values()
                self.enable_pipeline(values, api=api, bytes_=bytes_)
                reader = values["sessionReadApi"]
                reader["sessionShareTranscript"] = {
                    "enabled": True, "verifiedWorkspaces": "org_ci/render-workspace"}
                reader.setdefault("resources", {}).setdefault("limits", {})["memory"] = "1536Mi"
                reader["extraEnv"].append({"name": "INGEST_LEDGER", "value": "sql"})
                docs = self.render("sessions-pipeline", values)
                share_guard = next(d for d in docs if d.get("kind") == "ConfigMap" and
                                   d["metadata"]["name"] == "test-share-read")
                self.assertIs(share_guard["immutable"], True)
                read_api = next(d for d in self.deployments(docs) if
                                d["metadata"]["labels"].get("app.kubernetes.io/component") == "read-api")
                env = self.env(read_api["spec"]["template"]["spec"]["containers"][0])
                self.assertEqual(env["INGEST_LEDGER"]["value"], "sql")
                self.assertEqual(env["PIPELINE_KEY_PREFIX"]["value"], values["ingestEdge"]["keyRoot"])

    def test_owner_erase_is_default_off_and_requires_the_api(self):
        values = self.pipeline_values()
        self.enable_pipeline(values)
        docs = self.render("sessions-pipeline", values)
        for deploy in self.deployments(docs):
            for container in deploy["spec"]["template"]["spec"].get("containers", []):
                self.assertNotIn("SESSION_ERASE_OWNER_API_ENABLED", self.env(container))

        values["operatorSessionErase"]["api"]["ownerEnabled"] = True
        docs = self.render("sessions-pipeline", values)
        owners = {}
        for deploy in self.deployments(docs):
            component = deploy["metadata"].get("labels", {}).get("app.kubernetes.io/component")
            env = self.env(deploy["spec"]["template"]["spec"]["containers"][0])
            if "SESSION_ERASE_OWNER_API_ENABLED" in env:
                owners[component] = env["SESSION_ERASE_OWNER_API_ENABLED"]["value"]
        self.assertEqual(owners, {"ingest-edge": "1"})

        off = self.pipeline_values()
        self.enable_pipeline(off, api=False)
        off["operatorSessionErase"]["api"]["ownerEnabled"] = True
        self.render("sessions-pipeline", off, fail="ownerEnabled=true requires operatorSessionErase.api.enabled=true")

        bad = self.pipeline_values()
        self.enable_pipeline(bad)
        bad["operatorSessionErase"]["api"]["ownerEnabled"] = "yes"
        self.render("sessions-pipeline", bad, fail="ownerEnabled must be a boolean")

    def opensearch_values(self):
        values = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/search-indexer-values.yaml").read_text())
        search = values["searchIndexer"]
        search["locker"]["endpoint"] = "https://s3.us-west-2.amazonaws.com"
        ingest = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml").read_text())["ingestEdge"]
        ingest["locker"].update(provider="s3", bucket=search["locker"]["bucket"], region=search["locker"]["region"], endpoint=search["locker"].get("endpoint", ""))
        ingest["postgres"]["poolMax"] = 2
        values["ingestEdge"] = ingest
        reader = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/read-api-values.yaml").read_text())["sessionReadApi"]
        reader["origin"] = ingest["origin"]
        reader["completeSince"] = search["completeSince"]
        reader["search"] = {"backend": "opensearch", "backendId": search["search"]["backendId"], "opensearch": copy.deepcopy(search["search"]["opensearch"])}
        reader["search"]["opensearch"].setdefault("indexPrefix", "relayhistory")
        reader["extraEnv"] = [{"name": k, "value": v} for k, v in {
            "LOCKER_BUCKET": ingest["locker"]["bucket"], "LOCKER_REGION": ingest["locker"]["region"],
            "LOCKER_ENDPOINT": ingest["locker"]["endpoint"],
            "PIPELINE_KEY_PREFIX": "96bulls", "PIPELINE_ORG_FROM_PREFIX": "true",
        }.items()]
        values["sessionReadApi"] = reader
        self.enable_pipeline(values)
        values["operatorSessionErase"]["bytes"]["postgresSearch"]["existingSecret"] = ""
        values["operatorSessionErase"]["bytes"]["opensearch"]["existingSecret"] = "erase-opensearch"
        return values, search

    def ingest_env(self, docs):
        ingest_doc = next(d for d in self.deployments(docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == "ingest-edge")
        return self.env(ingest_doc["spec"]["template"]["spec"]["containers"][0])

    def test_full_opensearch_contract_uses_dedicated_basic_auth(self):
        values, search = self.opensearch_values()
        docs = self.render("sessions-pipeline", values)
        ingest_doc = next(d for d in self.deployments(docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == "ingest-edge")
        env = self.env(ingest_doc["spec"]["template"]["spec"]["containers"][0])
        self.assertEqual(env["SESSION_ERASE_OPENSEARCH_USERNAME"]["valueFrom"]["secretKeyRef"], {"name": "erase-opensearch", "key": "username"})
        self.assertEqual(env["SESSION_ERASE_OPENSEARCH_PASSWORD"]["valueFrom"]["secretKeyRef"], {"name": "erase-opensearch", "key": "password"})
        self.assertEqual(env["SEARCH_INDEX_OPENSEARCH_URL"]["value"], search["search"]["opensearch"]["url"])

        parallel = copy.deepcopy(values)
        parallel["searchIndexer"]["v2"] = {"enabled": True}
        parallel["searchIndexer"]["search"]["opensearch"]["eraseBothVersions"] = True
        self.render("sessions-pipeline", parallel, fail="must select v2 or eraseBothVersions=true")
        parallel["operatorSessionErase"]["bytes"]["opensearch"]["eraseBothVersions"] = True
        dual_docs = self.render("sessions-pipeline", parallel)
        dual_ingest = next(d for d in self.deployments(dual_docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == "ingest-edge")
        self.assertEqual(self.env(dual_ingest["spec"]["template"]["spec"]["containers"][0])["SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS"]["value"], "true")
        v2_eraser = copy.deepcopy(parallel)
        v2_eraser["operatorSessionErase"]["bytes"]["opensearch"].update(indexVersion=2, eraseBothVersions=False)
        v2_eraser_docs = self.render("sessions-pipeline", v2_eraser)
        v2_eraser_ingest = next(d for d in self.deployments(v2_eraser_docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == "ingest-edge")
        v2_eraser_env = self.env(v2_eraser_ingest["spec"]["template"]["spec"]["containers"][0])
        self.assertEqual(v2_eraser_env["SEARCH_INDEX_OPENSEARCH_INDEX_VERSION"]["value"], "2")
        self.assertNotIn("SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS", v2_eraser_env)
        parallel["sessionReadApi"]["search"]["opensearch"]["indexVersion"] = 2
        self.render("sessions-pipeline", parallel)
        retired = copy.deepcopy(parallel)
        retired["searchIndexer"]["enabled"] = False
        retired["operatorSessionErase"]["bytes"]["opensearch"].update(indexVersion=2, eraseBothVersions=False)
        retired_docs = self.render("sessions-pipeline", retired)
        retired_names = {d["metadata"]["name"] for d in self.deployments(retired_docs)}
        self.assertNotIn("test-search-indexer", retired_names)
        self.assertIn("test-search-indexer-v2", retired_names)
        retired_ingest = next(d for d in self.deployments(retired_docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == "ingest-edge")
        retired_env = self.env(retired_ingest["spec"]["template"]["spec"]["containers"][0])
        self.assertEqual(retired_env["SEARCH_INDEX_OPENSEARCH_INDEX_VERSION"]["value"], "2")
        self.assertNotIn("SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS", retired_env)

        primary_v2 = copy.deepcopy(values)
        primary_v2["searchIndexer"]["search"]["opensearch"]["indexVersion"] = 2
        self.render("sessions-pipeline", primary_v2, fail="must select v2 or eraseBothVersions=true")

        mismatch = copy.deepcopy(values)
        mismatch["ingestEdge"]["locker"]["provider"] = "gcs"
        self.render("sessions-pipeline", mismatch, fail="Locker providers to match")

        mismatch = copy.deepcopy(values)
        mismatch["ingestEdge"]["locker"]["endpoint"] = ""
        mismatch["searchIndexer"]["locker"]["endpoint"] = ""
        self.render("sessions-pipeline", mismatch, fail="LOCKER_ENDPOINT empty or absent")

    ROLE = "arn:aws:iam::123456789012:role/session-eraser"

    def role_values(self):
        """EKS Pod Identity + IAM-only OpenSearch: the eraser role signs S3 and OpenSearch, no static Secret."""
        values, search = self.opensearch_values()
        for locker in (values["ingestEdge"]["locker"], values["searchIndexer"]["locker"]):
            locker["endpoint"] = ""
        values["ingestEdge"]["locker"].update(credentials={"mode": "podIdentity"}, existingSecret="")
        values["ingestEdge"]["serviceAccountName"] = "sessions-ingest"
        values["sessionReadApi"]["extraEnv"] = [e for e in values["sessionReadApi"]["extraEnv"] if e["name"] != "LOCKER_ENDPOINT"]
        bytes_ = values["operatorSessionErase"]["bytes"]
        bytes_["aws"] = {"roleArn": self.ROLE}
        bytes_["s3Credentials"].update(mode="role", existingSecret="")
        bytes_["opensearch"].update(auth="sigv4", existingSecret="")
        return values, search

    def test_eraser_role_renders_no_static_secret(self):
        values, search = self.role_values()
        env = self.ingest_env(self.render("sessions-pipeline", values))
        self.assertEqual(env["SESSION_ERASE_AWS_ROLE_ARN"]["value"], self.ROLE)
        self.assertEqual(env["SESSION_ERASE_S3_AUTH"]["value"], "role")
        self.assertEqual(env["SESSION_ERASE_OPENSEARCH_AUTH"]["value"], "sigv4")
        self.assertEqual(env["SEARCH_INDEX_OPENSEARCH_AWS_REGION"]["value"], search["search"]["opensearch"]["region"])
        for name in ("SESSION_ERASE_S3_ACCESS_KEY_ID", "SESSION_ERASE_S3_SECRET_ACCESS_KEY", "SESSION_ERASE_OPENSEARCH_USERNAME", "SESSION_ERASE_OPENSEARCH_PASSWORD"):
            self.assertNotIn(name, env)
        self.assertFalse(any("secretKeyRef" in item.get("valueFrom", {}) for name, item in env.items()
                             if name.startswith("SESSION_ERASE_") and not name.startswith("SESSION_ERASE_API_SECRET")))
        # Either mode alone: the other store keeps its static identity.
        s3_only = copy.deepcopy(values)
        s3_only["operatorSessionErase"]["bytes"]["opensearch"].update(auth="basic", existingSecret="erase-opensearch")
        env = self.ingest_env(self.render("sessions-pipeline", s3_only))
        self.assertEqual(env["SESSION_ERASE_S3_AUTH"]["value"], "role")
        self.assertNotIn("SESSION_ERASE_OPENSEARCH_AUTH", env)
        self.assertEqual(env["SESSION_ERASE_OPENSEARCH_USERNAME"]["valueFrom"]["secretKeyRef"]["name"], "erase-opensearch")
        os_only = copy.deepcopy(values)
        os_only["operatorSessionErase"]["bytes"]["s3Credentials"].update(mode="secret", existingSecret="erase-s3")
        env = self.ingest_env(self.render("sessions-pipeline", os_only))
        self.assertNotIn("SESSION_ERASE_S3_AUTH", env)
        self.assertEqual(env["SESSION_ERASE_S3_ACCESS_KEY_ID"]["valueFrom"]["secretKeyRef"]["name"], "erase-s3")
        self.assertEqual(env["SESSION_ERASE_OPENSEARCH_AUTH"]["value"], "sigv4")
        # The default (secret / basic) render carries none of the role settings.
        values, _ = self.opensearch_values()
        env = self.ingest_env(self.render("sessions-pipeline", values))
        for name in ("SESSION_ERASE_AWS_ROLE_ARN", "SESSION_ERASE_S3_AUTH", "SESSION_ERASE_OPENSEARCH_AUTH"):
            self.assertNotIn(name, env)

    def test_eraser_role_fail_closed(self):
        bytes_ = lambda v: v["operatorSessionErase"]["bytes"]
        cases = [
            (lambda v: bytes_(v)["s3Credentials"].update(existingSecret="erase-s3"), "mode=role uses no static key"),
            (lambda v: bytes_(v)["opensearch"].update(existingSecret="erase-opensearch"), "auth=sigv4 uses no basic-auth user"),
            (lambda v: bytes_(v)["aws"].update(roleArn=""), "aws.roleArn must be the dedicated eraser IAM role ARN"),
            (lambda v: bytes_(v)["aws"].update(roleArn="arn:aws:iam::123456789012:user/eraser"), "aws.roleArn must be the dedicated eraser IAM role ARN"),
            (lambda v: v["ingestEdge"]["locker"].update(credentials={"mode": "secret"}, existingSecret="ingest-store"), "credentials.mode=podIdentity"),
            (lambda v: bytes_(v)["s3Credentials"].update(mode="ambient"), "mode must be secret or role"),
            (lambda v: bytes_(v)["opensearch"].update(auth="iam"), "auth must be basic or sigv4"),
            (lambda v: ([c.setdefault("locker", {}).update(endpoint="https://objects.example.test")
                         for c in (v["ingestEdge"], v["searchIndexer"])],
                        v["sessionReadApi"]["extraEnv"].append({"name": "LOCKER_ENDPOINT", "value": "https://objects.example.test"})),
             "mode=role requires AWS S3"),
            (lambda v: (bytes_(v)["s3Credentials"].update(mode="secret", existingSecret="erase-s3"),
                        bytes_(v)["opensearch"].update(auth="basic", existingSecret="erase-opensearch")), "neither s3Credentials.mode=role nor opensearch.auth=sigv4 uses it"),
        ]
        for mutate, message in cases:
            with self.subTest(message=message):
                values, _ = self.role_values()
                mutate(values)
                self.render("sessions-pipeline", values, fail=message)
        # sigv4 on the PostgreSQL backend, and the S3 role against a custom endpoint, are refused.
        values = self.pipeline_values()
        self.enable_pipeline(values)
        values["operatorSessionErase"]["bytes"]["opensearch"]["auth"] = "sigv4"
        values["operatorSessionErase"]["bytes"]["aws"] = {"roleArn": self.ROLE}
        self.render("sessions-pipeline", values, fail="requires the opensearch search backend")

    def test_fail_closed_guards(self):
        cases = [
            (lambda v: v["global"]["operatorSessionErase"].update(fenceEnforced=False), "requires global.operatorSessionErase.fenceEnforced=true"),
            (lambda v: v["operatorSessionErase"]["api"].update(enabled="true"), "api.enabled must be a boolean"),
            (lambda v: v["ingestEdge"].update(enabled=False), "requires ingestEdge.enabled=true"),
            (lambda v: v["ingestEdge"]["admission"].update(mode="async"), "admission.mode=sync"),
            (lambda v: v["ingestEdge"]["uploadDirect"].update(mode="on"), "uploadDirect.mode=off"),
            (lambda v: v["sessionReadApi"].update(enabled=False), "sessionReadApi.enabled=true"),
            (lambda v: v["sessionReadApi"]["search"].setdefault("clickhouse", {}).update(enabled=True, existingSecret="clickhouse-reader", key="RELAYHISTORY_READ_API_SECRET"), "clickhouse.enabled=false"),
            (lambda v: v["alleyoop"]["ingest"].update(replicas=1), "legacy ingest Deployment scaled to zero"),
            (lambda v: v["worker"]["components"]["referee"].update(enabled=True, replicas=1), "legacy worker Deployment scaled to zero"),
            (lambda v: v["worker"].setdefault("sessionAnalysis", {}).update(enabled=True, bucket="b", bucketRegion="us-east-1", keyPrefix="96bulls", modelKeySecret={"name": "m", "key": "k"}, databaseSecret={"name": "d", "key": "k"}), "worker.sessionAnalysis.enabled=false"),
            (lambda v: v["nativeConsumer"].update(enabled=False), "exactly one enabled consumer"),
            (lambda v: v["nativeConsumer"].setdefault("bootstrap", {}).update(enabled=True, phase="prepare"), "runtime Deployment"),
            (lambda v: v["sessionReadApi"]["search"].update(backendId="different"), "same search backendId"),
            (lambda v: v["ingestEdge"].update(keyRoot="different"), "key roots to match"),
            (lambda v: v["ingestEdge"]["locker"].update(bucket="different"), "Locker bucket/endpoint/region to match"),
            (lambda v: v["ingestEdge"]["locker"].update(provider="gcs"), "Locker providers to match"),
            (lambda v: v["sessionReadApi"]["extraEnv"].append({"name": "LOCKER_PROVIDER", "value": "gcs"}), "ingest, consumer and read API Locker providers to match"),
            (lambda v: v["ingestEdge"]["postgres"].update(poolMax=1), "poolMax at least 2"),
            (lambda v: v["operatorSessionErase"]["api"].update(existingSecret=""), "api.existingSecret is required"),
            (lambda v: v["operatorSessionErase"]["api"].update(existingSecret="ingest-runtime"), "dedicated Secret"),
            (lambda v: v["operatorSessionErase"]["api"].update(previousSecretKey="current"), "previousSecretKey must differ"),
            (lambda v: v["operatorSessionErase"]["bytes"]["s3Credentials"].update(existingSecret="consumer-store"), "dedicated eraser Secret"),
            (lambda v: (v["nativeConsumer"]["locker"].update(existingSecret="native-writer"), v["operatorSessionErase"]["bytes"]["s3Credentials"].update(existingSecret="native-writer")), "never ingest or consumer writer credentials"),
            (lambda v: v["operatorSessionErase"]["bytes"]["s3Credentials"].update(accessKeyIdKey="secret"), "distinct access and secret keys"),
            (lambda v: v["operatorSessionErase"]["bytes"]["s3Credentials"].update(existingSecret="erase-api"), "API and S3 eraser credentials"),
            (lambda v: v["operatorSessionErase"]["bytes"]["postgresSearch"].update(existingSecret="erase-s3"), "Postgres search and S3 eraser credentials"),
            (lambda v: v["operatorSessionErase"]["bytes"]["opensearch"].update(existingSecret="stale-opensearch"), "opensearch must stay empty"),
            (lambda v: v["operatorSessionErase"]["bytes"]["opensearch"].update(eraseBothVersions=False), "v2 values require backend=opensearch"),
            (lambda v: v["operatorSessionErase"]["bytes"]["opensearch"].update(eraseBothVersions=True), "v2 values require backend=opensearch"),
            (lambda v: v["operatorSessionErase"]["bytes"]["opensearch"].update(eraseBothVersions="true"), "eraseBothVersions must be a boolean"),
            (lambda v: v["sessionReadApi"].update(extraEnv=[]), "literal sessionReadApi.extraEnv"),
        ]
        for mutate, message in cases:
            with self.subTest(message=message):
                values = self.pipeline_values()
                self.enable_pipeline(values)
                mutate(values)
                self.render("sessions-pipeline", values, fail=message)

    FENCE_DIGEST = "sha256:" + "e" * 64
    FENCE_REPOSITORY = "example.invalid/fence-capable-services"
    FENCE_IMAGE = f"{FENCE_REPOSITORY}@{FENCE_DIGEST}"

    def fenced_worker_values(self):
        """Erase on (search indexer composition), with fence-aware bob-costas and referee on an allowlisted worker image."""
        values, _ = self.opensearch_values()
        values["worker"]["image"] = {"repository": self.FENCE_REPOSITORY, "tag": "", "digest": self.FENCE_DIGEST}
        # Design A: the ingest edge and the fenced workers run the same services image.
        values["ingestEdge"]["image"].update(repository=self.FENCE_REPOSITORY, digest=self.FENCE_DIGEST)
        values["global"]["operatorSessionErase"].update(
            fenceCapableWorkerDigests=[self.FENCE_IMAGE], workerTransition={"enabled": True},
            unverifiedOutcome={"enabled": True}, compatibleReceiptReaders=True)
        for name in ("bob-costas", "referee"):
            values["worker"]["components"][name].update(enabled=True, replicas=1, eraseFence={"enforced": True})
        return values

    def test_fenced_bob_costas_and_referee_render_alongside_erase(self):
        docs = self.render("sessions-pipeline", self.fenced_worker_values())
        workers = {d["metadata"]["labels"].get("app.kubernetes.io/component"): d for d in self.deployments(docs)}
        for component in ("session-summary-worker", "session-status-worker"):
            container = workers[component]["spec"]["template"]["spec"]["containers"][0]
            self.assertEqual(self.env(container)["SESSION_ERASE_FENCE_ENFORCED"]["value"], "1")
            self.assertEqual(container["image"], self.FENCE_IMAGE)
            self.assertEqual(container["readinessProbe"]["httpGet"], {"path": "/readyz", "port": "health"})
            self.assertEqual(next(p for p in container["ports"] if p["name"] == "health")["containerPort"], 8081)
        # The indexer stays scaled to zero and unfenced.
        indexer = workers["session-metadata-indexer"]
        self.assertEqual(indexer["spec"]["replicas"], 0)
        self.assertNotIn("SESSION_ERASE_FENCE_ENFORCED", self.env(indexer["spec"]["template"]["spec"]["containers"][0]))

    def test_allowlist_binds_the_rendered_repository_and_digest(self):
        # A relative repository is matched with the registry prefix the worker renders.
        values = self.fenced_worker_values()
        values["worker"]["image"]["repository"] = "agentworkforce/96bulls-services"
        values["ingestEdge"]["image"]["repository"] = "ghcr.io/agentworkforce/96bulls-services"
        values["global"]["operatorSessionErase"]["fenceCapableWorkerDigests"] = [f"ghcr.io/agentworkforce/96bulls-services@{self.FENCE_DIGEST}"]
        docs = self.render("sessions-pipeline", values)
        summary = next(d for d in self.deployments(docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == "session-summary-worker")
        self.assertEqual(summary["spec"]["template"]["spec"]["containers"][0]["image"], f"ghcr.io/agentworkforce/96bulls-services@{self.FENCE_DIGEST}")
        # The bare repository (no registry) does not match what renders.
        values["global"]["operatorSessionErase"]["fenceCapableWorkerDigests"] = [f"agentworkforce/96bulls-services@{self.FENCE_DIGEST}"]
        self.render("sessions-pipeline", values, fail=f"requires the rendered worker image ghcr.io/agentworkforce/96bulls-services@{self.FENCE_DIGEST} (repository and digest) in global.operatorSessionErase.fenceCapableWorkerDigests")
        # A global.imageRegistry override changes the rendered repository and so the match.
        values["global"]["operatorSessionErase"]["fenceCapableWorkerDigests"] = [f"ghcr.io/agentworkforce/96bulls-services@{self.FENCE_DIGEST}"]
        values["global"]["imageRegistry"] = "mirror.example.invalid"
        self.render("sessions-pipeline", values, fail=f"requires the rendered worker image mirror.example.invalid/agentworkforce/96bulls-services@{self.FENCE_DIGEST}")

    def test_fenced_worker_guards(self):
        components = lambda v: v["worker"]["components"]
        cases = [
            # Default: an active bob-costas without the opt-in still blocks the erase.
            (lambda v: components(v)["bob-costas"].pop("eraseFence"), "worker.components.bob-costas is active without worker.components.bob-costas.eraseFence.enforced=true"),
            (lambda v: components(v)["referee"]["eraseFence"].update(enforced=False), "worker.components.referee is active without worker.components.referee.eraseFence.enforced=true"),
            # Enforced but not digest-pinned.
            (lambda v: v["worker"]["image"].update(digest="", tag="1.2.3"), "requires worker.image.digest (the image pinned by @sha256:)"),
            # Pinned but not allowlisted (the default allowlist is empty).
            (lambda v: v["global"]["operatorSessionErase"].pop("fenceCapableWorkerDigests"), f"requires the rendered worker image {self.FENCE_IMAGE} (repository and digest) in global.operatorSessionErase.fenceCapableWorkerDigests"),
            # The same digest on another repository is refused, either way round.
            (lambda v: v["global"]["operatorSessionErase"].update(fenceCapableWorkerDigests=[f"example.invalid/other-services@{self.FENCE_DIGEST}"]), f"rendered worker image {self.FENCE_IMAGE} (repository and digest)"),
            (lambda v: v["worker"]["image"].update(repository="example.invalid/other-services"), f"rendered worker image example.invalid/other-services@{self.FENCE_DIGEST} (repository and digest)"),
            # The same repository with another digest is refused.
            (lambda v: v["global"]["operatorSessionErase"].update(fenceCapableWorkerDigests=[f"{self.FENCE_REPOSITORY}@sha256:" + "0" * 64]), "in global.operatorSessionErase.fenceCapableWorkerDigests"),
            # Entry shape: a bare digest, uppercase hex or a tag are not image references.
            (lambda v: v["global"]["operatorSessionErase"].update(fenceCapableWorkerDigests=[self.FENCE_DIGEST]), "entries must be <repository>@sha256:<64 lowercase hex>"),
            (lambda v: v["global"]["operatorSessionErase"].update(fenceCapableWorkerDigests=[f"{self.FENCE_REPOSITORY}@sha256:ABC"]), "entries must be <repository>@sha256:<64 lowercase hex>"),
            (lambda v: v["global"]["operatorSessionErase"].update(fenceCapableWorkerDigests=[f"{self.FENCE_REPOSITORY}:1.2.3"]), "entries must be <repository>@sha256:<64 lowercase hex>"),
            (lambda v: v["global"]["operatorSessionErase"].update(fenceCapableWorkerDigests=self.FENCE_IMAGE), "fenceCapableWorkerDigests must be a list"),
            # hoopdb-indexer stays at zero, without or with the opt-in.
            (lambda v: components(v)["hoopdb-indexer"].update(enabled=True, replicas=1), "worker.components.hoopdb-indexer is active (only bob-costas and referee"),
            (lambda v: components(v)["hoopdb-indexer"].update(enabled=True, replicas=1, eraseFence={"enforced": True}), "components.hoopdb-indexer.eraseFence.enforced is supported only on bob-costas and referee"),
            # The opt-in on any other component fails, even scaled to zero.
            (lambda v: components(v)["session-brief"].update(eraseFence={"enforced": True}), "components.session-brief.eraseFence.enforced is supported only on bob-costas and referee"),
            (lambda v: components(v)["coordination-advisor"].update(enabled=True, replicas=1), "worker.components.coordination-advisor is active (only bob-costas and referee"),
            (lambda v: components(v)["referee"]["eraseFence"].update(enforced="true"), "eraseFence.enforced must be a boolean"),
            (lambda v: components(v)["referee"]["env"].append({"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"}), "must not set SESSION_ERASE_FENCE_ENFORCED"),
            (lambda v: v["worker"].update(workerHealth={"enabled": False}), "requires workerHealth.enabled=true"),
            (lambda v: v["worker"].update(workerHealth={"readinessProbe": {"httpGet": {"path": "/healthz", "port": "health"}}}), "readinessProbe httpGet /readyz on the health port"),
            # Bob Costas only extractive on an S3 Locker.
            (lambda v: components(v)["bob-costas"].update(env=[{"name": "BOB_COSTAS_MODEL", "value": "gpt-5-mini"}]), "BOB_COSTAS_MODEL in worker.extraEnv and worker.components.bob-costas.env must be unset, empty, \"off\" or \"extractive\""),
            (lambda v: components(v)["bob-costas"].update(env=[{"name": "BOB_COSTAS_MODEL", "value": "extractive-v2"}]), "must be unset, empty, \"off\" or \"extractive\""),
            (lambda v: components(v)["bob-costas"].update(env=[{"name": "BOB_COSTAS_MODEL", "value": "on"}]), "must be unset, empty, \"off\" or \"extractive\""),
            (lambda v: v["worker"].setdefault("extraEnv", []).append({"name": "BOB_COSTAS_MODEL", "value": "gpt-5-mini"}), "must be unset, empty, \"off\" or \"extractive\""),
            (lambda v: components(v)["bob-costas"].update(env=[{"name": "BOB_COSTAS_MODEL", "valueFrom": {"configMapKeyRef": {"name": "m", "key": "k"}}}]), "(a literal value, not valueFrom)"),
            (lambda v: components(v)["bob-costas"].update(env=[{"name": "BOB_COSTAS_MODEL", "value": "off", "valueFrom": {"configMapKeyRef": {"name": "m", "key": "k"}}}]), "(a literal value, not valueFrom)"),
            (lambda v: (v["worker"].setdefault("locker", {}).update(provider="gcs", credentials={"mode": "podIdentity"}, endpoint=""),
                        v["worker"].update(lockerInit={"enabled": False}, extraEnv=[{"name": n, "value": "x"} for n in (
                            "CLOUD_SQL_CONNECTION_NAME", "REDIS_HOST", "REDIS_PORT", "REDIS_AUTH_ENABLED", "REDIS_TRANSIT_ENCRYPTION",
                            "REDIS_TLS_CA_PEM", "PUBSUB_TOPIC", "PUBSUB_SUBSCRIPTION")])), "requires worker.locker.provider=s3, not gcs"),
        ]
        for mutate, message in cases:
            with self.subTest(message=message):
                values = self.fenced_worker_values()
                components(values)["referee"].setdefault("env", [])
                mutate(values)
                self.render("sessions-pipeline", values, fail=message)

    BRIEF_DIGEST = "sha256:" + "b" * 64
    BRIEF_IMAGE = f"{FENCE_REPOSITORY}@{BRIEF_DIGEST}"

    def brief_component(self, docs, name="session-brief"):
        return next(d for d in self.deployments(docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == name)

    def fenced_brief_values(self, *, native_consumer=False):
        """Erase on with the fenced native session-brief as the only active legacy worker."""
        if native_consumer:
            values = self.pipeline_values()
            self.enable_pipeline(values)
            # The native consumer holds every active legacy worker to its own image.
            for component in ("nativeConsumer", "sessionReadApi"):
                values[component]["image"].update(repository=self.FENCE_REPOSITORY, digest=self.BRIEF_DIGEST)
            values["nativeConsumer"]["legacyRuntimesQualified"] = True
        else:
            values, _ = self.opensearch_values()
        values["ingestEdge"]["image"].update(repository=self.FENCE_REPOSITORY, digest=self.BRIEF_DIGEST)
        values["global"]["operatorSessionErase"].update(
            fenceCapableBriefDigests=[self.BRIEF_IMAGE], workerTransition={"enabled": True},
            unverifiedOutcome={"enabled": True}, compatibleReceiptReaders=True)
        worker = values["worker"]
        worker["image"] = {"repository": self.FENCE_REPOSITORY, "tag": "", "digest": self.BRIEF_DIGEST}
        worker.setdefault("locker", {}).update({k: values["ingestEdge"]["locker"].get(k, "") for k in ("bucket", "endpoint", "region")})
        worker["postgresCa"] = {"enabled": True, "configMap": "rds-ca", "key": "ca.crt", "sha256": "c" * 64}
        if native_consumer:
            ca = values["nativeConsumer"]["postgres"]
            worker["postgresCa"].update(configMap=ca["caConfigMap"], sha256=ca["caSha256"])
        worker["components"]["session-brief"].update(enabled=True, replicas=1, eraseFence={"enforced": True})
        worker["nativeBrief"] = {
            "enabled": True, "image": {"repository": self.FENCE_REPOSITORY, "digest": self.BRIEF_DIGEST},
            "workspaceIds": ["workspace-a", "workspace-b"], "keyPrefix": "96bulls",
            "openaiSecret": {"name": "customer-openai", "key": "OPENAI_API_KEY"},
        }
        return values

    def test_fenced_session_brief_renders_alongside_erase(self):
        for native in (False, True):
            with self.subTest(native_consumer=native):
                docs = self.render("sessions-pipeline", self.fenced_brief_values(native_consumer=native))
                spec = self.brief_component(docs)["spec"]
                self.assertEqual((spec["replicas"], spec["strategy"]), (1, {"type": "Recreate"}))
                container = spec["template"]["spec"]["containers"][0]
                env = self.env(container)
                self.assertEqual(len(env), len(container["env"]), "duplicate env names")
                self.assertEqual(container["image"], self.BRIEF_IMAGE)
                expected = {
                    "SERVICE": "session-brief", "SESSION_ERASE_FENCE_ENFORCED": "1",
                    "SESSION_BRIEF_ENABLED": "true", "SESSION_BRIEF_CANONICAL_INPUT": "true",
                    "SESSION_BRIEF_SWEEP_SECONDS": "60", "SESSION_BRIEF_WORKSPACE_IDS": "workspace-a,workspace-b",
                    "PIPELINE_ORG_FROM_PREFIX": "true", "PIPELINE_KEY_PREFIX": "96bulls",
                }
                self.assertEqual({name: env[name].get("value") for name in expected}, expected)
                ingest = self.ingest_env(docs)
                for name in ("LOCKER_BUCKET", "LOCKER_REGION"):
                    self.assertEqual(env[name]["value"], ingest[name]["value"])
                self.assertEqual(env["OPENAI_API_KEY"], {"name": "OPENAI_API_KEY", "valueFrom": {
                    "secretKeyRef": {"name": "customer-openai", "key": "OPENAI_API_KEY"}}})
                self.assertNotIn("SESSION_BRIEF_MAX_DELAY_SECONDS", env)  # push off
                self.assertEqual(container["readinessProbe"]["httpGet"], {"path": "/readyz", "port": "health"})
                self.assertEqual(env["WORKER_HEALTH_PORT"]["value"], "8081")
                self.assertEqual(ingest["SESSION_ERASE_WORKER_TRANSITION"]["value"], "1")
                # The erase stays fully on, and nothing but the brief worker is a brief producer.
                self.assertEqual(ingest["SESSION_ERASE_BYTES_ENABLED"]["value"], "1")
                self.assertEqual(ingest["SESSION_ERASE_API_ENABLED"]["value"], "1")
                fenced = set()
                for deploy in self.deployments(docs):
                    component = deploy["metadata"]["labels"].get("app.kubernetes.io/component")
                    other = self.env(deploy["spec"]["template"]["spec"]["containers"][0])
                    if "SESSION_ERASE_FENCE_ENFORCED" in other:
                        fenced.add(component)
                    if component != "session-brief":
                        self.assertFalse([n for n in other if n.startswith("SESSION_BRIEF_")], component)
                        self.assertNotIn("OPENAI_API_KEY", other)
                self.assertEqual(len(fenced), 4, fenced)  # reader, one consumer, ingest, brief
                indexer = [d for d in self.deployments(docs) if d["metadata"]["labels"].get("app.kubernetes.io/component") == "session-metadata-indexer"]
                self.assertTrue(all(d["spec"]["replicas"] == 0 for d in indexer))
                for job in (d for d in docs if d.get("kind") == "Job"):
                    self.assertNotIn("SESSION_ERASE_FENCE_ENFORCED", yaml.safe_dump(job))
                    self.assertNotIn("customer-openai", yaml.safe_dump(job))

    def test_fenced_session_brief_runs_with_the_other_fenced_workers(self):
        values = self.fenced_brief_values()
        for name in ("bob-costas", "referee"):
            values["worker"]["components"][name].update(enabled=True, replicas=1, eraseFence={"enforced": True})
        # Each list admits only its own workers.
        self.render("sessions-pipeline", values, fail="in global.operatorSessionErase.fenceCapableWorkerDigests")
        values["global"]["operatorSessionErase"]["fenceCapableWorkerDigests"] = [self.BRIEF_IMAGE]
        docs = self.render("sessions-pipeline", values)
        for name in ("session-brief", "session-summary-worker", "session-status-worker"):
            container = self.brief_component(docs, name)["spec"]["template"]["spec"]["containers"][0]
            self.assertEqual(self.env(container)["SESSION_ERASE_FENCE_ENFORCED"]["value"], "1")
            self.assertEqual(container["image"], self.BRIEF_IMAGE)

    def test_fenced_session_brief_guards(self):
        erase = lambda v: v["global"]["operatorSessionErase"]
        brief = lambda v: v["worker"]["components"]["session-brief"]
        native = lambda v: v["worker"]["nativeBrief"]
        env = lambda *entries: (lambda v: brief(v).update(env=list(entries)))
        other = "sha256:" + "d" * 64
        cases = [
            # Without the opt-in the refusal stands, also with the image listed.
            (lambda v: brief(v).pop("eraseFence"), "worker.components.session-brief is active without worker.components.session-brief.eraseFence.enforced=true"),
            (lambda v: brief(v)["eraseFence"].update(enforced=False), "worker.components.session-brief is active without"),
            (lambda v: brief(v)["eraseFence"].update(enforced="true"), "eraseFence.enforced must be a boolean"),
            # The image must be declared for briefs; the bob-costas/referee list does not count.
            (lambda v: erase(v).pop("fenceCapableBriefDigests"), f"requires the rendered brief image {self.BRIEF_IMAGE} (repository and digest) in global.operatorSessionErase.fenceCapableBriefDigests"),
            (lambda v: erase(v).update(fenceCapableWorkerDigests=erase(v).pop("fenceCapableBriefDigests")), "fenceCapableWorkerDigests does not cover session-brief"),
            (lambda v: erase(v).update(fenceCapableBriefDigests=[f"{self.FENCE_REPOSITORY}@{other}"]), "in global.operatorSessionErase.fenceCapableBriefDigests"),
            (lambda v: erase(v).update(fenceCapableBriefDigests=self.BRIEF_IMAGE), "fenceCapableBriefDigests must be a list"),
            (lambda v: erase(v).update(fenceCapableBriefDigests=[self.BRIEF_DIGEST]), "fenceCapableBriefDigests entries must be <repository>@sha256:<64 lowercase hex>"),
            (lambda v: native(v)["image"].update(digest=""), "requires an explicit immutable nativeBrief.image.digest"),
            # One services image for the eraser and the brief worker.
            (lambda v: v["ingestEdge"]["image"].update(digest=other), f"same services image: the worker renders {self.BRIEF_IMAGE} but ingestEdge.image is {self.FENCE_REPOSITORY}@{other}"),
            (lambda v: erase(v).update(workerTransition={"enabled": False}), "worker.components.session-brief requires global.operatorSessionErase.workerTransition.enabled=true"),
            (lambda v: erase(v).update(unverifiedOutcome={"enabled": False}), "worker.components.session-brief requires global.operatorSessionErase.unverifiedOutcome.enabled=true"),
            # Managed brief admission: canonical input, sweep, workspaces, model key.
            (lambda v: native(v).update(enabled=False), "on session-brief with nativeBrief.enabled=true"),
            (lambda v: native(v).update(sweepSeconds=0), "nativeBrief.sweepSeconds must be an integer 1..86400"),
            (lambda v: native(v).update(workspaceIds=[]), "nativeBrief.workspaceIds must be a bounded explicit nonempty list"),
            (lambda v: native(v)["openaiSecret"].update(name=""), "nativeBrief.openaiSecret must name an existing Secret and key"),
            (env({"name": "OPENAI_API_KEY", "value": "sk-inline"}), "nativeBrief manages OPENAI_API_KEY"),
            (env({"name": "SESSION_BRIEF_ENABLED", "value": "false"}), "nativeBrief manages SESSION_BRIEF_ENABLED"),
            (env({"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "0"}), "must not set SESSION_ERASE_FENCE_ENFORCED"),
            (env({"name": "LOCKER_PROVIDER", "value": "gcs"}), "requires LOCKER_PROVIDER in worker.extraEnv and worker.components.session-brief.env"),
            # Push and the first-summary lane.
            (lambda v: native(v).update(push={"enabled": True}), "requires nativeBrief.push.enabled=false"),
            (lambda v: native(v).update(firstSummary={"enabled": True}), "requires nativeBrief.firstSummary.enabled=false"),
            # Readiness.
            (lambda v: v["worker"].update(workerHealth={"enabled": False}), "components.session-brief.eraseFence.enforced requires workerHealth.enabled=true"),
            (lambda v: v["worker"].update(workerHealth={"readinessProbe": {"httpGet": {"path": "/healthz", "port": "health"}}}), "readinessProbe httpGet /readyz on the health port"),
            # The brief worker reads what the fenced ingest writes.
            (lambda v: native(v).update(keyPrefix="other-root"), "worker.nativeBrief.keyPrefix to match ingestEdge.keyRoot"),
            (lambda v: v["worker"]["locker"].update(bucket="other-bucket"), "worker.locker.bucket to match ingestEdge.locker.bucket"),
            (lambda v: v["worker"]["locker"].update(endpoint="https://other.example.invalid"), "worker.locker.endpoint to match ingestEdge.locker.endpoint"),
            (lambda v: v["worker"]["locker"].update(region="eu-west-1"), "worker.locker.region to match ingestEdge.locker.region"),
            # The general-role indexer stays off the fenced index path, beside a fenced brief worker too.
            (lambda v: v["worker"]["components"]["hoopdb-indexer"].update(enabled=True, replicas=1), "worker.components.hoopdb-indexer is active"),
            (lambda v: v["worker"]["components"]["hoopdb-indexer"].update(enabled=True, replicas=1, eraseFence={"enforced": True}), "components.hoopdb-indexer.eraseFence.enforced is supported only on"),
            # The consumer takes no brief settings.
            (lambda v: v["searchIndexer"].update(extraEnv=[{"name": "SESSION_BRIEF_ENABLED", "value": "true"}]), "searchIndexer.extraEnv SESSION_BRIEF_ENABLED is unsupported"),
        ]
        for mutate, message in cases:
            with self.subTest(message=message):
                values = self.fenced_brief_values()
                mutate(values)
                self.render("sessions-pipeline", values, fail=message)
        values = self.fenced_brief_values(native_consumer=True)
        values["nativeConsumer"]["extraEnv"] = [{"name": "SESSION_BRIEF_ENABLED", "value": "true"}]
        self.render("sessions-pipeline", values, fail="nativeConsumer does not accept extraEnv")

    def recipe_check(self, values, docs, pods=()):
        """08-session-erase.sh --check over the rendered Deployments, as a cluster would report them once ready."""
        kit = ROOT / "scripts/selfhost/recipes/eks-rds-okta"
        items, sets, running = [], [], []
        for d in copy.deepcopy(self.deployments(docs)):
            n = d["spec"].get("replicas", 1)
            d["metadata"].update(generation=1, uid="uid-" + d["metadata"]["name"], annotations={"deployment.kubernetes.io/revision": "1"})
            d["status"] = {"observedGeneration": 1, "replicas": n, "updatedReplicas": n, "readyReplicas": n, "availableReplicas": n}
            items.append(d)
            labels = d["spec"]["template"]["metadata"]["labels"]
            own = lambda kind, name: [{"kind": kind, "name": name, "uid": "uid-" + name, "controller": True}]
            sets.append({"metadata": {"name": d["metadata"]["name"] + "-rs", "uid": "uid-" + d["metadata"]["name"] + "-rs", "labels": labels,
                                      "annotations": {"deployment.kubernetes.io/revision": "1"}, "ownerReferences": own("Deployment", d["metadata"]["name"])}})
            running += [{"metadata": {"name": f"{d['metadata']['name']}-rs-{i}", "labels": labels, "ownerReferences": own("ReplicaSet", d["metadata"]["name"] + "-rs")},
                         "spec": d["spec"]["template"]["spec"], "status": {"phase": "Running"}} for i in range(n)]
        with tempfile.TemporaryDirectory() as folder:
            tmp = Path(folder)
            (tmp / "kit/vendor").mkdir(parents=True)
            (tmp / "bin").mkdir()
            for name in ("08-session-erase.sh", "lib.sh", "redact.py"):
                (tmp / "kit" / name).write_text((kit / name).read_text())
            (tmp / "kit/vendor/SHA256SUMS").write_text("")
            (tmp / "kit/env.sh").write_text(f"export KUBE_CONTEXT=stub NAMESPACE=ci RELEASE=test STATE_DIR={tmp}/state\n")
            (tmp / "deploy.json").write_text(json.dumps({"kind": "List", "items": items}))
            (tmp / "jobs.json").write_text('{"kind": "List", "items": []}')
            (tmp / "sets.json").write_text(json.dumps({"kind": "List", "items": sets}))
            (tmp / "pods.json").write_text(json.dumps({"kind": "List", "items": running + list(pods)}))
            (tmp / "values.json").write_text(json.dumps({"global": values["global"], "sessions-pipeline": values, "relay-control": {}}))
            (tmp / "history.json").write_text('[{"revision": 1, "status": "deployed", "chart": "agent-relay-0.0.0"}]')
            stubs = {
                "kubectl": f'case "$*" in *"get deploy"*json*) cat {tmp}/deploy.json ;; *"get jobs"*json*) cat {tmp}/jobs.json ;; *"get replicasets"*json*) cat {tmp}/sets.json ;; *"get pods"*json*) cat {tmp}/pods.json ;; *) exit 1 ;; esac',
                "helm": f'case "$*" in *history*) cat {tmp}/history.json ;; *"get values"*) cat {tmp}/values.json ;; *) exit 1 ;; esac',
                "aws": "exit 1", "curl": "exit 1",
            }
            for name, body in stubs.items():
                path = tmp / "bin" / name
                path.write_text(f"#!/bin/bash\n{body}\n")
                path.chmod(0o755)
            p = subprocess.run(["bash", str(tmp / "kit/08-session-erase.sh"), "--check"], text=True, capture_output=True,
                               env={"PATH": f"{tmp}/bin:{os.environ['PATH']}", "HOME": folder})
        return p.stdout + p.stderr

    def test_recipe_verifies_the_rendered_session_brief(self):
        # The script and the chart must agree: what the chart admits and renders is what 08 accepts from the cluster.
        for native in (False, True):
            with self.subTest(native_consumer=native):
                values = self.fenced_brief_values(native_consumer=native)
                docs = self.render("sessions-pipeline", values)
                out = self.recipe_check(values, docs)
                self.assertIn("PASS  session-brief (test-worker-session-brief) is fenced, qualified and ready", out)
                self.assertNotIn("Missing:", out)
                self.brief_component(docs)["spec"]["template"]["spec"]["containers"][0]["env"] = [
                    e for e in self.brief_component(docs)["spec"]["template"]["spec"]["containers"][0]["env"]
                    if e["name"] != "SESSION_ERASE_FENCE_ENFORCED"]
                out = self.recipe_check(values, docs)
                self.assertIn("FAIL  session-brief (test-worker-session-brief) runs beside the erase fence without being verified. "
                              "Missing: test-worker-session-brief does not carry SESSION_ERASE_FENCE_ENFORCED=1", out)

    def test_recipe_counts_only_gone_workers_and_one_worker_container(self):
        # On the chart's own labels and containers: a stopped worker counts once its pods are gone, and a sidecar neither helps nor hurts.
        values = self.fenced_brief_values()
        docs = self.render("sessions-pipeline", values)
        brief = self.brief_component(docs)
        template = brief["spec"]["template"]
        pod = {"metadata": {"name": "old", "labels": template["metadata"]["labels"], "deletionTimestamp": "2026-12-17T00:00:00Z",
                            "ownerReferences": [{"kind": "ReplicaSet", "name": "x"}]}, "status": {"phase": "Running"}}
        template["spec"]["containers"].insert(0, {"name": "proxy", "image": "example.org/proxy:1"})
        out = self.recipe_check(values, docs)
        self.assertIn("PASS  session-brief (test-worker-session-brief) is fenced, qualified and ready", out)
        self.assertIn("PASS  only pods of the current rollouts run", out)
        brief["spec"]["replicas"] = 0
        values["worker"]["components"]["session-brief"]["replicas"] = 0
        self.assertIn("FAIL  not only the current rollout runs: pod old (session-brief, terminating)", self.recipe_check(values, docs, [pod]))
        self.assertIn("PASS  only pods of the current rollouts run", self.recipe_check(values, docs))
        # bob-costas and referee, as the chart renders them
        values = self.fenced_worker_values()
        docs = self.render("sessions-pipeline", values)
        out = self.recipe_check(values, docs)
        self.assertIn("PASS  fence-aware workers (", out)
        self.assertNotIn("is not clear", out)
        for d in self.deployments(docs):
            if d["metadata"]["labels"].get("app.kubernetes.io/component") not in ("session-summary-worker", "session-status-worker"):
                continue
            with self.subTest(worker=d["metadata"]["name"]):
                other = copy.deepcopy(d["spec"]["template"]["spec"]["containers"][0])
                other.update(name="helper", env=[{"name": "SERVICE", "value": "helper"}, {"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"}])
                changed = copy.deepcopy(docs)
                spec = next(x for x in self.deployments(changed) if x["metadata"]["name"] == d["metadata"]["name"])["spec"]["template"]["spec"]
                spec["containers"][0]["env"] = [e for e in spec["containers"][0]["env"] if e["name"] != "SESSION_ERASE_FENCE_ENFORCED"]
                spec["containers"].append(other)
                self.assertIn(f"without SESSION_ERASE_FENCE_ENFORCED=1: {d['metadata']['name']} ", self.recipe_check(values, changed))

    def test_recipe_proves_every_gated_role_on_the_rendered_chart(self):
        # The labels, names and containers the recipe's rule relies on are the chart's: each role binds to its serving
        # container, passes clean, and a pod with its labels that no current rollout owns is named.
        control = self.render("relay-control", yaml.safe_load((ROOT / "charts/relay-control/ci/default-values.yaml").read_text()))
        gated = {"read-api", "search-indexer", "native-consumer", "ingest-edge", "session-brief", "session-summary-worker", "session-status-worker"}
        seen = set()
        for native in (False, True):
            values = self.fenced_brief_values(native_consumer=native)
            docs = self.render("sessions-pipeline", values) + control
            out = self.recipe_check(values, docs)
            self.assertIn("PASS  only pods of the current rollouts run", out)
            self.assertNotIn("is not clear", out)
            for role in ("reader", "consumer", "ingest"):
                self.assertRegex(out, rf"PASS  {role} \(\S+\) carries SESSION_ERASE_FENCE_ENFORCED=1")
            for d in self.deployments(docs):
                labels = d["spec"]["template"]["metadata"]["labels"]
                role = labels.get("app.kubernetes.io/component")
                if role in seen or (role not in gated and labels.get("app.kubernetes.io/name") != "relay-control"):
                    continue
                with self.subTest(native_consumer=native, role=role):
                    seen.add(role)
                    orphan = {"metadata": {"name": "orphan", "labels": labels}, "spec": {"containers": [{"name": "c"}]}, "status": {"phase": "Running"}}
                    self.assertIn(f"FAIL  not only the current rollout runs: pod orphan ({role}, Running): nothing owns it", self.recipe_check(values, docs, [orphan]))
        self.assertEqual(gated | {"api"}, seen)  # api: relay-control's component

    def test_session_brief_fence_is_off_by_default(self):
        worker = yaml.safe_load((ROOT / "charts/sessions-pipeline-worker/values.yaml").read_text())
        self.assertEqual(worker["components"]["session-brief"]["eraseFence"], {"enforced": False})
        pipeline = yaml.safe_load((ROOT / "charts/sessions-pipeline/values.yaml").read_text())
        self.assertEqual(pipeline["global"]["operatorSessionErase"]["fenceCapableBriefDigests"], [])
        # An unfenced brief worker, with the erase off, renders without the setting.
        values = self.fenced_brief_values()
        values["worker"]["components"]["session-brief"].pop("eraseFence")
        values["global"]["operatorSessionErase"] = {"fenceEnforced": False}
        values.pop("operatorSessionErase")
        docs = self.render("sessions-pipeline", values)
        self.assertNotIn("SESSION_ERASE_FENCE_ENFORCED", self.env(self.brief_component(docs)["spec"]["template"]["spec"]["containers"][0]))

    def test_bob_costas_extractive_spellings_are_accepted(self):
        # Unset, empty, whitespace-only, off and extractive (any case, trimmed) all mean extractive.
        spellings = [None, "", "   ", "off", "OFF", " Off ", "extractive", "EXTRACTIVE", "  Extractive\t"]
        for spelling in spellings:
            for where in ("component", "extraEnv", "no value key"):
                with self.subTest(spelling=spelling, where=where):
                    values = self.fenced_worker_values()
                    entry = {"name": "BOB_COSTAS_MODEL"} if where == "no value key" else {"name": "BOB_COSTAS_MODEL", "value": spelling}
                    if where == "extraEnv":
                        values["worker"]["components"]["bob-costas"]["env"] = []
                        values["worker"]["extraEnv"] = [entry]
                    else:
                        values["worker"]["components"]["bob-costas"]["env"] = [entry]
                    self.render("sessions-pipeline", values)
        # No BOB_COSTAS_MODEL entry at all.
        values = self.fenced_worker_values()
        values["worker"]["components"]["bob-costas"]["env"] = []
        self.render("sessions-pipeline", values)

    def test_umbrella_allowlist_reaches_the_guard(self):
        pipeline = self.fenced_worker_values()
        erase = pipeline["global"].pop("operatorSessionErase")
        allowlist = erase.pop("fenceCapableWorkerDigests")
        pipeline["operatorSessionErase"]["api"]["enabled"] = False  # the API handoff needs Control
        components = {name: False for name in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components.update(sessionsPipeline=True)
        values = {"components": components, "global": {"operatorSessionErase": erase}, "sessions-pipeline": pipeline}
        self.render("agent-relay", values, fail="(repository and digest) in global.operatorSessionErase.fenceCapableWorkerDigests")
        values["global"]["operatorSessionErase"]["fenceCapableWorkerDigests"] = allowlist
        docs = self.render("agent-relay", values)
        self.assertEqual(self.ingest_env(docs)["SESSION_ERASE_WORKER_TRANSITION"]["value"], "1")

    def test_worker_transition_design_a(self):
        # The all-same image renders the transition (and unverified outcome) on the ingest edge only.
        docs = self.render("sessions-pipeline", self.fenced_worker_values())
        for deploy in self.deployments(docs):
            component = deploy["metadata"]["labels"].get("app.kubernetes.io/component")
            container = deploy["spec"]["template"]["spec"]["containers"][0]
            env = self.env(container)
            if component == "ingest-edge":
                self.assertEqual(env["SESSION_ERASE_WORKER_TRANSITION"], {"name": "SESSION_ERASE_WORKER_TRANSITION", "value": "1"})
                self.assertEqual(env["SESSION_ERASE_UNVERIFIED_OUTCOME"]["value"], "1")
                self.assertEqual(container["image"], self.FENCE_IMAGE)
            else:
                self.assertNotIn("SESSION_ERASE_WORKER_TRANSITION", env)
        for job in (d for d in docs if d.get("kind") == "Job"):
            for container in job["spec"]["template"]["spec"].get("containers", []):
                self.assertNotIn("SESSION_ERASE_WORKER_TRANSITION", self.env(container))
        erase = lambda v: v["global"]["operatorSessionErase"]
        other = "sha256:" + "d" * 64
        cases = [
            # Fenced workers without the transition are refused (off or absent).
            (lambda v: erase(v).update(workerTransition={"enabled": False}), "worker.components.bob-costas requires global.operatorSessionErase.workerTransition.enabled=true"),
            (lambda v: erase(v).pop("workerTransition"), "requires global.operatorSessionErase.workerTransition.enabled=true"),
            # ... and without the unverified outcome.
            (lambda v: erase(v).update(unverifiedOutcome={"enabled": False}), "worker.components.bob-costas requires global.operatorSessionErase.unverifiedOutcome.enabled=true"),
            # Ingest and worker digests differ: refused even when both are allowlisted.
            (lambda v: (v["ingestEdge"]["image"].update(digest=other), erase(v)["fenceCapableWorkerDigests"].append(f"{self.FENCE_REPOSITORY}@{other}")),
             f"same services image: the worker renders {self.FENCE_IMAGE} but ingestEdge.image is {self.FENCE_REPOSITORY}@{other}"),
            # Same digest, another ingest repository: refused.
            (lambda v: v["ingestEdge"]["image"].update(repository="example.invalid/ingest-only"), f"but ingestEdge.image is example.invalid/ingest-only@{self.FENCE_DIGEST}"),
            (lambda v: erase(v).update(workerTransition={"enabled": "true"}), "workerTransition.enabled must be a boolean"),
            (lambda v: erase(v).update(workerTransition=True), "workerTransition must be an object"),
        ]
        for mutate, message in cases:
            with self.subTest(message=message):
                values = self.fenced_worker_values()
                mutate(values)
                self.render("sessions-pipeline", values, fail=message)
        # A single fenced worker (referee only) is held to the same rule.
        values = self.fenced_worker_values()
        values["worker"]["components"]["bob-costas"]["replicas"] = 0
        erase(values)["workerTransition"] = {"enabled": False}
        self.render("sessions-pipeline", values, fail="worker.components.referee requires global.operatorSessionErase.workerTransition.enabled=true")
        # The transition alone, with no fenced worker, renders on the ingest edge; without the fence it is refused.
        values = self.pipeline_values()
        self.enable_pipeline(values)
        values["global"]["operatorSessionErase"]["workerTransition"] = {"enabled": True}
        self.assertEqual(self.ingest_env(self.render("sessions-pipeline", values))["SESSION_ERASE_WORKER_TRANSITION"]["value"], "1")
        plain = self.pipeline_values()
        plain.setdefault("global", {})["operatorSessionErase"] = {"fenceEnforced": False, "workerTransition": {"enabled": True}}
        self.render("sessions-pipeline", plain, fail="workerTransition.enabled=true requires global.operatorSessionErase.fenceEnforced=true")

    def test_fenced_worker_env_cannot_change_service_or_locker(self):
        components = lambda v: v["worker"]["components"]
        extra = lambda v: v["worker"].setdefault("extraEnv", [])
        svc = "refuses SERVICE in worker.extraEnv and worker.components.{0}.env"
        lp = "requires LOCKER_PROVIDER in worker.extraEnv and worker.components.{0}.env to be absent or the literal \"s3\""
        cases = []
        for name in ("referee", "bob-costas"):
            cases += [
                # SERVICE is reserved in the component env and in worker.extraEnv.
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "SERVICE", "value": "hoopdb-indexer"}))(name), svc.format(name)),
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "SERVICE", "value": "referee"}))(name), svc.format(name)),
                # A dynamic SERVICE is already refused by the worker chart's own guard, which renders first.
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "SERVICE", "valueFrom": {"configMapKeyRef": {"name": "m", "key": "k"}}}))(name), "must not select session-brief or a dynamic service"),
                # LOCKER_PROVIDER: only the literal s3.
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "LOCKER_PROVIDER", "value": "gcs"}))(name), lp.format(name)),
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "LOCKER_PROVIDER", "value": "S3"}))(name), lp.format(name)),
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "LOCKER_PROVIDER"}))(name), lp.format(name)),
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "LOCKER_PROVIDER", "valueFrom": {"configMapKeyRef": {"name": "m", "key": "k"}}}))(name), lp.format(name)),
                ((lambda n: lambda v: components(v)[n].setdefault("env", []).append({"name": "LOCKER_PROVIDER", "value": "s3", "valueFrom": {"configMapKeyRef": {"name": "m", "key": "k"}}}))(name), lp.format(name)),
            ]
        otel = "refuses OTEL_SERVICE_NAME in worker.extraEnv and worker.components.{0}.env"
        raw = "requires PIPELINE_RAW_PROVIDER in worker.extraEnv and worker.components.{0}.env to be absent or the literal \"s3\""
        ref = {"configMapKeyRef": {"name": "m", "key": "k"}}
        env = lambda n, e: (lambda v: components(v)[n].setdefault("env", []).append(e))
        # The reviewer's named cases.
        cases += [
            (env("referee", {"name": "SERVICE", "value": "hoopdb-indexer"}), svc.format("referee")),
            (env("bob-costas", {"name": "LOCKER_PROVIDER", "value": "gcs"}), lp.format("bob-costas")),
        ]
        for name in ("referee", "bob-costas"):
            cases += [
                # OTEL_SERVICE_NAME is reserved: any value, and valueFrom.
                (env(name, {"name": "OTEL_SERVICE_NAME", "value": "hoopdb-indexer"}), otel.format(name)),
                (env(name, {"name": "OTEL_SERVICE_NAME", "value": name}), otel.format(name)),
                (env(name, {"name": "OTEL_SERVICE_NAME", "valueFrom": ref}), otel.format(name)),
                # PIPELINE_RAW_PROVIDER: only the literal s3, never valueFrom.
                (env(name, {"name": "PIPELINE_RAW_PROVIDER", "value": "gcs"}), raw.format(name)),
                (env(name, {"name": "PIPELINE_RAW_PROVIDER", "value": "azure"}), raw.format(name)),
                (env(name, {"name": "PIPELINE_RAW_PROVIDER"}), raw.format(name)),
                (env(name, {"name": "PIPELINE_RAW_PROVIDER", "valueFrom": ref}), raw.format(name)),
                (env(name, {"name": "PIPELINE_RAW_PROVIDER", "value": "s3", "valueFrom": ref}), raw.format(name)),
            ]
        # worker.extraEnv reaches both admitted workers; bob-costas is checked first.
        cases += [
            (lambda v: extra(v).append({"name": "OTEL_SERVICE_NAME", "value": "hoopdb-indexer"}), "OTEL_SERVICE_NAME"),
            (lambda v: extra(v).append({"name": "OTEL_SERVICE_NAME", "valueFrom": ref}), "OTEL_SERVICE_NAME"),
            (lambda v: extra(v).append({"name": "PIPELINE_RAW_PROVIDER", "value": "gcs"}), "PIPELINE_RAW_PROVIDER"),
            (lambda v: extra(v).append({"name": "PIPELINE_RAW_PROVIDER", "valueFrom": ref}), "PIPELINE_RAW_PROVIDER"),
            (lambda v: extra(v).append({"name": "SERVICE", "value": "hoopdb-indexer"}), svc.format("bob-costas")),
            (lambda v: extra(v).append({"name": "LOCKER_PROVIDER", "value": "gcs"}), "LOCKER_PROVIDER"),
            (lambda v: extra(v).append({"name": "LOCKER_PROVIDER", "valueFrom": {"configMapKeyRef": {"name": "m", "key": "k"}}}), "LOCKER_PROVIDER"),
        ]
        for mutate, message in cases:
            with self.subTest(message=message):
                values = self.fenced_worker_values()
                mutate(values)
                self.render("sessions-pipeline", values, fail=message)
        # A literal s3 LOCKER_PROVIDER or PIPELINE_RAW_PROVIDER in a component env is admitted.
        values = self.fenced_worker_values()
        for name in ("referee", "bob-costas"):
            components(values)[name].setdefault("env", []).extend([{"name": "LOCKER_PROVIDER", "value": "s3"}, {"name": "PIPELINE_RAW_PROVIDER", "value": "s3"}])
        self.render("sessions-pipeline", values)

    def test_fenced_referee_requires_s3_locker(self):
        # P1: the S3-only Locker rule covers every admitted fenced worker, referee as well as bob-costas.
        values = self.fenced_worker_values()
        values["worker"]["components"]["bob-costas"]["replicas"] = 0
        values["worker"].setdefault("locker", {}).update(provider="gcs", credentials={"mode": "podIdentity"}, endpoint="")
        values["worker"].update(lockerInit={"enabled": False}, extraEnv=[{"name": n, "value": "x"} for n in (
            "CLOUD_SQL_CONNECTION_NAME", "REDIS_HOST", "REDIS_PORT", "REDIS_AUTH_ENABLED", "REDIS_TRANSIT_ENCRYPTION",
            "REDIS_TLS_CA_PEM", "PUBSUB_TOPIC", "PUBSUB_SUBSCRIPTION")])
        self.render("sessions-pipeline", values, fail="worker.components.referee requires worker.locker.provider=s3, not gcs")

    def test_same_image_through_one_resolver_with_image_registry(self):
        # global.imageRegistry prefixes the relative worker repository; the ingest edge names the registry itself.
        # Both resolve to the same reference, so the identical image is admitted.
        image = f"registry.example.invalid/agentworkforce/96bulls-services@{self.FENCE_DIGEST}"
        values = self.fenced_worker_values()
        values["global"]["imageRegistry"] = "registry.example.invalid"
        values["worker"]["image"]["repository"] = "agentworkforce/96bulls-services"
        values["ingestEdge"]["image"]["repository"] = "registry.example.invalid/agentworkforce/96bulls-services"
        values["global"]["operatorSessionErase"]["fenceCapableWorkerDigests"] = [image]
        docs = self.render("sessions-pipeline", values)
        rendered = {d["metadata"]["labels"].get("app.kubernetes.io/component"): d["spec"]["template"]["spec"]["containers"][0]["image"] for d in self.deployments(docs)}
        for component in ("ingest-edge", "session-summary-worker", "session-status-worker"):
            self.assertEqual(rendered[component], image, component)
        # A registry with a trailing slash resolves the same way.
        values["global"]["imageRegistry"] = "registry.example.invalid/"
        self.render("sessions-pipeline", values)
        # Fully qualified on both sides with a different global.imageRegistry: neither is prefixed, still the same image.
        values = self.fenced_worker_values()
        values["global"]["imageRegistry"] = "mirror.example.invalid"
        docs = self.render("sessions-pipeline", values)
        rendered = {d["metadata"]["labels"].get("app.kubernetes.io/component"): d["spec"]["template"]["spec"]["containers"][0]["image"] for d in self.deployments(docs)}
        self.assertEqual(rendered["ingest-edge"], self.FENCE_IMAGE)
        self.assertEqual(rendered["session-summary-worker"], self.FENCE_IMAGE)
        # The registry prefix is real: the same relative repository under another registry is a different image.
        values = self.fenced_worker_values()
        values["global"]["imageRegistry"] = "mirror.example.invalid"
        values["worker"]["image"]["repository"] = "agentworkforce/96bulls-services"
        values["ingestEdge"]["image"]["repository"] = "registry.example.invalid/agentworkforce/96bulls-services"
        values["global"]["operatorSessionErase"]["fenceCapableWorkerDigests"] = [f"mirror.example.invalid/agentworkforce/96bulls-services@{self.FENCE_DIGEST}"]
        self.render("sessions-pipeline", values, fail=f"but ingestEdge.image is registry.example.invalid/agentworkforce/96bulls-services@{self.FENCE_DIGEST}")

    def test_optional_erase_keys_reject_falsy_wrong_types(self):
        erase = lambda v: v["global"]["operatorSessionErase"]
        cases = []
        for bad in (False, "", 0):
            cases += [
                ((lambda b: lambda v: erase(v).update(fenceCapableWorkerDigests=b))(bad), "fenceCapableWorkerDigests must be a list"),
                ((lambda b: lambda v: erase(v).update(unverifiedOutcome=b))(bad), "unverifiedOutcome must be an object"),
                ((lambda b: lambda v: erase(v).update(workerTransition=b))(bad), "workerTransition must be an object"),
                ((lambda b: lambda v: erase(v).update(compatibleReceiptReaders=b if b is not False else "false"))(bad), "compatibleReceiptReaders must be a boolean"),
            ]
            if bad is not False:
                cases += [
                    ((lambda b: lambda v: erase(v).update(unverifiedOutcome={"enabled": b}))(bad), "unverifiedOutcome.enabled must be a boolean"),
                    ((lambda b: lambda v: erase(v).update(workerTransition={"enabled": b}))(bad), "workerTransition.enabled must be a boolean"),
                ]
        for mutate, message in cases:
            with self.subTest(message=message):
                # Erase on, no fenced workers: the type checks alone decide.
                values = self.pipeline_values()
                self.enable_pipeline(values)
                mutate(values)
                self.render("sessions-pipeline", values, fail=message)
        # Omitted keys and explicitly empty objects still take their defaults.
        values = self.pipeline_values()
        self.enable_pipeline(values)
        erase(values).update(unverifiedOutcome={}, workerTransition={})
        env = self.ingest_env(self.render("sessions-pipeline", values))
        # Empty objects default both gates off: neither producer flag renders.
        self.assertNotIn("SESSION_ERASE_UNVERIFIED_OUTCOME", env)
        self.assertNotIn("SESSION_ERASE_WORKER_TRANSITION", env)

    def test_worker_transition_default_values_unchanged(self):
        # Default off: no transition env anywhere, with or without the erase.
        for erase_on in (False, True):
            values = self.pipeline_values()
            if erase_on:
                self.enable_pipeline(values)
            for deploy in self.deployments(self.render("sessions-pipeline", values)):
                for container in deploy["spec"]["template"]["spec"].get("containers", []):
                    self.assertNotIn("SESSION_ERASE_WORKER_TRANSITION", self.env(container))
        defaults = yaml.safe_load((ROOT / "charts/sessions-pipeline/values.yaml").read_text())["global"]["operatorSessionErase"]
        self.assertEqual(defaults["workerTransition"], {"enabled": False})
        self.assertEqual(defaults["fenceCapableWorkerDigests"], [])

    def test_worker_chart_erase_fence_default_off(self):
        values = yaml.safe_load((ROOT / "charts/sessions-pipeline-worker/ci/default-values.yaml").read_text())
        docs = self.render("sessions-pipeline-worker", values)
        for deploy in self.deployments(docs):
            self.assertNotIn("SESSION_ERASE_FENCE_ENFORCED", self.env(deploy["spec"]["template"]["spec"]["containers"][0]))

    def test_unverified_outcome_producer_gate(self):
        values = self.pipeline_values()
        self.enable_pipeline(values)
        # Default off: nothing renders.
        docs = self.render("sessions-pipeline", values)
        for deploy in self.deployments(docs):
            for container in deploy["spec"]["template"]["spec"].get("containers", []):
                self.assertNotIn("SESSION_ERASE_UNVERIFIED_OUTCOME", self.env(container))
        erase = values["global"]["operatorSessionErase"]
        # Refused without the reader attestation, absent or false.
        erase["unverifiedOutcome"] = {"enabled": True}
        why = "requires global.operatorSessionErase.compatibleReceiptReaders=true"
        self.render("sessions-pipeline", values, fail=why)
        self.render("sessions-pipeline", values, fail="an older relay-control answers with 502 and an older relay-web rejects")
        erase["compatibleReceiptReaders"] = False
        self.render("sessions-pipeline", values, fail=why)
        # Rendered on the receipt producer (the ingest edge) only, with the attestation.
        erase["compatibleReceiptReaders"] = True
        docs = self.render("sessions-pipeline", values)
        for deploy in self.deployments(docs):
            component = deploy["metadata"]["labels"].get("app.kubernetes.io/component")
            env = self.env(deploy["spec"]["template"]["spec"]["containers"][0])
            if component == "ingest-edge":
                self.assertEqual(env["SESSION_ERASE_UNVERIFIED_OUTCOME"], {"name": "SESSION_ERASE_UNVERIFIED_OUTCOME", "value": "1"})
            else:
                self.assertNotIn("SESSION_ERASE_UNVERIFIED_OUTCOME", env)
        for job in (d for d in docs if d.get("kind") == "Job"):
            for container in job["spec"]["template"]["spec"].get("containers", []):
                self.assertNotIn("SESSION_ERASE_UNVERIFIED_OUTCOME", self.env(container))
        # The attestation alone changes nothing.
        erase["unverifiedOutcome"] = {"enabled": False}
        docs = self.render("sessions-pipeline", values)
        self.assertNotIn("SESSION_ERASE_UNVERIFIED_OUTCOME", self.ingest_env(docs))
        cases = [
            (lambda e: e.update(unverifiedOutcome={"enabled": "true"}, compatibleReceiptReaders=True), "unverifiedOutcome.enabled must be a boolean"),
            (lambda e: e.update(unverifiedOutcome=True, compatibleReceiptReaders=True), "unverifiedOutcome must be an object"),
            (lambda e: e.update(unverifiedOutcome={"enabled": True}, compatibleReceiptReaders="yes"), "compatibleReceiptReaders must be a boolean"),
        ]
        for mutate, message in cases:
            with self.subTest(message=message):
                mutate(erase)
                self.render("sessions-pipeline", values, fail=message)
        # Without the fence the producer gate is refused, even attested.
        plain = self.pipeline_values()
        plain.setdefault("global", {})["operatorSessionErase"] = {"fenceEnforced": False, "unverifiedOutcome": {"enabled": True}, "compatibleReceiptReaders": True}
        self.render("sessions-pipeline", plain, fail="unverifiedOutcome.enabled=true requires global.operatorSessionErase.fenceEnforced=true")

    def test_umbrella_unverified_outcome_reaches_the_gate(self):
        pipeline = self.pipeline_values()
        self.enable_pipeline(pipeline, api=False)
        pipeline["global"].pop("operatorSessionErase")
        components = {name: False for name in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components.update(sessionsPipeline=True)
        values = {"components": components, "global": {"operatorSessionErase": {"fenceEnforced": True, "unverifiedOutcome": {"enabled": True}}}, "sessions-pipeline": pipeline}
        self.render("agent-relay", values, fail="requires global.operatorSessionErase.compatibleReceiptReaders=true")
        values["global"]["operatorSessionErase"]["compatibleReceiptReaders"] = True
        docs = self.render("agent-relay", values)
        self.assertEqual(self.ingest_env(docs)["SESSION_ERASE_UNVERIFIED_OUTCOME"]["value"], "1")

    def control_values(self):
        return yaml.safe_load((ROOT / "charts/relay-control/ci/default-values.yaml").read_text())

    def test_control_handoff_is_default_off_and_secret_backed(self):
        values = self.control_values()
        docs = self.render("relay-control", values)
        deployment = self.deployments(docs)[0]
        self.assertFalse(any(name.startswith("SESSION_ERASE_") for name in self.env(deployment["spec"]["template"]["spec"]["containers"][0])))
        values["sessionErasureApi"] = {"enabled": True, "url": "http://test-ingest-edge.ci.svc.cluster.local", "existingSecret": "erase-api", "secretKey": "current"}
        docs = self.render("relay-control", values)
        env = self.env(self.deployments(docs)[0]["spec"]["template"]["spec"]["containers"][0])
        self.assertEqual(env["SESSION_ERASE_API_URL"]["value"], values["sessionErasureApi"]["url"])
        self.assertEqual(env["SESSION_ERASE_API_SECRET"]["valueFrom"]["secretKeyRef"], {"name": "erase-api", "key": "current"})

    def test_control_refuses_partial_inline_or_override(self):
        values = self.control_values()
        values["sessionErasureApi"] = {"enabled": True, "url": "", "existingSecret": "erase-api", "secretKey": "current"}
        self.render("relay-control", values, fail="url is required")
        for name in ["SESSION_ERASE_API_URL", "SESSION_ERASE_API_SECRET"]:
            values = self.control_values()
            values["extraEnv"] = [{"name": name, "value": "inline"}]
            self.render("relay-control", values, fail="managed by structured chart values")

    def test_umbrella_requires_atomic_matching_handoff(self):
        pipeline = self.pipeline_values()
        self.enable_pipeline(pipeline, bytes_=False)
        control = self.control_values()
        # Leaf fixture History mode; the umbrella's own default is native.
        control.setdefault("services", {}).setdefault("relayhistoryBackend", "legacy")
        control["sessionErasureApi"] = {"enabled": True, "url": "http://test-ingest-edge.ci.svc.cluster.local", "existingSecret": "erase-api", "secretKey": "current"}
        components = {name: False for name in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components.update(sessionsPipeline=True, control=True)
        values = {"components": components, "global": {"operatorSessionErase": {"fenceEnforced": True}}, "sessions-pipeline": pipeline, "relay-control": control}
        self.render("agent-relay", values)
        history_upload = copy.deepcopy(yaml.safe_load((ROOT / "charts/relay-control/values.yaml").read_text())["historyUpload"])
        history_upload.update(mode="on", bucket="erase-upload-inbox", region="us-east-1", publicEndpoint="https://uploads.example.com")
        history_upload["credentials"].update(existingSecret="upload-issuer", accessKeyIdKey="access", secretAccessKeyKey="secret")
        history_upload["witness"].update(existingSecret="upload-witness", key="witness")
        values["relay-control"]["historyUpload"] = history_upload
        self.render("agent-relay", values, fail="relay-control.historyUpload.mode=off")
        values["relay-control"]["historyUpload"]["mode"] = "off"
        values["relay-control"]["sessionErasureApi"]["secretKey"] = "other"
        self.render("agent-relay", values, fail="same operator session erase API Secret and key")

    def test_umbrella_refuses_erase_api_with_digest_narrative_writer(self):
        # The session-erase runtime refuses every delete while bulls96_digest_narrative
        # can log in: the narrative writer has no erase drain protocol yet.
        pipeline = self.pipeline_values()
        self.enable_pipeline(pipeline, bytes_=False)
        control = self.control_values()
        control.setdefault("services", {}).setdefault("relayhistoryBackend", "legacy")
        control["sessionErasureApi"] = {"enabled": True, "url": "http://test-ingest-edge.ci.svc.cluster.local", "existingSecret": "erase-api", "secretKey": "current"}
        components = {name: False for name in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components.update(sessionsPipeline=True, control=True)
        values = {"components": components, "global": {"operatorSessionErase": {"fenceEnforced": True}}, "sessions-pipeline": pipeline, "relay-control": control}
        narrative = {"model": "gpt-test", "apiKey": {"existingSecret": "digest-model", "key": "OPENAI_API_KEY"},
                     "writerDatabaseUrl": {"existingSecret": "digest-writer", "key": "READ_API_DIGEST_NARRATIVE_DB_URL"}}
        pipeline["sessionReadApi"]["digest"] = {"enabled": True, "narrative": narrative}
        self.render("agent-relay", values, fail="the narrative writer has no erase drain protocol yet")
        self.render("agent-relay", values, fail="sessions-pipeline.sessionReadApi.digest.narrative.model=gpt-test")
        # The digest statistics alone (no model) are fine.
        pipeline["sessionReadApi"]["digest"] = {"enabled": True}
        self.render("agent-relay", values)
        values["databaseGuard"] = {"repair": {"digestNarrativeLogin": True}}
        self.render("agent-relay", values, fail="databaseGuard.repair.digestNarrativeLogin=true")
        # Without the erase API the narrative writer renders as before.
        values.pop("databaseGuard")
        pipeline["sessionReadApi"]["digest"] = {"enabled": True, "narrative": narrative}
        pipeline["operatorSessionErase"]["api"] = {"enabled": False}
        control["sessionErasureApi"] = {"enabled": False}
        self.render("agent-relay", values)


if __name__ == "__main__":
    unittest.main()
