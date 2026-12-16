"""Native History path/origin admission. Helm rendering only; no cluster calls."""
import copy
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
import yaml

ROOT = Path(__file__).resolve().parents[2]
ORIGIN = "https://history.selfhosted.company:8443"

def merge(target, overlay):
    for key, value in overlay.items():
        if isinstance(value, dict) and isinstance(target.get(key), dict):
            merge(target[key], value)
        else:
            target[key] = copy.deepcopy(value)

def fixture():
    values = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/read-api-values.yaml").read_text())
    values["ingestEdge"] = yaml.safe_load((ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml").read_text())["ingestEdge"]
    values["sessionReadApi"]["origin"] = values["ingestEdge"]["origin"] = ORIGIN
    values["sessionReadApi"].setdefault("login", {})["advertisesSync"] = True
    values["sessionReadApi"]["auth"].update({"mode": "relaycontrol_only", "relayauth": {"jwksUrl": "", "issuer": ""}})
    values["nativeRouting"] = {"enabled": True, "origin": ORIGIN, "className": "test-edge", "tls": {"existingSecret": "history-tls"}}
    return values

def umbrella_fixture():
    values = yaml.safe_load((ROOT / "charts/agent-relay/values-kind-core.yaml").read_text())
    values["localKind"]["enabled"] = False
    values["components"].update({"webapp": False, "relaycast": False, "relayauth": False})
    values["sessions-pipeline"] = fixture()
    api = values["relay-control"]
    # Managed mode: Control's legacy History client pointed at the native reader.
    api["services"].update({"relayhistoryBackend": "legacy", "relayauthEnabled": False, "relayhistoryUrl": "http://routing-test-read-api.ci.svc.cluster.local", "relayhistoryPublicUrl": ORIGIN, "relayhistoryReadApiUrl": ORIGIN, "relayhistoryReadApiEvents": True})
    api.setdefault("secretKeys", {}).update(introspectSecret="control-introspection")
    api["introspection"] = {"audiences": [ORIGIN]}
    return values

class NativeRouting(unittest.TestCase):
    def render(self, overlay=None, defaults=False, umbrella=False, error=None):
        values = umbrella_fixture() if umbrella else fixture()
        if defaults:
            for key in ("sessionReadApi", "ingestEdge", "nativeRouting"):
                values.pop(key, None)
        if overlay:
            merge(values, overlay)
        with tempfile.TemporaryDirectory(prefix="native-routing-render-") as directory:
            file = Path(directory) / "values.json"
            file.write_text(json.dumps(values))
            chart = "agent-relay" if umbrella else "sessions-pipeline"
            result = subprocess.run(["helm", "template", "routing-test", str(ROOT / "charts" / chart), "-n", "ci", "-f", str(file)], text=True, capture_output=True)
        if error is not None:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
            return []
        self.assertEqual(result.returncode, 0, result.stderr)
        return [d for d in yaml.safe_load_all(result.stdout) if d]

    @staticmethod
    def ingress(docs):
        routes = [d for d in docs if d["kind"] == "Ingress" and d["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "native-routing"]
        assert len(routes) == 1
        return routes[0]

    def test_independent_reader_never_exposes_internal_issuer_route(self):
        override = {"sessionReadApi": {"auth": {"mode": "self_issued", "relaycontrol": {"enabled": False, "url": "", "existingSecret": ""},
            "selfIssued": {"internalSecret": {"existingSecret": "reader-issuer"}}},
            "login": {"advertisesSync": False}, "events": {"messageIds": True},
            "extraEnv": [{"name": "LOCKER_BUCKET", "value": "pilot-sessions"}, {"name": "PIPELINE_ORG_FROM_PREFIX", "value": "true"}, {"name": "PIPELINE_KEY_PREFIX", "value": "96bulls"}],
            "networkPolicy": {"enabled": True, "controlFrom": [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-control"}}}]}}}
        route = self.ingress(self.render(override))
        paths = route["spec"]["rules"][0]["http"]["paths"]
        self.assertEqual([(p["path"], p["pathType"]) for p in paths], [
            ("/v1", "Prefix"), ("/v1/delivery/batches", "Exact"), ("/v1/turns/batches", "Exact"),
            ("/v1/delivery/limits", "Exact"), ("/v1/auth/token/refresh", "Exact")])
        self.assertFalse(any(p["path"] == "/" or p["path"].startswith("/internal") for p in paths))
        for change, message in (({"login": {"advertisesSync": True}}, "requires login.advertisesSync=false"),
                                ({"events": {"messageIds": False}}, "requires native message IDs"),
                                ({"auth": {"relaycontrol": {"enabled": True}}}, "requires auth.relaycontrol.enabled=false")):
            bad = copy.deepcopy(override); merge(bad["sessionReadApi"], change)
            self.render(bad, error=message)

    def test_default_off_and_staged_services_create_no_public_route(self):
        self.assertFalse(any(d["kind"] == "Ingress" for d in self.render(defaults=True)))
        self.assertFalse(any(d["kind"] == "Ingress" for d in self.render({"nativeRouting": {"enabled": False}})))
        for enabled in ["true", 1, None]:
            self.render({"nativeRouting": {"enabled": enabled}}, error="nativeRouting.enabled must be a boolean")

    def test_public_boundary_and_async_status_use_actual_leaf_and_umbrella_routes(self):
        def selected(paths, path):
            matches = [p for p in paths if (p["pathType"] == "Exact" and path == p["path"]) or
                       (p["pathType"] == "Prefix" and (path == p["path"] or path.startswith(p["path"].rstrip("/") + "/")))]
            return max(matches, key=lambda p: (len(p["path"]), p["pathType"] == "Exact"))["backend"]["service"]["name"] if matches else None
        for umbrella in (False, True):
            for mode in ("sync", "async", "drain"):
                overlay = {"ingestEdge": {"admission": {"mode": mode}}}
                if umbrella: overlay = {"sessions-pipeline": overlay}
                paths = self.ingress(self.render(overlay, umbrella=umbrella))["spec"]["rules"][0]["http"]["paths"]
                for private in ("/", "/healthz", "/internal/v1/session-read/sessions", "/v10/events", "/v1evil"):
                    self.assertIsNone(selected(paths, private), (umbrella, mode, private))
                for read in ("/v1", "/v1/events", "/v1/sessions", "/v1/delivery/admission/extra"):
                    self.assertEqual(selected(paths, read), "routing-test-read-api")
                exact = [p for p in paths if p["path"] == "/v1/delivery/admission"]
                self.assertEqual(len(exact), int(mode != "sync"))
                self.assertEqual(selected(paths, "/v1/delivery/admission"),
                                 "routing-test-read-api" if mode == "sync" else "routing-test-ingest-edge")
                for path in ("/v1/delivery/batches", "/v1/turns/batches", "/v1/delivery/limits", "/v1/auth/token/refresh"):
                    self.assertEqual(selected(paths, path), "routing-test-ingest-edge")
                if exact:
                    self.assertEqual(exact[0]["pathType"], "Exact")
                    self.assertEqual(exact[0]["backend"]["service"]["port"], {"number": 80})

    def test_gate_only_routes_only_what_relaygate_serves_and_admits_only_relaygate(self):
        gate = {"global": {"relaygate": {"gateOnly": {"enabled": True}}},
                "ingestEdge": {"networkPolicy": {"enabled": True, "ingressFrom": [{"ipBlock": {"cidr": "10.0.0.0/8"}}]}},
                "sessionReadApi": {"networkPolicy": {"enabled": True, "controlFrom": [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-control"}}}],
                                                     "publicFrom": [{"ipBlock": {"cidr": "10.0.0.0/8"}}]}}}
        docs = self.render(gate)
        paths = self.ingress(docs)["spec"]["rules"][0]["http"]["paths"]
        self.assertEqual([(p["path"], p["pathType"]) for p in paths], [
            ("/v1/sessions", "Prefix"), ("/v1/delivery", "Prefix"), ("/v1/digest", "Prefix"), ("/v1/relayfacts", "Prefix"), ("/v1/coordination", "Prefix"),
            ("/v1/events", "Exact"), ("/v1/ingest", "Exact"),
            ("/v1/auth/token/refresh", "Exact"), ("/v1/auth/token/revoke", "Exact"), ("/v1/onboarding/heartbeat", "Exact"), ("/v1/upload-consent", "Exact"), ("/v1/session-intel/work-groups", "Exact")])
        self.assertEqual({p["backend"]["service"]["name"] for p in paths}, {"routing-test-relaygate"})
        self.assertEqual({p["backend"]["service"]["port"]["number"] for p in paths}, {8080})
        # relayfactsRoutes=false (an external relaygate on an image that does not proxy them) drops exactly those two.
        off = {**gate, "global": {"relaygate": {"gateOnly": {"enabled": True, "relayfactsRoutes": False}}}}
        off_paths = [p["path"] for p in self.ingress(self.render(off))["spec"]["rules"][0]["http"]["paths"]]
        self.assertNotIn("/v1/relayfacts", off_paths)
        self.assertNotIn("/v1/coordination", off_paths)
        self.assertEqual(len(off_paths), len(paths) - 2)
        relaygate = [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relaygate", "app.kubernetes.io/instance": "routing-test"}}}]
        for name in ("routing-test-read-api", "routing-test-ingest-edge"):
            policy = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == name)
            self.assertEqual([rule["from"] for rule in policy["spec"]["ingress"]], [relaygate], name)
        # The escape hatch keeps Control's direct rule on the reader.
        docs = self.render({**gate, "sessionReadApi": {**gate["sessionReadApi"], "networkPolicy": {**gate["sessionReadApi"]["networkPolicy"], "gateOnlyControlDirect": True}}})
        policy = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "routing-test-read-api")
        self.assertEqual(len(policy["spec"]["ingress"]), 2)
        docs = self.render({**gate, "global": {"relaygate": {"gateOnly": {"enabled": True, "serviceName": "gate", "servicePort": 9000}}}})
        self.assertEqual({(p["backend"]["service"]["name"], p["backend"]["service"]["port"]["number"]) for p in self.ingress(docs)["spec"]["rules"][0]["http"]["paths"]}, {("gate", 9000)})
        # Gate-only ignores controlFrom, so it may be empty, unless the escape hatch keeps its rule.
        empty = {**gate, "sessionReadApi": {"networkPolicy": {"enabled": True, "controlFrom": [], "publicFrom": []}}}
        values = fixture(); merge(values, empty); values["sessionReadApi"]["networkPolicy"]["controlFrom"] = []
        with tempfile.TemporaryDirectory(prefix="native-routing-render-") as directory:
            file = Path(directory) / "values.json"
            file.write_text(json.dumps(values))
            ok = subprocess.run(["helm", "template", "routing-test", str(ROOT / "charts/sessions-pipeline"), "-n", "ci", "-f", str(file)], text=True, capture_output=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            values["sessionReadApi"]["networkPolicy"]["gateOnlyControlDirect"] = True
            file.write_text(json.dumps(values))
            bad = subprocess.run(["helm", "template", "routing-test", str(ROOT / "charts/sessions-pipeline"), "-n", "ci", "-f", str(file)], text=True, capture_output=True)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("networkPolicy.gateOnlyControlDirect=true requires networkPolicy.controlFrom", bad.stderr)
        self.render({**gate, "ingestEdge": {"networkPolicy": {"enabled": False}}}, error="requires ingestEdge.networkPolicy.enabled=true")
        self.render({**gate, "sessionReadApi": {"networkPolicy": {"enabled": False}}}, error="requires networkPolicy.enabled=true")

    def test_work_groups_both_gate_scopes_and_gate_off(self):
        path = "/v1/session-intel/work-groups"
        for scope in ("sessions", "all"):
            docs = self.render({"global": {"relaygate": {"gateOnly": {"enabled": True, "scope": scope}}},
                "ingestEdge": {"networkPolicy": {"enabled": True}},
                "sessionReadApi": {"networkPolicy": {"enabled": True}}})
            paths = self.ingress(docs)["spec"]["rules"][0]["http"]["paths"]
            exact = [p for p in paths if p["path"] == path]
            self.assertEqual(len(exact), 1)
            self.assertEqual(exact[0]["pathType"], "Exact")
            self.assertEqual(exact[0]["backend"]["service"], {"name": "routing-test-relaygate", "port": {"number": 8080}})
            for unknown in (path + "/child", path + "X", "/v1/session-intel/unknown", "/admin", "/internal", "/unknown"):
                self.assertFalse(any(p["path"] == unknown or (p["pathType"] == "Prefix" and
                    unknown.startswith(p["path"].rstrip("/") + "/")) for p in paths), unknown)
            for name in ("routing-test-read-api", "routing-test-ingest-edge"):
                policy = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == name)
                for rule in policy["spec"]["ingress"]:
                    self.assertEqual(rule["from"], [{"podSelector": {"matchLabels": {
                        "app.kubernetes.io/name": "relaygate", "app.kubernetes.io/instance": "routing-test"}}}])
        paths = self.ingress(self.render())["spec"]["rules"][0]["http"]["paths"]
        # Gate off deliberately retains the existing /v1 Reader prefix.
        self.assertEqual(next(p for p in paths if p["path"] == "/v1")["backend"]["service"]["name"], "routing-test-read-api")
        self.assertFalse(any(p["path"] == path for p in paths))

    def test_exact_paths_bind_to_actual_service_ports_not_container_ports(self):
        docs = self.render({"sessionReadApi": {"port": 8092}, "ingestEdge": {"port": 8093}})
        route = self.ingress(docs)
        self.assertEqual(route["metadata"]["namespace"], "ci")
        self.assertEqual(route["spec"]["ingressClassName"], "test-edge")
        self.assertEqual(route["spec"]["tls"], [{"hosts": ["history.selfhosted.company"], "secretName": "history-tls"}])
        paths = route["spec"]["rules"][0]["http"]["paths"]
        self.assertEqual([(p["path"], p["pathType"]) for p in paths], [("/v1", "Prefix"), ("/v1/delivery/batches", "Exact"), ("/v1/turns/batches", "Exact"), ("/v1/delivery/limits", "Exact"), ("/v1/auth/token/refresh", "Exact")])
        self.assertEqual(len({p["path"] for p in paths}), 5)
        for path in paths:
            backend = path["backend"]["service"]
            name = "routing-test-read-api" if path["path"] == "/v1" else "routing-test-ingest-edge"
            self.assertEqual(backend["name"], name)
            service = next(d for d in docs if d["kind"] == "Service" and d["metadata"]["name"] == name)
            deployment = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == name)
            port = next(p for p in service["spec"]["ports"] if p["name"] == "http")
            target = next(p for c in deployment["spec"]["template"]["spec"]["containers"] for p in c["ports"] if p["name"] == port["targetPort"])
            self.assertEqual(backend["port"], {"number": port["port"]})
            self.assertEqual(port["port"], 80)
            self.assertNotEqual(backend["port"]["number"], target["containerPort"])
        result = subprocess.run(["kubeconform", "-strict", "-summary"], input=yaml.safe_dump(route), text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_records_and_other_reads_never_match_the_upload_edge(self):
        paths = self.ingress(self.render())["spec"]["rules"][0]["http"]["paths"]
        def selected(path):
            matches = [p for p in paths if (p["pathType"] == "Exact" and path == p["path"]) or (p["pathType"] == "Prefix" and (path == p["path"] or path.startswith(p["path"].rstrip("/") + "/")))]
            return max(matches, key=lambda p: (len(p["path"]), p["pathType"] == "Exact"))["backend"]["service"]["name"]
        for path in ["/v1/delivery/records", "/v1/delivery/batches/extra", "/v1/sessions", "/v1/sessions/test-id/turns", "/v1/events", "/v1/cli/login", "/v1/privacy/control-head", "/v1/sessions/test-id/reset", "/v1/auth/token/refresh/extra"]:
            self.assertEqual(selected(path), "routing-test-read-api", path)
        for path in ["/v1/delivery/batches", "/v1/turns/batches", "/v1/delivery/limits"]:
            self.assertEqual(selected(path), "routing-test-ingest-edge", path)

    def test_service_and_route_names_follow_selected_fullname_overrides(self):
        docs = self.render({"sessionReadApi": {"fullnameOverride": "selected-reader"}, "ingestEdge": {"fullnameOverride": "selected-ingest"}, "nativeRouting": {"fullnameOverride": "selected-history"}})
        route = self.ingress(docs)
        self.assertEqual(route["metadata"]["name"], "selected-history")
        self.assertEqual({p["backend"]["service"]["name"] for p in route["spec"]["rules"][0]["http"]["paths"]}, {"selected-reader", "selected-ingest"})
        self.render({"sessionReadApi": {"fullnameOverride": "same-service"}, "ingestEdge": {"fullnameOverride": "same-service"}}, error="distinct reader and ingest Service names")

    def test_both_selected_services_and_matching_origin_are_required(self):
        for key in ["sessionReadApi", "ingestEdge"]:
            self.render({key: {"enabled": False}}, error="nativeRouting requires sessionReadApi.enabled=true and ingestEdge.enabled=true")
        self.render({"sessionReadApi": {"auth": {"mode": "legacy", "relayauth": {"jwksUrl": "http://auth.ci.svc.cluster.local/jwks", "issuer": "http://auth.ci.svc.cluster.local"}}}}, error="requires a supported Control-owned or independent-issuer reader mode")
        self.render({"sessionReadApi": {"login": {"advertisesSync": False}}}, error="requires sessionReadApi.login.advertisesSync=true")
        for origin in ["https://other.selfhosted.company:8443", "https://history.selfhosted.company", "https://history.selfhosted.company:9443"]:
            self.render({"nativeRouting": {"origin": origin}}, error="nativeRouting.origin must exactly equal")
        for origin in ["http://history.selfhosted.company", ORIGIN + "/", ORIGIN + "?q=1", ORIGIN + "#fragment", "https://user:pass@history.selfhosted.company:8443", "https://127.0.0.1:8443", "https://history.internal:8443", "https://History.selfhosted.company:8443"]:
            self.render({"nativeRouting": {"origin": origin}}, error="nativeRouting.origin must be a normalized public HTTPS origin")
        for port in ["0", "65536", "443", "08443"]:
            self.render({"nativeRouting": {"origin": "https://history.selfhosted.company:" + port}}, error="nativeRouting.origin port")

    def test_existing_tls_class_and_managed_route_configuration_are_required(self):
        for overlay, error in [({"className": ""}, "className is required"), ({"tls": {"existingSecret": ""}}, "tls.existingSecret is required"), ({"tls": {"existingSecret": "bad/secret"}}, "DNS subdomain"), ({"className": "BAD"}, "DNS subdomain"), ({"fullnameOverride": "bad/name"}, "DNS subdomain"), ({"paths": []}, "routes and backends are managed"), ({"tls": {"secretName": "unmanaged"}}, "select an existingSecret")]:
            self.render({"nativeRouting": overlay}, error=error)

    def test_umbrella_uses_managed_control_origin_and_refuses_legacy_public_competitors(self):
        docs = self.render(umbrella=True)
        self.ingress(docs)
        control = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == "relay-control")
        env = {e["name"]: e for e in control["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertEqual(env["RELAYHISTORY_READ_API_URL"]["value"], ORIGIN)
        self.assertEqual(env["RELAYHISTORY_READ_API_EVENTS"]["value"], "true")
        self.assertEqual(env["RELAYCONTROL_INTROSPECT_SECRET_FILE"]["value"], "/var/run/agent-relay/secrets/control-introspection")
        reader = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == "routing-test-read-api")
        reader_env = {e["name"]: e for e in reader["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertEqual(reader_env["RELAYHISTORY_SELFHOST_LOGIN_ADVERTISES_SYNC"]["value"], "true")
        self.render({"components": {"relayhistory": True}}, umbrella=True, error="components.relayhistory was removed")
        self.render({"gkeIngress": {"enabled": True}}, umbrella=True, error="cannot be combined with gkeIngress")
        for key in ["relayhistoryPublicUrl", "relayhistoryReadApiUrl"]:
            api = {"services": {key: "https://other.selfhosted.company:8443"}}
            # Keep leaf authentication admission valid so this causal case
            # reaches the parent single-origin boundary, not its audience guard.
            api["introspection"] = {"audiences": [ORIGIN, "https://other.selfhosted.company:8443"]}
            self.render({"relay-control": api}, umbrella=True, error="exactly equal Control's managed public and direct-reader origins")
        self.render({"relay-control": {"services": {"relayhistoryReadApiEvents": False}}}, umbrella=True, error="relayhistoryReadApiEvents=true")

if __name__ == "__main__":
    unittest.main()
