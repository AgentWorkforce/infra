#!/usr/bin/env python3
"""Fixed ledger classification transport; no migration, DDL or retry."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tarfile

import ci_connection_preflight as t

KIND = "control-fixed-ledger-observation-v1"
RUNNER_SHA = "f1b9a2e3e4baaa1936282886904152006507f5e90a3836072aba5bfa2cea747f"
SQL_SHA = "ab4f626aa4c9b6d66a849ff3e06769ce501c43f0a52e551c02664fce0402380f"
TARGET = {
    "namespace": "agent-relay-staging", "account": "299324001577", "region": "us-west-2",
    "secret": "agent-relay-staging", "ca": "rds-ca",
    "database_instance": "agent-relay-staging-pg",
    "database_host": "agent-relay-staging-pg.clu8a8gkemp8.us-west-2.rds.amazonaws.com",
    "database_port": 5432,
    "candidate_source_sha": "469e13d8f4d567315dab85c891cb01f089f9edff",
    "sql_sha256": SQL_SHA, "expected_baseline": 167, "expected_transition": 3,
    "image": "ghcr.io/agentworkforce/relay-control@sha256:"
             "1e8067526d8ea4415a955ff8ad63cb660185b04b371cfc9bf9cf29bf6a2e58bf",
}
POLICIES = {
    "preflight": {
        "job_name": "relay-control-ledger-preflight-f1b9a2e3e4",
        "job_sha256": "aae83d99447ea61e085a4d6221403008481de9e3417b3ee1135e9460a63a795a"},
    "reconciliation": {
        "job_name": "relay-control-ledger-reconcile-f1b9a2e3e4",
        "job_sha256": "c1934cbd0a8ede16646623ec7159ac64f2978cabc25cbba07810cb09427aaf49"},
}
LOG_RECEIPT = "Fixed ledger observation passed; no retry or API promotion is authorized.\n"


def descriptor(purpose):
    t.require(purpose in POLICIES, "ledger_purpose")
    return {"version": 1, "kind": KIND, "purpose": purpose, "runner_sha256": RUNNER_SHA,
            **TARGET, **POLICIES[purpose]}


def validate(directory, job_path=None):
    manifest = t.read_json(directory / "diagnostic.json")
    purpose = manifest.get("purpose")
    t.require(manifest == descriptor(purpose), "ledger_descriptor")
    path = job_path or directory / "job.json"
    t.require(path.is_file() and not path.is_symlink(), "ledger_job_regular")
    data = path.read_bytes()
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
              ((3, 0) if completion == "not_applied" else (0, 3)), "ledger_membership")
    # A successful postflight classification can never satisfy preflight.
    t.require(purpose != "preflight" or completion == "not_applied", "preflight_pending_only")
    return {k: value[k] for k in (
        "check", "ok", "target_match", "tls_verified", "primary_pg17", "read_only",
        "classification_only", "sql_sha256", "completion", "baseline_matches", "pending_count",
        "new_matches", "new_names_exact_match", "unexpected_states", "retry_authorized",
        "api_promotion_authorized")}


def bundle(directory, tools, destination):
    purpose = t.read_json(directory / "diagnostic.json").get("purpose")
    t.require(purpose in POLICIES, "ledger_purpose")
    t.require(directory.name == purpose, "ledger_directory_purpose")
    canonical = tools / ("scripts/selfhost/ledger-preflight/" + purpose + ".job.json")
    validate(directory, canonical)
    contents = {
        "env/diagnostic.json": (directory / "diagnostic.json").read_bytes(),
        "env/job.json": canonical.read_bytes(),
        "infra/scripts/selfhost/ci-deploy.sh":
            (tools / "scripts/selfhost/ledger-preflight-entry.sh").read_bytes(),
        "infra/scripts/selfhost/ci_ledger_preflight.py":
            (tools / "scripts/selfhost/ci_ledger_preflight.py").read_bytes(),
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
    t.require(manifest == descriptor(manifest.get("purpose")), "ledger_descriptor")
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
