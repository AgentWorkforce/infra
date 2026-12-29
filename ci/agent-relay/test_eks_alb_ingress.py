#!/usr/bin/env python3
"""The chart's eksIngress renders the Ingress scripts/selfhost/eks-alb-ingress.sh prints.

Every case runs the real script and a real `helm template` with the same
options and compares the parsed objects: annotations and spec deep-equal
(rule and path order included), name and namespace equal. Helm's own labels
are the only allowed difference. Refusals fail in both. Needs the chart's
dependencies built (ci/agent-relay/render.sh does it first in CI).
"""
import json
import os
from pathlib import Path
import subprocess
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
CHART = 'charts/agent-relay'
NAMESPACE = 'relay-eks'
BASE_ENV = {'EKS_ALB_DOMAIN': 'relay.example.com',
            'EKS_ALB_CERT_ARN': 'arn:aws:acm:us-east-1:111111111111:certificate/00000000-0000-0000-0000-000000000000'}

DEFAULT_CONTROL_PATHS = [
    '/cloud/api',
    '/login',
    '/relay-node',
    '/mcp',
    '/cloud/mcp',
    '/.well-known/oauth-protected-resource',
    '/.well-known/oauth-authorization-server',
    '/.well-known/openid-configuration',
    '/cloud/.well-known',
    '/cloud/oauth', '/cloud/shared', '/connect', '/cloud/connect',
]

# Script variable -> eksIngress option path.
OPTIONS = {
    'EKS_ALB_INGRESS_NAME': 'name',
    'EKS_INGRESS_CLASS': 'className',
    'EKS_ALB_SCHEME': 'scheme',
    'EKS_ALB_INBOUND_CIDRS': 'inboundCidrs',
    'EKS_ALB_DOMAIN': 'domain',
    'EKS_ALB_CERT_ARN': 'certificateArn',
    'EKS_ALB_HISTORY': 'history.enabled',
    'EKS_ALB_HISTORY_READ_ONLY': 'history.readOnly',
    'EKS_ALB_INGEST': 'ingest.enabled',
    'EKS_ALB_INGEST_SERVICE': 'ingest.serviceName',
    'EKS_ALB_INGEST_PORT': 'ingest.servicePort',
    'EKS_ALB_READ_API_SERVICE': 'readApi.serviceName',
    'EKS_ALB_READ_API_PORT': 'readApi.servicePort',
    'EKS_ALB_RELAYFILE_CONTROL': 'flows.enabled',
    'EKS_ALB_RELAYFILE_CONTROL_SERVICE': 'flows.serviceName',
    'EKS_ALB_RELAYFILE_CONTROL_PORT': 'flows.servicePort',
    'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'flows.webhooks',
    'EKS_ALB_CHIEF_SERVICE': 'chief.serviceName',
    'EKS_ALB_CHIEF_PORT': 'chief.servicePort',
    'EKS_ALB_CONTROL_SERVICE': 'control.serviceName',
    'EKS_ALB_WEBAPP_SERVICE': 'webapp.serviceName',
}

CASES = {
    'defaults': {},
    'internal scheme': {'EKS_ALB_SCHEME': 'internal'},
    'internet-facing scheme set explicitly': {'EKS_ALB_SCHEME': 'internet-facing'},
    'internal scheme with inbound CIDRs': {'EKS_ALB_SCHEME': 'internal',
                                           'EKS_ALB_INBOUND_CIDRS': '10.0.0.0/8,192.168.0.0/16,fd00::/8'},
    'inbound CIDR edge forms': {'EKS_ALB_INBOUND_CIDRS': '0.0.0.0/0,255.255.255.255/32,::/0,2001:db8::1/128,fe80::1:2:3:4/64'},
    'one inbound CIDR, history off': {'EKS_ALB_INBOUND_CIDRS': '203.0.113.0/24', 'EKS_ALB_HISTORY': 'false'},
    'history off': {'EKS_ALB_HISTORY': 'false'},
    'history read-only': {'EKS_ALB_HISTORY_READ_ONLY': 'true'},
    'read-only, ingest explicitly off, own read API': {
        'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_INGEST': 'false',
        'EKS_ALB_READ_API_SERVICE': 'other-read-api', 'EKS_ALB_READ_API_PORT': '8080'},
    'ingest off (history off)': {'EKS_ALB_HISTORY': 'false', 'EKS_ALB_INGEST': 'false'},
    'ingest explicitly on': {'EKS_ALB_INGEST': 'true'},
    'flows on': {'EKS_ALB_RELAYFILE_CONTROL': 'true'},
    'webhooks without flows': {'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github'},
    'flows, every webhook, chief, own Service': {
        'EKS_ALB_RELAYFILE_CONTROL': 'true', 'EKS_ALB_RELAYFILE_CONTROL_SERVICE': 'flows-api',
        'EKS_ALB_RELAYFILE_CONTROL_PORT': '9100', 'EKS_ALB_CHIEF_SERVICE': 'relaychief-control',
        'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github,slack,linear,nango,hookdeck'},
    'chief on': {'EKS_ALB_CHIEF_SERVICE': 'relaychief-control'},
    'flows + chief + read-only': {'EKS_ALB_RELAYFILE_CONTROL': 'true',
                                  'EKS_ALB_CHIEF_SERVICE': 'relaychief-control',
                                  'EKS_ALB_HISTORY_READ_ONLY': 'true'},
    'overridden names, ports, ingress name and class': {
        'EKS_ALB_INGRESS_NAME': 'relay-edge', 'EKS_INGRESS_CLASS': 'alb-internal',
        'EKS_ALB_DOMAIN': 'edge.example.com',
        'EKS_ALB_INGEST_SERVICE': 'ingest', 'EKS_ALB_INGEST_PORT': '8081',
        'EKS_ALB_READ_API_SERVICE': 'reader', 'EKS_ALB_READ_API_PORT': '8082',
        'EKS_ALB_RELAYFILE_CONTROL': 'true', 'EKS_ALB_RELAYFILE_CONTROL_SERVICE': 'flows-api',
        'EKS_ALB_RELAYFILE_CONTROL_PORT': '9100',
        'EKS_ALB_CHIEF_SERVICE': 'chief-api', 'EKS_ALB_CHIEF_PORT': '9200',
        'EKS_ALB_CONTROL_SERVICE': 'relay-cloud-api', 'EKS_ALB_WEBAPP_SERVICE': 'relay-dashboard'},
}

# (script env, chart-only extra values, message fragment in the chart error).
REFUSALS = {
    'scheme not allowed': ({'EKS_ALB_SCHEME': 'public'}, {}, 'eksIngress.scheme must be internet-facing or internal'),
    'scheme in capitals': ({'EKS_ALB_SCHEME': 'Internal'}, {}, 'eksIngress.scheme must be internet-facing or internal'),
    'inbound CIDRs with a space': ({'EKS_ALB_INBOUND_CIDRS': '10.0.0.0/8, 192.168.0.0/16'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'inbound CIDR without a mask': ({'EKS_ALB_INBOUND_CIDRS': '10.0.0.1'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'inbound IPv4 octet over 255': ({'EKS_ALB_INBOUND_CIDRS': '999.999.999.999/24'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'inbound IPv4 prefix over 32': ({'EKS_ALB_INBOUND_CIDRS': '10.0.0.0/33'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'inbound IPv6 malformed': ({'EKS_ALB_INBOUND_CIDRS': '::::/64'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'inbound IPv6 prefix over 128': ({'EKS_ALB_INBOUND_CIDRS': 'fd00::/129'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'inbound CIDRs trailing comma': ({'EKS_ALB_INBOUND_CIDRS': '10.0.0.0/8,'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'inbound CIDRs quoted': ({'EKS_ALB_INBOUND_CIDRS': '"10.0.0.0/8"'}, {}, 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
    'domain missing': ({'EKS_ALB_DOMAIN': ''}, {}, 'eksIngress.domain'),
    'certificate missing': ({'EKS_ALB_CERT_ARN': ''}, {}, 'eksIngress.certificateArn'),
    'read-only with ingest on': ({'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_INGEST': 'true'}, {}, 'history.readOnly=true needs'),
    'read-only with history off': ({'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_HISTORY': 'false'}, {}, 'history.readOnly=true needs'),
    'ingest off without read-only': ({'EKS_ALB_INGEST': 'false'}, {}, 'needs eksIngress.history.readOnly=true'),
    'ingest on with history off': ({'EKS_ALB_HISTORY': 'false', 'EKS_ALB_INGEST': 'true'}, {}, 'needs the history host'),
    'control Service not a label': ({'EKS_ALB_CONTROL_SERVICE': 'Relay_Control'}, {}, 'must be DNS labels'),
    'webapp Service not a label': ({'EKS_ALB_WEBAPP_SERVICE': 'a' * 64}, {}, 'must be DNS labels'),
    'ingest Service not a label': ({'EKS_ALB_INGEST_SERVICE': 'ingest.edge'}, {}, 'must be DNS labels'),
    'ingest port 0': ({'EKS_ALB_INGEST_PORT': '0'}, {}, 'must be 1-65535'),
    'read API port 65536': ({'EKS_ALB_READ_API_PORT': '65536'}, {}, 'must be 1-65535'),
    'read-only read API Service not a label': ({'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_READ_API_SERVICE': '-reader'}, {}, 'readApi.serviceName must be a DNS label'),
    'flows Service not a label': ({'EKS_ALB_RELAYFILE_CONTROL': 'true', 'EKS_ALB_RELAYFILE_CONTROL_SERVICE': 'Flows'}, {}, 'flows.serviceName must be a DNS label'),
    'flows port 70000': ({'EKS_ALB_RELAYFILE_CONTROL': 'true', 'EKS_ALB_RELAYFILE_CONTROL_PORT': '70000'}, {}, 'flows.servicePort must be 1-65535'),
    'webhook provider unknown': ({'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github,notion'}, {}, 'eksIngress.flows.webhooks must be a list of'),
    'webhook provider with a space': ({'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github, slack'}, {}, 'eksIngress.flows.webhooks must be a list of'),
    'webhook providers trailing comma': ({'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github,'}, {}, 'eksIngress.flows.webhooks must be a list of'),
    'webhook provider repeated': ({'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'slack,slack'}, {}, 'eksIngress.flows.webhooks must not repeat'),
    'webhooks, Service not a label': ({'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github', 'EKS_ALB_RELAYFILE_CONTROL_SERVICE': 'Flows'}, {}, 'flows.serviceName must be a DNS label'),
    'chief Service not a label': ({'EKS_ALB_CHIEF_SERVICE': 'chief_control'}, {}, 'chief.serviceName must be a DNS label'),
    'chief port 0': ({'EKS_ALB_CHIEF_SERVICE': 'relaychief-control', 'EKS_ALB_CHIEF_PORT': '0'}, {}, 'chief.servicePort must be 1-65535'),
}


def script(env, namespace=NAMESPACE):
    full = {k: v for k, v in os.environ.items() if not k.startswith(('EKS_ALB_', 'EKS_INGRESS_'))}
    full.update(BASE_ENV)
    full.update(env)
    return subprocess.run(['bash', 'scripts/selfhost/eks-alb-ingress.sh', namespace], cwd=ROOT,
                          env=full, capture_output=True, text=True)


def chart_values(env):
    values = {'enabled': True}
    for key, value in {**BASE_ENV, **env}.items():
        node = values
        *parents, leaf = OPTIONS[key].split('.')
        for part in parents:
            node = node.setdefault(part, {})
        if value in ('true', 'false'):
            value = value == 'true'
        elif leaf == 'servicePort' and value.isdigit():
            value = int(value)
        elif leaf == 'webhooks':
            value = value.split(',')
        node[leaf] = value
    return values


def helm(values, namespace=NAMESPACE, extra=()):
    command = ['helm', 'template', 'proof', CHART, '-n', namespace, '--no-hooks',
               '-f', f'{CHART}/values-eks.yaml', '-f', f'{CHART}/values-eks-rds-native.yaml',
               '--set-json', 'eksIngress=' + json.dumps(values),
               '--show-only', 'templates/eks-alb-ingress.yaml', *extra]
    return subprocess.run(command, cwd=ROOT, capture_output=True, text=True)


def ingress(stdout):
    docs = [d for d in yaml.safe_load_all(stdout) if d]
    assert len(docs) == 1 and docs[0]['kind'] == 'Ingress', docs
    return docs[0]


def comparable(doc):
    meta = doc['metadata']
    return {'apiVersion': doc['apiVersion'], 'kind': doc['kind'], 'name': meta['name'],
            'namespace': meta['namespace'], 'annotations': meta.get('annotations', {}), 'spec': doc['spec']}


def paths(doc, host):
    rule = next(r for r in doc['spec']['rules'] if r['host'] == host)
    return [(p['path'], p['pathType']) for p in rule['http']['paths']]


class EksAlbIngress(unittest.TestCase):
    def assert_same(self, env, chart_extra=None):
        want = script(env)
        self.assertEqual(want.returncode, 0, want.stderr)
        values = chart_values(env)
        values.update(chart_extra or {})
        got = helm(values)
        self.assertEqual(got.returncode, 0, got.stderr)
        g, w = ingress(got.stdout), ingress(want.stdout)
        self.assertEqual(comparable(g), comparable(w))
        return g, w

    def test_matrix_equals_script(self):
        for name, env in CASES.items():
            with self.subTest(case=name):
                self.assert_same(env)

    def test_off_by_default(self):
        result = subprocess.run(['helm', 'template', 'proof', CHART, '-n', NAMESPACE, '--no-hooks',
                                 '-f', f'{CHART}/values-eks.yaml', '-f', f'{CHART}/values-eks-rds-native.yaml'],
                                cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        docs = [d for d in yaml.safe_load_all(result.stdout) if d]
        self.assertFalse([d for d in docs if d['kind'] == 'Ingress' and d['spec'].get('ingressClassName') == 'alb'])
        self.assertNotIn('templates/eks-alb-ingress.yaml', result.stdout)

    def test_enabled_must_be_a_boolean(self):
        # A string is truthy in a template: "false" would otherwise render the edge.
        for value in ('false', 'true', 'no'):
            with self.subTest(enabled=value):
                result = helm(chart_values({}), extra=['--set-string', f'eksIngress.enabled={value}'])
                self.assertNotEqual(result.returncode, 0, f'chart accepted enabled={value!r}')
                self.assertIn('eksIngress.enabled must be true or false', result.stderr)
                self.assertNotIn('kind: Ingress', result.stdout)

    def test_scheme_defaults_to_internet_facing(self):
        for values in (chart_values({}), {**chart_values({}), 'scheme': None, 'inboundCidrs': None}):
            with self.subTest(values=values):
                result = helm(values)
                self.assertEqual(result.returncode, 0, result.stderr)
                annotations = ingress(result.stdout)['metadata']['annotations']
                self.assertEqual(annotations['alb.ingress.kubernetes.io/scheme'], 'internet-facing')
                self.assertNotIn('alb.ingress.kubernetes.io/inbound-cidrs', annotations)
        annotations = ingress(script({}).stdout)['metadata']['annotations']
        self.assertEqual(annotations['alb.ingress.kubernetes.io/scheme'], 'internet-facing')
        self.assertNotIn('alb.ingress.kubernetes.io/inbound-cidrs', annotations)

    def test_internal_scheme_and_cidrs_render(self):
        env = {'EKS_ALB_SCHEME': 'internal', 'EKS_ALB_INBOUND_CIDRS': '10.0.0.0/8,fd00::/8'}
        got, want = self.assert_same(env)
        for doc in (got, want):
            annotations = doc['metadata']['annotations']
            self.assertEqual(annotations['alb.ingress.kubernetes.io/scheme'], 'internal')
            self.assertEqual(annotations['alb.ingress.kubernetes.io/inbound-cidrs'], '10.0.0.0/8,fd00::/8')

    def test_scheme_applies_to_extra_edges(self):
        values = {**chart_values({'EKS_ALB_SCHEME': 'internal'}), 'extraEdges': [{
            'name': 'agent-relay-public', 'certificateArn': EXTRA_CERT,
            'hosts': {'dashboard': 'public.example.com', 'api': 'api.public.example.com',
                      'cast': 'cast.public.example.com', 'history': 'history.public.example.com'}}]}
        result = helm(values)
        self.assertEqual(result.returncode, 0, result.stderr)
        for doc in [d for d in yaml.safe_load_all(result.stdout) if d]:
            self.assertEqual(doc['metadata']['annotations']['alb.ingress.kubernetes.io/scheme'], 'internal')

    def test_webhooks_add_only_exact_api_host_routes(self):
        base = ingress(script({}).stdout)
        got, _ = self.assert_same({'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github,slack'})
        rule = next(r for r in got['spec']['rules'] if r['host'] == 'api.relay.example.com')
        added = [p for p in rule['http']['paths'] if 'webhooks' in p['path']]
        self.assertEqual(added, [{'path': f'{base_path}/webhooks/{p}', 'pathType': 'Exact',
                                  'backend': {'service': {'name': 'relayfile-control', 'port': {'number': 3100}}}}
                                 for base_path in ('/cloud/api/v1', '/api/v1') for p in ('github', 'slack')])
        rule['http']['paths'] = [p for p in rule['http']['paths'] if p not in added]
        self.assertEqual(comparable(got), comparable(base))

    def test_webhooks_null_is_off_and_must_be_a_list(self):
        want = comparable(ingress(script({}).stdout))
        self.assertEqual(comparable(ingress(helm({**chart_values({}), 'flows': {'webhooks': None}}).stdout)), want)
        result = helm({**chart_values({}), 'flows': {'webhooks': 'github'}})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('eksIngress.flows.webhooks must be a list of', result.stderr)

    def test_webhooks_apply_to_extra_edges(self):
        values = {**chart_values({'EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS': 'github'}), 'extraEdges': [{
            'name': 'agent-relay-public', 'certificateArn': EXTRA_CERT,
            'hosts': {'dashboard': 'public.example.com', 'api': 'api.public.example.com',
                      'cast': 'cast.public.example.com', 'history': 'history.public.example.com'}}]}
        result = helm(values)
        self.assertEqual(result.returncode, 0, result.stderr)
        extra = next(d for d in yaml.safe_load_all(result.stdout) if d and d['metadata']['name'] == 'agent-relay-public')
        self.assertIn(('/api/v1/webhooks/github', 'Exact'), paths(extra, 'api.public.example.com'))

    def test_chart_only_labels_differ(self):
        got = ingress(helm(chart_values({})).stdout)
        self.assertEqual(got['metadata']['labels'],
                         {'app.kubernetes.io/name': 'agent-relay', 'app.kubernetes.io/instance': 'proof'})

    def test_namespace_is_the_release_namespace(self):
        want = ingress(script({}, namespace='other-ns').stdout)
        got = ingress(helm(chart_values({}), namespace='other-ns').stdout)
        self.assertEqual(got['metadata']['namespace'], 'other-ns')
        self.assertEqual(comparable(got), comparable(want))

    def test_backends_need_no_component_of_this_release(self):
        # Flows, Chief and a foreign read API on a release that installs none of
        # them (and with the sessions pipeline's own Services absent).
        env = CASES['flows + chief + read-only']
        values = chart_values(env)
        result = helm(values, extra=['--set', 'components.sessionsPipeline=false'])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(comparable(ingress(result.stdout)), comparable(ingress(script(env).stdout)))

    def test_control_paths_default_is_the_script_list(self):
        for env in ({}, {'EKS_ALB_CHIEF_SERVICE': 'relaychief-control'}):
            with self.subTest(env=env):
                self.assert_same(env, {'controlPaths': DEFAULT_CONTROL_PATHS})

    def test_control_paths_missing_or_null_use_defaults(self):
        for env in ({}, {'EKS_ALB_CHIEF_SERVICE': 'relaychief-control'}):
            with self.subTest(env=env):
                self.assert_same(env)
                # Helm removes the null key during coalescing, just as older
                # saved defaults lack it when upgrading with --reuse-values.
                self.assert_same(env, {'controlPaths': None})
                result = helm(chart_values(env), extra=['--set', 'eksIngress.controlPaths=null'])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(comparable(ingress(result.stdout)), comparable(ingress(script(env).stdout)))

    def test_control_paths_can_be_empty(self):
        for env in ({}, {'EKS_ALB_CHIEF_SERVICE': 'relaychief-control'}):
            with self.subTest(env=env):
                want = ingress(script(env).stdout)
                result = helm({**chart_values(env), 'controlPaths': []})
                self.assertEqual(result.returncode, 0, result.stderr)
                removed = {path for p in DEFAULT_CONTROL_PATHS for path in (p, p + '/*')}
                for rule in want['spec']['rules']:
                    if rule['host'] == 'relay.example.com':
                        rule['http']['paths'] = [p for p in rule['http']['paths'] if p['path'] not in removed]
                self.assertEqual(comparable(ingress(result.stdout)), comparable(want))

    def test_control_paths_drop_only_the_relay_node_rules(self):
        for env in ({}, {'EKS_ALB_CHIEF_SERVICE': 'relaychief-control'}, {'EKS_ALB_RELAYFILE_CONTROL': 'true'}):
            with self.subTest(env=env):
                want = ingress(script(env).stdout)
                result = helm({**chart_values(env), 'controlPaths': [p for p in DEFAULT_CONTROL_PATHS if p != '/relay-node']})
                self.assertEqual(result.returncode, 0, result.stderr)
                got = ingress(result.stdout)
                for rule in want['spec']['rules']:
                    if rule['host'] == 'relay.example.com':
                        rule['http']['paths'] = [p for p in rule['http']['paths']
                                                 if not p['path'].startswith('/relay-node')]
                self.assertEqual(comparable(got), comparable(want))
                self.assertFalse([p for p in paths(got, 'relay.example.com') if 'relay-node' in p[0]])

    def test_control_paths_can_pin_legacy_lists(self):
        for pinned in (DEFAULT_CONTROL_PATHS[:3], DEFAULT_CONTROL_PATHS[:2]):
            for env in ({}, {'EKS_ALB_CHIEF_SERVICE': 'relaychief-control'}, {'EKS_ALB_RELAYFILE_CONTROL': 'true'}):
                with self.subTest(pinned=pinned, env=env):
                    want = ingress(script(env).stdout)
                    result = helm({**chart_values(env), 'controlPaths': pinned})
                    self.assertEqual(result.returncode, 0, result.stderr)
                    removed = {path for p in DEFAULT_CONTROL_PATHS if p not in pinned for path in (p, p + '/*')}
                    for rule in want['spec']['rules']:
                        if rule['host'] == 'relay.example.com':
                            rule['http']['paths'] = [p for p in rule['http']['paths'] if p['path'] not in removed]
                    self.assertEqual(comparable(ingress(result.stdout)), comparable(want))

    def test_control_paths_extend_in_order(self):
        result = helm({**chart_values({}), 'controlPaths': ['/cloud/api', '/login', '/relay-node', '/mcp', '/.well-known/openid-configuration']})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(paths(ingress(result.stdout), 'relay.example.com'),
                         [('/cloud/api', 'Prefix'), ('/login', 'Prefix'), ('/relay-node', 'Prefix'), ('/mcp', 'Prefix'),
                          ('/.well-known/openid-configuration', 'Prefix'), ('/', 'Prefix')])

    def test_refusals_match_the_script(self):
        for name, (env, extra, message) in REFUSALS.items():
            with self.subTest(case=name):
                self.assertNotEqual(script(env).returncode, 0, f'script accepted {name}')
                values = {**chart_values(env), **extra}
                result = helm(values)
                self.assertNotEqual(result.returncode, 0, f'chart accepted {name}')
                self.assertIn(message, result.stderr)

    def test_chart_only_refusals(self):
        bad = {
            'both edges': ({}, ['--set', 'gkeIngress.enabled=true'], 'exclusive'),
            'scheme false': ({'scheme': False}, [], 'eksIngress.scheme must be internet-facing or internal'),
            'scheme a number': ({'scheme': 1}, [], 'eksIngress.scheme must be internet-facing or internal'),
            'scheme empty': ({'scheme': ''}, [], 'eksIngress.scheme must be internet-facing or internal'),
            'inbound CIDRs false': ({'inboundCidrs': False}, [], 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
            'inbound CIDRs a list': ({'inboundCidrs': ['10.0.0.0/8']}, [], 'eksIngress.inboundCidrs must be comma-separated CIDRs'),
            'string boolean': ({'history': {'enabled': 'yes'}}, [], 'history.enabled must be true or false'),
            'string ingest': ({'ingest': {'enabled': 'true'}}, [], 'ingest.enabled must be true, false or null'),
            'control path /': ({'controlPaths': ['/']}, [], 'controlPaths entry'),
            'control path wildcard': ({'controlPaths': ['/cloud/*']}, [], 'controlPaths entry'),
            'control path trailing slash': ({'controlPaths': ['/login/']}, [], 'controlPaths entry'),
            'control path relative': ({'controlPaths': ['login']}, [], 'controlPaths entry'),
            'control path repeated': ({'controlPaths': ['/login', '/login']}, [], 'must not repeat'),
            'control paths not a list': ({'controlPaths': '/login'}, [], 'must be a list'),
            'domain with scheme': ({'domain': 'https://relay.example.com'}, [], 'lowercase DNS name'),
            'domain with an empty label': ({'domain': 'relay..example.com'}, [], 'lowercase DNS name'),
            'domain label starting with a hyphen': ({'domain': 'relay.-example.com'}, [], 'lowercase DNS name'),
            'domain label ending with a hyphen': ({'domain': 'relay-.example.com'}, [], 'lowercase DNS name'),
            'domain label over 63': ({'domain': 'a' * 64 + '.example.com'}, [], 'lowercase DNS name'),
            'domain over 245': ({'domain': '.'.join(['a' * 60] * 4) + '.com'}, [], 'lowercase DNS name'),
            'name with an empty label': ({'name': 'agent..relay'}, [], 'eksIngress.name must be a DNS subdomain name'),
            'class label starting with a hyphen': ({'className': 'alb.-x'}, [], 'eksIngress.className must be an IngressClass name'),
        }
        for name, (values, extra, message) in bad.items():
            with self.subTest(case=name):
                result = helm({**chart_values({}), **values}, extra=extra)
                self.assertNotEqual(result.returncode, 0, f'chart accepted {name}')
                self.assertIn(message, result.stderr)



EXTRA_CERT = 'arn:aws:acm:us-east-1:111111111111:certificate/11111111-1111-1111-1111-111111111111'


def ingresses(stdout):
    return [d for d in yaml.safe_load_all(stdout) if d]


def pattern_edge(domain, name='agent-relay-public', cert=EXTRA_CERT):
    return {'name': name, 'certificateArn': cert,
            'hosts': {'dashboard': domain, 'api': f'api.{domain}', 'cast': f'cast.{domain}',
                      'history': f'history.{domain}'}}


class EksExtraEdges(unittest.TestCase):
    """eksIngress.extraEdges: more Ingresses (one ALB each) with the same routes and explicit hostnames."""

    def test_extra_edge_equals_the_script_for_its_domain(self):
        # An extra edge whose hosts follow the <domain> pattern renders exactly what the script prints for
        # that domain, name and certificate; the primary edge is unchanged.
        for name, env in CASES.items():
            with self.subTest(case=name):
                values = chart_values(env)
                history = values.get('history', {}).get('enabled', True)
                edge = pattern_edge('public.example.com')
                if not history:
                    del edge['hosts']['history']
                values['extraEdges'] = [edge]
                got = helm(values)
                self.assertEqual(got.returncode, 0, got.stderr)
                primary, extra = ingresses(got.stdout)
                self.assertEqual(comparable(primary), comparable(ingress(script(env).stdout)))
                want = script({**env, 'EKS_ALB_DOMAIN': 'public.example.com',
                               'EKS_ALB_INGRESS_NAME': 'agent-relay-public', 'EKS_ALB_CERT_ARN': EXTRA_CERT})
                self.assertEqual(want.returncode, 0, want.stderr)
                self.assertEqual(comparable(extra), comparable(ingress(want.stdout)))

    def test_explicit_hosts(self):
        values = chart_values({'EKS_ALB_CHIEF_SERVICE': 'relaychief-control', 'EKS_ALB_HISTORY_READ_ONLY': 'true'})
        values['extraEdges'] = [{'name': 'agent-relay-public', 'certificateArn': EXTRA_CERT, 'hosts': {
            'dashboard': 'app.public.example.com', 'api': 'api.public.example.com',
            'cast': 'cast.public.example.com', 'history': 'history.public.example.com'}}]
        got = helm(values)
        self.assertEqual(got.returncode, 0, got.stderr)
        primary, extra = ingresses(got.stdout)
        hosts = ['app.public.example.com', 'api.public.example.com', 'cast.public.example.com', 'history.public.example.com']
        self.assertEqual([r['host'] for r in extra['spec']['rules']], hosts)
        self.assertEqual(extra['spec']['tls'], [{'hosts': hosts}])
        self.assertEqual(extra['metadata']['name'], 'agent-relay-public')
        self.assertEqual(extra['metadata']['annotations']['alb.ingress.kubernetes.io/certificate-arn'], EXTRA_CERT)
        self.assertEqual(primary['metadata']['name'], 'agent-relay')
        self.assertEqual([r['host'] for r in primary['spec']['rules']],
                         ['relay.example.com', 'api.relay.example.com', 'cast.relay.example.com', 'history.relay.example.com'])
        # Same routes per role on both edges.
        for a, b in zip(primary['spec']['rules'], extra['spec']['rules']):
            self.assertEqual(a['http'], b['http'])

    def test_dashboard_alias_uses_the_existing_extra_edge(self):
        values = chart_values({'EKS_ALB_CHIEF_SERVICE': 'relaychief-control', 'EKS_ALB_HISTORY_READ_ONLY': 'true'})
        edge = pattern_edge('public.example.com')
        edge['dashboardAliases'] = ['app.example.com']
        alias_cert = 'arn:aws:acm:us-east-1:111111111111:certificate/22222222-2222-2222-2222-222222222222'
        edge['additionalCertificateArns'] = [alias_cert]
        values['extraEdges'] = [edge]
        got = helm(values)
        self.assertEqual(got.returncode, 0, got.stderr)
        primary, extra = ingresses(got.stdout)
        self.assertEqual([primary['metadata']['name'], extra['metadata']['name']], ['agent-relay', 'agent-relay-public'])
        self.assertEqual(extra['metadata']['annotations']['alb.ingress.kubernetes.io/certificate-arn'],
                         f'{EXTRA_CERT},{alias_cert}')
        self.assertEqual(extra['spec']['tls'][0]['hosts'][:2], ['public.example.com', 'app.example.com'])
        dashboard, alias = extra['spec']['rules'][:2]
        self.assertEqual([dashboard['host'], alias['host']], ['public.example.com', 'app.example.com'])
        self.assertEqual(alias['http'], dashboard['http'])
        self.assertEqual(primary['spec']['rules'][0]['host'], 'relay.example.com')

    def test_dashboard_alias_accepts_govcloud_certificate(self):
        values = chart_values({})
        edge = pattern_edge('public.example.com')
        edge['dashboardAliases'] = ['dashboard.example.com']
        alias_cert = 'arn:aws-us-gov:acm:us-gov-west-1:111111111111:certificate/22222222-2222-2222-2222-222222222222'
        edge['additionalCertificateArns'] = [alias_cert]
        values['extraEdges'] = [edge]
        result = helm(values)
        self.assertEqual(result.returncode, 0, result.stderr)
        extra = ingresses(result.stdout)[1]
        self.assertEqual(extra['metadata']['annotations']['alb.ingress.kubernetes.io/certificate-arn'],
                         f'{EXTRA_CERT},{alias_cert}')

    def test_none_by_default(self):
        got = helm(chart_values({}))
        self.assertEqual(len(ingresses(got.stdout)), 1)
        got = helm({**chart_values({}), 'extraEdges': None})
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertEqual(len(ingresses(got.stdout)), 1)

    def test_refusals(self):
        edge = pattern_edge('public.example.com')
        no_history = {k: v for k, v in edge['hosts'].items() if k != 'history'}
        bad = {
            'not a list': ({'extraEdges': {'a': 1}}, 'extraEdges must be a list'),
            'entry not a map': ({'extraEdges': ['x']}, 'must be a map'),
            'name repeats the primary': ({'extraEdges': [{**edge, 'name': 'agent-relay'}]}, 'names must differ'),
            'names repeat': ({'extraEdges': [edge, pattern_edge('other.example.com')]}, 'names must differ'),
            'host of the primary': ({'extraEdges': [{**edge, 'hosts': {**edge['hosts'], 'api': 'api.relay.example.com'}}]}, 'must not repeat a hostname'),
            'host repeated within an edge': ({'extraEdges': [{**edge, 'hosts': {**edge['hosts'], 'cast': 'api.public.example.com'}}]}, 'must not repeat a hostname'),
            'host missing': ({'extraEdges': [{**edge, 'hosts': no_history}]}, 'hosts.history must be a lowercase DNS name'),
            'host with scheme': ({'extraEdges': [{**edge, 'hosts': {**edge['hosts'], 'dashboard': 'https://x.example.com'}}]}, 'hosts.dashboard must be'),
            'certificate not an ARN': ({'extraEdges': [{**edge, 'certificateArn': 'cert'}]}, 'certificateArn must be an ACM certificate ARN'),
            'bad name': ({'extraEdges': [{**edge, 'name': 'Public_Edge'}]}, 'name must be a DNS subdomain name'),
            'history host with history off': ({'history': {'enabled': False}, 'extraEdges': [edge]}, 'history.enabled is false'),
            'alias without certificate': ({'extraEdges': [{**edge, 'dashboardAliases': ['app.example.com']}]}, 'dashboardAliases needs additionalCertificateArns'),
            'alias repeats an existing host': ({'extraEdges': [{**edge, 'dashboardAliases': ['api.public.example.com'], 'additionalCertificateArns': [EXTRA_CERT]}]}, 'must not repeat a hostname'),
        }
        for name, (extra, message) in bad.items():
            with self.subTest(case=name):
                values = chart_values({})
                for k, v in extra.items():
                    values[k] = {**values.get(k, {}), **v} if isinstance(v, dict) and k == 'history' else v
                result = helm(values)
                self.assertNotEqual(result.returncode, 0, f'chart accepted {name}')
                self.assertIn(message, result.stderr)


class EksPrimaryHosts(unittest.TestCase):
    """eksIngress.hosts: explicit per-role hostnames for the primary edge, instead of domain."""

    def test_pattern_hosts_equal_the_script(self):
        # Explicit hosts that follow the <domain> pattern render exactly what the script prints for that domain.
        for name, env in CASES.items():
            with self.subTest(case=name):
                values = chart_values(env)
                domain = values.pop('domain')
                history = values.get('history', {}).get('enabled', True)
                hosts = {'dashboard': domain, 'api': f'api.{domain}', 'cast': f'cast.{domain}'}
                if history:
                    hosts['history'] = f'history.{domain}'
                values['hosts'] = hosts
                got = helm(values)
                self.assertEqual(got.returncode, 0, got.stderr)
                self.assertEqual(comparable(ingress(got.stdout)), comparable(ingress(script(env).stdout)))

    def test_explicit_hosts_with_extra_edge(self):
        values = chart_values({'EKS_ALB_CHIEF_SERVICE': 'relaychief-control', 'EKS_ALB_HISTORY_READ_ONLY': 'true'})
        del values['domain']
        values['hosts'] = {'dashboard': 'app.example.com', 'api': 'api.example.com',
                           'cast': 'cast.example.com', 'history': 'history.example.com'}
        values['extraEdges'] = [pattern_edge('old.example.com', name='agent-relay-old')]
        got = helm(values)
        self.assertEqual(got.returncode, 0, got.stderr)
        primary, extra = ingresses(got.stdout)
        hosts = ['app.example.com', 'api.example.com', 'cast.example.com', 'history.example.com']
        self.assertEqual([r['host'] for r in primary['spec']['rules']], hosts)
        self.assertEqual(primary['spec']['tls'], [{'hosts': hosts}])
        self.assertEqual(primary['metadata']['name'], 'agent-relay')
        self.assertEqual(extra['metadata']['name'], 'agent-relay-old')
        for a, b in zip(primary['spec']['rules'], extra['spec']['rules']):
            self.assertEqual(a['http'], b['http'])

    def test_refusals(self):
        good = {'dashboard': 'app.example.com', 'api': 'api.example.com', 'cast': 'cast.example.com',
                'history': 'history.example.com'}
        bad = {
            'domain and hosts': ({'hosts': good}, True, 'are exclusive'),
            'neither': ({}, False, 'eksIngress.domain (the base domain) is required, or eksIngress.hosts'),
            'not a map': ({'hosts': ['a']}, False, 'eksIngress.hosts must be a map'),
            'missing history': ({'hosts': {k: v for k, v in good.items() if k != 'history'}}, False, 'hosts.history must be'),
            'bad host': ({'hosts': {**good, 'api': 'https://api.example.com'}}, False, 'hosts.api must be'),
            'repeated host': ({'hosts': {**good, 'cast': 'api.example.com'}}, False, 'must not repeat a hostname'),
            'history with history off': ({'hosts': good, 'history': {'enabled': False}}, False, 'history.enabled is false'),
            'extra edge reuses a primary host': ({'hosts': good, 'extraEdges': [pattern_edge('x.example.com') | {'hosts': {**pattern_edge('x.example.com')['hosts'], 'api': 'api.example.com'}}]}, False, 'must not repeat a hostname'),
        }
        for name, (extra, keep_domain, message) in bad.items():
            with self.subTest(case=name):
                values = chart_values({})
                if not keep_domain:
                    del values['domain']
                for k, v in extra.items():
                    values[k] = {**values.get(k, {}), **v} if k == 'history' else v
                result = helm(values)
                self.assertNotEqual(result.returncode, 0, f'chart accepted {name}')
                self.assertIn(message, result.stderr)


READINESS_CERT = 'arn:aws:acm:us-east-1:111111111111:certificate/22222222-2222-2222-2222-222222222222'
READINESS_WAF = 'arn:aws:wafv2:us-east-1:111111111111:regional/webacl/readiness/00000000-0000-0000-0000-000000000000'
READINESS = {'enabled': True, 'host': 'ingest-readiness.example.com', 'certificateArn': READINESS_CERT,
             'wafv2AclArn': READINESS_WAF}
READINESS_CONDITIONS = [
    {'field': 'http-request-method', 'httpRequestMethodConfig': {'Values': ['GET']}},
    {'field': 'query-string', 'queryStringConfig': {'Values': [{'Key': 'directUpload', 'Value': 'readiness'}]}},
]


class EksReadinessRoute(unittest.TestCase):
    """eksIngress.readinessRoute: exactly GET /v1/delivery/limits?directUpload=readiness to the ingest edge, on its
    own Ingress and hostname; nothing when off; every edge byte-identical either way."""

    def render(self, readiness, env=None, **extra):
        values = chart_values(env or {'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_INGEST': 'false'})
        values.update(extra)
        if readiness is not None:
            values['readinessRoute'] = readiness
        return helm(values)

    def route(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        docs = ingresses(result.stdout)
        return docs, next(d for d in docs if d['metadata']['name'] == 'agent-relay-readiness')

    def test_off_renders_nothing_and_leaves_the_edges_unchanged(self):
        base = self.render(None)
        self.assertEqual(base.returncode, 0, base.stderr)
        for off in ({}, {'enabled': False}, {'enabled': False, 'host': 'ingest-readiness.example.com'}):
            with self.subTest(off=off):
                got = self.render(off)
                self.assertEqual(got.returncode, 0, got.stderr)
                self.assertEqual(got.stdout, base.stdout)
        # On, the primary edge is exactly the edge rendered with it off.
        docs, _ = self.route(self.render(READINESS))
        self.assertEqual(len(docs), 2)
        self.assertEqual(comparable(docs[0]), comparable(ingress(base.stdout)))

    def test_routes_only_the_readiness_query_to_the_ingest_edge(self):
        _, doc = self.route(self.render(READINESS))
        ann = doc['metadata']['annotations']
        self.assertEqual(doc['spec']['tls'], [{'hosts': ['ingest-readiness.example.com']}])
        self.assertEqual([r['host'] for r in doc['spec']['rules']], ['ingest-readiness.example.com'])
        rule = doc['spec']['rules'][0]['http']['paths']
        self.assertEqual([(p['path'], p['pathType']) for p in rule],
                         [('/v1/delivery/limits', 'Exact'), ('/*', 'ImplementationSpecific')])
        self.assertEqual(rule[0]['backend'], {'service': {'name': 'ingest-readiness', 'port': {'name': 'use-annotation'}}})
        self.assertEqual(rule[1]['backend'], {'service': {'name': 'edge-deny', 'port': {'name': 'use-annotation'}}})
        self.assertEqual(json.loads(ann['alb.ingress.kubernetes.io/actions.ingest-readiness']),
                         {'type': 'forward', 'forwardConfig': {'targetGroups': [{'serviceName': 'agent-relay-ingest-edge', 'servicePort': 80}]}})
        self.assertEqual(json.loads(ann['alb.ingress.kubernetes.io/conditions.ingest-readiness']), READINESS_CONDITIONS)
        self.assertEqual(json.loads(ann['alb.ingress.kubernetes.io/actions.edge-deny'])['fixedResponseConfig']['statusCode'], '404')
        self.assertEqual(ann['alb.ingress.kubernetes.io/certificate-arn'], READINESS_CERT)
        self.assertEqual(ann['alb.ingress.kubernetes.io/listen-ports'], '[{"HTTPS": 443}]')
        self.assertNotIn('alb.ingress.kubernetes.io/ssl-redirect', ann)
        self.assertEqual(ann['alb.ingress.kubernetes.io/healthcheck-path'], '/healthz')
        # No other action or condition can route anywhere else.
        self.assertEqual(sorted(k for k in ann if '/actions.' in k or '/conditions.' in k),
                         ['alb.ingress.kubernetes.io/actions.edge-deny', 'alb.ingress.kubernetes.io/actions.ingest-readiness',
                          'alb.ingress.kubernetes.io/conditions.ingest-readiness'])

    def test_named_ingest_service_scheme_cidrs_and_name(self):
        env = {'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_INGEST': 'false', 'EKS_ALB_SCHEME': 'internal',
               'EKS_ALB_INBOUND_CIDRS': '10.0.0.0/8', 'EKS_ALB_INGEST_SERVICE': 'ingest', 'EKS_ALB_INGEST_PORT': '8081'}
        result = self.render({**READINESS, 'name': 'relay-readiness', 'wafv2AclArn': ''}, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        doc = next(d for d in ingresses(result.stdout) if d['metadata']['name'] == 'relay-readiness')
        ann = doc['metadata']['annotations']
        self.assertEqual(ann['alb.ingress.kubernetes.io/scheme'], 'internal')
        self.assertEqual(ann['alb.ingress.kubernetes.io/inbound-cidrs'], '10.0.0.0/8')
        self.assertEqual(json.loads(ann['alb.ingress.kubernetes.io/actions.ingest-readiness'])['forwardConfig']['targetGroups'],
                         [{'serviceName': 'ingest', 'servicePort': 8081}])
        self.assertEqual(doc['metadata']['namespace'], NAMESPACE)
        self.assertNotIn('alb.ingress.kubernetes.io/wafv2-acl-arn', ann)

    def test_refused_with_gate_only(self):
        # Gate-only's ingest NetworkPolicy admits only relaygate: a direct route would have no target.
        base = ['helm', 'template', 'ci', CHART, '-n', 'ci', '--no-hooks',
                '-f', f'{CHART}/values-gcp-proof.yaml', '-f', f'{CHART}/ci/gate-sessions-eks-values.yaml',
                '--show-only', 'templates/eks-alb-ingress.yaml']
        off = subprocess.run(base, cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(off.returncode, 0, off.stderr)
        on = subprocess.run([*base, '--set-json', 'eksIngress.readinessRoute=' + json.dumps(READINESS)],
                            cwd=ROOT, capture_output=True, text=True)
        self.assertNotEqual(on.returncode, 0)
        self.assertIn('eksIngress.readinessRoute cannot be combined with global.relaygate.gateOnly.enabled', on.stderr)

    def test_public_route_needs_a_waf_acl_or_inbound_cidrs(self):
        read_only = {'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_INGEST': 'false'}
        bare = {**READINESS, 'wafv2AclArn': ''}
        refused = self.render(bare)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn('readinessRoute on an internet-facing ALB needs', refused.stderr)
        # Source-restricted, or internal: no WAF required.
        for env in ({**read_only, 'EKS_ALB_INBOUND_CIDRS': '10.0.0.0/8'}, {**read_only, 'EKS_ALB_SCHEME': 'internal'}):
            with self.subTest(env=env):
                result = self.render(bare, env=env)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_optional_waf_acl(self):
        acl = READINESS_WAF
        _, doc = self.route(self.render({**READINESS, 'wafv2AclArn': acl}))
        self.assertEqual(doc['metadata']['annotations']['alb.ingress.kubernetes.io/wafv2-acl-arn'], acl)
        # Only on the readiness Ingress: the edges are unchanged.
        docs, _ = self.route(self.render({**READINESS, 'wafv2AclArn': acl}))
        self.assertFalse(any('alb.ingress.kubernetes.io/wafv2-acl-arn' in d['metadata']['annotations'] for d in docs[:-1]))
        for bad in ('arn:aws:wafv2:us-east-1:111111111111:global/webacl/x/1', 'not-an-arn'):
            result = self.render({**READINESS, 'wafv2AclArn': bad})
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('readinessRoute.wafv2AclArn must be a regional WAFv2 web ACL ARN', result.stderr)

    def test_with_extra_edges_and_ingest_on(self):
        result = self.render(READINESS, env={}, extraEdges=[pattern_edge('public.example.com')])
        docs, _ = self.route(result)
        self.assertEqual([d['metadata']['name'] for d in docs], ['agent-relay', 'agent-relay-public', 'agent-relay-readiness'])
        for doc in docs:
            self.assertEqual(doc['metadata']['annotations']['alb.ingress.kubernetes.io/ssl-policy'],
                             'ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09', doc['metadata']['name'])

    def test_validates_against_the_kubernetes_schema(self):
        _, doc = self.route(self.render(READINESS))
        check = subprocess.run(['kubeconform', '-strict', '-summary'], input=yaml.safe_dump(doc), capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)

    def test_refusals(self):
        bad = {
            'enabled as a string': ({**READINESS, 'enabled': 'true'}, {}, 'readinessRoute.enabled must be true or false'),
            'not a map': ('on', {}, 'readinessRoute must be a map'),
            'host missing': ({**READINESS, 'host': ''}, {}, 'readinessRoute.host must be a lowercase DNS name'),
            'host with a scheme': ({**READINESS, 'host': 'https://ingest.example.com'}, {}, 'readinessRoute.host must be a lowercase DNS name'),
            'host of the primary edge': ({**READINESS, 'host': 'history.relay.example.com'}, {}, 'must be its own hostname'),
            'host of an extra edge': ({**READINESS, 'host': 'api.public.example.com'},
                                      {'extraEdges': [pattern_edge('public.example.com')]}, 'must be its own hostname'),
            'name of the primary edge': ({**READINESS, 'name': 'agent-relay'}, {}, "must differ from every edge's Ingress name"),
            'name not DNS': ({**READINESS, 'name': 'Relay_Readiness'}, {}, 'readinessRoute.name must be a DNS subdomain name'),
            'certificate missing': ({**READINESS, 'certificateArn': ''}, {}, 'readinessRoute.certificateArn must be an ACM certificate ARN'),
        }
        for name, (readiness, extra, message) in bad.items():
            with self.subTest(case=name):
                result = self.render(readiness, **extra)
                self.assertNotEqual(result.returncode, 0, f'chart accepted {name}')
                self.assertIn(message, result.stderr)
        for env, message in (({'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_INGEST': 'false', 'EKS_ALB_INGEST_PORT': '0'},
                              'ingest.servicePort must be 1-65535 (the readiness route'),
                             ({'EKS_ALB_HISTORY_READ_ONLY': 'true', 'EKS_ALB_INGEST': 'false', 'EKS_ALB_INGEST_SERVICE': 'Ingest'},
                              'ingest.serviceName must be a DNS label (the readiness route')):
            with self.subTest(env=env):
                result = self.render(READINESS, env=env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


class ShepherdHistory(unittest.TestCase):
    gate_ref = 'relaygate.secrets.shepherdHistorySecret'
    edge_ref = 'sessions-pipeline.ingestEdge.shepherdSecret'
    dedicated = gate_ref + '.name=history-gate,' + edge_ref + '.name=history-ingest'
    gate = 'relaygate.shepherdHistory'
    edge = 'sessions-pipeline.ingestEdge.shepherdBatch'
    token = 'relaygate.secrets.claimCheckToken.name=render-only'
    pilot = {
        'match': {'kinds': ['shepherd'], 'as': ['person'],
                  'userIds': ['11111111-1111-4111-8111-111111111111'],
                  'workspaceIds': ['22222222-2222-4222-8222-222222222222']},
        'gid': 11,
    }
    fixture = CHART + '/ci/gate-sessions-eks-values.yaml'

    def setUp(self):
        self.rules = yaml.safe_load((ROOT / self.fixture).read_text())['relaygate']['policy']['controlPrincipals']

    def render(self, *args, pilot=False, fixture=None):
        if pilot:
            # Render-only overlay after the gate image supports the new kind.
            args = (*args, '--set-json', 'relaygate.policy.controlPrincipals=' + json.dumps([*self.rules, self.pilot]))
        return subprocess.run([
            'helm', 'template', 'agent-relay', CHART, '-n', 'ci', '--no-hooks',
            '-f', CHART + '/values-gcp-proof.yaml',
            '-f', fixture or self.fixture, *args,
        ], cwd=ROOT, capture_output=True, text=True)

    listener = 'relay-control.introspection.tlsSecret=control-internal-v1'
    origin = 'https://relay-control.ci.svc.cluster.local:8443'
    gate_tls = ('relaygate.control.caConfigMap=internal-ca-v1,relaygate.control.introspectUrl='
                + origin + '/internal/v1/auth/introspect')
    edge_tls = ('sessions-pipeline.ingestEdge.relaycontrol.caConfigMap=internal-ca-v1,'
                'sessions-pipeline.ingestEdge.relaycontrol.url=' + origin)
    analytics = ','.join('sessions-pipeline.ingestEdge.analytics.' + v for v in [
        'enabled=true', 'deploymentId=proof', 'collectorUrl=https://collector.example.test/v1/events',
        'existingSecret=analytics', 'caConfigMap=internal-ca-v1'])

    def test_disabled_gate_does_not_reserve_client_secret(self):
        for name in ('control-internal-v1', 'edge.mtls'):
            result = self.render('--set', ','.join([self.listener, 'components.relaygate=false', 'global.relaygate.gateOnly.enabled=false',
                'relaygate.control.clientTLSSecret=' + name, 'relay-control.introspection.requireClientCert=true',
                self.edge_tls, 'sessions-pipeline.ingestEdge.relaycontrol.clientTLSSecret=edge.mtls']))
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_mutual_tls_only_on_approved_clients(self):
        mt = 'relay-control.introspection.requireClientCert=true'
        gate = 'relaygate.control.clientTLSSecret=gate.mtls'
        edge = 'sessions-pipeline.ingestEdge.relaycontrol.clientTLSSecret=edge.mtls'
        base = [self.listener, mt, self.gate_tls, self.edge_tls]
        result = self.render('--set', ','.join([*base, gate, edge]))
        self.assertEqual(result.returncode, 0, result.stderr)
        docs = [d for d in yaml.safe_load_all(result.stdout) if d]
        for secret, env, name in [('gate.mtls', 'RELAYCONTROL_CLIENT_CERT_FILE', 'agent-relay-relaygate'),
                                  ('edge.mtls', 'RELAYCONTROL_CLIENT_KEY_FILE', 'agent-relay-ingest-edge'),
                                  ('client-ca.crt', 'RELAYCONTROL_INTROSPECTION_CLIENT_CA_FILE', 'relay-control')]:
            selected = [d for d in docs if secret in str(d)]
            self.assertEqual([d['metadata']['name'] for d in selected], [name])
            self.assertIn(env, str(selected[0]))
        for args in [[mt], [*base, gate], [*base, edge], [self.listener, gate],
                     [*base, gate, edge.replace('edge.mtls', 'gate.mtls')],
                     [*base, gate.replace('gate.mtls', 'control-internal-v1'), edge]]:
            with self.subTest(args=args):
                self.assertNotEqual(self.render('--set', ','.join(args)).returncode, 0)

    def test_internal_tls_listener_first_no_public_routes_or_migration_keys(self):
        default = self.render()
        self.assertEqual(default.returncode, 0, default.stderr)
        self.assertNotIn('introspect-tls', default.stdout)
        self.assertNotIn('RELAYCONTROL_INTROSPECTION_TLS_', default.stdout)
        result = self.render('--set', self.listener)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('control-trust', result.stdout)
        self.assertEqual(result.stdout.count('control-internal-v1'), 1)
        docs = [d for d in yaml.safe_load_all(result.stdout) if d]
        control = {d['kind']: d['spec'] for d in docs if d['metadata']['name'] == 'relay-control' and 'spec' in d}
        service = control['Service']
        self.assertEqual(service['type'], 'ClusterIP')
        self.assertIn({'name': 'introspect-tls', 'port': 8443, 'targetPort': 'introspect-tls',
                       'protocol': 'TCP'}, service['ports'])
        for d in docs:
            if d['kind'] == 'Ingress':
                self.assertNotIn('8443', str(d['spec']))
                self.assertNotIn('introspect-tls', str(d['spec']))
        pod = control['Deployment']['template']['spec']
        api = next(c for c in pod['containers'] if c['name'] == 'api')
        vol = next(v for v in pod['volumes'] if v['name'] == 'introspection-tls')
        self.assertEqual(vol['secret']['secretName'], 'control-internal-v1')
        self.assertEqual(vol['secret']['defaultMode'], 0o440)
        self.assertEqual(vol['secret']['items'], [{'key': key, 'path': key} for key in ('tls.crt', 'tls.key')])
        mount = next(m for m in api['volumeMounts'] if m['name'] == vol['name'])
        self.assertTrue(mount['readOnly'])
        for container in pod.get('initContainers', []):
            self.assertNotIn('introspection-tls', str(container))
        for name, key in [('CERT', 'tls.crt'), ('KEY', 'tls.key')]:
            self.assertIn({'name': 'RELAYCONTROL_INTROSPECTION_TLS_' + name + '_FILE',
                           'value': mount['mountPath'] + '/' + key}, api['env'])
        rules = control['NetworkPolicy']['ingress']
        self.assertEqual(len(rules), 2)
        self.assertEqual(rules[0]['ports'], [{'port': 'http'}])
        self.assertEqual(rules[1]['ports'], [{'port': 8443, 'protocol': 'TCP'}])
        self.assertEqual(rules[1]['from'], [{'podSelector': {'matchLabels': {
            'app.kubernetes.io/name': name, 'app.kubernetes.io/instance': 'agent-relay',
            **({'app.kubernetes.io/component': 'ingest-edge'} if name == 'session-ingest-edge' else {})
        }}} for name in ('relaygate', 'session-ingest-edge')])

    def test_internal_tls_clients_share_trust_and_preserve_database_ca(self):
        for analytics in [False, True]:
            args = [self.listener, self.gate_tls, self.edge_tls, self.token, self.dedicated,
                    self.gate + '=true', self.edge + '=true']
            if analytics:
                args.append(self.analytics)
            got = self.render('--set', ','.join(args), pilot=True)
            self.assertEqual(got.returncode, 0, got.stderr)
            docs = [d for d in yaml.safe_load_all(got.stdout) if d]
            for name, path in [('relaygate', '/internal/v1/auth/introspect'), ('ingest-edge', '')]:
                pod = next(d['spec']['template']['spec'] for d in docs if d['kind'] == 'Deployment'
                           and d['metadata']['name'] == 'agent-relay-' + name)
                c = next(c for c in pod['containers'] if c['name'] == name)
                self.assertIn({'name': 'RELAYCONTROL_INTROSPECT_URL', 'value': self.origin + path}, c['env'])
                trust = [e['value'] for e in c['env'] if e['name'] == 'NODE_EXTRA_CA_CERTS']
                self.assertEqual(len(trust), 1)
                mount = next(m for m in c['volumeMounts'] if m['mountPath'] + '/ca.crt' == trust[0])
                self.assertTrue(mount['readOnly'])
                ca = next(v['configMap'] for v in pod['volumes'] if v['name'] == mount['name'])
                self.assertEqual(ca['name'], 'internal-ca-v1')
                self.assertEqual(ca['items'], [{'key': 'ca.crt', 'path': 'ca.crt'}])
                if name == 'ingest-edge':
                    self.assertIn({'name': 'SESSION_POSTGRES_CA_FILE', 'value': '/etc/session-ingest-postgres/ca.crt'}, c['env'])

    def test_listener_first_rejects_public_ingress_and_client_aliases(self):
        for fixture, ingress, name in [('gcp-proof-values.yaml', 'gkeIngress', 'internal-server'),
                                        ('traefik-ingress-values.yaml', 'traefikIngress', 'agent-relay-tls')]:
            with self.subTest(ingress=ingress):
                options = ['relay-control.networkPolicy.enabled=true']
                if ingress == 'gkeIngress':
                    options.append(ingress + '.tlsSecretName=' + name)
                path = CHART + '/ci/' + fixture
                valid = self.render('--set', ','.join([self.listener, *options]), fixture=path)
                self.assertEqual(valid.returncode, 0, valid.stderr)
                options.append('relay-control.introspection.tlsSecret=' + name)
                got = self.render('--set', ','.join(options), fixture=path)
                self.assertNotEqual(got.returncode, 0)
                self.assertIn('distinct from ' + ingress + '.tlsSecretName', got.stderr)
        for alias, reason in [
            ('relaygate.imagePullSecrets[0].name=control-internal-v1', 'client imagePullSecrets'),
            ('sessions-pipeline.ingestEdge.imagePullSecrets[0].name=control-internal-v1', 'client imagePullSecrets'),
            ('relaygate.secrets.relaycontrolIntrospectSecret.name=control-internal-v1,'
             'relaygate.secrets.relaycontrolIntrospectSecret.key=tls.key,'
             'sessions-pipeline.ingestEdge.config.existingSecret=control-internal-v1,'
             'sessions-pipeline.ingestEdge.config.introspectSecretKey=tls.key', 'relaygate.secrets'),
            (self.gate_ref + '.name=control-internal-v1,' + self.gate + '=true,' + self.token, 'relaygate.secrets'),
            (self.edge_ref + '.name=control-internal-v1,' + self.edge + '=true', 'ingestEdge credentials'),
        ]:
            with self.subTest(alias=alias):
                got = self.render('--set', self.listener + ',' + alias, pilot=True)
                self.assertNotEqual(got.returncode, 0)
                self.assertIn('distinct from ' + reason, got.stderr)

    def test_standalone_tls_policy_matches_actual_client_release_labels(self):
        origin = 'https://ci-relay-control.ci.svc.cluster.local:8443'
        with_tls = [
            ('ci', 'relay-control', 'default', 'introspection.tlsSecret=control-internal-v1,'
             'secretKeys.introspectSecret=introspect-secret,introspection.gateRelease=gate-ci,'
             'introspection.ingestRelease=history-ci'),
            ('gate-ci', 'relaygate', 'control', 'control.caConfigMap=public-ca,control.introspectUrl='
             + origin + '/internal/v1/auth/introspect'),
            ('history-ci', 'sessions-pipeline', 'ingest-edge', 'ingestEdge.relaycontrol.caConfigMap=public-ca,'
             'ingestEdge.relaycontrol.url=' + origin),
        ]
        pods = []
        for release, chart, fixture, options in with_tls:
            got = subprocess.run([
                'helm', 'template', release, 'charts/' + chart, '-n', 'ci', '--no-hooks',
                '-f', f'charts/{chart}/ci/{fixture}-values.yaml', '--set', options,
            ], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(got.returncode, 0, got.stderr)
            docs = [d for d in yaml.safe_load_all(got.stdout) if d]
            if chart == 'relay-control':
                policy = next(d for d in docs if d['kind'] == 'NetworkPolicy' and d['metadata']['name'] == 'ci-relay-control')
                peers = policy['spec']['ingress'][1]['from']
            else:
                pods.extend(d['spec']['template']['metadata']['labels'] for d in docs if d['kind'] == 'Deployment')
        self.assertEqual(len(peers), 2)
        for peer, release in zip(peers, ['gate-ci', 'history-ci']):
            self.assertEqual(set(peer), {'podSelector'})
            labels = peer['podSelector']['matchLabels']
            self.assertEqual(labels['app.kubernetes.io/instance'], release)
            self.assertEqual(sum(labels.items() <= pod.items() for pod in pods), 1)

    def test_internal_tls_invalid_inputs_fail_closed(self):
        for args, reason in [
            ([self.gate_tls], 'tlsSecret'),
            ([self.listener, 'relay-control.introspection.gateRelease=other'], 'gateRelease'),
            ([self.listener, 'relay-control.introspection.ingestRelease=other'], 'ingestRelease'),
            ([self.listener, 'relay-control.introspection.ingestRelease=*'], 'Helm release name'),
            ([self.listener, 'relay-control.networkPolicy.enabled=false'], 'networkPolicy.enabled'),
            ([self.listener, 'relay-control.service.port=8443'], '8443'),
            (['relay-control.introspection.tlsSecret=bad/name'], 'tlsSecret'),
            ([self.listener, self.gate_tls.replace('https:', 'http:')], 'caConfigMap'),
            ([self.listener, self.gate_tls.replace('8443', '8444')], 'caConfigMap'),
            ([self.listener, self.gate_tls.replace('relay-control.ci', 'wrong.ci')], 'introspectUrl'),
            ([self.listener, self.edge_tls + '/internal/v1/auth/introspect'], 'bare HTTPS'),
            ([self.listener, self.edge_tls.replace('internal-ca-v1', 'bad/name')], 'caConfigMap'),
            ([self.listener, self.edge_tls, self.analytics.replace('internal-ca-v1', 'other')], 'combined'),
            ([self.listener, 'relay-control.extraEnv[0].name=RELAYCONTROL_INTROSPECTION_TLS_KEY_FILE',
              'relay-control.extraEnv[0].value=/tmp/key'], 'extraEnv'),
            ([self.listener, 'relay-control.extraEnv[0].name=ALIAS',
              'relay-control.extraEnv[0].valueFrom.secretKeyRef.name=control-internal-v1',
              'relay-control.extraEnv[0].valueFrom.secretKeyRef.key=tls.key'], 'extraEnv'),
        ]:
            with self.subTest(args=args):
                got = self.render('--set', ','.join(args))
                self.assertNotEqual(got.returncode, 0)
                self.assertIn(reason, got.stderr)

    def test_only_selected_api_containers_receive_switches(self):
        cases = [(None, None, False), (False, False, False), (False, False, True),
                 (False, True, True), (True, False, True), (True, True, True)]
        for gate, edge, pilot in cases:
            with self.subTest(gate=gate, edge=edge, pilot=pilot):
                options = [self.token, self.dedicated]
                if gate is not None:
                    options.extend([self.gate + '=' + str(gate).lower(), self.edge + '=' + str(edge).lower()])
                result = self.render('--set', ','.join(options), pilot=pilot)
                self.assertEqual(result.returncode, 0, result.stderr)
                docs = [d for d in yaml.safe_load_all(result.stdout) if d]
                config = next(d for d in docs if d['kind'] == 'ConfigMap'
                              and d['metadata']['name'] == 'agent-relay-relaygate-policy')
                rules = json.loads(config['data']['policy.json'])['controlPrincipals']
                self.assertEqual(rules, [*self.rules, self.pilot] if pilot else self.rules)
                deployments = {d['metadata']['name']: d for d in docs if d['kind'] == 'Deployment'}
                for name, key, value, enabled in [
                    ('relaygate', 'RELAYGATE_SHEPHERD_HISTORY', '1', gate),
                    ('ingest-edge', 'RELAYHISTORY_SELFHOST_SHEPHERD_BATCH', 'true', edge),
                ]:
                    secret = 'RELAYGATE_SHEPHERD_HISTORY_SECRET' if name == 'relaygate' else 'RELAYHISTORY_SELFHOST_SHEPHERD_SECRET'
                    ref = 'history-gate' if name == 'relaygate' else 'history-ingest'
                    self.assertEqual(result.stdout.count('name: ' + secret), int(bool(enabled)))
                    self.assertEqual(result.stdout.count('name: ' + ref), int(bool(enabled)))
                    containers = deployments['agent-relay-' + name]['spec']['template']['spec']['containers']
                    env = next(c['env'] for c in containers if c['name'] == name)
                    self.assertEqual(sum(e['name'] == key for e in env), int(bool(enabled)))
                    if enabled:
                        self.assertIn({'name': key, 'value': value}, env)
                        self.assertIn({'name': secret, 'valueFrom': {'secretKeyRef': {'name': ref, 'key': 'secret'}}}, env)
                paths = [p for d in docs if d['kind'] == 'Ingress' for rule in d['spec']['rules']
                         if rule.get('host') == 'history.gcp-proof.agentrelay.com'
                         for p in rule['http']['paths'] if p['path'] == '/v1/delivery']
                self.assertEqual(paths, [{'path': '/v1/delivery', 'pathType': 'Prefix',
                                          'backend': {'service': {'name': 'agent-relay-relaygate',
                                                                  'port': {'number': 8080}}}}])

    def test_standalone_upgrade_without_new_keys(self):
        # Helm removes null overrides from defaults, reproducing pre-switch
        # standalone --reuse-values maps in which the key is absent entirely.
        for chart, fixture, key, marker, flag in [
            ('relaygate', 'control', 'shepherdHistory', 'RELAYCONTROL_INTROSPECT_URL',
             'RELAYGATE_SHEPHERD_HISTORY'),
            ('sessions-pipeline', 'ingest-edge', 'ingestEdge.shepherdBatch', 'RELAYHISTORY_SELFHOST_INGEST',
             'RELAYHISTORY_SELFHOST_SHEPHERD_BATCH'),
        ]:
            with self.subTest(chart=chart):
                settings = [key + '=null']
                if chart == 'sessions-pipeline':
                    settings.extend(['worker.legacyResourceNames=true', 'session-object-storage.fullnameOverride=locker',
                                     'session-object-storage.nameOverride=locker'])
                result = subprocess.run([
                    'helm', 'template', 'proof', 'charts/' + chart, '-n', 'ci', '--is-upgrade',
                    '-f', f'charts/{chart}/ci/{fixture}-values.yaml', '--set', ','.join(settings),
                ], cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(marker, result.stdout)
                self.assertNotIn(flag, result.stdout)

    def test_dedicated_secrets_required(self):
        for flag, ref in [(self.gate, self.gate_ref), (self.edge, self.edge_ref)]:
            for setting in ['', '.name=bad/name', '.name=agent-relay-gcp-proof',
                            '.name=history,.key=../key', '.name=history,.optional=true']:
                with self.subTest(flag=flag, setting=setting):
                    options = [self.token, flag + '=true']
                    if setting:
                        options.extend(ref + part for part in setting.split(','))
                    result = self.render('--set', ','.join(options))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(ref.split('.')[-1], result.stderr)
        both = [self.token, self.gate + '=true', self.edge + '=true', self.dedicated]
        result = self.render('--set', ','.join([*both, self.edge_ref + '.name=history-gate']))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('distinct gate and ingest Secrets', result.stderr)

    def test_ingest_history_ref_cannot_alias_other_credentials(self):
        for conflict in ('sessions-pipeline.operatorSessionErase.api.existingSecret',
                         'sessions-pipeline.ingestEdge.analytics.existingSecret',
                         'global.relaygate.upstreamAuth.verify.publicKeys.secretName'):
            with self.subTest(conflict=conflict):
                result = self.render('--set', ','.join([self.edge + '=true', self.dedicated, conflict + '=history-ingest']))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('ingestEdge.shepherdSecret needs a dedicated Secret', result.stderr)

    def test_enabled_analytics_cannot_share_ingest_history_token(self):
        options = [self.edge + '=true', self.dedicated,
                   'sessions-pipeline.ingestEdge.analytics.enabled=true',
                   'sessions-pipeline.ingestEdge.analytics.deploymentId=render-only',
                   'sessions-pipeline.ingestEdge.analytics.collectorUrl=https://collector.example.test/v1/events',
                   'sessions-pipeline.ingestEdge.analytics.tokenKey=secret']
        name = 'sessions-pipeline.ingestEdge.analytics.existingSecret='
        good = self.render('--set', ','.join([*options, name + 'collector-token']))
        self.assertEqual(good.returncode, 0, good.stderr)
        bad = self.render('--set', ','.join([*options, name + 'history-ingest']))
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn('ingestEdge.shepherdSecret needs a dedicated Secret', bad.stderr)

    def test_control_and_consumers_agree(self):
        opts = [self.token, self.gate + '=true', self.edge + '=true', self.dedicated,
                'relay-control.mcpEvents.enabled=true', 'relay-control.mcpEvents.pump.enabled=true',
                'relay-control.shepherds.bindings.name=pins', 'relay-control.shepherds.bindings.key=bindings.json',
                'relay-control.shepherds.history.gateSecret.name=history-gate',
                'relay-control.shepherds.history.gateSecret.key=secret',
                'relay-control.shepherds.history.ingestSecret.name=history-ingest',
                'relay-control.shepherds.history.ingestSecret.key=secret']
        result = self.render('--set', ','.join(opts))
        self.assertEqual(result.returncode, 0, result.stderr)
        for secret in ['history-gate', 'history-ingest']:
            self.assertEqual(result.stdout.count('name: ' + secret), 2)
        for ref in (self.gate_ref, self.edge_ref):
            result = self.render('--set', ','.join([*opts, ref + '.key=other']))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('must match', result.stderr)

    def test_history_custom_port(self):
        origin = 'https://history.gcp-proof.agentrelay.com:8443'
        result = self.render('--set', ','.join([
            self.token, self.dedicated, self.gate + '=true', self.edge + '=true',
            'relay-control.introspection.audiences[0]=' + origin,
            'relay-control.services.sessionReadApiPublicUrl=' + origin,
            'relaygate.control.sessionIngestAudience=' + origin,
            'relaygate.proxy.sessionsUrl=' + origin,
            'sessions-pipeline.ingestEdge.origin=' + origin,
            'sessions-pipeline.sessionReadApi.origin=' + origin,
        ]), pilot=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        env = {e['name']: e.get('value') for d in yaml.safe_load_all(result.stdout)
               if d and d['kind'] == 'Deployment' for c in d['spec']['template']['spec']['containers']
               if c['name'] in ('relaygate', 'ingest-edge') for e in c['env']}
        self.assertEqual(env['SESSIONS_HOSTS'], 'history.gcp-proof.agentrelay.com')
        self.assertEqual(env['SESSION_INGEST_AUDIENCE'], origin)
        self.assertEqual(env['RELAYHISTORY_INGEST_ORIGIN'], origin)

    def test_invalid_settings_refused(self):
        for key in (self.gate, self.edge):
            result = self.render('--set-string', key + '=false')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('must be a boolean', result.stderr)
        for option, reason in [
            ('relaygate.secrets.claimCheckToken.name=', 'secrets.claimCheckToken'),
            (self.token + ',relaygate.control.introspectUrl=http://control/wrong', '/introspect'),
            (self.token + ',relaygate.control.sessionIngestAudience=https://wrong.example', 'proxy.sessionsHosts'),
            (self.token + ',relaygate.control.sessionIngestAudience=https://history.gcp-proof.agentrelay.com/path',
             'normalized HTTPS'),
            (self.token + ',relaygate.control.sessionIngestAudience=https://history.gcp-proof.agentrelay.com:65536',
             'normalized HTTPS'),
        ]:
            result = self.render('--set', self.gate + '=true' + (',' + option if option else ''))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(reason, result.stderr)


if __name__ == '__main__':
    unittest.main()
