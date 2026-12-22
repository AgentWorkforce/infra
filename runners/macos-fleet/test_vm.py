"""Disposable slot and operator tests. No network, launchd, SSH, or VM required."""

import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch


def module(name):
    spec = importlib.util.spec_from_file_location(
        name, Path(__file__).with_name(name + ".py")
    )
    m = importlib.util.module_from_spec(spec)
    with patch("subprocess.check_output", return_value="dogpatch-mini"):
        spec.loader.exec_module(m)
    return m


class SlotTest(unittest.TestCase):
    def setUp(self):
        self.s = module("vm-job")
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        self.s.INPUT = root / "job-input"
        self.s.DISK = root / "vm"
        self.s.tart = MagicMock()
        self.s.INPUT.mkdir()
        for f in ("runner.tgz", "source.tgz"):
            (self.s.INPUT / f).touch()

    def test_no_nat_fallback(self):
        self.s.SOFTNET = self.s.INPUT / "softnet"
        with self.assertRaises(FileNotFoundError):
            self.s.boot("listen")
        self.s.SOFTNET.touch()
        with self.assertRaises(RuntimeError):
            self.s.boot("listen")
        self.s.tart.assert_not_called()
        self.assertIn("out @host", self.s.BLOCKED)
        self.assertIn("out 100.64.0.0/10", self.s.BLOCKED)

    def test_stale_job(self):
        self.s.DISK.mkdir()

        def tart(cmd, *_args, **_kwargs):
            if cmd == "delete":
                self.s.DISK.rmdir()

        self.s.tart.side_effect = tart
        self.s.clean()
        self.assertFalse(self.s.INPUT.exists())
        self.assertFalse(self.s.DISK.exists())

    def test_failed_delete(self):
        self.s.DISK.mkdir()
        with self.assertRaises(RuntimeError):
            self.s.clean()

    def test_unrelated_files_survive(self):
        other = self.s.INPUT / "other"
        other.touch()
        with self.assertRaises(OSError):
            self.s.clean()
        self.assertTrue(other.exists())

    def test_symlink(self):
        self.s.DISK.symlink_to(self.s.INPUT)
        with self.assertRaises(RuntimeError):
            self.s.clean()
        self.s.tart.assert_not_called()

    def test_private_failure_summary(self):
        self.s.ROOT = self.s.INPUT.parent
        self.s.tart.return_value.stdout = b"Unauthorized fixture-private-data"
        self.s.record_failure(1)
        path = self.s.ROOT / "last-listener-failure.log"
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertIn("Unauthorized", path.read_text())
        self.assertNotIn("fixture", path.read_text())

    def test_one_shot_input(self):
        config = b"fixture\n"
        with (
            patch("subprocess.Popen") as call,
            patch("select.select", return_value=([1], [], [])),
            patch("sys.stdin") as stdin,
        ):
            stdin.buffer.readline.return_value = config
            runner = call.return_value.__enter__.return_value
            runner.returncode = 0
            runner.poll.return_value = 0
            self.s.listen()
            self.assertNotIn("fixture", call.call_args.args[0])
            runner.stdin.write.assert_called_once_with(config)
            runner.stdin.close.assert_called_once()
            runner.poll.return_value = None
            with self.assertRaisesRegex(RuntimeError, "Controller disconnected"):
                self.s.listen()
            runner.kill.assert_called_once()


class OperatorTest(unittest.TestCase):
    def test_wrong_slot(self):
        c = module("vm-controller")
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(c.request, "build_opener") as opener,
        ):
            c.STATE = Path(tmp)
            auth = c.STATE / "sf-mini.auth"
            auth.write_text("fixture")
            auth.chmod(0o600)
            response = opener.return_value.open.return_value.__enter__.return_value
            response.headers = {"x-fleet-runner-name": "dogpatch-mini-cloud-test"}
            response.read.return_value = b"fixture"
            with self.assertRaises(RuntimeError):
                c.mint("sf-mini")
            response.headers = {"x-fleet-runner-name": "sf-mini-a-test"}
            self.assertEqual(c.mint("sf-mini")[1], b"fixture")
            auth.chmod(0o644)
            with self.assertRaises(RuntimeError):
                c.mint("sf-mini")


class OfflineTest(unittest.TestCase):
    def test_superseded(self):
        c = module("clean-offline")

        def row(n, status="offline", busy=False):
            return {
                "name": f"sf-mini-a-{n}",
                "id": n,
                "status": status,
                "busy": busy,
                "labels": [{"name": "sf-mini-relay"}],
            }

        rows = [
            row(1),
            row(2, busy=True),
            row(3, "online"),
            row(4),
            dict(row(0), name="other"),
        ]
        with patch.object(c, "api") as api:
            api.side_effect = [
                c.json.dumps([{"runners": rows[:2]}, {"runners": rows[2:]}]),
                c.json.dumps(rows[0]),
                "",
            ]
            c.clean(c.SLOTS[0], "sf-mini-a-3", True)
            api.assert_called_with(
                "repos/AgentWorkforce/relay-app/actions/runners/1", "--method", "DELETE"
            )
            self.assertEqual(api.call_count, 3)
            api.side_effect = [
                c.json.dumps([{"runners": rows[:2]}, {"runners": rows[2:]}]),
                c.json.dumps(row(1, "online")),
            ]
            c.clean(c.SLOTS[0], "sf-mini-a-3", True)
            self.assertEqual(api.call_count, 5)


class CapacityTest(unittest.TestCase):
    def setUp(self):
        self.s = module("sf-ready")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.s.STATE = Path(tmp.name).resolve()
        self.state = self.s.STATE / "sf-mini.state"
        self.state.write_text("timestamp minted sf-mini-a-123\n")
        self.row = dict(status="online", name="sf-mini-a-123", busy=False,
                        labels=[{"name": self.s.LABEL}])

    def hold(self, path):
        handle = path.open("wb")
        self.addCleanup(handle.close)
        self.s.fcntl.flock(handle, self.s.fcntl.LOCK_EX)

    def test_only_one_idle_registration_owned_by_this_controller(self):
        lock = self.s.STATE / "sf-mini.lock"
        lock.touch()
        pages = [{"runners": [self.row]}]
        with patch.object(self.s, "host_check", return_value=True) as health:
            self.assertFalse(self.s.ready(pages))
            self.hold(lock)
            for change in (dict(name="sf-mini-a-234"), dict(status="offline"),
                           dict(busy=True), dict(busy=None), dict(labels=[])):
                self.assertFalse(self.s.ready([{"runners": [dict(self.row, **change)]}]))
            self.assertFalse(self.s.ready(pages + pages))
            health.assert_not_called()
            self.assertTrue(self.s.ready(pages))
            health.return_value = False
            self.assertFalse(self.s.ready(pages))
            def replaced():
                self.state.write_text("timestamp minted sf-mini-a-234\n")
                return True
            health.side_effect = replaced
            self.assertFalse(self.s.ready(pages))

    def test_host_pressure_load_disk_and_clone(self):
        drive = self.s.STATE
        root = drive / "RelayWork" / self.s.getpass.getuser() / "ci-vm"
        inputs = root / "job-input"
        inputs.mkdir(parents=True)
        (inputs / "runner.tgz").touch()
        (root / "tart-home/vms/fleet-job").mkdir(parents=True)
        self.hold(root / "job.lock")
        with (patch.object(Path, "is_mount", return_value=True),
              patch("subprocess.check_output") as command,
              patch("os.getloadavg") as load,
              patch("shutil.disk_usage") as disk):
            def probe(pressure="1", pages=196608, cpu_load=15, free=100):
                command.side_effect = [
                    "SF-Mac-Mini", pressure, "10",
                    f"page size of 16384\nPages free: {pages}.\nPages inactive: 0.\nPages speculative: 0.",
                ]
                load.return_value = (0, cpu_load, 0)
                disk.return_value.free = free * 2**30
                return self.s.host_ready(drive)

            self.assertTrue(probe())
            self.assertFalse(probe(pressure="2"))
            self.assertFalse(probe(pages=196607))
            self.assertFalse(probe(cpu_load=16))
            self.assertFalse(probe(free=99))
            (inputs / "source.tgz").touch()
            self.assertFalse(probe())
