#!/usr/bin/env python3
"""Fixed ledger classification transport; no migration, DDL or retry."""
import argparse
import gzip
import hashlib
import io
import json
import os
import re
from pathlib import Path
import sys
import tarfile

import ci_connection_preflight as t

KIND = "control-fixed-ledger-staging-0182-v1"
SQL_SHA = "fb3c704c59de18720d8cb3aed05b5f178deff2ea5ea06c3dcf86975f472531c4"
TARGET = {
    "namespace": "agent-relay-staging", "account": "299324001577", "region": "us-west-2",
    "secret": "agent-relay-staging", "ca": "rds-ca",
    "database_instance": "agent-relay-staging-pg",
    "database_host": "agent-relay-staging-pg.clu8a8gkemp8.us-west-2.rds.amazonaws.com",
    "database_port": 5432,
    "candidate_source_sha": "34a569fa9ef6442494b57c7de16c61c325a21335",
    "sql_sha256": SQL_SHA, "expected_baseline": 173, "expected_transition": 1,
    "image": "ghcr.io/agentworkforce/relay-control@sha256:"
             "1e8067526d8ea4415a955ff8ad63cb660185b04b371cfc9bf9cf29bf6a2e58bf",
}
POLICIES = {
    "preflight": {"job_name": "relay-control-staging-ledger-0182-preflight",
                  "runner_sha256": "bae291d1e3a707b110206ed0e6f34284730add91d85c0a05b8bca75c91318235", "job_sha256": "a86e62fe3b21e8e75d558a3fb452d622b42247d660912b52681953211db04990"},
    "applied": {"job_name": "relay-control-staging-ledger-0182-applied",
                "runner_sha256": "dcf55375326f155b4aac7fa8614bc947159d360f392c6b1e95f02caf7e2bd0c3", "job_sha256": "053c80ea0a619ebd5225c8dd3cd03639eac5dc7349d0cdc6d887f3ba6710fcb1"},
}
STATES = {"preflight": "pending", "applied": "already_applied"}
LOG_RECEIPT = "Fixed ledger observation passed; no retry or API promotion is authorized.\n"


def descriptor(purpose):
    t.require(purpose in POLICIES, "ledger_purpose")
    return {"version": 1, "kind": KIND, "purpose": purpose,
            **TARGET, **POLICIES[purpose]}


def render(tools, purpose):
    source = tools / "scripts/selfhost/ledger-staging-0182"
    sql = (source / "ledger.sql").read_bytes()
    t.require(hashlib.sha256(sql).hexdigest() == SQL_SHA, "ledger_sql")
    runner = (source / "probe.cjs").read_text()
    for mark, value in (('"@@STATE@@"', STATES[purpose]), ('"@@SQL@@"', sql.decode())):
        t.require(runner.count(mark) == 1, "ledger_placeholder")
        runner = runner.replace(mark, json.dumps(value))
    job = t.read_json(source / "job.json")
    job["metadata"]["name"] = POLICIES[purpose]["job_name"]
    job["metadata"]["annotations"] = {
        "agentrelay.com/fixed-runner-sha256": hashlib.sha256(runner.encode()).hexdigest(),
        "agentrelay.com/fixed-sql-sha256": SQL_SHA,
        "agentrelay.com/expected-source-sha": TARGET["candidate_source_sha"],
    }
    container, = job["spec"]["template"]["spec"]["containers"]
    t.require(container["image"] == TARGET["image"] and
              container["command"] == ["node", "-e", "@@RUNNER@@"], "ledger_template")
    container["command"][2] = runner
    return (json.dumps(job, indent=2) + "\n").encode()


def validate(directory, data=None):
    manifest = t.read_json(directory / "diagnostic.json")
    purpose = manifest.get("purpose")
    t.require(json.dumps(manifest, sort_keys=True) == json.dumps(descriptor(purpose), sort_keys=True), "ledger_descriptor")
    if data is None:
        path = directory / "job.json"
        t.require(path.is_file() and not path.is_symlink(), "ledger_job_regular")
        data = path.read_bytes()
    t.require(hashlib.sha256(data).hexdigest() == POLICIES[purpose]["job_sha256"], "ledger_job_digest")
    job = json.loads(data)
    t.require(job["metadata"]["name"] == manifest["job_name"] and
              job["metadata"]["namespace"] == manifest["namespace"], "ledger_job_identity")
    command = job["spec"]["template"]["spec"]["containers"][0]["command"]
    t.require(command[:2] == ["node", "-e"] and len(command) == 3 and
              hashlib.sha256(command[2].encode()).hexdigest() == manifest["runner_sha256"], "ledger_runner")
    return manifest, job


def valid_result(value, purpose):
    expected = {
        "check": "control_staging_0182", "ok": True, "target_match": True, "tls_verified": True,
        "primary_pg17": True, "read_only": True, "sql_sha256": SQL_SHA,
        "baseline_matches": 173, "transition": STATES[purpose], "new_names_exact_match": True,
        "pending_count": int(purpose == "preflight"), "new_matches": int(purpose == "applied"),
        "retry_authorized": False, "api_promotion_authorized": False,
    }
    t.require(json.dumps(value, sort_keys=True) == json.dumps(expected, sort_keys=True), "ledger_result")
    return expected


def bundle(directory, tools, destination):
    purpose = t.read_json(directory / "diagnostic.json").get("purpose")
    t.require(purpose in POLICIES, "ledger_purpose")
    t.require(directory.name == purpose, "ledger_directory_purpose")
    canonical = render(tools, purpose)
    validate(directory, canonical)
    contents = {
        "env/diagnostic.json": (directory / "diagnostic.json").read_bytes(),
        "env/job.json": canonical,
        "infra/scripts/selfhost/ci-deploy.sh":
            (tools / "scripts/selfhost/ledger-preflight-entry.sh").read_bytes(),
        "infra/scripts/selfhost/ci_ledger_preflight.py":
            (tools / "scripts/selfhost/ci_ledger_staging_0182.py").read_bytes(),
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


def run(root, progress=None):
    t.require(os.environ.get("MODE") == "ledger-preflight", "explicit_mode_required")
    manifest, _ = validate(root / "env")
    return t.run_fixed(root, progress, validate,
                       lambda v: valid_result(v, manifest["purpose"]), KIND, "ledger-preflight")


def verify_report(directory, report_directory):
    manifest = t.read_json(directory / "diagnostic.json")
    t.require(json.dumps(manifest, sort_keys=True) == json.dumps(descriptor(manifest.get("purpose")), sort_keys=True), "ledger_descriptor")
    progress = t.read_json(report_directory / "ledger-preflight-progress.json")
    t.require(progress["kind"] == KIND and progress["stage"] in t.STAGES, "controller_progress")
    if progress["outcome"] == "failed":
        failure = {"kind": KIND, "purpose": manifest["purpose"], "ok": False,
                   "stage": progress["stage"], "retry_authorized": False, "future_migration_authorized": False}
        uid = progress.get("job_uid")
        if uid and re.fullmatch(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", uid):
            failure["job_uid"] = uid
        data = json.dumps(failure)
        (report_directory.parent / "ledger-receipt.json").write_text(data + "\n")
        print(data)
        raise ValueError("diagnostic_failed")
    t.verify_fixed_report(directory, report_directory, KIND,
                          lambda v: valid_result(v, manifest["purpose"]),
                          "ledger-preflight.json", LOG_RECEIPT)
    report = t.read_json(report_directory / "ledger-preflight.json")
    t.require(progress["outcome"] == progress["stage"] == "completed"
              and progress["job_name"] == manifest["job_name"]
              and progress["job_uid"] == report["job_uid"], "completed_job")
    receipt = {"kind": KIND, "purpose": manifest["purpose"], "job_uid": report["job_uid"],
               "job_sha256": manifest["job_sha256"], "future_migration_authorized": False,
               "inputs": {item: report["inputs"][item] for item in ("secret", "ca")},
               "rotation_invalidates": True, "probe": valid_result(report["probe"], manifest["purpose"])}
    data = json.dumps(receipt)
    (report_directory.parent / "ledger-receipt.json").write_text(data + "\n")
    print(data)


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
    commands.add_parser("descriptor").add_argument("purpose", choices=POLICIES)
    args = parser.parse_args()
    progress = None
    try:
        if args.command == "descriptor":
            print(json.dumps(descriptor(args.purpose), indent=2))
        elif args.command == "bundle":
            print(bundle(args.directory, args.tools, args.destination))
        elif args.command == "verify-report":
            verify_report(args.directory, args.report_directory)
        else:
            if os.environ.get("MODE") == "ledger-preflight":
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
