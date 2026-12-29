"""One fixed production connection identity check using the protected apply project."""
import argparse
from contextlib import contextmanager
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tarfile
import urllib.request

import ci_connection_preflight as t
from ci_connection_preflight import admitted_pod, kube, require, NoRedirect

MODE = "prod-connection-preflight"
LOG_RECEIPT = "Fixed production connection identity check passed. No retry or promotion is authorized.\n"
KIND = "control-fixed-prod-connection-v1"
RUNNER_SHA = "1a32292cdf46c34561cd86688c4be1d04643ad3aaefdad2b6e5a1bd354c91427"
FAILURES = frozenset("""
    driver_load credential_mount ca_mount ca_format uri_format target_mismatch connect dns network
    timeout authentication database tls identity_query identity_mismatch read_only primary
    server_version disconnect
""".split())
TARGET = {
    "account_sha256": "16fa78b74f120d38ea48a028ef9b0b5229a5881122632e8c24fcc848ac20a210",
    "region": "us-west-2",
    "database_host_sha256": "34e352584eea6899dd1e754072cac5b607e75c405cf22d3229c0714b16847321",
    "database": "relaycontrol", "database_port": 5432,
    "image": "ghcr.io/agentworkforce/relay-control@sha256:1e8067526d8ea4415a955ff8ad63cb660185b04b371cfc9bf9cf29bf6a2e58bf",
}
POLICIES = {
    "preflight": {
        "job_name": "relay-control-prod-connection-v1",
        "job_sha256": "4bfedc681d0d82eef10e5e70d6fe621abac5e1a1a65c2f35e03a7e95260af6c4"
    }
}


# Bind the private site names before interpolating them into any Job or URL.
RESOURCE_SHA = "f32d2fd6ad8bb30a9d16586ecc70a066fe58e311dc33a82db75799660dcf7f9b"
BUILD_SHA = "324081d0b2e1772f1fb3451865d2a7861d310c139238ec530133b90ceea5b6d8"


def pin(expected, *values):
    require(all(isinstance(v, str) and re.fullmatch("[a-z0-9-]+", v) for v in values), "resource_name")
    data = json.dumps(values, separators=(",", ":")).encode()
    require(hashlib.sha256(data).hexdigest() == expected, "resource_binding")


def descriptor(purpose, source):
    resources = {key: source.get(key) for key in ("namespace", "secret", "ca")}
    pin(RESOURCE_SHA, *resources.values())
    t.require(purpose in POLICIES, "connection_purpose")
    return {"version": 1, "kind": KIND, "purpose": purpose, "runner_sha256": RUNNER_SHA,
            **TARGET, **resources, **POLICIES[purpose]}


def validate(directory, job_path=None):
    manifest = t.read_json(directory / "diagnostic.json")
    purpose = manifest.get("purpose")
    t.require(type(manifest["version"]) is int and type(manifest["database_port"]) is int and
              manifest == descriptor(purpose, manifest), "connection_descriptor")
    path = job_path or directory / "job.json"
    t.require(path.is_file() and not path.is_symlink(), "connection_job_regular")
    data = path.read_bytes()
    if job_path:
        # Only these three already pinned fields come from the private descriptor.
        template = json.loads(data)
        template["metadata"]["namespace"] = manifest["namespace"]
        volumes = template["spec"]["template"]["spec"]["volumes"]
        volumes[0]["secret"]["secretName"] = manifest["secret"]
        volumes[1]["configMap"]["name"] = manifest["ca"]
        data = (json.dumps(template, indent=2) + "\n").encode()
    t.require(hashlib.sha256(data).hexdigest() == POLICIES[purpose]["job_sha256"], "connection_job_digest")
    job = json.loads(data)
    t.require(job["metadata"]["name"] == manifest["job_name"] and
              job["metadata"]["namespace"] == manifest["namespace"], "connection_job_identity")
    command = job["spec"]["template"]["spec"]["containers"][0]["command"]
    t.require(command[:2] == ["node", "-e"] and len(command) == 3 and
              hashlib.sha256(command[2].encode()).hexdigest() == RUNNER_SHA, "connection_runner")
    return manifest, job


def valid_result(value, success=True):
    stage = value.get("stage")
    require(stage == "complete" if success else stage in FAILURES, "stage")
    expected = {"check": "control_connection", "ok": success, "stage": stage,
                "retry_authorized": False, "api_promotion_authorized": False}
    require(value == expected and all(value[k] is expected[k] for k in
            ("ok", "retry_authorized", "api_promotion_authorized")), "probe_shape")
    return expected


def bundle(directory, tools, destination):
    require(not directory.is_symlink(), "directory_link")
    purpose = t.read_json(directory / "diagnostic.json").get("purpose")
    t.require(purpose in POLICIES, "connection_purpose")
    t.require(directory.name == purpose, "connection_directory_purpose")
    canonical = tools / ("scripts/selfhost/connection-prod/" + purpose + ".job.json")
    manifest, job = validate(directory, canonical)
    require(canonical.with_name("probe.cjs").read_text() ==
            job["spec"]["template"]["spec"]["containers"][0]["command"][2], "source_mismatch")
    contents = {
        "env/diagnostic.json": (json.dumps(manifest, indent=2) + "\n").encode(),
        "env/job.json": (json.dumps(job, indent=2) + "\n").encode(),
        "infra/scripts/selfhost/ci-deploy.sh":
            (tools / "scripts/selfhost/connection-prod-entry.sh").read_bytes(),
        "infra/scripts/selfhost/ci_connection_prod.py":
            (tools / "scripts/selfhost/ci_connection_prod.py").read_bytes(),
        "infra/scripts/selfhost/ci_connection_preflight.py":
            (tools / "scripts/selfhost/ci_connection_preflight.py").read_bytes(),
    }
    with destination.open("wb") as output:
        with gzip.GzipFile(fileobj=output, mode="wb", mtime=0, filename="") as compressed:
            with tarfile.open(fileobj=compressed, mode="w", format=tarfile.GNU_FORMAT) as archive:
                for name, data in sorted(contents.items()):
                    info = tarfile.TarInfo(name)
                    info.size, info.mode, info.mtime = len(data), 0o644, 0
                    archive.addfile(info, io.BytesIO(data))
    return hashlib.sha256(destination.read_bytes()).hexdigest()


@contextmanager
def metadata_proxy(manifest):
    ns, secret, ca = (manifest[k] for k in ("namespace", "secret", "ca"))
    pin(RESOURCE_SHA, ns, secret, ca)
    # Let kubectl retain/authenticate its own credentials. No kubeconfig token
    # extraction, credential output or general proxy service is needed.
    process = subprocess.Popen([
        "kubectl", "proxy", "--address=127.0.0.1", "--port=0",
        "--accept-hosts=^127[.]0[.]0[.]1$",
        f"--accept-paths=^/api/v1/namespaces/{ns}/(secrets/{secret}|configmaps/{ca})$",
        "--reject-methods=POST,PUT,PATCH,DELETE"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        ready, _, _ = select.select([process.stdout], [], [], 5)
        require(ready, "metadata_proxy_start")
        line = os.read(process.stdout.fileno(), 256).decode().strip()
        match = re.fullmatch(r"Starting to serve on 127[.]0[.]0[.]1:([0-9]{1,5})", line)
        require(match and 0 < int(match[1]) <= 65535, "metadata_proxy_address")
        yield "http://127.0.0.1:" + match[1]
    finally:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=3)
        process.stdout.close()


def metadata(manifest, kind):
    require(kind in ("secret", "configmap"), "metadata_kind")
    namespace = manifest["namespace"]
    name = manifest["secret" if kind == "secret" else "ca"]
    pin(RESOURCE_SHA, namespace, manifest["secret"], manifest["ca"])
    plural = {"secret": "secrets", "configmap": "configmaps"}[kind]
    with metadata_proxy(manifest) as origin:
        request = urllib.request.Request(
            origin + "/api/v1/namespaces/" + namespace + "/" + plural + "/" + name,
            headers={"Accept": "application/json;as=PartialObjectMetadata;g=meta.k8s.io;v=v1"})
        # No full-object fallback, redirect or process HTTP proxy. An API server
        # that does not support PartialObjectMetadata must fail this diagnostic.
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        with opener.open(request, timeout=5) as response:
            require(response.status == 200, "metadata_status")
            raw = response.read(65537)
            require(len(raw) <= 65536, "metadata_size")
            value = json.loads(raw)
    require(set(value) == {"kind", "apiVersion", "metadata"} and
            value.get("kind") == "PartialObjectMetadata" and
            value.get("apiVersion") == "meta.k8s.io/v1", "metadata_only_response")
    obj = value["metadata"]
    require(obj.get("namespace") == namespace and obj.get("name") == name, "metadata_identity")
    require(all(isinstance(obj.get(k), str) and re.fullmatch(r"[A-Za-z0-9-]+", obj[k])
                for k in ("uid", "resourceVersion")), "resource_metadata")
    # Never retain annotations, labels, managed fields or any other body field.
    return {k: obj[k] for k in ("uid", "resourceVersion")}


def verify_build(manifest):
    # The reviewed buildspec creates the current context with aws eks update-kubeconfig.
    build, cluster = os.environ.get("CI_DEPLOY_NAME"), os.environ.get("CI_DEPLOY_CLUSTER")
    pin(BUILD_SHA, build, cluster)
    require(os.environ.get("CI_DEPLOY_PROJECT_MODE") == "apply" and
            os.environ.get("AWS_DEFAULT_REGION") == manifest["region"], "build_target")
    identity = json.loads(t.invoke(["aws", "sts", "get-caller-identity", "--output", "json"]))
    account = identity["Account"]
    require(re.fullmatch("[0-9]{12}", account) and
            hashlib.sha256(account.encode()).hexdigest() == manifest["account_sha256"], "effective_account")
    role = f"arn:aws:sts::{account}:assumed-role/{build}-build-apply/"
    require(identity["Arn"].startswith(role), "effective_build_role")
    expected = f"arn:aws:eks:{manifest['region']}:{account}:cluster/{cluster}"
    require(t.invoke(["kubectl", "config", "current-context"]).decode().strip() == expected, "cluster")
    require(os.environ.get("CI_DEPLOY_BUCKET") == build + "-" + account, "build_bucket")


def run(root, progress=None):
    require(os.environ.get("MODE") == MODE, "explicit_mode_required")
    mark = progress or (lambda *args, **kwargs: None)
    mark("inputs")
    manifest, job = validate(root / "env")
    ns, name = manifest["namespace"], manifest["job_name"]
    mark("aws_identity", job_name=name)
    verify_build(manifest)
    mark("metadata_before")
    before = {"secret": metadata(manifest, "secret"),
              "ca": metadata(manifest, "configmap")}
    mark("existing_job")
    existing = kube(ns, "get", "job", name, "--ignore-not-found", "-o", "name")
    require(not existing.strip(), "job_exists_no_retry")
    # Exactly one create. An ambiguous response is failure, never retried.
    mark("create", job_create_attempted=True)
    created = json.loads(kube(ns, "create", "-f", "-", "-o", "json",
                             data=(root / "env/job.json").read_bytes()))
    uid = created["metadata"]["uid"]
    mark("created", job_uid=uid)
    mark("completion")
    # A failed Job never satisfies Complete. Inspect the original UID even
    # when wait times out, while the 300-second TTL still preserves the pod.
    try:
        kube(ns, "wait", "--for=condition=Complete", "job/" + name, "--timeout=65s", timeout=70)
    except (ValueError, subprocess.TimeoutExpired):
        pass
    actual = json.loads(kube(ns, "get", "job", name, "-o", "json"))
    status = actual["status"]
    succeeded = (status.get("succeeded", 0), status.get("failed", 0)) == (1, 0)
    condition = "Complete" if succeeded else "Failed"
    require(actual["metadata"]["uid"] == uid and not status.get("active") and
            (succeeded or (status.get("succeeded", 0), status.get("failed", 0)) == (0, 1)) and
            any(c.get("type") == condition and c.get("status") == "True"
                for c in status["conditions"]), "job_completion")
    require(actual["metadata"].get("name") == name and
            actual["metadata"].get("namespace") == ns and
            all(actual["spec"].get(k) == job["spec"][k] for k in
                ("backoffLimit", "activeDeadlineSeconds", "ttlSecondsAfterFinished")),
            "admitted_job_budget")
    mark("admission")
    pods = json.loads(kube(ns, "get", "pods", "-l", "batch.kubernetes.io/controller-uid=" + uid,
                          "-o", "json")).get("items", [])
    require(len(pods) == 1, "pod_count")
    admitted_pod(job, pods[0], uid)
    pod = pods[0]
    require(pod["metadata"]["namespace"] == ns and
            pod["status"]["phase"] == ("Succeeded" if succeeded else "Failed"), "pod_phase")
    container, = pod["status"]["containerStatuses"]
    require(container["name"] == "connection-check" and container["restartCount"] == 0 and
            container["state"]["terminated"]["exitCode"] == (0 if succeeded else 1), "container_status")
    mark("probe_result")
    output = kube(ns, "logs", pods[0]["metadata"]["name"], "-c",
                  job["spec"]["template"]["spec"]["containers"][0]["name"])
    require(len(output) < 8192, "probe_output_limit")
    result = valid_result(json.loads(output), succeeded)
    if not succeeded and progress:
        progress.value["probe_stage"] = result["stage"]
        progress.save()
    mark("metadata_after")
    after = {"secret": metadata(manifest, "secret"),
             "ca": metadata(manifest, "configmap")}
    require(before == after, "inputs_changed_invalidate")
    if not succeeded:
        # Record a confirmed comparison only after both metadata reads match.
        # An interrupted read, rotation or comparison failure stays inconclusive.
        if progress:
            progress.value["metadata_revalidated"] = True
        mark("probe_result")
        raise ValueError("failed_connection")
    # Metadata stability is conditional on no rotation; it cannot prove a
    # projected volume's exact revision during a concurrent rotation.
    report = {"kind": KIND, "ok": True, "job_uid": uid, "inputs": after, "diagnostic": manifest,
              "probe": result, "input_stability_observed": True,
              "rotation_invalidates": True, "future_migration_authorized": False,
              "cleanup": "Job TTL 300s; no manual deletion or retry"}
    return report


def verify_report(directory, report_directory):
    manifest = t.read_json(directory / "diagnostic.json")
    t.require(manifest == descriptor(manifest.get("purpose"), manifest), "connection_descriptor")
    return t.verify_fixed_report(directory, report_directory, KIND,
                                 valid_result,
                                 "connection-preflight.json", LOG_RECEIPT)


def receipt(directory, report_directory):
    # Only these enums and a Kubernetes UID reach the Actions artifact.
    state = t.read_json(report_directory / "connection-preflight-progress.json")
    require(state["kind"] == KIND and state["stage"] in t.STAGES and
            state["outcome"] in ("completed", "failed"), "progress")
    ok = state["outcome"] == "completed"
    uid = state.get("job_uid")
    require(uid is None or re.fullmatch("[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", uid), "uid")
    if ok:
        verify_report(directory, report_directory)
        require(state["stage"] == "completed" and uid and
                uid == t.read_json(report_directory / "connection-preflight.json")["job_uid"], "uid_match")
    stage = "complete" if ok else state.get("probe_stage", "unclassified")
    require(ok or stage in FAILURES or stage == "unclassified", "unknown_stage")
    confirmed = ok or (state["stage"] == "probe_result" and stage in FAILURES and
                       state.get("metadata_revalidated") is True)
    safe = {"kind": KIND, "ok": ok, "metadata_revalidated": confirmed, "job_uid": uid, "controller_stage": state["stage"],
            "probe_stage": stage, "retry_authorized": False, "future_migration_authorized": False}
    data = json.dumps(safe)
    (report_directory.parent / "connection-receipt.json").write_text(data + "\n")
    print(data)
    require(ok, "diagnostic_failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    make = commands.add_parser("bundle")
    make.add_argument("directory", type=Path)
    make.add_argument("tools", type=Path)
    make.add_argument("destination", type=Path)
    execute = commands.add_parser("run")
    execute.add_argument("root", type=Path)
    verify = commands.add_parser("verify-report")
    verify.add_argument("directory", type=Path)
    verify.add_argument("report_directory", type=Path)
    args = parser.parse_args()
    progress = None
    try:
        if args.command == "bundle":
            print(bundle(args.directory, args.tools, args.destination))
        elif args.command == "verify-report":
            receipt(args.directory, args.report_directory)
        else:
            if os.environ.get("MODE") == MODE:
                progress = t.Progress(Path(os.environ["REPORT_DIR"]), kind=KIND, prefix="connection-preflight")
            report = run(args.root, progress)
            directory = Path(os.environ["REPORT_DIR"])
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "connection-preflight.json").write_text(json.dumps(report, indent=2) + "\n")
            (directory / "log.txt").write_text(LOG_RECEIPT)
            if progress:
                progress("completed")
            print(json.dumps({"kind": KIND, "ok": True, "retry_authorized": False}))
    except Exception:
        if progress:
            try:
                progress.failed()
            except Exception:
                pass
        print(json.dumps({"kind": KIND, "ok": False, "reason": "diagnostic_failed",
                          "no_retry": True}), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
