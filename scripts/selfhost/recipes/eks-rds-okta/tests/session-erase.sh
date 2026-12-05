#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are read inside the eval'd expect strings
# Offline tests for 08-session-erase.sh: no cluster, no AWS. Python stubs stand
# in for kubectl, helm and aws and keep a small "cluster" in $W (Helm values,
# Deployment env, Secrets) so the stages run end to end. Run on its own
# (bash tests/session-erase.sh) or through tests/offline.sh.
set -uo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$KIT/../../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }

SK="$T/kit"; W="$T/w"; mkdir -p "$SK" "$W" "$T/bin" "$T/state"
cp -R "$KIT"/*.sh "$KIT"/redact.py "$KIT"/vendor "$SK"/
( cd "$SK/vendor" && while read -r _ path; do
    [[ -f "$path" ]] || { mkdir -p "$(dirname "$path")"; cp "$REPO/$path" "$path"; }; done < SHA256SUMS
  : > SHA256SUMS
  for f in scripts/selfhost/configure-rds.sh scripts/selfhost/eks-alb-ingress.sh scripts/support/diagnose-install.py; do
    printf '%s  %s\n' "$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | cut -d' ' -f1)" "$f" >> SHA256SUMS; done )
cat > "$SK/env.sh" <<X
export KUBE_CONTEXT=stub EKS_CLUSTER=stub AWS_REGION=us-west-2 NAMESPACE=agent-relay RELEASE=agent-relay
export RELEASE_VERSION=2026.11.24 HELM_CHART=oci://example/agent-relay CHART_VERSION=0.7.91
export HELM_EXTRA_VALUES="values-eks.yaml values-eks-native.yaml" VALUES=$T/values.yaml ADMIN_EMAIL=admin@example.org
export RDS_HOST=db.example.org OPENSEARCH_DOMAIN=search-domain DOMAIN=ar.example.org
export STATE_DIR=$T/state
X
VALUES0='relay-control:
  dashboardUrl: https://ar.example.org/
sessions-pipeline:
  ingestEdge:
    enabled: true'
printf '%s\n' "$VALUES0" > "$T/values.yaml"

# The stub "cluster": Helm values and Deployment env derive from state.json.
cat > "$T/bin/stubstate.py" <<'X'
import json, os
W = os.environ["W"]
P = os.path.join(W, "state.json")
DEFAULT = {"fence": False, "bytes": False, "api": False, "handoff": False, "url": "",
           "apiSecret": "", "s3Secret": "", "pgSecret": "", "osSecret": "", "revision": 7}
def load():
    s = dict(DEFAULT)
    if os.path.exists(P): s.update(json.load(open(P)))
    return s
def save(s): json.dump(s, open(P, "w"))
def env(name): return os.environ.get(name, "")
def values(s):
    backend = env("STUB_BACKEND") or "opensearch"
    netpol = env("STUB_NETPOL") == "1"
    site = env("STUB_SITE") == "1"   # a site: block names bucket + region; the subchart region default stays us-east-1
    return {
      "site": {"sessionsBucket": "site-bucket", "region": "eu-west-1"} if site else {"sessionsBucket": "", "region": ""},
      "components": {"sessionsPipeline": True, "control": True},
      "global": {"operatorSessionErase": {"fenceEnforced": s["fence"]}},
      "sessions-pipeline": {
        "ingestEdge": {"enabled": True, "admission": {"mode": "sync"}, "uploadDirect": {"mode": "off"},
                       "postgres": {"poolMax": 4}, "keyRoot": "96bulls", "fullnameOverride": "",
                       "locker": {"provider": "s3", "bucket": "" if site else "sessions-bucket", "region": "us-east-1" if site else (env("STUB_REGION") or "us-west-2")},
                       "networkPolicy": {"enabled": netpol, "ingressFrom": [{"podSelector": {"matchLabels": {"app": "relay-webapp"}}}] if netpol else []}},
        "sessionReadApi": {"enabled": True, "search": {"clickhouse": {"enabled": False}}},
        "searchIndexer": {"enabled": backend == "opensearch", "search": {"backend": "opensearch"}},
        "nativeConsumer": {"enabled": backend == "postgres"},
        "alleyoop": {"deployment": {"enabled": False}, "ingest": {"replicas": 1}},
        "worker": {"components": {"referee": {"enabled": True, "replicas": 1 if env("STUB_WORKER_ACTIVE") else 0}},
                   "sessionAnalysis": {"enabled": False}},
        "operatorSessionErase": {
          "api": {"enabled": s["api"], "existingSecret": s["apiSecret"], "secretKey": "SESSION_ERASE_API_SECRET", "previousSecretKey": ""},
          "bytes": {"enabled": s["bytes"],
                    "s3Credentials": {"existingSecret": s["s3Secret"], "accessKeyIdKey": "SESSION_ERASE_S3_ACCESS_KEY_ID", "secretAccessKeyKey": "SESSION_ERASE_S3_SECRET_ACCESS_KEY"},
                    "postgresSearch": {"existingSecret": s["pgSecret"], "urlKey": "SESSION_ERASE_SEARCH_POSTGRES_URL"},
                    "opensearch": {"existingSecret": s["osSecret"], "usernameKey": "SESSION_ERASE_OPENSEARCH_USERNAME", "passwordKey": "SESSION_ERASE_OPENSEARCH_PASSWORD"}}}},
      "relay-control": {"historyUpload": {"mode": "off"},
                        "sessionErasureApi": {"enabled": s["handoff"], "url": s["url"], "existingSecret": s["apiSecret"] if s["handoff"] else "", "secretKey": "SESSION_ERASE_API_SECRET"}},
    }
def workload_env(role, f):
    e = []
    if f["fence"] and role in ("reader", "consumer", "ingest"): e.append({"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"})
    if role == "ingest" and f["api"]:
        e += [{"name": "SESSION_ERASE_API_ENABLED", "value": "1"},
              {"name": "SESSION_ERASE_API_SECRET", "valueFrom": {"secretKeyRef": {"name": f["apiSecret"], "key": "SESSION_ERASE_API_SECRET"}}}]
    if role == "ingest" and f["bytes"]:
        e += [{"name": "SESSION_ERASE_BYTES_ENABLED", "value": "1"},
              {"name": "SESSION_ERASE_S3_ACCESS_KEY_ID", "valueFrom": {"secretKeyRef": {"name": f["s3Secret"], "key": "SESSION_ERASE_S3_ACCESS_KEY_ID"}}}]
    if role == "control" and f["handoff"]:
        e += [{"name": "SESSION_ERASE_API_URL", "value": f["url"]},
              {"name": "SESSION_ERASE_API_SECRET", "valueFrom": {"secretKeyRef": {"name": f["apiSecret"], "key": "SESSION_ERASE_API_SECRET"}}}]
    return e
WORKLOADS = [("agent-relay-read-api", "read-api", "reader"), ("agent-relay-search-indexer", "search-indexer", "consumer"),
             ("agent-relay-ingest-edge", "ingest-edge", "ingest"), ("relay-control", "", "control")]
X

cat > "$T/bin/helm" <<'X'
#!/usr/bin/env python3
import json, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stubstate as S
a = sys.argv[1:]; W = os.environ["W"]
open(os.path.join(W, "helm.log"), "a").write(" ".join(a) + "\n")
st = S.load()
def files():
    return [a[i + 1] for i, x in enumerate(a) if x == "-f"]
if "list" in a:
    print(json.dumps([{"name": "agent-relay", "revision": str(st["revision"]), "status": os.environ.get("STUB_STATUS", "deployed"),
                       "chart": "agent-relay-" + (os.environ.get("STUB_CHART") or "0.7.91")}])); sys.exit(0)
if "get" in a and "values" in a:
    print(json.dumps(S.values(st))); sys.exit(0)
if "pull" in a:
    d = os.path.join(a[a.index("--untardir") + 1], "agent-relay"); os.makedirs(d, exist_ok=True)
    for n in ("Chart.yaml", "values-eks.yaml", "values-eks-native.yaml"): open(os.path.join(d, n), "w").write("{}\n")
    sys.exit(0)
FLAGS = {"fence": r'fenceEnforced["\']?\s*:\s*(true|false)',
         "bytes": r'(?<![A-Za-z])["\']?bytes["\']?\s*:\s*\{?\s*["\']?enabled["\']?\s*:\s*(true|false)',
         "api": r'(?<![A-Za-z])["\']?api["\']?\s*:\s*\{?\s*["\']?enabled["\']?\s*:\s*(true|false)',
         "handoff": r'sessionErasureApi["\']?\s*:\s*\{?\s*["\']?enabled["\']?\s*:\s*(true|false)'}
def fold(base):
    f = {k: False for k in FLAGS}; f.update(base)
    for p in files():
        t = open(p).read()
        for k, rx in FLAGS.items():
            m = re.findall(rx, t)
            if m: f[k] = m[-1] == "true"
    return f
if "template" in a:
    if os.environ.get("STUB_RENDER_FAIL"):
        print("Error: execution error at (agent-relay/charts/sessions-pipeline): " + os.environ["STUB_RENDER_FAIL"], file=sys.stderr); sys.exit(1)
    f = fold({})
    if (f["api"] or f["bytes"]) and not f["fence"]:
        print("Error: operatorSessionErase API or bytes requires global.operatorSessionErase.fenceEnforced=true", file=sys.stderr); sys.exit(1)
    if f["api"] != f["handoff"]:
        print("Error: sessions-pipeline.operatorSessionErase.api.enabled and relay-control.sessionErasureApi.enabled must be enabled together", file=sys.stderr); sys.exit(1)
    if f["fence"] and os.environ.get("STUB_WORKER_ACTIVE"):
        print("Error: operator session erase requires every legacy worker Deployment scaled to zero; worker.components.referee is active", file=sys.stderr); sys.exit(1)
    f.update({"apiSecret": "x", "s3Secret": "x", "url": "http://x"})
    docs = []
    for name, comp, role in S.WORKLOADS:
        env = "".join("\n            - name: %s" % e["name"] for e in S.workload_env(role, f))
        lab = "\n  labels:\n    app.kubernetes.io/component: %s" % comp if comp else ""
        docs.append("apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: %s%s\nspec:\n  template:\n    spec:\n      containers:\n        - name: c\n          env:%s\n            - name: OTHER" % (name, lab, env))
    docs.append("apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: agent-relay-hoopdb-migrate\n  labels:\n    app.kubernetes.io/component: migration\nspec: {}")
    print("---\n" + "\n---\n".join(docs)); sys.exit(0)
if "upgrade" in a:
    if os.environ.get("STUB_HELM_UPGRADE_FAIL"):
        print("Error: UPGRADE FAILED: pre-upgrade hooks failed", file=sys.stderr); sys.exit(1)
    if "--reuse-values" not in a: print("stub: only --reuse-values upgrades are expected", file=sys.stderr); sys.exit(3)
    o = json.load(open(files()[-1]))
    sp = o.get("sessions-pipeline", {}).get("operatorSessionErase", {}); rc = o.get("relay-control", {}).get("sessionErasureApi", {})
    g = o.get("global", {}).get("operatorSessionErase", {})
    if "fenceEnforced" in g: st["fence"] = g["fenceEnforced"]
    b = sp.get("bytes", {})
    if "enabled" in b: st["bytes"] = b["enabled"]
    st["s3Secret"] = b.get("s3Credentials", {}).get("existingSecret", st["s3Secret"])
    st["pgSecret"] = b.get("postgresSearch", {}).get("existingSecret", st["pgSecret"])
    st["osSecret"] = b.get("opensearch", {}).get("existingSecret", st["osSecret"])
    ap = sp.get("api", {})
    if "enabled" in ap: st["api"] = ap["enabled"]
    st["apiSecret"] = ap.get("existingSecret", st["apiSecret"])
    if "enabled" in rc: st["handoff"] = rc["enabled"]
    st["url"] = rc.get("url", st["url"]); st["revision"] += 1
    S.save(st); print("Release \"agent-relay\" has been upgraded."); sys.exit(0)
sys.exit(0)
X

cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env python3
import base64, json, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stubstate as S
a = sys.argv[1:]; W = os.environ["W"]; SEC = os.path.join(W, "secrets")
open(os.path.join(W, "k.log"), "a").write(" ".join(a) + "\n")
st = S.load(); j = " ".join(a)
def secret_dir(n): return os.path.join(SEC, n)
def notfound(n): print('Error from server (NotFound): secrets "%s" not found' % n, file=sys.stderr); sys.exit(1)
def data(n):
    d = secret_dir(n)
    return {k: base64.b64encode(open(os.path.join(d, k), "rb").read()).decode() for k in sorted(os.listdir(d))}
if "get" in a and "deploy" in a and "json" in a:
    items = []
    for name, comp, role in S.WORKLOADS:
        env = S.workload_env(role, st)
        if os.environ.get("STUB_DRIFT") and role == "reader": env = []
        lab = {"app.kubernetes.io/component": comp} if comp else {"app.kubernetes.io/name": "relay-control"}
        items.append({"metadata": {"name": name, "labels": lab}, "spec": {"replicas": 1, "template": {"spec": {"containers": [{"name": "c", "env": env}]}}}, "status": {"readyReplicas": 1}})
    if os.environ.get("STUB_WORKER_ACTIVE"):
        items.append({"metadata": {"name": "agent-relay-session-status-worker", "labels": {"app.kubernetes.io/name": "sessions-pipeline-worker", "app.kubernetes.io/component": "session-status-worker"}},
                      "spec": {"replicas": 1, "template": {"spec": {"containers": [{"name": "c"}]}}}, "status": {"readyReplicas": 1}})
    print(json.dumps({"items": items})); sys.exit(0)
if "get" in a and "deploy" in a and "jsonpath" in j:
    for name, _, _ in S.WORKLOADS: print(name + " ghcr.io/example/img@sha256:" + "0" * 64)
    sys.exit(0)
if "get" in a and "jobs" in a:
    env = [{"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"}] if os.environ.get("STUB_JOB_FENCE") else []
    print(json.dumps({"items": [{"metadata": {"name": "agent-relay-hoopdb-migrate"}, "spec": {"template": {"spec": {"containers": [{"name": "m", "env": env}]}}}}]})); sys.exit(0)
if "get" in a and "secret" in a:
    n = a[a.index("secret") + 1]
    if not os.path.isdir(secret_dir(n)): notfound(n)
    d = data(n)
    m = re.search(r'index \.data "([^"]+)"', j)
    if m: sys.stdout.write(d.get(m.group(1), "")); sys.exit(0)
    if "range $k" in j:
        for k, v in d.items(): print(k, len(v))
        sys.exit(0)
    m = re.search(r'jsonpath=\{\.data\.([^}]+)\}', j)
    if m: sys.stdout.write(d.get(m.group(1), "")); sys.exit(0)
    if "json" in a:
        print(json.dumps({"type": "Opaque", "metadata": {"name": n, "namespace": "agent-relay"}, "data": d})); sys.exit(0)
    sys.exit(0)
if "create" in a and "secret" in a:
    n = a[a.index("generic") + 1]
    if os.path.isdir(secret_dir(n)): print('Error from server (AlreadyExists): secrets "%s" already exists' % n, file=sys.stderr); sys.exit(1)
    os.makedirs(secret_dir(n))
    for x in a:
        if x.startswith("--from-file="):
            k, p = x[len("--from-file="):].split("=", 1)
            open(os.path.join(secret_dir(n), k), "wb").write(open(p, "rb").read())
    print("secret/%s created" % n); sys.exit(0)
if "exec" in a:
    print("STATUS 401" if (st["api"] and st["handoff"]) else "STATUS 501"); sys.exit(0)
if "rollout" in a: sys.exit(0)
if "apply" in a and "--dry-run=client" in a: sys.exit(0)
sys.exit(0)
X

cat > "$T/bin/aws" <<'X'
#!/usr/bin/env bash
echo "aws $*" >> "$W/aws.log"
case "$*" in
  *"opensearch describe-domain"*) printf '{"DomainStatus":{"AdvancedSecurityOptions":{"Enabled":%s,"InternalUserDatabaseEnabled":%s}}}\n' "${STUB_FGAC:-true}" "${STUB_INTERNAL_DB:-true}" ;;
  *"get-bucket-versioning"*) case "${STUB_VERSIONING:-Enabled}" in deny) echo "AccessDenied" >&2; exit 254 ;; empty) ;; *) printf '{"Status":"%s"}\n' "${STUB_VERSIONING:-Enabled}" ;; esac ;;
  *) exit 0 ;;
esac
X
chmod +x "$T/bin/"*
export W PATH="$T/bin:$PATH" NO_TOKEN_CACHE=1

# Install Secrets 03 made (backup_secrets reads them by name).
seed_secret() { mkdir -p "$W/secrets/$1"; printf '%s' "$3" > "$W/secrets/$1/$2"; }
seed_secret agent-relay-secrets selfhost-encryption-key SYNTH_ENC_KEY
seed_secret agent-relay-secrets SUMMARY_MASTER_KEYS SYNTH_SUMMARY_KEY
reset() { rm -rf "$W/state.json" "$W"/*.log "$W/secrets/session-erase-"* "$W/secrets/os-eraser"; printf '%s\n' "$VALUES0" > "$T/values.yaml"; }
run08() { ( cd "$SK" && "${ERASE_TEST_BASH:-bash}" 08-session-erase.sh "$@" 2>&1 ); }
changed() { grep -qE '(^| )(create|patch|delete|label|annotate|scale|rollout restart|apply -f)( |$)' "$W/k.log" 2>/dev/null || grep -q ' upgrade ' "$W/helm.log" 2>/dev/null; }
hv() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -c1-64; }
noleak() { # value: never in argv logs, evidence, VALUES or the state dir outside Secrets
  ! grep -rqF "$1" "$W/k.log" "$W/helm.log" "$W/aws.log" "$SK/evidence" "$T/values.yaml" "$T/state" 2>/dev/null; }

# --- usage and refusals that need no cluster ------------------------------------
o="$(run08)"; rc=$?
expect "08 without an action prints usage and exits 2" '[[ $rc == 2 ]] && grep -q -- "--check" <<<"$o"'
o="$(run08 --stage fence --stage bytes)"; rc=$?
expect "08 refuses two stages in one run" '[[ $rc != 0 ]] && grep -q "one stage per run" <<<"$o"'
o="$(run08 --stage fence-off)"; rc=$?
expect "08 has no fence-off and says why" '[[ $rc != 0 ]] && grep -q "never removed" <<<"$o"'
o="$(run08 --stage)"; rc=$?
expect "08 --stage without a name is refused" '[[ $rc != 0 ]] && grep -q "needs a name" <<<"$o"'

# --- --check on a default install (read-only) ------------------------------------
reset
o="$(run08 --check)"; rc=$?
expect "check: default install exits 0 and names --stage fence next" '[[ $rc == 0 ]] && grep -q "next: bash 08-session-erase.sh --stage fence" <<<"$o"'
expect "check: reports all switches off" 'grep -q "fence: off" <<<"$o" && grep -q "Control handoff: off" <<<"$o"'
expect "check: render check of the next stage runs" 'grep -q "chart accepts the deployed values + the fence keys" <<<"$o"'
expect "check changes nothing (no create/patch/upgrade)" '! changed'
reset
o="$(STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "check: active legacy worker is a TODO with the exact key" '[[ $rc == 0 ]] && grep -q "TODO  legacy worker Deployments active: referee" <<<"$o" && grep -q "worker.components.<name>.replicas: 0" <<<"$o"'
expect "check: the running legacy Deployment is named" 'grep -q "agent-relay-session-status-worker" <<<"$o"'
expect "check: chart refusal for the next stage is reported, not fatal" 'grep -q "chart refuses the fence keys" <<<"$o"'

# --- fence ------------------------------------------------------------------------------
reset
o="$(STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: refused while a legacy worker runs; nothing changed" '[[ $rc != 0 ]] && grep -q "stage fence refused" <<<"$o" && ! changed && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
reset
o="$(run08 --stage fence </dev/null)"; rc=$?
expect "fence: without a terminal or ERASE_CONFIRM=yes it stops before any change" '[[ $rc != 0 ]] && grep -q "ERASE_CONFIRM=yes" <<<"$o" && ! changed'
reset
o="$(STUB_RENDER_FAIL='operator session erase requires ingestEdge.admission.mode=sync' ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: a chart refusal stops the stage before any change" '[[ $rc != 0 ]] && grep -q "chart refuses" <<<"$o" && grep -q "admission.mode=sync" <<<"$o" && ! changed'
reset
o="$(STUB_CHART=0.7.90 ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: a release on another chart than env.sh pins is refused" '[[ $rc != 0 ]] && grep -q "finish that upgrade" <<<"$o" && ! changed'
reset
o="$(run08 --stage bytes </dev/null)"; rc=$?
expect "bytes before fence is refused" '[[ $rc != 0 ]] && grep -q -- "--stage fence first" <<<"$o" && ! changed'
reset; V0="$(hv "$T/values.yaml")"
o="$(STUB_HELM_UPGRADE_FAIL=1 ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: helm upgrade fails -> exit != 0 and VALUES restored byte for byte" '[[ $rc != 0 && "$(hv "$T/values.yaml")" == "$V0" ]] && grep -q "VALUES restored" <<<"$o"'
reset
o="$(ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: applies and verifies (exit 0)" '[[ $rc == 0 ]] && grep -q "reader carries SESSION_ERASE_FENCE_ENFORCED=1" <<<"$o" && grep -q "no Job carries the fence" <<<"$o"'
U="$(grep ' upgrade ' "$W/helm.log")"
expect "fence: one helm upgrade with --reuse-values and one -f overlay" '[[ $(grep -c " upgrade " "$W/helm.log") == 1 ]] && grep -q -- "--reuse-values" <<<"$U" && [[ $(grep -o -- " -f " <<<"$U" | wc -l | tr -d " ") == 1 ]]'
OV="$(ls "$SK"/evidence/*-08-session-erase-*/erase-fence-values.json | tail -1)"
expect "fence: the overlay holds only global.operatorSessionErase.fenceEnforced" '[[ "$(jq -c . "$OV")" == "{\"global\":{\"operatorSessionErase\":{\"fenceEnforced\":true}}}" ]]'
expect "fence: VALUES keeps the key for later 03/06 runs" 'grep -q "fenceEnforced: true" "$T/values.yaml" && ls "$T/values.yaml".erase.*.bak >/dev/null 2>&1'
expect "fence: private Secret backup and the recorded Helm revision" 'ls "$T"/state/backups/*-before-08-fence-*/secrets.json >/dev/null 2>&1 && grep -q "revision 7" "$T"/state/session-erase/*-fence-*/before.txt'
o="$(ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: rerun is a no-op" '[[ $rc == 0 ]] && grep -q "already on everywhere" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == 1 ]]'

# --- half-configured install ---------------------------------------------------------
o="$(STUB_DRIFT=1 run08 --check)"; rc=$?
expect "check: values say fence on but the read API lacks it -> FAIL, exit 1" '[[ $rc == 1 ]] && grep -q "FAIL  reader (agent-relay-read-api) lacks SESSION_ERASE_FENCE_ENFORCED" <<<"$o"'
o="$(STUB_JOB_FENCE=1 run08 --check)"; rc=$?
expect "check: a Job carrying the fence is a FAIL" '[[ $rc == 1 ]] && grep -q "Jobs carry SESSION_ERASE_FENCE_ENFORCED" <<<"$o"'
o="$(STUB_FGAC=false run08 --check)"; rc=$?
expect "check after fence: next is bytes; IAM-only OpenSearch is called out" '[[ $rc == 0 ]] && grep -q -- "--stage bytes" <<<"$o" && grep -q "IAM/SigV4 only" <<<"$o"'

# --- bytes -----------------------------------------------------------------------------
o="$(STUB_FGAC=false ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: IAM-only OpenSearch is refused with the reason" '[[ $rc != 0 ]] && grep -q "IAM/SigV4 only" <<<"$o" && grep -q "Leave byte deletion off" <<<"$o"'
o="$(STUB_INTERNAL_DB=false ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: FGAC without the internal user database is refused" '[[ $rc != 0 ]] && grep -q "internal user database is off" <<<"$o"'
o="$(ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: no OpenSearch eraser Secret -> refused" '[[ $rc != 0 ]] && grep -q "no OpenSearch eraser Secret" <<<"$o"'
expect "bytes: missing S3 key -> refused with the minimal IAM policy, no IAM call" '[[ $rc != 0 ]] && grep -q "s3:ListBucketVersions" <<<"$o" && grep -q "s3:DeleteObjectVersion" <<<"$o" && grep -q "arn:aws:s3:::sessions-bucket/96bulls/\*" <<<"$o" && ! grep -qi " iam " "$W/aws.log"'
o="$(STUB_VERSIONING=empty ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"
expect "bytes: an unversioned bucket is refused" 'grep -q "versioning is Disabled" <<<"$o"'
o="$(STUB_VERSIONING=deny ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"
expect "bytes: unreadable versioning asks for ERASE_BUCKET_VERSIONED=yes" 'grep -q "ERASE_BUCKET_VERSIONED=yes" <<<"$o"'
seed_secret os-eraser SESSION_ERASE_OPENSEARCH_USERNAME eraser; seed_secret os-eraser SESSION_ERASE_OPENSEARCH_PASSWORD SYNTH_OS_PASSWORD_VALUE
o="$(printf 'ASIASTUBSTUBSTUBSTUB\nSYNTHSECRETACCESSKEYVALUE0001\n' | ERASE_OPENSEARCH_SECRET=os-eraser ERASE_S3_FROM_STDIN=1 ERASE_CONFIRM=yes run08 --stage bytes)"; rc=$?
expect "bytes: a temporary (ASIA) key is refused before any upgrade" '[[ $rc != 0 ]] && grep -q "temporary" <<<"$o" && ! grep -q "upgrade.*erase-bytes" "$W/helm.log" && [[ ! -d "$W/secrets/session-erase-s3" ]]'
S3ID=AKIASTUBSTUBSTUBSTUB; S3SK=SYNTHSECRETACCESSKEYVALUE0001
o="$(printf '%s\n%s\n' "$S3ID" "$S3SK" | ERASE_OPENSEARCH_SECRET=os-eraser ERASE_S3_FROM_STDIN=1 ERASE_CONFIRM=yes run08 --stage bytes)"; rc=$?
expect "bytes: applies with the key from stdin and the OpenSearch Secret (exit 0)" '[[ $rc == 0 ]] && grep -q "ingest carries SESSION_ERASE_BYTES_ENABLED=1" <<<"$o" && grep -q "reads the S3 key from Secret session-erase-s3" <<<"$o"'
expect "bytes: the S3 Secret holds exactly the typed key" '[[ "$(cat "$W/secrets/session-erase-s3/SESSION_ERASE_S3_ACCESS_KEY_ID")" == "$S3ID" && "$(cat "$W/secrets/session-erase-s3/SESSION_ERASE_S3_SECRET_ACCESS_KEY")" == "$S3SK" ]]'
expect "bytes: the S3 secret key never reaches argv, evidence, VALUES or STATE_DIR" 'noleak "$S3SK" && noleak SYNTH_OS_PASSWORD_VALUE'
OV="$(ls -t "$SK"/evidence/*-08-session-erase-*/erase-bytes-values.json | head -1)"
expect "bytes: overlay = bytes.enabled + the two Secret names only" '[[ "$(jq -c "[paths(scalars)] | map(join(\".\"))" "$OV")" == "[\"sessions-pipeline.operatorSessionErase.bytes.enabled\",\"sessions-pipeline.operatorSessionErase.bytes.s3Credentials.existingSecret\",\"sessions-pipeline.operatorSessionErase.bytes.opensearch.existingSecret\"]" ]]'

# --- api ---------------------------------------------------------------------------------
o="$(ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "rollback: bytes-off with the API off rolls bytes back (fence stays)" '[[ $rc == 0 ]]'
# put bytes back on for the API stage (the API stage needs it)
o="$(ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: back on with the existing S3 Secret (no prompt needed)" '[[ $rc == 0 ]]'
mkdir -p "$W/secrets/session-erase-api"; printf 'short secret' > "$W/secrets/session-erase-api/SESSION_ERASE_API_SECRET"
o="$(ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: an existing short/whitespace API Secret is refused and never overwritten" '[[ $rc != 0 ]] && grep -q "shorter than 32" <<<"$o" && [[ "$(cat "$W/secrets/session-erase-api/SESSION_ERASE_API_SECRET")" == "short secret" ]]'
rm -rf "$W/secrets/session-erase-api"
o="$(STUB_NETPOL=1 ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: an ingest NetworkPolicy without a relay-control peer is refused" '[[ $rc != 0 ]] && grep -q "no peer for relay-control" <<<"$o" && [[ ! -d "$W/secrets/session-erase-api" ]]'
o="$(ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: applies, Control probe gets 401 (exit 0)" '[[ $rc == 0 ]] && grep -q "refused (401)" <<<"$o" && grep -q "relay-control calls http://agent-relay-ingest-edge.agent-relay.svc.cluster.local" <<<"$o"'
APIV="$(cat "$W/secrets/session-erase-api/SESSION_ERASE_API_SECRET" 2>/dev/null)"
expect "api: created a 64-character hex API secret" '[[ "$APIV" =~ ^[0-9a-f]{64}$ ]]'
expect "api: the API secret never reaches argv, evidence, VALUES or STATE_DIR" '[[ -n "$APIV" ]] && noleak "$APIV"'
OV="$(ls -t "$SK"/evidence/*-08-session-erase-*/erase-api-values.json | head -1)"
expect "api: same Secret name/key on both sides and the exact ingest Service URL" '[[ "$(jq -r "[.\"sessions-pipeline\".operatorSessionErase.api.existingSecret, .\"relay-control\".sessionErasureApi.existingSecret, .\"sessions-pipeline\".operatorSessionErase.api.secretKey, .\"relay-control\".sessionErasureApi.secretKey, .\"relay-control\".sessionErasureApi.url] | join(\" \")" "$OV")" == "session-erase-api session-erase-api SESSION_ERASE_API_SECRET SESSION_ERASE_API_SECRET http://agent-relay-ingest-edge.agent-relay.svc.cluster.local" ]]'
o="$(run08 --check)"; rc=$?
expect "check: fully on -> all three stages on, probe 401, exit 0" '[[ $rc == 0 ]] && grep -q "all three stages are on" <<<"$o" && grep -q "refused (401)" <<<"$o"'

# --- rollback -------------------------------------------------------------------------------
o="$(ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "rollback: bytes-off while the API is on is refused" '[[ $rc != 0 ]] && grep -q -- "--stage api-off first" <<<"$o"'
o="$(ERASE_CONFIRM=yes run08 --stage api-off)"; rc=$?
expect "rollback: api-off turns both API switches off and keeps fence + bytes" '[[ $rc == 0 ]] && jq -e ".fence and .bytes and (.api | not) and (.handoff | not)" "$W/state.json" >/dev/null'
expect "rollback: VALUES has the handoff off with no URL/Secret left behind" 'python3 -c "import re,sys; t=open(sys.argv[1]).read(); sys.exit(0 if re.search(r\"sessionErasureApi:\n(\s+\S.*\n)*?\s+enabled: false\", t) and \"url: \\\"\\\"\" in t else 1)" "$T/values.yaml"'
o="$(ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "rollback: bytes-off after api-off keeps the fence" '[[ $rc == 0 ]] && jq -e ".fence and (.bytes | not)" "$W/state.json" >/dev/null && grep -q "fenceEnforced: true" "$T/values.yaml"'

# --- PostgreSQL search -------------------------------------------------------------------
reset
o="$(STUB_BACKEND=postgres ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
printf 'dedicated-owner\n' > "$T/state/hoopdb-layout"
o="$(STUB_BACKEND=postgres ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "postgres: dedicated-owner layout without an eraser login is refused (no reviewed activation path)" '[[ $rc != 0 ]] && grep -q "no reviewed activation path" <<<"$o"'
printf 'legacy-admin\n' > "$T/state/hoopdb-layout"
o="$(STUB_BACKEND=postgres ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"
expect "postgres: legacy-admin layout points at PROVISION_ERASE_SEARCH_LOGIN=1 rds-setup.sh post" 'grep -q "PROVISION_ERASE_SEARCH_LOGIN=1" <<<"$o"'
mkdir -p "$T/state/secret-files/session-erase-search-runtime"
PGURL='postgresql://bulls96_session_erase_search:SYNTH_PG_PASSWORD@db.example.org:5432/hoopdb'
printf '%s' "$PGURL" > "$T/state/secret-files/session-erase-search-runtime/SESSION_ERASE_SEARCH_POSTGRES_URL"
o="$(printf '%s\n%s\n' "$S3ID" "$S3SK" | STUB_BACKEND=postgres ERASE_S3_FROM_STDIN=1 ERASE_CONFIRM=yes run08 --stage bytes)"; rc=$?
expect "postgres: the rds-setup.sh URL file becomes Secret session-erase-search-runtime; bytes applies" '[[ $rc == 0 ]] && [[ "$(cat "$W/secrets/session-erase-search-runtime/SESSION_ERASE_SEARCH_POSTGRES_URL")" == "$PGURL" ]]'
expect "postgres: the search URL password never reaches argv or evidence" '! grep -rqF SYNTH_PG_PASSWORD "$W/k.log" "$W/helm.log" "$SK/evidence"'

# --- print-s3-policy ---------------------------------------------------------------------------
o="$(STUB_REGION=us-gov-west-1 run08 --print-s3-policy)"; rc=$?
expect "print-s3-policy: valid JSON, scoped to bucket + key root, GovCloud partition" '[[ $rc == 0 ]] && jq -e ".Statement[0].Resource == \"arn:aws-us-gov:s3:::sessions-bucket\" and .Statement[0].Condition.StringLike[\"s3:prefix\"] == [\"96bulls/*\"] and .Statement[1].Resource == \"arn:aws-us-gov:s3:::sessions-bucket/96bulls/*\" and (.Statement | length) == 2" <<<"$o" >/dev/null'

o="$(STUB_SITE=1 run08 --print-s3-policy)"; rc=$?
expect "print-s3-policy: a site: block's bucket wins over the empty component value" '[[ $rc == 0 ]] && jq -e ".Statement[1].Resource == \"arn:aws:s3:::site-bucket/96bulls/*\"" <<<"$o" >/dev/null'

[[ -n "${KEEP_T:-}" ]] && { trap - EXIT; echo "kept $T"; }
echo; echo "session-erase tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
