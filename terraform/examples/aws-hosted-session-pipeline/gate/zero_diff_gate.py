#!/usr/bin/env python3
"""Refuse a post-import plan unless it changes nothing, apart from explicitly approved attribute changes.

    terraform show -json tfplan > plan.json
    zero_diff_gate.py plan.json [--allow ADDRESS:PATH=BEFORE->AFTER ...]
    zero_diff_gate.py plan.json --import-only [--expect ADDRESS:PATH=VALUE ...]
        first adoption: every resource change is a no-op import (nothing already in state, nothing changed), and
        each --expect names a resource that must be among those imports with that exact value at PATH.
    zero_diff_gate.py plan.json --import-only --incremental ADDRESS [--incremental ADDRESS ...]
        a later adoption into an already-adopted root: each named address must be a no-op import, and every other
        managed resource must be an unchanged no-op already in state (no other import, no change).
Every mode refuses resource_drift: a resource changed outside Terraform since the last apply refuses the plan, even
when the configuration happens to match the drifted value. The one exception is the managed function's code-deploy
metadata (code hash, size, version, last_modified, ...), which the pipeline's code-only deploy changes by design; any
other drifted field of the function, its environment included, still refuses.

Every resource change must be a no-op (an import is a no-op with "importing" set). An --allow names one
in-place update to one attribute path (dot-separated, list indexes as numbers) with its exact before
and after values as JSON; that resource may then differ in that path only and the plan may not import
resources. Output names addresses and paths, never values beyond the approved ones. Exit 0 on pass, 1 on refusal.
"""
import argparse
import json
import sys


def parse_allow(spec):
    address, rest = spec.split(":", 1)
    path, values = rest.split("=", 1)
    before, after = values.split("->", 1)
    return address, tuple(int(p) if p.isdigit() else p for p in path.split(".")), json.loads(before), json.loads(after)


def get(obj, path):
    for p in path:
        if isinstance(p, int):
            if not isinstance(obj, list) or p >= len(obj):
                return None
        elif not isinstance(obj, dict):
            return None
        obj = obj[p] if isinstance(p, int) else obj.get(p)
    return obj


def put(obj, path, value):
    obj = json.loads(json.dumps(obj))
    cur = obj
    for p in path[:-1]:
        cur = cur[p]
    cur[path[-1]] = value
    return obj


# The pipeline deploy ships code with update-function-code, outside Terraform (function_environment.tf). That changes
# only these fields of the function, which this root ignores; drift limited to them is expected. Any other drifted
# field, the environment included, still refuses the plan.
FUNCTION_ADDRESS = "aws_lambda_function.pipeline[0]"
CODE_DEPLOY_FIELDS = frozenset({
    "code_sha256", "source_code_hash", "source_code_size", "last_modified", "version",
    "qualified_arn", "qualified_invoke_arn", "signing_job_arn", "signing_profile_version_arn",
})


def code_deploy_only(drift):
    if drift.get("address") != FUNCTION_ADDRESS:
        return False
    change = drift.get("change") or {}
    if change.get("actions") != ["update"]:
        return False
    b, a = change.get("before") or {}, change.get("after") or {}
    changed = {k for k in set(b) | set(a) if b.get(k) != a.get(k)}
    return bool(changed) and changed <= CODE_DEPLOY_FIELDS


def drop(obj, path):
    obj = json.loads(json.dumps(obj))
    cur = obj
    for p in path[:-1]:
        cur = cur[p]
    cur.pop(path[-1], None)
    return obj


def any_true(value):
    if value is True:
        return True
    if isinstance(value, dict):
        return any(any_true(v) for v in value.values())
    if isinstance(value, list):
        return any(any_true(v) for v in value)
    return False


def parse_expect(spec):
    address, rest = spec.split(":", 1)
    path, value = rest.split("=", 1)
    return address, tuple(int(p) if p.isdigit() else p for p in path.split(".")), json.loads(value)


def check(plan, allows, import_only=False, expects=(), incremental=()):
    problems = []
    if expects and not import_only:
        problems.append("gate: --expect is only for --import-only")
    if incremental and not import_only:
        problems.append("gate: --incremental is only for --import-only")
    for d in plan.get("resource_drift", []) or []:
        if code_deploy_only(d):
            continue
        problems.append(f"{d.get('address', '?')}: changed outside Terraform (resource_drift)")
    if import_only:
        if allows:
            problems.append("gate: --import-only refuses every --allow")
            allows = []
        changes = plan.get("resource_changes", [])
        targets = set(incremental)
        if not changes:
            problems.append("plan: --import-only but the plan imports nothing")
        for rc in changes:
            if rc.get("mode", "managed") != "managed":
                continue
            importing = bool(rc.get("change", {}).get("importing"))
            if not targets and not importing:
                problems.append(f"{rc['address']}: --import-only but not an import")
            elif targets and importing and rc["address"] not in targets:
                problems.append(f"{rc['address']}: import not named by --incremental")
            elif targets and not importing and rc["address"] in targets:
                problems.append(f"{rc['address']}: --incremental target is not an import")
        for address in sorted(targets - {rc["address"] for rc in changes if rc.get("change", {}).get("importing")}):
            problems.append(f"{address}: --incremental import is not in the plan")
        by_address = {rc["address"]: rc for rc in changes}
        for address, path, value in expects:
            rc = by_address.get(address)
            if rc is None or not rc.get("change", {}).get("importing"):
                problems.append(f"{address}: expected import is not in the plan")
            elif get(rc["change"].get("after"), path) != value or get(rc["change"].get("before"), path) != value:
                problems.append(f"{address}: {'.'.join(map(str, path))} is not the expected live value")
    if plan.get("errored") is True:
        problems.append("plan: errored")
    if plan.get("complete") is not True:
        problems.append("plan: not complete (targeted, deferred or unknown completeness)")
    if plan.get("applyable") is False:
        problems.append("plan: not applyable")
    allowed = {}
    for address, path, before, after in allows:
        allowed.setdefault(address, []).append((path, before, after))
    used = set()
    for rc in plan.get("resource_changes", []):
        address, change = rc["address"], rc["change"]
        actions = change.get("actions", [])
        if allows and change.get("importing"):
            problems.append(f"{address}: post-adoption change cannot include imports")
            continue
        if actions == ["no-op"]:
            continue
        if actions == ["read"]:
            problems.append(f"{address}: data source deferred to apply")
            continue
        if actions != ["update"] or address not in allowed:
            problems.append(f"{address}: {'+'.join(actions)} is not approved")
            continue
        if any_true(change.get("after_unknown")):
            problems.append(f"{address}: has values unknown until apply")
            continue
        if change.get("replace_paths"):
            problems.append(f"{address}: has replace paths")
            continue
        b, a = change.get("before"), change.get("after")
        for path, before, after in allowed[address]:
            if get(b, path) != before or get(a, path) != after:
                problems.append(f"{address}: {'.'.join(map(str, path))} is not the approved change")
                continue
            # An approved "-> null" on a map key the plan drops (for example turning an environment flag off) is a
            # removal: drop the key, rather than insert a null the plan does not have.
            parent = get(a, path[:-1]) if len(path) > 1 else a
            if after is None and isinstance(parent, dict) and path[-1] not in parent:
                b = drop(b, path)
            else:
                b = put(b, path, after)
            used.add((address, path))
        if b != a:
            problems.append(f"{address}: changes beyond the approved attribute(s)")
    for address, path, _, _ in allows:
        if (address, path) not in used:
            problems.append(f"{address}: approved change {'.'.join(map(str, path))} is not in the plan")
    return problems


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("plan")
    ap.add_argument("--allow", action="append", default=[])
    ap.add_argument("--import-only", action="store_true", help="adoption: refuse any --allow and any change")
    ap.add_argument("--expect", action="append", default=[], help="with --import-only: ADDRESS:PATH=VALUE")
    ap.add_argument("--incremental", action="append", default=[], help="with --import-only: ADDRESS imported into an adopted root")
    args = ap.parse_args(argv)
    with open(args.plan) as f:
        plan = json.load(f)
    problems = check(plan, [parse_allow(s) for s in args.allow], import_only=args.import_only,
                     expects=[parse_expect(s) for s in args.expect], incremental=args.incremental)
    for p in problems:
        print(f"REFUSED {p}")
    if problems:
        return 1
    print(f"PASS: {len(plan.get('resource_changes', []))} resources, no unapproved changes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
