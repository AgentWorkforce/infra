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
    """The registry's own meaning: exact matches the path, prefix the path and its children."""
    p = route["path"]
    return path == p or (route["match"] == "prefix" and path.startswith(p + "/"))


def armor_covers(route, path):
    """What Cloud Armor deploys: every path_prefixes entry is a segment-bounded prefix."""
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
            self.assertFalse(any(v["host"] == s["host"] and armor_covers(v, s["path"]) for v in REG["vendor_routes"]),
                             f'staff route {s["path"]} sits under a vendor route as Cloud Armor applies it')
            self.assertFalse(any(v["host"] == s["host"] and covers(s, v["path"]) for v in REG["vendor_routes"]),
                             f'a vendor route sits under staff route {s["path"]}')


class ChartRoutes(unittest.TestCase):
    def test_history_routes_match_the_chart_gate_routes(self):
        chart = {(p, "exact") for p in helper_list("agent-relay.gate.historyExact")}
        chart |= {(p, "prefix") for p in helper_list("agent-relay.gate.historyPrefix")}
        reg = {(r["path"], r["match"]) for k in ("vendor", "staff")
               for r in edge_routes.routes(REG, k) if r["host"] == "history"}
        self.assertEqual(reg, chart, "a gated History route is missing from, or extra in, "
                         "self-hosted/edge-routes.json; class it vendor or staff")

    def test_vendor_api_routes_reach_relay_control(self):
        control = helper_list("agent-relay.eksDefaultControlPaths")
        for r in REG["vendor_routes"]:
            if r["host"] != "api":
                continue
            routed = any(r["path"] == c or r["path"].startswith(c + "/") for c in control)
            self.assertTrue(routed, f'{r["path"]} is not routed to relay-control by the chart')


    def test_native_upload_routes_are_vendor_routes(self):
        tpl = (ROOT / "charts/agent-relay/templates/gke-ingress.yaml").read_text()
        block = re.search(r"# Native upload endpoints.*?range \$path := list ([^}]+)\}\}", tpl, re.S).group(1)
        native = edge_routes.routes(REG, native=True)
        for path in re.findall(r'"(/[^"]+)"', block):
            self.assertTrue(any(r["host"] == "history" and covers(r, path) for r in native),
                            f"native upload route {path} is not a native vendor route")


    def test_native_mode_keeps_every_shared_route(self):
        gate = {(r["host"], r["path"]) for r in edge_routes.routes(REG)}
        native = {(r["host"], r["path"]) for r in edge_routes.routes(REG, native=True)}
        self.assertEqual(native, (gate - {("history", "/v1/ingest")}) | {("history", "/v1/turns")})
        out = edge_routes.tfvars(REG, {"api": "a", "history": "h"}, ["x"], native=True)
        self.assertNotIn("path_prefixes = []", out)
        self.assertIn('"/mcp"', out)
        self.assertIn('"/v1/sessions"', out)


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
        want = edge_routes.tfvars(REG, {"api": "api.<domain>", "history": "history.<domain>"}, ["<vendor range>", "<your range>"])
        self.assertEqual(got.rstrip(","), want)

    def test_tfvars_keeps_each_route_on_its_host(self):
        out = edge_routes.tfvars(REG, {"api": "a.example", "history": "h.example"}, ["192.0.2.0/24"])
        api_rule, history_rule = out.split("},\n")
        self.assertIn('"a.example"', api_rule)
        self.assertNotIn("/v1/ingest", api_rule)
        self.assertNotIn("/mcp", history_rule)
        self.assertNotIn("/v1/turns", out)
        self.assertIn("/v1/turns", edge_routes.tfvars(REG, {"api": "a", "history": "h"}, ["x"], native=True))

    def test_access_bypass_forms(self):
        out = edge_routes.access_bypass(REG, {"api": "a", "history": "h"})
        self.assertIn("h/v1/ingest", out)
        self.assertNotIn("h/v1/ingest/*", out)
        self.assertIn("h/v1/sessions", out)
        self.assertIn("h/v1/sessions/*", out)


class Probe(unittest.TestCase):
    """The probe against a stub curl: passes only when Access stops every forged header."""

    ACCESS_PAGE = "HTTP/2 403\\r\\nServer: cloudflare\\r\\n\\r\\n<html><head><title>Error \u30fb Cloudflare Access</title>"
    ORIGIN_PAGE = "HTTP/2 403\\r\\nServer: Google Frontend\\r\\n\\r\\n<html><head><title>Forbidden</title>"

    def run_probe(self, bypassed_path, redirect="https://team.cloudflareaccess.com/cdn-cgi/access/login", extra=(),
                  blocked_path="/nothing-blocked", blocked_page=None):
        page = blocked_page or self.ACCESS_PAGE
        with tempfile.TemporaryDirectory() as d:
            curl = Path(d) / "curl"
            curl.write_text("#!/usr/bin/env bash\n"
                            'url="${@: -1}"\n'
                            'case " $* " in *" -D "*) printf "%b" "$PAGE"; exit 0;; esac\n'
                            f'case "$url" in *{bypassed_path}*) printf "401 ";; *{blocked_path}*) printf "403 ";; '
                            f'*) printf "302 {redirect}";; esac\n')
            curl.chmod(0o755)
            env = dict(os.environ, PATH=f"{d}:{os.environ['PATH']}", PAGE=page)
            return subprocess.run(
                ["bash", str(ROOT / "scripts/selfhost/probe-access-invariant.sh"), "--app-host", "app.example.com",
                 "--api-host", "api.example.com", "--cast-host", "cast.example.com", "--history-host", "history.example.com", *extra],
                env=env, capture_output=True, text=True)

    def test_all_stopped_passes(self):
        r = self.run_probe("/nothing-bypassed")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        n = len(edge_routes.routes(REG))
        self.assertEqual(r.stdout.count("ok    vendor"), 2 * n)

    def test_path_wide_bypass_fails(self):
        r = self.run_probe("/v1/ingest")
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAIL  vendor history.example.com/v1/ingest", r.stdout)

    def test_bypass_on_a_child_of_an_exact_route_fails(self):
        r = self.run_probe("/v1/events/probe")
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAIL  vendor history.example.com/v1/events/probe", r.stdout)

    def test_off_domain_redirect_fails(self):
        r = self.run_probe("/nothing-bypassed", redirect="https://evil.example/x.cloudflareaccess.com/")
        self.assertEqual(r.returncode, 1)

    def test_access_block_page_counts_as_stopped(self):
        r = self.run_probe("/nothing-bypassed", blocked_path="/v1/ingest")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("ok    vendor history.example.com/v1/ingest", r.stdout)

    def test_origin_403_is_not_access(self):
        r = self.run_probe("/nothing-bypassed", blocked_path="/v1/ingest", blocked_page=self.ORIGIN_PAGE)
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAIL  vendor history.example.com/v1/ingest  -> 403", r.stdout)

    def test_direct_check_requires_the_secret(self):
        r = self.run_probe("/nothing-bypassed", extra=("--lb-ip", "192.0.2.1"))
        self.assertEqual(r.returncode, 2)

    def test_missing_option_value_prints_usage(self):
        r = self.run_probe("/nothing-bypassed", extra=("--lb-ip",))
        self.assertEqual(r.returncode, 2)
        self.assertIn("usage:", r.stderr)


if __name__ == "__main__":
    unittest.main()
