"""relay-control mcpEvents values: hosted MCP Relay message wake-ups (relay-control
src/mcp/oauth/config.ts loadMcpOAuthConfig). false (the default) renders nothing;
mcpEvents.enabled renders SELFHOST_MCP_EVENTS=on, mcpEvents.pump.enabled adds
SELFHOST_MCP_EVENTS_PUMP=on, and secretKeys.mcpProviderEventsToken mounts the
provider publisher credential as SELFHOST_MCP_PROVIDER_EVENTS_TOKEN_FILE on the
API pod only. The binary refuses the pump without events; the chart refuses it first."""
from pathlib import Path
import shutil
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



class Shepherds(Base):
    prefix = "SELFHOST_SHEPHERD_GITHUB_APP_"
    pins = "SELFHOST_REPO_SHEPHERDS"

    def configured(self):
        v = self.values(True, True)
        v["shepherds"] = {
            "bindings": {"name": "pins-v1", "key": "bindings.json"},
            "githubApp": {
                "id": "42", "installationId": "73",
                "privateKeySecret": {"name": "read-app", "key": "rsa.pem"},
                "allowlist": {"name": "pins-v1", "key": "allowlist.json"},
            },
        }
        return v

    def test_upgrade_reusing_defaults_before_shepherds(self):
        # Model --reuse-values offline. Helm uses the old chart defaults and
        # may omit even the top-level shepherds key during an upgrade.
        with tempfile.TemporaryDirectory() as folder:
            chart = Path(folder) / "relay-control"
            shutil.copytree(ROOT / "charts/relay-control", chart)
            values = chart / "values.yaml"
            values.write_text(values.read_text().replace("shepherds: {}\n", ""))
            self.assertNotIn("shepherds", yaml.safe_load(values.read_text()))
            command = ["helm", "template", "ci", str(chart), "-n", "ci", "--no-hooks",
                       "--is-upgrade", "-f", str(FIXTURE)]
            upgrade = subprocess.run(command, text=True, capture_output=True)
            self.assertEqual(upgrade.returncode, 0, upgrade.stderr)
            self.assertEqual(upgrade.stdout, helm("relay-control", self.values()).stdout)
        for invalid in (False, 0, "", [], "enabled"):
            with self.subTest(invalid=invalid):
                self.refused({**self.values(), "shepherds": invalid}, "shepherds must be a map")

    def test_opt_in_and_legacy_extra_env(self):
        base = self.values(True, True)
        plain = helm("relay-control", base).stdout
        self.assertNotIn(self.prefix, plain)
        self.assertNotIn(self.pins, plain)
        self.assertNotIn("shepherd-github", plain)
        self.assertEqual(plain, helm("relay-control", {**base, "shepherds": {}}).stdout)
        old = {**base, "extraEnv": [{"name": self.pins, "value": "[]"}]}
        self.assertEqual(control(self.ok(old))[0]["api"][self.pins], "[]")
        v = self.configured()
        del v["shepherds"]["githubApp"]
        env, _ = control(self.ok(v))
        self.assertIn(self.pins, env["api"])
        self.assertFalse(any(k.startswith(self.prefix) for k in env["api"]))
        self.refused({**v, "extraEnv": old["extraEnv"]}, "must not appear in extraEnv")

    def test_secret_and_config_references_are_api_only(self):
        v = self.configured()
        v.setdefault("secretKeys", {})["passwordPepper"] = "pepper"
        app = v["shepherds"]["githubApp"]
        self.assertNotIn(self.prefix+"OPTIONAL_READS", control(self.ok(v))[0]["api"])
        app["optionalReads"] = ["actions", "deployments"]
        rendered = self.ok(v)
        job = next(d for d in rendered if d["kind"] == "Job")
        baseline = next(d for d in self.ok(self.values(True, True)) if d["kind"] == "Job")
        self.assertEqual(job, baseline)
        pod = next(d for d in rendered if d["kind"] == "Deployment")["spec"]["template"]["spec"]
        api = next(c for c in pod["containers"] if c["name"] == "api")
        for container in pod["initContainers"]:
            self.assertNotIn("shepherd-github", str(container))
            self.assertNotIn(self.pins, str(container))
        env = {entry["name"]: entry for entry in api["env"]}
        self.assertEqual(env[self.pins]["valueFrom"], {"configMapKeyRef": v["shepherds"]["bindings"]})
        self.assertEqual(env[self.prefix+"ALLOWLIST"]["valueFrom"], {"configMapKeyRef": app["allowlist"]})
        self.assertEqual(env[self.prefix+"ID"]["value"], "42")
        self.assertEqual(env[self.prefix+"INSTALLATION_ID"]["value"], "73")
        self.assertEqual(env[self.prefix+"OPTIONAL_READS"]["value"], "actions,deployments")
        self.assertNotIn(self.prefix+"PRIVATE_KEY", env)
        mount = next(m for m in api["volumeMounts"] if m["name"] == "shepherd-github")
        self.assertTrue(mount["readOnly"])
        self.assertEqual(env[self.prefix+"PRIVATE_KEY_FILE"]["value"], mount["mountPath"] + "/private-key.pem")
        secret = next(m for m in pod["volumes"] if m["name"] == "shepherd-github")["secret"]
        self.assertEqual(secret, {"secretName": "read-app", "defaultMode": 0o440,
                                  "items": [{"key": "rsa.pem", "path": "private-key.pem"}]})

    def test_history_secrets_are_api_only(self):
        gate = {"name": "history-gate", "key": "gate"}
        ingest = {"name": "history-ingest", "key": "ingest"}
        v = self.configured()
        names = {"RELAYGATE_SHEPHERD_HISTORY_SECRET": gate, "RELAYHISTORY_SELFHOST_SHEPHERD_SECRET": ingest}
        for name in names:
            self.assertNotIn(name, helm("relay-control", v).stdout)
            for suffix in ("", "_FILE"):
                self.refused(self.values(extra_env=[{"name": name+suffix, "value": "x"}]), "must not appear in extraEnv")
        v["shepherds"]["history"] = {"gateSecret": gate, "ingestSecret": ingest}
        docs = self.ok(v)
        pod = next(d for d in docs if d["kind"] == "Deployment")["spec"]["template"]["spec"]
        api = next(c for c in pod["containers"] if c["name"] == "api")
        for name, ref in names.items():
            self.assertIn({"name": name, "valueFrom": {"secretKeyRef": ref}}, api["env"])
            self.assertEqual(str(docs).count(ref["name"]), 1)
            self.refused({**v, "extraEnv": [{"name": "ALIAS", "valueFrom": {"secretKeyRef": ref}}]},
                         "extraEnv must not reference")
        for ref in [gate, {"name": v["existingSecret"], "key": "secret"},
                    {"name": "read-app", "key": "x"}, "inline", {}, {**ingest, "optional": True}]:
            v["shepherds"]["history"]["ingestSecret"] = ref
            self.refused(v, "shepherds.history")
        del v["shepherds"]["history"]["ingestSecret"]
        self.refused(v, "shepherds.history")

    def test_listener_key_is_never_projected_as_another_control_credential(self):
        name = "internal-server"
        v = self.values()
        v["introspection"] = {"tlsSecret": name}
        v["secretKeys"] = {"introspectSecret": "introspect-secret"}
        for setting, overlay in [
            ("integrations.github", {"integrations": {"github": {"existingSecret": name,
             "clientIdKey": "tls.crt", "clientSecretKey": "tls.key"}}}),
            ("analytics", {"analytics": {"existingSecret": name}}),
            ("sessionErasureApi", {"sessionErasureApi": {"enabled": True, "url": "https://erase.example.test",
                                                          "existingSecret": name}}),
            ("postgresCa", {"postgresCa": {"enabled": True, "secret": name, "key": "tls.key"}}),
            ("desktopFeed", {"desktopFeed": {"signingKeys": {"existingSecret": name}}}),
            ("historyUpload", {"historyUpload": {"credentials": {"existingSecret": name}}}),
            ("imagePullSecrets", {"imagePullSecrets": [{"name": name}]}),
            ("ingress.tls", {"ingress": {"tls": [{"secretName": name}]}}),
        ]:
            with self.subTest(setting=setting):
                self.refused({**v, **overlay}, "distinct from " + setting)
        self.refused({**v, "introspection": {"tlsSecret": name, "requireClientCert": True},
                      "extraEnv": [{"name": "RELAYCONTROL_INTROSPECTION_CLIENT_CA_FILE", "value": "duplicate"}]},
                     "must not appear in extraEnv")
        # A public CA ConfigMap remains a different Kubernetes object.
        self.ok({**v, "postgresCa": {"enabled": True, "configMap": name, "key": "ca.crt"}})
        v["mcpEvents"] = {"enabled": True}
        v["shepherds"] = {"bindings": {"name": "pins-v1", "key": "bindings.json"},
                          "history": {"gateSecret": {"name": name, "key": "another-key"},
                                      "ingestSecret": {"name": "history-ingest", "key": "secret"}}}
        self.refused(v, "distinct from introspection.tlsSecret")

    def test_history_secrets_cannot_alias_ca_or_other_control_secrets(self):
        history = {"gateSecret": {"name": "history-gate", "key": "gate"},
                   "ingestSecret": {"name": "history-ingest", "key": "ingest"}}
        v = self.configured()
        v["shepherds"]["history"] = history
        for ref in history.values():
            name = ref["name"]
            for key in (ref["key"], "another-key"):
                with self.subTest(secret=name, key=key):
                    self.refused({**v, "postgresCa": {"enabled": True, "secret": name, "key": key}},
                                 "distinct from postgresCa.secret")
                    self.refused({**v, "introspection": {"existingSecret": name, "key": key}},
                                 "distinct from introspection.existingSecret")
            self.refused({**v, "analytics": {"existingSecret": name}}, "distinct from analytics")
            self.refused({**v, "sessionErasureApi": {"enabled": True, "url": "https://erase.example.test",
                                                      "existingSecret": name}}, "distinct from sessionErasureApi")
            self.refused({**v, "integrations": {"example": {"existingSecret": name}}},
                         "distinct from integrations.example")
            self.refused({**v, "imagePullSecrets": [{"name": name}]}, "distinct from imagePullSecrets")
        # A ConfigMap with the same name is a separate Kubernetes object.
        for kind, name in [("configMap", "history-gate"), ("secret", "dedicated-ca")]:
            docs = self.ok({**v, "postgresCa": {"enabled": True, kind: name, "key": "ca.crt"}})
            job = next(d for d in docs if d["kind"] == "Job")
            self.assertNotIn("secretName: history-", yaml.safe_dump(job))

    def test_refuse_invalid_settings_and_migration_aliases(self):
        v = self.configured()
        self.refused({**v, "mcpEvents": {}}, "requires mcpEvents.enabled")
        self.refused({k: val for k, val in v.items() if k != "image"}, "requires a newer Control image")
        self.refused({**v, "shepherds": {"githubApp": {}}}, "shepherds.bindings")
        for field, value in [("id", "0"), ("installationId", 42), ("privateKeySecret", {}),
                             ("privateKeySecret", {"name": v["existingSecret"], "key": "key"}),
                             ("privateKeySecret", {"name": "read-app", "key": "../key"}),
                             ("allowlist", "inline"), ("allowlist", v["shepherds"]["bindings"]),
                             ("privateKey", "inline"), ("optionalReads", "actions"),
                             ("optionalReads", ["issues"]), ("optionalReads", ["actions", "actions"])]:
            with self.subTest(field=field, value=value):
                bad = self.configured()
                bad["shepherds"]["githubApp"][field] = value
                self.refused(bad, "shepherds.githubApp")
        for suffix in ("ID", "PRIVATE_KEY", "PRIVATE_KEY_FILE", "INSTALLATION_ID", "ALLOWLIST", "OPTIONAL_READS"):
            self.refused(self.values(extra_env=[{"name": self.prefix+suffix, "value": "x"}]), "must not appear in extraEnv")
        for source in ({"secretKeyRef": v["shepherds"]["githubApp"]["privateKeySecret"]},
                       {"configMapKeyRef": v["shepherds"]["bindings"]},
                       {"configMapKeyRef": v["shepherds"]["githubApp"]["allowlist"]}):
            self.refused({**v, "extraEnv": [{"name": "ALIAS", "valueFrom": source}]}, "extraEnv must not reference")

    def test_disabled_umbrella_components_ignore_saved_history_refs(self):
        components = {k: False for k in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components["control"] = True
        sub = self.configured()
        sub.setdefault("services", {}).setdefault("relayhistoryBackend", "legacy")
        sub["shepherds"]["history"] = {"gateSecret": {"name": "new-gate", "key": "gate"},
                                       "ingestSecret": {"name": "new-ingest", "key": "ingest"}}
        values = {"components": components, "relay-control": sub,
                  "relaygate": {"shepherdHistory": True, "secrets": {"shepherdHistorySecret": {"name": "old"}}},
                  "sessions-pipeline": {"ingestEdge": {"enabled": True, "shepherdBatch": True,
                                                       "shepherdSecret": {"name": "old"}}}}
        docs = self.ok(values, chart="agent-relay")
        self.assertIn("RELAYGATE_SHEPHERD_HISTORY_SECRET", control(docs)[0]["api"])

    def test_umbrella(self):
        components = {k: False for k in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components["control"] = True
        sub = self.configured()
        sub.setdefault("services", {}).setdefault("relayhistoryBackend", "legacy")
        env, _ = control(self.ok({"components": components, "relay-control": sub}, chart="agent-relay"))
        self.assertEqual(env["api"][self.prefix+"ID"], "42")
        for name, settings in env.items():
            if name != "api":
                self.assertNotIn(self.pins, settings)
                self.assertFalse(any(k.startswith(self.prefix) for k in settings))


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
