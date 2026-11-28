#!/usr/bin/env python3
"""Refuse a bootstrap-root plan unless its only change is approved statements added to or removed from the CI
role policies.

    terraform show -json tfplan > plan.json
    policy_diff_gate.py plan.json [--allow 'ADDRESS:+SID@SHA256' | --allow 'ADDRESS:-SID@SHA256' ...]
    policy_diff_gate.py --digest < statement.json      # the SHA256 an --allow names, for one statement

Every resource change must be a no-op, except in-place updates of an allowed aws_iam_role_policy address whose
`policy` gains (+) or loses (-) exactly the named statements, each matching its digest: sha256 of the statement as
compact JSON with sorted keys. Nothing else in that resource may change: no other statement, no Version, no name or
role. Output names addresses and Sids only, never policy text. Exit 0 on pass, 1 on refusal.
"""
import argparse
import hashlib
import json
import sys


def digest(statement):
    return hashlib.sha256(json.dumps(statement, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def any_true(value):
    if value is True:
        return True
    if isinstance(value, dict):
        return any(any_true(v) for v in value.values())
    if isinstance(value, list):
        return any(any_true(v) for v in value)
    return False


# The only policies this workflow may change: the bootstrap roles can write these two and nothing else (IAM denies the
# rest), so an --allow for any other address would pass the gate and then fail at apply, after the plan's one attempt.
ALLOWED_ADDRESSES = ('aws_iam_role_policy.ci["plan"]', 'aws_iam_role_policy.ci["apply"]')


def parse_allow(spec):
    address, rest = spec.rsplit(":", 1)
    if address not in ALLOWED_ADDRESSES:
        raise ValueError(f"bad --allow address {address!r}: only {', '.join(ALLOWED_ADDRESSES)}")
    if not rest or rest[0] not in "+-" or "@" not in rest:
        raise ValueError(f"bad --allow {spec!r}: want ADDRESS:+SID@SHA256 or ADDRESS:-SID@SHA256")
    sid, sha = rest[1:].split("@", 1)
    return address, rest[0], sid, sha


def statements(policy, where, problems):
    try:
        doc = json.loads(policy) if isinstance(policy, str) else None
    except ValueError:
        doc = None
    if not isinstance(doc, dict) or not isinstance(doc.get("Statement"), list):
        problems.append(f"{where}: policy is not a JSON policy document")
        return None, None
    by_sid = {}
    for s in doc["Statement"]:
        sid = s.get("Sid") if isinstance(s, dict) else None
        if not sid or sid in by_sid:
            problems.append(f"{where}: every statement needs a unique Sid")
            return None, None
        by_sid[sid] = s
    return {k: v for k, v in doc.items() if k != "Statement"}, by_sid


def check(plan, allows):
    problems = []
    if plan.get("errored") is True:
        problems.append("plan: errored")
    if plan.get("complete") is not True:
        problems.append("plan: not complete (targeted, deferred or unknown completeness)")
    if plan.get("applyable") is False:
        problems.append("plan: not applyable")
    allowed = {}
    for address, sign, sid, sha in allows:
        allowed.setdefault(address, {})[(sign, sid)] = sha
    used = set()
    for rc in plan.get("resource_changes", []):
        address, change = rc["address"], rc["change"]
        actions = change.get("actions", [])
        if change.get("importing"):
            problems.append(f"{address}: pending import (this root is never adopted by import in CI)")
            continue
        if actions == ["no-op"]:
            continue
        if actions == ["read"]:
            problems.append(f"{address}: data source deferred to apply")
            continue
        if actions != ["update"] or address not in allowed or rc.get("type", "aws_iam_role_policy") != "aws_iam_role_policy":
            problems.append(f"{address}: {'+'.join(actions)} is not approved")
            continue
        if any_true(change.get("after_unknown")):
            problems.append(f"{address}: has values unknown until apply")
            continue
        if change.get("replace_paths"):
            problems.append(f"{address}: has replace paths")
            continue
        b, a = change.get("before") or {}, change.get("after") or {}
        if {k: v for k, v in b.items() if k != "policy"} != {k: v for k, v in a.items() if k != "policy"}:
            problems.append(f"{address}: changes beyond the policy document")
            continue
        bv, bs = statements(b.get("policy"), f"{address} (before)", problems)
        av, as_ = statements(a.get("policy"), f"{address} (after)", problems)
        if bs is None or as_ is None:
            continue
        if bv != av:
            problems.append(f"{address}: policy fields outside Statement change (Version, Id or others)")
        for sid in sorted(set(bs) & set(as_)):
            if bs[sid] != as_[sid]:
                problems.append(f"{address}: statement {sid} changes in place (not approved)")
        changes = [("+", sid, as_[sid]) for sid in sorted(set(as_) - set(bs))] + [("-", sid, bs[sid]) for sid in sorted(set(bs) - set(as_))]
        for sign, sid, stmt in changes:
            want = allowed[address].get((sign, sid))
            if want is None:
                problems.append(f"{address}: {sign}{sid} is not approved")
            elif digest(stmt) != want:
                problems.append(f"{address}: {sign}{sid} does not match its approved digest")
            else:
                used.add((address, sign, sid))
    for address, sign, sid, _ in allows:
        if (address, sign, sid) not in used:
            problems.append(f"{address}: approved {sign}{sid} is not in the plan")
    return problems


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("plan", nargs="?")
    ap.add_argument("--allow", action="append", default=[])
    ap.add_argument("--digest", action="store_true", help="print the digest of one statement read from stdin")
    args = ap.parse_args(argv)
    if args.digest:
        print(digest(json.load(sys.stdin)))
        return 0
    if not args.plan:
        ap.error("plan is required")
    with open(args.plan) as f:
        plan = json.load(f)
    problems = check(plan, [parse_allow(s) for s in args.allow])
    for p in problems:
        print(f"REFUSED {p}")
    if problems:
        return 1
    print(f"PASS: {len(plan.get('resource_changes', []))} resources, no unapproved changes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
