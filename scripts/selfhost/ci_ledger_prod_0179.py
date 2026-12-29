"""One fixed production ledger observation using the protected apply project."""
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

MODE = "prod-ledger-preflight"
LOG_RECEIPT = "Fixed production ledger observation passed. No retry or promotion is authorized.\n"
KIND = "control-fixed-prod-ledger-0179-v1"
RUNNER_SHA = "627c8c0ad39384a44a563977d8a83cee2f5c4aa27e1bc497a8ecc247c215c454"
SQL_SHA = "754c2d0f1d088f7def04f4f7a2ab7ca818ae63d3b56cbb4aa1570ae989f96be1"
TARGET = {
    "account_sha256": "16fa78b74f120d38ea48a028ef9b0b5229a5881122632e8c24fcc848ac20a210",
    "region": "us-west-2",
    "database_host_sha256": "34e352584eea6899dd1e754072cac5b607e75c405cf22d3229c0714b16847321",
    "database": "relaycontrol", "database_port": 5432,
    "baseline_source_sha": "256643b2e505a43e1d746ed01d30f221f56842da",
    "candidate_source_sha": "62c46941322012c19ebfc611b0644a43b5e4665d",
    "sql_sha256": SQL_SHA, "expected_baseline": 167, "expected_transition": 4,
    "image": "ghcr.io/agentworkforce/relay-control@sha256:1e8067526d8ea4415a955ff8ad63cb660185b04b371cfc9bf9cf29bf6a2e58bf",
}
POLICIES = {
    "preflight": {
        "job_name": "relay-control-prod-ledger-preflight-627c8c0ad3",
        "job_sha256": "759765c044268b2d8f97d4b2d5dd196d2443d5040994a265d679c58472c78524"
    },
    "reconciliation": {
        "job_name": "relay-control-prod-ledger-reconcile-627c8c0ad3",
        "job_sha256": "982306b823d03351896acb085e7e7791ee4e10f455c16b2e4e4b60d87a31d6b8"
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
    t.require(purpose in POLICIES, "ledger_purpose")
    return {"version": 1, "kind": KIND, "purpose": purpose, "runner_sha256": RUNNER_SHA,
            **TARGET, **resources, **POLICIES[purpose]}


def validate(directory, job_path=None):
    manifest = t.read_json(directory / "diagnostic.json")
    purpose = manifest.get("purpose")
    t.require(manifest == descriptor(purpose, manifest), "ledger_descriptor")
    path = job_path or directory / "job.json"
    t.require(path.is_file() and not path.is_symlink(), "ledger_job_regular")
    data = path.read_bytes()
    if job_path:
        # Only these three already pinned fields come from the private descriptor.
        template = json.loads(data)
        template["metadata"]["namespace"] = manifest["namespace"]
        volumes = template["spec"]["template"]["spec"]["volumes"]
        volumes[0]["secret"]["secretName"] = manifest["secret"]
        volumes[1]["configMap"]["name"] = manifest["ca"]
        data = (json.dumps(template, indent=2) + "\n").encode()
    t.require(hashlib.sha256(data).hexdigest() == POLICIES[purpose]["job_sha256"], "ledger_job_digest")
    job = json.loads(data)
    t.require(job["metadata"]["name"] == manifest["job_name"] and
              job["metadata"]["namespace"] == manifest["namespace"], "ledger_job_identity")
    command = job["spec"]["template"]["spec"]["containers"][0]["command"]
    t.require(command[:2] == ["node", "-e"] and len(command) == 3 and
              hashlib.sha256(command[2].encode()).hexdigest() == RUNNER_SHA, "ledger_runner")
    return manifest, job


def valid_result(value, purpose):
    t.require(purpose in POLICIES, "ledger_purpose")
    t.require(value.get("check") == "control_ledger_reconciliation" and
              all(value.get(k) is True for k in
                  ("ok", "target_match", "tls_verified", "primary_pg17", "read_only",
                   "classification_only", "new_names_exact_match")), "ledger_result")
    t.require(value.get("sql_sha256") == SQL_SHA, "ledger_result_sql")
    for k in ("baseline_matches", "pending_count", "new_matches", "unexpected_states"):
        t.require(type(value.get(k)) is int, "ledger_result_count")
    t.require(value["baseline_matches"] == 167 and value["unexpected_states"] == 0 and
              value.get("retry_authorized") is False and
              value.get("api_promotion_authorized") is False, "ledger_result_scope")
    completion = value.get("completion")
    t.require(completion in ("not_applied", "fully_applied"), "ledger_completion")
    t.require((value["pending_count"], value["new_matches"]) ==
              ((4, 0) if completion == "not_applied" else (0, 4)), "ledger_membership")
    # A successful postflight classification can never satisfy preflight.
    t.require(purpose != "preflight" or completion == "not_applied", "preflight_pending_only")
    return {k: value[k] for k in (
        "check", "ok", "target_match", "tls_verified", "primary_pg17", "read_only",
        "classification_only", "sql_sha256", "completion", "baseline_matches", "pending_count",
        "new_matches", "new_names_exact_match", "unexpected_states", "retry_authorized",
        "api_promotion_authorized")}


def bundle(directory, tools, destination):
    require(not directory.is_symlink(), "directory_link")
    purpose = t.read_json(directory / "diagnostic.json").get("purpose")
    t.require(purpose in POLICIES, "ledger_purpose")
    t.require(directory.name == purpose, "ledger_directory_purpose")
    canonical = tools / ("scripts/selfhost/ledger-prod-0179/" + purpose + ".job.json")
    manifest, job = validate(directory, canonical)
    contents = {
        "env/diagnostic.json": (json.dumps(manifest, indent=2) + "\n").encode(),
        "env/job.json": (json.dumps(job, indent=2) + "\n").encode(),
        "infra/scripts/selfhost/ci-deploy.sh":
            (tools / "scripts/selfhost/ledger-prod-preflight-entry.sh").read_bytes(),
        "infra/scripts/selfhost/ci_ledger_preflight.py":
            (tools / "scripts/selfhost/ci_ledger_prod_0179.py").read_bytes(),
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
    kube(ns, "wait", "--for=condition=Complete", "job/" + name, "--timeout=65s", timeout=70)
    actual = json.loads(kube(ns, "get", "job", name, "-o", "json"))
    require(actual["metadata"]["uid"] == uid and actual["status"].get("succeeded") == 1
            and actual["status"].get("failed", 0) == 0, "job_completion")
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
    mark("probe_result")
    output = kube(ns, "logs", pods[0]["metadata"]["name"], "-c",
                  job["spec"]["template"]["spec"]["containers"][0]["name"])
    require(len(output) < 8192, "probe_output_limit")
    result = valid_result(json.loads(output), manifest["purpose"])
    mark("metadata_after")
    after = {"secret": metadata(manifest, "secret"),
             "ca": metadata(manifest, "configmap")}
    require(before == after, "inputs_changed_invalidate")
    # Metadata stability is conditional on no rotation; it cannot prove a
    # projected volume's exact revision during a concurrent rotation.
    report = {"kind": KIND, "ok": True, "job_uid": uid, "inputs": after, "diagnostic": manifest,
              "probe": result, "input_stability_observed": True,
              "rotation_invalidates": True, "future_migration_authorized": False,
              "cleanup": "Job TTL 300s; no manual deletion or retry"}
    return report


def verify_report(directory, report_directory):
    manifest = t.read_json(directory / "diagnostic.json")
    t.require(manifest == descriptor(manifest.get("purpose"), manifest), "ledger_descriptor")
    return t.verify_fixed_report(directory, report_directory, KIND,
                                 lambda v: valid_result(v, manifest["purpose"]),
                                 "ledger-preflight.json", LOG_RECEIPT)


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
            verify_report(args.directory, args.report_directory)
        else:
            if os.environ.get("MODE") == MODE:
                progress = t.Progress(Path(os.environ["REPORT_DIR"]), kind=KIND, prefix="ledger-preflight")
            report = run(args.root, progress)
            directory = Path(os.environ["REPORT_DIR"])
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "ledger-preflight.json").write_text(json.dumps(report, indent=2) + "\n")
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
