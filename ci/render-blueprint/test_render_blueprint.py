#!/usr/bin/env python3
"""Offline contract for the Render Blueprint (render.yaml and render/).

Schema validation against Render's published JSON Schema runs separately
(.github/workflows/render-blueprint.yml); this file checks what the schema
cannot:
  - every first-party image (render.yaml image URLs and render/*/Dockerfile
    FROM lines) is the digest self-hosted/customer-images.yaml records;
  - third-party bases are digest-pinned too;
  - the edge's Control paths equal the relay-webapp chart's single-host
    ingress paths (rendered with helm; HELM=<path> or helm on PATH, skipped
    without it unless REQUIRE_HELM=1);
  - Blueprint invariants: one region, private database, explicit PORTs,
    auto-deploy off, no literal secrets, the pre-deploy migration, and the
    environment the render/ entrypoints require;
  - the compose rehearsal pins the same images.
"""
import os
import re
import shutil
import subprocess
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
BLUEPRINT = yaml.safe_load((ROOT / "render.yaml").read_text())
SERVICES = {s["name"]: s for s in BLUEPRINT["services"]}
CUSTOMER_IMAGES = {
    i["id"]: i["current"]
    for i in yaml.safe_load((ROOT / "self-hosted/customer-images.yaml").read_text())["images"]
}
CADDYFILE = (ROOT / "render/edge/Caddyfile").read_text()
DOCKERFILES = sorted((ROOT / "render").glob("*/Dockerfile"))

# render.yaml service (or render/ directory) -> customer-images.yaml id.
FIRST_PARTY = {"relaycast": "relaycast", "control": "relay-control", "relay-webapp": "relay-webapp"}
DIGEST_REF = re.compile(r"^(?P<repo>[a-z0-9./_-]+)(?::[\w.-]+)?@(?P<digest>sha256:[0-9a-f]{64})$")
SECRET_NAME = re.compile(r"(SECRET|TOKEN|PASSWORD|_KEY$|_KEY_)")
SECRET_NAME_EXCEPTIONS = {"SELFHOST_ENCRYPTION_KEY_ID"}


def env_entries(service):
    return {e["key"]: e for e in SERVICES[service].get("envVars", [])}


def from_line(dockerfile):
    lines = [l.split()[1] for l in dockerfile.read_text().splitlines() if l.startswith("FROM ")]
    assert len(lines) == 1, f"{dockerfile}: expected one FROM"
    return lines[0]


def expected_ref(image_id):
    current = CUSTOMER_IMAGES[image_id]
    return current["repository"], current["digest"]


class Images(unittest.TestCase):
    def test_render_yaml_images_match_customer_images(self):
        for name, svc in SERVICES.items():
            if "image" not in svc:
                continue
            self.assertIn(name, FIRST_PARTY, f"{name}: unexpected prebuilt image")
            match = DIGEST_REF.match(svc["image"]["url"])
            self.assertIsNotNone(match, f"{name}: image must be pinned by digest")
            self.assertEqual((match["repo"], match["digest"]), expected_ref(FIRST_PARTY[name]), name)

    def test_dockerfiles_are_digest_pinned_and_first_party_bases_match(self):
        self.assertEqual({d.parent.name for d in DOCKERFILES}, {"control", "edge", "relaycast"})
        for dockerfile in DOCKERFILES:
            match = DIGEST_REF.match(from_line(dockerfile))
            self.assertIsNotNone(match, f"{dockerfile}: FROM must be pinned by digest")
            image_id = FIRST_PARTY.get(dockerfile.parent.name)
            if image_id:
                self.assertEqual((match["repo"], match["digest"]), expected_ref(image_id), str(dockerfile))

    def test_compose_rehearsal_pins_the_same_webapp_image(self):
        compose = yaml.safe_load((ROOT / "ci/render-blueprint/compose.yaml").read_text())
        self.assertEqual(compose["services"]["webapp"]["image"], SERVICES["relay-webapp"]["image"]["url"])


class EdgeRoutes(unittest.TestCase):
    def caddy_control_paths(self):
        block = re.search(r"# BEGIN control paths\n\s*@control path (.+)\n\s*# END control paths", CADDYFILE)
        self.assertIsNotNone(block, "Caddyfile: control path matcher not found")
        paths = block.group(1).split()
        prefixes = [p for p in paths if not p.endswith("/*")]
        # Whole-segment prefixes: every path appears bare and with /*.
        self.assertEqual(sorted(paths), sorted(prefixes + [p + "/*" for p in prefixes]))
        return prefixes

    def test_control_paths_match_the_single_host_chart(self):
        helm = os.environ.get("HELM") or shutil.which("helm")
        if not helm:
            if os.environ.get("REQUIRE_HELM") == "1":
                self.fail("helm is required (REQUIRE_HELM=1)")
            self.skipTest("helm not available")
        rendered = subprocess.run(
            [*helm.split(), "template", "x", str(ROOT / "charts/relay-webapp"),
             "--set", "ingress.enabled=true", "--set", "ingress.externalTls=true",
             "--set", "networkPolicy.enabled=false", "--set", "api.serviceName=relay-control",
             "--set", "global.singleHost.host=relay.example.com"],
            check=True, capture_output=True, text=True,
        ).stdout
        ingress = next(d for d in yaml.safe_load_all(rendered) if d and d.get("kind") == "Ingress")
        chart_paths = [
            p["path"]
            for rule in ingress["spec"]["rules"]
            for p in rule["http"]["paths"]
            if p["backend"]["service"]["name"] == "relay-control"
        ]
        self.assertTrue(chart_paths)
        self.assertEqual(sorted(self.caddy_control_paths()), sorted(chart_paths))

    def test_sessions_paths_answer_not_configured(self):
        self.assertIn("@sessions path /v1 /v1/*", CADDYFILE)
        self.assertIn("sessions_pipeline_not_configured", CADDYFILE)
        self.assertIn("reverse_proxy {$CONTROL_HOSTPORT}", CADDYFILE)
        self.assertIn("reverse_proxy {$WEBAPP_HOSTPORT}", CADDYFILE)


class Blueprint(unittest.TestCase):
    def test_one_region(self):
        regions = {r.get("region") for r in BLUEPRINT["services"] + BLUEPRINT["databases"]}
        self.assertEqual(regions, {"oregon"}, "private networking does not span regions")

    def test_database_is_private(self):
        for db in BLUEPRINT["databases"]:
            self.assertEqual(db.get("ipAllowList"), [], f"{db['name']} must allow no external connections")

    def test_every_service_declares_its_port(self):
        for name in SERVICES:
            self.assertIn("PORT", env_entries(name), f"{name}: hostport references need an explicit PORT")

    def test_git_built_services_do_not_auto_deploy(self):
        for name, svc in SERVICES.items():
            if svc["runtime"] == "docker":
                self.assertEqual(svc.get("autoDeployTrigger"), "off", f"{name}: an infra commit must not redeploy installs")
                self.assertTrue(svc["dockerfilePath"].startswith("./render/"), name)

    def test_single_instance(self):
        for name, svc in SERVICES.items():
            self.assertNotIn("numInstances", svc, name)
            self.assertNotIn("scaling", svc, name)
        self.assertNotEqual(SERVICES["relaycast"].get("plan"), "free", "a disk needs a paid plan")

    def test_no_literal_secrets(self):
        for name in SERVICES:
            for key, entry in env_entries(name).items():
                if SECRET_NAME.search(key) and key not in SECRET_NAME_EXCEPTIONS:
                    self.assertNotIn("value", entry, f"{name}.{key} looks secret: use generateValue, sync: false or a reference")

    def test_public_exposure(self):
        self.assertEqual({n for n, s in SERVICES.items() if s["type"] == "web"}, {"agent-relay", "relaycast"})
        self.assertEqual(env_entries("relaycast")["RELAYCAST_PUBLIC_WORKSPACE_CREATE"].get("value"), "false")

    def test_no_slug_references_outside_workflows(self):
        # Render resolves fromService `slug` for workflow services only; the
        # JSON Schema does not check the target type.
        for name in SERVICES:
            for key, entry in env_entries(name).items():
                ref = entry.get("fromService", {})
                if ref.get("property") == "slug":
                    self.assertEqual(ref["type"], "workflow", f"{name}.{key}")

    def test_public_hostnames_reference_render_defaults(self):
        # Control reads each web service's own RENDER_EXTERNAL_HOSTNAME. Render's
        # validator refuses a reference to another service's reference variable
        # ("cannot refer to reference env vars"), so no copy in between.
        control = env_entries("relay-control")
        for key, service in (("EDGE_PUBLIC_HOSTNAME", "agent-relay"), ("RELAYCAST_PUBLIC_HOSTNAME", "relaycast")):
            ref = control[key]["fromService"]
            self.assertEqual((ref["name"], ref["type"], ref.get("envVarKey")), (service, "web", "RENDER_EXTERNAL_HOSTNAME"), key)

    def test_no_references_to_reference_variables(self):
        for name in SERVICES:
            for key, entry in env_entries(name).items():
                ref = entry.get("fromService", {})
                if "envVarKey" not in ref:
                    continue
                target = env_entries(ref["name"]).get(ref["envVarKey"], {})
                self.assertFalse(
                    "fromService" in target or "fromDatabase" in target,
                    f"{name}.{key} refers to the reference variable {ref['name']}.{ref['envVarKey']}",
                )

    def test_control_migrates_before_deploy(self):
        self.assertEqual(
            SERVICES["relay-control"].get("preDeployCommand"),
            "/opt/agent-relay-render/control-entrypoint.sh migrate",
        )

    def test_entrypoint_requirements_are_wired(self):
        script = (ROOT / "render/control/control-entrypoint.sh").read_text()
        required = set()
        for line in re.findall(r"^\s*require ([A-Z_ ]+)$", script, re.M):
            required.update(line.split())
        self.assertTrue({"RENDER_DB_PASSWORD", "CONTROL_RUNTIME_DB_PASSWORD"} <= required)
        self.assertLessEqual(required, set(env_entries("relay-control")))
        for name in ("EDGE_PUBLIC_HOSTNAME", "RELAYCAST_PUBLIC_HOSTNAME", "RELAYCAST_HOSTPORT"):
            self.assertIn(name, script)
        control = env_entries("relay-control")
        self.assertEqual(control["RELAYCAST_INTERNAL_SECRET"]["fromService"]["envVarKey"], "RELAYCAST_INTERNAL_SECRET")
        self.assertTrue(env_entries("relaycast")["RELAYCAST_INTERNAL_SECRET"].get("generateValue"))
        for key in ("SELFHOST_BOOTSTRAP_ORG_NAME", "SELFHOST_BOOTSTRAP_ADMIN_EMAIL"):
            self.assertIs(control[key].get("sync"), False, f"{key} is prompted at deploy time")
        edge = env_entries("agent-relay")
        self.assertEqual(edge["CONTROL_HOSTPORT"]["fromService"]["name"], "relay-control")
        self.assertEqual(edge["WEBAPP_HOSTPORT"]["fromService"]["name"], "relay-webapp")


if __name__ == "__main__":
    unittest.main()
