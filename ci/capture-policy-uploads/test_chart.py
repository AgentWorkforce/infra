"""Capture policy upload check values: sessions-pipeline ingestEdge.capturePolicyUploads and
relay-control capturePolicyUploads. null renders nothing; report|enforce render the env var;
anything else fails the render. The binaries accept exactly report|enforce (unset means report):
relayhistory-pipeline selfhost-config.ts selfhostCapturePolicyUploads and relay-control
src/config.ts loadCapturePolicyUploads."""
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
PIPELINE_FIXTURE = ROOT / "charts/sessions-pipeline/ci/ingest-edge-values.yaml"
CONTROL_FIXTURE = ROOT / "charts/relay-control/ci/default-values.yaml"
PIPELINE_ENV = "RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS"
CONTROL_ENV = "SELFHOST_CAPTURE_POLICY_UPLOADS"
INVALID = ["", "Enforce", "REPORT", "on", "off", "true", True, False, 1, ["enforce"], {"mode": "enforce"}]


def helm(chart, values):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "values.yaml"
        path.write_text(yaml.safe_dump(values))
        return subprocess.run(["helm", "template", "ci", str(ROOT / "charts" / chart), "-n", "ci", "--no-hooks", "-f", str(path)],
                              text=True, capture_output=True)


def docs(p):
    return [d for d in yaml.safe_load_all(p.stdout) if d]


class Base(unittest.TestCase):
    def ok(self, chart, values):
        p = helm(chart, values)
        self.assertEqual(p.returncode, 0, p.stderr)
        return docs(p)

    def refused(self, chart, values, message):
        p = helm(chart, values)
        self.assertNotEqual(p.returncode, 0, "rendered despite: " + message)
        self.assertIn(message, p.stderr)


def ingest_env(rendered):
    dep = next(d for d in rendered if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("-ingest-edge"))
    return {e["name"]: e.get("value") for e in dep["spec"]["template"]["spec"]["containers"][0]["env"]}


def control_env(rendered):
    """Env per container of the Control Deployment and of every Job (the migration Job), keyed kind/name/container."""
    out = {}
    for d in rendered:
        name = d["metadata"]["name"]
        if d["kind"] == "Deployment" and "control" in name and "webapp" not in name:
            pod, prefix = d["spec"]["template"]["spec"], ""
        elif d["kind"] == "Job":
            pod, prefix = d["spec"]["template"]["spec"], f"Job/{name}/"
        else:
            continue
        for c in pod["containers"] + pod.get("initContainers", []):
            out[prefix + c["name"]] = {e["name"]: e.get("value") for e in c.get("env", [])}
    assert "api" in out, "no Control Deployment rendered"
    return out


class IngestEdge(Base):
    def values(self, mode=..., **extra):
        v = yaml.safe_load(PIPELINE_FIXTURE.read_text())
        if mode is not ...:
            v["ingestEdge"]["capturePolicyUploads"] = mode
        v["ingestEdge"].update(extra)
        return v

    def test_default_null_renders_nothing(self):
        base = self.values()
        self.assertNotIn("capturePolicyUploads", base["ingestEdge"])
        self.assertNotIn(PIPELINE_ENV, ingest_env(self.ok("sessions-pipeline", base)))
        # An explicit null is the chart default: byte-identical to leaving it out.
        self.assertEqual(helm("sessions-pipeline", base).stdout, helm("sessions-pipeline", self.values(None)).stdout)

    def test_report_and_enforce_render(self):
        for mode in ("report", "enforce"):
            with self.subTest(mode=mode):
                env = ingest_env(self.ok("sessions-pipeline", self.values(mode)))
                self.assertEqual(env[PIPELINE_ENV], mode)

    def test_only_the_env_var_changes(self):
        base = helm("sessions-pipeline", self.values()).stdout.splitlines()
        enforce = helm("sessions-pipeline", self.values("enforce")).stdout.splitlines()
        added = [line for line in enforce if line not in base]
        self.assertEqual([line.strip() for line in added],
                         ['- { name: RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS, value: "enforce" }'])
        self.assertEqual(len(enforce), len(base) + 1)

    def test_invalid_refused(self):
        for mode in INVALID:
            with self.subTest(mode=mode):
                self.refused("sessions-pipeline", self.values(mode),
                             "ingestEdge.capturePolicyUploads must be null (unset), report or enforce")

    def test_extra_env_still_refused(self):
        self.refused("sessions-pipeline", self.values("enforce", extraEnv=[{"name": PIPELINE_ENV, "value": "enforce"}]),
                     "ingestEdge.extraEnv is not supported")

    def test_disabled_ingest_edge_renders_nothing(self):
        v = self.values("enforce")
        v["ingestEdge"]["enabled"] = False
        p = helm("sessions-pipeline", v)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn(PIPELINE_ENV, p.stdout)


class Control(Base):
    def values(self, mode=..., extra_env=None):
        v = yaml.safe_load(CONTROL_FIXTURE.read_text())
        if mode is not ...:
            v["capturePolicyUploads"] = mode
        if extra_env is not None:
            v["extraEnv"] = extra_env
        return v

    def test_default_null_renders_nothing(self):
        base = self.values()
        for env in control_env(self.ok("relay-control", base)).values():
            self.assertNotIn(CONTROL_ENV, env)
        self.assertEqual(helm("relay-control", base).stdout, helm("relay-control", self.values(None)).stdout)

    def test_report_and_enforce_render_on_the_api_only(self):
        for mode in ("report", "enforce"):
            with self.subTest(mode=mode):
                containers = control_env(self.ok("relay-control", self.values(mode)))
                # The migration Job must be rendered and checked too (extraEnv reaches it; this value must not).
                self.assertTrue(any(k.startswith("Job/") and k.endswith("/migrate") for k in containers), sorted(containers))
                self.assertEqual(containers["api"][CONTROL_ENV], mode)
                for name, env in containers.items():
                    if name != "api":
                        self.assertNotIn(CONTROL_ENV, env, name)

    def test_invalid_refused(self):
        for mode in INVALID:
            with self.subTest(mode=mode):
                self.refused("relay-control", self.values(mode), "capturePolicyUploads must be null (unset), report or enforce")

    def test_extra_env_cannot_set_the_name(self):
        for mode in (..., None, "enforce"):
            with self.subTest(mode=mode):
                self.refused("relay-control", self.values(mode, extra_env=[{"name": CONTROL_ENV, "value": "enforce"}]),
                             f"{CONTROL_ENV} is managed by structured chart values")


class Umbrella(Base):
    """Both values reach their subchart through the agent-relay umbrella."""

    def test_umbrella_passes_both(self):
        components = {k: False for k in yaml.safe_load((ROOT / "charts/agent-relay/values.yaml").read_text())["components"]}
        components["control"] = True
        control = yaml.safe_load(CONTROL_FIXTURE.read_text())
        control.setdefault("services", {}).setdefault("relayhistoryBackend", "legacy")
        control["capturePolicyUploads"] = "enforce"
        rendered = self.ok("agent-relay", {"components": components, "relay-control": control})
        self.assertEqual(control_env(rendered)["api"][CONTROL_ENV], "enforce")

        components["control"] = False
        components["sessionsPipeline"] = True
        pipeline = yaml.safe_load(PIPELINE_FIXTURE.read_text())
        pipeline["ingestEdge"]["capturePolicyUploads"] = "enforce"
        rendered = self.ok("agent-relay", {"components": components, "sessions-pipeline": pipeline})
        self.assertEqual(ingest_env(rendered)[PIPELINE_ENV], "enforce")
        pipeline["ingestEdge"]["capturePolicyUploads"] = "Enforce"
        self.refused("agent-relay", {"components": components, "sessions-pipeline": pipeline},
                     "ingestEdge.capturePolicyUploads must be null (unset), report or enforce")


if __name__ == "__main__":
    unittest.main()
