from copy import deepcopy
import unittest
from render_release import assemble, REQUIRED, RELAYCAST_INDEX, run
from pathlib import Path
from tempfile import TemporaryDirectory
import hashlib
import json
import subprocess
import yaml

class FullRender(unittest.TestCase):
    def setUp(self):
        digest="testacr.azurecr.io/proof@sha256:"+"b"*64
        self.contract=dict(registry="testacr",namespace="proof",run="run1",workspace="ws1",workloads={},relayAuthEnabled=False,
                           extraRequiredRoles=[],images={"fixture":digest},receiver=digest,
                           account="testaccount",container="proof",subscription="00000000-0000-4000-8000-000000000001")
        self.contract["receiverResources"]={"requests":{"cpu":"25m","memory":"64Mi"},
                                           "limits":{"cpu":"250m","memory":"128Mi"}}
        self.docs=[]
        for role in sorted(REQUIRED):
            rule={"role":role}
            container=dict(name="app",image="fixture")
            if role!="relaycast":
                rule.update(sasContainer="app",permission={"ingest-edge":"racwl","summary":"racw","search-indexer":"rl",
                                                      "metadata-index":"rl"}.get(role,"r"))
                container["env"]=[dict(name=k,value=v) for k,v in
                                  [("LOCKER_PROVIDER","azure"),("LOCKER_AZURE_ACCOUNT","testaccount"),("LOCKER_BUCKET","proof")]]
            self.contract["workloads"]["Deployment/"+role]=rule
            self.docs.append(dict(apiVersion="apps/v1",kind="Deployment",metadata={"name":role},
                                  spec={"template":{"spec":{"containers":[container]}}}))
        self.docs.append(dict(apiVersion="postgresql.cnpg.io/v1",kind="Cluster",metadata={"name":"hoopdb"},
                              spec=dict(instances=2,storage={"storageClass":"proof-lrs","size":"32Gi"},imageName="pg-fixture")))
        self.contract["images"]["pg-fixture"] = "testacr.azurecr.io/proof/postgres:17.11@sha256:" + "c"*64
        pvc="relaycast-data"
        self.contract["relaycastClaim"]=pvc
        self.docs.append(yaml.safe_load(Path(__file__).with_name("storage-class.yaml").read_text()))
        self.docs.append(dict(apiVersion="v1",kind="PersistentVolumeClaim",metadata={"name":pvc},
                              spec=dict(storageClassName="proof-lrs",accessModes=["ReadWriteOnce"],
                                        resources={"requests":{"storage":"32Gi"}})))
        relay=next(d for d in self.docs if d["metadata"]["name"]=="relaycast")
        relay["spec"]["template"]["spec"]["volumes"]=[dict(name="data",persistentVolumeClaim={"claimName":pvc})]
        self.contract["publisher"]=dict(servicesImage="fixture",compiledGeneration="a"*64,caSha256="c"*64)
        self.contract["workloads"]["Deployment/session-publication"]=dict(role="publisher",sasContainer="publisher",permission="racwl")
        for doc in self.docs:
            if doc["metadata"]["name"] in {"read-api","search-indexer"}:
                doc["spec"]["template"]["spec"]["containers"][0]["env"].append(dict(name="PIPELINE_KEY_PREFIX",value="96bulls"))
        self.rehash()

    def rehash(self):
        self.contract["nonWorkloadDigests"]={
            d["apiVersion"]+"/"+d["kind"]+"/"+d["metadata"]["name"]:
            hashlib.sha256(json.dumps(d,sort_keys=True,separators=(",",":")).encode()).hexdigest()
            for d in self.docs if d["kind"]!="Deployment"}

    def test_external_service_and_oversize_disk(self):
        svc=dict(apiVersion="v1",kind="Service",metadata={"name":"unexpected"},spec={"type":"LoadBalancer"})
        with self.assertRaisesRegex(ValueError,"unreviewed"): assemble(deepcopy(self.docs+[svc]),self.contract)
        self.docs.append(svc)
        self.rehash()
        with self.assertRaisesRegex(ValueError,"network profile"): assemble(deepcopy(self.docs),self.contract)
        self.docs.pop()
        self.docs[-1]["spec"].update(storageClassName="managed-csi",resources={"requests":{"storage":"1Ti"}})
        self.rehash()
        with self.assertRaisesRegex(ValueError,"data disk"): assemble(deepcopy(self.docs),self.contract)

    def test_complete(self):
        output=assemble(self.docs,self.contract)
        sockets=[d["spec"]["template"]["spec"] for d in output if d["kind"]=="Deployment" and d["metadata"]["name"] not in {"relaycast","session-publication"}]
        self.assertTrue(all(s["initContainers"][-1]["restartPolicy"]=="Always" for s in sockets))
        labels={"agentrelay.com/proof-run":"run1","agentrelay.com/proof-workspace":"ws1"}
        self.assertEqual(output[0]["metadata"]["labels"],labels)
        for d in output:
            if d["kind"]=="Deployment":
                self.assertLessEqual(labels.items(),d["spec"]["template"]["metadata"]["labels"].items())
        for spec in sockets:
            name = next(d["metadata"]["name"] for d in output if d.get("spec", {}).get("template", {}).get("spec") is spec)
            expected_permission = self.contract["workloads"]["Deployment/"+name]["permission"]
            init,rx=spec["initContainers"]
            self.assertNotIn("restartPolicy",init)
            self.assertEqual(init["image"],self.contract["receiver"])
            self.assertFalse(spec["automountServiceAccountToken"])
            self.assertEqual(rx["args"],["serve","/ctl/socket","/lease/socket","$(POD_UID)",
                             self.contract["subscription"],"testaccount","proof",expected_permission,"60"])
            self.assertEqual(rx["env"],[{"name":"POD_UID","valueFrom":{"fieldRef":{"fieldPath":"metadata.uid"}}}])
            self.assertNotIn("envFrom",rx)
            self.assertEqual(rx["resources"],self.contract["receiverResources"])
            self.assertEqual(spec["containers"][0]["volumeMounts"],[dict(name="lease",mountPath="/lease",readOnly=True),dict(name="bun-scratch",mountPath="/run/tmp")])
            self.assertNotEqual(rx["securityContext"]["runAsUser"],spec["containers"][0]["securityContext"]["runAsUser"])
            self.assertEqual({v["name"] for v in spec["volumes"] if v["emptyDir"]["medium"]=="Memory"},{"lease","ctl","bun-scratch"})

    def test_foreign_namespace_or_receiver_uid_refused(self):
        docs=deepcopy(self.docs)
        docs[0]["metadata"]["namespace"]="foreign"
        with self.assertRaisesRegex(ValueError,"outside proof namespace"): assemble(docs,self.contract)
        self.docs[0]["spec"]["template"]["spec"]["containers"].append(dict(
            name="extra",image="fixture",securityContext={"runAsUser":2201}))
        with self.assertRaisesRegex(ValueError,"socket isolation"): assemble(self.docs,self.contract)

    def test_blob_endpoint_contract(self):
        canonical="https://testaccount.blob.core.windows.net"
        for name in ("LOCKER_ENDPOINT","PIPELINE_RAW_AZURE_ENDPOINT","SESSION_ANALYSIS_AZURE_ENDPOINT",
                     "AZURE_STORAGE_BLOB_ENDPOINT"):
            def inputs(*entries):
                docs=deepcopy(self.docs)
                workload=next(d for d in docs if d["metadata"]["name"]=="read-api")
                workload["spec"]["template"]["spec"]["containers"][0]["env"].extend(entries)
                return docs
            literal={"name":name,"value":canonical}
            with self.subTest(name=name):
                assemble(inputs(literal), self.contract)
                for value in ("https://unrelated.invalid",canonical+"/",canonical+":443",
                              canonical+"?",canonical+"#","https://user@"+canonical[8:],
                              canonical.replace("https:", "http:"),canonical+" ", "$(BLOB_ORIGIN)", ""):
                    with self.assertRaisesRegex(ValueError,"planned public Azure Blob endpoint"):
                        assemble(inputs({"name":name,"value":value}),self.contract)
                with self.assertRaisesRegex(ValueError,"planned public Azure Blob endpoint"):
                    assemble(inputs({"name":name,"valueFrom":{"configMapKeyRef":{"name":"cfg","key":"origin"}}}),self.contract)
                with self.assertRaisesRegex(ValueError,"duplicate"):
                    assemble(inputs(literal,literal),self.contract)

    def test_old_key_file_and_mount(self):
        app=self.docs[0]["spec"]["template"]["spec"]["containers"][0]
        app["env"].append(dict(name="SESSION_ANALYSIS_AZURE_ACCOUNT_KEY_FILE",value="/legacy/key"))
        app["volumeMounts"]=[dict(name="old-key",mountPath="/legacy",readOnly=True)]
        self.docs[0]["spec"]["template"]["spec"]["volumes"]=[dict(name="old-key",secret={"secretName":"fixture"})]
        with self.assertRaisesRegex(ValueError,"ambiguous storage credential"): assemble(self.docs,self.contract)

    def test_publisher_overlay(self):
        doc=next(d for d in assemble(self.docs,self.contract) if d["metadata"]["name"]=="session-publication")
        spec=doc["spec"]["template"]["spec"]
        app,=spec["containers"]
        env={row["name"]:row["value"] for row in app["env"]}
        self.assertEqual((doc["spec"]["replicas"],doc["spec"]["strategy"]["type"]),(1,"Recreate"))
        self.assertEqual(env["SERVICE"],"session-publication")
        self.assertEqual(env["INGEST_PUBLISH_AZURE_SAS_SOCKET"],"/lease/socket/lease.sock")
        self.assertEqual(spec["initContainers"][-1]["args"][-2],"racwl")
        self.assertEqual(env["INGEST_PUBLISH_DATABASE_URL_FILE"],"/run/publisher-db/database-url")
        self.assertEqual(spec["volumes"][0]["secret"]["items"],[dict(key="database-url",path="database-url")])
        self.assertFalse(any("GC" in k or "ACCOUNT_KEY" in k for k in env))

    def test_assembled_publisher_filesystem_access(self):
        publisher = next(doc for doc in assemble(self.docs, self.contract)
                         if doc["metadata"]["name"] == "session-publication")
        pod = publisher["spec"]["template"]["spec"]
        app, = pod["containers"]
        setup, receiver = pod["initContainers"]
        self.assertFalse(pod["automountServiceAccountToken"])
        self.assertEqual(pod["securityContext"]["fsGroup"], 2300)
        self.assertEqual(pod["securityContext"]["seccompProfile"]["type"], "RuntimeDefault")
        for container, uid in ((app, 2202), (receiver, 2201), (setup, 2201)):
            security = container["securityContext"]
            self.assertEqual((security["runAsUser"], security["runAsGroup"]), (uid, 2300))
            self.assertTrue(security["runAsNonRoot"])
            self.assertTrue(security["readOnlyRootFilesystem"])
            self.assertFalse(security["allowPrivilegeEscalation"])
            self.assertEqual(security["capabilities"], {"drop": ["ALL"]})

        mounts = {mount["name"]: mount for mount in app["volumeMounts"]}
        self.assertEqual(set(mounts), {"publisher-db", "publisher-ca", "lease", "bun-scratch"})
        self.assertEqual(mounts["lease"], dict(name="lease", mountPath="/lease", readOnly=True))
        self.assertEqual(mounts["publisher-db"], dict(name="publisher-db",
                         mountPath="/run/publisher-db", readOnly=True))
        volumes = {volume["name"]: volume for volume in pod["volumes"]}
        self.assertEqual(volumes["publisher-db"]["secret"], {
            "secretName": "agent-relay-ingest-edge-runtime", "defaultMode": 0o440,
            "items": [{"key": "database-url", "path": "database-url"}],
        })
        for name in ("ctl", "lease"):
            self.assertEqual(volumes[name], {"name": name,
                             "emptyDir": {"medium": "Memory", "sizeLimit": "1Mi"}})
        for helper in (setup, receiver):
            self.assertEqual(helper["volumeMounts"], [
                {"name": "ctl", "mountPath": "/ctl"},
                {"name": "lease", "mountPath": "/lease"},
            ])

    def test_public_relaycast_platform_and_scope(self):
        for scenario in ("valid", "sidecar-init", "other-app", "arm", "alias"):
            with self.subTest(scenario=scenario):
                docs = deepcopy(self.docs)
                relay = next(d for d in docs if d["metadata"]["name"] == "relaycast")
                spec = relay["spec"]["template"]["spec"]
                spec["containers"][0].update(name="relaycast", image=RELAYCAST_INDEX)
                if scenario == "valid":
                    assemble(docs, self.contract)
                    self.assertEqual(spec["containers"][0]["image"], RELAYCAST_INDEX)
                    self.assertEqual(spec["nodeSelector"], {"kubernetes.io/os": "linux",
                                                            "kubernetes.io/arch": "amd64"})
                    continue
                if scenario == "sidecar-init":
                    spec["initContainers"] = [deepcopy(spec["containers"][0])]
                elif scenario == "other-app":
                    other = next(d for d in docs if d["metadata"]["name"] == "read-api")
                    other["spec"]["template"]["spec"]["containers"][0]["image"] = RELAYCAST_INDEX
                elif scenario == "arm":
                    spec["nodeSelector"] = {"kubernetes.io/arch": "arm64"}
                else:
                    spec["containers"][0]["image"] = RELAYCAST_INDEX.replace("@sha256:", ":")
                with self.assertRaises(ValueError):
                    assemble(docs, self.contract)

    def test_bun_scratch_is_private_and_bounded(self):
        docs = assemble(self.docs, self.contract)
        consumers = []
        for doc in docs:
            if doc["kind"] != "Deployment":
                continue
            pod = doc["spec"]["template"]["spec"]
            volumes = {v["name"]: v for v in pod.get("volumes", [])}
            if doc["metadata"]["name"] == "relaycast":
                self.assertNotIn("bun-scratch", volumes)
                continue
            consumers.append(doc["metadata"]["name"])
            self.assertEqual(volumes["bun-scratch"]["emptyDir"], {"medium": "Memory", "sizeLimit": "16Mi"})
            app, = pod["containers"]
            env = {e["name"]: e.get("value") for e in app["env"]}
            self.assertEqual([env[k] for k in ("HOME", "TMPDIR", "BUN_RUNTIME_TRANSPILER_CACHE_PATH")],
                             ["/run/tmp", "/run/tmp", "0"])
            for helper in pod["initContainers"]:
                self.assertNotIn("bun-scratch", {m["name"] for m in helper["volumeMounts"]})
        self.assertEqual(len(consumers), 7)

    def test_bun_scratch_collisions(self):
        for collision in ("HOME", "TMPDIR", "BUN_RUNTIME_TRANSPILER_CACHE_PATH", "/run", "/run/tmp/file",
                          "/run/tmp", "volume"):
            with self.subTest(collision=collision):
                docs = deepcopy(self.docs)
                pod = next(d for d in docs if d["metadata"]["name"] == "read-api")["spec"]["template"]["spec"]
                app, = pod["containers"]
                if collision.startswith("/"):
                    app["volumeMounts"] = [{"name": "other", "mountPath": collision}]
                elif collision == "volume":
                    pod["volumes"] = [{"name": "bun-scratch", "emptyDir": {}}]
                else:
                    app["env"].append({"name": collision, "value": "conflict"})
                with self.assertRaises(ValueError):
                    assemble(docs, self.contract)

    def test_role_specific_sas_refusals(self):
        for role, wrong in (("summary", "r"), ("summary", "racwl"), ("metadata-index", "r"),
                            ("search-indexer", "r"), ("read-api", "rl"), ("status", "racw"),
                            ("ingest-edge", "racwdl"), ("session-publication", "racwdl")):
            with self.subTest(role=role, permission=wrong):
                contract = deepcopy(self.contract)
                contract["workloads"]["Deployment/" + role]["permission"] = wrong
                with self.assertRaises(ValueError):
                    assemble(deepcopy(self.docs), contract)

    def test_publisher_input_refusals(self):
        for edit in ("permission","generation","override","prefix"):
            with self.subTest(edit=edit):
                c=deepcopy(self.contract)
                docs=deepcopy(self.docs)
                if edit=="permission": c["workloads"]["Deployment/session-publication"]["permission"]="racwdl"
                if edit=="generation": c["publisher"]["compiledGeneration"]="unverified"
                if edit=="override": c["publisher"]["accountKey"]="forbidden"
                if edit=="prefix":
                    reader=next(d for d in docs if d["metadata"]["name"]=="read-api")
                    reader["spec"]["template"]["spec"]["containers"][0]["env"][-1]["value"]="foreign"
                with self.assertRaises(ValueError): assemble(docs,c)

    def test_native_services_refuse_another_approved_image(self):
        self.contract["images"]["other-service"] = "testacr.azurecr.io/proof@sha256:" + "c" * 64
        for role in ("ingest-edge", "read-api", "search-indexer"):
            with self.subTest(role=role):
                docs = deepcopy(self.docs)
                workload = next(doc for doc in docs if doc["metadata"]["name"] == role)
                workload["spec"]["template"]["spec"]["containers"][0]["image"] = "other-service"
                with self.assertRaisesRegex(ValueError, "services digest mismatch"):
                    assemble(docs, self.contract)

    def test_chart_socket_settings_and_group(self):
        settings = [dict(name="LOCKER_AZURE_AUTH", value="sas-socket"),
                    dict(name="LOCKER_AZURE_SAS_SOCKET", value="/lease/socket/lease.sock")]
        for scenario, entries in (("complete", settings), ("auth-only", settings[:1]),
                                  ("path-only", settings[1:]),
                                  ("wrong-path", [settings[0], dict(settings[1], value="/other")]),
                                  ("wrong-auth", [dict(settings[0], value="other"), settings[1]])):
            with self.subTest(scenario=scenario):
                docs = deepcopy(self.docs)
                consumers = []
                for doc in docs:
                    if doc["kind"] == "Deployment" and doc["metadata"]["name"] != "relaycast":
                        pod = doc["spec"]["template"]["spec"]
                        pod["securityContext"] = {"fsGroup": 1000}
                        pod["containers"][0]["env"].extend(deepcopy(entries))
                        consumers.append(pod)
                self.assertEqual(len(consumers), 6)
                if scenario != "complete":
                    with self.assertRaises(ValueError):
                        assemble(docs, self.contract)
                    continue
                assemble(docs, self.contract)
                for pod in consumers:
                    self.assertEqual(pod["securityContext"]["fsGroup"], 2300)
                    self.assertEqual([c["name"] for c in pod["initContainers"]].count("receiver"), 1)
                    env = pod["containers"][0]["env"]
                    for setting in settings:
                        self.assertEqual([e for e in env if e["name"] == setting["name"]], [setting])
    def test_database_and_hook_require_the_same_versioned_digest(self):
        image = self.contract["images"]["pg-fixture"]
        hook = dict(apiVersion="batch/v1", kind="Job", metadata={"name":"hoopdb-ping-test",
                    "annotations":{"helm.sh/hook":"test"}}, spec={"template":{"spec":{
                    "containers":[{"name":"psql","image":"ping-fixture"}]}}})
        self.contract["workloads"]["Job/hoopdb-ping-test"] = {"role":"psql"}
        self.contract["images"]["ping-fixture"] = image
        docs = [hook] + self.docs
        result = assemble(deepcopy(docs), self.contract)
        cluster = next(d for d in result if d["kind"] == "Cluster")
        job = next(d for d in result if d["kind"] == "Job")
        self.assertEqual(cluster["spec"]["imageName"], image)
        self.assertEqual(job["spec"]["template"]["spec"]["containers"][0]["image"], image)
        for wrong in (image.split("@")[0], image.replace(":17.11", ""), image.replace(":17.11", ":16.11"),
                      image.replace(":17.11", ":17.12"), image.replace(":17.11", ":17.11:17"),
                      image.replace("testacr.", "otheracr."), image[:-1], image[:-1] + "a"):
            with self.subTest(wrong=wrong):
                contract = deepcopy(self.contract)
                contract["images"]["pg-fixture"] = wrong
                with self.assertRaises(ValueError):
                    assemble(deepcopy(docs), contract)

    def test_missing_workload_or_image(self):
        with self.assertRaises(ValueError): assemble(deepcopy(self.docs[1:]),self.contract)
        self.contract["images"].clear()
        with self.assertRaises(ValueError): assemble(self.docs,self.contract)

    def test_rendered_migration_wait_init(self):
        chart = Path(__file__).resolve().parents[3] / "charts/sessions-pipeline-worker"
        source = "ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:" + "a" * 64
        output = subprocess.check_output(["helm", "template", "fixture", str(chart), "-n", self.contract["namespace"],
            "-f", str(chart / "ci/migration-owner-values.yaml"),
            "--set", "migrations.waitForRole.enabled=true", "--set-string", "migrations.waitForRole.image="+source])
        job, = [d for d in yaml.safe_load_all(output) if d and d["kind"] == "Job"
                and d["metadata"]["labels"].get("app.kubernetes.io/component") == "hoopdb-migrate"]
        db = next(d for d in self.docs if d["kind"] == "Cluster")
        db["spec"]["imageName"] = source
        self.rehash()
        db_image = self.contract["images"]["pg-fixture"]
        self.contract["images"][source] = db_image
        pod = job["spec"]["template"]["spec"]
        self.contract["images"][pod["containers"][0]["image"]] = self.contract["images"]["fixture"]
        key = "Job/" + job["metadata"]["name"]
        self.contract["workloads"][key] = {"role":"migrate"}
        for case in ("valid", "different source", "wrong role", "different init"):
            with self.subTest(case=case):
                candidate = deepcopy(job)
                contract = deepcopy(self.contract)
                init = candidate["spec"]["template"]["spec"]["initContainers"][0]
                if case == "different source":
                    init["image"] = "alias"
                    contract["images"]["alias"] = db_image
                elif case == "wrong role":
                    contract["workloads"][key]["role"] = "other"
                elif case == "different init":
                    init["name"] = "other"
                if case == "valid":
                    assemble([candidate] + deepcopy(self.docs), contract)
                    self.assertEqual(init["image"], db_image)
                else:
                    with self.assertRaises(ValueError):
                        assemble([candidate] + deepcopy(self.docs), contract)

    def test_locked_helm_archive(self):
        with TemporaryDirectory() as tmp:
            base=Path(tmp)
            chart=base/"synthetic"
            (chart/"templates").mkdir(parents=True)
            (chart/"Chart.yaml").write_text("apiVersion: v2\nname: synthetic\nversion: 0.1.0\n")
            (chart/"templates"/"all.yaml").write_text(yaml.safe_dump_all(self.docs))
            subprocess.run(["helm","package",str(chart),"-d",tmp],check=True,capture_output=True)
            ledger=base/"migration-ledger"
            ledger.write_text("synthetic")
            def ref(path):
                return {"file":path.name,"sha256":hashlib.sha256(path.read_bytes()).hexdigest()}
            self.contract.update(migrationLedger=ref(ledger),releases=[dict(name="proof",values=[],
                                 chart=ref(base/"synthetic-0.1.0.tgz"))])
            config=base/"contract.json"
            config.write_text(json.dumps(self.contract))
            self.assertEqual(len(run(config)),len(self.docs)+2)
            from unittest.mock import patch
            failed=subprocess.CompletedProcess([],1,b"",b"template failure: sensitive-fixture")
            with patch("render_release.subprocess.run",return_value=failed):
                with self.assertRaises(ValueError) as caught: run(config)
                self.assertEqual(str(caught.exception),"release proof failed (chart template, exit 1)")
            ledger.write_text("changed")
            with self.assertRaisesRegex(ValueError,"digest mismatch"): run(config)
