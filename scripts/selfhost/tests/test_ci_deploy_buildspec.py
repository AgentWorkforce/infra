"""The ci-deploy module's INSTALL phase: which tools each build installs (CI_DEPLOY_TOOLS).

Renders the buildspec from terraform/modules/aws/ci-deploy/codebuild.tf and runs its install commands in one bash
shell, as CodeBuild does, with curl, sha256sum, tar, install, chmod, python3 and dnf replaced by recorders.
"""
import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[3]
MODULE = ROOT / "terraform/modules/aws/ci-deploy/codebuild.tf"
STUBS = ("curl", "sha256sum", "tar", "install", "chmod", "python3", "dnf")
ALL_APPLY = {"helm", "kubectl", "pyyaml", "postgresql"}
ALL_PLAN = {"helm", "kubectl", "pyyaml"}


def buildspec():
    text = MODULE.read_text()
    body = re.search(r"buildspec = <<-EOT\n(.*?)\n\s*EOT\n", text, re.S)[1]
    # Terraform: <<-EOT strips the common indentation and $${ is a literal ${.
    return yaml.safe_load(textwrap.dedent(body).replace("$${", "${"))


def run_install(project, mode=None, tools=None):
    """Runs the install phase; returns (exit code, output, installed tool set)."""
    commands = buildspec()["phases"]["install"]["commands"]
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        bin_dir, home, log = tmp / "stubs", tmp / "home", tmp / "calls"
        bin_dir.mkdir()
        home.mkdir()
        for name in STUBS:
            stub = bin_dir / name
            stub.write_text(f'#!/usr/bin/env bash\nprintf "%s\\n" "{name} $*" >> "{log}"\n')
            stub.chmod(0o755)
        env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "HOME": str(home), "CI_DEPLOY_PROJECT_MODE": project,
               "HELM_VERSION": "v0", "HELM_SHA256": "h", "KUBECTL_VERSION": "v0", "KUBECTL_SHA256": "k"}
        if mode is not None:
            env["MODE"] = mode
        if tools is not None:
            env["CI_DEPLOY_TOOLS"] = tools
        done = subprocess.run(["bash", "-c", "\n".join(commands)], env=env, capture_output=True, text=True, timeout=30)
        calls = log.read_text().splitlines() if log.exists() else []
    installed = set()
    for call in calls:
        if call.startswith("curl ") and "helm-v0" in call:
            installed.add("helm")
        elif call.startswith("curl ") and "/kubectl" in call:
            installed.add("kubectl")
        elif call.startswith("python3 -m pip install") and "pyyaml==6.0.2" in call:
            installed.add("pyyaml")
        elif call.startswith("dnf install") and "postgresql18" in call:
            installed.add("postgresql")
    return done.returncode, done.stdout + done.stderr, installed


class InstallPhaseTest(unittest.TestCase):
    def test_unset_keeps_todays_installs(self):
        self.assertEqual(run_install("plan")[::2], (0, ALL_PLAN))
        self.assertEqual(run_install("apply")[::2], (0, ALL_APPLY))
        self.assertEqual(run_install("apply", mode="rollback")[::2], (0, ALL_APPLY))
        self.assertEqual(run_install("apply", mode="custom-step")[::2], (0, ALL_APPLY))

    def test_empty_or_blank_keeps_todays_installs(self):
        for tools in ("", " ", ","):
            self.assertEqual(run_install("apply", mode="custom-step", tools=tools)[::2], (0, ALL_APPLY), tools)

    def test_deploy_modes_ignore_the_list(self):
        # ci-deploy.sh needs every tool: plan, apply and rollback always get them.
        self.assertEqual(run_install("plan", tools="kubectl")[::2], (0, ALL_PLAN))
        self.assertEqual(run_install("plan", mode="custom-step", tools="kubectl")[::2], (0, ALL_PLAN))
        self.assertEqual(run_install("apply", tools="kubectl")[::2], (0, ALL_APPLY))
        self.assertEqual(run_install("apply", mode="apply", tools="none")[::2], (0, ALL_APPLY))
        self.assertEqual(run_install("apply", mode="rollback", tools="kubectl")[::2], (0, ALL_APPLY))

    def test_custom_mode_installs_only_the_listed_tools(self):
        self.assertEqual(run_install("apply", mode="custom-step", tools="kubectl")[::2], (0, {"kubectl"}))
        self.assertEqual(run_install("apply", mode="custom-step", tools="kubectl,helm")[::2], (0, {"kubectl", "helm"}))
        self.assertEqual(run_install("apply", mode="custom-step", tools="pyyaml postgresql")[::2], (0, {"pyyaml", "postgresql"}))
        self.assertEqual(run_install("apply", mode="custom-step", tools="none")[::2], (0, set()))

    def test_unknown_tool_stops_the_build(self):
        for tools in ("kubect", "kubectl,terraform", "*", "kubectl;id", "$(id)"):
            code, out, installed = run_install("apply", mode="custom-step", tools=tools)
            self.assertNotEqual(code, 0, tools)
            self.assertIn("CI_DEPLOY_TOOLS: unknown tool", out)
            self.assertEqual(installed, set(), tools)

    def test_plan_project_never_reads_the_list(self):
        # The plan project always runs ci-deploy.sh plan, so even a name it does not know is not looked at.
        self.assertEqual(run_install("plan", tools="postgresql")[::2], (0, ALL_PLAN))
        self.assertEqual(run_install("plan", tools="bogus")[::2], (0, ALL_PLAN))

    def test_postgresql_is_not_offered_to_a_plan_set(self):
        code, out, installed = run_install("apply", mode="custom-step", tools="kubectl\tpostgresql\nhelm")
        self.assertEqual((code, installed), (0, {"kubectl", "postgresql", "helm"}))

    def test_pins_are_unchanged(self):
        text = MODULE.read_text()
        for pin in ('HELM_VERSION    = "v3.22.0"', 'KUBECTL_VERSION = "v1.35.10"', '"pyyaml==6.0.2"', "postgresql18"):
            self.assertIn(pin, text)
        spec = "\n".join(buildspec()["phases"]["install"]["commands"])
        self.assertIn('echo "${HELM_SHA256}  /tmp/helm.tgz" | sha256sum -c -', spec)
        self.assertIn('echo "${KUBECTL_SHA256}  $HOME/bin/kubectl" | sha256sum -c -', spec)


if __name__ == "__main__":
    unittest.main()
