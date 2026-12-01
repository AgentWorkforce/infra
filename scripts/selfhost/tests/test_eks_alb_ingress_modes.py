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
  "get ingressclass")
    f="$FIX/ingressclass-${args[2]}.json"
    [[ -f "$f" ]] || { echo "Error from server (Forbidden): ingressclasses.networking.k8s.io \"${args[2]}\" is forbidden" >&2; exit 1; }
    cat "$f" ;;
  "get ingressclassparams."*)
    f="$FIX/params-${args[2]}.json"
    [[ -f "$f" ]] || { echo "Error from server (NotFound): not found" >&2; exit 1; }
    cat "$f" ;;
  "get ingress") cat "$FIX/ingress-host" 2>/dev/null || true ;;
  "get targetgroupbindings."*)
    f="$FIX/${args[1]}.json"
    [[ -f "$f" ]] || { echo "error: the server doesn't have a resource type \"${args[1]}\"" >&2; exit 1; }
    cat "$f" ;;
  "apply -f") cp "${args[2]}" "$FIX/applied.yaml"; echo 'ingress.networking.k8s.io/agent-relay configured' ;;
  *) echo "unexpected kubectl $*" >&2; exit 3 ;;
esac
'''

AWS = r'''#!/usr/bin/env bash
printf 'aws %s\n' "$*" >> "$FIX/calls.log"
if [[ -e "$FIX/aws-stall-ignores-term" ]]; then
  # aws exits on TERM, but the credential helper it started ignores TERM: only KILL stops it.
  python3 -c 'import os, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); open(os.environ["FIX"] + "/helper.pid", "w").write(str(os.getpid())); time.sleep(30)' &
  while [[ ! -s "$FIX/helper.pid" ]]; do sleep 0.05; done
  trap 'exit 143' TERM
  wait
fi
if [[ -e "$FIX/aws-stall" ]]; then
  # A stalled credential helper: a child of aws that would outlive a kill of aws alone.
  sleep 30 &
  echo $! > "$FIX/helper.pid"
  wait
fi
if [[ -e "$FIX/aws-denied" ]]; then
  echo 'An error occurred (AccessDenied) when calling the DescribeLoadBalancers operation: not authorized' >&2; exit 254
fi
op="$2"; arn=""
prev=""; for a in "$@"; do [[ "$prev" == --target-group-arn ]] && arn="$a"; prev="$a"; done
case "$op" in
  describe-load-balancers) cat "$FIX/lbs.json" ;;
  describe-target-groups) cat "$FIX/tgs.json" ;;
  describe-tags)
    if [[ -e "$FIX/tags-denied" ]]; then echo 'An error occurred (AccessDenied) when calling the DescribeTags operation' >&2; exit 254; fi
    k="$(cat "$FIX/tag-calls" 2>/dev/null || echo 0)"; k=$((k + 1)); echo "$k" > "$FIX/tag-calls"
    printf '%s\n' "$@" | grep '^arn:' > "$FIX/tag-arns.$(printf '%04d' "$k")"
    python3 -c 'import json,sys; t=json.load(open(sys.argv[1])); print(json.dumps({"TagDescriptions":[{"ResourceArn":a,"Tags":[{"Key":"ingress.k8s.aws/resource","Value":t[a]},{"Key":"elbv2.k8s.aws/cluster","Value":"c"}] if a in t else []} for a in sys.argv[2:]]}))' "$FIX/tags.json" $(printf '%s\n' "$@" | grep '^arn:') ;;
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
        self.write('ingressclass-alb.json', {'kind': 'IngressClass', 'spec': {'controller': 'eks.amazonaws.com/alb'}})
        self.load_balancer(HOST, 'internet-facing')
        self.target_groups(TG_NAMES)
        self.tags({n: f'{NS}/agent-relay-{svc}:{port}' for n, (svc, port) in zip(TG_NAMES, BACKENDS)})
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
            {'TargetGroupName': n, 'TargetGroupArn': self.arn(n)} for n in names]})

    def load_balancer(self, host, scheme):
        self.write('lbs.json', {'LoadBalancers': [
            {'DNSName': 'other.us-west-2.elb.amazonaws.com', 'LoadBalancerArn': 'arn:other', 'Scheme': 'internal'},
            {'DNSName': host, 'LoadBalancerArn': LB_ARN, 'Scheme': scheme}]})

    @staticmethod
    def arn(name):
        return f'arn:aws:elasticloadbalancing:us-west-2:111111111111:targetgroup/{name}/abc'

    def tags(self, by_name):
        # {target group name: ingress.k8s.aws/resource value}
        self.write('tags.json', {self.arn(n): v for n, v in by_name.items()})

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

    def class_params(self, spec, api_group='eks.amazonaws.com'):
        self.write('ingressclass-alb.json', {'kind': 'IngressClass', 'spec': {
            'controller': 'eks.amazonaws.com/alb',
            'parameters': {'apiGroup': api_group, 'kind': 'IngressClassParams', 'name': 'alb-params'}}})
        self.write('params-alb-params.json', {'kind': 'IngressClassParams', 'spec': spec})

    def test_class_params_scheme_override_refuses_apply(self):
        self.class_params({'scheme': 'internet-facing'})
        r = self.run_script('--apply', EKS_ALB_SCHEME='internal')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('FAIL IngressClass alb sets scheme internet-facing in ingressclassparams.eks.amazonaws.com alb-params, '
                      'which overrides EKS_ALB_SCHEME=internal', r.stdout)
        self.assertNotIn('apply -f', self.calls())

    def test_class_params_cidr_override_fails_check(self):
        self.class_params({'inboundCIDRs': ['0.0.0.0/0']}, api_group='elbv2.k8s.aws')
        r = self.run_script('--check-backends', EKS_ALB_INBOUND_CIDRS='10.0.0.0/8')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('sets inbound CIDRs 0.0.0.0/0 in ingressclassparams.elbv2.k8s.aws alb-params', r.stdout)

    def test_class_params_that_agree_pass(self):
        self.class_params({'scheme': 'internal', 'inboundCIDRs': ['fd00::/8', '10.0.0.0/8'], 'group': {'name': 'g'}})
        r = self.run_script('--check-backends', EKS_ALB_SCHEME='internal', EKS_ALB_INBOUND_CIDRS='10.0.0.0/8,fd00::/8')
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn('PASS IngressClass alb params', r.stdout)
        self.class_params({'group': {'name': 'g'}})
        r = self.run_script('--check-backends', EKS_ALB_SCHEME='internal')
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_unreadable_ingress_class_warns(self):
        (self.fix / 'ingressclass-alb.json').unlink()
        r = self.run_script('--check-backends')
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("WARN can't read IngressClass alb", r.stdout)

    def test_apply_needs_the_aws_cli_before_writing(self):
        import shutil
        if shutil.which('aws', path='/usr/bin:/bin'):
            self.skipTest('an aws CLI in /usr/bin or /bin')
        only = self.fix / 'only'
        only.mkdir()
        (only / 'kubectl').symlink_to(self.fix / 'bin' / 'kubectl')
        (only / 'jq').symlink_to(shutil.which('jq'))
        r = self.run_script('--apply', PATH=f'{only}:/usr/bin:/bin')
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn('aws is required for --apply', r.stderr)
        self.assertEqual(self.calls(), '')

    # --apply -----------------------------------------------------------------
    def test_apply_refuses_with_a_missing_backend(self):
        (self.fix / 'svc-agent-relay-read-api.json').unlink()
        r = self.run_script('--apply')
        self.assertEqual(r.returncode, 1)
        self.assertIn('not applying the Ingress', r.stdout)
        self.assertNotIn('apply -f', self.calls())
        self.assertFalse((self.fix / 'applied.yaml').exists())

    def test_apply_then_verify(self):
        self.load_balancer(HOST, 'internal')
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
        self.assertIn('FAIL relay-control:80: no target group bound to this backend', r.stdout)
        self.assertIn('FAIL no target group on this ALB carries the controller tag', r.stdout)
        self.assertIn('FAIL not ready after 0s', r.stdout)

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

    def test_verify_each_backend_needs_its_own_tagged_group(self):
        # The controller tag names the exact Service and port: a missing read-API group fails
        # even though the ingest edge's group shares its k8s-relayeks-agentrel- name prefix.
        self.target_groups(TG_NAMES[:4])
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn('FAIL agent-relay-read-api:80: no target group bound to this backend', r.stdout)
        self.assertNotIn('WARN', r.stdout)

    def test_verify_renamed_backend_with_old_groups_is_not_ready(self):
        # A new ingest Service shares the old one's 8-character prefix; the old Service's healthy
        # groups must not count for it until the controller has made its own group.
        self.service('agent-relay-ingest-v2', 80)
        r = self.run_script('--apply', EKS_ALB_INGEST_SERVICE='agent-relay-ingest-v2')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('FAIL agent-relay-ingest-v2:80: no target group bound to this backend', r.stdout)
        # Once its group exists and is healthy, it passes.
        self.target_groups(TG_NAMES + ['k8s-relayeks-agentrel-6666666666'])
        self.tags({**{n: f'{NS}/agent-relay-{svc}:{port}' for n, (svc, port) in zip(TG_NAMES, BACKENDS)},
                   'k8s-relayeks-agentrel-6666666666': f'{NS}/agent-relay-agent-relay-ingest-v2:80'})
        self.health('k8s-relayeks-agentrel-6666666666', 'healthy')
        r = self.run_script('--verify', EKS_ALB_INGEST_SERVICE='agent-relay-ingest-v2')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_verify_tag_names_the_ingress_and_port(self):
        # A group for the same Service on another Ingress or port is not this backend's.
        tags = {n: f'{NS}/agent-relay-{svc}:{port}' for n, (svc, port) in zip(TG_NAMES, BACKENDS)}
        tags[TG_NAMES[0]] = f'{NS}/other-ingress-relay-control:80'
        self.tags(tags)
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn('FAIL relay-control:80: no target group bound to this backend', r.stdout)
        tags[TG_NAMES[0]] = f'{NS}/agent-relay-relay-control:8080'
        self.tags(tags)
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn('FAIL relay-control:80: no target group bound to this backend', r.stdout)

    def test_verify_ignores_untagged_groups_of_other_ingresses(self):
        self.target_groups(TG_NAMES + ['k8s-other-thing-7777777777'])
        self.health('k8s-other-thing-7777777777', 'unhealthy')
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_verify_untagged_groups_are_never_ready(self):
        # Without the controller tag or a TargetGroupBinding no group is tied to a backend:
        # names, prefixes and counts are not proof, even with every group healthy.
        self.tags({})
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('FAIL no target group on this ALB carries the controller tag', r.stdout)
        self.assertIn('FAIL relay-control:80: no target group bound to this backend', r.stdout)
        self.assertNotIn('PASS every backend', r.stdout)

    def test_verify_untagged_renamed_backend_does_not_pass_on_old_groups(self):
        # Review repro: untagged groups, a replacement ingest Service sharing the old one's
        # 8-character prefix, and only the old (healthy) groups on the ALB.
        self.tags({})
        self.service('agent-relay-ingest-v2', 80)
        r = self.run_script('--apply', EKS_ALB_INGEST_SERVICE='agent-relay-ingest-v2')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('FAIL agent-relay-ingest-v2:80: no target group bound to this backend', r.stdout)
        self.assertNotIn('PASS every backend', r.stdout)

    def tgbs(self, kind, by_name):
        # {target group name: (service, port)} as TargetGroupBindings of one API group.
        self.write(f'{kind}.json', {'items': [
            {'spec': {'targetGroupARN': self.arn(n), 'serviceRef': {'name': svc, 'port': port}}}
            for n, (svc, port) in by_name.items()]})

    def test_verify_target_group_bindings_tie_groups_to_backends(self):
        # EKS Auto Mode style: no controller tag, but a TargetGroupBinding per backend.
        self.tags({})
        self.tgbs('targetgroupbindings.eks.amazonaws.com', dict(zip(TG_NAMES, BACKENDS)))
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('PASS every backend has a target group and every target is healthy', r.stdout)
        # A binding for another port of the same Service is not this backend's.
        self.tgbs('targetgroupbindings.eks.amazonaws.com',
                  {**dict(zip(TG_NAMES, BACKENDS)), TG_NAMES[0]: ('relay-control', 8080)})
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('FAIL relay-control:80: no target group bound to this backend', r.stdout)
        # The old ingest Service's binding does not count for its replacement.
        self.tgbs('targetgroupbindings.elbv2.k8s.aws', dict(zip(TG_NAMES, BACKENDS)))
        (self.fix / 'targetgroupbindings.eks.amazonaws.com.json').unlink()
        self.service('agent-relay-ingest-v2', 80)
        r = self.run_script('--verify', EKS_ALB_INGEST_SERVICE='agent-relay-ingest-v2')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('FAIL agent-relay-ingest-v2:80: no target group bound to this backend', r.stdout)

    def test_verify_tags_unreadable_fails(self):
        (self.fix / 'tags-denied').touch()
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAIL can't read target group tags", r.stdout)

    def test_verify_tags_read_20_arns_at_a_time(self):
        names = TG_NAMES + [f'k8s-other-thing-{i:010d}' for i in range(20)]
        self.target_groups(names)
        for n in names[5:]:
            self.health(n, 'healthy')
        r = self.run_script('--verify')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        pages = sorted(self.fix.glob('tag-arns.*'))
        self.assertEqual([len(p.read_text().split()) for p in pages], [20, 5])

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
        self.assertIn(f'FAIL Ingress {NS}/agent-relay has no ALB address yet', r.stdout)
        self.assertIn('FAIL not ready after 0s', r.stdout)
        self.assertNotIn('aws ', self.calls())

    def test_verify_old_alb_with_another_scheme_is_not_ready(self):
        # After a scheme change the Ingress still shows the old, healthy internet-facing ALB.
        r = self.run_script('--verify', EKS_ALB_SCHEME='internal')
        self.assertEqual(r.returncode, 1)
        self.assertIn(f'FAIL load balancer {HOST} is internet-facing, not the requested internal', r.stdout)
        self.assertNotIn('PASS', r.stdout)

    def test_verify_follows_a_replaced_alb(self):
        # The address is read on every pass: the replacement ALB (new DNS name) is the one checked.
        new_host = 'internal-k8s-relayeks-agentrel-9999999999-1.us-west-2.elb.amazonaws.com'
        self.load_balancer(new_host, 'internal')
        hosts = self.fix / 'bin' / 'hosts.sh'
        (self.fix / 'ingress-host').write_text(HOST)
        kubectl = (self.fix / 'bin' / 'kubectl').read_text().replace(
            '"get ingress") cat "$FIX/ingress-host" 2>/dev/null || true ;;',
            '"get ingress") n="$(cat "$FIX/ing-n" 2>/dev/null || echo 0)"; n=$((n + 1)); echo "$n" > "$FIX/ing-n"; '
            'if (( n == 1 )); then cat "$FIX/ingress-host"; else printf %s ' + new_host + '; fi ;;')
        (self.fix / 'bin' / 'kubectl').write_text(kubectl)
        r = self.run_script('--verify', EKS_ALB_SCHEME='internal', EKS_ALB_WAIT_SECONDS='60')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f'FAIL no load balancer named {HOST}', r.stdout)
        self.assertIn(f'PASS ALB address {new_host} (internal)', r.stdout)
        self.assertFalse(hosts.exists())

    def test_verify_stalled_call_is_bounded_by_the_wait(self):
        import time
        (self.fix / 'aws-stall').touch()
        start = time.monotonic()
        r = self.run_script('--verify', EKS_ALB_WAIT_SECONDS='3', EKS_ALB_POLL_SECONDS='1')
        elapsed = time.monotonic() - start
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL can't list load balancers", r.stdout)
        self.assertIn('timed out after', r.stdout)
        self.assertLess(elapsed, 12, r.stdout)
        # The helper died with aws (the whole process group was killed).
        helper = (self.fix / 'helper.pid').read_text().strip()

        def alive():
            # Gone, or a zombie waiting to be reaped, is dead.
            state = subprocess.run(['ps', '-o', 'stat=', '-p', helper], capture_output=True, text=True).stdout.strip()
            return bool(state) and not state.startswith('Z')
        for _ in range(30):
            if not alive():
                break
            time.sleep(0.1)
        self.assertFalse(alive(), f'helper {helper} outlived the deadline')

    def test_helper_ignoring_term_still_gets_kill(self):
        # aws exits on the watchdog's TERM; its helper ignores TERM. The watchdog must still
        # send KILL to the whole group rather than be cancelled once aws has exited.
        import time
        (self.fix / 'aws-stall-ignores-term').touch()
        r = self.run_script('--verify', EKS_ALB_WAIT_SECONDS='1', EKS_ALB_POLL_SECONDS='1')
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn('timed out after', r.stdout)
        helper = (self.fix / 'helper.pid').read_text().strip()

        def alive():
            state = subprocess.run(['ps', '-o', 'stat=', '-p', helper], capture_output=True, text=True).stdout.strip()
            return bool(state) and not state.startswith('Z')
        # By the time the script has returned, the KILL has been sent; allow a moment to reap.
        for _ in range(20):
            if not alive():
                break
            time.sleep(0.1)
        try:
            self.assertFalse(alive(), f'helper {helper} ignored TERM and outlived the deadline')
        finally:
            if alive():
                os.kill(int(helper), 9)

    def test_no_stray_watchdog_sleeps(self):
        # Each bounded call that finishes early must take its watchdog's sleep with it.
        r = self.run_script('--verify', EKS_ALB_WAIT_SECONDS='4242')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        stray = subprocess.run(['pgrep', '-f', '^sleep 424[0-2]$'], capture_output=True, text=True).stdout.split()
        self.assertEqual(stray, [], 'watchdog sleeps outlived their calls')

    def test_other_failures_are_not_blamed_on_the_deadline(self):
        (self.fix / 'aws-denied').touch()
        r = self.run_script('--verify', EKS_ALB_WAIT_SECONDS='30')
        self.assertEqual(r.returncode, 1)
        self.assertNotIn('timed out', r.stdout)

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
