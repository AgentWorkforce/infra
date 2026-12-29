"""One fixed, read-only check of the production Control ledger for 0181 and 0182, using the protected apply project.

Everything reviewed is in TARGET and in ledger-prod-0181/ and ledger-prod-0182/. After a change there, run `pins` and copy the two hashes.
"""
import argparse
from dataclasses import dataclass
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
from typing import Optional

import ci_connection_preflight as t
import ci_connection_prod as c
from ci_connection_preflight import admitted_pod, kube, require

MODE = "prod-ledger-0181-preflight"
LOG_RECEIPT = "Fixed production ledger check passed. No retry or migration is authorized.\n"
KIND = "control-fixed-prod-ledger-0181-v1"
PURPOSE = "preflight"
JOB_NAME = "relay-control-prod-ledger-0181-v1"
SOURCE = Path("scripts/selfhost/ledger-prod-0181")
# The database in the migration Secret. `connection` is direct (db.<project>.supabase.co:5432), session_pooler
# (*.pooler.supabase.com:5432) or transaction_pooler (the same host, port 6543). A pooler host is shared, so the
# project is always pinned by the hash of its direct host name, which project_host_sha256 holds.
TARGET = {
    "account_sha256": "16fa78b74f120d38ea48a028ef9b0b5229a5881122632e8c24fcc848ac20a210",
    "region": "us-west-2",
    "connection": "session_pooler",
    "database_host_sha256": "d8c18462d7d8c1dac426309a891ebab2b8e4c20ee8fd5ab1e249abaf580eb58e",
    "project_host_sha256": "34e352584eea6899dd1e754072cac5b607e75c405cf22d3229c0714b16847321",
    "database": "relaycontrol",
    "image": "ghcr.io/agentworkforce/relay-control@sha256:1e8067526d8ea4415a955ff8ad63cb660185b04b371cfc9bf9cf29bf6a2e58bf",
}
CONNECTIONS = ("direct", "session_pooler", "transaction_pooler")
FILES = {
    "baseline": 167,
    "pending": [
        "0172_human_inbox_dedupe_replays.sql", "0177_relay_task_loop_closure.sql",
        "0178_human_inbox_dedupe_replays_created.sql", "0179_approval_preference_shadow.sql",
        "0180_linear_pipeline_plugin.sql", "0181_all_teams.sql",
    ],
}
# Hashes of the rendered program and of the rendered public Job. `pins` prints both.
RUNNER_SHA = "3e319d0f4f70a7ac28727dabd74f68c10a565dbe172e40099d743972b06eadb4"
JOB_SHA = "289b225c0a2b4164f4f975862cee7117fca3aa21b7d42f7acd179a8b95599990"
FAILURES = c.FAILURES | frozenset("""
    begin session_settings ledger_query ledger_missing ledger_permission ledger_timeout ledger_shape
    ledger_mismatch
""".split())
KINDS = frozenset((*CONNECTIONS, "direct_6543", "rds", "other"))
STATES = ("baseline_match", "pending", "already_applied", "missing_baseline", "checksum_drift", "extra")


@dataclass(frozen=True)
class Policy:
    purpose: str
    mode: str
    kind: str
    check: str
    job_name: str
    runner_sha: str
    job_sha: str
    entry: str
    expected_state: str
    wrapper: Optional[str] = None


# Only the fixed Python entry points select a policy. No descriptor,
# environment variable or workflow input can change the success criterion.
PREFLIGHT = Policy(PURPOSE, MODE, KIND, "control_ledger_0181", JOB_NAME, RUNNER_SHA,
                   JOB_SHA, "ledger-prod-0181-entry.sh", "pending")
APPLIED = Policy("applied", "prod-ledger-0181-applied", "control-fixed-prod-ledger-0181-applied-v1",
                 "control_ledger_0181_applied", "relay-control-prod-ledger-0181-applied-v1",
                 "72ae620935b1f8615ae288a26014d2cbdfdb97e74b13fe416e448b4101c2bade",
                 "f0de1a2a14bc48b1cb74883b81a5c64fd18d11bef27b44af7aa7f2fc9934c153",
                 "ledger-prod-0181-applied-entry.sh", "already_applied", "ci_ledger_prod_0181_applied.py")
PREFLIGHT_0182 = Policy("preflight", "prod-ledger-0182-preflight", "control-fixed-prod-ledger-0182-v1",
                        "control_ledger_0182", "relay-control-prod-ledger-0182-v1",
                        "0fb0b823e9eeadf896cd417a9349cb991c25820c29010b74b4c91a80d7994a79",
                        "47a155801bb056e9e8ccbac824975f1bb88ed1e14dd263d094d5c4f577097964",
                        "ledger-prod-0182-entry.sh", "pending", "ci_ledger_prod_0182.py")
APPLIED_0182 = Policy("applied", "prod-ledger-0182-applied", "control-fixed-prod-ledger-0182-applied-v1",
                      "control_ledger_0182_applied", "relay-control-prod-ledger-0182-applied-v1",
                      "3ca3676f5aba5da4c27569a79c2f0293f56b082f69b553441021136f2bd90cdd",
                      "7bcc5d11dfcc4be7ec42a9b3d4a5dbbbdc58922eb403b51ea00ea1872185a2f2",
                      "ledger-prod-0182-applied-entry.sh", "already_applied", "ci_ledger_prod_0182_applied.py")
SOURCE_0182 = Path("scripts/selfhost/ledger-prod-0182")
FILES_0182 = {"baseline": 173, "pending": ["0182_mcp_chat_callback_timing.sql"]}


def inventory(policy):
    if policy is PREFLIGHT or policy is APPLIED:
        return SOURCE, FILES
    require(policy is PREFLIGHT_0182 or policy is APPLIED_0182, "unknown_policy")
    return SOURCE_0182, FILES_0182


def sha256(value):
    return hashlib.sha256(value.encode() if isinstance(value, str) else value).hexdigest()


def render(tools, policy=PREFLIGHT):
    """The program and the public Job, from their reviewed sources and the constants above."""
    require(TARGET["connection"] in CONNECTIONS, "target_connection")
    sql_source, files = inventory(policy)
    source = tools / SOURCE
    runner = (source / "probe.cjs").read_text()
    for name, value in (
            ("CHECK", policy.check),
            ("TARGET", {k: TARGET[k] for k in
                        ("connection", "database_host_sha256", "project_host_sha256", "database")}),
            ("FILES", files), ("SQL", (tools / sql_source / "ledger.sql").read_text())):
        mark = '"@@' + name + '@@"'
        require(runner.count(mark) == 1, "runner_template")
        runner = runner.replace(mark, json.dumps(value))
    # Applied checks require every reviewed name under already_applied.
    require(runner.count('"@@VERDICT@@"') == 1, "verdict_template")
    if policy is PREFLIGHT_0182:
        verdict = ('counts.baseline_match === FILES.baseline && counts.pending === FILES.pending.length &&\n'
                   '    JSON.stringify(pending) === JSON.stringify(FILES.pending) &&\n'
                   '    states.slice(2).every((state) => counts[state] === 0)')
    elif policy is PREFLIGHT:
        verdict = ('counts.baseline_match === FILES.baseline && JSON.stringify(pending) === JSON.stringify(FILES.pending) &&\n'
                   '    states.slice(2).every((state) => counts[state] === 0)')
    else:
        require(policy.expected_state == "already_applied", "unknown_verdict")
        verdict = ('counts.baseline_match === FILES.baseline && counts.already_applied === FILES.pending.length &&\n'
                   '    JSON.stringify(applied) === JSON.stringify(FILES.pending) &&\n'
                   '    counts.pending === 0 && states.slice(3).every((state) => counts[state] === 0)')
    runner = runner.replace('"@@VERDICT@@"', verdict)
    job = t.read_json(source / "preflight.job.json")
    container, = job["spec"]["template"]["spec"]["containers"]
    require(job["metadata"]["name"] == JOB_NAME and container["image"] == "@@IMAGE@@" and
            container["command"] == ["node", "-e", "@@RUNNER@@"], "job_template")
    job["metadata"]["name"] = policy.job_name
    container["image"] = TARGET["image"]
    container["command"][2] = runner
    job["metadata"]["annotations"] = {"agentrelay.com/fixed-runner-sha256": sha256(runner)}
    return runner, (json.dumps(job, indent=2) + "\n").encode()


def descriptor(source, policy=PREFLIGHT):
    resources = {key: source.get(key) for key in ("namespace", "secret", "ca")}
    # Bind the private site names before putting them into any Job or URL.
    c.pin(c.RESOURCE_SHA, *resources.values())
    return {"version": 1, "kind": policy.kind, "purpose": policy.purpose, "runner_sha256": policy.runner_sha, "job_sha256": policy.job_sha,
            "job_name": policy.job_name, **TARGET, **resources}


def validate(directory, job_path, policy=PREFLIGHT):
    manifest = t.read_json(directory / "diagnostic.json")
    require(type(manifest["version"]) is int and manifest == descriptor(manifest, policy), "ledger_descriptor")
    require(job_path.is_file() and not job_path.is_symlink(), "ledger_job_regular")
    data = job_path.read_bytes()
    require(sha256(data) == policy.job_sha, "ledger_job_digest")
    job = json.loads(data)
    command = job["spec"]["template"]["spec"]["containers"][0]["command"]
    require(command[:2] == ["node", "-e"] and len(command) == 3 and sha256(command[2]) == policy.runner_sha, "ledger_runner")
    # Only these three already pinned names come from the private descriptor.
    job["metadata"]["namespace"] = manifest["namespace"]
    volumes = job["spec"]["template"]["spec"]["volumes"]
    volumes[0]["secret"]["secretName"] = manifest["secret"]
    volumes[1]["configMap"]["name"] = manifest["ca"]
    return manifest, job


def valid_target(value):
    flags = ("kind_matches", "host_matches", "project_matches", "database_matches")
    require(isinstance(value, dict) and set(value) == {"kind", "host_sha256", *flags} and
            value["kind"] in KINDS and all(type(value[k]) is bool for k in flags) and
            not all(value[k] for k in flags) and isinstance(value["host_sha256"], str) and
            re.fullmatch("[0-9a-f]{64}", value["host_sha256"]), "target_shape")


def valid_ledger(value, exact, policy=PREFLIGHT):
    require(isinstance(value, dict) and set(value) == {"counts", "pending", "already_applied"}, "ledger_shape")
    _, files = inventory(policy)
    counts = value["counts"]
    require(isinstance(counts, dict) and set(counts) == set(STATES) and
            all(type(n) is int and 0 <= n < 100000 for n in counts.values()), "ledger_counts")
    for state in ("pending", "already_applied"):
        names = value[state]
        require(isinstance(names, list) and names == [n for n in files["pending"] if n in names] and
                len(names) == counts[state], "ledger_names")
    expected = {**dict.fromkeys(STATES, 0), "baseline_match": files["baseline"], policy.expected_state: len(files["pending"])}
    require((counts == expected) is exact, "ledger_verdict")


def valid_result(value, success=True, policy=PREFLIGHT):
    require(isinstance(value, dict), "probe_shape")
    stage = value.get("stage")
    require(stage == "complete" if success else stage in FAILURES, "stage")
    expected = {"check": policy.check, "ok": success, "stage": stage,
                "target": value.get("target"), "ledger": value.get("ledger"),
                "retry_authorized": False, "migration_authorized": False}
    require(value == expected and all(value[k] is expected[k] for k in
            ("ok", "retry_authorized", "migration_authorized")), "probe_shape")
    if stage == "target_mismatch":
        valid_target(value["target"])
    else:
        require(value["target"] is None, "probe_shape")
    if stage in ("complete", "ledger_mismatch"):
        valid_ledger(value["ledger"], success, policy)
    else:
        require(value["ledger"] is None, "probe_shape")
    return expected


def bundle(directory, tools, destination, policy=PREFLIGHT):
    require(not directory.is_symlink() and directory.name == policy.purpose, "directory")
    manifest = t.read_json(directory / "diagnostic.json")
    require(type(manifest["version"]) is int and manifest == descriptor(manifest, policy), "ledger_descriptor")
    runner, job = render(tools, policy)
    require(sha256(runner) == policy.runner_sha and sha256(job) == policy.job_sha, "source_mismatch")
    scripts = tools / "scripts/selfhost"
    contents = {
        "env/diagnostic.json": (json.dumps(manifest, indent=2) + "\n").encode(),
        "env/job.json": job,
        "infra/scripts/selfhost/ci-deploy.sh": (scripts / policy.entry).read_bytes(),
        **{"infra/scripts/selfhost/" + name: (scripts / name).read_bytes() for name in
           ("ci_ledger_prod_0181.py", "ci_connection_prod.py", "ci_connection_preflight.py")},
    }
    if policy.wrapper:
        wrapper = policy.wrapper
        contents["infra/scripts/selfhost/" + wrapper] = (scripts / wrapper).read_bytes()
    with destination.open("wb") as output:
        with gzip.GzipFile(fileobj=output, mode="wb", mtime=0, filename="") as compressed:
            with tarfile.open(fileobj=compressed, mode="w", format=tarfile.GNU_FORMAT) as archive:
                for name, data in sorted(contents.items()):
                    info = tarfile.TarInfo(name)
                    info.size, info.mode, info.mtime = len(data), 0o644, 0
                    archive.addfile(info, io.BytesIO(data))
    return sha256(destination.read_bytes())


def run(root, progress=None, policy=PREFLIGHT):
    require(os.environ.get("MODE") == policy.mode, "explicit_mode_required")
    mark = progress or (lambda *args, **kwargs: None)
    mark("inputs")
    manifest, job = validate(root / "env", root / "env/job.json", policy)
    ns, name = manifest["namespace"], manifest["job_name"]
    mark("aws_identity", job_name=name)
    c.verify_build(manifest)
    mark("metadata_before")
    before = {"secret": c.metadata(manifest, "secret"),
              "ca": c.metadata(manifest, "configmap")}
    mark("existing_job")
    existing = kube(ns, "get", "job", name, "--ignore-not-found", "-o", "name")
    require(not existing.strip(), "job_exists_no_retry")
    # Exactly one create. An ambiguous response is failure, never retried.
    mark("create", job_create_attempted=True)
    created = json.loads(kube(ns, "create", "-f", "-", "-o", "json",
                             data=json.dumps(job).encode()))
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
            any(item.get("type") == condition and item.get("status") == "True"
                for item in status["conditions"]), "job_completion")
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
    require(container["name"] == "ledger-check" and container["restartCount"] == 0 and
            container["state"]["terminated"]["exitCode"] == (0 if succeeded else 1), "container_status")
    mark("probe_result")
    output = kube(ns, "logs", pods[0]["metadata"]["name"], "-c",
                  job["spec"]["template"]["spec"]["containers"][0]["name"])
    require(len(output) < 8192, "probe_output_limit")
    result = valid_result(json.loads(output), succeeded, policy)
    if not succeeded and progress:
        progress.value["probe"] = result
        progress.save()
    mark("metadata_after")
    after = {"secret": c.metadata(manifest, "secret"),
             "ca": c.metadata(manifest, "configmap")}
    require(before == after, "inputs_changed_invalidate")
    if not succeeded:
        # Record a confirmed comparison only after both metadata reads match.
        # An interrupted read, rotation or comparison failure stays inconclusive.
        if progress:
            progress.value["metadata_revalidated"] = True
        mark("probe_result")
        raise ValueError("failed_ledger_check")
    # Metadata stability is conditional on no rotation; it cannot prove a
    # projected volume's exact revision during a concurrent rotation.
    report = {"kind": policy.kind, "ok": True, "job_uid": uid, "inputs": after, "diagnostic": manifest,
              "probe": result, "input_stability_observed": True,
              "rotation_invalidates": True, "future_migration_authorized": False,
              "cleanup": "Job TTL 300s; no manual deletion or retry"}
    return report


def verify_report(directory, report_directory, policy=PREFLIGHT):
    manifest = t.read_json(directory / "diagnostic.json")
    require(manifest == descriptor(manifest, policy), "ledger_descriptor")
    t.verify_fixed_report(directory, report_directory, policy.kind, lambda v: valid_result(v, policy=policy),
                          "ledger-preflight.json", LOG_RECEIPT)


def receipt(directory, report_directory, policy=PREFLIGHT):
    # Only enums, counts, reviewed file names, one host hash and a Kubernetes UID reach the Actions artifact.
    state = t.read_json(report_directory / "ledger-preflight-progress.json")
    require(state["kind"] == policy.kind and state["stage"] in t.STAGES and
            state["outcome"] in ("completed", "failed"), "progress")
    ok = state["outcome"] == "completed"
    uid = state.get("job_uid")
    require(uid is None or re.fullmatch("[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", uid), "uid")
    probe = None
    if ok:
        verify_report(directory, report_directory, policy)
        report = t.read_json(report_directory / "ledger-preflight.json")
        require(state["stage"] == "completed" and uid and uid == report["job_uid"], "uid_match")
        probe = valid_result(report["probe"], policy=policy)
    elif "probe" in state:
        probe = valid_result(state["probe"], False, policy)
    confirmed = ok or (state["stage"] == "probe_result" and probe is not None and
                       state.get("metadata_revalidated") is True)
    safe = {"kind": policy.kind, "ok": ok, "metadata_revalidated": confirmed, "job_uid": uid,
            "controller_stage": state["stage"], "probe_stage": probe["stage"] if probe else "unclassified",
            "target": probe and probe["target"], "ledger": probe and probe["ledger"],
            "retry_authorized": False, "future_migration_authorized": False}
    data = json.dumps(safe)
    (report_directory.parent / "ledger-receipt.json").write_text(data + "\n")
    print(data)
    require(ok, "diagnostic_failed")


def main(policy=PREFLIGHT):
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
    commands.add_parser("pins")
    private = commands.add_parser("descriptor")
    for name in ("namespace", "secret", "ca"):
        private.add_argument("--" + name, required=True)
    args = parser.parse_args()
    progress = None
    try:
        if args.command == "bundle":
            print(bundle(args.directory, args.tools, args.destination, policy))
        elif args.command == "pins":
            runner, job = render(Path(__file__).resolve().parents[2], policy)
            print(json.dumps({"RUNNER_SHA": sha256(runner), "JOB_SHA": sha256(job)}, indent=2))
        elif args.command == "descriptor":
            print(json.dumps(descriptor(vars(args), policy), indent=2))
        elif args.command == "verify-report":
            receipt(args.directory, args.report_directory, policy)
        else:
            if os.environ.get("MODE") == policy.mode:
                progress = t.Progress(Path(os.environ["REPORT_DIR"]), kind=policy.kind, prefix="ledger-preflight")
            report = run(args.root, progress, policy)
            directory = Path(os.environ["REPORT_DIR"])
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "ledger-preflight.json").write_text(json.dumps(report, indent=2) + "\n")
            (directory / "log.txt").write_text(LOG_RECEIPT)
            if progress:
                progress("completed")
            print(json.dumps({"kind": policy.kind, "ok": True, "retry_authorized": False}))
    except Exception:
        if progress:
            try:
                progress.failed()
            except Exception:
                pass
        print(json.dumps({"kind": policy.kind, "ok": False, "reason": "diagnostic_failed",
                          "no_retry": True}), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
