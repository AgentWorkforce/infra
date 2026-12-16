#!/usr/bin/env python3
"""Offline infra#791 admission and private-listener regression; no cluster calls.

Path admission only: relaygate#59 owns GET-only and workspace/ACL enforcement.
"""
import os
from pathlib import Path
import subprocess
import unittest

import yaml

from test_gate_relayfacts_routes import EDGES, HOST, history_routes

ROOT = Path(__file__).resolve().parents[2]
PATH = '/v1/session-intel/work-groups'


def render(edge, scope):
    result = subprocess.run(['helm', 'template', 'ci', 'charts/agent-relay', '-n', 'ci', '--no-hooks',
        '-f', 'charts/agent-relay/values-gcp-proof.yaml',
        '-f', f'charts/agent-relay/ci/gate-sessions-{edge}-values.yaml',
        '--set', f'global.relaygate.gateOnly.scope={scope}',
        '--set', 'relaygate.proxy.relaycastUrl=http://relaycast:8787',
        '--set', 'relaygate.secrets.relaycastWorkspaceKey.name=render-only',
        '--set', 'relaygate.secrets.relaygateSecret.name=render-only'], cwd=ROOT, text=True, capture_output=True)
    if result.returncode:
        raise AssertionError(result.stderr)
    return [d for d in yaml.safe_load_all(result.stdout) if d]


class GateWorkGroupsRoutes(unittest.TestCase):
    def test_both_scopes_every_edge_exact_gate_route_and_private_listener(self):
        for edge in EDGES:
            for scope in ('sessions', 'all'):
                with self.subTest(edge=edge, scope=scope):
                    docs = render(edge, scope)
                    paths = [p for d in docs if d['kind'] == 'Ingress'
                             for r in d['spec'].get('rules', []) if r.get('host') == HOST
                             for p in r['http']['paths']]
                    groups = [p for p in paths if p['path'] == PATH]
                    self.assertEqual(len(groups), 1)
                    self.assertEqual(groups[0]['pathType'], 'Exact')
                    sessions = next(p for p in paths if p['path'] == '/v1/sessions')
                    self.assertEqual(groups[0]['backend'], sessions['backend'])
                    self.assertNotEqual(groups[0]['backend']['service']['port'], {'number': 8081})
                    # No broader session-intel/unknown/admin/internal route to a reader or gate.
                    forwarded = [p for p in paths if 'deny' not in p['backend']['service']['name']]
                    for private in ('/v1/session-intel', '/v1/session-intel/other', PATH + '/child',
                                    PATH + 'X', '/unknown', '/admin', '/internal'):
                        for p in forwarded:
                            self.assertFalse(p['path'] == private or
                                (p['pathType'] == 'Prefix' and private.startswith(p['path'].rstrip('/') + '/')), (private, p))
                    # All public edges stay off the private Sessions service/port.
                    for d in docs:
                        if d['kind'] == 'Ingress':
                            for r in d['spec'].get('rules', []):
                                for p in r['http']['paths']:
                                    svc = p['backend']['service']
                                    self.assertFalse(svc['name'].endswith('-sessions'), svc)
                                    self.assertNotEqual(svc['port'], {'number': 8081})
                    services = [d for d in docs if d['kind'] == 'Service' and d['metadata']['name'].endswith('-relaygate-sessions')]
                    self.assertEqual(len(services), 1)
                    self.assertEqual(services[0]['spec']['type'], 'ClusterIP')
                    self.assertEqual(services[0]['spec']['ports'], [{'name': 'sessions', 'port': 8081, 'targetPort': 'sessions'}])
                    policy = next(d for d in docs if d['kind'] == 'NetworkPolicy' and d['metadata']['name'] == 'ci-relaygate')
                    private = next(r for r in policy['spec']['ingress'] if r['ports'][0]['port'] == 'sessions')
                    self.assertTrue(private['from'])
                    for source in private['from']:
                        self.assertEqual(source['podSelector']['matchLabels']['app.kubernetes.io/name'], 'relay-control')
                    for name in ('agent-relay-read-api', 'agent-relay-ingest-edge'):
                        policy = next(d for d in docs if d['kind'] == 'NetworkPolicy' and d['metadata']['name'] == name)
                        sources = [s for r in policy['spec']['ingress'] for s in r['from']]
                        self.assertTrue(sources)
                        for source in sources:
                            self.assertEqual(source['podSelector']['matchLabels']['app.kubernetes.io/name'], 'relaygate')

    def test_gate_off_keeps_existing_edge_denial(self):
        for edge in EDGES:
            with self.subTest(edge=edge):
                routes = history_routes(edge, '--set', 'global.relaygate.gateOnly.enabled=false', '--set', 'components.relaygate=false')
                self.assertFalse(any(r[0] == PATH or r[0] == '/v1' for r in routes))

    def test_standalone_alb_read_only_and_ingest_keep_existing_denial(self):
        clean = {k: v for k, v in os.environ.items() if not k.startswith('EKS_ALB_')}
        for read_only in (False, True):
            env = {**clean, 'EKS_ALB_DOMAIN': 'relay.example.com', 'EKS_ALB_CERT_ARN': 'render-only',
                   'EKS_ALB_HISTORY_READ_ONLY': str(read_only).lower()}
            out = subprocess.check_output(['bash', 'scripts/selfhost/eks-alb-ingress.sh'], cwd=ROOT, env=env, text=True)
            paths = [p for d in yaml.safe_load_all(out) if d and d['kind'] == 'Ingress'
                     for r in d['spec']['rules'] if r['host'] == 'history.relay.example.com'
                     for p in r['http']['paths']]
            self.assertFalse(any(p['path'] in (PATH, '/v1') for p in paths))
            self.assertTrue(any(p['path'] == '/*' and p['backend']['service']['name'] == 'edge-deny' for p in paths), paths)


if __name__ == '__main__':
    unittest.main()
