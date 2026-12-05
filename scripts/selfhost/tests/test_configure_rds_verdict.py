#!/usr/bin/env python3
"""configure-rds.sh's final verdict (the PYTABLE block, run as the script runs it).

- A failed helm test (exit 1) fails the run even when the status table says HEALTHY
  and the diagnostic is clean: the reader's search preflight Pod can fail alone.
- Any FAIL line from the search preflight test Pods fails the run and prints its fix.
- Known-benign UNKNOWNs (no sessions ingested yet; an installer that cannot call
  iam:SimulatePrincipalPolicy) never fail an otherwise healthy run.
"""
from pathlib import Path
import json
import os
import re
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'configure-rds.sh'
TABLE = re.search(r"<<'PYTABLE'.*?\n(.*?)\nPYTABLE\n", SCRIPT.read_text(), re.S).group(1)

CLEAN = [{'check': 'jobs.migrate', 'status': 'PASS', 'detail': 'completed'},
         {'check': 'deployments.ar-search-indexer', 'status': 'PASS', 'detail': 'ready'},
         {'check': 'search.opensearch', 'status': 'PASS', 'detail': 'A signed request was accepted.'}]
READER_FAIL = ('FAIL reader search: OpenSearch vpc-x refused the read API\'s search (403 from fine-grained access control): '
               'its role is not mapped. | fix: As the OpenSearch admin, run scripts/selfhost/opensearch-roles.sh (infra repo; docs/self-hosted-eks.md#opensearch-roles: it adds both roles and both ARN forms, keeps every existing mapping entry, then verifies), or run: '
               'PUT _plugins/_security/api/roles/relayhistory_reader {"index_permissions":[...]}')


def verdict(checks, status='HEALTHY', helm_rc='0', preflight=(), diag_rc='0'):
    with tempfile.TemporaryDirectory() as d:
        diag, pre = Path(d) / 'diagnostic.json', Path(d) / 'preflight.txt'
        diag.write_text(json.dumps({'checks': checks}))
        pre.write_text(''.join(l + '\n' for l in preflight))
        env = dict(os.environ, STATUS_VERDICT=status, HELM_TEST_RC=helm_rc, PREFLIGHT_LINES=str(pre),
                   DIAG_RC=diag_rc, PENDING_RESTARTS='')
        out = subprocess.run(['python3', '-', str(diag)], input=TABLE, capture_output=True, text=True, env=env)
        return out.returncode, out.stdout


class Verdict(unittest.TestCase):
    def test_clean_run_is_healthy(self):
        rc, out = verdict(CLEAN, preflight=['RESULT indexer: PASS', 'RESULT reader: PASS'])
        self.assertEqual(rc, 0, out)
        self.assertIn('HEALTHY: every area passed.', out)

    def test_failed_reader_preflight_fails_a_healthy_looking_run(self):
        # Codex's reproduction: helm test exit 1, HEALTHY status table, a FAILed
        # reader search, a clean indexer-only diagnostic.
        rc, out = verdict(CLEAN, status='HEALTHY', helm_rc='1',
                          preflight=['RESULT indexer: PASS', READER_FAIL, 'RESULT reader: FAIL (search)'])
        self.assertEqual(rc, 1, out)
        self.assertIn('UNHEALTHY', out)
        self.assertNotIn('HEALTHY: every area passed', out)
        self.assertRegex(out, r'helm test +FAIL +HEALTHY table, but helm test exited 1')
        self.assertRegex(out, r'search preflight +FAIL +reader search: OpenSearch vpc-x refused')
        self.assertIn('search preflight: ' + READER_FAIL, out)  # the full fix line

    def test_helm_test_exit_alone_fails(self):
        rc, out = verdict(CLEAN, status='HEALTHY', helm_rc='1')
        self.assertEqual(rc, 1, out)
        self.assertRegex(out, r'helm test +FAIL')

    def test_preflight_fail_line_alone_fails(self):
        rc, out = verdict(CLEAN, status='HEALTHY', helm_rc='0', preflight=[READER_FAIL])
        self.assertEqual(rc, 1, out)
        self.assertRegex(out, r'search preflight +FAIL')

    def test_preflight_warning_does_not_fail(self):
        rc, out = verdict(CLEAN, preflight=['WARN indexer index: relayhistory-transcript-events does not exist yet ... | fix: helm test ar',
                                            'RESULT indexer: PASS'])
        self.assertEqual(rc, 0, out)
        self.assertRegex(out, r'search preflight +PASS +1 warning\(s\)')

    def test_known_benign_unknowns_do_not_fail(self):
        benign = CLEAN + [
            {'check': 'ingest.pointers', 'status': 'UNKNOWN', 'detail': 'No sessions ingested yet.'},
            {'check': 'podidentity.agent-relay-search-indexer.os-w', 'status': 'UNKNOWN',
             'detail': 'OpenSearch write: not simulated (aws-access-denied).', 'resource': 'agent-relay-search-indexer'}]
        rc, out = verdict(benign, diag_rc='2', preflight=['RESULT indexer: PASS'])
        self.assertEqual(rc, 0, out)
        self.assertIn('HEALTHY: every area passed.', out)

    def test_unreadable_association_role_is_not_benign(self):
        rc, out = verdict(CLEAN + [{'check': 'podidentity.agent-relay-search-indexer.os-w', 'status': 'UNKNOWN',
                                    'detail': 'OpenSearch write: not simulated (role not readable: timeout).'}], diag_rc='2')
        self.assertEqual(rc, 1, out)
        self.assertIn('INCOMPLETE', out)

    def test_warn_only_findings_are_reported_not_blocking(self):
        # searchPreflight.warnOnly: the Pod exits 0 and its RESULT line says so.
        rc, out = verdict(CLEAN, helm_rc='0', preflight=[READER_FAIL, 'RESULT reader: FAIL (search) (warnOnly: not blocking)'])
        self.assertEqual(rc, 0, out)
        self.assertRegex(out, r'search preflight +PASS +1 warning\(s\): reader search')
        # A blocking role next to a warn-only one still fails.
        indexer_fail = 'FAIL indexer health: OpenSearch vpc-x refused the search indexer\'s cluster health (403 ...). | fix: PUT ...'
        rc, out = verdict(CLEAN, helm_rc='1', preflight=[READER_FAIL, 'RESULT reader: FAIL (search) (warnOnly: not blocking)',
                                                         indexer_fail, 'RESULT indexer: FAIL (health)'])
        self.assertEqual(rc, 1, out)
        self.assertRegex(out, r'search preflight +FAIL +indexer health')

    def test_rehearsal_report_is_healthy(self):
        # The diagnostic report of a healthy install from an onsite rehearsal
        # (scrubbed): 135 PASS, and only the two known-benign UNKNOWN kinds: six
        # IAM simulations an installer login may not run, and no sessions yet.
        # The diagnostic exits 2 for those; the run must still end HEALTHY, 0.
        report = json.loads((Path(__file__).parent / 'fixtures' / 'configure-rds' / 'healthy-report-no-iam-simulation.json').read_text())
        unknown = [c for c in report['checks'] if c['status'] != 'PASS']
        self.assertEqual(len(unknown), 7)
        rc, out = verdict(report['checks'], status='HEALTHY', helm_rc='0', diag_rc='2',
                          preflight=['RESULT indexer: PASS', 'RESULT reader: PASS'])
        self.assertEqual(rc, 0, out)
        self.assertIn('HEALTHY: every area passed.', out)
        self.assertRegex(out, r'Pod Identity +PASS')
        self.assertRegex(out, r'\bS3 +PASS')
        # Said once, so nobody wonders why they passed.
        self.assertIn('noted: 6 Pod Identity IAM simulation(s) not run', out)
        self.assertIn('noted: no sessions ingested yet', out)

    def test_no_noted_line_without_benign_unknowns(self):
        rc, out = verdict(CLEAN, preflight=['RESULT indexer: PASS'])
        self.assertEqual(rc, 0, out)
        self.assertNotIn('noted:', out)

    def test_other_unknowns_still_count(self):
        rc, out = verdict(CLEAN + [{'check': 'ingest.s3-object', 'status': 'UNKNOWN', 'detail': 'timeout'}], diag_rc='2')
        self.assertEqual(rc, 1, out)
        self.assertIn('INCOMPLETE', out)


if __name__ == '__main__':
    unittest.main()
