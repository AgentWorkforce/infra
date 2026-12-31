"""The session read API outcome alarm's semantics, on the exact strings tests/hosted.tftest.hcl pins.

LOCAL evaluation, not CloudWatch. Two small evaluators cover only the subsets the alarm uses, and refuse
anything else, so an edit outside them fails here instead of being half-evaluated:

- a CloudWatch Logs JSON filter subset: `{ T && T ... && (T || T) }`, where T is `$.field = "string"`
  (exact), `$.field = <number>` or `$.field >= <number>`; a missing field, or one of the other type,
  never matches;
- a metric-math subset: IF, FILL, >=, *, /, series ids and numbers, then the alarm's
  GreaterThanThreshold and notBreaching. Assumed semantics (CloudWatch metric-math docs): a series with
  no datapoint is missing; FILL(x, 0) supplies 0 for it when another series has a datapoint; a window
  with no datapoint in any series yields no value, and treat_missing_data decides. IF is chosen per datapoint,
  so the unselected branch's 0/0 at zero requests (NaN here) never reaches the alarm.

The log lines are the read API's real shapes (relayhistory-pipeline src/shared/log.ts logLine, written
by the src/session-read-api/app.ts "*" middleware and its handlers), as captured from the real app by
relayhistory-pipeline stacks/aws/__tests__/session-read-api-outcome.test.ts at 518696c5.
"""

import math
import os
import sys
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "gate"))
from zero_diff_gate import check  # noqa: E402  (the adoption gate the workflow runs)
TFTEST = os.path.join(HERE, "hosted.tftest.hcl")
REPLAY = "/v1/sessions/:sessionId/events"


def read_tftest():
    with open(TFTEST, encoding="utf-8") as f:
        return f.read()


def pinned():
    """The filter patterns and the default expression exactly as hosted.tftest.hcl asserts them."""
    text = read_tftest()

    def literal(after):
        m = re.search(re.escape(after) + r' == "((?:[^"\\]|\\.)*)"', text)
        if not m:
            raise AssertionError(f"no pinned literal after {after}")
        return m.group(1).replace('\\"', '"')

    expr = re.search(r'unavailable_pct = "((?:[^"\\]|\\.)*)" \}\n    \)', text)
    if not expr:
        raise AssertionError("no pinned default expression")
    return (
        literal('aws_cloudwatch_log_metric_filter.read_outcome["requests"].pattern'),
        literal('aws_cloudwatch_log_metric_filter.read_outcome["unavailable"].pattern'),
        expr.group(1),
    )


def matcher(pattern):
    m = re.fullmatch(r"\{ (.*) \}", pattern)
    if not m:
        raise ValueError(f"not a JSON filter: {pattern}")

    def term(t):
        tm = re.fullmatch(r'\$\.([a-z_]+) (=|>=) (?:"([^"*]*)"|(-?\d+))', t.strip())
        if not tm:
            raise ValueError(f"unsupported term: {t}")
        field, op, s, n = tm.groups()

        def test(line):
            v = line.get(field)
            if s is not None:
                return op == "=" and isinstance(v, str) and v == s
            if isinstance(v, bool) or not isinstance(v, (int, float)):
                return False
            return v == int(n) if op == "=" else v >= int(n)

        return test

    clauses = []
    for c in m.group(1).split(" && "):
        alt = re.fullmatch(r"\((.*)\)", c)
        terms = [term(t) for t in (alt.group(1).split(" || ") if alt else [c])]
        clauses.append(lambda line, terms=terms: any(t(line) for t in terms))
    return lambda line: all(c(line) for c in clauses)


def evaluate(expression, series):
    tokens = re.findall(r"\s*(>=|[A-Z]+|[a-z_]+|\d+(?:\.\d+)?|[(),*/])", expression)
    if "".join(tokens) != re.sub(r"\s+", "", expression):
        raise ValueError(f"unsupported expression: {expression}")
    pos = [0]
    present = any(v is not None for v in series.values())

    def peek():
        return tokens[pos[0]] if pos[0] < len(tokens) else None

    def eat(want=None):
        got = tokens[pos[0]]
        pos[0] += 1
        if want is not None and got != want:
            raise ValueError(f"expected {want}, got {got}")
        return got

    def primary():
        t = eat()
        if re.fullmatch(r"\d+(?:\.\d+)?", t):
            return float(t)
        if t == "IF":
            eat("(")
            c = comparison()
            eat(",")
            a = comparison()
            eat(",")
            b = comparison()
            eat(")")
            return None if c is None else (a if c != 0 else b)
        if t == "FILL":
            eat("(")
            v = comparison()
            eat(",")
            fill = float(eat())
            eat(")")
            return fill if v is None and present else v
        if t == "(":
            v = comparison()
            eat(")")
            return v
        if re.fullmatch(r"[a-z_]+", t):
            if t not in series:
                raise ValueError(f"unknown series {t}")
            return series[t]
        raise ValueError(f"unsupported token {t}")

    def product():
        v = primary()
        while peek() in ("*", "/"):
            op = eat()
            r = primary()
            if v is None or r is None:
                v = None
            elif op == "*":
                v = v * r
            else:
                v = v / r if r != 0 else math.nan  # only ever in the IF branch that is not selected
        return v

    def comparison():
        left = product()
        if peek() != ">=":
            return left
        eat()
        right = product()
        return None if left is None or right is None else (1.0 if left >= right else 0.0)

    out = comparison()
    if pos[0] != len(tokens):
        raise ValueError(f"trailing tokens in {expression}")
    return out


def request_line(route, status, ms=3):
    return {"ts": "2026-11-28T00:00:00.000Z", "level": "info", "service": "96bulls-session-read-api", "deployment": "stage",
            "deployment_id": "stage", "message": "session read", "route": route, "status": status, "duration_ms": ms,
            "correlation_id": "c"}


def reason_line(route, status, reason):
    return {"ts": "2026-11-28T00:00:00.000Z", "level": "info", "service": "96bulls-session-read-api", "deployment": "stage",
            "deployment_id": "stage", "message": "session read", "route": route, "reason": reason, "status": status,
            "correlation_id": "c"}


def init_failed_line():
    # relayhistory-pipeline src/session-read-api/lambda.ts createReadApiLambdaHandler: log.error before any route runs.
    return {"ts": "2026-11-28T00:00:00.000Z", "level": "error", "service": "96bulls-session-read-api", "deployment": "stage",
            "deployment_id": "stage", "message": "read api init failed", "error_code": "Error"}


def pinned_init():
    m = re.search(r'aws_cloudwatch_log_metric_filter\.read_init\[0\]\.pattern == "((?:[^"\\]|\\.)*)"', read_tftest())
    if not m:
        raise AssertionError("no pinned init-failure pattern")
    return m.group(1).replace('\\"', '"')


class InitFailure(unittest.TestCase):
    def test_init_failures_are_counted_only_by_their_own_filter(self):
        req, unavail, _ = pinned()
        init = matcher(pinned_init())
        line = init_failed_line()
        self.assertTrue(init(line))
        self.assertFalse(matcher(req)(line))
        self.assertFalse(matcher(unavail)(line))
        for other in (request_line(REPLAY, 503), reason_line(REPLAY, 503, "clickhouse_error")):
            self.assertFalse(init(other))


class Filters(unittest.TestCase):
    def setUp(self):
        req, unavail, _ = pinned()
        self.requests, self.unavailable = matcher(req), matcher(unavail)

    def count(self, lines):
        return sum(map(self.requests, lines)), sum(map(self.unavailable, lines))

    def test_mixed_traffic_counts_replay_only_once(self):
        lines = []
        lines += [request_line(REPLAY, 200) for _ in range(3)]
        for _ in range(2):  # 501 session_partial: the handler's reason line, then the request line
            lines += [reason_line(REPLAY, 501, "session_partial"), request_line(REPLAY, 501)]
        lines += [reason_line(REPLAY, 503, "clickhouse_error"), request_line(REPLAY, 503)]
        lines += [reason_line(REPLAY, 503, "session_partial"), request_line(REPLAY, 503)]
        lines += [request_line("/v1/sessions", 200) for _ in range(5)]
        for _ in range(4):  # a flag-disabled route answering 501 by design
            lines += [reason_line("/v1/sessions/:sessionId/summary", 501, "summary_not_configured"),
                      request_line("/v1/sessions/:sessionId/summary", 501)]
        lines += [request_line("/health", 200), request_line("/v1/*", 401)]
        self.assertEqual(self.count(lines), (7, 4))

    def test_reviewers_case_is_not_diluted(self):
        lines = [request_line(REPLAY, 501) for _ in range(20)] + [request_line("/v1/sessions", 200) for _ in range(100)]
        self.assertEqual(self.count(lines), (20, 20))

    def test_shape_edges(self):
        line = request_line(REPLAY, 501, 0)
        self.assertTrue(self.requests(line) and self.unavailable(line))
        self.assertFalse(self.unavailable(request_line(REPLAY, 200)))
        self.assertFalse(self.unavailable(request_line(REPLAY, 500)))
        self.assertFalse(self.requests({**line, "status": "501", "duration_ms": None}))
        self.assertFalse(self.requests({**line, "route": REPLAY + "/x"}))
        self.assertFalse(self.requests({**line, "message": "session read api pool error"}))
        self.assertFalse(self.requests(reason_line(REPLAY, 501, "session_partial")))

    def test_matcher_refuses_outside_its_subset(self):
        for bad in ['{ $.route = "/v1/*" }', "{ $.status != 200 }", "$.status = 501", '{ $.route EXISTS }']:
            with self.assertRaises(ValueError):
                matcher(bad)


class Ratio(unittest.TestCase):
    THRESHOLD = 50  # the default hosted.tftest.hcl pins

    def setUp(self):
        _, _, self.expression = pinned()

    def state(self, requests=None, unavailable=None):
        value = evaluate(self.expression, {"requests": requests, "unavailable": unavailable})
        if value is None:
            return "quiet"  # treat_missing_data = notBreaching
        return "breach" if value > self.THRESHOLD else "quiet"  # GreaterThanThreshold

    def test_pinned_default_expression(self):
        self.assertEqual(self.expression, "IF(FILL(requests, 0) >= 20, 100 * FILL(unavailable, 0) / requests, 0)")

    def test_low_volume_and_the_threshold_boundary(self):
        self.assertEqual(self.state(), "quiet")  # no datapoint at all
        self.assertEqual(self.state(0, 0), "quiet")  # log lines, no replay request (the divide is not selected)
        self.assertEqual(evaluate(self.expression, {"requests": 0.0, "unavailable": 0.0}), 0)
        self.assertEqual(self.state(19, 19), "quiet")  # below the minimum, however bad
        self.assertEqual(self.state(20, 10), "quiet")  # exactly 50% is not greater
        self.assertEqual(self.state(20, 11), "breach")
        self.assertEqual(self.state(20, 20), "breach")
        self.assertEqual(self.state(1000, 990), "breach")
        self.assertEqual(self.state(100), "quiet")  # unavailable series missing: 0%

    def test_configured_minimum_from_the_pinned_override(self):
        text = read_tftest()
        self.assertIn('unavailable_pct = "IF(FILL(requests, 0) >= 100, 100 * FILL(unavailable, 0) / requests, 0)"', text)
        e = "IF(FILL(requests, 0) >= 100, 100 * FILL(unavailable, 0) / requests, 0)"
        self.assertEqual(evaluate(e, {"requests": 99, "unavailable": 99}), 0)
        self.assertEqual(evaluate(e, {"requests": 100, "unavailable": 30}), 30)

    def test_evaluator_refuses_outside_its_subset(self):
        for bad in ["SUM(METRICS())", "IF(requests > 1, 1, 0)", "IF(FILL(other, 0) >= 1, 1, 0)"]:
            with self.assertRaises(ValueError):
                evaluate(bad, {"requests": 1.0})


class AdoptionGate(unittest.TestCase):
    """Enabling the alarm is never part of the import: the zero-diff gate refuses its creates in both modes."""

    CREATES = [
        'aws_cloudwatch_log_metric_filter.read_outcome["requests"]',
        'aws_cloudwatch_log_metric_filter.read_outcome["unavailable"]',
        "aws_cloudwatch_metric_alarm.read_outcome[0]",
        "aws_cloudwatch_log_metric_filter.read_init[0]",
        "aws_cloudwatch_metric_alarm.read_init[0]",
    ]

    def plan(self, *extra):
        changes = [{"address": "aws_sqs_queue.events", "change": {"actions": ["no-op"], "before": {}, "after": {}, "importing": {"id": "x"}}}]
        changes += [{"address": a, "change": {"actions": ["create"], "before": None, "after": {}}} for a in extra]
        return {"complete": True, "errored": False, "applyable": True, "resource_changes": changes}

    def test_unset_adds_nothing_to_the_import(self):
        self.assertEqual(check(self.plan(), [], import_only=True), [])

    def test_creates_are_refused_in_both_modes(self):
        for import_only in (True, False):
            problems = check(self.plan(*self.CREATES), [], import_only=import_only)
            for a in self.CREATES:
                self.assertTrue(any(a in p for p in problems), (import_only, a, problems))


if __name__ == "__main__":
    unittest.main()
