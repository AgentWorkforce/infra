#!/usr/bin/env python3
"""Drift contract for self-hosted/edge-routes.json, the edge route registry.

The registry decides which public paths machine callers reach without staff
sign-in (the Cloud Armor vendor rule and the Cloudflare Access Bypass). It
fails when:
  - the chart's gate-only History routes and the registry disagree (a new
    History route must be classed vendor or staff);
  - a relay-control MCP resource or OAuth endpoint (pinned snapshot; checked
    against a checkout when RELAY_CONTROL_DIR is set) is not reachable by
    vendors, or the browser-only authorize page is;
  - a vendor api route is not routed to relay-control by the chart;
  - the generated docs blocks are stale;
  - the probe passes a path-wide Bypass.
"""
import importlib.util
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("edge_routes", ROOT / "scripts/selfhost/edge-routes.py")
edge_routes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(edge_routes)
REG = edge_routes.load()
HELPERS = (ROOT / "charts/agent-relay/templates/_helpers.tpl").read_text()


def covers(route, path):
    """Cloud Armor path_prefixes are segment-bounded: p matches p and p/..."""
    p = route["path"]
    return path == p or path.startswith(p + "/")


def vendor_covers(host, path):
    return any(r["host"] == host and covers(r, path) for r in REG["vendor_routes"])


def helper_list(name):
    body = re.search(r'define "%s".*?\{\{- end' % re.escape(name), HELPERS, re.S).group(0)
    return re.findall(r'"(/[^"]*)"', body)


def relay_control_public_paths(rc):
    base = rc["app_base_path"]
    resources = [public or base + path for path, public in rc["resources"].items()]
    endpoints = {k: base + v for k, v in rc["endpoints"].items()}
    metadata = []
    for path, public in rc["resources"].items():
        metadata.append("/.well-known/oauth-protected-resource" + (public or base + path))
        metadata.append(base + "/.well-known/oauth-protected-resource" + (public or base + path))
    for doc in ("oauth-authorization-server", "openid-configuration"):
        metadata += [f"/.well-known/{doc}{base}", f"{base}/.well-known/{doc}"]
    return resources, endpoints, metadata


class Registry(unittest.TestCase):
    def test_shape(self):
        seen = set()
        for kind in ("vendor_routes", "staff_routes"):
            for r in REG[kind]:
                self.assertIn(r["host"], ("api", "history"), r)
                self.assertIn(r["match"], ("exact", "prefix"), r)
                self.assertRegex(r["path"], r"^/[A-Za-z0-9._/-]*[A-Za-z0-9._-]$", r)
                self.assertNotIn((r["host"], r["path"]), seen, r)
                seen.add((r["host"], r["path"]))

    def test_no_staff_route_is_opened_by_a_vendor_route(self):
        for s in REG["staff_routes"]:
            self.assertFalse(vendor_covers(s["host"], s["path"]),
                             f'staff route {s["path"]} sits under a vendor prefix')


class ChartRoutes(unittest.TestCase):
    def test_history_routes_match_the_chart_gate_routes(self):
        chart = {(p, "exact") for p in helper_list("agent-relay.gate.historyExact")}
        chart |= {(p, "prefix") for p in helper_list("agent-relay.gate.historyPrefix")}
        reg = {(r["path"], r["match"]) for k in ("vendor_routes", "staff_routes")
               for r in REG[k] if r["host"] == "history"}
        self.assertEqual(reg, chart, "a gated History route is missing from, or extra in, "
                         "self-hosted/edge-routes.json; class it vendor or staff")

    def test_vendor_api_routes_reach_relay_control(self):
        control = helper_list("agent-relay.eksDefaultControlPaths")
        for r in REG["vendor_routes"]:
            if r["host"] != "api":
                continue
            routed = any(r["path"] == c or r["path"].startswith(c + "/") or c.startswith(r["path"] + "/")
                         for c in control)
            self.assertTrue(routed, f'{r["path"]} is not routed to relay-control by the chart')


class RelayControlContract(unittest.TestCase):
    rc = REG["relay_control"]

    def test_machine_paths_are_vendor_routes(self):
        resources, endpoints, metadata = relay_control_public_paths(self.rc)
        browser = set(self.rc["browser_endpoints"])
        machine = resources + metadata + [p for k, p in endpoints.items() if k not in browser]
        for path in machine:
            self.assertTrue(vendor_covers("api", path), f"{path} (relay-control) is not a vendor route")

    def test_browser_endpoints_stay_behind_access(self):
        _, endpoints, _ = relay_control_public_paths(self.rc)
        for k in self.rc["browser_endpoints"]:
            self.assertFalse(vendor_covers("api", endpoints[k]), f"{endpoints[k]} must not be a vendor route")
            self.assertTrue(any(r["host"] == "api" and covers(r, endpoints[k]) for r in REG["staff_routes"]))

    @unittest.skipUnless(os.environ.get("RELAY_CONTROL_DIR"), "set RELAY_CONTROL_DIR to check a relay-control checkout")
    def test_snapshot_matches_relay_control_checkout(self):
        src = (Path(os.environ["RELAY_CONTROL_DIR"]) / "src/mcp/oauth/protocol.ts").read_text()
        base = re.search(r'APP_BASE_PATH = "([^"]+)"', src).group(1)
        union = re.search(r"type McpOAuthResourcePath = ([^;]+);", src).group(1)
        resources = dict.fromkeys(re.findall(r'"([^"]+)"', union))
        for path, public in re.findall(r'"([^"]+)": \{[^}]*?publicPath: "([^"]+)"', src):
            resources[path] = public
        block = re.search(r"ENDPOINT_PATHS = \{(.*?)\}", src, re.S).group(1)
        endpoints = dict(re.findall(r'(\w+): "([^"]+)"', block))
        self.assertEqual(base, self.rc["app_base_path"])
        self.assertEqual(resources, self.rc["resources"], "update relay_control.resources and vendor_routes")
        self.assertEqual(endpoints, self.rc["endpoints"], "update relay_control.endpoints and vendor_routes")


def block(text, begin, end):
    m = re.search(re.escape(begin) + r"\n(.*?)\n[ \t]*" + re.escape(end), text, re.S)
    assert m, f"markers {begin} .. {end} not found"
    return m.group(1)


class GeneratedDocs(unittest.TestCase):
    def test_access_runbook_table(self):
        text = (ROOT / "docs/gcp-install/CLOUDFLARE-ACCESS.md").read_text()
        self.assertEqual(block(text, "<!-- edge-routes:table:begin -->", "<!-- edge-routes:table:end -->"),
                         edge_routes.markdown(REG), "run: scripts/selfhost/edge-routes.py markdown")

    def test_access_runbook_bypass_list(self):
        text = (ROOT / "docs/gcp-install/CLOUDFLARE-ACCESS.md").read_text()
        want = "\n".join(edge_routes.access_bypass(REG, {"api": "api.<domain>", "history": "history.<domain>"}))
        self.assertEqual(block(text, "<!-- edge-routes:bypass:begin -->\n```text", "```\n<!-- edge-routes:bypass:end -->"), want)

    def test_edge_hardening_vendor_rule(self):
        text = (ROOT / "docs/gcp-install/3-EDGE-HARDENING.md").read_text()
        got = block(text, "# edge-routes:vendors:begin", "# edge-routes:vendors:end")
        got = "\n".join(line[7:] if line.startswith("       ") else line for line in got.splitlines())
        want = edge_routes.tfvars(REG, "api.<domain>", "history.<domain>", ["<vendor range>", "<your range>"])
        self.assertEqual(got.rstrip(","), want)

    def test_access_bypass_forms(self):
        out = edge_routes.access_bypass(REG, {"api": "a", "history": "h"})
        self.assertIn("h/v1/ingest", out)
        self.assertNotIn("h/v1/ingest/*", out)
        self.assertIn("h/v1/sessions", out)
        self.assertIn("h/v1/sessions/*", out)


class Probe(unittest.TestCase):
    """The probe against a stub curl: passes only when Access stops every forged header."""

    def run_probe(self, bypassed_path):
        with tempfile.TemporaryDirectory() as d:
            curl = Path(d) / "curl"
            curl.write_text("#!/usr/bin/env bash\n"
                            'url="${@: -1}"\n'
                            f'case "$url" in *{bypassed_path}*) printf "401 ";; '
                            '*) printf "302 https://team.cloudflareaccess.com/cdn-cgi/access/login";; esac\n')
            curl.chmod(0o755)
            env = dict(os.environ, PATH=f"{d}:{os.environ['PATH']}")
            return subprocess.run(
                ["bash", str(ROOT / "scripts/selfhost/probe-access-invariant.sh"), "--app-host", "app.example.com",
                 "--api-host", "api.example.com", "--cast-host", "cast.example.com", "--history-host", "history.example.com"],
                env=env, capture_output=True, text=True)

    def test_all_stopped_passes(self):
        r = self.run_probe("/nothing-bypassed")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        n = len(REG["vendor_routes"])
        self.assertEqual(r.stdout.count("ok    vendor"), n)

    def test_path_wide_bypass_fails(self):
        r = self.run_probe("/v1/ingest")
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAIL  vendor history.example.com/v1/ingest", r.stdout)


if __name__ == "__main__":
    unittest.main()
