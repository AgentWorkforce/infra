"""session.created.v1 producer on the self-host ingest edge: sessions-pipeline ingestEdge.sessionCreated.

Off (the default) renders none of SESSION_CREATED_V1_*. enabled: true renders SESSION_CREATED_V1_ENABLED=true,
SESSION_CREATED_V1_CONTROL_URL (a bare origin, validated like the edge's other destinations) and
SESSION_CREATED_V1_CONTROL_SECRET from a secretKeyRef, and fails the render without a Control URL or a Secret
reference. The producer contract is relayhistory-pipeline src/session-ingest/session-created-v1.ts: only the exact
value "true" enables it; it appends POST /internal/v1/events/session-created, which Control serves on its main HTTP
router only (never the 8443 introspection listener); http needs ALLOW_IN_CLUSTER_HTTP=true."""
from pathlib import Path
import difflib
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / "charts/sessions-pipeline"
BASE_FIXTURE = CHART / "ci/ingest-edge-values.yaml"
FIXTURE = CHART / "ci/ingest-edge-session-created-values.yaml"
NAMES = ("SESSION_CREATED_V1_ENABLED", "SESSION_CREATED_V1_CONTROL_URL", "SESSION_CREATED_V1_CONTROL_SECRET")
SECRET = {"name": "session-created-intake", "key": "secret"}
IN_CLUSTER = "http://relay-control.ci.svc.cluster.local"


def helm(values):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "values.yaml"
        path.write_text(yaml.safe_dump(values))
        return subprocess.run(["helm", "template", "ci", str(CHART), "-n", "ci", "--no-hooks", "-f", str(path)],
                              text=True, capture_output=True)


def fixture(path=FIXTURE):
    return yaml.safe_load(path.read_text())


def values(allow_http=True, **session_created):
    v = fixture(BASE_FIXTURE)
    v["ingestEdge"]["allowInClusterHttp"] = allow_http
    if not allow_http:  # the fixture's own in-cluster http destinations need the flag too
        v["ingestEdge"]["relaycontrol"]["url"] = "https://relay-control.ci.svc.cluster.local"
        v["ingestEdge"]["locker"]["endpoint"] = "https://session-object-storage.ci.svc.cluster.local:9000"
    if session_created:
        v["ingestEdge"]["sessionCreated"] = session_created
    return v


def on(**override):
    return dict({"enabled": True, "controlUrl": IN_CLUSTER, "secret": dict(SECRET)}, **override)


def container(rendered):
    dep = next(d for d in rendered if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("-ingest-edge"))
    return dep["spec"]["template"]["spec"]["containers"][0]


class SessionCreated(unittest.TestCase):
    def ok(self, v):
        p = helm(v)
        self.assertEqual(p.returncode, 0, p.stderr)
        return [d for d in yaml.safe_load_all(p.stdout) if d]

    def refused(self, v, message):
        p = helm(v)
        self.assertNotEqual(p.returncode, 0, "rendered despite: " + message)
        self.assertIn(message, p.stderr)

    def env(self, v):
        return {e["name"]: e for e in container(self.ok(v))["env"]}

    def test_default_renders_nothing(self):
        base = fixture(BASE_FIXTURE)
        self.assertNotIn("sessionCreated", base["ingestEdge"])
        env = self.env(base)
        for name in NAMES:
            self.assertNotIn(name, env)
        # The chart default spelled out, and a disabled block carrying a URL and Secret, render byte-identically.
        default = helm(base).stdout
        for block in ({"enabled": False, "controlUrl": "", "secret": {"name": "", "key": "secret"}},
                      {"enabled": False, "controlUrl": IN_CLUSTER, "secret": dict(SECRET)}):
            with self.subTest(block=block):
                v = fixture(BASE_FIXTURE)
                v["ingestEdge"]["sessionCreated"] = block
                self.assertEqual(helm(v).stdout, default)

    def test_ci_fixture_renders_in_cluster_http(self):
        v = fixture()
        self.assertTrue(v["ingestEdge"]["allowInClusterHttp"])
        env = self.env(v)
        self.assertEqual(env["SESSION_CREATED_V1_ENABLED"], {"name": "SESSION_CREATED_V1_ENABLED", "value": "true"})
        self.assertEqual(env["SESSION_CREATED_V1_CONTROL_URL"]["value"], IN_CLUSTER)
        self.assertEqual(env["SESSION_CREATED_V1_CONTROL_SECRET"],
                         {"name": "SESSION_CREATED_V1_CONTROL_SECRET", "valueFrom": {"secretKeyRef": SECRET}})
        # The producer reads ALLOW_IN_CLUSTER_HTTP to admit the http Service origin.
        self.assertEqual(env["ALLOW_IN_CLUSTER_HTTP"]["value"], "true")

    def test_names_render_once_and_never_as_literal_secret(self):
        names = [e["name"] for e in container(self.ok(fixture()))["env"]]
        for name in NAMES:
            self.assertEqual(names.count(name), 1, name)
        rendered = helm(fixture()).stdout
        self.assertNotIn("value: session-created-intake", rendered)

    def test_only_the_three_vars_change(self):
        base = helm(values()).stdout.splitlines()
        enabled = helm(values(**on())).stdout.splitlines()
        diff = list(difflib.ndiff(base, enabled))
        self.assertFalse([line for line in diff if line.startswith("- ")], "lines removed")
        added = [line[2:].strip() for line in diff if line.startswith("+ ")]
        self.assertEqual(added, [
            '- { name: SESSION_CREATED_V1_ENABLED, value: "true" }',
            f'- {{ name: SESSION_CREATED_V1_CONTROL_URL, value: "{IN_CLUSTER}" }}',
            "- name: SESSION_CREATED_V1_CONTROL_SECRET",
            "valueFrom:",
            'secretKeyRef: { name: "session-created-intake", key: "secret" }',
        ])
        self.assertEqual(len(enabled), len(base) + 5)

    def test_accepted_origins(self):
        cases = {
            "https": ("https://control.example.com", False),
            "https with port": ("https://control.example.com:8080", False),
            "https Service name": ("https://relay-control.ci.svc.cluster.local", False),
            "http short Service": ("http://relay-control.ci.svc", True),
            "http Service with port": ("http://relay-control.ci.svc.cluster.local:8080", True),
            "surrounding whitespace is trimmed": (f"  {IN_CLUSTER} ", True),
        }
        for label, (url, allow) in cases.items():
            with self.subTest(label):
                env = self.env(values(allow_http=allow, **on(controlUrl=url)))
                self.assertEqual(env["SESSION_CREATED_V1_CONTROL_URL"]["value"], url.strip())

    def test_refused_origins(self):
        bare = "ingestEdge.sessionCreated.controlUrl must be a bare HTTPS DNS origin"
        cases = {
            "http Service without allowInClusterHttp": (IN_CLUSTER, False, bare),
            "http to a non-Service host": ("http://control.example.com", True, bare),
            "http to a name that only contains .svc": ("http://relay-control.svc.example.com", True, bare),
            "path": ("https://control.example.com/internal", True, bare),
            "trailing slash": ("https://control.example.com/", True, bare),
            "query": ("https://control.example.com?x=1", True, bare),
            "no scheme": ("relay-control.ci.svc.cluster.local", True, bare),
            "invalid port": ("http://relay-control.ci.svc:70000", True, "ingestEdge.sessionCreated.controlUrl has an invalid port"),
        }
        for label, (url, allow, message) in cases.items():
            with self.subTest(label):
                self.refused(values(allow_http=allow, **on(controlUrl=url)), message)

    def test_introspection_listener_refused(self):
        """With internal trust, relaycontrol.url is Control's 8443 introspection listener: never the intake origin."""
        listener = "https://relay-control.ci.svc.cluster.local:8443"
        v = values(**on(controlUrl=listener))
        v["ingestEdge"]["relaycontrol"].update(url=listener, caConfigMap="internal-ca-v1")
        self.refused(v, "not the 8443 introspection listener in ingestEdge.relaycontrol.url")
        # The same listener under the short Service name or http is the same listener.
        for alias in ("https://relay-control.ci.svc:8443", "http://relay-control.ci.svc.cluster.local:8443"):
            with self.subTest(alias=alias):
                v["ingestEdge"]["sessionCreated"]["controlUrl"] = alias
                self.refused(v, "not the 8443 introspection listener in ingestEdge.relaycontrol.url")
        # The main router on Control's http port beside it is accepted.
        v["ingestEdge"]["sessionCreated"]["controlUrl"] = IN_CLUSTER
        self.assertEqual(self.env(v)["SESSION_CREATED_V1_CONTROL_URL"]["value"], IN_CLUSTER)

    def test_port_8443_without_the_listener_accepted(self):
        """Without relay-control.introspection.tlsSecret, 8443 can be Control's main service.port."""
        for url in ("http://relay-control.ci.svc.cluster.local:8443", "https://relay-control.ci.svc:8443"):
            with self.subTest(url=url):
                self.assertEqual(self.env(values(**on(controlUrl=url)))["SESSION_CREATED_V1_CONTROL_URL"]["value"], url)

    def test_enabled_requires_url_and_secret(self):
        url = "ingestEdge.sessionCreated.enabled=true requires ingestEdge.sessionCreated.controlUrl"
        secret = "ingestEdge.sessionCreated.enabled=true requires ingestEdge.sessionCreated.secret with exactly nonempty name and key strings"
        cases = {
            "no controlUrl": ({"enabled": True, "secret": dict(SECRET)}, url),
            "empty controlUrl": (on(controlUrl=""), url),
            "non-string controlUrl": (on(controlUrl=["https://control.example.com"]), url),
            "no secret": ({"enabled": True, "controlUrl": IN_CLUSTER}, secret),
            "empty secret name": (on(secret={"name": "", "key": "secret"}), secret),
            "empty secret key": (on(secret={"name": "session-created-intake", "key": ""}), secret),
            "secret with a literal value": (on(secret=dict(SECRET, value="x" * 32)), secret),
            "secret as a string": (on(secret="session-created-intake"), secret),
            "bad secret name": (on(secret={"name": "Session_Created", "key": "secret"}),
                                "ingestEdge.sessionCreated.secret.name must be a Kubernetes Secret name"),
            "bad secret key": (on(secret={"name": "session-created-intake", "key": "a/b"}),
                               "ingestEdge.sessionCreated.secret.key must be a Kubernetes data key"),
        }
        for label, (block, message) in cases.items():
            with self.subTest(label):
                self.refused(values(**block), message)

    def test_secret_key_defaults_to_secret(self):
        env = self.env(values(**on(secret={"name": "session-created-intake"})))
        self.assertEqual(env["SESSION_CREATED_V1_CONTROL_SECRET"]["valueFrom"]["secretKeyRef"], SECRET)

    def test_enabled_must_be_boolean(self):
        for value in ("true", "false", 1, 0, "on", [True]):
            with self.subTest(value=value):
                self.refused(values(**on(enabled=value)), "ingestEdge.sessionCreated.enabled must be a boolean")
        # null deletes the key in Helm's merge, leaving the chart default false.
        env = self.env(values(**on(enabled=None)))
        for name in NAMES:
            self.assertNotIn(name, env)

    def test_shape_refused(self):
        self.refused(values(**on(controlURL=IN_CLUSTER)),
                     "ingestEdge.sessionCreated.controlURL is not supported (enabled, controlUrl, secret)")
        for scalar in ("true", False, 0, "", []):
            with self.subTest(sessionCreated=scalar):
                v = values()
                v["ingestEdge"]["sessionCreated"] = scalar
                self.refused(v, "ingestEdge.sessionCreated must be an object")
        # null deletes the key in Helm's merge: the chart default (off).
        v = values()
        v["ingestEdge"]["sessionCreated"] = None
        env = self.env(v)
        for name in NAMES:
            self.assertNotIn(name, env)

    def test_dedicated_secret(self):
        message = "ingestEdge.sessionCreated.secret needs a dedicated Secret"
        for name in ("ingest-runtime", "ingest-store"):
            with self.subTest(name=name):
                self.refused(values(**on(secret={"name": name, "key": "session-created"})), message)
        v = values(**on())
        v["ingestEdge"].update(shepherdBatch=True, shepherdSecret={"name": "session-created-intake", "key": "secret"})
        self.refused(v, message)
        v = values(**on())
        v["ingestEdge"]["relaycontrol"].update(url="https://relay-control.ci.svc.cluster.local:8443", caConfigMap="internal-ca-v1",
                                               clientTLSSecret="session-created-intake")
        self.refused(v, message)
        v = values(**on())
        v["operatorSessionErase"] = {"api": {"existingSecret": "session-created-intake"}}
        self.refused(v, message)

    def test_extra_env_still_refused(self):
        for name in NAMES:
            with self.subTest(name=name):
                v = values(**on())
                v["ingestEdge"]["extraEnv"] = [{"name": name, "value": "true"}]
                self.refused(v, "ingestEdge.extraEnv is not supported")

    def test_network_policy_unchanged(self):
        """The ingest edge NetworkPolicy is ingress-only: egress to Control's main port needs no rule here."""
        def policy(block):
            v = values(**block) if block else values()
            v["ingestEdge"]["networkPolicy"] = {"enabled": True, "ingressFrom": [{"podSelector": {}}]}
            return next(d for d in self.ok(v) if d["kind"] == "NetworkPolicy" and d["metadata"]["name"].endswith("-ingest-edge"))
        enabled = policy(on())
        self.assertEqual(enabled["spec"]["policyTypes"], ["Ingress"])
        self.assertNotIn("egress", enabled["spec"])
        self.assertEqual(enabled, policy(None))

    def test_disabled_ingest_edge_renders_nothing(self):
        v = values(**on())
        v["ingestEdge"]["enabled"] = False
        p = helm(v)
        self.assertEqual(p.returncode, 0, p.stderr)
        for name in NAMES:
            self.assertNotIn(name, p.stdout)


UMBRELLA = ROOT / "charts/agent-relay"
LISTENER = "relay-control.introspection.tlsSecret=control-internal-v1"
EDGE = "sessions-pipeline.ingestEdge.sessionCreated."


class Umbrella(unittest.TestCase):
    """agent-relay: with Control's introspection listener on, the producer never targets it or holds its key."""

    def render(self, *sets):
        return subprocess.run(["helm", "template", "agent-relay", str(UMBRELLA), "-n", "ci", "--no-hooks",
                               "-f", str(UMBRELLA / "values-gcp-proof.yaml"),
                               "-f", str(UMBRELLA / "ci/gate-sessions-eks-values.yaml"),
                               "--set", ",".join(sets)], text=True, capture_output=True)

    def producer(self, url="http://relay-control.ci.svc.cluster.local", secret="session-created-intake"):
        return [EDGE + "enabled=true", EDGE + "controlUrl=" + url, EDGE + "secret.name=" + secret]

    def test_main_port_renders(self):
        for sets in ([LISTENER, *self.producer()], self.producer()):
            with self.subTest(sets=sets):
                p = self.render(*sets)
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertIn("SESSION_CREATED_V1_CONTROL_URL", p.stdout)

    def test_listener_port_refused(self):
        for url in ("https://relay-control.ci.svc.cluster.local:8443", "http://relay-control.ci.svc:8443"):
            with self.subTest(url=url):
                p = self.render(LISTENER, *self.producer(url=url))
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("not the 8443 introspection listener", p.stderr)
        # Default naming (no fullnameOverride): <release>-relay-control. The same Service's main port renders.
        p = self.render(LISTENER, "relay-control.fullnameOverride=",
                        "relaygate.control.introspectUrl=http://agent-relay-relay-control.ci.svc.cluster.local/internal/v1/auth/introspect",
                        *self.producer(url="http://agent-relay-relay-control.ci.svc.cluster.local"))
        self.assertEqual(p.returncode, 0, p.stderr)
        for url in ("https://agent-relay-relay-control.ci.svc.cluster.local:8443", "http://agent-relay-relay-control.ci.svc:8443"):
            with self.subTest(default_name=url):
                p = self.render(LISTENER, "relay-control.fullnameOverride=",
                                "relaygate.control.introspectUrl=http://agent-relay-relay-control.ci.svc.cluster.local/internal/v1/auth/introspect",
                                *self.producer(url=url))
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("not the 8443 introspection listener", p.stderr)
        # Without the listener, 8443 may be Control's main service.port.
        p = self.render(*self.producer(url="http://relay-control.ci.svc.cluster.local:8443"))
        self.assertEqual(p.returncode, 0, p.stderr)

    def test_listener_key_never_reaches_the_edge(self):
        p = self.render(LISTENER, *self.producer(secret="control-internal-v1"), EDGE + "secret.key=tls.key")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("relay-control.introspection.tlsSecret must be distinct from ingestEdge credentials", p.stderr)
        # A disabled producer reserves nothing.
        p = self.render(LISTENER, EDGE + "enabled=false", EDGE + "secret.name=control-internal-v1")
        self.assertEqual(p.returncode, 0, p.stderr)


if __name__ == "__main__":
    unittest.main()
