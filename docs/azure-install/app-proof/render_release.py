"""Offline Helm release assembler. Output YAML only after the entire pack validates."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import yaml
from render_pod import render
from publisher import deployment as publisher_deployment

RELAYCAST_INDEX = ("ghcr.io/agentworkforce/relaycast-self-host@sha256:"
                  "33ada5ffc7984c5d3d145d8b8758f91ef8e126fe76f33d89de21c11775a9bd4d")

LONG = {"Deployment","StatefulSet","DaemonSet"}
JOBS = {"Job","CronJob"}
# Exact profiles for the disposable SQL-ledger proof. Both indexers list
# manifests during reconciliation. Bob conditionally creates encrypted summaries.
ROLE_SAS = {
    "read-api": "r", "status": "r", "metadata-index": "rl", "search-indexer": "rl",
    "summary": "racw", "ingest-edge": "racwl", "publisher": "racwl",
}
REQUIRED = {"relaycast","read-api","ingest-edge","search-indexer","summary","status","metadata-index"}


def need(ok, why):
    if not ok:
        raise ValueError(why)


def checked(base, entry):
    path = (base / entry["file"]).resolve(strict=True)
    need(path.is_relative_to(base) and path.is_file(), "input outside release packet")
    data = path.read_bytes()
    need(hashlib.sha256(data).hexdigest()==entry["sha256"], "release input digest mismatch")
    return data


def append_unique(target, field, rows):
    seq = target.setdefault(field,[])
    names = {row["name"] for row in seq}
    need(not names.intersection(row["name"] for row in rows), "ambiguous receiver wiring")
    seq.extend(rows)


def validate_blob_endpoints(env, account):
    need(isinstance(account, str) and re.fullmatch(r"[a-z0-9]{3,24}", account),
         "invalid planned storage account")
    canonical = f"https://{account}.blob.core.windows.net"
    seen = set()
    for entry in env:
        name = entry["name"]
        need(name not in seen, "duplicate consumer environment name")
        seen.add(name)
        if "ENDPOINT" in name and any(part in name for part in
                ("LOCKER", "AZURE", "BLOB", "STORAGE", "PIPELINE_RAW")):
            # Comparing the exact wire spelling also rejects parser normalization
            # of ports, escapes, empty query/fragment suffixes and whitespace.
            need(set(entry) == {"name", "value"} and entry["value"] == canonical,
                 "expected literal planned public Azure Blob endpoint")


def assemble(docs, contract):
    registry = contract["registry"]
    def image(ref, *, postgres=False):
        tag = r":17\.11" if postgres else ""
        need(re.fullmatch(re.escape(registry)+r"\.azurecr\.io/[a-z0-9]+(?:[./_-][a-z0-9]+)*"+tag+r"@sha256:[0-9a-f]{64}",ref),
             "expected private child digest")
        return ref
    images = contract["images"]  # exact rendered reference -> approved linux/amd64 child
    def resolve(ref, *, postgres=False):
        need(ref in images,"image missing from private release inventory")
        return image(images[ref], postgres=postgres)
    labels = {}
    for field in ("run", "workspace"):
        value = contract[field]
        need(isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9_.-]{0,61}[A-Za-z0-9])?", value),
             "invalid proof label")
        labels["agentrelay.com/proof-" + field] = value

    def bind_labels(metadata):
        existing = metadata.setdefault("labels", {})
        need(all(existing.get(k, v) == v for k, v in labels.items()), "proof label mismatch")
        existing.update(labels)

    publisher = publisher_deployment(contract)
    publisher_rule = {"role":"publisher", "sasContainer":"publisher", "permission":"racwl"}
    need(contract["workloads"].get("Deployment/session-publication") == publisher_rule,
         "publisher requires the exact scoped writer profile")
    docs = [*docs, publisher]
    namespaces = [doc for doc in docs if doc["kind"] == "Namespace"]
    if not namespaces:
        namespace = dict(apiVersion="v1", kind="Namespace", metadata={"name": contract["namespace"]})
        docs.insert(0, namespace)
        namespaces = [namespace]
    need(len(namespaces) == 1 and namespaces[0]["metadata"]["name"] == contract["namespace"],
         "unexpected proof namespace")
    bind_labels(namespaces[0]["metadata"])
    # Root reviews these hashes independently of the chart/value archive hashes.
    approved = contract["nonWorkloadDigests"]
    inventory = set()
    pvc = contract["relaycastClaim"]
    claims = []
    relay_claims = []
    seen=set()
    workloads=set()
    roles=set()
    cnpg=0
    database_image = None
    ping_image = None
    database_source = None
    migration_wait_images = []
    for doc in docs:
        kind=doc["kind"]
        name=doc["metadata"]["name"]
        if kind in LONG|JOBS|{"Pod","Namespace"}:
            expected_api="apps/v1" if kind in LONG else "batch/v1" if kind in JOBS else "v1"
            need(doc["apiVersion"]==expected_api,"unexpected workload or namespace API")
        key=kind+"/"+name
        ident=(doc["apiVersion"],doc["metadata"].get("namespace",contract["namespace"]),key)
        need(ident not in seen,"duplicate object")
        seen.add(ident)
        if kind not in LONG|JOBS|{"Pod","Namespace"}:
            api = doc["apiVersion"]
            admitted = {"v1":{"Service","PersistentVolumeClaim","ConfigMap","ServiceAccount","Secret"},
                        "storage.k8s.io/v1":{"StorageClass"},
                        "postgresql.cnpg.io/v1":{"Cluster"},
                        "networking.k8s.io/v1":{"NetworkPolicy"},
                        "policy/v1":{"PodDisruptionBudget"}}
            need(kind in admitted.get(api,set()),"unsupported non-workload resource")
            record = api+"/"+key
            raw = json.dumps(doc,sort_keys=True,separators=(",",":"),allow_nan=False).encode()
            need(record not in inventory and approved.get(record)==hashlib.sha256(raw).hexdigest(),
                 "unreviewed non-workload resource")
            inventory.add(record)
            if kind!="StorageClass":
                need(doc["metadata"].get("namespace",contract["namespace"])==contract["namespace"],
                     "foreign resource namespace")
                doc["metadata"]["namespace"]=contract["namespace"]
            if kind=="Service":
                service=doc["spec"]
                need(service.get("type","ClusterIP")=="ClusterIP" and not service.get("externalIPs")
                     and not any(k in service for k in ("loadBalancerIP","loadBalancerClass","externalName"))
                     and not any("nodePort" in port for port in service.get("ports",[])),
                     "service exceeds internal network profile")
            if kind=="PersistentVolumeClaim":
                claim=doc["spec"]
                need(name==pvc and claim==dict(storageClassName="proof-lrs",accessModes=["ReadWriteOnce"],
                     resources={"requests":{"storage":"32Gi"}}),"unexpected data disk")
                claims.append(name)
            if kind=="StorageClass":
                reference=yaml.safe_load(Path(__file__).with_name("storage-class.yaml").read_text())
                need(name=="proof-lrs" and all(doc.get(k)==v for k,v in reference.items() if k!="metadata"),
                     "unexpected storage class")
        if kind=="Secret":
            need(not doc.get("data") and not doc.get("stringData"),"secret payload in release")
        if kind=="Cluster" and doc["apiVersion"].startswith("postgresql.cnpg.io/"):
            cnpg+=1
            spec=doc["spec"]
            need(spec["instances"]==2 and spec["storage"]=={"storageClass":"proof-lrs","size":"32Gi"}
                 and not any(spec.get(k) for k in ("walStorage","tablespaces","managed","plugins")),"CNPG storage contract")
            need(not spec.get("imageCatalogRef"), "proof requires explicit database image")
            database_source = spec["imageName"]
            database_image = resolve(database_source, postgres=True)
            spec["imageName"] = database_image
        if kind not in LONG|JOBS|{"Pod"}:
            continue
        need(key in contract["workloads"] and key not in workloads,"unexpected workload")
        workloads.add(key)
        rule=contract["workloads"][key]
        role=rule["role"]
        need((role=="publisher") == (doc is publisher),"ambiguous publisher workload")
        if kind in LONG:
            roles.add(role)
        need(doc["metadata"].get("namespace",contract["namespace"]) == contract["namespace"],
             "workload outside proof namespace")
        doc["metadata"]["namespace"] = contract["namespace"]
        spec=doc["spec"]
        if kind=="CronJob":
            spec=spec["jobTemplate"]["spec"]
        if kind!="Pod":
            bind_labels(spec["template"].setdefault("metadata", {}))
            spec=spec["template"]["spec"]
        else:
            bind_labels(doc["metadata"])
        need(not doc["spec"].get("volumeClaimTemplates"),"unbudgeted claim template")
        for volume in spec.get("volumes",[]):
            need(not any(k in volume for k in ("ephemeral","azureDisk","csi")),"unbudgeted volume")
            if "persistentVolumeClaim" in volume:
                claim_name=volume["persistentVolumeClaim"]["claimName"]
                need(role=="relaycast" and claim_name==pvc,"unexpected mounted claim")
                relay_claims.append(claim_name)
        for container in spec.get("initContainers",[])+spec["containers"]:
            if kind == "Job" and name == "hoopdb-ping-test" and container is spec["containers"][0]:
                need(container["name"] == "psql" and len(spec["containers"]) == 1
                     and doc["metadata"].get("annotations", {}).get("helm.sh/hook") == "test",
                     "unexpected database test hook")
                ping_image = resolve(container["image"], postgres=True)
                container["image"] = ping_image
            elif (kind == "Job" and role == "migrate" and container["name"] == "wait-for-role"
                  and doc["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "hoopdb-migrate"
                  and [c["name"] for c in spec["containers"]] == ["migrate"]
                  and any(container is init for init in spec.get("initContainers", []))):
                source = container["image"]
                container["image"] = resolve(source, postgres=True)
                migration_wait_images.append((source, container["image"]))
            elif container["image"] == RELAYCAST_INDEX:
                need((kind, name, role, container["name"]) ==
                     ("Deployment", "relaycast", "relaycast", "relaycast")
                     and any(container is app for app in spec["containers"]),
                     "public Relaycast index outside its application container")
                selector = spec.setdefault("nodeSelector", {})
                for label, value in (("kubernetes.io/os", "linux"), ("kubernetes.io/arch", "amd64")):
                    need(selector.setdefault(label, value) == value, "incompatible Relaycast platform")
            else:
                container["image"]=resolve(container["image"])
        target=rule.get("sasContainer")
        if not target:
            need(role not in {"read-api","ingest-edge","search-indexer","summary","status","metadata-index"},
                 "required native worker lacks receiver")
            continue
        app,=[c for c in spec["containers"] if c["name"]==target]
        env=app.get("env",[])
        # Require candidate chart support; do not translate an account-key release.
        key_selector = re.compile(r"(?:^|_)(?:ACCOUNT_KEY|STORAGE_KEY|ACCESS_KEY_ID|SECRET_ACCESS_KEY)(?:_FILE)?$")
        need(not app.get("envFrom") and not any(key_selector.search(e["name"]) for e in env),
             "ambiguous storage credential source")
        validate_blob_endpoints(env, contract["account"])
        target_env={e["name"]:e.get("value") for e in env}
        if role in {"ingest-edge","read-api","search-indexer","publisher"}:
            need(app["image"] == resolve(contract["publisher"]["servicesImage"]), "services digest mismatch")
        if role in {"read-api","search-indexer"}:
            need(target_env.get("PIPELINE_KEY_PREFIX")=="96bulls","publication reader prefix mismatch")
        for k,v in {"LOCKER_PROVIDER":"azure","LOCKER_AZURE_ACCOUNT":contract["account"],
                    "LOCKER_BUCKET":contract["container"]}.items():
            need(target_env.get(k)==v,"storage namespace mismatch")
        pod=render(registry,app["image"],image(contract["receiver"]),contract["account"],
                   contract["container"],contract["subscription"])["spec"]
        setup=pod["initContainers"][0]
        rx, wiring=pod["containers"]
        need(contract.get("receiverResources")==rx["resources"],"unreviewed receiver capacity profile")
        permission=rule["permission"]
        need(kind == "Deployment" and role in ROLE_SAS and permission == ROLE_SAS[role],
             "incorrect SAS profile for workload role")
        rx["args"][-2]=permission
        # Native sidecar terminates with Job; initialized before main containers.
        rx["restartPolicy"]="Always"
        need(not spec.get("hostPID") and not spec.get("hostIPC") and not spec.get("hostNetwork"),
             "host namespace overlap")
        need(not spec.get("shareProcessNamespace") and not spec.get("ephemeralContainers")
             and not any("hostPath" in v for v in spec.get("volumes", [])), "unsafe pod isolation")
        for existing in spec.get("initContainers", []) + spec["containers"]:
            security = existing.get("securityContext", {})
            uid = security.get("runAsUser", spec.get("securityContext", {}).get("runAsUser"))
            need(existing["name"] not in {"receiver", "socket-directories"}
                 and not security.get("privileged")
                 and not security.get("capabilities", {}).get("add")
                 and security.get("procMount", "Default") == "Default"
                 and (existing is app or (isinstance(uid, int) and uid > 0 and uid != 2201
                      and security.get("allowPrivilegeEscalation") is False))
                 and not any(m["name"] in {"ctl", "lease"} or m["mountPath"] in {"/ctl", "/lease"}
                             for m in existing.get("volumeMounts", [])), "unverified socket isolation")
        spec["automountServiceAccountToken"]=False
        need(not any("serviceAccountToken" in s for v in spec.get("volumes",[])
                     for s in v.get("projected",{}).get("sources",[])), "projected service account token")
        ctx=spec.setdefault("securityContext",{})
        groups = {2300}
        if target_env.get("LOCKER_AZURE_AUTH") == "sas-socket":
            # The supported charts start with the nonroot application group 1000.
            groups.add(1000)
        need(ctx.get("fsGroup", 2300) in groups, "socket group mismatch")
        ctx["fsGroup"]=2300
        appctx=app.setdefault("securityContext",{})
        need(appctx.get("runAsUser",2202)==2202 and appctx.get("runAsGroup",2300)==2300,
             "incompatible app identity")
        appctx.update(wiring["securityContext"])
        socket_names = {entry["name"] for entry in wiring["env"]}
        selected = [entry for entry in env if entry["name"] in socket_names]
        if selected:
            need(sorted(selected, key=lambda e: e["name"]) == sorted(wiring["env"], key=lambda e: e["name"]),
                 "unexpected socket authentication or path")
        else:
            append_unique(app,"env",wiring["env"])
        append_unique(app,"volumeMounts",wiring["volumeMounts"])
        append_unique(spec,"volumes",pod["volumes"])
        # These long-running services use Bun with a read-only root filesystem.
        # Keep temporary files out of both the credential sockets and the image.
        if kind == "Deployment" and role in {"publisher", "read-api", "ingest-edge",
                                             "search-indexer", "summary", "status", "metadata-index"}:
            need(app["image"] == resolve(contract["publisher"]["servicesImage"]),
                 "services digest mismatch")
            scratch = "/run/tmp"
            for mount in app["volumeMounts"]:
                path = mount["mountPath"].rstrip("/")
                need(path != scratch and not scratch.startswith(path + "/")
                     and not path.startswith(scratch + "/"), "overlapping Bun scratch mount")
            for helper in spec.get("initContainers", []) + spec["containers"]:
                need(all(m["name"] != "bun-scratch" for m in helper.get("volumeMounts", [])),
                     "preexisting scratch mount")
            # Three stage-worker templates explicitly set the previous /tmp default.
            previous_tmp = {"name": "TMPDIR", "value": "/tmp"}
            if role in {"metadata-index", "summary", "status"} and previous_tmp in app["env"]:
                app["env"].remove(previous_tmp)
            append_unique(spec, "volumes", [{"name": "bun-scratch",
                          "emptyDir": {"medium": "Memory", "sizeLimit": "16Mi"}}])
            append_unique(app, "volumeMounts", [{"name": "bun-scratch", "mountPath": scratch}])
            append_unique(app, "env", [{"name": "HOME", "value": scratch},
                          {"name": "TMPDIR", "value": scratch},
                          {"name": "BUN_RUNTIME_TRANSPILER_CACHE_PATH", "value": "0"}])
        append_unique(spec,"initContainers",[setup,rx])
    need("storage.k8s.io/v1/StorageClass/proof-lrs" in inventory and inventory==set(approved) and claims==[pvc] and relay_claims==[pvc],"incomplete storage or resource inventory")
    need(all(pair == (database_source, database_image) for pair in migration_wait_images),
         "migration init image differs from Cluster")
    need(ping_image is None or ping_image == database_image, "database test image differs from Cluster")
    expected=REQUIRED|set(contract["extraRequiredRoles"])
    if contract["relayAuthEnabled"]:
        expected.add("relayauth")
    need(("relayauth" in roles)==contract["relayAuthEnabled"],"RelayAuth scope mismatch")
    need(workloads==set(contract["workloads"]) and expected<=roles and cnpg==1,"incomplete release inventory")
    return docs


def run(config):
    base=config.resolve().parent
    contract=json.loads(config.read_text())
    checked(base,contract["migrationLedger"])
    docs=[]
    with tempfile.TemporaryDirectory() as tmp:
        for i,release in enumerate(contract["releases"]):
            archive=Path(tmp)/f"chart-{i}.tgz"
            archive.write_bytes(checked(base,release["chart"]))
            need(re.fullmatch(r"[a-z0-9](?:[-a-z0-9]{0,51}[a-z0-9])?",release["name"]),
                 "invalid Helm release name")
            cmd=["helm","template",release["name"],str(archive),"--namespace",contract["namespace"],
                 "--kube-version","1.35.9"]
            for j,value in enumerate(release["values"]):
                file=Path(tmp)/f"values-{i}-{j}.yaml"
                file.write_bytes(checked(base,value))
                cmd.extend(["-f",str(file)])
            result=subprocess.run(cmd,capture_output=True,timeout=120)
            if result.returncode:
                # Helm can include complete values or rendered manifests in errors.
                message=result.stderr.lower()
                category=next((label for marker,label in (
                    (b"dependencies","chart dependency"),(b"schema","values schema"),
                    (b"yaml","YAML decoding"),(b"template","chart template"))
                    if marker in message),"Helm execution")
                raise ValueError(f"release {release['name']} failed ({category}, exit {result.returncode})")
            docs.extend(obj for obj in yaml.safe_load_all(result.stdout) if obj)
    return assemble(docs,contract)


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("contract",type=Path)
    print(yaml.safe_dump_all(run(parser.parse_args().contract),sort_keys=False))
