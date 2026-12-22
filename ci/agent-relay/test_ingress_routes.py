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
PUBLIC_PATHS = ("/cloud/shared", "/connect", "/cloud/connect")
CONTROL_PATHS = ("/cloud/api", "/login", "/relay-node", *MCP_PATHS, *PUBLIC_PATHS)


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
    def assert_routes(self, paths, expected=CONTROL_PATHS, chief=False, traefik=False):
        target = lambda p: p["backend"]["service"]
        control = [p for p in paths if target(p)["name"].endswith("relay-control")]
        want = []
        for p in expected:
            if traefik and p in PUBLIC_PATHS:
                want.extend(((p, "Exact"), (p + "/", "Prefix")))
            else:
                want.append((p, "Exact" if chief else "Prefix"))
        if chief:
            want += [(p + "/*", "ImplementationSpecific") for p in expected]
        self.assertEqual([(p["path"], p["pathType"]) for p in control], want)
        self.assertTrue(all(target(p)["port"] == {"number": 80} for p in control))
        self.assertEqual(paths[-1]["path"], "/*" if chief else "/")
        self.assertTrue(target(paths[-1])["name"].endswith("relay-webapp"))
        self.assertFalse(any(p["path"] in ("/.well-known", "/.well-known/*", "/dashboard/shared") for p in paths))

    def test_leaf_split_single_and_custom_base(self):
        for fixture, extra, expected in (
            ("default", (), CONTROL_PATHS),
            ("single-host", (), (*CONTROL_PATHS, "/api")),
            ("default", ("--set", "runtime.apiBasePath=/custom/api"),
             tuple(p.replace("/cloud", "/custom") for p in CONTROL_PATHS if p not in PUBLIC_PATHS) + PUBLIC_PATHS),
            ("default", ("--set", "runtime.apiBasePath=/api"),
             tuple(dict.fromkeys(p.replace("/cloud", "") for p in CONTROL_PATHS
                                 if p != "/cloud/.well-known" and p not in PUBLIC_PATHS)) + PUBLIC_PATHS),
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
                self.assertEqual(len(paths), 15 if single else 14)
                service = next(d for d in docs if d["kind"] == "Service" and d["metadata"]["name"] == "relay-control")
                config = json.loads(service["metadata"]["annotations"]["cloud.google.com/backend-config"])["default"]
                self.assertEqual(next(d for d in docs if d["kind"] == "BackendConfig" and d["metadata"]["name"] == config)["spec"]["timeoutSec"], 3600)

    def test_assistant_pages_are_opt_in_on_every_edge(self):
        eks = ("-f", "charts/agent-relay/values-eks.yaml", "-f", "charts/agent-relay/values-eks-rds-native.yaml",
               "--set", "eksIngress.enabled=true", "--set", "eksIngress.domain=relay.example.com",
               "--set", "eksIngress.certificateArn=arn:render-only")
        edges = (
            ("GKE", None, ("-f", "charts/agent-relay/values-gcp-proof.yaml", "-f", "charts/agent-relay/ci/gcp-proof-values.yaml")),
            ("EKS", "eksIngress", eks),
            ("EKS Chief", "eksIngress", (*eks, "--set", "eksIngress.chief.serviceName=relaychief-control")),
            ("Traefik", "traefikIngress", ("-f", "charts/agent-relay/values-gcp-proof.yaml", "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml")),
        )
        page = "/cloud/assistants"
        select = ("--set", "relay-control.selectedFeatures[0]=assistants")
        inherited = ("--set", "relay-control.selectedFeatures=null", "--set", "relay-control.extraEnv[0].name=SELFHOST_FEATURES",
                     "--set", "relay-control.extraEnv[0].value=usage\\, assistants")
        def routes(values, *extra):
            paths = dashboard(documents(run("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay", *values, *extra)))
            return [p["path"] for p in paths if p["path"].startswith(page)
                    and p["backend"]["service"]["name"].endswith("relay-control")]
        for name, key, values in edges:
            want = {"EKS Chief": [page, page + "/*"], "Traefik": [page, page + "/"]}.get(name, [page])
            with self.subTest(edge=name):
                self.assertEqual(routes(values), [])
                self.assertEqual(routes(values, "--set", "relay-control.selectedFeatures[0]=connect"), [])
                self.assertEqual(routes(values, *select), want)
                self.assertEqual(routes(values, *inherited), want)
                if key:  # a pinned list gets the page too, once
                    for pinned in (CONTROL_PATHS, (*CONTROL_PATHS, page)):
                        self.assertEqual(routes(values, *select, "--set-json", f"{key}.controlPaths={json.dumps(pinned)}"), want)
                refused = subprocess.run(("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay", *values, *select,
                                          "--set", f"relay-webapp.runtime.appPath={page}/x"), cwd=ROOT, text=True, capture_output=True)
                self.assertNotEqual(refused.returncode, 0)
                self.assertIn("overlaps /cloud/assistants", refused.stderr)
        leaf = ("helm", "template", "ci", "charts/relay-webapp", "-f", "charts/relay-webapp/ci/default-values.yaml")
        self.assert_routes(dashboard(documents(run(*leaf))))
        self.assert_routes(dashboard(documents(run(*leaf, "--set", "ingress.assistantPages=true"))), (*CONTROL_PATHS, page))

    def test_custom_dashboard_mount_keeps_public_path_when_features_off(self):
        edges = (
            ("leaf split", "charts/relay-webapp", ("-f", "charts/relay-webapp/ci/default-values.yaml"), "runtime.appPath"),
            ("leaf single", "charts/relay-webapp", ("-f", "charts/relay-webapp/ci/single-host-values.yaml"), "runtime.appPath"),
            ("GKE split", "charts/agent-relay", ("-f", "charts/agent-relay/values-gcp-proof.yaml", "-f", "charts/agent-relay/ci/gcp-proof-values.yaml", "--show-only", "templates/gke-ingress.yaml"), "relay-webapp.runtime.appPath"),
            ("GKE single", "charts/agent-relay", ("-f", "charts/agent-relay/values-gcp-proof.yaml", "-f", "charts/agent-relay/ci/gcp-proof-values.yaml", "-f", "charts/agent-relay/values-single-host-example.yaml", "--show-only", "templates/gke-ingress.yaml"), "relay-webapp.runtime.appPath"),
            ("EKS", "charts/agent-relay", ("-f", "charts/agent-relay/values-eks.yaml", "-f", "charts/agent-relay/values-eks-rds-native.yaml", "--set", "eksIngress.enabled=true", "--set", "eksIngress.domain=relay.example.com", "--set", "eksIngress.certificateArn=arn:render-only", "--show-only", "templates/eks-alb-ingress.yaml"), "relay-webapp.runtime.appPath"),
            ("EKS Chief", "charts/agent-relay", ("-f", "charts/agent-relay/values-eks.yaml", "-f", "charts/agent-relay/values-eks-rds-native.yaml", "--set", "eksIngress.enabled=true", "--set", "eksIngress.domain=relay.example.com", "--set", "eksIngress.certificateArn=arn:render-only", "--set", "eksIngress.chief.serviceName=relaychief-control", "--show-only", "templates/eks-alb-ingress.yaml"), "relay-webapp.runtime.appPath"),
            ("Traefik", "charts/agent-relay", ("-f", "charts/agent-relay/values-gcp-proof.yaml", "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml", "--show-only", "templates/traefik-ingress.yaml"), "relay-webapp.runtime.appPath"),
        )
        for name, chart, values, key in edges:
            for app, omitted in (("/connect", "/connect"), ("/connect/team", "/connect"),
                                 ("/cloud/connect/room", "/cloud/connect"),
                                 ("/cloud/shared", "/cloud/shared"),
                                 ("/connectors", None), ("/dashboard/shared", None)):
                with self.subTest(edge=name, app=app):
                    docs = documents(run("helm", "template", "ci", chart, "-n", "agent-relay",
                                         *values, "--set", f"{key}={app}"))
                    expected = tuple(p for p in CONTROL_PATHS if p != omitted)
                    if "single" in name:
                        expected += ("/api",)
                    self.assert_routes(dashboard(docs), expected, chief=name == "EKS Chief", traefik=name == "Traefik")

    def test_leaf_notes_warn_only_for_overlapping_mount(self):
        args = ("helm", "install", "ci", "charts/relay-webapp", "-f",
                "charts/relay-webapp/ci/default-values.yaml", "--dry-run=client")
        self.assertNotIn("Links for that feature will not reach Control", run(*args))
        for app, public in (("/connect/team", "/connect"),
                            ("/cloud/connect", "/cloud/connect"),
                            ("/cloud/shared/preview", "/cloud/shared")):
            with self.subTest(app=app):
                notes = run(*args, "--set", f"runtime.appPath={app}").split("NOTES:", 1)[1]
                self.assertIn(f"{app} keeps {public} on the dashboard", notes)

    def test_pinned_umbrella_control_paths_are_not_filtered_by_mount(self):
        edges = (
            ("EKS", "eksIngress", ("-f", "charts/agent-relay/values-eks.yaml",
             "-f", "charts/agent-relay/values-eks-rds-native.yaml",
             "--set", "eksIngress.enabled=true", "--set", "eksIngress.domain=relay.example.com",
             "--set", "eksIngress.certificateArn=arn:render-only")),
            ("Traefik", "traefikIngress", ("-f", "charts/agent-relay/values-gcp-proof.yaml",
             "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml")),
        )
        for name, edge, values in edges:
            with self.subTest(edge=name):
                docs = documents(run("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
                                     *values, "--set", "relay-webapp.runtime.appPath=/connect/team",
                                     "--set-json", f"{edge}.controlPaths={json.dumps(CONTROL_PATHS)}"))
                self.assert_routes(dashboard(docs), traefik=name == "Traefik")

    def test_umbrella_rejects_enabled_feature_overlapping_mount(self):
        edges = (
            ("GKE", ("-f", "charts/agent-relay/values-gcp-proof.yaml", "-f", "charts/agent-relay/ci/gcp-proof-values.yaml")),
            ("EKS", ("-f", "charts/agent-relay/values-eks.yaml", "-f", "charts/agent-relay/values-eks-rds-native.yaml",
                     "--set", "eksIngress.enabled=true", "--set", "eksIngress.domain=relay.example.com",
                     "--set", "eksIngress.certificateArn=arn:render-only")),
            ("EKS Chief", ("-f", "charts/agent-relay/values-eks.yaml", "-f", "charts/agent-relay/values-eks-rds-native.yaml",
                           "--set", "eksIngress.enabled=true", "--set", "eksIngress.domain=relay.example.com",
                           "--set", "eksIngress.certificateArn=arn:render-only", "--set", "eksIngress.chief.serviceName=relaychief-control")),
            ("Traefik", ("-f", "charts/agent-relay/values-gcp-proof.yaml", "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml")),
        )
        for edge, values in edges:
            with self.subTest(edge=edge, app="/connectors", flag="both"):
                docs = documents(run("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay", *values,
                                     "--set", "relay-webapp.runtime.appPath=/connectors",
                                     "--set", "relay-control.sessionShares.enabled=true",
                                     "--set", "relay-control.selectedFeatures[0]=connect"))
                self.assert_routes(dashboard(docs), chief=edge == "EKS Chief", traefik=edge == "Traefik")
            for app, flag, failure in (("/cloud/shared/preview", "relay-control.sessionShares.enabled=true", "/cloud/shared"),
                                       ("/connect/team", "relay-control.selectedFeatures[0]=connect", "Connect public path"),
                                       ("/cloud/connect/room", "relay-control.selectedFeatures[0]=connect", "Connect public path")):
                with self.subTest(edge=edge, app=app, flag=flag):
                    command = ("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay", *values,
                               "--set", f"relay-webapp.runtime.appPath={app}", "--set", flag)
                    result = subprocess.run(command, cwd=ROOT, text=True, capture_output=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(failure, result.stderr)
                    # The other public feature may be enabled with this mount.
                    other = ("relay-control.selectedFeatures[0]=connect" if "shared" in app
                             else "relay-control.sessionShares.enabled=true")
                    docs = documents(run(*command[:-2], "--set", other))
                    omitted = "/cloud/shared" if "shared" in app else ("/cloud/connect" if app.startswith("/cloud/connect") else "/connect")
                    expected = tuple(p for p in CONTROL_PATHS if p != omitted)
                    self.assert_routes(dashboard(docs), expected, chief=edge == "EKS Chief", traefik=edge == "Traefik")
        for source in (("--set", "relay-control.extraEnv[0].value=connect"),
                       ("--set", "relay-control.extraEnv[0].valueFrom.configMapKeyRef.name=features",
                        "--set", "relay-control.extraEnv[0].valueFrom.configMapKeyRef.key=selection")):
            result = subprocess.run(("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
                                     *edges[0][1], "--set", "relay-webapp.runtime.appPath=/connect/team",
                                     "--set", "relay-control.selectedFeatures=null",
                                     "--set", "relay-control.extraEnv[0].name=SELFHOST_FEATURES", *source),
                                    cwd=ROOT, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("overlaps a Connect public path", result.stderr)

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
                    # Each extra edge is a separate ALB. One manifest path can
                    # become one listener rule; keep below the default 100-rule
                    # ALB quota even with Chief's Exact + wildcard expansion.
                    self.assertLessEqual(
                        max(sum(len(rule["http"]["paths"]) for rule in doc["spec"]["rules"])
                            for doc in docs if doc["kind"] == "Ingress"), 100)

    def test_azure(self):
        # The AKS edge is rendered by the chart (traefikIngress); the frozen
        # pre-chart file stays a fixture (ci/agent-relay/test_traefik_ingress.py).
        self.assert_routes(dashboard(documents((ROOT / "ci/agent-relay/fixtures/aks-traefik-ingress.yaml").read_text()), "__HOST_ROOT__"), traefik=True)
        docs = documents(run(
            "helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
            "-f", "charts/agent-relay/values-gcp-proof.yaml",
            "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml",
            "--show-only", "templates/traefik-ingress.yaml"))
        self.assert_routes(dashboard(docs, "gcp-proof.agentrelay.com"), traefik=True)

    def test_pinned_edge_lists_refuse_public_feature_without_route(self):
        edges = (
            ("eksIngress", ("-f", "charts/agent-relay/values-eks.yaml",
                            "-f", "charts/agent-relay/values-eks-rds-native.yaml",
                            "--set", "eksIngress.enabled=true",
                            "--set", "eksIngress.domain=relay.example.com",
                            "--set", "eksIngress.certificateArn=arn:render-only")),
            ("traefikIngress", ("-f", "charts/agent-relay/values-gcp-proof.yaml",
                                "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml")),
        )
        for edge, values in edges:
            for feature, settings, path in (
                ("share", ("--set", "relay-control.sessionShares.enabled=true"), "/cloud/shared"),
                ("connect", ("--set", "relay-control.selectedFeatures={connect}"), "/connect"),
                ("extraEnv connect", ("--set", "relay-control.extraEnv[0].name=SELFHOST_FEATURES",
                                      "--set-string", "relay-control.extraEnv[0].value=connect"), "/connect"),
            ):
                with self.subTest(edge=edge, feature=feature):
                    result = subprocess.run(("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
                                             *values, "--set", f"{edge}.controlPaths={{/cloud/api,/login}}",
                                             *settings, "--show-only",
                                             f"templates/{'eks-alb' if edge == 'eksIngress' else 'traefik'}-ingress.yaml"),
                                            cwd=ROOT, text=True, capture_output=True)
                    self.assertNotEqual(result.returncode, 0)
                    if feature == "extraEnv connect":
                        self.assertTrue(f"{edge}.controlPaths must include {path}" in result.stderr or
                                        "SELFHOST_FEATURES is managed by structured chart values" in result.stderr,
                                        result.stderr)
                    else:
                        self.assertIn(f"{edge}.controlPaths must include {path}", result.stderr)

    def test_connect_value_from_cannot_hide_public_route_selection(self):
        for edge, values, template in (
            ("eksIngress", ("-f", "charts/agent-relay/values-eks.yaml",
                            "-f", "charts/agent-relay/values-eks-rds-native.yaml",
                            "--set", "eksIngress.enabled=true",
                            "--set", "eksIngress.domain=relay.example.com",
                            "--set", "eksIngress.certificateArn=arn:render-only"), "eks-alb"),
            ("traefikIngress", ("-f", "charts/agent-relay/values-gcp-proof.yaml",
                                "-f", "charts/agent-relay/ci/traefik-ingress-values.yaml"), "traefik"),
        ):
            with self.subTest(edge=edge):
                command = ("helm", "template", "ci", "charts/agent-relay", "-n", "agent-relay",
                           *values, "--set", "relay-control.selectedFeatures=null",
                           "--set", "relay-control.extraEnv[0].name=SELFHOST_FEATURES",
                           "--set", "relay-control.extraEnv[0].valueFrom.configMapKeyRef.name=features",
                           "--set", "relay-control.extraEnv[0].valueFrom.configMapKeyRef.key=selection",
                           "--show-only", f"templates/{template}-ingress.yaml")
                result = subprocess.run((*command, "--set", f"{edge}.controlPaths={{/cloud/api,/login}}"),
                                        cwd=ROOT, text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"{edge}.controlPaths cannot verify", result.stderr)
                self.assertIn("add /connect and /cloud/connect to controlPaths, or use relay-control.selectedFeatures", result.stderr)
                with_routes = subprocess.run(command, cwd=ROOT, text=True, capture_output=True)
                self.assertEqual(with_routes.returncode, 0, with_routes.stderr)


if __name__ == "__main__":
    unittest.main()
