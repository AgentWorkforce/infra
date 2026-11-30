#!/usr/bin/env python3
"""Seconds cadence is runtime-only and never changes bootstrap identity."""
import copy
import subprocess
import tempfile
import unittest
from pathlib import Path
import yaml

ROOT = Path(__file__).resolve().parents[2]
BASE = ['helm', 'template', 'proof', 'charts/sessions-pipeline', '-n', 'agent-relay', '--no-hooks', '-f', 'charts/sessions-pipeline/ci/search-indexer-values.yaml']
ENV = 'CONSUMER_RECONCILE_EVERY_SECONDS'

def render(reconcile=None, output_facts=False):
    with tempfile.TemporaryDirectory() as folder:
        args = list(BASE)
        if reconcile is not None or output_facts:
            overrides = {}
            if reconcile is not None:
                overrides['reconcile'] = reconcile
            if output_facts:
                overrides['outputFacts'] = {'enabled': True, 'bootstrap': {'enabled': True}}
            path = Path(folder) / 'values.yaml'
            path.write_text(yaml.safe_dump({'searchIndexer': overrides}))
            args += ['-f', str(path)]
        return subprocess.run(args, cwd=ROOT, text=True, capture_output=True)

def docs(result):
    if result.returncode:
        raise AssertionError(result.stderr)
    return {(d['kind'], d['metadata']['name']): d for d in yaml.safe_load_all(result.stdout) if d}

class SearchCadence(unittest.TestCase):
    def test_default_and_explicit_null_preserve_image_default(self):
        baseline = render()
        self.assertEqual(baseline.returncode, 0, baseline.stderr)
        self.assertNotIn(ENV, baseline.stdout)
        self.assertEqual(docs(baseline), docs(render({'intervalSeconds': None})))

    def test_only_runtime_env_changes_and_jobs_are_identical(self):
        baseline = docs(render())
        for seconds in (10, 20, 1799):
            with self.subTest(seconds=seconds):
                changed = docs(render({'intervalSeconds': seconds}))
                self.assertEqual(baseline.keys(), changed.keys())
                differences = [key for key in baseline if baseline[key] != changed[key]]
                self.assertEqual(differences, [('Deployment', 'proof-search-indexer')])
                deployment = copy.deepcopy(changed[differences[0]])
                env = deployment['spec']['template']['spec']['containers'][0]['env']
                cadence = [entry for entry in env if entry['name'] == ENV]
                self.assertEqual(cadence, [{'name': ENV, 'value': str(seconds)}])
                env.remove(cadence[0])
                self.assertEqual(deployment, baseline[differences[0]])
                for key in baseline:
                    if key[0] == 'Job':
                        self.assertEqual(changed[key], baseline[key])
                        self.assertNotIn(ENV, yaml.safe_dump(changed[key]))

    def test_enabled_output_facts_bootstrap_keeps_full_name_and_spec(self):
        baseline = docs(render(output_facts=True))
        changed = docs(render({'intervalSeconds': 10}, output_facts=True))
        facts_jobs = [key for key in baseline if key[0] == 'Job'
                      and '-output-facts-' in key[1]]
        self.assertEqual(len(facts_jobs), 1, 'fixture must render the output-facts Job')
        self.assertEqual(baseline.keys(), changed.keys())
        key = facts_jobs[0]
        self.assertIn(key, changed, 'cadence must not change the complete Job name')
        self.assertEqual(baseline[key]['metadata']['name'], changed[key]['metadata']['name'])
        self.assertEqual(baseline[key]['spec'], changed[key]['spec'])
        self.assertEqual(baseline[key], changed[key])
        self.assertNotIn(ENV, yaml.safe_dump(changed[key]))

    def test_invalid_map_or_interval_refuses_render(self):
        for value in (True, [], 'fast', {'intervalSeconds': False}, {'intervalSeconds': '5'},
                      {'intervalSeconds': 0}, {'intervalSeconds': 9}, {'intervalSeconds': -1}, {'intervalSeconds': 1.5},
                      {'intervalSeconds': 1800}, {'intervalSeconds': 1000000000000}):
            with self.subTest(value=value):
                result = render(value)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('searchIndexer.reconcile', result.stderr)

if __name__ == '__main__':
    unittest.main()
