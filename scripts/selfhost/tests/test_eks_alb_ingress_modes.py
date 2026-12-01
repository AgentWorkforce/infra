#!/usr/bin/env python3
"""eks-alb-ingress.sh --check-backends, --apply and --verify against stub kubectl and aws.

Nothing contacts a cluster or AWS: kubectl and aws on PATH are stubs that read
fixtures from $FIX and log every call. Runs under TEST_BASH (e.g. /bin/bash 3.2).
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / 'scripts/selfhost/eks-alb-ingress.sh'
BASH = os.environ.get('TEST_BASH', 'bash')
NS = 'relay-eks'
HOST = 'internal-k8s-relayeks-agentrel-0123456789-1234567890.us-west-2.elb.amazonaws.com'
LB_ARN = 'arn:aws:elasticloadbalancing:us-west-2:111111111111:loadbalancer/app/k8s-relayeks-agentrel-0123456789/abc'

# The default Ingress's backends: (Service, port).
BACKENDS = [('relay-control', 80), ('relay-webapp', 8080), ('relaycast', 8787),
            ('agent-relay-ingest-edge', 80), ('agent-relay-read-api', 80)]
# Controller-style names: k8s-<ns 8>-<svc 8>-<hash>. Both History Services share "agentrel".
TG_NAMES = ['k8s-relayeks-relaycon-1111111111', 'k8s-relayeks-relayweb-2222222222',
            'k8s-relayeks-relaycas-3333333333', 'k8s-relayeks-agentrel-4444444444',
            'k8s-relayeks-agentrel-5555555555']

KUBECTL = r'''#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$FIX/calls.log"
args=("$@")
while [[ "${args[0]}" == --context || "${args[0]}" == -n ]]; do args=("${args[@]:2}"); done
case "${args[0]} ${args[1]}" in
  "get service")
    if [[ -e "$FIX/kubectl-broken" ]]; then echo 'Unable to connect to the server: dial tcp: i/o timeout' >&2; exit 1; fi
    f="$FIX/svc-${args[2]}.json"
    [[ -f "$f" ]] || { echo "Error from server (NotFound): services \"${args[2]}\" not found" >&2; exit 1; }
    cat "$f" ;;
  "get ingress") cat "$FIX/ingress-host" 2>/dev/null || true ;;
  "apply -f") cp "${args[2]}" "$FIX/applied.yaml"; echo 'ingress.networking.k8s.io/agent-relay configured' ;;
  *) echo "unexpected kubectl $*" >&2; exit 3 ;;
esac
'''

AWS = r'''#!/usr/bin/env bash
printf 'aws %s\n' "$*" >> "$FIX/calls.log"
if [[ -e "$FIX/aws-denied" ]]; then
  echo 'An error occurred (AccessDenied) when calling the DescribeLoadBalancers operation: not authorized' >&2; exit 254
fi
op="$2"; arn=""
prev=""; for a in "$@"; do [[ "$prev" == --target-group-arn ]] && arn="$a"; prev="$a"; done
case "$op" in
  describe-load-balancers) cat "$FIX/lbs.json" ;;
  describe-target-groups) cat "$FIX/tgs.json" ;;
  describe-target-health)
    name="${arn##*:targetgroup/}"; name="${name%%/*}"
    n="$(cat "$FIX/count-$name" 2>/dev/null || echo 0)"; n=$((n + 1)); echo "$n" > "$FIX/count-$name"
    if [[ -f "$FIX/health-$name.$n.json" ]]; then cat "$FIX/health-$name.$n.json"; else cat "$FIX/health-$name.json"; fi ;;
  *) echo "unexpected aws $*" >&2; exit 3 ;;
esac
'''


def health(*states):
    return {'TargetHealthDescriptions': [
        {'Target': {'Id': f'10.0.0.{i}', 'Port': 8080}, 'TargetHealth': {'State': s}} for i, s in enumerate(states)]}


class Modes(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.fix = Path(self.tmp.name)
        bin_dir = self.fix / 'bin'
        bin_dir.mkdir()
        for name, body in (('kubectl', KUBECTL), ('aws', AWS)):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        for svc, port in BACKENDS:
            self.service(svc, port)
        (self.fix / 'ingress-host').write_text(HOST)
        self.write('lbs.json', {'LoadBalancers': [
            {'DNSName': 'other.us-west-2.elb.amazonaws.com', 'LoadBalancerArn': 'arn:other'},
            {'DNSName': HOST, 'LoadBalancerArn': LB_ARN}]})
        self.target_groups(TG_NAMES)
        for name in TG_NAMES:
            self.health(name, 'healthy', 'healthy')

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name, doc):
        (self.fix / name).write_text(json.dumps(doc))

    def service(self, name, *ports):
        self.write(f'svc-{name}.json', {'kind': 'Service', 'metadata': {'name': name},
                                        'spec': {'ports': [{'name': 'http', 'port': p} for p in ports]}})

    def target_groups(self, names):
        self.write('tgs.json', {'TargetGroups': [
            {'TargetGroupName': n, 'TargetGroupArn': f'arn:aws:elasticloadbalancing:us-west-2:111111111111:targetgroup/{n}/abc{i}'}
            for i, n in enumerate(names)]})

    def health(self, name, *states, poll=None):
        self.write(f'health-{name}.json' if poll is None else f'health-{name}.{poll}.json', health(*states))

    def run_script(self, *args, **env):
        full = {k: v for k, v in os.environ.items() if not k.startswith(('EKS_ALB_', 'EKS_INGRESS_', 'AWS_'))}
        full.update({'PATH': f"{self.fix / 'bin'}:{os.environ['PATH']}", 'FIX': str(self.fix),
                     'EKS_ALB_DOMAIN': 'relay.example.com',
                     'EKS_ALB_CERT_ARN': 'arn:aws:acm:us-west-2:111111111111:certificate/00000000-0000-0000-0000-000000000000',
                     'EKS_ALB_WAIT_SECONDS': '0', 'EKS_ALB_POLL_SECONDS': '0'})
        full.update(env)
        return subprocess.run([BASH, str(SCRIPT), *args, NS], env=full, capture_output=True, text=True, timeout=120)

    def calls(self):
        path = self.fix / 'calls.log'
        return path.read_text() if path.exists() else ''

    # --check-backends ------------------------------------------------------
    def test_check_backends_all_present(self):
        r = self.run_script('--check-backends')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        for svc, port in BACKENDS:
            self.assertIn(f'PASS backend {svc}:{port}', r.stdout)
        self.assertNotIn('apply', self.calls())
        self.assertNotIn('aws ', self.calls())

    def test_check_backends_missing_service(self):
        (self.fix / 'svc-relaycast.json').unlink()
        r = self.run_script('--check-backends')
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'FAIL backend Service {NS}/relaycast does not exist', r.stdout)

    def test_check_backends_missing_port(self):
        self.service('relay-webapp', 80, 443)
        r = self.run_script('--check-backends')
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'FAIL Service {NS}/relay-webapp has no port 8080 (has 80, 443)', r.stdout)

    def test_check_backends_unreadable_is_not_missing_but_still_fails(self):
        (self.fix / 'kubectl-broken').touch()
        r = self.run_script('--check-backends')
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAIL can't read Service", r.stdout)
        self.assertIn('i/o timeout', r.stdout)

    def test_check_backends_follow_options(self):
        # Flows and Chief add their Services; the read-only history host drops the ingest edge.
        r = self.run_script('--check-backends', EKS_ALB_RELAYFILE_CONTROL='true',
                            EKS_ALB_CHIEF_SERVICE='relaychief-control', EKS_ALB_HISTORY_READ_ONLY='true')
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'FAIL backend Service {NS}/relayfile-control does not exist', r.stdout)
        self.assertIn(f'FAIL backend Service {NS}/relaychief-control does not exist', r.stdout)
        self.assertNotIn('agent-relay-ingest-edge', r.stdout)
        self.assertNotIn('edge-deny', self.calls())

    # --apply -----------------------------------------------------------------
    def test_apply_refuses_with_a_missing_backend(self):
        (self.fix / 'svc-agent-relay-read-api.json').unlink()
        r = self.run_script('--apply')
        self.assertEqual(r.returncode, 1)
        self.assertIn('not applying the Ingress', r.stdout)
        self.assertNotIn('apply -f', self.calls())
        self.assertFalse((self.fix / 'applied.yaml').exists())

    def test_apply_then_verify(self):
        r = self.run_script('--apply', EKS_ALB_SCHEME='internal', EKS_ALB_KUBE_CONTEXT='ctx-a')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        applied = (self.fix / 'applied.yaml').read_text()
        self.assertIn('alb.ingress.kubernetes.io/scheme: internal', applied)
        self.assertIn(f'namespace: {NS}', applied)
        calls = self.calls()
        self.assertIn(f'kubectl --context ctx-a -n {NS} apply -f', calls)
        # Region from the ALB's DNS name.
        self.assertIn('--region us-west-2', calls)
        self.assertIn('PASS every backend has a target group and every target is healthy', r.stdout)

    # --verify: the target-health predicates --------------------------------
    def test_verify_all_healthy(self):
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.count('PASS target group'), 5)
        self.assertNotIn('apply', self.calls())

    def test_verify_empty_target_group_list_is_not_healthy(self):
        self.target_groups([])
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn('0 target group(s) for 5 backend(s)', r.stdout)
        self.assertIn('FAIL not every target is healthy after 0s', r.stdout)

    def test_verify_group_with_no_targets_is_not_healthy(self):
        self.health(TG_NAMES[0])
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'FAIL target group {TG_NAMES[0]}: no targets', r.stdout)

    def test_verify_every_target_must_be_exactly_healthy(self):
        for state in ('unhealthy', 'initial', 'draining', 'unused', 'unavailable', 'Healthy'):
            with self.subTest(state=state):
                for f in self.fix.glob('count-*'):
                    f.unlink()
                self.health(TG_NAMES[2], 'healthy', state)
                r = self.run_script('--verify')
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(f'FAIL target group {TG_NAMES[2]}: healthy {state}', r.stdout)

    def test_verify_each_backend_needs_its_own_group(self):
        # Two History Services share the k8s-relayeks-agentrel- prefix: one group is not enough.
        self.target_groups(TG_NAMES[:4])
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn('FAIL agent-relay-ingest-edge:80, agent-relay-read-api:80: 1 target group(s) for 2 backend(s)', r.stdout)
        # A group for another backend does not stand in for the control API's.
        self.target_groups(TG_NAMES[1:] + ['k8s-relayeks-relayweb-9999999999'])
        self.health('k8s-relayeks-relayweb-9999999999', 'healthy')
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn('FAIL relay-control:80: 0 target group(s) for 1 backend(s)', r.stdout)

    def test_verify_waits_until_healthy(self):
        self.health(TG_NAMES[1], 'initial', poll=1)
        self.health(TG_NAMES[1], 'unhealthy', 'healthy', poll=2)
        r = self.run_script('--verify', EKS_ALB_WAIT_SECONDS='60')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.count('  waiting: '), 2)
        self.assertIn(f'FAIL target group {TG_NAMES[1]}: initial', r.stdout)

    def test_verify_bounded_wait_for_the_alb_address(self):
        (self.fix / 'ingress-host').write_text('')
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'FAIL Ingress {NS}/agent-relay has no ALB address after 0s', r.stdout)
        self.assertNotIn('aws ', self.calls())

    def test_verify_unknown_load_balancer(self):
        self.write('lbs.json', {'LoadBalancers': []})
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'FAIL no load balancer named {HOST} in us-west-2 yet', r.stdout)

    def test_verify_aws_denied_fails(self):
        (self.fix / 'aws-denied').touch()
        r = self.run_script('--verify', AWS_REGION='eu-west-1')
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAIL can't list load balancers in eu-west-1", r.stdout)
        self.assertIn('AccessDenied', r.stdout)

    def test_verify_unrecognised_group_names_fall_back_to_count_and_health(self):
        names = [f'custom-tg-{i}' for i in range(5)]
        self.target_groups(names)
        for n in names:
            self.health(n, 'healthy')
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('WARN no target group is named k8s-<namespace>-<service>-', r.stdout)
        self.target_groups(names[:4])
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn('4 target group(s) for 5 backend(s)', r.stdout)

    # Options -----------------------------------------------------------------
    def test_print_mode_never_calls_kubectl_or_aws(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('kind: Ingress', r.stdout)
        self.assertEqual(self.calls(), '')

    def test_unknown_option(self):
        r = self.run_script('--wait')
        self.assertEqual(r.returncode, 2)
        self.assertIn('unknown option --wait', r.stderr)

    def test_bad_wait_seconds(self):
        r = self.run_script('--verify', EKS_ALB_WAIT_SECONDS='5m')
        self.assertEqual(r.returncode, 2)
        self.assertIn('whole seconds', r.stderr)


if __name__ == '__main__':
    unittest.main()
