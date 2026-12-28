#!/usr/bin/env python3
"""Fixed connection-probe transport. No deployment, DDL, snapshot or retry path."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile

KIND = "control-effective-migration-connection-v1"
SHA = re.compile(r"[a-f0-9]{64}")
RESULT_FLAGS = (
    "normal_cli_full_uri_used", "exact_pool_options", "effective_target_matches",
    "verified_tls", "direct_endpoint_dns_matches_peer", "server_address_matches_peer",
    "primary_pg17", "user_matches_uri", "backend_same_across_observed_phases",
    "read_only_observed",
)


def require(condition, category):
    if not condition:
        raise ValueError(category)


def read_json(path):
    require(path.is_file() and not path.is_symlink(), "input_not_regular")
    return json.loads(path.read_text())


def validate(directory, job_path=None):
    """Bind the caller's descriptor to the pinned tools checkout's fixed Job."""
    manifest = read_json(directory / "diagnostic.json")
    expected = {
        "version", "kind", "namespace", "job_name", "job_sha256", "runner_sha256",
        "image", "secret", "ca", "account", "region", "database_instance",
        "database_host", "database_port",
    }
    require(set(manifest) == expected, "manifest_shape")
    require(manifest["version"] == 1 and manifest["kind"] == KIND, "diagnostic_kind")
    for name in ("job_sha256", "runner_sha256"):
        require(isinstance(manifest[name], str) and SHA.fullmatch(manifest[name]), "manifest_digest")
    # This first diagnostic is intentionally limited to public staging.
    require(manifest["namespace"] == "agent-relay-staging", "namespace")
    require(manifest["account"] == "299324001577" and manifest["region"] == "us-west-2", "account")
    require(manifest["secret"] == "agent-relay-staging" and manifest["ca"] == "rds-ca", "references")
    require(manifest["database_instance"] == "agent-relay-staging-pg", "database_instance")
    require(manifest["database_host"] == "agent-relay-staging-pg.clu8a8gkemp8.us-west-2.rds.amazonaws.com"
            and manifest["database_port"] == 5432, "database_endpoint")
    job_path = job_path or directory / "job.json"
    require(job_path.is_file() and not job_path.is_symlink(), "job_not_regular")
    payload = job_path.read_bytes()
    require(hashlib.sha256(payload).hexdigest() == manifest["job_sha256"], "job_digest")
    job = json.loads(payload)
    require(job["apiVersion"] == "batch/v1" and job["kind"] == "Job", "job_kind")
    require(job["metadata"]["namespace"] == manifest["namespace"] and
            job["metadata"]["name"] == manifest["job_name"] ==
            "relay-control-connection-check-" + manifest["runner_sha256"][:10], "job_identity")
    spec = job["spec"]
    require(spec["backoffLimit"] == 0 and spec["activeDeadlineSeconds"] == 45
            and spec["ttlSecondsAfterFinished"] == 300, "job_budget")
    pod = spec["template"]["spec"]
    require(pod["restartPolicy"] == "Never" and pod["automountServiceAccountToken"] is False,
            "pod_policy")
    require(not pod.get("initContainers") and len(pod["containers"]) == 1, "container_count")
    container = pod["containers"][0]
    require(container["name"] == "connection-check" and container["image"] == manifest["image"],
            "container_identity")
    require(re.fullmatch(r"ghcr.io/agentworkforce/relay-control@sha256:[a-f0-9]{64}",
                         manifest["image"]), "immutable_image")
    command = container["command"]
    require(len(command) == 3 and command[:2] == ["node", "-e"] and
            hashlib.sha256(command[2].encode()).hexdigest() == manifest["runner_sha256"], "runner_digest")
    require(container["env"] == [
        {"name": "DATABASE_MIGRATIONS_URL_FILE",
         "value": "/var/run/agent-relay/secrets/database-migrations-url"},
        {"name": "NODE_EXTRA_CA_CERTS", "value": "/etc/postgres-ca/ca.crt"}], "pg_environment")
    require(not container.get("envFrom"), "extra_environment")
    require(container["securityContext"] == {
        "allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
        "capabilities": {"drop": ["ALL"]}}, "container_security")
    require(pod["securityContext"] == {
        "runAsUser": 1000, "runAsGroup": 1000, "fsGroup": 1000, "runAsNonRoot": True,
        "seccompProfile": {"type": "RuntimeDefault"}}, "pod_security")
    require(container["resources"]["limits"] == {"cpu": "250m", "memory": "128Mi"}, "limits")
    require(container["volumeMounts"] == [
        {"name": "database", "mountPath": "/var/run/agent-relay/secrets", "readOnly": True},
        {"name": "postgres-ca", "mountPath": "/etc/postgres-ca", "readOnly": True}], "mounts")
    require(pod["volumes"] == [
        {"name": "database", "secret": {"secretName": manifest["secret"], "defaultMode": 288,
         "items": [{"key": "database-migrations-url", "path": "database-migrations-url"}]}},
        {"name": "postgres-ca", "configMap": {"name": manifest["ca"],
         "items": [{"key": "ca.crt", "path": "ca.crt"}]}}], "volumes")
    return manifest, job


def bundle(directory, tools, destination):
    canonical = tools / "scripts/selfhost/connection-preflight/control095.job.json"
    validate(directory, canonical)
    contents = {
        "env/diagnostic.json": (directory / "diagnostic.json").read_bytes(),
        "env/job.json": canonical.read_bytes(),
        "infra/scripts/selfhost/ci-deploy.sh":
            (tools / "scripts/selfhost/connection-preflight-entry.sh").read_bytes(),
        "infra/scripts/selfhost/ci_connection_preflight.py":
            (tools / "scripts/selfhost/ci_connection_preflight.py").read_bytes(),
    }
    # Only these four files: no chart, migration, deploy, snapshot or rollback code.
    with destination.open("wb") as output:
        with gzip.GzipFile(fileobj=output, mode="wb", mtime=0, filename="") as compressed:
            with tarfile.open(fileobj=compressed, mode="w", format=tarfile.GNU_FORMAT) as archive:
                for name, data in sorted(contents.items()):
                    info = tarfile.TarInfo(name)
                    info.size, info.mode, info.mtime = len(data), 0o644, 0
                    archive.addfile(info, io.BytesIO(data))
    return hashlib.sha256(destination.read_bytes()).hexdigest()


def invoke(args, *, data=None, timeout=20):
    """Never echo stderr, arguments, raw object bodies or credentials."""
    result = subprocess.run(args, input=data, capture_output=True, timeout=timeout, check=False)
    require(result.returncode == 0, "command_failed")
    return result.stdout


def kube(namespace, *args, **kwargs):
    return invoke(["kubectl", "-n", namespace, *args], **kwargs)


def metadata(namespace, kind, name):
    raw = kube(namespace, "get", kind, name, "-o",
               'jsonpath={.metadata.uid}{" "}{.metadata.resourceVersion}')
    parts = raw.decode().split()
    require(len(parts) == 2 and all(re.fullmatch(r"[A-Za-z0-9-]+", p) for p in parts),
            "resource_metadata")
    return {"uid": parts[0], "resourceVersion": parts[1]}


def admitted_pod(job, pod, uid):
    expected = job["spec"]["template"]["spec"]
    actual = pod["spec"]
    require(any(r.get("kind") == "Job" and r.get("uid") == uid and
                r.get("controller") is True for r in pod["metadata"].get("ownerReferences", [])),
            "pod_owner")
    require(actual.get("automountServiceAccountToken") is False and
            actual.get("restartPolicy") == "Never" and
            not actual.get("initContainers") and len(actual["containers"]) == 1, "admitted_policy")
    for field in ("command", "image", "name", "env", "volumeMounts", "securityContext", "resources"):
        require(actual["containers"][0].get(field) == expected["containers"][0].get(field),
                "admitted_container")
    require(not actual["containers"][0].get("envFrom"), "admitted_environment")
    require(actual["volumes"] == expected["volumes"], "admitted_volumes")
    # Admission may add other defaults; the reviewed restrictions must survive.
    require(all(actual["securityContext"].get(k) == v
                for k, v in expected["securityContext"].items()), "admitted_security")


def valid_result(value):
    require(value.get("check") == "control095_effective_connection" and value.get("ok") is True,
            "probe_refused")
    require(all(value.get(k) is True for k in RESULT_FLAGS), "probe_incomplete")
    require(value.get("migration_timeouts_ms") and
            set(value["migration_timeouts_ms"]) == {"lock_timeout", "statement_timeout", "transaction_timeout"},
            "timeout_shape")
    for key, ceiling in (("lock_timeout", 1000), ("statement_timeout", 10000),
                         ("transaction_timeout", 30000)):
        number = value["migration_timeouts_ms"][key]
        require(type(number) is int and 0 < number <= ceiling, "timeout_bounds")
    require(all(value.get(k) is False for k in
                ("ddl_executed", "advisory_lock_requested", "ledger_read", "apply_authorized")),
            "probe_scope")
    return {k: value[k] for k in ("check", "ok", *RESULT_FLAGS, "migration_timeouts_ms")}


def run(root):
    # Reject the apply project's default before reading inputs or invoking tools.
    require(os.environ.get("MODE") == "connection-preflight", "explicit_mode_required")
    manifest, job = validate(root / "env")
    ns, name = manifest["namespace"], manifest["job_name"]
    account = invoke(["aws", "sts", "get-caller-identity", "--query", "Account", "--output", "text"])
    require(account.decode().strip() == manifest["account"], "effective_account")
    database = json.loads(invoke([
        "aws", "rds", "describe-db-instances", "--region", manifest["region"],
        "--db-instance-identifier", manifest["database_instance"], "--output", "json"]))
    instances = database.get("DBInstances", [])
    require(len(instances) == 1 and instances[0]["Endpoint"]["Address"] == manifest["database_host"]
            and instances[0]["Endpoint"]["Port"] == manifest["database_port"]
            and instances[0]["Engine"] == "postgres" and
            instances[0]["EngineVersion"].startswith("17.") and
            instances[0]["DBInstanceStatus"] == "available", "direct_instance")
    before = {"secret": metadata(ns, "secret", manifest["secret"]),
              "ca": metadata(ns, "configmap", manifest["ca"])}
    existing = kube(ns, "get", "job", name, "--ignore-not-found", "-o", "name")
    require(not existing.strip(), "job_exists_no_retry")
    # Exactly one create. An ambiguous response is failure, never retried.
    created = json.loads(kube(ns, "create", "-f", "-", "-o", "json",
                             data=(root / "env/job.json").read_bytes()))
    uid = created["metadata"]["uid"]
    kube(ns, "wait", "--for=condition=Complete", "job/" + name, "--timeout=65s", timeout=70)
    actual = json.loads(kube(ns, "get", "job", name, "-o", "json"))
    require(actual["metadata"]["uid"] == uid and actual["status"].get("succeeded") == 1
            and actual["status"].get("failed", 0) == 0, "job_completion")
    require(actual["metadata"].get("name") == name and
            actual["metadata"].get("namespace") == ns and
            all(actual["spec"].get(k) == job["spec"][k] for k in
                ("backoffLimit", "activeDeadlineSeconds", "ttlSecondsAfterFinished")),
            "admitted_job_budget")
    pods = json.loads(kube(ns, "get", "pods", "-l", "batch.kubernetes.io/controller-uid=" + uid,
                          "-o", "json")).get("items", [])
    require(len(pods) == 1, "pod_count")
    admitted_pod(job, pods[0], uid)
    output = kube(ns, "logs", pods[0]["metadata"]["name"], "-c", "connection-check")
    require(len(output) < 8192, "probe_output_limit")
    result = valid_result(json.loads(output))
    after = {"secret": metadata(ns, "secret", manifest["secret"]),
             "ca": metadata(ns, "configmap", manifest["ca"])}
    require(before == after, "inputs_changed_invalidate")
    # Metadata stability is conditional on no rotation; it cannot prove a
    # projected volume's exact revision during a concurrent rotation.
    report = {"kind": KIND, "ok": True, "job_uid": uid, "inputs": after,
              "probe": result, "input_stability_observed": True,
              "rotation_invalidates": True, "future_migration_authorized": False,
              "cleanup": "Job TTL 300s; no manual deletion or retry"}
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    make = commands.add_parser("bundle")
    make.add_argument("directory", type=Path)
    make.add_argument("tools", type=Path)
    make.add_argument("destination", type=Path)
    execute = commands.add_parser("run")
    execute.add_argument("root", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "bundle":
            print(bundle(args.directory, args.tools, args.destination))
        else:
            report = run(args.root)
            directory = Path(os.environ["REPORT_DIR"])
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "connection-preflight.json").write_text(json.dumps(report, indent=2) + "\n")
            # The shared GitHub transport requires log.txt as its completion
            # receipt. Keep it sanitized; never copy raw subprocess output.
            (directory / "log.txt").write_text(
                "Fixed connection preflight passed; future migration is not authorized.\n")
            print(json.dumps({"kind": KIND, "ok": True, "future_migration_authorized": False}))
    except Exception:
        # Do not include exceptions from a credential, kube object or driver.
        print(json.dumps({"kind": KIND, "ok": False, "reason": "diagnostic_failed",
                          "no_retry": True}), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
