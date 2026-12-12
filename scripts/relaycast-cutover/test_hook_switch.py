"""Synthetic checks for the production-facing hook switch helper."""

import importlib.util
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("hook_switch", Path(__file__).with_name("hook-switch.py"))
hook_switch = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(hook_switch)


class HookSwitchTests(unittest.TestCase):
    def setUp(self):
        platform_patch = patch.object(sys, "platform", "darwin")
        platform_patch.start()
        self.addCleanup(platform_patch.stop)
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

    def test_mixed_quoted_relay_command_blocks_cut_before_write(self):
        changed = json.loads(self.codex.read_text())
        mixed = "'" + str(self.prod_helper).removesuffix(" Helper") + "'\\ Helper codex-stop-hook"
        changed["hooks"]["Stop"] = [{"hooks": [{"command": mixed, "type": "command"}]}]
        self.codex.write_text(json.dumps(changed))
        before_claude = self.managed.read_bytes()
        before_codex = self.codex.read_bytes()
        with self.assertRaisesRegex(ValueError, "unrecognized Relay hook command syntax"):
            self.run_action("cut")
        self.assertEqual(self.managed.read_bytes(), before_claude)
        self.assertEqual(self.codex.read_bytes(), before_codex)

    def test_other_site_profile_hook_is_unrelated(self):
        profile_helper = "/Applications/Agent Relay 2.app/Contents/Helpers/Agent Relay Helper"
        site_socket = f"{self.home}/Library/Application Support/com.apricothealth.desktop/run/relay.sock"
        site = {"command": f"'{profile_helper}' claude-session-hook --profile=_408c5b034ff1 --socket '{site_socket}'",
                "type": "command"}
        data = {"hooks": {"SessionStart": [{"hooks": [self.prod, site]}]}}
        hook_switch.reject_unrecognized_relay_hooks(data, self.home, client="claude")
        self.assertTrue(hook_switch.site_profile_hook(site, self.home, client="claude", event="SessionStart"))
        for event in (None, "Stop", "PreToolUse"):
            self.assertFalse(hook_switch.site_profile_hook(site, self.home, client="claude", event=event), event)
        codex_site = dict(site, command=site["command"].replace("claude-session-hook", "codex-stop-hook"))
        for event in ("PostToolUse", "SessionStart", "Stop"):
            self.assertTrue(hook_switch.site_profile_hook(codex_site, self.home, client="codex", event=event), event)
        self.assertFalse(hook_switch.site_profile_hook(codex_site, self.home, client="codex", event="PreToolUse"))
        question_site = dict(site, command=site["command"].replace("claude-session-hook", "claude-question-hook"))
        self.assertFalse(hook_switch.site_profile_hook(question_site, self.home, client="claude", event="PreToolUse"))
        stop_site = dict(site, command=site["command"].replace("claude-session-hook", "claude-stop-hook"))
        with self.assertRaisesRegex(ValueError, "unrecognized Relay hook"):
            hook_switch.reject_unrecognized_relay_hooks({"hooks": {"Stop": [{"hooks": [stop_site]}]}}, self.home, client="claude")
        with self.assertRaisesRegex(ValueError, "unrecognized Relay hook"):
            hook_switch.reject_unrecognized_relay_hooks({"hooks": {"Stop": [{"hooks": [site]}]}}, self.home, client="claude")
        for refused_socket in ("", "/tmp/relay.sock", f"{self.home}/Library/Application Support/x/relay.sock",
                               f"{self.home}/Library/Application Support/com.agentrelay.desktop/run/relay.sock",
                               f"{self.home}/Library/Application Support/com.agentrelay.desktop.alpha/run/relay.sock",
                               f"{self.home}/Library/Application Support/../x/run/relay.sock"):
            entry = dict(site, command=f"'{profile_helper}' claude-session-hook --profile=_408c5b034ff1 --socket '{refused_socket}'")
            self.assertFalse(hook_switch.site_profile_hook(entry, self.home, client="claude", event="SessionStart"), refused_socket)
        no_socket = dict(site, command=f"'{profile_helper}' claude-session-hook --profile=_408c5b034ff1")
        self.assertFalse(hook_switch.site_profile_hook(no_socket, self.home, client="claude", event="SessionStart"))
        other_profile = dict(site, command=site["command"].replace("_408c5b034ff1", "_other"))
        self.assertFalse(hook_switch.site_profile_hook(other_profile, self.home, client="claude", event="SessionStart"))
        self.assertIsNone(hook_switch.flavor(site, self.home))
        self.assertEqual(hook_switch.unrelated_hooks_sha256(data, self.home),
                         hook_switch.unrelated_hooks_sha256({"hooks": {"SessionStart": [{"hooks": [site]}]}}, self.home))
        # Bound to the observed client file: the same command under the other client refuses.
        self.assertFalse(hook_switch.site_profile_hook(site, self.home, client="codex", event="SessionStart"))
        self.assertFalse(hook_switch.site_profile_hook(site, self.home, client=None, event="SessionStart"))
        self.assertFalse(hook_switch.site_profile_hook(codex_site, self.home, client="claude", event="Stop"))
        with self.assertRaisesRegex(ValueError, "unrecognized Relay hook"):
            hook_switch.reject_unrecognized_relay_hooks({"hooks": {"SessionStart": [{"hooks": [site]}]}}, self.home, client="codex")
        # Socket id pinned to the verified Apricot build; unlisted and dot-only ids refuse.
        for socket_id in ("com.example.desktop", "com.apricothealth.desktop.alpha", ".", "..", "...", "-"):
            sock = f"{self.home}/Library/Application Support/{socket_id}/run/relay.sock"
            entry = dict(site, command=f"'{profile_helper}' claude-session-hook --profile=_408c5b034ff1 --socket '{sock}'")
            self.assertFalse(hook_switch.site_profile_hook(entry, self.home, client="claude", event="SessionStart"), socket_id)
        prod_helper = "/Applications/Agent Relay.app/Contents/Helpers/Agent Relay Helper"
        alpha_socket = "/Users/u/Library/Application Support/com.agentrelay.desktop.alpha/run/relay.sock"
        for refused in (
                f"'{profile_helper}' claude-session-hook",
                f"'{profile_helper}' claude-session-hook --profile=alpha",
                f"'{profile_helper}' claude-session-hook --profile=ALPHA",
                f"'{profile_helper}' claude-session-hook --profile 'alpha'",
                f"'{profile_helper}' claude-session-hook --profile=\"alpha\"",
                f"'{profile_helper}' claude-session-hook --profile=a --profile=b",
                f"'{profile_helper}' claude-session-hook --profile=x --verbose",
                f"'{profile_helper}' claude-session-hook --profile=x; '{prod_helper}' claude-stop-hook",
                f"'{profile_helper}' claude-session-hook --profile=x | sh",
                f"'{profile_helper}' claude-session-hook --profile=x && true",
                f"'{profile_helper}' claude-session-hook --profile=x `true`",
                "\"/Applications/$(touch /tmp/p).app/Contents/Helpers/Agent Relay Helper\" claude-session-hook --profile=x",
                "\"/Applications/Agent Relay${EMPTY}.app/Contents/Helpers/Agent Relay Helper\" claude-session-hook --profile=x",
                "'/Applications/X.app/Contents/Helpers/../../../Agent Relay.app/Contents/Helpers/Agent Relay Helper' "
                "claude-session-hook --profile=x",
                f"'{profile_helper}' claude-session-hook --profile=x --socket '{alpha_socket}'",
                f"'{profile_helper}' claude-session-hook --socket '/tmp/a --profile=x/relay.sock'",
                "'/Applications/Agent Relay Alpha 2.app/Contents/Helpers/Agent Relay Helper' claude-session-hook --profile=x",
                f"'{prod_helper}' claude-session-hook --profile=x",
                "'/opt/X.app/Contents/Helpers/Agent Relay Helper' claude-session-hook --profile=x",
                "'/opt/Agent Relay Helper' claude-session-hook --profile=x",
                "'/Applications/agent relay.app/Contents/Helpers/Agent Relay Helper' claude-session-hook --profile x",
                f"'{self.home}/Applications/Agent relay.app/Contents/Helpers/Agent Relay Helper' codex-stop-hook --profile x",
                f"'{profile_helper}' claude-session-hook --profile x --socket "
                "/Users/u/Library/Application?Support/com.agentrelay.desktop.al?ha/run/relay.sock",
                f"'{profile_helper}' claude-session-hook --profile x --socket "
                "/Users/u/Library/Application' 'Support/com.agentrelay.desktop.{al,x}pha/run/relay.sock",
                f"'{profile_helper}' claude-session-hook --profile x --socket /*",
                f"'{profile_helper}' claude-session-hook --profile x --socket (id)",
                f"'{profile_helper}' claude-session-hook --profile x --socket ~/relay.sock",
                f"'{profile_helper}' claude-session-hook --profile x --socket "
                "'/Users/u/Library/Application Support/com.agentrelay.desktop/run/relay.sock'"):
            entry = {"command": refused, "type": "command"}
            self.assertFalse(hook_switch.site_profile_hook(entry, self.home, client="claude", event="SessionStart"), refused)
        home_helper = self.home / "Applications/Agent Relay 2.app/Contents/Helpers/Agent Relay Helper"
        self.assertTrue(hook_switch.site_profile_hook(
            {"command": f"'{home_helper}' claude-session-hook --profile _408c5b034ff1 --socket '{site_socket}'",
             "type": "command"}, self.home, client="claude", event="SessionStart"))
        unquoted = {"command": profile_helper + " claude-session-hook --profile=x"}
        with self.assertRaisesRegex(ValueError, "unrecognized Relay hook"):
            hook_switch.reject_unrecognized_relay_hooks({"hooks": {"Stop": [{"hooks": [unquoted]}]}}, self.home)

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


class LinuxHookSwitchTests(unittest.TestCase):
    def test_cut_and_rollback_preserve_unrelated_hooks(self):
        with TemporaryDirectory() as temporary:
            home = Path(temporary) / "home"
            backup = Path(temporary) / "backup"
            backup.mkdir()
            for directory in (home / ".claude", home / ".codex",
                              home / ".local/share/com.agentrelay.desktop.alpha"):
                directory.mkdir(parents=True)
            for marker in ("claude_session_hook.alpha.desired", "codex_stop_hook.alpha.desired"):
                (home / ".local/share/com.agentrelay.desktop.alpha" / marker).write_text("off\n")
            alpha_probe = home / ".local/opt/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
            alpha_probe.parent.mkdir(parents=True)
            alpha_probe.write_text("#!/bin/sh\nexit 0\n")
            alpha_probe.chmod(0o700)
            prod = {"command": "/usr/lib/agent-relay/agent-relay-probe codex-stop-hook --socket /run/user/1001/agent-relay/relay.sock"}
            alpha = {"command": str(alpha_probe) + " codex-stop-hook --socket /run/user/1001/agent-relay-alpha/relay.sock"}
            other = {"command": "unrelated-hook"}
            current = {"hooks": {"Stop": [{"hooks": [prod, other]}]}}
            reference = {"hooks": {"Stop": [{"hooks": [prod, alpha]}]}}
            for relative, name in ((".claude/settings.json", "claude-settings.json"),
                                   (".codex/hooks.json", "codex-hooks.json")):
                (home / relative).write_text(json.dumps(current))
                (backup / name).write_text(json.dumps(reference))
            real_isfile = hook_switch.os.path.isfile
            real_access = hook_switch.os.access
            prod_path = "/usr/lib/agent-relay/agent-relay-probe"
            with (patch.object(sys, "platform", "linux"),
                  patch.object(hook_switch.Path, "home", return_value=home),
                  patch.object(hook_switch.socket, "gethostname", return_value="ip-10-98-0-27"),
                  patch.object(hook_switch.pwd, "getpwuid", return_value=SimpleNamespace(pw_name="agent")),
                  patch.object(hook_switch.pwd, "getpwnam", return_value=SimpleNamespace(pw_dir=str(home))),
                  patch.object(hook_switch.os.path, "isfile", side_effect=lambda path: path == prod_path or real_isfile(path)),
                  patch.object(hook_switch.os, "access", side_effect=lambda path, mode: path == prod_path or real_access(path, mode))):
                self.assertEqual(hook_switch.flavor(prod, home), "prod")
                self.assertEqual(hook_switch.flavor(alpha, home), "alpha")
                self.assertEqual(hook_switch.flavor({"command": prod_path + " codex-stop-hook --profile=alpha"}, home), "alpha")
                self.assertEqual(hook_switch.flavor({"command": prod_path + " codex-stop-hook --profile alpha"}, home), "alpha")
                self.assertEqual(hook_switch.flavor({"command": prod_path + " codex-stop-hook --socket /run/user/1001/agent-relay-alpha/relay.sock"}, home), "alpha")
                self.assertEqual(hook_switch.flavor({"command": prod_path + " codex-stop-hook --socket=/run/user/1001/agent-relay-alpha/relay.sock"}, home), "alpha")
                self.assertEqual(hook_switch.flavor({"command": prod_path + " codex-stop-hook --profile=alphax"}, home), "prod")
                other_version = {"command": str(home / ".local/opt/agent-relay-alpha/2026.12.2/usr/lib/agent-relay/agent-relay-probe") + " codex-stop-hook"}
                self.assertIsNone(hook_switch.flavor(other_version, home))
                with self.assertRaisesRegex(ValueError, "unrecognized Relay hook"):
                    hook_switch.reject_unrecognized_relay_hooks({"hooks": {"Stop": [{"hooks": [other_version]}]}}, home)
                self.assertIsNone(hook_switch.flavor({"command": prod_path + " codex-stop-hook && touch /tmp/x"}, home))
                for action, expected in (("inspect", [prod, other]), ("cut", [other, alpha]),
                                         ("cut", [other, alpha]), ("rollback", [other, prod])):
                    argv = ["hook-switch.py", action, "--home", str(home), "--backup", str(backup),
                            "--expected-host", "ip-10-98-0-27"]
                    if action != "inspect":
                        argv.append("--apply")
                    with patch.object(sys, "argv", argv):
                        hook_switch.main()
                    for relative in (".claude/settings.json", ".codex/hooks.json"):
                        self.assertEqual(json.loads((home / relative).read_text())["hooks"]["Stop"][0]["hooks"], expected)
                with patch.object(sys, "argv", ["hook-switch.py", "cut", "--home", str(home),
                                                 "--backup", str(backup), "--expected-host", "other", "--apply"]):
                    with self.assertRaisesRegex(ValueError, "expected host"):
                        hook_switch.main()
                valid_argv = ["hook-switch.py", "cut", "--home", str(home),
                              "--backup", str(backup), "--expected-host", "ip-10-98-0-27", "--apply"]
                with patch.object(sys, "argv", valid_argv), patch.object(
                        hook_switch.pwd, "getpwuid", return_value=SimpleNamespace(pw_name="root")):
                    with self.assertRaisesRegex(ValueError, "expected host, account and home"):
                        hook_switch.main()
                with patch.object(sys, "argv", valid_argv), patch.object(
                        hook_switch.Path, "home", return_value=home / "wrong"):
                    with self.assertRaisesRegex(ValueError, "expected host, account and home"):
                        hook_switch.main()
                codex_path = home / ".codex/hooks.json"
                edited = json.loads(codex_path.read_text())
                edited["hooks"]["Stop"][0]["hooks"].append(
                    {"command": prod_path + " codex-stop-hook && touch /tmp/x"})
                codex_path.write_text(json.dumps(edited))
                with patch.object(sys, "argv", ["hook-switch.py", "inspect", "--home", str(home),
                                                 "--backup", str(backup)]):
                    with self.assertRaisesRegex(ValueError, "unrecognized Relay hook"):
                        hook_switch.main()

    def test_linux_desktop_asymmetric_claude_baseline(self):
        with TemporaryDirectory() as temporary:
            home = Path(temporary) / "home"
            backup = Path(temporary) / "backup"
            backup.mkdir()
            for directory in (home / ".claude", home / ".codex",
                              home / ".local/share/com.agentrelay.desktop.alpha"):
                directory.mkdir(parents=True)
            markers = home / ".local/share/com.agentrelay.desktop.alpha"
            for name in ("claude_session_hook.alpha.desired", "codex_stop_hook.alpha.desired"):
                (markers / name).write_text("off\n")
            prod_probe = home / ".local/lib/agent-relay/dev-unified-chat/agent-relay-probe"
            alpha_probe = home / ".local/lib/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
            for probe in (prod_probe, alpha_probe):
                probe.parent.mkdir(parents=True)
                probe.write_text("#!/bin/sh\nexit 0\n")
                probe.chmod(0o700)
            attestation = {"command": str(home / ".local/bin/agent-relay-probe") + " claude-attestation-hook"}
            alpha_attestation = {"command": str(home / ".local/bin/agent-relay-probe") +
                                 " claude-attestation-hook --socket /run/user/1001/agent-relay-alpha/relay.sock"}
            claude = {"PreToolUse": [{"hooks": [attestation, alpha_attestation]}]}
            claude_reference = json.loads(json.dumps(claude))
            for event, function in (("PreToolUse", "claude-question-hook"),
                                    ("SessionStart", "claude-session-hook"),
                                    ("Stop", "claude-stop-hook")):
                metadata = {"matcher": "AskUserQuestion"} if event == "PreToolUse" else {}
                claude_reference.setdefault(event, []).append({**metadata, "hooks": [{"command": str(alpha_probe) + " " + function}]})
            codex = {}
            codex_reference = {}
            for event in ("PostToolUse", "PreToolUse", "SessionStart", "Stop"):
                codex[event] = [{"hooks": [{"command": str(prod_probe) + " codex-stop-hook"}]}]
                codex_reference[event] = [{"hooks": [{"command": str(prod_probe) + " codex-stop-hook"},
                                                       {"command": str(alpha_probe) + " codex-stop-hook"}]}]
            codex["Stop"][0]["hooks"].append({"command": "unrelated-codex-hook"})
            claude_path = home / ".claude/settings.json"
            codex_path = home / ".codex/hooks.json"
            claude_path.write_text(json.dumps({"hooks": claude}))
            codex_path.write_text(json.dumps({"hooks": codex}))
            (backup / "claude-settings.json").write_text(json.dumps({"hooks": claude_reference}))
            (backup / "codex-hooks.json").write_text(json.dumps({"hooks": codex_reference}))
            before_claude = claude_path.read_bytes()
            before_codex = json.loads(codex_path.read_text())
            with (patch.object(sys, "platform", "linux"),
                  patch.object(hook_switch.Path, "home", return_value=home),
                  patch.object(hook_switch.socket, "gethostname", return_value="linuyc"),
                  patch.object(hook_switch.pwd, "getpwuid", return_value=SimpleNamespace(pw_name="khaliqgant")),
                  patch.object(hook_switch.pwd, "getpwnam", return_value=SimpleNamespace(pw_dir=str(home)))):
                original_unrelated = hook_switch.unrelated_hooks_sha256(json.loads(claude_path.read_text()), home, True)
                original_codex_unrelated = hook_switch.unrelated_hooks_sha256(json.loads(codex_path.read_text()), home, True)
                for direction in ("inspect", "cut", "cut", "rollback"):
                    argv = ["hook-switch.py", direction, "--home", str(home), "--backup", str(backup),
                            "--linux-desktop", "--expected-host", "linuyc", "--expected-user", "khaliqgant"]
                    if direction != "inspect":
                        argv.append("--apply")
                    with patch.object(sys, "argv", argv):
                        hook_switch.main()
                    current_claude = json.loads(claude_path.read_text())
                    current_codex = json.loads(codex_path.read_text())
                    self.assertEqual(hook_switch.unrelated_hooks_sha256(current_claude, home, True), original_unrelated)
                    self.assertEqual(hook_switch.unrelated_hooks_sha256(current_codex, home, True), original_codex_unrelated)
                    self.assertEqual(hook_switch.hooks_of(current_claude, "prod", home, True), [])
                    self.assertEqual(len(hook_switch.hooks_of(current_claude, "alpha", home, True)),
                                     3 if direction == "cut" else 0)
                    self.assertEqual(len(hook_switch.hooks_of(current_codex, "prod", home, True)),
                                     0 if direction == "cut" else 4)
                    self.assertEqual(len(hook_switch.hooks_of(current_codex, "alpha", home, True)),
                                     4 if direction == "cut" else 0)
                self.assertEqual(json.loads(claude_path.read_text()), json.loads(before_claude))
                self.assertEqual(hook_switch.hooks_of(json.loads(codex_path.read_text()), "prod", home, True),
                                 hook_switch.hooks_of(before_codex, "prod", home, True))
                for name in ("claude_session_hook.alpha.desired", "codex_stop_hook.alpha.desired"):
                    self.assertEqual((markers / name).read_text(), "off\n")
                malformed = json.loads((backup / "claude-settings.json").read_text())
                malformed["hooks"]["PreToolUse"][1]["matcher"] = "*"
                (backup / "claude-settings.json").write_text(json.dumps(malformed))
                with patch.object(sys, "argv", ["hook-switch.py", "inspect", "--home", str(home),
                                                     "--backup", str(backup), "--linux-desktop",
                                                     "--expected-host", "linuyc", "--expected-user", "khaliqgant"]):
                    with self.assertRaisesRegex(ValueError, "verified three Alpha event/matcher"):
                        hook_switch.main()
                with patch.object(sys, "argv", ["hook-switch.py", "cut", "--home", str(home),
                                                     "--backup", str(backup), "--linux-desktop",
                                                     "--expected-host", "linuyc", "--expected-user", "agent", "--apply"]):
                    with self.assertRaisesRegex(ValueError, "expected host, account and home"):
                        hook_switch.main()


if __name__ == "__main__":
    unittest.main()
