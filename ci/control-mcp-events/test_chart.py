"""relay-control mcpEvents values: hosted MCP Relay message wake-ups (relay-control
src/mcp/oauth/config.ts loadMcpOAuthConfig). false (the default) renders nothing;
mcpEvents.enabled renders SELFHOST_MCP_EVENTS=on, mcpEvents.pump.enabled adds
SELFHOST_MCP_EVENTS_PUMP=on, and secretKeys.mcpProviderEventsToken mounts the
provider publisher credential as SELFHOST_MCP_PROVIDER_EVENTS_TOKEN_FILE on the
API pod only. The binary refuses the pump without events; the chart refuses it first."""
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "charts/relay-control/ci/default-values.yaml"
EVENTS, PUMP, TOKEN_FILE = "SELFHOST_MCP_EVENTS", "SELFHOST_MCP_EVENTS_PUMP", "SELFHOST_MCP_PROVIDER_EVENTS_TOKEN_FILE"
KEY = "mcp-provider-events-token"
NAMES = (EVENTS, PUMP, TOKEN_FILE)


def helm(chart, values):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "values.yaml"
        path.write_text(yaml.safe_dump(values))
        return subprocess.run(["helm", "template", "ci", str(ROOT / "charts" / chart), "-n", "ci", "--no-hooks", "-f", str(path)],
                              text=True, capture_output=True)


def control(rendered):
    """Env per container of the Control Deployment and every Job, plus the API pod's projected secret keys."""
    env, keys = {}, set()
    for d in rendered:
        name = d["metadata"]["name"]
        if d["kind"] == "Deployment" and "control" in name and "webapp" not in name:
            pod, prefix = d["spec"]["template"]["spec"], ""
            for vol in pod.get("volumes", []):
                keys |= {i["key"] for i in (vol.get("secret") or {}).get("items", [])}
        elif d["kind"] == "Job":
            pod, prefix = d["spec"]["template"]["spec"], f"Job/{name}/"
        else:
            continue
        for c in pod["containers"] + pod.get("initContainers", []):
            env[prefix + c["name"]] = {e["name"]: e.get("value") for e in c.get("env", [])}
    assert "api" in env, "no Control Deployment rendered"
    return env, keys


class Base(unittest.TestCase):
    def values(self, events=None, pump=None, key=None, extra_env=None):
        v = yaml.safe_load(FIXTURE.read_text())
        if events is not None or pump is not None:
            v["mcpEvents"] = {}
            if events is not None:
                v["mcpEvents"]["enabled"] = events
            if pump is not None:
                v["mcpEvents"]["pump"] = {"enabled": pump}
        if key is not None:
            v.setdefault("secretKeys", {})["mcpProviderEventsToken"] = key
        if extra_env is not None:
            v["extraEnv"] = extra_env
        return v

    def ok(self, values, chart="relay-control"):
        p = helm(chart, values)
        self.assertEqual(p.returncode, 0, p.stderr)
        return [d for d in yaml.safe_load_all(p.stdout) if d]

    def refused(self, values, message, chart="relay-control"):
        p = helm(chart, values)
        self.assertNotEqual(p.returncode, 0, "rendered despite: " + message)
        self.assertIn(message, p.stderr)


class McpEvents(Base):
    def test_default_renders_nothing(self):
        base = helm("relay-control", self.values()).stdout
        env, keys = control(self.ok(self.values()))
        for container in env.values():
            for name in NAMES:
                self.assertNotIn(name, container)
        self.assertNotIn(KEY, keys)
        # Explicit false, null and an empty map are the chart default: byte-identical.
        self.assertEqual(base, helm("relay-control", self.values(False, False)).stdout)
        for unset in ({"enabled": None, "pump": {"enabled": None}}, {"pump": None}, {}, None):
            with self.subTest(mcpEvents=unset):
                v = self.values()
                v["mcpEvents"] = unset
                self.assertEqual(base, helm("relay-control", v).stdout)

    def test_enabled_renders_events_on_the_api_only(self):
        base = helm("relay-control", self.values()).stdout.splitlines()
        on = helm("relay-control", self.values(True)).stdout.splitlines()
        self.assertEqual([l.strip() for l in on if l not in base], ['- { name: SELFHOST_MCP_EVENTS, value: "on" }'])
        self.assertEqual(len(on), len(base) + 1)
        env, keys = control(self.ok(self.values(True)))
        self.assertTrue(any(k.startswith("Job/") and k.endswith("/migrate") for k in env), sorted(env))
        self.assertEqual(env["api"][EVENTS], "on")
        self.assertNotIn(PUMP, env["api"])
        self.assertNotIn(TOKEN_FILE, env["api"])
        for name, container in env.items():
            if name != "api":
                for var in NAMES:
                    self.assertNotIn(var, container, name)

    def test_pump_and_provider_key(self):
        env, keys = control(self.ok(self.values(True, True, KEY)))
        self.assertEqual(env["api"][EVENTS], "on")
        self.assertEqual(env["api"][PUMP], "on")
        self.assertEqual(env["api"][TOKEN_FILE], f"/var/run/agent-relay/secrets/{KEY}")
        self.assertIn(KEY, keys)
        for name, container in env.items():
            if name != "api":
                self.assertNotIn(TOKEN_FILE, container, name)

    def test_older_image_override_without_the_route_is_refused(self):
        # relay-control 0.5.35 (the chart default before 0.5.45) predates 35bb2bf (#420): enabling the flag on it
        # would render SELFHOST_MCP_EVENTS=on and still serve 404 on /cloud/api/v1/mcp/relay-events.
        old = "sha256:1cb5bd714e7c9f326cfe107544b8b7125207c80a7e556ab8debf78a8b2167ad9"
        v = self.values(True)
        v["image"]["digest"] = old
        self.refused(v, "mcpEvents.enabled needs a relay-control image built from source 35bb2bf")
        v = self.values(False)
        v["image"]["digest"] = old
        self.ok(v)

    def test_default_image_serves_the_route(self):
        # The chart default (0.5.49-include-stale, built after 35bb2bf) renders the flag with no image override.
        default_digest = yaml.safe_load((ROOT / "charts/relay-control/values.yaml").read_text())["image"]["digest"]
        self.assertNotEqual(default_digest, "sha256:1cb5bd714e7c9f326cfe107544b8b7125207c80a7e556ab8debf78a8b2167ad9")
        v = self.values(True)
        v["image"]["digest"] = default_digest
        self.ok(v)

    def test_pump_requires_events(self):
        for events in (None, False):
            with self.subTest(events=events):
                self.refused(self.values(events, True), "mcpEvents.pump.enabled requires mcpEvents.enabled")

    def test_provider_key_requires_events(self):
        for events in (None, False):
            with self.subTest(events=events):
                self.refused(self.values(events, key=KEY), "secretKeys.mcpProviderEventsToken requires mcpEvents.enabled")

    def test_non_boolean_refused(self):
        for bad in ("on", "true", "yes", "", 0, 1, ["on"], {"x": 1}):
            with self.subTest(value=bad):
                self.refused(self.values(bad), "mcpEvents.enabled must be true or false")
                self.refused(self.values(True, bad), "mcpEvents.pump.enabled must be true or false")

    def test_provider_key_must_be_a_secret_key_and_distinct(self):
        self.refused(self.values(True, key="bad key"), "secretKeys.mcpProviderEventsToken must be a Kubernetes Secret data key")
        defaults = yaml.safe_load((ROOT / "charts/relay-control/values.yaml").read_text())["secretKeys"]
        for other in ("databaseMigrationsUrl", "databaseUrl"):
            with self.subTest(collides_with=other):
                self.refused(self.values(True, key=defaults[other]), "every secretKeys value must be distinct")

    def test_mcp_events_must_be_a_map(self):
        for bad in (False, 0, "", "on", ["enabled"]):
            with self.subTest(value=bad):
                v = self.values()
                v["mcpEvents"] = bad
                self.refused(v, "mcpEvents must be a map (enabled, pump.enabled)")

    def test_pump_must_be_a_map(self):
        v = self.values(True)
        v["mcpEvents"]["pump"] = True
        self.refused(v, "mcpEvents.pump must be a map with enabled: true or false")

    def test_public_ingress_denies_internal_with_the_provider_key(self):
        def deny(values):
            values["ingress"]["enabled"] = True  # the fixture's ingress, hosts matching publicUrl
            for k in ("internalToken", "introspectSecret"):
                values.setdefault("secretKeys", {})[k] = ""
            values.setdefault("introspection", {})["existingSecret"] = ""
            rendered = self.ok(values)
            ing = next(d for d in rendered if d["kind"] == "Ingress")
            paths = [p["path"] for r in ing["spec"]["rules"] for p in r["http"]["paths"]]
            svc = [d for d in rendered if d["kind"] == "Service" and d["metadata"]["name"].endswith("-internal-deny")]
            return "/internal" in paths, bool(svc)
        self.assertEqual(deny(self.values()), (False, False))
        self.assertEqual(deny(self.values(True)), (False, False))
        self.assertEqual(deny(self.values(True, key=KEY)), (True, True))

    def test_extra_env_cannot_set_the_names(self):
        for name in (EVENTS, PUMP, TOKEN_FILE, "SELFHOST_MCP_PROVIDER_EVENTS_TOKEN"):
            for events in (None, True):
                with self.subTest(name=name, events=events):
                    self.refused(self.values(events, extra_env=[{"name": name, "value": "on"}]),
                                 f"{name} is managed by structured chart values")


class Umbrella(Base):
    def test_umbrella_passes_mcp_events(self):
        components = {k: False for k in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components["control"] = True
        sub = self.values(True, True, KEY)
        sub.setdefault("services", {}).setdefault("relayhistoryBackend", "legacy")
        env, keys = control(self.ok({"components": components, "relay-control": sub}, chart="agent-relay"))
        self.assertEqual((env["api"][EVENTS], env["api"][PUMP]), ("on", "on"))
        self.assertIn(KEY, keys)
        sub["mcpEvents"]["enabled"] = False
        self.refused({"components": components, "relay-control": sub}, "mcpEvents.pump.enabled requires mcpEvents.enabled", chart="agent-relay")


if __name__ == "__main__":
    unittest.main()
