#!/usr/bin/env python3
"""Exact list-filter opt-in stays runtime-reader-only and fails closed on bad config."""
import copy
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml
from test_search_limits import ROOT, render

FLAG = 'READ_API_SESSION_LIST_FILTERS'
READER = ('Deployment', 'agent-relay-read-api')


def documents(result):
    if result.returncode:
        raise AssertionError(result.stderr)
    return {(d['kind'], d['metadata']['name']): d for d in yaml.safe_load_all(result.stdout) if d}


def without_flag(document):
    result = copy.deepcopy(document)
    env = result['spec']['template']['spec']['containers'][0]['env']
    flags = [e for e in env if e['name'] == FLAG]
    if flags != [{'name': FLAG, 'value': 'true'}]:
        raise AssertionError(flags)
    env.remove(flags[0])
    return result


def leaf(overrides=None):
    args = ['helm', 'template', 'reader', 'charts/session-read-api', '-n', 'agent-relay',
            '-f', 'charts/session-read-api/ci/default-values.yaml']
    with tempfile.TemporaryDirectory() as folder:
        if overrides is not None:
            path = Path(folder) / 'values.yaml'
            path.write_text(yaml.safe_dump(overrides))
            args += ['-f', str(path)]
        return subprocess.run(args, cwd=ROOT, capture_output=True, text=True)


class SessionListFilters(unittest.TestCase):
    def test_default_and_explicit_false_are_identical_without_environment_variable(self):
        baseline = render()
        self.assertNotIn(FLAG, baseline.stdout)
        self.assertEqual(documents(baseline), documents(render({
            'sessionReadApi': {'sessionListFilters': {'enabled': False}},
        })))

    def test_true_changes_only_reader_env_with_identical_jobs_selectors_and_other_flags(self):
        for reader, indexer in [({}, {}), (
            {'search': {'partialSessions': 'skip-bounded'}},
            {'boundedRepair': {'enabled': True}, 'reconcile': {'intervalSeconds': 20}},
        )]:
            with self.subTest(reader=reader):
                baseline = documents(render({'sessionReadApi': reader, 'searchIndexer': indexer}))
                result = render({'sessionReadApi': {**reader, 'sessionListFilters': {'enabled': True}},
                                 'searchIndexer': indexer})
                enabled = documents(result)
                self.assertEqual(baseline.keys(), enabled.keys())
                self.assertEqual([key for key in baseline if baseline[key] != enabled[key]], [READER])
                self.assertEqual(without_flag(enabled[READER]), baseline[READER])
                self.assertEqual(result.stdout.count('name: ' + FLAG), 1)
                jobs = [key for key in baseline if key[0] == 'Job']
                self.assertTrue(jobs, 'the fixture must exercise bootstrap/migration identity')
                for key in jobs:
                    self.assertEqual(enabled[key], baseline[key])

    def test_standalone_leaf_has_the_same_opt_in_and_no_extra_object_changes(self):
        baseline = documents(leaf())
        self.assertNotIn(FLAG, str(baseline))
        enabled = documents(leaf({'sessionListFilters': {'enabled': True}}))
        reader = next(key for key in baseline if key[0] == 'Deployment')
        self.assertEqual(baseline.keys(), enabled.keys())
        self.assertEqual(without_flag(enabled[reader]), baseline[reader])
        for key in baseline.keys() - {reader}:
            self.assertEqual(baseline[key], enabled[key])
        self.assertEqual(baseline, documents(leaf({'sessionListFilters': {'enabled': False}})))

    def test_invalid_shapes_and_non_booleans_are_refused(self):
        for value in [True, 'true', [], {'enabled': 'true'}, {'enabled': 'false'},
                      {'enabled': 1}, {'enabled': 0}, {'enabled': None},
                      {'enabled': []}, {'enabled': {}}, {'enabled': True, 'enable': True}]:
            with self.subTest(value=value):
                result = render({'sessionReadApi': {'sessionListFilters': value}})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('sessionListFilters', result.stderr)
        for value in [{'enabled': 'true'}, {'enabled': 1}, {'enabled': None}]:
            with self.subTest(leaf=value):
                result = leaf({'sessionListFilters': value})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('sessionListFilters', result.stderr)

    def test_managed_variable_cannot_bypass_the_option_through_extra_env(self):
        for enabled in (False, True):
            for setting in ({'value': 'true'}, {'valueFrom': {'configMapKeyRef': {'name': 'config', 'key': 'flag'}}}):
                with self.subTest(enabled=enabled, setting=setting):
                    result = render({'sessionReadApi': {
                        'sessionListFilters': {'enabled': enabled},
                        'extraEnv': [{'name': FLAG, **setting}],
                    }})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('extraEnv duplicates a managed or repeated variable: ' + FLAG, result.stderr)


if __name__ == '__main__':
    unittest.main()
