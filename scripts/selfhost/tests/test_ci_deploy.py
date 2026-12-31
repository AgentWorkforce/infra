"""scripts/selfhost/ci-deploy.sh and ci_deploy_plan.py, offline: helm, kubectl, aws and curl are fakes."""
import base64
import gzip
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

SELFHOST = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SELFHOST))
from ci_deploy_plan import compare, leaves, load_allow  # noqa: E402

CM = "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: cfg, namespace: ns}\ndata: {a: '1'}\n"
SECRET = "apiVersion: v1\nkind: Secret\nmetadata: {name: s, namespace: ns}\ndata: {pw: TElWRVBX}\n"
DEPLOY = "apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: web, namespace: ns}\nspec: {replicas: 1}\n"


def live_dir(d, values, manifest, hooks=""):
    Path(d, "values.json").write_text(json.dumps(values))
    Path(d, "manifest.yaml").write_text(manifest)
    Path(d, "hooks.yaml").write_text(hooks)
    return d


class CompareTest(unittest.TestCase):
    def test_identical_is_no_change(self):
        with tempfile.TemporaryDirectory() as d:
            live = live_dir(d, {"a": {"b": 1}}, CM + "---\n" + DEPLOY)
            s, diff = compare("r", live, {"config": {"a": {"b": 1}}, "manifest": DEPLOY + "---\n" + CM}, set(), set())
        self.assertTrue(s["no_changes"])
        self.assertEqual(diff, "")

    def test_dropped_value_and_resource_are_refused(self):
        with tempfile.TemporaryDirectory() as d:
            live = live_dir(d, {"feature": {"on": True, "url": "x"}, "keep": 1}, CM + "---\n" + DEPLOY)
            s, _ = compare("r", live, {"config": {"keep": 1}, "manifest": DEPLOY}, set(), set())
        self.assertEqual(s["refused"]["values"], ["feature.on", "feature.url"])
        self.assertEqual(s["refused"]["resources"], ["ConfigMap/ns/cfg"])

    def test_allowlist_covers_subtree(self):
        with tempfile.TemporaryDirectory() as d:
            live = live_dir(d, {"feature": {"on": True, "url": "x"}}, CM)
            s, _ = compare("r", live, {"config": {}, "manifest": ""}, {"feature"}, {"ConfigMap/ns/cfg"})
        self.assertEqual(s["refused"], {"values": [], "resources": []})
        self.assertEqual(s["values"]["dropped"], ["feature.on", "feature.url"])

    def test_secret_data_and_secret_values_never_in_diff(self):
        with tempfile.TemporaryDirectory() as d:
            live = live_dir(d, {"db": {"password": "LIVEPW"}}, SECRET)
            new_secret = SECRET.replace("TElWRVBX", "TkVXUFc=")
            s, diff = compare("r", live, {"config": {"db": {"password": "NEWPW"}}, "manifest": new_secret}, set(), set())
        self.assertEqual(s["resources"]["changed"], ["Secret/ns/s"])
        for v in ("LIVEPW", "NEWPW", "TElWRVBX", "TkVXUFc="):
            self.assertNotIn(v, diff)
        self.assertIn("sha256:", diff)

    def test_null_to_absent_is_a_change(self):
        with tempfile.TemporaryDirectory() as d:
            live = live_dir(d, {"keep": 1, "a": None}, DEPLOY)
            s, _ = compare("r", live, {"config": {"keep": 1}, "manifest": DEPLOY}, {"a"}, set())
        self.assertFalse(s["no_changes"])

    def test_nested_and_list_secrets_are_digests(self):
        with tempfile.TemporaryDirectory() as d:
            live = live_dir(d, {"dbPassword": {"value": "PW1"}, "credentials": {"database": {"url": "URL1"}},
                                "extraEnv": [{"name": "DB_PASSWORD", "value": "PW2"}], "image": {"tag": "v1"}}, DEPLOY)
            _, diff = compare("r", live, {"config": {"image": {"tag": "v2"}}, "manifest": DEPLOY},
                              {"dbPassword", "credentials", "extraEnv"}, set())
        for v in ("PW1", "URL1", "PW2"):
            self.assertNotIn(v, diff)
        self.assertIn('value image.tag: "v1" -> "v2"', diff)

    def test_hooks_count_as_resources(self):
        job = "apiVersion: batch/v1\nkind: Job\nmetadata: {name: migrate, namespace: ns}\n"
        with tempfile.TemporaryDirectory() as d:
            live = live_dir(d, {}, DEPLOY, hooks=job)
            s, _ = compare("r", live, {"config": {}, "manifest": DEPLOY, "hooks": [{"manifest": job}]}, set(), set())
        self.assertTrue(s["no_changes"])

    def test_new_release(self):
        with tempfile.TemporaryDirectory() as d:
            s, _ = compare("r", d, {"config": {"a": 1}, "manifest": DEPLOY}, set(), set())
        self.assertFalse(s["exists"])
        self.assertEqual(s["resources"]["added"], ["Deployment/ns/web"])

    def test_leaves_and_allow_file(self):
        self.assertEqual(leaves({"a": {"b": [1, 2], "c": {}}}), {("a", "b"): [1, 2], ("a", "c"): {}})
        self.assertNotEqual(leaves({"a": {"b": 1}}), leaves({"a.b": 1}))
        with tempfile.TemporaryDirectory() as d:
            f = Path(d, "allow")
            f.write_text("# reviewed\nvalue r a.b\nresource r ConfigMap/ns/cfg\nvalue other x\n")
            self.assertEqual(load_allow(f, "r"), ({"a.b"}, {"ConfigMap/ns/cfg"}))
            f.write_text("bogus line\n")
            with self.assertRaises(SystemExit):
                load_allow(f, "r")


FAKE_HELM = r"""#!/usr/bin/env bash
# Fake helm: release state lives in $FAKE/state.json {revision, values, manifest}; $FAKE/render.json is what the
# chart renders now.
echo "helm $*" >> "$FAKE/log"
st="$FAKE/state.json"
case "$1" in
  repo) [ -n "${FAKE_REPO_ADD_FAIL:-}" ] && { echo "Error: repo unreachable" >&2; exit 1; }; exit 0 ;;
  dependency) exit 0 ;;
  status)
    sleep "${FAKE_SLOW_STATUS:-0}"
    [ -n "${FAKE_STATUS_ERROR:-}" ] && { echo "Error: $FAKE_STATUS_ERROR" >&2; exit 1; }
    if [ -n "${FAKE_STATUS_ERROR_FROM:-}" ]; then  # fail from the Nth status call (0-based) on, e.g. only after the plan
      n=$(cat "$FAKE/status-calls" 2>/dev/null || echo 0); echo $((n + 1)) > "$FAKE/status-calls"
      [ "$n" -ge "$FAKE_STATUS_ERROR_FROM" ] && { echo "Error: Kubernetes cluster unreachable" >&2; exit 1; }
    fi
    [ -f "$st" ] || { echo "Error: release: not found" >&2; exit 1; }
    jq '{name: "agent-relay", version: .revision, info: {status: "deployed"}, chart: {metadata: {name: "agent-relay", version: "1.0.0", appVersion: "1"}}}' "$st" ;;
  get)
    # FAKE_KILL_PLAN_RELEASE=<r>: kill the plan worker reading that release, so it leaves no exit code.
    [ "$2" = values ] && [ "${FAKE_KILL_PLAN_RELEASE:-}" = "$3" ] && { kill -9 "$PPID"; exit 1; }
    case "$2" in values) jq .values "$st" ;; manifest) jq -r .manifest "$st" ;; hooks) echo "" ;; esac ;;
  upgrade)
    if [[ " $* " == *" --dry-run=server "* ]]; then
      # FAKE_SLOW_RELEASE renders that release 1s late; FAKE_RENDER_FAIL_RELEASE fails its render.
      [ "${FAKE_SLOW_RELEASE:-}" = "$3" ] && sleep "${FAKE_SLOW_RENDER_SECONDS:-1}"
      [ "${FAKE_RENDER_FAIL_RELEASE:-}" = "$3" ] && { echo "Error: render of $3 failed" >&2; exit 1; }
      echo "$3" >> "$FAKE/rendered"  # finish order
      jq '{config: .values, manifest: .manifest, hooks: []}' "$FAKE/render.json"; exit 0
    fi
    [ "${FAKE_UPGRADE_FAIL:-0}" = 1 ] && { echo "${FAKE_UPGRADE_OUTPUT:-upgrade failed}"; exit 1; }
    jq --slurpfile r "$FAKE/render.json" '.revision += 1 | .values = $r[0].values | .manifest = $r[0].manifest' "$st" > "$st.new" && mv "$st.new" "$st" ;;
  rollback) jq --arg v "$3" '.revision += 1' "$st" > "$st.new" && mv "$st.new" "$st" ;;
  history) [ -n "${FAKE_HISTORY_FAIL:-}" ] && { echo "Error: history unavailable" >&2; exit 1; }
    if [ -f "$FAKE/history.json" ]; then cat "$FAKE/history.json"; else jq '[{revision: .revision, status: "deployed", description: "Upgrade complete"}]' "$st"; fi ;;
esac
"""

FAKE_KUBECTL = r"""#!/usr/bin/env bash
echo "kubectl $*" >> "$FAKE/log"
case "$*" in
  *"--ignore-not-found"*)
    # get <kind> <name> -n <ns> -o json --ignore-not-found: $FAKE/objects/<kind lowercased>-<name>.json, or nothing
    f="$FAKE/objects/$(printf %s "$2" | tr '[:upper:]' '[:lower:]')-$3.json"; [ -f "$f" ] && cat "$f"; exit 0 ;;
  *"delete job"*) rm -f "$FAKE/objects/job-$3.json" ;;
  *"get jobs"*)
    n=$(cat "$FAKE/jobs-calls" 2>/dev/null || echo 0); echo $((n + 1)) > "$FAKE/jobs-calls"
    f="$FAKE/jobs-$n.json"; [ -f "$f" ] || f="$FAKE/jobs.json"; [ -f "$f" ] && cat "$f" || echo '{"items": []}' ;;
  *"get pods -l job-name"*)
    # Job pods: $FAKE/job-pods.json, or one pod per Job in the jobs*.json files; FAKE_JOB_PODS_FAIL fails the list.
    [ -n "${FAKE_JOB_PODS_FAIL:-}" ] && { echo "error: pods unavailable" >&2; exit 1; }
    if [ -f "$FAKE/job-pods.json" ]; then cat "$FAKE/job-pods.json"
    elif compgen -G "$FAKE/jobs*.json" >/dev/null; then
      jq -s '{items: [.[].items[] | {metadata: {name: (.metadata.name + "-x"), labels: {"job-name": .metadata.name}}}]}' "$FAKE"/jobs*.json
    else echo '{"items": []}'; fi ;;
  *"logs job/"*) [ -f "$FAKE/logs-fail" ] && { echo "error: logs unavailable" >&2; exit 1; }
    printf 'applied 0049_x\n{"applied":["0074_exchange_tokens.sql"]}\nconnecting postgresql://u:JOBSECRET@h/db\nDB_PASSWORD=JOBPW2\nDB_PASSWORD = JOBPW3\ntoken : JOBPW4\n"secret": "JOBPW5"\nmigrations done, exit 0\n' ;;
  *"get pods"*) echo '{"items": [{"metadata": {"name": "web-1"}, "status": {"phase": "Running", "conditions": [{"type": "Ready", "status": "True"}], "containerStatuses": [{"restartCount": 2, "imageID": "img@sha256:abc"}]}}]}' ;;
  *"get secrets -l owner=helm"*)
    [ -f "$FAKE/helm-secrets.json" ] && cat "$FAKE/helm-secrets.json" || echo '{"items": []}' ;;
  *" replace -f -"*) [ -n "${FAKE_REPLACE_FAIL:-}" ] && { echo "error: replace refused" >&2; exit 1; }; cat > "$FAKE/replaced.json" ;;
  *"rollout status"*|*" wait --for="*)
    for o in ${FAKE_NOT_READY:-}; do [[ " $* " == *" $o "* ]] && { echo "error: timed out waiting for $o"; exit 1; }; done ;;
  *"loadBalancer.ingress"*)
    for o in ${FAKE_NOT_READY:-}; do [[ " $* " == *" $o "* ]] && exit 0; done; echo '{"hostname": "lb.example"}' ;;
  *" get deployment/"*|*" get statefulset/"*|*" get daemonset/"*)
    case "$*" in *daemonset/*) echo '{"kind": "DaemonSet", "status": {"desiredNumberScheduled": 3}}' ;;
      *) echo '{"kind": "Deployment", "spec": {"replicas": 2}, "status": {}}' ;; esac ;;
  *"get deploy,statefulset"*) echo '{"items": [{"kind": "Deployment", "metadata": {"name": "web"}, "spec": {"template": {"spec": {"containers": [{"image": "img:1"}]}}}}]}' ;;
  *"apply --server-side --field-manager=ci-deploy-secret-"*)
    # FAKE_APPLY_FAIL=<key> fails that key's write; FAKE_APPLY_SLEEP holds each write so overlapping ones are
    # counted: every write appends how many writes were in flight when it started to $FAKE/inflight-max.
    m=$(echo "$*" | grep -o 'field-manager=[^ ]*')
    mkdir -p "$FAKE/inflight"; : > "$FAKE/inflight/$$"; ls "$FAKE/inflight" | wc -l >> "$FAKE/inflight-max"
    sleep "${FAKE_APPLY_SLEEP:-0}"
    doc=$(cat); rm -f "$FAKE/inflight/$$"
    [ -n "${FAKE_APPLY_FAIL:-}" ] && [ "$m" = "field-manager=ci-deploy-secret-$FAKE_APPLY_FAIL" ] && { echo "error: apply refused" >&2; exit 1; }
    # FAKE_APPLY_KILL=<key>: kill the worker that writes it, so it leaves no marker of any kind.
    [ -n "${FAKE_APPLY_KILL:-}" ] && [ "$m" = "field-manager=ci-deploy-secret-$FAKE_APPLY_KILL" ] && { kill -9 "$PPID"; exit 0; }
    # One line per document, written by one jq write, so documents written at once never interleave.
    echo "$m" >> "$FAKE/managers"; jq -c . <<<"$doc" >> "$FAKE/applied-secrets" ;;
  *"get configmap"*) jq -n '{data: {"ca.crt": "-----BEGIN CERTIFICATE-----\nX\n-----END CERTIFICATE-----\n"}}' ;;
  *"get secret"*) echo '{"data": {"url": "cG9zdGdyZXNxbDovL3U6U0VDUkVUUFdAaC9kYg=="}}' ;;
  *) exit 0 ;;
esac
"""

FAKE_AWS = r"""#!/usr/bin/env bash
echo "aws $*" >> "$FAKE/log"
[ "$1 $2" = "s3 cp" ] && cat > /dev/null
if [ "$1" = secretsmanager ]; then
  case "$2" in
    get-secret-value)
      # FAKE_SM_FAIL=<source> fails its read (not a missing secret); FAKE_SM_SLEEP delays every read.
      [ "${FAKE_SM_FAIL:-}" = "$4" ] && { echo "An error occurred (AccessDeniedException)" >&2; exit 254; }
      # FAKE_SM_KILL=<source>: kill the read worker, so it leaves no marker. A readback-fail-<source> marker (from
      # create-secret with FAKE_SM_READBACK_FAIL) fails the read after a create.
      [ "${FAKE_SM_KILL:-}" = "$4" ] && { kill -9 "$PPID"; exit 1; }
      [ -f "$FAKE/readback-fail-$(printf %s "$4" | tr / _)" ] && { echo "An error occurred (InternalServiceError)" >&2; exit 254; }
      sleep "${FAKE_SM_SLEEP:-0}"
      f="$FAKE/sm-$(printf %s "$4" | tr / _)"
      [ -f "$f" ] || { echo "An error occurred (ResourceNotFoundException)" >&2; exit 254; }
      jq -Rs '{SecretString: .}' < "$f" ;;
    create-secret)
      # A real create fails when the secret exists: generating it twice would be caught.
      [ -f "$FAKE/sm-$(printf %s "$4" | tr / _)" ] && { echo "An error occurred (ResourceExistsException)" >&2; exit 254; }
      [ -n "${FAKE_SM_CREATE_FAIL:-}" ] && { echo "An error occurred (AccessDeniedException) creating" >&2; exit 254; }
      [ -n "${FAKE_SM_READBACK_FAIL:-}" ] && : > "$FAKE/readback-fail-$(printf %s "$4" | tr / _)"
      for a in "$@"; do case "$a" in file://*) cp "${a#file://}" "$FAKE/sm-$(printf %s "$4" | tr / _)" ;; esac; done ;;
  esac
fi
exit 0
"""

# RDS for the snapshot pruning: describe-db-snapshots pages are $FAKE/rds-page-<marker>.json (the first page is
# rds-page-0.json), tags are $FAKE/rds-tags-<id>.json; FAKE_TAGS_FAIL, FAKE_LIST_FAIL, FAKE_CREATE_FAIL and
# FAKE_DELETE_FAIL (snapshot ids) make those calls fail; FAKE_LIST_FAIL_MARKER fails the listing of that page only,
# FAKE_TAGS_FAIL_ID the tag read of that snapshot only.
FAKE_AWS_RDS = FAKE_AWS.replace('if [ "$1" = secretsmanager', r'''if [ "$1" = rds ]; then
  case "$2" in
    describe-db-snapshots)
      [ -n "${FAKE_LIST_FAIL:-}" ] && { echo "An error occurred (AccessDenied) when calling DescribeDBSnapshots" >&2; exit 254; }
      m=0; prev=""; for a in "$@"; do [ "$prev" = --marker ] && m=$a; prev=$a; done
      [ -n "${FAKE_LIST_FAIL_MARKER:-}" ] && [ "$m" = "$FAKE_LIST_FAIL_MARKER" ] &&
        { echo "An error occurred (Throttling) when calling DescribeDBSnapshots" >&2; exit 254; }
      f="$FAKE/rds-page-$m.json"; if [ -f "$f" ]; then cat "$f"; else echo '{"DBSnapshots": []}'; fi ;;
    list-tags-for-resource)
      [ -n "${FAKE_TAGS_FAIL:-}" ] && { echo "An error occurred (AccessDenied) when calling ListTagsForResource" >&2; exit 254; }
      [ -n "${FAKE_TAGS_FAIL_ID:-}" ] && [ "${4##*:}" = "$FAKE_TAGS_FAIL_ID" ] &&
        { echo "An error occurred (Throttling) when calling ListTagsForResource" >&2; exit 254; }
      f="$FAKE/rds-tags-${4##*:}.json"; if [ -f "$f" ]; then cat "$f"; else echo '{"TagList": []}'; fi ;;
    delete-db-snapshot)
      for x in ${FAKE_DELETE_FAIL:-}; do
        [ "$4" = "$x" ] && { echo "An error occurred (InvalidDBSnapshotState) deleting $4" >&2; exit 254; }
      done
      echo "$4" >> "$FAKE/rds-deleted" ;;
    create-db-snapshot)
      [ -n "${FAKE_CREATE_FAIL:-}" ] && { echo "An error occurred (SnapshotQuotaExceeded)" >&2; exit 254; } ;;
  esac
  exit 0
fi
if [ "$1" = secretsmanager''')

FAKE_PG_DUMP = r"""#!/usr/bin/env bash
echo "pg_dump called ca=${PGSSLROOTCERT:+set}" >> "$FAKE/log"
if [ -n "${PGSSLROOTCERT:-}" ] && [ "$(cat "$PGSSLROOTCERT")" = "$(printf -- '-----BEGIN CERTIFICATE-----\nX\n-----END CERTIFICATE-----')" ]; then echo "ca file ok" >> "$FAKE/log"; fi
for a in "$@"; do case "$a" in *options=-c%20statement_timeout%3D0*) echo "options kept" >> "$FAKE/log" ;; esac; case "$a" in --dbname=*) case "$a" in *sslrootcert=/pod/*) echo "url keeps pod ca" >> "$FAKE/log" ;; *sslrootcert=*) echo "url ca rewritten" >> "$FAKE/log" ;; esac ;; esac; done
echo DUMP
"""


class ScriptTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = Path(self.tmp.name)
        self.fake, self.bundle, self.bin = t / "fake", t / "bundle", t / "bin"
        for d in (self.fake, self.bin, self.bundle / "env", self.bundle / "infra/charts/c", self.bundle / "infra/scripts"):
            d.mkdir(parents=True)
        (self.bundle / "infra/scripts/selfhost").symlink_to(SELFHOST)
        (self.bundle / "infra/charts/c/Chart.yaml").write_text("apiVersion: v2\nname: c\nversion: 1.0.0\n")
        (self.bundle / "env/values.yaml").write_text("a: 1\n")
        for name, body in (("helm", FAKE_HELM), ("kubectl", FAKE_KUBECTL), ("aws", FAKE_AWS), ("pg_dump", FAKE_PG_DUMP),
                           ("curl", "#!/bin/sh\necho \"curl $*\" >> \"$FAKE/log\"\nprintf %s \"${FAKE_HTTP:-200}\"\n")):
            p = self.bin / name
            p.write_text(body)
            p.chmod(0o755)
        self.config({"type": "none"})
        self.state({"a": 1}, DEPLOY)
        self.render({"a": 1}, DEPLOY)

    def tearDown(self):
        self.tmp.cleanup()

    def config(self, snapshot, **release):
        (self.bundle / "env/deploy.json").write_text(json.dumps({
            "environment": "test",
            "releases": [{"name": "agent-relay", "namespace": "ns", "chart": "infra/charts/c",
                          "values": ["env/values.yaml"], "timeout": "5m", **release}],
            "snapshot": snapshot, "health": ["https://example.test/readyz"]}))

    def state(self, values, manifest, revision=7):
        (self.fake / "state.json").write_text(json.dumps({"revision": revision, "values": values, "manifest": manifest}))

    def render(self, values, manifest):
        (self.fake / "render.json").write_text(json.dumps({"values": values, "manifest": manifest}))

    def run_script(self, mode, **env):
        report = Path(self.tmp.name) / f"report-{mode}"
        e = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "FAKE": str(self.fake),
             "REPORT_DIR": str(report), "RUN_ID": "123-1", "POLL_SECONDS": "0", "CI_DEPLOY_BUCKET": "bkt", **env}
        p = subprocess.run(["bash", str(SELFHOST / "ci-deploy.sh"), mode, str(self.bundle)],
                           capture_output=True, text=True, env=e)
        return p, report

    def log(self):
        return (self.fake / "log").read_text()

    def exclusive(self, *, ready=True, locked=False):
        self.config({"type": "rds", "instance": "test"})
        path = self.bundle / "env/deploy.json"
        cfg = json.loads(path.read_text())
        cfg.update(controlCutover=dict(release="agent-relay", fromRevision=7, owner="operator", seconds=90,
                                       deployment="web", previousJob="web-migrate-old"),
                   health=["https://api.test/cloud/api/health", "https://app.test/cloud/api/health"])
        path.write_text(json.dumps(cfg))

        def workload(kind, name, container, digest):
            annotations = {"meta.helm.sh/release-name": "agent-relay"}
            spec = dict(template=dict(spec=dict(containers=[dict(name=container, image="repo@sha256:" + digest*64)])))
            return dict(apiVersion="apps/v1" if kind == "Deployment" else "batch/v1", kind=kind, spec=spec,
                        metadata=dict(name=name, namespace="ns", annotations=annotations))

        target = workload("Deployment", "web", "api", "b")
        target["spec"].update(replicas=1, selector={"matchLabels": {"component": "api"}})
        job = workload("Job", "web-migrate-new", "migrate", "b")
        self.render({"a": 2}, json.dumps(target) + "\n---\n" + json.dumps(job))
        previous = workload("Job", "web-migrate-old", "migrate", "a")
        previous.update(status=dict(conditions=[dict(type="Complete", status="True")]))
        (self.fake / "previous").write_text(json.dumps(previous))
        target["metadata"].update(generation=1, uid="uid", resourceVersion="5")
        if locked:
            target["metadata"]["annotations"]["agentrelay.com/control-cutover"] = "other"
        target.update(status=dict(observedGeneration=1, replicas=1, updatedReplicas=1, readyReplicas=1))
        (self.fake / "after").write_text(json.dumps(target))
        target["spec"]["replicas"] = int(ready)
        (self.fake / "before").write_text(json.dumps(target).replace("b"*64, "a"*64))
        fake = r'''
  *"get deployment/web"*)
    file=before
    [ "$(jq .revision "$FAKE/state.json")" = 8 ] && file=after
    jq -s '.[0] * (.[1] // {}) | if .metadata.annotations["agentrelay.com/control-cutover"] and
        .spec.template.spec.containers[0].image == ("repo@sha256:" + "a"*64) then .spec.replicas=0 else . end' \
        "$FAKE/$file" "$FAKE/patch" ;;
  *"patch deployment/web"*)
    [ "$FAULT" = conflict ] && exit 1
    printf %s "${!#}" > "$FAKE/patch" ;;
  *"get endpoints/web"*)
    [ "$FAULT" = empty ] && { echo '{}'; exit; }
    echo '{"subsets":[{"addresses":[{"ip":"1.2.3.4"}]}]}' ;;
  *"get pods -l component=api"*) echo '{"items":[]}' ;;
  *"get job/web-migrate-old"*) cat "$FAKE/previous" ;;
  *"create -f -"*) jq '.metadata.uid="job-id"' | tee "$FAKE/created" ;;
  *"get job/web-migrate-new"*)
    [ "$FAULT" = cancel ] && { kill -TERM "$PPID"; exit 1; }
    state=Complete; [ "$FAULT" = failed ] && state=Failed
    jq --arg s "$state" '.status={conditions:[{type:$s,status:"True"}]}' "$FAKE/created" ;;
'''
        (self.fake / "patch").write_text("{}")
        (self.bin / "kubectl").write_text(FAKE_KUBECTL.replace('case "$*" in', 'case "$*" in' + fake))
        (self.bin / "aws").write_text(FAKE_AWS.replace('if [ "$1" = secretsmanager', '''
if [ "$2" = wait ]; then
  sleep 0.1
  [ "$FAULT" = backup ] && exit 1
  echo snapshot-ready >> "$FAKE/log"
fi
if [ "$1" = secretsmanager'''))

    def test_exclusive_waits_for_snapshot_then_migration_then_api(self):
        self.exclusive()
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        log = self.log()
        indexes = [log.index(s) for s in ("snapshot-ready", "patch deployment/web", "get pods -l component=api",
                                          "create -f -", "get job/web-migrate-new", "--wait --timeout")]
        self.assertEqual(indexes, sorted(indexes))
        self.assertGreater(log.rindex("get endpoints/web"), indexes[-1])
        self.assertGreater(log.rindex("https://app.test/cloud/api/health"), indexes[-1])
        self.assertIn('"phase": "verified"', p.stderr)
        self.assertIn("Exclusive Control", (report / "plan.md").read_text())

    def test_exclusive_refuses_early_drain_backup_failure_and_conflict(self):
        for fault in ("down", "locked", "empty", "backup", "conflict", "503"):
            with self.subTest(fault=fault):
                self.exclusive(ready=fault != "down", locked=fault == "locked")
                (self.fake / "log").write_text("")
                p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAULT=fault,
                                       FAKE_HTTP="503" if fault == "503" else "200")
                self.assertNotEqual(p.returncode, 0)
                if fault != "conflict":
                    self.assertNotIn("patch deployment/web", self.log())
                self.assertNotIn("create -f -", self.log())
                self.assertNotIn("--wait --timeout", self.log())

    def test_exclusive_failed_or_cancelled_migration_fences_old_writers(self):
        for fault in ("failed", "cancel"):
            with self.subTest(fault=fault):
                self.exclusive()
                p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAULT=fault)
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("migrating", (self.fake / "patch").read_text())
                self.assertNotIn("--wait --timeout", self.log())
                self.assertNotIn("helm rollback", self.log())

    def test_exclusive_post_sync_helm_rejection_and_drift(self):
        for fault in ("credential", "job", "image"):
            with self.subTest(fault=fault):
                self.exclusive()
                cfg = self.bundle / "env/deploy.json"
                cfg.write_text(json.dumps(dict(json.loads(cfg.read_text()), secrets=[
                    dict(source="test", targets=[dict(namespace="ns", name="api", key="pw")])])))
                (self.fake / "sm-test").write_text("SECRET")
                (self.fake / "log").write_text("")
                (self.fake / "applied-secrets").unlink(missing_ok=True)
                fake = r'''
    if [ -f "$FAKE/applied-secrets" ] && [[ "$*" == *"--dry-run=server"* ]]; then
      case "$FAULT" in
        credential) echo SECRET >&2; exit 1 ;;
        job) jq '.manifest |= sub("web-migrate-new";"web-migrate-drift")' "$FAKE/render.json" ;;
        image) jq '.manifest |= sub("sha256:bb";"sha256:aa")' "$FAKE/render.json" ;;
      esac
      exit 0
    fi
'''
                (self.bin / "helm").write_text(FAKE_HELM.replace("  upgrade)", "  upgrade)" + fake))
                p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAULT=fault)
                self.assertNotEqual(p.returncode, 0)
                self.assertGreater(self.log().rindex("--dry-run=server -o json"),
                                   self.log().index("apply --server-side"))
                self.assertNotIn("patch deployment/web", self.log())
                self.assertNotIn("SECRET", p.stderr)
                self.assertIn("validation failed" if fault == "credential" else "changed after secret sync", p.stderr)

    def test_exclusive_helm_timeout_filtered_report(self):
        self.exclusive()
        fake = FAKE_HELM.replace('echo "${FAKE_UPGRADE_OUTPUT:-upgrade failed}"',
                                 'echo "NOTES SECRET"; echo "context deadline exceeded: SECRET" >&2')
        (self.bin / "helm").write_text(fake)
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_UPGRADE_FAIL="1")
        self.assertNotEqual(p.returncode, 0)
        log = (report / "helm-agent-relay.txt").read_text()
        self.assertIn("context deadline exceeded", log)
        self.assertIn("context deadline exceeded", p.stderr)
        self.assertNotIn("SECRET", log + p.stderr)
        self.assertLessEqual(int(re.search(r"--wait --timeout (\d+)s", self.log())[1]), 70)
        self.assertIn("upgrading", (self.fake / "patch").read_text())

    def test_exclusive_helm_cleanup_budget(self):
        from unittest.mock import patch
        from ci_control_cutover import helm_upgrade
        log = self.fake / "helm.txt"
        with patch("ci_control_cutover.time.monotonic", return_value=100), patch("subprocess.Popen") as start:
            with self.assertRaisesRegex(RuntimeError, "insufficient"):
                helm_upgrade(["helm"], 120, log)
            start.assert_not_called()
            proc = start.return_value.__enter__.return_value
            proc.communicate.side_effect = [subprocess.TimeoutExpired("helm", 50), (None, b"")]
            with self.assertRaisesRegex(RuntimeError, "pending-upgrade"):
                helm_upgrade(["helm"], 160, log)
            proc.terminate.assert_called_once()
            proc.kill.assert_not_called()
            self.assertEqual([c.kwargs["timeout"] for c in proc.communicate.call_args_list], [50, 10])
            proc.communicate.side_effect = subprocess.TimeoutExpired("helm", 10)
            with self.assertRaisesRegex(RuntimeError, "forced stop"):
                helm_upgrade(["helm"], 160, log)
            proc.kill.assert_called_once()

    def test_plan_no_changes(self):
        p, report = self.run_script("plan")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual((report / "revisions").read_text().strip(), "agent-relay=7")
        self.assertEqual(json.loads((report / "changes.json").read_text()), {"agent-relay": False})
        self.assertIn("| agent-relay | 7 | none |", (report / "plan.md").read_text())
        self.assertFalse(list(report.rglob("manifest.yaml")))  # live copies removed

    def three_releases(self):
        # Three releases; b and c share chart d, which has a local dependency on chart c.
        for name, dep in (("d", "c"),):
            chart = self.bundle / f"infra/charts/{name}"
            chart.mkdir()
            (chart / "Chart.yaml").write_text(f"apiVersion: v2\nname: {name}\nversion: 1.0.0\n"
                                              f"dependencies: [{{name: {dep}, repository: 'file://../{dep}'}}]\n")
        cfg = json.loads((self.bundle / "env/deploy.json").read_text())
        base = cfg["releases"][0]
        cfg["releases"] = [dict(base, name="r1"), dict(base, name="r2", chart="infra/charts/d"),
                           dict(base, name="r3", chart="infra/charts/d")]
        (self.bundle / "env/deploy.json").write_text(json.dumps(cfg))

    def test_plan_builds_dependencies_in_turn_then_plans_releases_in_parallel_in_order(self):
        self.three_releases()
        p, report = self.run_script("plan", FAKE_SLOW_RELEASE="r1")  # r1 finishes last
        self.assertEqual(p.returncode, 0, p.stderr)
        log = self.log().splitlines()
        deps = [i for i, l in enumerate(log) if l.startswith("helm dependency build")]
        renders = [i for i, l in enumerate(log) if "--dry-run=server" in l]
        self.assertEqual([log[i].split("/")[-1] for i in deps], ["c", "d"])  # each chart once, its dependency first
        self.assertLess(max(deps), min(renders))  # every build before any render
        self.assertEqual((report / "revisions").read_text().split(), ["r1=7", "r2=7", "r3=7"])
        rows = [l.split("|")[1].strip() for l in (report / "plan.md").read_text().splitlines() if l.startswith("| r")]
        self.assertEqual(rows, ["r1", "r2", "r3"])
        self.assertEqual([l.split(":")[0] for l in p.stdout.splitlines()], ["r1", "r2", "r3"])  # output in release order
        planned = [l.split()[-1] for l in (report / "log.txt").read_text().splitlines() if " plan r" in l]
        self.assertEqual(planned, ["r1", "r2", "r3"])
        # r1 finished rendering last (it started first): the plans ran at the same time
        self.assertEqual((self.fake / "rendered").read_text().split()[-1], "r1")

    def test_a_refused_drop_in_any_release_still_exits_3_with_every_row(self):
        self.three_releases()
        self.state({"a": 1, "feature": {"on": True}}, DEPLOY)
        (self.bundle / "env/allow-drop.txt").write_text("value r1 feature\nvalue r3 feature\n")
        p, report = self.run_script("plan", FAKE_SLOW_RELEASE="r3")
        self.assertEqual(p.returncode, 3, p.stderr)
        rows = [l for l in (report / "plan.md").read_text().splitlines() if l.startswith("| r")]
        self.assertEqual([r.split("|")[1].strip() for r in rows], ["r1", "r2", "r3"])
        self.assertIn("feature.on", rows[1])
        self.assertIn("REFUSED: drops live value feature.on (allow with: value r2 feature.on)", p.stderr)
        self.assertEqual((report / "revisions").read_text().split(), ["r1=7", "r2=7", "r3=7"])
        # apply: the refused plan stops before anything is written
        p, _ = self.run_script("apply", EXPECT_REVISIONS="r1=7 r2=7 r3=7")
        self.assertEqual(p.returncode, 3, p.stderr)
        self.assertEqual([l for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l], [])

    def test_a_failed_release_plan_fails_the_run_after_a_refusal_as_before(self):
        self.three_releases()
        self.state({"a": 1, "feature": {"on": True}}, DEPLOY)  # r1 refuses, r2 fails: the failure wins, exit 1
        p, report = self.run_script("plan", FAKE_RENDER_FAIL_RELEASE="r2")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("rendering r2 failed", p.stderr)
        self.assertIn("ERROR: plan failed for r2", p.stderr)
        self.assertEqual((report / "revisions").read_text().split(), ["r1=7"])  # stops at r2, as before
        self.assertIn("rendering r2 failed", (report / "log.txt").read_text())

    def test_a_status_error_in_a_worker_fails_the_plan(self):
        self.three_releases()
        p, _ = self.run_script("plan", FAKE_STATUS_ERROR="Kubernetes cluster unreachable")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("helm status r1 failed: Error: Kubernetes cluster unreachable", p.stderr)
        self.assertIn("plan failed for r1", p.stderr)

    def test_a_killed_plan_worker_fails_the_plan(self):
        self.three_releases()
        p, report = self.run_script("plan", FAKE_KILL_PLAN_RELEASE="r2")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("ERROR: plan failed for r2", p.stderr)
        self.assertEqual((report / "revisions").read_text().split(), ["r1=7"])

    def test_an_interrupted_plan_leaves_no_live_state_on_disk(self):
        # An interrupt while workers read the live release or render: the exit trap stops and waits for every worker
        # before removing $WORK, so no worker is left to write into it, and nothing is left on disk.
        self.three_releases()
        self.state({"db": {"pw": "LIVEPW"}}, SECRET)
        tmp = Path(self.tmp.name) / "tmpdir"
        tmp.mkdir()
        report = Path(self.tmp.name) / "report-int"
        e = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "FAKE": str(self.fake), "TMPDIR": str(tmp),
             "REPORT_DIR": str(report), "RUN_ID": "1-1"}
        probe = subprocess.run(["mktemp", "-d"], env=e, capture_output=True, text=True).stdout.strip()
        if not probe.startswith(str(tmp)):
            self.skipTest("this mktemp -d ignores TMPDIR (macOS system mktemp), so the work directory cannot be watched")
        os.rmdir(probe)
        import signal, time
        phases = {"reading the live release": ("helm status", {"FAKE_SLOW_STATUS": "3"}),
                  "rendering": ("--dry-run=server", {"FAKE_SLOW_RELEASE": "r2", "FAKE_SLOW_RENDER_SECONDS": "3"})}
        for phase, (marker, extra) in phases.items():
            for sig in (signal.SIGTERM, signal.SIGINT):
                (self.fake / "log").write_text("")
                proc = subprocess.Popen(["bash", str(SELFHOST / "ci-deploy.sh"), "plan", str(self.bundle)], env={**e, **extra},
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                deadline = time.time() + 20
                while time.time() < deadline and marker not in (self.fake / "log").read_text(errors="ignore"):
                    time.sleep(0.05)
                time.sleep(0.3)
                proc.send_signal(sig)
                proc.wait(timeout=20)
                if phase == "rendering":
                    # The trap stopped and waited for the workers: none is still running this bundle's plan once the
                    # script has exited. (While reading, a worker's $(helm status) subshell outlives it until helm
                    # returns; it writes no file.)
                    alive = subprocess.run(["pgrep", "-f", f"ci-deploy.sh plan {self.bundle}"], capture_output=True,
                                           text=True).stdout.split()
                    self.assertEqual(alive, [], (phase, sig))
                time.sleep(3.5)  # anything a stray worker would still write
                left = [str(f) for f in tmp.rglob("*")]
                self.assertEqual(left, [], (phase, sig, left))

    def test_the_exit_trap_stops_and_waits_for_workers_before_removing_the_work_directory(self):
        line = next(l for l in (SELFHOST / "ci-deploy.sh").read_text().splitlines() if l.startswith("WORK=$(mktemp -d)"))
        self.assertIn("""trap 'kill $(jobs -p) 2>/dev/null || true; wait || true; rm -rf "$WORK"' EXIT""", line)

    def test_plan_has_no_directory_creation_in_the_worker(self):
        body = re.search(r"^plan_release\(\)\{\n(.*?)^\}", (SELFHOST / "ci-deploy.sh").read_text(), re.S | re.M)[1]
        self.assertNotIn("mkdir", body)

    def test_a_log_file_in_the_callers_environment_is_ignored(self):
        stray = Path(self.tmp.name) / "stray.log"
        p, report = self.run_script("plan", LOG_FILE=str(stray), worker_log=str(stray))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertFalse(stray.exists())
        self.assertIn("plan agent-relay", (report / "log.txt").read_text())

    def test_a_failed_helm_repo_add_is_logged_and_not_fatal(self):
        (self.bundle / "infra/charts/c/Chart.yaml").write_text(
            "apiVersion: v2\nname: c\nversion: 1.0.0\ndependencies: [{name: x, repository: 'https://charts.example'}]\n")
        p, report = self.run_script("plan", FAKE_REPO_ADD_FAIL="1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("helm repo add https://charts.example failed (not fatal", p.stderr)
        self.assertIn("helm dependency build", self.log())

    def test_plan_refuses_a_drop(self):
        self.state({"a": 1, "feature": {"on": True}}, DEPLOY)
        p, report = self.run_script("plan")
        self.assertEqual(p.returncode, 3, p.stderr)
        self.assertIn("feature.on", (report / "plan.md").read_text())
        (self.bundle / "env/allow-drop.txt").write_text("value agent-relay feature\n")
        p, _ = self.run_script("plan")
        self.assertEqual(p.returncode, 0, p.stderr)

    # replace-orphans.txt: a hash-named Job made outside Helm blocks the upgrade that renders the same name.
    JOB = "---\napiVersion: batch/v1\nkind: Job\nmetadata: {name: boot-1, namespace: ns}\nspec: {}\n"

    def live(self, kind, name, owner=None, complete=True):
        d = self.fake / "objects"
        d.mkdir(exist_ok=True)
        meta = {"name": name, "namespace": "ns"}
        if owner:
            meta["annotations"] = {"meta.helm.sh/release-name": owner}
        status = {"conditions": [{"type": "Complete", "status": "True"}]} if complete else {}
        (d / f"{kind.lower()}-{name}.json").write_text(json.dumps({"kind": kind, "metadata": meta, "status": status}))

    def orphan_setup(self, listed=True, complete=True):
        self.render({"a": 2}, DEPLOY + self.JOB)
        self.live("Deployment", "web", owner="agent-relay")
        self.live("Job", "boot-1", complete=complete)
        if listed:
            (self.bundle / "env/replace-orphans.txt").write_text("job agent-relay ns/boot-1   # made by hand; approved in test\n")

    def test_no_orphan_list_keeps_the_plain_dry_run(self):
        p, _ = self.run_script("plan")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("--take-ownership", self.log())

    def test_plan_reports_a_listed_orphan(self):
        self.orphan_setup()
        p, report = self.run_script("plan")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("--dry-run=server --take-ownership", self.log())
        self.assertEqual((report / "orphans-agent-relay.txt").read_text(), "ns/boot-1\n")
        self.assertNotIn("delete job", self.log())  # the plan never writes

    def test_plan_refuses_an_unlisted_unowned_object(self):
        self.orphan_setup()
        self.live("Deployment", "web")  # now unowned too, and not listed
        p, _ = self.run_script("plan")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("Deployment ns/web exists without Helm ownership", p.stderr)

    def test_plan_refuses_an_unfinished_listed_job(self):
        self.orphan_setup(complete=False)
        p, _ = self.run_script("plan")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("listed but not finished", p.stderr)

    def test_apply_deletes_the_orphan_before_the_upgrade(self):
        self.orphan_setup()
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        log = self.log()
        self.assertLess(log.index("kubectl delete job boot-1 -n ns"), log.index("--wait --timeout"))
        self.assertFalse((self.fake / "objects/job-boot-1.json").exists())
        upgrade = [l for l in log.splitlines() if "--wait --timeout" in l]
        self.assertTrue(upgrade and "--take-ownership" not in upgrade[0])  # the real upgrade never takes ownership

    def test_an_owned_listed_job_is_left_alone(self):
        self.orphan_setup()
        self.live("Job", "boot-1", owner="agent-relay")
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual((report / "orphans-agent-relay.txt").read_text(), "")
        self.assertNotIn("delete job", self.log())

    @staticmethod
    def manifest(*objs):
        out = []
        for kind, name, *spec in objs:
            api = "v1" if kind in ("Service", "Pod", "PersistentVolumeClaim") else "apps/v1"
            out.append(f"apiVersion: {api}\nkind: {kind}\nmetadata: {{name: {name}, namespace: ns}}\n"
                       + (f"spec: {spec[0]}\n" if spec else ""))
        return "---\n".join(out)

    def changed_apply(self, *objs, **env):
        if objs and not any(o[:2] == ("Deployment", "web") for o in objs):
            objs = (("Deployment", "web"),) + objs  # keep the live Deployment, or the plan refuses the drop
        self.render({"a": 2}, self.manifest(*objs) if objs else DEPLOY)
        return self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", **env)

    def upgrade_line(self):
        return [l for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l][0]

    def test_default_apply_keeps_helm_wait(self):
        p, _ = self.changed_apply()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("--wait --timeout 5m", self.upgrade_line())
        self.assertNotIn("rollout status", self.log())

    def test_wait_exclude_gates_every_kind_except_the_excluded(self):
        self.config({"type": "none"}, waitExclude=["summary"])
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"), ("StatefulSet", "db"),
                                  ("DaemonSet", "agent"), ("Pod", "boot"), ("PersistentVolumeClaim", "data"),
                                  ("Service", "lb", "{type: LoadBalancer}"), ("Service", "plain", "{type: ClusterIP}"),
                                  ("ConfigMap", "cfg"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("--wait", self.upgrade_line())
        self.assertIn("--timeout 5m", self.upgrade_line())
        log = self.log()
        for o in ("deployment/web", "statefulset/db", "daemonset/agent"):
            self.assertIn(f"rollout status {o} --timeout=", log)
        self.assertIn("wait --for=condition=Ready pod/boot", log)
        self.assertIn("pvc/data", log)
        self.assertIn("get service/lb", log)
        self.assertNotIn("service/plain", log)
        self.assertNotIn("deployment/summary --timeout", log)
        self.assertIn("waitExclude: not waiting for deployment/summary (0/2 ready)", p.stderr)

    def test_wait_exclude_daemonset_ready_count(self):
        self.config({"type": "none"}, waitExclude=["agent"])
        p, _ = self.changed_apply(("Deployment", "web"), ("DaemonSet", "agent"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("waitExclude: not waiting for daemonset/agent (0/3 ready)", p.stderr)

    def test_wait_exclude_still_fails_on_any_gated_item(self):
        for kind, name, ref, spec in (("Deployment", "web", "deployment/web", None), ("StatefulSet", "db", "statefulset/db", None),
                                      ("DaemonSet", "agent", "daemonset/agent", None),
                                      ("PersistentVolumeClaim", "data", "pvc/data", None),
                                      ("Service", "lb", "service/lb", "{type: LoadBalancer}")):
            with self.subTest(ref=ref):
                self.state({"a": 1}, DEPLOY)
                self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")  # a short release deadline
                obj = (kind, name, spec) if spec else (kind, name)
                p, _ = self.changed_apply(obj, ("Deployment", "summary"), FAKE_NOT_READY=ref)
                self.assertNotEqual(p.returncode, 0)
                self.assertIn(f"{ref.replace('pvc/', 'persistentvolumeclaim/')} not ready", p.stderr.replace("pvc/", "persistentvolumeclaim/"))
                self.assertIn("workloads of agent-relay did not become ready", p.stderr)

    def test_wait_set_is_the_upgraded_manifest_and_unknown_names_are_flagged(self):
        self.config({"type": "none"}, waitExclude=["typo"])
        p, _ = self.changed_apply(("Deployment", "web"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("rollout status deployment/web", self.log())
        self.assertNotIn("deployment/other", self.log())
        self.assertIn("waitExclude: typo is not a workload of agent-relay", p.stderr)

    def test_wait_exclude_parses_go_durations(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="1.5m")
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"))
        self.assertEqual(p.returncode, 0, p.stderr)
        t = re.search(r"rollout status deployment/web --timeout=(\d+)s", self.log())
        self.assertTrue(t and 0 < int(t.group(1)) <= 90, self.log())  # 90s less elapsed time (exact: test_dur_seconds)

    def test_dur_seconds(self):
        fn = subprocess.run(["sed", "-n", "/^dur_seconds()/,/; }$/p", str(SELFHOST / "ci-deploy.sh")],
                            capture_output=True, text=True, check=True).stdout
        for value, want in (("25m", "1500"), ("90s", "90"), ("1h30m", "5400"), ("1.5m", "90"), ("500ms", "1"), ("2h", "7200")):
            with self.subTest(value=value):
                p = subprocess.run(["bash", "-c", fn + '\ndur_seconds "$1"', "_", value], capture_output=True, text=True)
                self.assertEqual((p.returncode, p.stdout.strip()), (0, want), p.stderr)
        for bad in ("", "5x", "5 minutes", "m"):
            with self.subTest(bad=bad):
                p = subprocess.run(["bash", "-c", fn + '\ndur_seconds "$1"', "_", bad], capture_output=True, text=True)
                self.assertNotEqual(p.returncode, 0)

    def test_wait_exclude_refuses_a_timeout_that_is_not_a_duration(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="5 minutes")
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"))
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("is not a duration", p.stderr)

    def test_wait_exclude_names_match_exactly(self):
        self.config({"type": "none"}, waitExclude=["sum.ary"])
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("waitExclude: sum.ary is not a workload of agent-relay", p.stderr)
        self.assertIn("rollout status deployment/summary", self.log())

    @staticmethod
    def helm_secret(rev, status):
        rel = base64.b64encode(gzip.compress(json.dumps({"name": "agent-relay", "version": rev,
                                                          "info": {"status": status}}).encode())).decode()
        return {"apiVersion": "v1", "kind": "Secret", "type": "helm.sh/release.v1",
                "metadata": {"name": f"sh.helm.release.v1.agent-relay.v{rev}", "resourceVersion": "1",
                             "labels": {"owner": "helm", "name": "agent-relay", "version": str(rev), "status": status}},
                "data": {"release": base64.b64encode(rel.encode()).decode()}}

    @staticmethod
    def decoded(sec):
        return json.loads(gzip.decompress(base64.b64decode(base64.b64decode(sec["data"]["release"]))))

    def test_gated_failure_is_recorded_as_a_failed_helm_revision(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        (self.fake / "helm-secrets.json").write_text(json.dumps({"items": [
            self.helm_secret(7, "superseded"), self.helm_secret(8, "deployed"), self.helm_secret(6, "superseded")]}))
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"), FAKE_NOT_READY="deployment/web")
        self.assertNotEqual(p.returncode, 0)
        out = {s["metadata"]["labels"]["version"]: s for s in json.loads((self.fake / "replaced.json").read_text())["items"]}
        self.assertEqual(sorted(out), ["7", "8"])  # only the new and the previous revision are rewritten
        self.assertEqual((out["8"]["metadata"]["labels"]["status"], self.decoded(out["8"])["info"]["status"]), ("failed", "failed"))
        self.assertIn("workloads not ready", self.decoded(out["8"])["info"]["description"])
        self.assertEqual((out["7"]["metadata"]["labels"]["status"], self.decoded(out["7"])["info"]["status"]), ("deployed", "deployed"))
        self.assertEqual(out["8"]["metadata"]["resourceVersion"], "1")  # optimistic: a concurrent change fails the replace
        self.assertIn("recorded agent-relay revision 8 as failed and revision 7 as deployed", p.stderr)
        self.assertIn("mode=rollback release=agent-relay revision=7", p.stderr)
        self.assertIn("helm history agent-relay -n ns --max 3", self.log())

    def test_gated_failure_still_fails_when_helm_status_cannot_be_rewritten(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"), FAKE_NOT_READY="deployment/web")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("could not record agent-relay revision 8 as failed", p.stderr)
        self.assertIn("workloads of agent-relay did not become ready", p.stderr)

    def history_revs(self, *revs):
        (self.fake / "history.json").write_text(json.dumps(
            [{"revision": r, "status": st, "description": "x"} for r, st in revs]))

    def test_gated_failure_restores_the_last_deployed_revision_not_a_failed_one(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        self.history_revs((6, "deployed"), (7, "failed"))
        (self.fake / "helm-secrets.json").write_text(json.dumps({"items": [
            self.helm_secret(6, "superseded"), self.helm_secret(7, "failed"), self.helm_secret(8, "deployed")]}))
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"), FAKE_NOT_READY="deployment/web")
        self.assertNotEqual(p.returncode, 0)
        out = {s["metadata"]["labels"]["version"]: s for s in json.loads((self.fake / "replaced.json").read_text())["items"]}
        self.assertEqual(sorted(out), ["6", "8"])  # the failed revision 7 is never promoted
        self.assertEqual(self.decoded(out["6"])["info"]["status"], "deployed")
        self.assertEqual(self.decoded(out["8"])["info"]["status"], "failed")
        self.assertIn("mode=rollback release=agent-relay revision=6", p.stderr)

    def test_gated_failure_with_no_deployed_revision_marks_only_the_new_one(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        self.history_revs((7, "failed"))
        (self.fake / "helm-secrets.json").write_text(json.dumps({"items": [
            self.helm_secret(7, "failed"), self.helm_secret(8, "deployed")]}))
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"), FAKE_NOT_READY="deployment/web")
        self.assertNotEqual(p.returncode, 0)
        out = json.loads((self.fake / "replaced.json").read_text())["items"]
        self.assertEqual([s["metadata"]["labels"]["version"] for s in out], ["8"])
        self.assertIn("no revision was deployed before it", p.stderr)
        self.assertIn("nothing to roll back to", p.stderr)

    def test_gated_failure_when_the_replace_is_refused(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        (self.fake / "helm-secrets.json").write_text(json.dumps({"items": [
            self.helm_secret(7, "superseded"), self.helm_secret(8, "deployed")]}))
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"),
                                  FAKE_NOT_READY="deployment/web", FAKE_REPLACE_FAIL="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertFalse((self.fake / "replaced.json").exists())
        self.assertIn("could not record agent-relay revision 8 as failed", p.stderr)
        self.assertIn("workloads of agent-relay did not become ready", p.stderr)

    def test_wait_exclude_stops_before_the_upgrade_when_history_is_unreadable(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"), FAKE_HISTORY_FAIL="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("cannot read the Helm history of agent-relay before the upgrade", p.stderr)
        self.assertFalse([l for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l])

    def test_wait_exclude_history_preflight_runs_before_orphan_jobs_are_replaced(self):
        self.orphan_setup()
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_HISTORY_FAIL="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertNotIn("delete job", self.log())  # nothing deleted when the preflight stops the apply
        self.assertTrue((self.fake / "objects/job-boot-1.json").exists())

    def test_wait_exclude_stops_when_the_release_status_cannot_be_read(self):
        self.config({"type": "none"}, waitExclude=["summary"], timeout="2s")
        # The plan and the apply's revision read succeed; the apply's existence check (the 4th status call) fails.
        p, _ = self.changed_apply(("Deployment", "web"), ("Deployment", "summary"), FAKE_STATUS_ERROR_FROM="3")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("helm status agent-relay failed", p.stderr)
        self.assertNotIn("helm history", self.log())  # not taken for a first install
        self.assertFalse([l for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l])

    def test_default_wait_does_not_read_history(self):
        p, _ = self.changed_apply(FAKE_HISTORY_FAIL="1")
        self.assertEqual(p.returncode, 0, p.stderr)  # the default path never needed the history
        self.assertNotIn("helm history", self.log())

    def test_first_install_reaches_helm_upgrade(self):
        (self.fake / "state.json").unlink()  # the release does not exist yet
        for wait_exclude in ([], ["summary"]):
            with self.subTest(waitExclude=wait_exclude):
                self.config({"type": "none"}, **({"waitExclude": wait_exclude} if wait_exclude else {}))
                if (self.fake / "log").exists():
                    (self.fake / "log").unlink()
                self.run_script("apply", EXPECT_REVISIONS="agent-relay=none")
                self.assertTrue([l for l in self.log().splitlines()
                                 if l.startswith("helm upgrade --install agent-relay") and "--dry-run" not in l], self.log())

    def test_default_wait_never_rewrites_helm_status(self):
        p, _ = self.changed_apply(FAKE_UPGRADE_FAIL="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertNotIn("owner=helm", self.log())
        self.assertNotIn(" replace -f -", self.log())

    def test_force_upgrade_release_upgrades_an_unchanged_release(self):
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FORCE_UPGRADE_RELEASE="agent-relay")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("forcing an upgrade of agent-relay", p.stderr)
        self.assertTrue([l for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l])

    def test_force_upgrade_release_refuses_an_unknown_release(self):
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FORCE_UPGRADE_RELEASE="nope")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("FORCE_UPGRADE_RELEASE=nope is not a release in deploy.json", p.stderr)
        self.assertFalse([l for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l])

    def two_releases(self):
        (self.bundle / "env/deploy.json").write_text(json.dumps({
            "environment": "test",
            "releases": [{"name": n, "namespace": "ns", "chart": "infra/charts/c", "values": ["env/values.yaml"],
                          "timeout": "5m"} for n in ("agent-relay", "other")],
            "snapshot": {"type": "none"}, "health": ["https://example.test/readyz"]}))

    def upgrades(self):
        return [l.split()[3] for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l]

    def test_force_upgrade_release_upgrades_only_that_release(self):
        self.two_releases()
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7 other=7", FORCE_UPGRADE_RELEASE="other")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.upgrades(), ["other"])
        self.assertIn("apply agent-relay: no changes, skipped", p.stderr)

    def test_forced_release_waits_for_an_existing_failed_helm_job(self):
        job = lambda name, owner=None: {"metadata": {
            "name": name, "creationTimestamp": "2000-01-01T00:00:00Z",
            "annotations": {"meta.helm.sh/release-name": "agent-relay"},
            "ownerReferences": [{"kind": owner, "name": "x"}] if owner else []},
            "status": {"conditions": [{"type": "Failed", "status": "True"}]}}
        (self.fake / "jobs.json").write_text(json.dumps({"items": [job("migrate-abc")]}))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FORCE_UPGRADE_RELEASE="agent-relay")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("jobs failed: migrate-abc", p.stderr)
        # A failed Job created by a CronJob is not this release's migration: it does not block the forced apply.
        (self.fake / "jobs.json").write_text(json.dumps({"items": [job("sweeper-1", owner="CronJob")]}))
        self.state({"a": 1}, DEPLOY)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FORCE_UPGRADE_RELEASE="agent-relay")
        self.assertEqual(p.returncode, 0, p.stderr)

    def test_apply_noop_does_not_upgrade(self):
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("--wait", self.log())
        self.assertIn("curl", self.log())

    def test_apply_refuses_revision_drift(self):
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=6")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("changed since the plan", p.stderr)
        self.assertNotIn("--wait", self.log())

    def test_apply_snapshots_then_upgrades(self):
        self.render({"a": 2}, DEPLOY)
        self.config({"type": "pg_dump", "databases": [{"label": "control", "namespace": "ns", "secret": "db", "key": "url"}]})
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        log = self.log()
        self.assertLess(log.index("pg_dump called"), log.index("--wait"))
        self.assertNotIn("SECRETPW", p.stderr + log + (report / "log.txt").read_text())
        self.assertIn("s3://bkt/snapshots/123-1/control.dump", (report / "snapshot").read_text())
        self.assertEqual(json.loads((self.fake / "state.json").read_text())["revision"], 8)

    def test_pg_dump_uses_configured_ca(self):
        self.render({"a": 2}, DEPLOY)
        self.config({"type": "pg_dump", "databases": [{"label": "control", "namespace": "ns", "secret": "db", "key": "url",
                                                        "ca": {"configMap": "example-test-ca", "key": "ca.crt"}}]})
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("pg_dump called ca=set", self.log())
        self.assertIn("ca file ok", self.log())
        self.assertNotIn("url ca rewritten", self.log())  # no sslrootcert in the URL: none added

    def test_pg_dump_ca_replaces_url_sslrootcert(self):
        self.render({"a": 2}, DEPLOY)
        (self.bin / "kubectl").write_text((self.bin / "kubectl").read_text().replace(
            "cG9zdGdyZXNxbDovL3U6U0VDUkVUUFdAaC9kYg==",
            __import__("base64").b64encode(b"postgresql://u:SECRETPW@h/db?sslmode=verify-full&options=-c%20statement_timeout%3D0&sslrootcert=/pod/ca.crt").decode()))
        self.config({"type": "pg_dump", "databases": [{"label": "control", "namespace": "ns", "secret": "db", "key": "url",
                                                        "ca": {"configMap": "example-test-ca", "key": "ca.crt"}}]})
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("url ca rewritten", self.log())
        self.assertIn("options kept", self.log())  # %20 stays %20 (libpq reads + literally)
        self.assertNotIn("url keeps pod ca", self.log())
        self.assertNotIn("SECRETPW", p.stderr + (report / "log.txt").read_text())

    def test_rds_snapshot(self):
        self.render({"a": 2}, DEPLOY)
        self.config({"type": "rds", "instance": "pg"})
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", CI_DEPLOY_NAME="env-deploy")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("rds create-db-snapshot --db-instance-identifier pg --db-snapshot-identifier env-deploy-123-1", self.log())

    def rds_snapshots(self, snaps, keep=5, page_size=3, listed=(), retag=None):
        """An RDS snapshot config and fake listing. Each snap is (id, minute created or None, status, tags): tags is
        "ci" (agent-relay/run=<the run in the id>), "keep" (that and agent-relay/keep=true), "none" (no tags) or a
        raw string written as the ListTagsForResource response. The listing carries no TagList, as an older API
        answer would, except for the ids in <listed>: their tags ride in the listing as its TagList too (a raw
        string tags is parsed as JSON there). <retag> maps an id to other tags (same forms) for ListTagsForResource
        to answer, as when the tags changed after the listing."""
        for f in self.fake.glob("rds-*"):
            f.unlink()
        shutil.rmtree(Path(self.tmp.name) / "report-apply", ignore_errors=True)  # a subtest never sees an older log
        self.state({"a": 1}, DEPLOY)
        self.render({"a": 2}, DEPLOY)
        self.config({"type": "rds", "instance": "pg", "keep": keep})
        (self.bin / "aws").write_text(FAKE_AWS_RDS)

        def created(minute):
            return None if minute is None else \
                f"2026-12-{1 + minute // 1440:02d}T{minute // 60 % 24:02d}:{minute % 60:02d}:00.000Z"
        def tag_body(i, tags):
            run = re.sub(r"^env-deploy-", "", i)
            return {"ci": {"TagList": [{"Key": "agent-relay/run", "Value": run}]},
                    "keep": {"TagList": [{"Key": "agent-relay/run", "Value": run}, {"Key": "agent-relay/keep", "Value": "true"}]},
                    "none": {"TagList": []}}.get(tags)

        def listed_tags(i, tags):
            body = tag_body(i, tags)
            return (body if body is not None else json.loads(tags)).get("TagList")
        items = [{"DBSnapshotIdentifier": i, "DBSnapshotArn": f"arn:aws:rds:us-west-2:111111111111:snapshot:{i}",
                  "DBInstanceIdentifier": "pg", "SnapshotType": "manual", "Status": status,
                  **({} if minute is None else {"SnapshotCreateTime": created(minute)}),
                  **({"TagList": listed_tags(i, tags)} if i in listed else {})}
                 for i, minute, status, tags in snaps]
        pages = [items[i:i + page_size] for i in range(0, len(items), page_size)] or [[]]
        for n, page in enumerate(pages):
            body = {"DBSnapshots": page}
            if n + 1 < len(pages):
                body["Marker"] = f"m{n + 1}"
            (self.fake / f"rds-page-{0 if n == 0 else f'm{n}'}.json").write_text(json.dumps(body))
        for i, _, _, tags in snaps:
            tags = (retag or {}).get(i, tags)
            body = tag_body(i, tags)
            (self.fake / f"rds-tags-{i}.json").write_text(json.dumps(body) if body is not None else tags)

    @staticmethod
    def ci(n, minute=None, status="available", tags="ci"):
        """A snapshot as the CI deploy names it: env-deploy-<run id>-<attempt>, created at minute n by default."""
        return (f"env-deploy-{1000 + n}-1", n if minute is None else minute, status, tags)

    def apply_rds(self, **env):
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", CI_DEPLOY_NAME="env-deploy", **env)
        deleted = (self.fake / "rds-deleted").read_text().split() if (self.fake / "rds-deleted").exists() else []
        return p, report, deleted

    def test_rds_prune_under_keep_deletes_nothing(self):
        self.rds_snapshots([self.ci(n) for n in range(4)])
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, [])
        self.assertNotIn("delete-db-snapshot", self.log())
        self.assertIn("rds describe-db-snapshots --db-instance-identifier pg --snapshot-type manual --max-records 100", self.log())
        self.assertIn("4 unprotected env-deploy-* snapshot(s), keep 5: nothing to delete", (report / "log.txt").read_text())
        self.assertIn("create-db-snapshot --db-instance-identifier pg --db-snapshot-identifier env-deploy-123-1", self.log())

    def test_rds_prune_deletes_the_oldest_down_to_keep_minus_one(self):
        # Eight snapshots on three pages, listed out of creation order: the four oldest go, four remain (+ this run's).
        minutes = [50, 10, 70, 20, 80, 40, 30, 60]
        self.rds_snapshots([self.ci(m) for m in minutes])
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1010-1", "env-deploy-1020-1", "env-deploy-1030-1", "env-deploy-1040-1"])
        log = self.log()
        self.assertIn("--marker m1", log)
        self.assertIn("--marker m2", log)
        self.assertLess(log.rindex("delete-db-snapshot"), log.index("create-db-snapshot"))
        self.assertLess(log.rindex("wait db-snapshot-deleted"), log.index("create-db-snapshot"))
        text = (report / "log.txt").read_text()
        for i in deleted:
            self.assertIn(f"snapshot prune: deleted {i}", text)

    def test_rds_prune_orders_by_creation_time_not_id(self):
        # A re-run (attempt 2) of an old run id is newer than later run ids: the oldest by SnapshotCreateTime go.
        snaps = [("env-deploy-1000-2", 60, "available", "ci"), ("env-deploy-1005-1", 5, "available", "ci"),
                 ("env-deploy-1001-1", 50, "available", "ci"), ("env-deploy-1009-1", 1, "available", "ci"),
                 ("env-deploy-1003-1", 30, "available", "ci"), ("env-deploy-1002-1", 40, "available", "ci")]
        self.rds_snapshots(snaps)
        p, _, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1009-1", "env-deploy-1005-1"])

    def test_rds_prune_never_deletes_or_counts_a_keep_tagged_snapshot(self):
        # The two oldest are protected: four unprotected stay under keep 5, so nothing is deleted.
        self.rds_snapshots([self.ci(n, tags="keep" if n < 2 else "ci") for n in range(6)])
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, [])
        self.assertIn("env-deploy-1000-1 is tagged agent-relay/keep=true", (report / "log.txt").read_text())
        # With one more, the oldest unprotected one goes and both protected ones stay.
        (self.fake / "log").unlink()
        self.rds_snapshots([self.ci(n, tags="keep" if n < 2 else "ci") for n in range(7)])
        p, _, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1002-1"])

    def test_rds_prune_continues_past_a_failed_deletion(self):
        self.rds_snapshots([self.ci(n) for n in range(7)])
        p, report, deleted = self.apply_rds(FAKE_DELETE_FAIL="env-deploy-1000-1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1001-1", "env-deploy-1002-1"])
        self.assertIn("deleting env-deploy-1000-1 failed (continuing)", (report / "log.txt").read_text())
        self.assertIn("create-db-snapshot", self.log())
        self.assertEqual(json.loads((self.fake / "state.json").read_text())["revision"], 8)

    def test_rds_prune_touches_only_this_deploys_ci_snapshots(self):
        # All older than the CI ones, so any of them would be deleted first if it were a candidate.
        others = [
            ("other-deploy-5-1", 0, "available", "ci"),                 # another deploy
            ("env-deploy-before-migration", 1, "available", "none"),    # made by hand under this deploy's prefix
            ("env-deploy-before-migration-2", 2, "available", "none"),
            ("env-deploy-2-30-1", 3, "available", "ci"),                # a sibling deploy named env-deploy-2
            ("env-deploy-40-1", 4, "available", "none"),                # the CI shape, but no agent-relay/run tag
            ("env-deploy-41-1", 5, "available", '{"TagList": [{"Key": "agent-relay/run", "Value": "99-9"}]}'),  # wrong run
            ("env-deploy-42-1", 6, "creating", "ci"),
            ("env-deploy-43-1", 7, "failed", "ci"),
            ("env-deploy-44-1", None, "available", "ci"),               # no SnapshotCreateTime
        ]
        self.rds_snapshots(others + [self.ci(10 + n) for n in range(6)])
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1010-1", "env-deploy-1011-1"])
        log, text = self.log(), (report / "log.txt").read_text()
        for i in ("other-deploy-5-1", "env-deploy-before-migration", "env-deploy-2-30-1", "env-deploy-42-1",
                  "env-deploy-43-1", "env-deploy-44-1"):
            self.assertNotIn(f"snapshot:{i} ", log + " ")
            self.assertNotIn(f"--db-snapshot-identifier {i}\n", log)
        self.assertIn("env-deploy-40-1 has no agent-relay/run=40-1 tag", text)
        self.assertIn("env-deploy-41-1 has no agent-relay/run=41-1 tag", text)

    def test_rds_prune_problems_never_block_the_create(self):
        # Before the IAM change is applied: tags (or the listing) cannot be read, nothing is deleted, the create runs.
        for fault, said in (("FAKE_TAGS_FAIL", "cannot read the tags of env-deploy-1000-1, nothing deleted"),
                            ("FAKE_LIST_FAIL", "listing the manual snapshots of pg failed, nothing deleted")):
            with self.subTest(fault=fault):
                self.rds_snapshots([self.ci(n) for n in range(7)])
                (self.fake / "log").unlink(missing_ok=True)
                p, report, deleted = self.apply_rds(**{fault: "1"})
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(deleted, [])
                self.assertIn(said, (report / "log.txt").read_text())
                self.assertIn("AccessDenied", (report / "log.txt").read_text())
                self.assertIn("create-db-snapshot", self.log())

    def test_rds_prune_unreadable_tags_delete_nothing(self):
        # A tag response that is not a TagList array is a failed read, never "not protected".
        for body in ("not json {", "{}", '{"TagList": null}', '{"TagList": ["x"]}', "",
                     '{"TagList": {"t": {"Key": "agent-relay/run", "Value": "1000-1"}}}'):
            with self.subTest(body=body):
                self.rds_snapshots([self.ci(0, tags=body)] + [self.ci(n) for n in range(1, 8)])
                (self.fake / "log").unlink(missing_ok=True)
                p, report, deleted = self.apply_rds()
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(deleted, [])
                self.assertIn("unreadable tags of env-deploy-1000-1, nothing deleted", (report / "log.txt").read_text())
                self.assertIn("create-db-snapshot", self.log())

    def test_rds_prune_partial_failures_delete_nothing(self):
        # A failure after some pages or tags were read never prunes from what was read so far: the snapshots on an
        # unread page could be newer than the ones already listed (pages are not in creation order).
        minutes = [50, 10, 70, 20, 80, 40, 30, 60]
        for name, env, said in (
                ("later page fails", {"FAKE_LIST_FAIL_MARKER": "m2"}, "listing the manual snapshots of pg failed, nothing deleted"),
                ("one tag read fails", {"FAKE_TAGS_FAIL_ID": "env-deploy-1070-1"}, "cannot read the tags of env-deploy-1070-1, nothing deleted")):
            with self.subTest(name):
                self.rds_snapshots([self.ci(m) for m in minutes])
                (self.fake / "log").unlink(missing_ok=True)
                p, report, deleted = self.apply_rds(**env)
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(deleted, [])
                self.assertIn(said, (report / "log.txt").read_text())
                self.assertIn("create-db-snapshot", self.log())

    def test_rds_prune_unreadable_later_page_deletes_nothing(self):
        for body in ('{"Snapshots": []}', '{"DBSnapshots": []} trailing garbage {'):
            with self.subTest(body=body):
                self.rds_snapshots([self.ci(n) for n in range(8)])
                (self.fake / "rds-page-m2.json").write_text(body)
                (self.fake / "log").unlink(missing_ok=True)
                p, report, deleted = self.apply_rds()
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(deleted, [])
                self.assertIn("unreadable listing of pg, nothing deleted", (report / "log.txt").read_text())
                self.assertIn("create-db-snapshot", self.log())

    def test_rds_prune_counts_a_snapshot_listed_twice_once(self):
        # Five snapshots, the oldest listed on two pages: five under keep 5 is one too many, so exactly one goes.
        self.rds_snapshots([self.ci(n) for n in range(5)], page_size=3)
        last = json.loads((self.fake / "rds-page-m1.json").read_text())
        first = json.loads((self.fake / "rds-page-0.json").read_text())["DBSnapshots"][0]
        (self.fake / "rds-page-m1.json").write_text(json.dumps({**last, "DBSnapshots": last["DBSnapshots"] + [first]}))
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1000-1"])
        self.assertIn("5 unprotected env-deploy-* snapshot(s), keep 5: deleting the oldest 1", (report / "log.txt").read_text())

    def test_rds_prune_keep_tag_ignores_case_and_spaces(self):
        for tag in ({"Key": "Agent-Relay/Keep", "Value": "true"}, {"Key": "agent-relay/keep", "Value": " TRUE "}):
            with self.subTest(tag=tag):
                body = json.dumps({"TagList": [{"Key": "agent-relay/run", "Value": "1000-1"}, tag]})
                self.rds_snapshots([self.ci(0, tags=body)] + [self.ci(n) for n in range(1, 7)])
                p, report, deleted = self.apply_rds()
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertNotIn("env-deploy-1000-1", deleted)
                self.assertEqual(deleted, ["env-deploy-1001-1", "env-deploy-1002-1"])
                self.assertIn("env-deploy-1000-1 is tagged agent-relay/keep=true", (report / "log.txt").read_text())

    def test_rds_prune_reads_tags_from_the_listing(self):
        # Every snapshot listed with its TagList: the same choice as from ListTagsForResource, and the only tag
        # calls are the re-reads right before each delete.
        snaps = [self.ci(m, tags="keep" if m == 10 else "ci") for m in [50, 10, 70, 20, 80, 40, 30, 60]]
        snaps.append(("env-deploy-40-1", 0, "available", "none"))  # the CI shape, untagged: left alone
        self.rds_snapshots(snaps, listed={s[0] for s in snaps})
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1020-1", "env-deploy-1030-1", "env-deploy-1040-1"])
        self.assertEqual(re.findall(r"list-tags-for-resource --resource-name \S+:snapshot:(\S+)", self.log()), deleted)
        log = self.log()
        for i in deleted:  # each re-read comes right before its delete
            self.assertLess(log.index(f"snapshot:{i} "), log.index(f"delete-db-snapshot --db-snapshot-identifier {i}"))
        text = (report / "log.txt").read_text()
        self.assertIn("env-deploy-1010-1 is tagged agent-relay/keep=true", text)
        self.assertIn("env-deploy-40-1 has no agent-relay/run=40-1 tag", text)

    def test_rds_prune_reads_tags_only_for_snapshots_listed_without_them(self):
        snaps = [self.ci(n) for n in range(7)]
        listed = {"env-deploy-1000-1", "env-deploy-1002-1", "env-deploy-1004-1", "env-deploy-1006-1"}
        self.rds_snapshots(snaps, listed=listed)
        p, _, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1000-1", "env-deploy-1001-1", "env-deploy-1002-1"])
        read = re.findall(r"list-tags-for-resource --resource-name \S+:snapshot:(\S+)", self.log())
        # Counting reads the three listed without tags; then each of the three deletes re-reads its own.
        self.assertEqual(sorted(read), sorted(["env-deploy-1001-1", "env-deploy-1003-1", "env-deploy-1005-1"] + deleted))

    def test_rds_prune_listed_tags_with_odd_values(self):
        # Tag values with a tab, a backslash, a quote and a newline survive the trip through the candidate list.
        odd = {"Key": "note", "Value": "a\tb\\\\c \"d\"\ne"}
        snaps = [self.ci(0, tags=json.dumps({"TagList": [odd, {"Key": "agent-relay/run", "Value": "1000-1"},
                                                         {"Key": "agent-relay/keep", "Value": " True "}]}))]
        snaps += [self.ci(n) for n in range(1, 7)]
        self.rds_snapshots(snaps, listed={s[0] for s in snaps})
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1001-1", "env-deploy-1002-1"])
        self.assertIn("env-deploy-1000-1 is tagged agent-relay/keep=true", (report / "log.txt").read_text())

    def test_rds_prune_unreadable_listed_tags_delete_nothing(self):
        # A TagList array in the listing that holds something other than tags is a failed read, as from
        # ListTagsForResource; a TagList that is not an array falls back to ListTagsForResource.
        for body in ('{"TagList": ["x"]}', '{"TagList": [{"Key": 1}]}'):
            with self.subTest(body=body):
                snaps = [self.ci(0, tags=body)] + [self.ci(n) for n in range(1, 8)]
                self.rds_snapshots(snaps, listed={s[0] for s in snaps})
                (self.fake / "log").unlink(missing_ok=True)
                p, report, deleted = self.apply_rds()
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(deleted, [])
                self.assertIn("unreadable tags of env-deploy-1000-1, nothing deleted", (report / "log.txt").read_text())
                self.assertIn("create-db-snapshot", self.log())
        snaps = [self.ci(n) for n in range(7)]
        self.rds_snapshots(snaps, listed={s[0] for s in snaps[1:]})
        page = json.loads((self.fake / "rds-page-0.json").read_text())
        page["DBSnapshots"][0]["TagList"] = None
        (self.fake / "rds-page-0.json").write_text(json.dumps(page))
        (self.fake / "log").unlink(missing_ok=True)
        p, _, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1000-1", "env-deploy-1001-1", "env-deploy-1002-1"])
        self.assertEqual(re.findall(r"list-tags-for-resource --resource-name \S+:snapshot:(\S+)", self.log()),
                         ["env-deploy-1000-1", "env-deploy-1000-1", "env-deploy-1001-1", "env-deploy-1002-1"])

    def test_rds_prune_rereads_tags_before_each_delete(self):
        # The listing is stale for the oldest three: one was tagged keep since, one lost its run tag, one now answers
        # garbage. None of them is deleted; the fourth candidate is, and the apply goes on.
        snaps = [self.ci(n) for n in range(8)]
        retag = {"env-deploy-1000-1": "keep", "env-deploy-1001-1": "none", "env-deploy-1002-1": "not json {"}
        self.rds_snapshots(snaps, listed={s[0] for s in snaps}, retag=retag)
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1003-1"])
        text = (report / "log.txt").read_text()
        self.assertIn("env-deploy-1000-1 is now tagged agent-relay/keep=true, not deleted (continuing)", text)
        self.assertIn("env-deploy-1001-1 no longer has its agent-relay/run tag, not deleted (continuing)", text)
        self.assertIn("unreadable tags of env-deploy-1002-1 on re-read, not deleted (continuing)", text)
        self.assertIn("create-db-snapshot", self.log())

    def test_rds_prune_reread_failure_skips_only_that_delete(self):
        snaps = [self.ci(n) for n in range(7)]
        self.rds_snapshots(snaps, listed={s[0] for s in snaps})
        p, report, deleted = self.apply_rds(FAKE_TAGS_FAIL_ID="env-deploy-1001-1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1000-1", "env-deploy-1002-1"])
        text = (report / "log.txt").read_text()
        self.assertIn("cannot re-read the tags of env-deploy-1001-1, not deleted (continuing)", text)
        self.assertIn("Throttling", text)
        self.assertIn("create-db-snapshot", self.log())

    def test_rds_prune_snapshot_listed_twice_keeps_a_keep_tag_seen_only_on_one_copy(self):
        # The oldest is listed on two pages: the first copy without the keep tag (counted, chosen for deletion), the
        # second with it. The re-read sees the keep tag, so it is not deleted.
        snaps = [self.ci(n) for n in range(6)]
        self.rds_snapshots(snaps, page_size=3, listed={s[0] for s in snaps}, retag={"env-deploy-1000-1": "keep"})
        last = json.loads((self.fake / "rds-page-m1.json").read_text())
        first = json.loads((self.fake / "rds-page-0.json").read_text())["DBSnapshots"][0]
        copy = {**first, "TagList": [{"Key": "agent-relay/run", "Value": "1000-1"},
                                     {"Key": "agent-relay/keep", "Value": "true"}]}
        (self.fake / "rds-page-m1.json").write_text(json.dumps({**last, "DBSnapshots": last["DBSnapshots"] + [copy]}))
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("env-deploy-1000-1", deleted)
        self.assertEqual(deleted, ["env-deploy-1001-1"])
        self.assertIn("env-deploy-1000-1 is now tagged agent-relay/keep=true, not deleted (continuing)",
                      (report / "log.txt").read_text())

    def test_rds_prune_unreadable_listing_deletes_nothing(self):
        self.rds_snapshots([self.ci(n) for n in range(7)])
        (self.fake / "rds-page-0.json").write_text('{"Snapshots": []}')
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, [])
        self.assertIn("unreadable listing of pg, nothing deleted", (report / "log.txt").read_text())

    def test_rds_create_failure_still_fails_the_apply(self):
        self.rds_snapshots([self.ci(n) for n in range(7)])
        p, _, deleted = self.apply_rds(FAKE_CREATE_FAIL="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(len(deleted), 3)
        self.assertIn("create-db-snapshot env-deploy-123-1 failed", p.stderr)
        self.assertNotIn("--wait", self.log())

    def test_keep_snapshot_tags_this_runs_snapshot(self):
        self.rds_snapshots([])
        p, report, _ = self.apply_rds(CI_DEPLOY_KEEP_SNAPSHOT="1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("--db-snapshot-identifier env-deploy-123-1 --tags Key=agent-relay/run,Value=123-1 "
                      "Key=agent-relay/keep,Value=true", self.log())
        self.rds_snapshots([])
        p, _, _ = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("agent-relay/keep", self.log().split("create-db-snapshot")[-1])

    def test_snapshot_keep_is_validated(self):
        # 2**65 prints as 36893488147419103000, which bash arithmetic wraps to -232: it would delete every candidate.
        for keep in (4, 5.5, "30", 0, False, True, [30], 1001, 2 ** 65, 1e308):
            with self.subTest(keep=keep):
                self.config({"type": "rds", "instance": "pg", "keep": keep})
                p, _ = self.run_script("plan")
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("snapshot.keep must be an integer from 5 to 1000", p.stderr)

    def test_snapshot_keep_huge_is_refused_before_any_deletion(self):
        self.rds_snapshots([self.ci(n) for n in range(7)], keep=2 ** 65)
        p, _, deleted = self.apply_rds()
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(deleted, [])
        self.assertIn("snapshot.keep must be an integer from 5 to 1000", p.stderr)
        self.assertFalse((self.fake / "log").exists() and "delete-db-snapshot" in self.log())

    def test_snapshot_keep_at_the_maximum(self):
        self.rds_snapshots([self.ci(n) for n in range(7)], keep=1000)
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, [])
        self.assertIn("7 unprotected env-deploy-* snapshot(s), keep 1000: nothing to delete", (report / "log.txt").read_text())

    def test_rds_prune_endless_listing_deletes_nothing(self):
        # A listing whose Marker never ends stops after 100 pages, and nothing is deleted.
        self.rds_snapshots([self.ci(n) for n in range(7)])
        page = json.loads((self.fake / "rds-page-0.json").read_text())
        (self.fake / "rds-page-0.json").write_text(json.dumps({**page, "Marker": "loop"}))
        (self.fake / "rds-page-loop.json").write_text(json.dumps({"DBSnapshots": [], "Marker": "loop"}))
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, [])
        self.assertIn("more than 100 pages of snapshots of pg, nothing deleted", (report / "log.txt").read_text())
        self.assertIn("create-db-snapshot", self.log())

    def test_snapshot_keep_written_as_a_float(self):
        # 5.0 is an integer value; jq 1.7+ prints it as 5.0, which bash arithmetic would reject.
        self.rds_snapshots([self.ci(n) for n in range(6)], keep=5.0)
        self.assertIn('"keep": 5.0', (self.bundle / "env/deploy.json").read_text())
        p, report, deleted = self.apply_rds()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(deleted, ["env-deploy-1000-1", "env-deploy-1001-1"])
        self.assertIn("6 unprotected env-deploy-* snapshot(s), keep 5: deleting the oldest 2", (report / "log.txt").read_text())

    def test_pre_upgrade_hook_failure_says_no_rollback(self):
        self.render({"a": 2}, DEPLOY)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_UPGRADE_FAIL="1",
                               FAKE_UPGRADE_OUTPUT="Error: UPGRADE FAILED: pre-upgrade hooks failed: job x failed: BackoffLimitExceeded")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("needs no rollback", p.stderr)
        self.assertNotIn("mode=rollback", p.stderr)

    def history(self, entries):
        (self.fake / "history.json").write_text(json.dumps(entries))

    def test_rollback_after_a_pre_upgrade_hook_failure_changes_nothing(self):
        # Revision 8 failed in a pre-upgrade hook; 7 is still deployed and its resources are live. helm rollback would
        # patch 7's completed content-named Jobs, which Kubernetes refuses (immutable selector/template).
        self.history([{"revision": 7, "status": "deployed", "description": "Upgrade complete"},
                      {"revision": 8, "status": "failed", "description": "Upgrade \"agent-relay\" failed: pre-upgrade hooks failed: 1 error occurred:\n\t* job preflight failed: BackoffLimitExceeded"}])
        p, _ = self.run_script("rollback", ROLLBACK_RELEASE="agent-relay", ROLLBACK_REVISION="7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("helm rollback", self.log())
        self.assertIn("nothing to roll back", p.stderr)

    def test_rollback_after_an_applied_failure_still_rolls_back(self):
        for desc, target in (("Upgrade \"agent-relay\" failed: context deadline exceeded", "7"),
                             ("Upgrade \"agent-relay\" failed: pre-upgrade hooks failed: x", "6")):
            (self.fake / "log").write_text("")
            self.history([{"revision": 6, "status": "superseded", "description": "Upgrade complete"},
                          {"revision": 7, "status": "deployed", "description": "Upgrade complete"},
                          {"revision": 8, "status": "failed", "description": desc}])
            p, _ = self.run_script("rollback", ROLLBACK_RELEASE="agent-relay", ROLLBACK_REVISION=target)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn(f"helm rollback agent-relay {target} -n ns --wait", self.log())

    def test_rollback_after_an_applied_then_a_hook_failure_still_rolls_back(self):
        # Revision 8 changed workloads and timed out; revision 9 then failed in a
        # pre-upgrade hook. 7 is still "deployed" but 8's changes are live.
        (self.fake / "log").write_text("")
        self.history([{"revision": 7, "status": "deployed", "description": "Upgrade complete"},
                      {"revision": 8, "status": "failed", "description": "Upgrade \"agent-relay\" failed: context deadline exceeded"},
                      {"revision": 9, "status": "failed", "description": "Upgrade \"agent-relay\" failed: pre-upgrade hooks failed: x"}])
        p, _ = self.run_script("rollback", ROLLBACK_RELEASE="agent-relay", ROLLBACK_REVISION="7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("helm rollback agent-relay 7 -n ns --wait", self.log())

    def test_rollback_after_repeated_hook_failures_changes_nothing(self):
        (self.fake / "log").write_text("")
        hook = "Upgrade \"agent-relay\" failed: pre-upgrade hooks failed: x"
        self.history([{"revision": 7, "status": "deployed", "description": "Upgrade complete"},
                      {"revision": 8, "status": "failed", "description": hook},
                      {"revision": 9, "status": "failed", "description": hook}])
        p, _ = self.run_script("rollback", ROLLBACK_RELEASE="agent-relay", ROLLBACK_REVISION="7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("helm rollback", self.log())
        self.assertIn("nothing to roll back", p.stderr + p.stdout)

    def test_failed_upgrade_names_rollback(self):
        self.render({"a": 2}, DEPLOY)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_UPGRADE_FAIL="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("mode=rollback", p.stderr)

    def test_rollback(self):
        p, _ = self.run_script("rollback", ROLLBACK_RELEASE="agent-relay", ROLLBACK_REVISION="6")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("helm rollback agent-relay 6 -n ns --wait", self.log())
        p, _ = self.run_script("rollback", ROLLBACK_RELEASE="agent-relay", ROLLBACK_REVISION="6; rm")
        self.assertNotEqual(p.returncode, 0)

    def job(self, state, created="2999-01-01T00:00:00Z", release="agent-relay"):
        cond = {"done": [{"type": "Complete", "status": "True"}], "failed": [{"type": "Failed", "status": "True"}], "running": []}[state]
        return {"metadata": {"name": f"migrate-{state}", "creationTimestamp": created,
                             "annotations": {"meta.helm.sh/release-name": release}}, "status": {"conditions": cond}}

    def test_apply_waits_for_release_jobs(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs-0.json").write_text(json.dumps({"items": [self.job("running")]}))
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("done"), self.job("failed", release="other")]}))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="60")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertGreaterEqual(int((self.fake / "jobs-calls").read_text()), 2)

    def test_apply_does_not_wait_for_a_cronjob_job(self):
        # A Job its CronJob started on schedule after the upgrade began (e.g. back-to-back rearm sweeper passes)
        # is not part of the upgrade: still running, it must not hold the apply to the timeout.
        self.render({"a": 2}, DEPLOY)
        sweeper = self.job("running")
        sweeper["metadata"]["name"] = "rearm-sweeper-29945235"
        sweeper["metadata"]["ownerReferences"] = [{"kind": "CronJob", "name": "rearm-sweeper"}]
        sweeper["metadata"]["labels"] = {"app.kubernetes.io/instance": "agent-relay"}
        (self.fake / "jobs.json").write_text(json.dumps({"items": [sweeper, self.job("done")]}))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("jobs still running at the timeout", p.stderr)
        self.assertIn("job migrate-done: complete", p.stderr)
        # A running Helm-rendered Job (no CronJob owner) still holds it to the timeout.
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("running")]}))
        self.state({"a": 1}, DEPLOY)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("jobs still running at the timeout: migrate-running", p.stderr)

    def test_apply_records_job_logs_and_pods_without_credentials(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("done")]}))
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="60")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("job migrate-done: complete", p.stderr)
        jobs = (report / "jobs.txt").read_text()
        self.assertIn("### job migrate-done Complete", jobs)
        self.assertIn("applied 0049_x", jobs)
        self.assertIn("migrations done, exit 0", jobs)
        self.assertIn('{"applied":["0074_exchange_tokens.sql"]}', jobs)
        self.assertEqual(jobs.count("[line withheld: may contain a credential]"), 5)
        self.assertEqual(jobs.count("### job migrate-done"), 1)
        for f in report.rglob("*"):
            if f.is_file():
                for secret in ("JOBSECRET", "JOBPW2", "JOBPW3", "JOBPW4", "JOBPW5"):
                    self.assertNotIn(secret, f.read_text(errors="ignore"))
        lines = [json.loads(l) for l in (report / "state.jsonl").read_text().splitlines()]
        self.assertIn({"pod": "web-1", "ready": True, "restarts": 2, "imageIDs": ["img@sha256:abc"]}, lines)
        self.assertIn("Complete", [l.get("state") for l in lines if l.get("job") == "migrate-done"])

    def test_apply_without_new_jobs_says_so_and_still_records_old_ones(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("done", created="2000-01-01T00:00:00Z")]}))
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="60")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("no Jobs created by this upgrade", p.stderr)
        self.assertIn("### job migrate-done Complete", (report / "jobs.txt").read_text())

    def test_apply_survives_unavailable_job_logs(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("done")]}))
        (self.fake / "logs-fail").write_text("")
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="60")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("logs of job migrate-done unavailable", p.stderr)
        self.assertIn("[log unavailable: kubectl logs failed]", (report / "jobs.txt").read_text())

    def cron_job(self, name, state="done"):
        j = self.job(state)
        j["metadata"].update(name=name, ownerReferences=[{"kind": "CronJob", "name": "sweeper"}])
        return j

    def test_a_finished_job_with_no_pod_is_recorded_without_waiting_for_its_log(self):
        # Finished CronJob Jobs whose pods are gone: kubectl logs would wait --pod-running-timeout (20s) on each.
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs.json").write_text(json.dumps({"items": [
            self.job("done"), self.cron_job("sweeper-1"), self.cron_job("sweeper-2", "failed")]}))
        (self.fake / "job-pods.json").write_text(json.dumps({"items": [
            {"metadata": {"name": "migrate-done-x", "labels": {"job-name": "migrate-done"}}}]}))
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="60")
        self.assertEqual(p.returncode, 0, p.stderr)
        jobs = (report / "jobs.txt").read_text()
        for name, state in (("sweeper-1", "Complete"), ("sweeper-2", "Failed")):
            self.assertIn(f"### job {name} {state}\n[log unavailable: no pod left]\n", jobs)
            self.assertIn(f"evidence: logs of job {name} unavailable: no pod left (not fatal)", p.stderr)
            self.assertNotIn(f"logs job/{name}", self.log())
        self.assertIn("migrations done, exit 0", jobs)  # the Job with a pod keeps its log
        self.assertEqual(self.log().count("get pods -l job-name"), 1)  # listed once per release
        self.assertIn("logs job/migrate-done --all-containers --tail=40 --pod-running-timeout=5s", self.log())
        lines = [json.loads(l) for l in (report / "state.jsonl").read_text().splitlines()]
        self.assertEqual({l["job"] for l in lines if "job" in l}, {"migrate-done", "sweeper-1", "sweeper-2"})

    def test_newer_job_name_label_and_an_active_job_without_a_pod(self):
        self.render({"a": 2}, DEPLOY)
        active = self.cron_job("sweeper-3", "running")  # may be starting its pod: its log is still read
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("done"), active]}))
        (self.fake / "job-pods.json").write_text(json.dumps({"items": [
            {"metadata": {"name": "p", "labels": {"batch.kubernetes.io/job-name": "migrate-done", "job-name": "migrate-done"}}}]}))
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="60")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("logs job/migrate-done", self.log())
        self.assertIn("logs job/sweeper-3", self.log())
        self.assertNotIn("no pod left", (report / "jobs.txt").read_text())

    def test_when_the_pod_list_fails_every_log_is_still_read(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("done"), self.cron_job("sweeper-1")]}))
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", JOB_TIMEOUT_SECONDS="60",
                                    FAKE_JOB_PODS_FAIL="1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("could not list Job pods of agent-relay", p.stderr)
        self.assertIn("logs job/migrate-done", self.log())
        self.assertIn("logs job/sweeper-1", self.log())
        self.assertNotIn("no pod left", (report / "jobs.txt").read_text())

    def test_a_failed_job_without_a_pod_still_fails_the_apply(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("failed")]}))
        (self.fake / "job-pods.json").write_text(json.dumps({"items": []}))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("migrate-failed", p.stderr)

    def test_apply_fails_on_failed_release_job(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "jobs.json").write_text(json.dumps({"items": [self.job("failed")]}))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("migrate-failed", p.stderr)

    def test_status_error_is_not_a_missing_release(self):
        p, _ = self.run_script("plan", FAKE_STATUS_ERROR="Kubernetes cluster unreachable")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("cluster unreachable", p.stderr)

    def test_redirect_is_not_healthy(self):
        p, _ = self.run_script("rollback", ROLLBACK_RELEASE="agent-relay", ROLLBACK_REVISION="6", FAKE_HTTP="302",
                               HEALTH_TRIES="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("did not return 2xx", p.stderr)

    def test_live_state_never_in_report(self):
        self.state({"db": {"pw": "LIVEPW"}}, SECRET)
        self.render({"db": {"pw": "LIVEPW"}}, "{{ bad")  # render error in the comparer path
        p, report = self.run_script("plan")
        self.assertNotEqual(p.returncode, 0)
        for f in report.rglob("*"):
            if f.is_file():
                self.assertNotIn("LIVEPW", f.read_text(errors="ignore"))
                self.assertNotIn("TElWRVBX", f.read_text(errors="ignore"))

    def secrets_config(self, generate=True):
        cfg = json.loads((self.bundle / "env/deploy.json").read_text())
        entry = {"source": "env/upload-witness-key", "targets": [
            {"namespace": "ns", "name": "agent-relay-upload-witness", "key": "upload-witness-key"},
            {"namespace": "ns", "name": "agent-relay-ingest-edge-runtime", "key": "upload-witness-key"}]}
        if generate:
            entry["generate"] = "base64url-32"
        cfg["secrets"] = [entry]
        (self.bundle / "env/deploy.json").write_text(json.dumps(cfg))

    def test_secret_generated_once_and_copied_to_every_target(self):
        import base64
        self.render({"a": 2}, DEPLOY)
        self.secrets_config()
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        value = (self.fake / "sm-env_upload-witness-key").read_text()
        self.assertEqual(len(base64.urlsafe_b64decode(value + "=")), 32)
        self.assertNotIn("=", value)
        text, docs, dec = (self.fake / "applied-secrets").read_text(), [], json.JSONDecoder()
        i = 0
        while text[i:].strip():
            i += len(text[i:]) - len(text[i:].lstrip())
            doc, n = dec.raw_decode(text, i)
            docs.append(doc)
            i = n
        self.assertEqual({d["metadata"]["name"] for d in docs}, {"agent-relay-upload-witness", "agent-relay-ingest-edge-runtime"})
        self.assertEqual({base64.b64decode(d["data"]["upload-witness-key"]).decode() for d in docs}, {value})
        self.assertEqual(list(docs[0]["data"]), ["upload-witness-key"])  # only that key: others untouched
        self.assertNotIn("type", docs[0])  # an existing Secret keeps its type
        for text in (p.stderr, self.log(), (report / "log.txt").read_text()):
            self.assertNotIn(value, text)
        # second apply reuses the stored value
        self.state({"a": 1}, DEPLOY, revision=8)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=8")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.log().count("create-secret"), 1)

    def test_two_keys_in_one_secret_use_separate_managers_and_keep_newlines(self):
        import base64
        self.render({"a": 2}, DEPLOY)
        (self.fake / "sm-env_a").write_text("token-a\n")
        (self.fake / "sm-env_b").write_text("token-b")
        cfg = json.loads((self.bundle / "env/deploy.json").read_text())
        cfg["secrets"] = [{"source": "env/a", "targets": [{"namespace": "ns", "name": "runtime", "key": "a"}]},
                          {"source": "env/b", "targets": [{"namespace": "ns", "name": "runtime", "key": "b"}]}]
        (self.bundle / "env/deploy.json").write_text(json.dumps(cfg))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(sorted((self.fake / "managers").read_text().split()),  # written in parallel: any order
                         ["field-manager=ci-deploy-secret-a", "field-manager=ci-deploy-secret-b"])
        self.assertIn(base64.b64encode(b"token-a\n").decode(), (self.fake / "applied-secrets").read_text())

    def test_field_manager_fits_for_long_keys(self):
        key = "k" * 200
        out = subprocess.run(["bash", "-c", f'eval "$(sed -n "/^field_manager(){{/,/^}}/p" {SELFHOST / "ci-deploy.sh"})"; field_manager {key}; echo; field_manager short'],
                             capture_output=True, text=True, check=True).stdout.split()
        self.assertLessEqual(len(out[0]), 128)
        self.assertEqual(out[1], "ci-deploy-secret-short")

    def test_missing_secret_without_generate_fails(self):
        self.render({"a": 2}, DEPLOY)
        self.secrets_config(generate=False)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("no generate rule", p.stderr)
        self.assertNotIn("--wait", self.log())  # stopped before the upgrade

    def many_secrets(self, n, generate=False, keys_per_source=1):
        cfg = json.loads((self.bundle / "env/deploy.json").read_text())
        cfg["secrets"] = []
        for i in range(n):
            entry = {"source": f"env/s{i}", "targets": [
                {"namespace": "ns", "name": "runtime", "key": f"k{i}-{t}"} for t in range(keys_per_source)]}
            if generate:
                entry["generate"] = "base64url-32"
            else:
                (self.fake / f"sm-env_s{i}").write_text(f"value-{i}")
            cfg["secrets"].append(entry)
        (self.bundle / "env/deploy.json").write_text(json.dumps(cfg))

    def upgraded(self):
        return [l for l in self.log().splitlines() if l.startswith("helm upgrade") and "--dry-run" not in l]

    def applied(self):
        dec, text, docs, i = json.JSONDecoder(), (self.fake / "applied-secrets").read_text(), [], 0
        while text[i:].strip():
            i += len(text[i:]) - len(text[i:].lstrip())
            doc, i = dec.raw_decode(text, i)
            docs.append(doc)
        return {k: base64.b64decode(v).decode() for d in docs for k, v in d["data"].items()}

    def test_secret_writes_run_at_most_the_limit_at_once(self):
        self.render({"a": 2}, DEPLOY)
        self.many_secrets(4, keys_per_source=2)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", CI_DEPLOY_JOBS="3", FAKE_APPLY_SLEEP="0.5")
        self.assertEqual(p.returncode, 0, p.stderr)
        inflight = [int(x) for x in (self.fake / "inflight-max").read_text().split()]
        self.assertEqual(len(inflight), 8)
        self.assertLessEqual(max(inflight), 3)
        self.assertGreaterEqual(max(inflight), 2)  # they did overlap
        self.assertEqual(self.applied(), {f"k{i}-{t}": f"value-{i}" for i in range(4) for t in range(2)})
        self.assertEqual(len(set((self.fake / "managers").read_text().split())), 8)  # one field manager per key
        # CI_DEPLOY_JOBS=1: one at a time
        (self.fake / "inflight-max").unlink()
        self.state({"a": 1}, DEPLOY, revision=7)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", CI_DEPLOY_JOBS="1", FAKE_APPLY_SLEEP="0.1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(max(int(x) for x in (self.fake / "inflight-max").read_text().split()), 1)

    def test_a_bad_parallelism_setting_is_refused(self):
        p, _ = self.run_script("plan", CI_DEPLOY_JOBS="0")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("CI_DEPLOY_JOBS must be a number", p.stderr)

    def test_a_failed_secret_write_stops_the_deploy_before_helm(self):
        self.render({"a": 2}, DEPLOY)
        self.many_secrets(8)
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_APPLY_FAIL="k5-0")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("writing ns/runtime/k5-0 failed", p.stderr)
        self.assertIn("nothing upgraded", p.stderr)
        self.assertEqual(self.upgraded(), [])
        self.assertNotIn("plan RBAC", (report / "log.txt").read_text())

    def test_a_killed_secret_writer_counts_as_a_failure(self):
        self.render({"a": 2}, DEPLOY)
        self.many_secrets(4)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_APPLY_KILL="k2-0")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("nothing upgraded", p.stderr)
        self.assertEqual(self.upgraded(), [])

    def test_a_killed_secret_reader_counts_as_a_failure(self):
        self.render({"a": 2}, DEPLOY)
        self.many_secrets(4)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_SM_KILL="env/s1")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("no Kubernetes Secret was written", p.stderr)
        self.assertFalse((self.fake / "applied-secrets").exists())
        self.assertEqual(self.upgraded(), [])

    def test_a_failed_create_or_read_back_stops_before_any_write(self):
        self.render({"a": 2}, DEPLOY)
        for env, message in (({"FAKE_SM_CREATE_FAIL": "1"}, "creating env/s0 failed"),
                             ({"FAKE_SM_READBACK_FAIL": "1"}, "reading env/s0 after creating it failed")):
            for f in self.fake.glob("sm-*"):
                f.unlink()
            for f in self.fake.glob("readback-fail-*"):
                f.unlink()
            self.many_secrets(1, generate=True)
            p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", **env)
            self.assertEqual(p.returncode, 1, (env, p.stderr))
            self.assertIn(message, p.stderr)
            self.assertFalse((self.fake / "applied-secrets").exists())
            self.assertEqual(self.upgraded(), [])

    def test_an_empty_secret_value_is_refused(self):
        self.render({"a": 2}, DEPLOY)
        self.many_secrets(2)
        (self.fake / "sm-env_s1").write_text("")
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("env/s1 has no string value", p.stderr)
        self.assertFalse((self.fake / "applied-secrets").exists())
        self.assertEqual(self.upgraded(), [])

    def test_a_key_named_by_two_sources_gets_the_last_value_once(self):
        self.render({"a": 2}, DEPLOY)
        (self.fake / "sm-env_old").write_text("old-value")
        (self.fake / "sm-env_new").write_text("new-value")
        cfg = json.loads((self.bundle / "env/deploy.json").read_text())
        target = {"namespace": "ns", "name": "runtime", "key": "token"}
        cfg["secrets"] = [{"source": "env/old", "targets": [target]}, {"source": "env/new", "targets": [target]}]
        (self.bundle / "env/deploy.json").write_text(json.dumps(cfg))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_APPLY_SLEEP="0.2")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.applied(), {"token": "new-value"})
        self.assertEqual((self.fake / "managers").read_text().split(), ["field-manager=ci-deploy-secret-token"])
        self.assertIn("ns/runtime[token] is named by more than one source; the last, env/new, is written", p.stderr)

    def test_a_failed_secret_read_writes_no_key_and_stops_before_helm(self):
        self.render({"a": 2}, DEPLOY)
        self.many_secrets(8)
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_SM_FAIL="env/s6")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn("reading env/s6 failed", p.stderr)
        self.assertIn("AccessDeniedException", p.stderr)
        self.assertFalse((self.fake / "applied-secrets").exists())  # every read finishes before any write
        self.assertEqual(self.upgraded(), [])

    def test_parallel_generated_secrets_keep_their_own_values(self):
        # Each read has its own temp files: six sources generated at once each land in their own targets.
        self.render({"a": 2}, DEPLOY)
        self.many_secrets(6, generate=True)
        p, report = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7", FAKE_SM_SLEEP="0.3")
        self.assertEqual(p.returncode, 0, p.stderr)
        stored = {i: (self.fake / f"sm-env_s{i}").read_text() for i in range(6)}
        self.assertEqual(len(set(stored.values())), 6)
        self.assertEqual(self.applied(), {f"k{i}-0": stored[i] for i in range(6)})
        self.assertEqual(self.log().count("create-secret"), 6)
        for text in (p.stderr, p.stdout, self.log(), (report / "log.txt").read_text()):  # argv and logs
            for v in stored.values():
                self.assertNotIn(v, text)

    def test_a_source_named_twice_is_generated_once(self):
        self.render({"a": 2}, DEPLOY)
        cfg = json.loads((self.bundle / "env/deploy.json").read_text())
        cfg["secrets"] = [{"source": "env/shared", "generate": "base64url-32",
                           "targets": [{"namespace": "ns", "name": "a", "key": "one"}]},
                          {"source": "env/shared", "targets": [{"namespace": "ns", "name": "b", "key": "two"}]}]
        (self.bundle / "env/deploy.json").write_text(json.dumps(cfg))
        p, _ = self.run_script("apply", EXPECT_REVISIONS="agent-relay=7")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.log().count("create-secret"), 1)
        self.assertEqual(self.log().count("get-secret-value --secret-id env/shared"), 2)  # the miss, then the read back
        value = (self.fake / "sm-env_shared").read_text()
        self.assertEqual(self.applied(), {"one": value, "two": value})

    def test_plan_lists_secrets_without_values(self):
        self.secrets_config()
        p, report = self.run_script("plan")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("`env/upload-witness-key` -> `ns/agent-relay-upload-witness[upload-witness-key]`", (report / "plan.md").read_text())
        self.assertNotIn("secretsmanager", self.log())  # plan never reads Secrets Manager

    def test_path_outside_bundle_refused(self):
        cfg = json.loads((self.bundle / "env/deploy.json").read_text())
        cfg["releases"][0]["values"] = ["../../etc/passwd"]
        (self.bundle / "env/deploy.json").write_text(json.dumps(cfg))
        p, _ = self.run_script("plan")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("escapes the bundle", p.stderr)


class BundleTest(unittest.TestCase):
    def test_bundle_is_deterministic(self):
        with tempfile.TemporaryDirectory() as d:
            infra, env = Path(d, "infra"), Path(d, "env")
            (infra / "charts/c").mkdir(parents=True)
            (infra / "scripts/selfhost").mkdir(parents=True)
            (infra / "charts/c/Chart.yaml").write_text("name: c\n")
            (infra / "scripts/selfhost/x.sh").write_text("true\n")
            env.mkdir()
            (env / "deploy.json").write_text("{}")
            run = lambda out: subprocess.run(["bash", str(SELFHOST / "ci-deploy-run.sh"), "bundle", str(infra), str(infra), str(env),
                                              str(Path(d, out))], capture_output=True, text=True, check=True).stdout.strip()
            first = run("a.tgz")
            os.utime(infra / "charts/c/Chart.yaml", (1, 1))  # a fresh checkout has other mtimes
            self.assertEqual(first, run("b.tgz"))
            self.assertRegex(first, r"^[0-9a-f]{64}$")
            (env / "deploy.json").write_text('{"x": 1}')
            self.assertNotEqual(first, run("c.tgz"))


class PlanCapacity(unittest.TestCase):
    def invoke(self, reason="limit", project="agentrelay-staging-deploy-plan", key="plan-bundles/42.tgz"):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "bundle").write_text("bundle")
            (root / "sleep").write_text('#!/bin/bash\necho "$1" >> waits\n')
            (root / "aws").write_text("""#!/bin/bash
case "$1 $2" in
  "s3 cp") [[ "$*" != *--recursive* ]] || touch report/log.txt ;;
  "codebuild start-build")
    echo start >> calls
    if [[ "$FAIL" == limit && $(wc -l < calls) -gt 1 ]]; then echo accepted; exit 0; fi
    if [[ "$FAIL" == timeout ]]; then echo "network timeout" >&2; exit 255; fi
    if [[ "$FAIL" == iam ]]; then echo "AccessDenied" >&2; exit 254; fi
    if [[ "$FAIL" == ambiguous ]]; then echo accepted; fi
    echo "aws: [ERROR]: An error occurred (AccountLimitExceededException) when calling the StartBuild operation: Concurrent build limit exceeded. This build project has a limit of 1 concurrent build(s)." >&2
    exit 254 ;;
  "codebuild batch-get-builds")
    if [[ "$*" == *buildStatus* ]]; then echo "SUCCEEDED None"; else echo plan; fi ;;
  *) exit 9 ;;
esac
""")
            for path in ("aws", "sleep"):
                (root / path).chmod(0o700)
            r = subprocess.run(["bash", str(SELFHOST / "ci-deploy-run.sh"), "start",
                                project, "bucket", key, "bundle", "report"], cwd=root, timeout=10,
                               env=dict(os.environ, RUN_ID="42", LOG_GROUP="test", FAIL=reason,
                                        PATH=temp + os.pathsep + os.environ["PATH"]), capture_output=True)
            waits = (root / "waits").read_text().splitlines() if (root / "waits").exists() else []
            return r.returncode, len((root / "calls").read_text().splitlines()), waits

    def test_one_slot_plan_capacity(self):
        self.assertEqual(self.invoke(), (0, 2, ["15"]))
        self.assertEqual(self.invoke("busy"), (254, 13, ["15"] * 12))

    def test_no_retry_for_other_failures_or_targets(self):
        self.assertEqual(self.invoke("timeout"), (255, 1, []))
        for opts in [dict(reason="iam"), dict(reason="ambiguous"),
                     dict(key="apply-bundles/42.tgz"), dict(project="agentrelay-prod-deploy-plan")]:
            self.assertEqual(self.invoke(**opts), (254, 1, []))


if __name__ == "__main__":
    unittest.main()
