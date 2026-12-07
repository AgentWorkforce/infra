"""Synthetic checks for the production-facing hook switch helper."""

import importlib.util
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("hook_switch", Path(__file__).with_name("hook-switch.py"))
hook_switch = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(hook_switch)


class HookSwitchTests(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name) / "home"
        self.backup = Path(self.temp.name) / "backup"
        self.backup.mkdir()
        (self.home / ".claude").mkdir(parents=True)
        (self.home / ".codex").mkdir()
        self.markers = self.home / "Library/Application Support/com.agentrelay.desktop.alpha"
        self.markers.mkdir(parents=True)
        for marker in ("claude_session_hook.alpha.desired", "codex_stop_hook.alpha.desired"):
            (self.markers / marker).write_text("off\n")
        self.prod_helper = self.home / "Applications" / Path(hook_switch.PROD).relative_to("/Applications")
        self.alpha_helper = self.home / "Applications" / Path(hook_switch.ALPHA).relative_to("/Applications")
        for helper in (self.prod_helper, self.alpha_helper):
            helper.parent.mkdir(parents=True)
            helper.write_text("#!/bin/sh\nexit 0\n")
            helper.chmod(0o700)
        self.prod = {"command": f"'{self.prod_helper}' codex-stop-hook", "type": "command"}
        self.alpha = {"command": f"'{self.alpha_helper}' codex-stop-hook", "type": "command"}
        self.other = {"command": "unrelated-hook", "type": "command"}
        current = {"hooks": {"SessionStart": [{"matcher": "start", "hooks": [self.prod, self.other]}]}, "keep": "yes"}
        reference = {"hooks": {"SessionStart": [{"matcher": "start", "hooks": [self.prod, self.alpha]}]}}
        for name in ("claude-settings.json", "codex-hooks.json"):
            (self.backup / name).write_text(json.dumps(reference))
        self.managed = self.home / "managed-claude.json"
        self.managed.write_text(json.dumps(current))
        (self.home / ".claude/settings.json").symlink_to(self.managed)
        self.codex = self.home / ".codex/hooks.json"
        self.codex.write_text(json.dumps(current))

    def run_action(self, action):
        with patch.object(sys, "argv", ["hook-switch.py", action, "--home", str(self.home),
                                        "--backup", str(self.backup), "--apply"]):
            hook_switch.main()

    def hooks(self, path):
        return json.loads(path.read_text())["hooks"]["SessionStart"][0]["hooks"]

    def test_cut_repeat_rollback_preserves_other_and_symlink(self):
        self.run_action("cut")
        self.assertTrue((self.home / ".claude/settings.json").is_symlink())
        for path in (self.managed, self.codex):
            self.assertEqual(self.hooks(path), [self.other, self.alpha])
        self.run_action("cut")
        self.run_action("rollback")
        for path in (self.managed, self.codex):
            self.assertEqual(self.hooks(path), [self.other, self.prod])

    def test_changed_prod_hook_blocks_cut_before_write(self):
        changed = json.loads(self.codex.read_text())
        changed["hooks"]["SessionStart"][0]["hooks"][0]["command"] += " --changed"
        self.codex.write_text(json.dumps(changed))
        edited_bytes = self.codex.read_bytes()
        with self.assertRaisesRegex(ValueError, "differ from"):
            self.run_action("cut")
        self.assertEqual(self.hooks(self.managed), [self.prod, self.other])
        self.assertEqual(self.codex.read_bytes(), edited_bytes)

    def test_user_installed_alpha_helper_is_recognized(self):
        user_helper = self.home / "Applications" / Path(hook_switch.ALPHA).relative_to("/Applications")
        self.assertEqual(hook_switch.flavor({"command": f"'{user_helper}' codex-stop-hook"}, self.home), "alpha")

    def test_missing_alpha_helper_blocks_cut_before_write(self):
        self.alpha_helper.chmod(0o600)
        before = self.managed.read_bytes()
        with self.assertRaisesRegex(ValueError, "not executable"):
            self.run_action("cut")
        self.assertEqual(self.managed.read_bytes(), before)

    def test_missing_production_helper_blocks_cut_before_write(self):
        self.prod_helper.chmod(0o600)
        before = self.managed.read_bytes()
        with self.assertRaisesRegex(ValueError, "prod helper is missing or not executable"):
            self.run_action("cut")
        self.assertEqual(self.managed.read_bytes(), before)

    def test_unquoted_relay_command_blocks_cut_before_write(self):
        changed = json.loads(self.codex.read_text())
        changed["hooks"]["Stop"] = [{"hooks": [{"command":
            str(self.prod_helper).replace(" ", "\\ ") + " codex-stop-hook", "type": "command"}]}]
        self.codex.write_text(json.dumps(changed))
        before = self.managed.read_bytes()
        with self.assertRaisesRegex(ValueError, "unrecognized Relay hook command syntax"):
            self.run_action("cut")
        self.assertEqual(self.managed.read_bytes(), before)

    def test_unpaired_event_blocks_cut_before_write(self):
        reference = json.loads((self.backup / "codex-hooks.json").read_text())
        reference["hooks"]["Stop"] = [{"hooks": [self.prod]}]
        (self.backup / "codex-hooks.json").write_text(json.dumps(reference))
        before = self.managed.read_bytes()
        with self.assertRaisesRegex(ValueError, "unmatched production and Alpha"):
            self.run_action("cut")
        self.assertEqual(self.managed.read_bytes(), before)

    def test_malformed_backup_blocks_cut_before_write(self):
        (self.backup / "codex-hooks.json").write_text("[]")
        before = self.managed.read_bytes()
        with self.assertRaisesRegex(ValueError, "must contain a hooks object"):
            self.run_action("cut")
        self.assertEqual(self.managed.read_bytes(), before)

    def test_inspect_requires_all_live_prod_hooks(self):
        for path in (self.managed, self.codex):
            data = json.loads(path.read_text())
            data["hooks"]["SessionStart"][0]["hooks"] = [self.other]
            path.write_text(json.dumps(data))
        with patch.object(sys, "argv", ["hook-switch.py", "inspect", "--home", str(self.home),
                                        "--backup", str(self.backup)]):
            with self.assertRaisesRegex(ValueError, "differ from"):
                hook_switch.main()

    def test_cut_refuses_missing_production_baseline(self):
        for path in (self.managed, self.codex):
            data = json.loads(path.read_text())
            data["hooks"]["SessionStart"][0]["hooks"] = [self.other]
            path.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "differ from"):
            self.run_action("cut")
        self.assertEqual(self.hooks(self.managed), [self.other])

    def test_rollback_replaces_changed_managed_hook(self):
        self.run_action("cut")
        for path in (self.managed, self.codex):
            data = json.loads(path.read_text())
            data["hooks"]["SessionStart"][0]["hooks"].append(
                {"command": f"'{self.alpha_helper}' codex-stop-hook --changed", "type": "command"})
            path.write_text(json.dumps(data))
        self.run_action("rollback")
        for path in (self.managed, self.codex):
            self.assertEqual(self.hooks(path), [self.other, self.prod])

    def test_rollback_refuses_changed_live_production_hook(self):
        self.run_action("cut")
        changed = json.loads(self.codex.read_text())
        changed["hooks"]["SessionStart"][0]["hooks"].append(
            {"command": f"'{self.prod_helper}' codex-stop-hook --changed", "type": "command"})
        self.codex.write_text(json.dumps(changed))
        before = self.managed.read_bytes()
        with self.assertRaisesRegex(ValueError, "live production hooks differ"):
            self.run_action("rollback")
        self.assertEqual(self.managed.read_bytes(), before)
        self.assertEqual(self.hooks(self.codex)[-1]["command"],
                         f"'{self.prod_helper}' codex-stop-hook --changed")

    def test_failed_second_write_restores_first_and_markers(self):
        before = self.managed.read_bytes()
        real_write = hook_switch.write_atomic
        calls = 0

        def fail_second(path, payload):
            nonlocal calls
            calls += 1
            if calls == 2:
                raise OSError("synthetic second-write failure")
            return real_write(path, payload)

        with patch.object(hook_switch, "write_atomic", side_effect=fail_second):
            with self.assertRaisesRegex(OSError, "synthetic second-write failure"):
                self.run_action("cut")
        self.assertEqual(self.managed.read_bytes(), before)
        self.assertEqual(self.hooks(self.codex), [self.prod, self.other])
        for marker in ("claude_session_hook.alpha.desired", "codex_stop_hook.alpha.desired"):
            self.assertEqual((self.markers / marker).read_text(), "off\n")


if __name__ == "__main__":
    unittest.main()
