#!/usr/bin/env python3
"""Offline drift contract for dashboard-origin Control routing on every edge."""
import json
import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
# Control 0.5.24, edad6432: src/mcp/{routes,oauth/routes,oauth/protocol}.ts.
MCP_PATHS = (
    "/mcp", "/cloud/mcp", "/.well-known/oauth-protected-resource",
    "/.well-known/oauth-authorization-server", "/.well-known/openid-configuration",
    "/cloud/.well-known", "/cloud/oauth",
)
CONTROL_PATHS = ("/cloud/api", "/login", "/relay-node", *MCP_PATHS)


def run(*args, env=None):
    return subprocess.check_output(args, cwd=ROOT, env=env, text=True)


def documents(raw):
    # yq is already required by both chart render suites; no Python YAML dependency.
    result = subprocess.run(["yq", "-o=json", "-I=0", "."], input=raw,
                            text=True, capture_output=True, check=True)
    return [json.loads(line) for line in result.stdout.splitlines() if line != "null"]


def dashboard(docs, host=None):
    return next(rule["http"]["paths"] for doc in docs if doc["kind"] == "Ingress"
                for rule in doc["spec"]["rules"]
                if (host is None or rule["host"] == host)
                and any(p["backend"]["service"]["name"].endswith("relay-webapp")
                        for p in rule["http"]["paths"]))


class Routes(unittest.TestCase):
    def assert_routes(self, paths, expected=CONTROL_PATHS, chief=False):
        target = lambda p: p["backend"]["service"]
        control = [p for p in paths if target(p)["name"].endswith("relay-control")]
        want = [(p, "Exact" if chief else "Prefix") for p in expected]
        if chief:
            want += [(p + "/*", "ImplementationSpecific") for p in expected]
        self.assertEqual([(p["path"], p["pathType"]) for p in control], want)
        self.assertTrue(all(target(p)["port"] == {"number": 80} for p in control))
        self.assertEqual(paths[-1]["path"], "/*" if chief else "/")
        self.assertTrue(target(paths[-1])["name"].endswith("relay-webapp"))
        self.assertFalse(any(p["path"] in ("/.well-known", "/.well-known/*") for p in paths))

    def test_leaf_split_single_and_custom_base(self):
        for fixture, extra, expected in (
            ("default", (), CONTROL_PATHS),
            ("single-host", (), (*CONTROL_PATHS, "/api")),
            ("default", ("--set", "runtime.apiBasePath=/custom/api"),
             tuple(p.replace("/cloud", "/custom") for p in CONTROL_PATHS)),
            ("default", ("--set", "runtime.apiBasePath=/api"),
             tuple(dict.fromkeys(p.replace("/cloud", "") for p in CONTROL_PATHS
                                 if p != "/cloud/.well-known"))),
        ):
            with self.subTest(fixture=fixture, extra=extra):
                docs = documents(run("helm", "template", "ci", "charts/relay-webapp", "-f",
                                     f"charts/relay-webapp/ci/{fixture}-values.yaml", *extra))
                self.assert_routes(dashboard(docs), expected)

    def test_gke_split_and_single(self):
        for single in (False, True):
            with self.subTest(single=single):
                extra = ("-f", "charts/agent-relay/values-single-host-example.yaml") if single else ()
                docs = documents(run("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
                                     "-f", "charts/agent-relay/values-gcp-proof.yaml",
                                     "-f", "charts/agent-relay/ci/gcp-proof-values.yaml", *extra))
                paths = dashboard(docs)
                self.assert_routes(paths, (*CONTROL_PATHS, "/api") if single else CONTROL_PATHS)
                self.assertEqual(len(paths), 12 if single else 11)
                service = next(d for d in docs if d["kind"] == "Service" and d["metadata"]["name"] == "relay-control")
                config = json.loads(service["metadata"]["annotations"]["cloud.google.com/backend-config"])["default"]
                self.assertEqual(next(d for d in docs if d["kind"] == "BackendConfig" and d["metadata"]["name"] == config)["spec"]["timeoutSec"], 3600)

    def test_gke_exact_control_discovery(self):
        args = ("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
                "-f", "charts/agent-relay/values-gcp-proof.yaml",
                "-f", "charts/agent-relay/ci/gcp-proof-values.yaml",
                "--show-only", "templates/gke-ingress.yaml")
        legacy = next(d for d in documents(run(*args)) if d["kind"] == "Ingress")
        restricted = next(d for d in documents(run(
            *args, "-f", "charts/agent-relay/values-gcp-control-discovery.yaml")) if d["kind"] == "Ingress")
        root, api, cast, history = restricted["spec"]["rules"]
        discovery = {
            "/.well-known/oauth-authorization-server/cloud",
            "/.well-known/openid-configuration/cloud",
            "/.well-known/oauth-protected-resource/mcp",
            "/.well-known/oauth-protected-resource/cloud/api/v1/mcp/shared-sessions",
            "/cloud/.well-known/oauth-authorization-server",
            "/cloud/.well-known/openid-configuration",
            "/cloud/.well-known/oauth-protected-resource/cloud/api/v1/mcp/shared-sessions",
        }
        delegation_keys = {
            "/.well-known/relay-delegation-keys.json",
            "/cloud/.well-known/relay-delegation-keys.json",
        }
        combined_paths = discovery | delegation_keys
        combined = next(d for d in documents(run(
            *args, "--set-json",
            "gkeIngress.controlDiscoveryPaths=" + json.dumps(sorted(combined_paths)),
        )) if d["kind"] == "Ingress")
        for ingress, expected in ((restricted, discovery), (combined, combined_paths)):
            for rule in ingress["spec"]["rules"][:2]:
                with self.subTest(host=rule["host"], delegation=expected == combined_paths):
                    paths = {p["path"]: p for p in rule["http"]["paths"]}
                    self.assertEqual({name for name in paths if "/.well-known" in name}, expected)
                    for name in expected:
                        self.assertEqual(paths[name]["pathType"], "Exact")
                        self.assertEqual(paths[name]["backend"]["service"],
                                         {"name": "relay-control", "port": {"number": 80}})
        api_paths = {p["path"]: p["pathType"] for p in api["http"]["paths"]}
        self.assertEqual(api_paths["/"], "Exact")
        self.assertEqual(api_paths["/readyz"], "Exact")
        self.assertEqual(api_paths["/cloud/api"], "Prefix")
        self.assertEqual(api_paths["/relay-node"], "Prefix")
        self.assertNotIn("/internal", api_paths)
        self.assertNotIn("defaultBackend", restricted["spec"])
        self.assertEqual(root["http"]["paths"][-1]["backend"]["service"]["name"], "relay-webapp")
        self.assertEqual([cast, history], legacy["spec"]["rules"][2:])

        for invalid in (["/.well-known"], ["/cloud/.well-known/*"],
                        ["/.well-known/../internal"], ["/.well-known/a", "/.well-known/a"]):
            with self.subTest(invalid=invalid):
                result = subprocess.run((*args, "--set-json",
                                         "gkeIngress.controlDiscoveryPaths=" + json.dumps(invalid)),
                                        cwd=ROOT, text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("gkeIngress.controlDiscoveryPaths", result.stderr)

    def test_eks_with_chief_and_flows(self):
        for chief in (False, True):
            for flows in (False, True):
                with self.subTest(chief=chief, flows=flows):
                    # Fixtures must not inherit an operator's install settings.
                    clean_env = {k: v for k, v in os.environ.items()
                                 if not k.startswith("EKS_ALB_") and k != "EKS_INGRESS_CLASS"}
                    env = {**clean_env, "EKS_ALB_DOMAIN": "relay.example.com", "EKS_ALB_CERT_ARN": "render-only",
                           "EKS_ALB_CHIEF_SERVICE": "relaychief-control" if chief else "",
                           "EKS_ALB_RELAYFILE_CONTROL": str(flows).lower()}
                    self.assert_routes(dashboard(documents(run("bash", "scripts/selfhost/eks-alb-ingress.sh", env=env))), chief=chief)

    def test_eks_chart_with_chief_and_flows(self):
        for chief in (False, True):
            for flows in (False, True):
                with self.subTest(chief=chief, flows=flows):
                    docs = documents(run(
                        "helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
                        "-f", "charts/agent-relay/values-eks.yaml",
                        "-f", "charts/agent-relay/values-eks-rds-native.yaml",
                        "--set", "eksIngress.enabled=true",
                        "--set", "eksIngress.domain=relay.example.com",
                        "--set", "eksIngress.certificateArn=arn:render-only",
                        "--set", "eksIngress.chief.serviceName=" + ("relaychief-control" if chief else ""),
                        "--set", "eksIngress.flows.enabled=" + str(flows).lower(),
                        "--show-only", "templates/eks-alb-ingress.yaml"))
                    self.assert_routes(dashboard(docs), chief=chief)

    def test_azure(self):
        # The AKS edge is rendered by the chart (traefikIngress); the frozen
        # pre-chart file stays a fixture (ci/agent-relay/test_traefik_ingress.py).
        self.assert_routes(dashboard(documents((ROOT / "ci/agent-relay/fixtures/aks-traefik-ingress.yaml").read_text()), "__HOST_ROOT__"))
        docs = documents(run(
            "helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
            "-f", "charts/agent-relay/values-gcp-proof.yaml",
            "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml",
            "--show-only", "templates/traefik-ingress.yaml"))
        self.assert_routes(dashboard(docs, "gcp-proof.agentrelay.com"))


if __name__ == "__main__":
    unittest.main()
