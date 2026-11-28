#!/usr/bin/env python3
"""Refuse a DELIVERY_INBOX_BRIDGE plan unless its only change is the one bridge variable.

    terraform show -json tfplan | bridge_gate.py /dev/stdin

Allowed: github_actions_environment_variable.delivery_inbox_bridge as a no-op, or (once in state) an in-place update of
`value` only (its timestamps may be unknown until apply). Its adoption must be a pure no-op import: an import combined
with an update is refused, and so is an import of anything else, even a no-op one. Everything else refuses: any other resource or
data source, create, delete, replace, a change to repository, environment or variable_name, an incomplete or errored
plan. Output names addresses and attribute names only, never values. Exit 0 on pass, 1 on refusal.
"""
import json
import sys

ADDRESS = "github_actions_environment_variable.delivery_inbox_bridge"
COMPUTED = {"created_at", "updated_at"}


def check(plan):
    problems = []
    if plan.get("errored") is True:
        problems.append("plan: errored")
    if plan.get("complete") is not True:
        problems.append("plan: not complete")
    if plan.get("applyable") is False:
        problems.append("plan: not applyable")
    seen = False
    for rc in plan.get("resource_changes", []):
        address, change = rc.get("address"), rc.get("change", {})
        actions = change.get("actions", [])
        importing = change.get("importing") is not None
        if importing and address != ADDRESS:
            problems.append(f"{address}: import is not approved (only the bridge variable is adopted)")
            continue
        if importing and actions != ["no-op"]:
            problems.append(f"{address}: adoption must be a no-op import ({'+'.join(actions)} with an import)")
            continue
        if address != ADDRESS:
            if actions != ["no-op"]:
                problems.append(f"{address}: {'+'.join(actions)} is not approved")
            continue
        seen = True
        if actions == ["no-op"]:
            continue
        if actions != ["update"]:
            problems.append(f"{address}: {'+'.join(actions)} is not approved (only an in-place value update)")
            continue
        if change.get("replace_paths"):
            problems.append(f"{address}: has replace paths")
        unknown = change.get("after_unknown") or {}
        bad_unknown = sorted(k for k, v in unknown.items() if v and k not in COMPUTED)
        if bad_unknown:
            problems.append(f"{address}: unknown until apply: {', '.join(bad_unknown)}")
        b, a = change.get("before") or {}, change.get("after") or {}
        changed = sorted(k for k in set(b) | set(a) if k not in COMPUTED | {"value"} and b.get(k) != a.get(k))
        if changed:
            problems.append(f"{address}: changes beyond value: {', '.join(changed)}")
    if not seen:
        problems.append(f"{ADDRESS}: not in the plan")
    return problems


def main(argv):
    with open(argv[0]) as f:
        plan = json.load(f)
    problems = check(plan)
    for p in problems:
        print(f"REFUSED {p}")
    if problems:
        return 1
    print(f"PASS: {len(plan.get('resource_changes', []))} resources, only the bridge variable")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
