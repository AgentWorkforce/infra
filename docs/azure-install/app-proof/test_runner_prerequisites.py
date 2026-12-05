"""Actual offline runner, isolated PATH: fail before discovery, never install."""
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest


RUNNER = Path(__file__).resolve().parents[3] / 'scripts/selfhost/tests/run-tests.sh'


class RunnerPrerequisites(unittest.TestCase):
    def run_fixture(self, helm='working', date='working'):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / 'calls'
            # Bootstrap uses dirname before its prerequisite checks.
            (root / 'dirname').symlink_to('/usr/bin/dirname')
            tools = {
                'python3': '[ "$*" = "-c import yaml" ] && exit 0\nexit 99\n',
            }
            if helm != 'missing':
                tools['helm'] = '[ "$*" = "version --short" ] || exit 98\n' + (
                    'printf "v4.3.1+fixture\\n"\n' if helm == 'working' else 'exit 1\n')
            if date != 'missing':
                tools['date'] = ('exit 64\n' if date == 'bsd' else
                                 'printf "1\\n"\n' if date == 'wrong-result' else
                                 'case "$*" in\n'
                                 '  "-u -d @0 +%s"|"-d 1970-01-01 00:00:00 UTC +%s") printf "0\\n" ;;\n'
                                 '  *) exit 98 ;;\nesac\n')
            for name, body in tools.items():
                tool = root / name
                tool.write_text('#!/bin/sh\nprintf "%s:%s\\n" "${0##*/}" "$*" >>"$CALLS"\n' + body)
                tool.chmod(0o700)
            result = subprocess.run(['/bin/bash', str(RUNNER)],
                                    env={'PATH': str(root), 'CALLS': str(log)},
                                    capture_output=True, text=True)
            return result, log.read_text().splitlines()

    def assert_preflight_failure(self, helm='working', date='working', message=''):
        result, calls = self.run_fixture(helm, date)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertNotIn('python3:-m unittest discover', '\n'.join(calls))
        self.assertTrue(all(row.startswith(('python3:-c import yaml', 'helm:version --short', 'date:'))
                            for row in calls), calls)

    def test_missing_helm_refuses_before_discovery(self):
        self.assert_preflight_failure(helm='missing', message='working local Helm')

    def test_unusable_helm_refuses_before_discovery(self):
        self.assert_preflight_failure(helm='broken', message='working local Helm')

    def test_missing_date_refuses_before_discovery(self):
        self.assert_preflight_failure(date='missing', message='GNU-compatible date -d')

    def test_bsd_or_wrong_date_result_refuses_before_discovery(self):
        for date in ('bsd', 'wrong-result'):
            with self.subTest(date=date):
                self.assert_preflight_failure(date=date, message='GNU-compatible date -d')

    def test_supported_tools_reach_discovery_without_installing(self):
        result, calls = self.run_fixture()
        self.assertEqual(result.returncode, 99)  # Fake Python deliberately stops at discovery.
        self.assertEqual(calls[:4], ['python3:-c import yaml', 'helm:version --short',
                                    'date:-u -d @0 +%s', 'date:-d 1970-01-01 00:00:00 UTC +%s'])
        self.assertTrue(calls[4].startswith('python3:-m unittest discover '), calls)
        self.assertEqual(len(calls), 5)

    def test_preflight_precedes_discovery_and_mock_path(self):
        source = RUNNER.read_text()
        self.assertLess(source.index('# END SELFHOST_LOCAL_TOOLS_PREFLIGHT'),
                        source.index('python3 -m unittest discover'))
        self.assertLess(source.index('python3 -B -m unittest discover'),
                        source.index('export PATH="${mock_bin}:${PATH}"'))


if __name__ == '__main__':
    unittest.main()
