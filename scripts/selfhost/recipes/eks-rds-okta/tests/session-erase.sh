#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are read inside the eval'd expect strings
# Offline tests for 08-session-erase.sh: no cluster, no AWS. Python stubs stand
# in for kubectl, helm and aws and keep a small "cluster" in $W (Helm values,
# Deployment env, Secrets) so the stages run end to end. Run on its own
# (bash tests/session-erase.sh) or through tests/offline.sh.
set -uo pipefail
umask 077   # STATE_DIR must be private (08 refuses otherwise), as on the runner
KIT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$KIT/../../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }

SK="$T/kit"; W="$T/w"; mkdir -p "$SK" "$W" "$T/bin" "$T/state"
cp -R "$KIT"/*.sh "$KIT"/redact.py "$KIT"/vendor "$SK"/
# The worker-transition inputs ship final (WT_FINAL=1). $T/08-provisional.sh is a copy with
# WT_FINAL=0, the state before the pipeline review passed: its select must refuse.
grep -qx 'WT_FINAL=1' "$SK/08-session-erase.sh" || { echo "08 does not ship WT_FINAL=1"; exit 1; }
sed 's/^WT_FINAL=1$/WT_FINAL=0/' "$SK/08-session-erase.sh" > "$T/08-provisional.sh"
grep -qx 'WT_FINAL=0' "$T/08-provisional.sh" || { echo "could not make a WT_FINAL=0 copy of 08"; exit 1; }
cp "$SK/08-session-erase.sh" "$T/08-final.sh"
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
           "apiSecret": "", "s3Secret": "", "pgSecret": "", "osSecret": "", "revision": 7,
           "roleArn": "", "s3Mode": "secret", "osAuth": "basic"}
def load():
    s = dict(DEFAULT)
    if os.path.exists(P): s.update(json.load(open(P)))
    return s
def save(s): json.dump(s, open(P, "w"))
def env(name): return os.environ.get(name, "")
# STUB_BAD="<what> <how>": that JSON answer, with exit code 0, is empty, whitespace, truncated, twice the document
# or (items) an object where a list belongs
def out(what, x):
    t = json.dumps(x); bad, how = (env("STUB_BAD").split() + ["", ""])[:2]
    if bad == what:
        if how == "items": t = json.dumps(dict(x, items={})) if isinstance(x, dict) else "{}"
        else: t = {"empty": "", "whitespace": " \n\t\n", "truncated": t[:len(t) // 2], "two": t + "\n" + t}[how]
    print(t, end="" if bad == what and how == "empty" else "\n")
def values(s):
    backend = env("STUB_BACKEND") or "opensearch"
    netpol = env("STUB_NETPOL") == "1"   # STUB_NETPOL_FROM picks the ingressFrom peers (NETPOL below)
    site = env("STUB_SITE") == "1"   # a site: block names bucket + region; the subchart region default stays us-east-1
    return {
      "site": dict({"sessionsBucket": "site-bucket", "region": "eu-west-1"}, **({"opensearchUrl": "https://search.example.test"} if env("STUB_SITE_OS") else {})) if site else {"sessionsBucket": "", "region": ""},
      "components": {"sessionsPipeline": True, "control": True},
      "databaseGuard": {"enabled": True, "repair": {"enabled": env("STUB_REPAIR") == "1"}},
      "global": {"operatorSessionErase": dict({"fenceEnforced": s["fence"]}, **({"fenceCapableWorkerDigests": [] if env("STUB_FAW_NODIGEST") else ["ghcr.io/example/img@sha256:" + "0" * 64]} if env("STUB_FAW") else {}),
                                              **({"fenceCapableBriefDigests": [] if env("STUB_BRIEF_NODIGEST") else [env("STUB_BRIEF_LIST") or "ghcr.io/example/img@sha256:" + "0" * 64]} if env("STUB_BRIEF") else {}))},
      "sessions-pipeline": {
        "ingestEdge": {"enabled": True, "admission": {"mode": "sync"}, "uploadDirect": {"mode": "off"},
                       "postgres": {"poolMax": 4}, "keyRoot": "96bulls", "fullnameOverride": "",
                       "serviceAccountName": "agent-relay-ingest-edge",
                       "locker": {"provider": "s3", "bucket": "" if site else "sessions-bucket", "region": "us-east-1" if site else (env("STUB_REGION") or "us-west-2"),
                                  "credentials": {"mode": env("STUB_INGEST_CREDS") or "podIdentity"}},
                       "networkPolicy": {"enabled": netpol, "ingressFrom": NETPOL.get(env("STUB_NETPOL_FROM") or "webapp") if netpol else []}},
        "sessionReadApi": {"enabled": True, "search": {"clickhouse": {"enabled": False}}},
        "searchIndexer": {"enabled": backend == "opensearch", "search": {"backend": "opensearch", "opensearch": dict({"region": os.environ.get("STUB_OS_REGION", "" if env("STUB_SITE_OS") else "us-west-2"), "indexPrefix": "relayhistory"}, **({"url": env("STUB_OS_URL")} if env("STUB_OS_URL") else {}))}},
        "nativeConsumer": {"enabled": backend == "postgres"},
        "alleyoop": {"deployment": {"enabled": False}, "ingest": {"replicas": 1}},
        "worker": {"components": {"referee": {"enabled": True, "replicas": 1 if env("STUB_WORKER_ACTIVE") else 0},
                                  # STUB_BRIEF: the native session-brief (STUB_BRIEF_NOENFORCE: without its erase fence opt-in)
                                  **({"session-brief": {"enabled": True, "replicas": 0 if env("STUB_BRIEF_ZERO") else 1, "eraseFence": {"enforced": not env("STUB_BRIEF_NOENFORCE")}}} if env("STUB_BRIEF") else {})},
                   "sessionAnalysis": {"enabled": False},
                   # the migrate Job's connection, as helm get values --all shows it (chart defaults
                   # included): examples/aws sets migrations.hoopdb explicitly; STUB_MIG_EMPTY keeps
                   # the chart's empty defaults; STUB_NO_WORKER_SECRET drops worker.existingSecret
                   "existingSecret": "" if env("STUB_NO_WORKER_SECRET") else "agent-relay-secrets",
                   "secretKeys": {"hoopdbUrl": "HOOPDB_URL"},
                   "hoopdb": {"existingSecret": env("STUB_WORKER_HOOPDB_SECRET") or "", "key": ""},
                   "migrations": {"enabled": True, "hoopdb": {"existingSecret": "", "key": ""} if env("STUB_MIG_EMPTY")
                                  else {"existingSecret": "agent-relay-secrets", "key": "HOOPDB_MIGRATION_URL"}}},
        "hoopdb": {"enabled": False},
        "operatorSessionErase": {
          "api": {"enabled": s["api"], "existingSecret": s["apiSecret"], "secretKey": "SESSION_ERASE_API_SECRET", "previousSecretKey": ""},
          "bytes": {"enabled": s["bytes"], "aws": {"roleArn": s["roleArn"]},
                    "s3Credentials": {"mode": s["s3Mode"], "existingSecret": s["s3Secret"], "accessKeyIdKey": "SESSION_ERASE_S3_ACCESS_KEY_ID", "secretAccessKeyKey": "SESSION_ERASE_S3_SECRET_ACCESS_KEY"},
                    "postgresSearch": {"existingSecret": s["pgSecret"], "urlKey": "SESSION_ERASE_SEARCH_POSTGRES_URL"},
                    "opensearch": {"auth": s["osAuth"], "existingSecret": s["osSecret"], "usernameKey": "SESSION_ERASE_OPENSEARCH_USERNAME", "passwordKey": "SESSION_ERASE_OPENSEARCH_PASSWORD"}}}},
      "relay-control": {"historyUpload": {"mode": "off"},
                        "sessionErasureApi": {"enabled": s["handoff"] and env("STUB_VALUES_HANDOFF") != "off", "url": s["url"], "existingSecret": s["apiSecret"] if s["handoff"] else "", "secretKey": "SESSION_ERASE_API_SECRET"}},
    }
NETPOL = {
  "webapp":   [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-webapp"}}}],
  "control":  [{"podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-control"}}}],
  "nsonly":   [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "agent-relay"}}}],
  "expr":     [{"podSelector": {"matchExpressions": [{"key": "app.kubernetes.io/name", "operator": "In", "values": ["relay-webapp", "relay-control"]}]}}],
  "wrongkey": [{"podSelector": {"matchLabels": {"app": "relay-control"}}}],
  "otherns":  [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "elsewhere"}}, "podSelector": {"matchLabels": {"app.kubernetes.io/name": "relay-control"}}}],
  "notin":    [{"podSelector": {"matchExpressions": [{"key": "app.kubernetes.io/name", "operator": "NotIn", "values": ["relay-control"]}]}}],
  "ipblock":  [{"ipBlock": {"cidr": "10.0.0.0/8"}}],
}
def workload_env(role, f):
    svc = {"reader": "session-read-api", "consumer": "session-pipeline-consumer", "ingest": "session-ingest"}.get(role)
    e = [{"name": "SERVICE", "value": svc}] if svc else []
    if f["fence"] and role in ("reader", "consumer", "ingest"): e.append({"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"})
    if role == "ingest" and f["api"]:
        e += [{"name": "SESSION_ERASE_API_ENABLED", "value": "1"},
              {"name": "SESSION_ERASE_API_SECRET", "valueFrom": {"secretKeyRef": {"name": f["apiSecret"], "key": "SESSION_ERASE_API_SECRET"}}}]
    if role == "ingest" and f["bytes"]:
        e += [{"name": "SESSION_ERASE_BYTES_ENABLED", "value": "1"}]
        # each store on its own mode, as the chart renders it
        if f.get("roleArn"): e += [{"name": "SESSION_ERASE_AWS_ROLE_ARN", "value": f["roleArn"]}]
        if f.get("roleArn") and f.get("s3Mode") == "role": e += [{"name": "SESSION_ERASE_S3_AUTH", "value": "role"}]
        else: e += [{"name": "SESSION_ERASE_S3_ACCESS_KEY_ID", "valueFrom": {"secretKeyRef": {"name": f["s3Secret"], "key": "SESSION_ERASE_S3_ACCESS_KEY_ID"}}}]
        if f.get("osAuth") == "sigv4": e += [{"name": "SESSION_ERASE_OPENSEARCH_AUTH", "value": "sigv4"}]
        elif f.get("osSecret"): e += [{"name": "SESSION_ERASE_OPENSEARCH_USERNAME", "valueFrom": {"secretKeyRef": {"name": f["osSecret"], "key": "SESSION_ERASE_OPENSEARCH_USERNAME"}}}]
    if role == "ingest" and f.get("transition") and not env("STUB_NO_WT_ENV"): e.append({"name": "SESSION_ERASE_WORKER_TRANSITION", "value": "1"})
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
if "list" in a and ("-a" in a or "--all" in a):
    # Helm 4 removed list -a/--all
    print("Error: unknown shorthand flag: 'a' in -a", file=sys.stderr); sys.exit(1)
if "history" in a:
    if os.environ.get("STUB_NO_RELEASE"): print("Error: release: not found", file=sys.stderr); sys.exit(1)
    S.out("history", [{"revision": st["revision"], "updated": "2026-12-01T00:00:00Z", "status": os.environ.get("STUB_STATUS", "deployed"),
                       "chart": "agent-relay-" + (os.environ.get("STUB_CHART") or "0.7.91"), "app_version": os.environ.get("STUB_APP", "2026.11.24"), "description": "Upgrade complete"}]); sys.exit(0)
if "get" in a and "values" in a:
    S.out("values" if "--all" in a else "uservalues", S.values(st)); sys.exit(0)
if "pull" in a:
    d = os.path.join(a[a.index("--untardir") + 1], "agent-relay"); os.makedirs(d, exist_ok=True)
    for n in ("Chart.yaml", "values-eks.yaml", "values-eks-native.yaml"): open(os.path.join(d, n), "w").write("{}\n")
    sys.exit(0)
FLAGS = {"fence": r'fenceEnforced["\']?\s*:\s*(true|false)',
         "bytes": r'(?<![A-Za-z])["\']?bytes["\']?\s*:\s*\{?\s*["\']?enabled["\']?\s*:\s*(true|false)',
         "api": r'(?<![A-Za-z])["\']?api["\']?\s*:\s*\{?\s*["\']?enabled["\']?\s*:\s*(true|false)',
         "handoff": r'sessionErasureApi["\']?\s*:\s*\{?\s*["\']?enabled["\']?\s*:\s*(true|false)',
         "transition": r'workerTransition["\']?\s*:\s*\{?\s*["\']?enabled["\']?\s*:\s*(true|false)'}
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
    if f["fence"] and os.environ.get("STUB_WORKER_ACTIVE") and not os.environ.get("STUB_FAW"):
        print("Error: operator session erase requires every legacy worker Deployment scaled to zero; worker.components.referee is active", file=sys.stderr); sys.exit(1)
    f.update({"apiSecret": "x", "s3Secret": "x", "url": "http://x"})
    for p in files():
        t = open(p).read()
        m = re.findall(r'roleArn["\']?\s*:\s*["\']?([^"\'\s,}]*)', t)
        if m: f["roleArn"] = m[-1]
        m = re.findall(r'(?<![A-Za-z])["\']?auth["\']?\s*:\s*["\']?(sigv4|basic)', t)
        if m: f["osAuth"] = m[-1]
        if re.search(r'(?<![A-Za-z])["\']?mode["\']?\s*:\s*["\']?role(?![A-Za-z])', t): f["s3Mode"] = "role"
    docs = []
    for name, comp, role in S.WORKLOADS:
        env = "".join("\n            - name: %s" % e["name"] for e in S.workload_env(role, f))
        lab = "\n  labels:\n    app.kubernetes.io/component: %s" % comp if comp else ""
        docs.append("apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: %s%s\nspec:\n  template:\n    spec:\n      containers:\n        - name: c\n          env:%s\n            - name: OTHER" % (name, lab, env))
    docs.append("apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: agent-relay-hoopdb-migrate\n  labels:\n    app.kubernetes.io/component: migration\nspec: {}")
    print("---\n" + "\n---\n".join(docs)); sys.exit(0)
if "upgrade" in a:
    if os.environ.get("STUB_HELM_UPGRADE_FAIL") == "after":
        # manifests applied, then a post-upgrade hook failed: a new (failed) revision exists
        st["revision"] += 1; S.save(st)
        print("Error: UPGRADE FAILED: post-upgrade hooks failed", file=sys.stderr); sys.exit(1)
    if os.environ.get("STUB_HELM_UPGRADE_FAIL"):
        print("Error: UPGRADE FAILED: pre-upgrade hooks failed", file=sys.stderr); sys.exit(1)
    if "--reuse-values" not in a: print("stub: only --reuse-values upgrades are expected", file=sys.stderr); sys.exit(3)
    o = json.load(open(files()[-1]))
    sp = o.get("sessions-pipeline", {}).get("operatorSessionErase", {}); rc = o.get("relay-control", {}).get("sessionErasureApi", {})
    g = o.get("global", {}).get("operatorSessionErase", {})
    if "fenceEnforced" in g: st["fence"] = g["fenceEnforced"]
    if "enabled" in g.get("workerTransition", {}): st["transition"] = g["workerTransition"]["enabled"]
    wc = o.get("sessions-pipeline", {}).get("worker", {}).get("components", {})
    if any("enforced" in c.get("eraseFence", {}) for c in wc.values()):   # bob-costas/referee eraseFence.enforced
        st["wfence"] = any(c.get("eraseFence", {}).get("enforced") is True for c in wc.values())
    b = sp.get("bytes", {})
    if "enabled" in b: st["bytes"] = b["enabled"]
    st["s3Secret"] = b.get("s3Credentials", {}).get("existingSecret", st["s3Secret"])
    st["pgSecret"] = b.get("postgresSearch", {}).get("existingSecret", st["pgSecret"])
    st["osSecret"] = b.get("opensearch", {}).get("existingSecret", st["osSecret"])
    st["roleArn"] = b.get("aws", {}).get("roleArn", st["roleArn"])
    st["s3Mode"] = b.get("s3Credentials", {}).get("mode", st["s3Mode"])
    st["osAuth"] = b.get("opensearch", {}).get("auth", st["osAuth"])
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
def selected(labels):
    # kubectl -l k=v (the only selector form 08 uses)
    if "-l" not in a: return True
    k, v = a[a.index("-l") + 1].split("=", 1)
    return labels.get(k) == v
IMG = "ghcr.io/example/img@sha256:" + "0" * 64   # the stub chart lists it in fenceCapableWorkerDigests
def deploy(name, labels, env, role=""):
    image = os.environ.get("STUB_INGEST_IMAGE") if role == "ingest" and os.environ.get("STUB_INGEST_IMAGE") else os.environ.get("STUB_IMAGE", IMG)
    if role == "control" and os.environ.get("STUB_CONTROL_IMAGE"): image = os.environ["STUB_CONTROL_IMAGE"]
    if role == "webapp": image = os.environ["STUB_WEBAPP_IMAGE"]
    cname = "api" if role == "control" else "c"
    if role and role == os.environ.get("STUB_ZERO"):
        return {"metadata": {"name": name, "labels": labels, "generation": 3},
                "spec": {"replicas": 0, "template": {"metadata": {"labels": {k: v for k, v in labels.items() if k != "app.kubernetes.io/component"}},
                                                     "spec": {"containers": [{"name": cname, "image": image, "env": env}]}}},
                "status": {"observedGeneration": 3}}
    unrolled = role and role in os.environ.get("STUB_UNROLLED", "").split(",")
    # an unfinished rollout: the new template exists, one old pod still serves
    status = {"observedGeneration": 3, "replicas": 2 if unrolled else 1, "updatedReplicas": 1, "readyReplicas": 2 if unrolled else 1,
              "availableReplicas": 2 if unrolled else 1}
    return {"metadata": {"name": name, "labels": labels, "generation": 3},
            "spec": {"replicas": 1, "template": {"metadata": {"labels": {k: v for k, v in labels.items() if k != "app.kubernetes.io/component"}},
                                                 "spec": {"containers": [{"name": cname, "image": image, "env": env}]}}}, "status": status}
if a[:1] == ["--context"] and "version" in a and "-o" in a:
    if os.environ.get("STUB_NO_CAPS"): print("error: You must be logged in to the server", file=sys.stderr); sys.exit(1)
    print(json.dumps({"clientVersion": {"gitVersion": "v1.35.2"}, "serverVersion": {"gitVersion": "v1.31.4-eks-1a2b3c4"}})); sys.exit(0)
if "api-versions" in a:
    print("apps/v1\nbatch/v1\nnetworking.k8s.io/v1\npolicy/v1\nautoscaling/v2\nv1"); sys.exit(0)
if "get" in a and "namespace" in a:
    print(json.dumps({"metadata": {"name": "agent-relay", "labels": {"kubernetes.io/metadata.name": "agent-relay"}}})); sys.exit(0)
def deployments():
    items = []
    inst = {"app.kubernetes.io/instance": "agent-relay"}
    for name, comp, role in S.WORKLOADS:
        env = S.workload_env(role, dict(st, roleArn=os.environ["STUB_LIVE_ROLE"]) if os.environ.get("STUB_LIVE_ROLE") and role == "ingest" else st)
        if os.environ.get("STUB_DRIFT") and role == "reader": env = [e for e in env if e["name"] == "SERVICE"]
        lab = dict(inst, **({"app.kubernetes.io/component": comp, "app.kubernetes.io/name": "sessions-pipeline"} if comp else {"app.kubernetes.io/name": "relay-control"}))
        if role == "control" and os.environ.get("STUB_CONTROL_NAME"): name = os.environ["STUB_CONTROL_NAME"]
        items.append(deploy(name, lab, env, role))
    if os.environ.get("STUB_WORKER_ACTIVE"):
        # referee as the worker chart names it; its fence env once eraseFence.enforced is deployed (st wfence)
        wenv = [{"name": "SERVICE", "value": "referee"}]
        if st.get("wfence") and not os.environ.get("STUB_WORKER_NOFENCE"): wenv.append({"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"})
        items.append(deploy("agent-relay-session-status-worker", dict(inst, **{"app.kubernetes.io/name": os.environ.get("STUB_WORKER_APP", "sessions-pipeline-worker"), "app.kubernetes.io/component": "session-status-worker"}), wenv, "worker"))
    if os.environ.get("STUB_BOB"):   # bob-costas as the worker chart names it, fenced
        items.append(deploy("agent-relay-session-summary-worker", dict(inst, **{"app.kubernetes.io/name": "worker", "app.kubernetes.io/component": "session-summary-worker"}),
                            [{"name": "SERVICE", "value": "bob-costas"}, {"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"}], "bob"))
    if os.environ.get("STUB_BRIEF"):
        # the Locker and key root the ingest edge renders, and the session-brief Deployment as the worker
        # chart renders it. STUB_BRIEF_ENV: JSON env overrides (null drops one); STUB_BRIEF_GONE: not running
        loc = {"LOCKER_BUCKET": "sessions-bucket", "LOCKER_REGION": "us-west-2"}
        for i in items:
            if i["metadata"]["name"].endswith("ingest-edge"):
                i["spec"]["template"]["spec"]["containers"][0]["env"] += [{"name": k, "value": v} for k, v in dict(loc, LOCKER_PROVIDER="s3", INGEST_KEY_ROOT="96bulls").items()]
        e = dict(loc, SERVICE="session-brief", PIPELINE_KEY_PREFIX="96bulls", PIPELINE_ORG_FROM_PREFIX="true", SESSION_BRIEF_CANONICAL_INPUT="true",
                 SESSION_BRIEF_SWEEP_SECONDS="60", SESSION_BRIEF_WORKSPACE_IDS="workspace-a", WORKER_HEALTH_PORT="8081", SESSION_ERASE_FENCE_ENFORCED="1")
        e.update(json.loads(os.environ.get("STUB_BRIEF_ENV") or "{}"))
        benv = [{"name": k, "value": v} for k, v in e.items() if v is not None]
        if not os.environ.get("STUB_BRIEF_NOKEY"): benv.append({"name": "OPENAI_API_KEY", "valueFrom": {"secretKeyRef": {"name": "model-key", "key": "OPENAI_API_KEY"}}})
        b = deploy("agent-relay-worker-session-brief", dict(inst, **{"app.kubernetes.io/name": "worker", "app.kubernetes.io/component": "session-brief"}), benv, "brief")
        c = b["spec"]["template"]["spec"]["containers"][0]
        if os.environ.get("STUB_BRIEF_IMAGE"): c["image"] = os.environ["STUB_BRIEF_IMAGE"]
        if not os.environ.get("STUB_BRIEF_NOPROBE"): c["readinessProbe"] = {"httpGet": {"path": "/readyz", "port": "health"}}
        c["ports"] = [{"name": "health", "containerPort": 8081}]
        if os.environ.get("STUB_BRIEF_UNREADY"): b["status"].update(readyReplicas=0, availableReplicas=0)
        # STUB_BRIEF_ZERO: scaled to 0 in the values and the Deployment (its status: STUB_PATCH)
        if os.environ.get("STUB_BRIEF_GONE") or os.environ.get("STUB_BRIEF_ZERO"): b["spec"]["replicas"] = 0; b["status"] = {"observedGeneration": 3}
        items.append(b)
    if os.environ.get("STUB_WEBAPP_IMAGE"):
        items.append(deploy("agent-relay-relay-webapp", dict(inst, **{"app.kubernetes.io/name": "relay-webapp"}), [], "webapp"))
    if os.environ.get("STUB_OTHER_RELEASE"):
        # another install in the same namespace, erase all off
        for name, comp in (("other-read-api", "read-api"), ("other-ingest-edge", "ingest-edge")):
            items.append(deploy(name, {"app.kubernetes.io/instance": "other", "app.kubernetes.io/component": comp}, []))
    # STUB_PATCH: {Deployment name suffix: [[path..., value], ...]}: sets anything in it (path element "+": appends, "<": puts first)
    for suf, edits in json.loads(os.environ.get("STUB_PATCH") or "{}").items():
        for i in items:
            if not i["metadata"]["name"].endswith(suf): continue
            for e in edits:
                o = i
                for x in e[:-2]: o = o.setdefault(x, {}) if isinstance(o, dict) else o[x]
                if e[-2] == "+": o.append(e[-1])
                elif e[-2] == "<": o.insert(0, e[-1])
                else: o[e[-2]] = e[-1]
    # STUB_FENCE_BESIDE=<Deployment name suffix>: the fence is only on a container beside the serving one
    for i in items:
        if not os.environ.get("STUB_FENCE_BESIDE") or not i["metadata"]["name"].endswith(os.environ["STUB_FENCE_BESIDE"]): continue
        cs = i["spec"]["template"]["spec"]["containers"]
        cs[0]["env"] = [e for e in cs[0]["env"] if e["name"] != "SESSION_ERASE_FENCE_ENFORCED"]
        cs.append({"name": "beside", "image": "docker.io/example/proxy:1", "env": [{"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"}]})
    # what the API adds: a UID, the controller's revision, the selector
    for i in items:
        i["metadata"].setdefault("uid", "uid-" + i["metadata"]["name"])
        i["metadata"].setdefault("annotations", {"deployment.kubernetes.io/revision": "4"})
        i["spec"].setdefault("selector", {"matchLabels": dict(i["metadata"]["labels"])})
    return items
REV = "deployment.kubernetes.io/revision"
def owner(kind, name): return [{"kind": kind, "name": name, "uid": "uid-" + name, "controller": True}]
def replicasets(items):
    # each Deployment's current ReplicaSet and the one before it
    return [{"metadata": {"name": i["metadata"]["name"] + "-" + h, "uid": "uid-" + i["metadata"]["name"] + "-" + h, "labels": i["metadata"]["labels"],
                          "annotations": {REV: r}, "ownerReferences": owner("Deployment", i["metadata"]["name"])}}
            for i in items for h, r in (("7d9f", "4"), ("5c1b", "3"))] \
      + [{"metadata": {"name": "deleted-6b8", "uid": "uid-deleted-6b8", "labels": {"app.kubernetes.io/instance": "agent-relay"},
                       "annotations": {REV: "4"}, "ownerReferences": owner("Deployment", "deleted")}}]
def pod(name, labels, own, phase="Running", gone=False, ended=False):
    p = {"metadata": {"name": name, "labels": labels, "ownerReferences": own}, "spec": {"containers": [{"name": "c"}]},
         "status": {"phase": phase, "containerStatuses": [{"name": "c", "state": {"terminated": {"exitCode": 0}} if ended else {"running": {}}}]}}
    if gone: p["metadata"]["deletionTimestamp"] = "2026-12-17T00:00:00Z"
    return p
def pods(items):
    out = []
    for i in items:
        n, lab = i["metadata"]["name"], i["metadata"]["labels"]
        out += [pod(n + "-7d9f-abcd" + "efghj"[x], lab, owner("ReplicaSet", n + "-7d9f")) for x in range(1 if os.environ.get("STUB_SHORT") and i["spec"]["replicas"] else i["spec"]["replicas"])]
        # a second ingest replica (STUB_ROLE_PROBE2 is its probe outcome)
        if n.endswith("ingest-edge") and os.environ.get("STUB_ROLE_PROBE2"): out.append(pod(n + "-7d9f-fghij", lab, owner("ReplicaSet", n + "-7d9f")))
        if i["status"].get("replicas", 0) > i["status"].get("updatedReplicas", 0): out.append(pod(n + "-5c1b-zzzzz", lab, owner("ReplicaSet", n + "-5c1b")))
    # STUB_PODS: "name component state [owner]" per extra pod, ";" separated. state: terminating, job, ended (Failed, its
    # containers reported stopped) or a phase. owner: deleted (default: a ReplicaSet whose Deployment is gone), none,
    # unlisted (a ReplicaSet that is gone too), current or old (the revision of the Deployment with that component).
    # They are gone after a kubectl wait --for=delete, unless STUB_PODS_STUCK. STUB_PODS_AFTER=<revision>: only once
    # Helm is past that revision.
    gone = os.path.exists(os.path.join(W, "pods-gone")) and not os.environ.get("STUB_PODS_STUCK")
    if int(os.environ.get("STUB_PODS_AFTER", "0")) < st["revision"] and not gone:
        for x in filter(None, os.environ.get("STUB_PODS", "").split(";")):
            n, c, state, own = (x.split() + ["deleted"])[:4]
            same = [i for i in items if i["metadata"]["labels"].get("app.kubernetes.io/component", i["metadata"]["labels"]["app.kubernetes.io/name"]) == c]
            lab = dict(same[0]["metadata"]["labels"]) if same else {"app.kubernetes.io/instance": "agent-relay", "app.kubernetes.io/name": "worker", "app.kubernetes.io/component": c}
            d = same[0]["metadata"]["name"] if same else ""
            o = {"deleted": owner("ReplicaSet", "deleted-6b8"), "none": [], "unlisted": owner("ReplicaSet", "unlisted-1"),
                 "current": owner("ReplicaSet", d + "-7d9f"), "old": owner("ReplicaSet", d + "-5c1b")}[own]
            if state == "job": o = owner("Job", "x")
            out.append(pod(n, lab, o, {"terminating": "Running", "job": "Running", "ended": "Failed"}.get(state, state), state == "terminating", state == "ended"))
    return out
def listing(what, xs): S.out(what, {"apiVersion": "v1", "kind": "List", "metadata": {"resourceVersion": ""}, "items": [i for i in xs if selected(i["metadata"]["labels"])]}); sys.exit(0)
if "get" in a and "replicasets" in a:
    if os.environ.get("STUB_RS_FAIL"): print('Error from server (Forbidden): replicasets.apps is forbidden', file=sys.stderr); sys.exit(1)
    listing("replicasets", replicasets(deployments()))
if "get" in a and "deploy" in a and "json" in a: listing("deploy", deployments())
if "get" in a and "deploy" in a and "jsonpath" in j:
    for name, _, _ in S.WORKLOADS: print(name + " ghcr.io/example/img@sha256:" + "0" * 64)
    sys.exit(0)
if "get" in a and "jobs" in a:
    if os.environ.get("STUB_JOBS_FAIL"): print("Error from server (Forbidden): jobs.batch is forbidden", file=sys.stderr); sys.exit(1)
    env = [{"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"}] if os.environ.get("STUB_JOB_FENCE") else []
    jobs = [{"metadata": {"name": "agent-relay-hoopdb-migrate", "labels": {"app.kubernetes.io/instance": "agent-relay"}}, "spec": {"template": {"spec": {"containers": [{"name": "m", "env": env}]}}}}]
    if os.environ.get("STUB_OTHER_RELEASE"):
        jobs.append({"metadata": {"name": "other-fenced-job", "labels": {"app.kubernetes.io/instance": "other"}}, "spec": {"template": {"spec": {"containers": [{"name": "m", "env": [{"name": "SESSION_ERASE_FENCE_ENFORCED", "value": "1"}]}]}}}})
    jobs[0]["spec"]["template"]["spec"].update(json.loads(os.environ.get("STUB_JOB_SPEC") or "{}"))   # STUB_JOB_SPEC: pod spec fields
    listing("jobs", jobs)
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
if "get" in a and "pods" in a and "-l" in a and os.environ.get("STUB_PODS_FAIL"):
    print("error: the server is currently unable to handle the request", file=sys.stderr); sys.exit(1)
if "wait" in a and "--for=delete" in a: open(os.path.join(W, "pods-gone"), "w").close(); sys.exit(1 if os.environ.get("STUB_PODS_STUCK") else 0)
if "get" in a and "pods" in a and "json" in a: listing("pods", pods(deployments()))
if "get" in a and "pods" in a and "jsonpath" in j:
    for name, _, r in S.WORKLOADS:
        print(name + "-7d9f-abcde docker.io/example/img@sha256:" + "1" * 64)
        # a second ingest replica (STUB_ROLE_PROBE2 is its probe outcome)
        if r == "ingest" and os.environ.get("STUB_ROLE_PROBE2"): print(name + "-7d9f-fghij docker.io/example/img@sha256:" + "1" * 64)
    sys.exit(0)
# the worker-transition psql Job (kit-erase-wt-<read|select>-<install hash>-<run id>): its spec is kept
# for the tests as job-kit-erase-wt-<step>.json, its full name listed in wt-jobs.log
if "apply" in a and "-" in a and "--dry-run=client" not in a:
    job = json.load(sys.stdin); n = job["metadata"]["name"]
    if n.startswith("kit-erase-db-"):
        # the API stage's read-only erase database check: kept as job-kit-erase-db.json
        open(os.path.join(W, "db-jobs.log"), "a").write(n + "\n")
        open(os.path.join(W, "job-kit-erase-db.json"), "w").write(json.dumps(job)); sys.exit(0)
    open(os.path.join(W, "wt-jobs.log"), "a").write(n + "\n")
    open(os.path.join(W, "job-kit-erase-wt-%s.json" % n.split("-")[3]), "w").write(json.dumps(job)); sys.exit(0)
if "get" in a and "job" in a and "jsonpath" in j:
    n = a[a.index("job") + 1]
    if "{.metadata.uid}" in j: print("uid-" + n, end=""); sys.exit(0)
    if n.startswith("kit-erase-db-"):
        # STUB_DB_HANG: the Job never finishes (neither succeeded nor failed)
        print("/" if os.environ.get("STUB_DB_HANG") else "1/", end=""); sys.exit(0)
    print("" if os.environ.get("STUB_WT_HANG") and n.split("-")[3] == os.environ["STUB_WT_HANG"] else "1/", end=""); sys.exit(0)
# STUB_PSQL_SAYS: run the Job's real script (from its ConfigMap) with a psql that says that and fails
if "create" in a and "cm" in a and "kit-erase-" in j:
    for x in a:
        if x.startswith("--from-file=") and x.count("=") == 2: open(os.path.join(W, "cm.sh"), "w").write(open(x.split("=")[2]).read())
if "logs" in a and "job/kit-erase-" in j and os.environ.get("STUB_PSQL_SAYS"):
    import subprocess
    spec = json.load(open(os.path.join(W, "job-kit-erase-db.json" if "kit-erase-db-" in j else "job-kit-erase-wt-read.json")))
    env = {e["name"]: e.get("value", "") for e in spec["spec"]["template"]["spec"]["containers"][0]["env"]}
    env.update(OWNER_URL=os.environ["STUB_PSQL_URL"], PSQL_SAYS=os.environ["STUB_PSQL_SAYS"], PATH=os.environ["STUB_PSQL_BIN"] + ":" + os.environ["PATH"])
    out = subprocess.run(["bash", os.path.join(W, "cm.sh")], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.decode()
    open(os.path.join(W, "job-log.txt"), "a").write(out); print(out, end=""); sys.exit(0)
# the erase database check: STUB_DB_* are its findings (defaults: nothing blocks)
if "logs" in a and "job/kit-erase-db-" in j:
    if os.environ.get("STUB_DB_HANG"): sys.exit(0)
    if os.environ.get("STUB_DB_ERROR"): print("ERROR psql: could not connect to server\nDONE"); sys.exit(0)
    print("DIGEST_ROLE " + os.environ.get("STUB_DB_DIGEST", "nologin"))
    print("BRIEF_LIVE " + os.environ.get("STUB_DB_BRIEF", "0"))
    print("NARRATIVES " + os.environ.get("STUB_DB_NARRATIVES", "0"))
    print("COLLISIONS " + os.environ.get("STUB_DB_COLLISIONS", "absent"))
    print("DONE"); sys.exit(0)
if "logs" in a and "job/kit-erase-wt-" in j:
    step = j.split("job/kit-erase-wt-")[1].split()[0].split("-")[0]
    if os.environ.get("STUB_WT_HANG") == step: sys.exit(0)
    if os.environ.get("STUB_WT_FUNC") == "missing": print("FUNC missing\nDONE"); sys.exit(0)
    print("FUNC public")
    if step == "read":
        # STUB_WT_MODE_AFTER: what a read shows after the select reported an error
        after = os.environ.get("STUB_WT_MODE_AFTER") if st.get("wtRefused") else None
        print("MODE " + (after or ("selected" if st.get("wtSelected") else os.environ.get("STUB_WT_MODE", "none"))))
    elif os.environ.get("STUB_WT_REFUSE"):
        st["wtRefused"] = True; S.save(st)
        print("ERROR ERROR:  operator erase receipts already exist")
    else:
        st["wtSelected"] = True; S.save(st); print("SELECTED t")
    print("DONE"); sys.exit(0)
if "logs" in a:
    p = os.environ.get("STUB_ROLE_PROBE", "assumed")
    if "fghij" in j: p = os.environ.get("STUB_ROLE_PROBE2", p)
    if p == "assumed": print('{"event":"session_erase_aws_role","outcome":"assumed"}')
    elif p == "assumed-filtered": print('{"ts":"2026-12-08T21:27:00.000Z","level":"info","service":"session-ingest","message":"session erase","outcome":"assumed"}')
    elif p == "failed-filtered": print('{"ts":"2026-12-08T21:27:00.000Z","level":"info","service":"session-ingest","message":"session erase","outcome":"failed"}')
    elif p == "failed": print('{"event":"session_erase_aws_role","outcome":"failed","code":"session_erase_aws_sts_http_403"}')
    # "none": no probe line
    sys.exit(0)
if "rollout" in a: sys.exit(0)
if "apply" in a and "--dry-run=client" in a: sys.exit(0)
if "get" in a and "cm" in a and "rds-ca" in a and os.environ.get("STUB_NO_RDS_CA"):
    print('Error from server (NotFound): configmaps "rds-ca" not found', file=sys.stderr); sys.exit(1)
sys.exit(0)
X

cat > "$T/bin/aws" <<'X'
#!/usr/bin/env bash
echo "aws $*" >> "$W/aws.log"
case "$*" in
  *"opensearch describe-domain"*) [[ -n "${STUB_OS_DENY:-}" ]] && { echo "AccessDeniedException" >&2; exit 254; }
    printf '{"DomainStatus":{"AdvancedSecurityOptions":{"Enabled":%s,"InternalUserDatabaseEnabled":%s}}}\n' "${STUB_FGAC:-true}" "${STUB_INTERNAL_DB:-true}" ;;
  *"eks list-pod-identity-associations"*) [[ "$*" == *"--service-account agent-relay-ingest-edge"* ]] || exit 0; printf '%s\n' "${STUB_INGEST_ASSOC:-a-123}" ;;
  *"eks describe-pod-identity-association"*) printf '%s\n' "${STUB_INGEST_ROLE:-arn:aws:iam::123456789012:role/agent-relay-ingest}" ;;
  *"iam get-role"*) case "${STUB_TRUST:-trusts}" in deny) echo "AccessDenied" >&2; exit 254 ;;
       conditional_other) printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::999999999999:root"},"Action":"sts:AssumeRole","Condition":{"StringEquals":{"sts:ExternalId":"x"}}}]}\n' ;;
       conditional) printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::123456789012:root"},"Action":["sts:AssumeRole","sts:TagSession"],"Condition":{"ArnEquals":{"aws:PrincipalArn":"arn:aws:iam::123456789012:role/agent-relay-ingest"}}}]}\n' ;;
       trusts) printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"%s"},"Action":["sts:AssumeRole","sts:TagSession"]}]}\n' "${STUB_INGEST_ROLE:-arn:aws:iam::123456789012:role/agent-relay-ingest}" ;;
       *) printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}\n' ;; esac ;;
  *"get-bucket-versioning"*) case "${STUB_VERSIONING:-Enabled}" in deny) echo "AccessDenied" >&2; exit 254 ;; empty) ;; *) printf '{"Status":"%s"}\n' "${STUB_VERSIONING:-Enabled}" ;; esac ;;
  # STUB_ENC: none (default) | AES256 | aws:kms | deny | nocode (fails with no error code)
  #           | kms-arn | kms-alias | kms-aws (SSE-KMS by customer managed key ARN, by alias, aws/s3)
  *"get-bucket-encryption"*) case "${STUB_ENC:-none}" in
       none) echo "An error occurred (ServerSideEncryptionConfigurationNotFoundError) when calling the GetBucketEncryption operation" >&2; exit 254 ;;
       deny) echo "An error occurred (AccessDenied) when calling the GetBucketEncryption operation: Access Denied" >&2; exit 254 ;;
       nocode) echo "Unable to locate credentials. You can configure credentials by running \"aws configure\"." >&2; exit 253 ;;
       # SSE-KMS with a customer managed key named by key ARN or by alias, or the AWS managed aws/s3 key
       kms-arn) printf '{"ServerSideEncryptionConfiguration":{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms","KMSMasterKeyID":"%s"},"BucketKeyEnabled":false}]}}\n' "$STUB_KEY_ARN" ;;
       kms-alias) printf '{"ServerSideEncryptionConfiguration":{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms","KMSMasterKeyID":"alias/session-key"},"BucketKeyEnabled":false}]}}\n' ;;
       kms-aws) printf '{"ServerSideEncryptionConfiguration":{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms","KMSMasterKeyID":"alias/aws/s3"},"BucketKeyEnabled":true}]}}\n' ;;
       *) printf '{"ServerSideEncryptionConfiguration":{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"%s"},"BucketKeyEnabled":false}]}}\n' "$STUB_ENC" ;; esac ;;
  # STUB_KMS: ok (default) | deny | aws (an AWS managed key)
  *"kms describe-key"*) case "${STUB_KMS:-ok}" in
       deny) echo "An error occurred (AccessDeniedException) when calling the DescribeKey operation" >&2; exit 254 ;;
       aws) printf '%s\tAWS\n' "$STUB_KEY_ARN" ;;
       *) printf '%s\tCUSTOMER\n' "$STUB_KEY_ARN" ;; esac ;;
  # STUB_LIFECYCLE: none (default) | deny | expire | noncurrent | marker | elsewhere | disabled | nocode
  *"get-bucket-lifecycle-configuration"*) case "${STUB_LIFECYCLE:-none}" in
       none) echo "An error occurred (NoSuchLifecycleConfiguration) when calling the GetBucketLifecycleConfiguration operation" >&2; exit 254 ;;
       deny) echo "An error occurred (AccessDenied) when calling the GetBucketLifecycleConfiguration operation: Access Denied" >&2; exit 254 ;;
       nocode) echo "Could not connect to the endpoint URL" >&2; exit 255 ;;
       expire) echo '{"Rules":[{"ID":"expire-sessions","Status":"Enabled","Filter":{"Prefix":"96bulls/"},"Expiration":{"Days":30}}]}' ;;
       noncurrent) echo '{"Rules":[{"ID":"old-versions","Status":"Enabled","Filter":{},"NoncurrentVersionExpiration":{"NoncurrentDays":7}}]}' ;;
       marker) echo '{"Rules":[{"ID":"markers","Status":"Enabled","Filter":{"And":{"Prefix":"96bulls/a/","Tags":[{"Key":"k","Value":"v"}]}},"Expiration":{"ExpiredObjectDeleteMarker":true}}]}' ;;
       elsewhere) echo '{"Rules":[{"ID":"logs","Status":"Enabled","Filter":{"Prefix":"logs/"},"Expiration":{"Days":30}},{"ID":"mpu","Status":"Enabled","Filter":{"Prefix":""},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}}]}' ;;
       disabled) echo '{"Rules":[{"ID":"off","Status":"Disabled","Filter":{"Prefix":"96bulls/"},"Expiration":{"Days":30}}]}' ;; esac ;;
  *) exit 0 ;;
esac
X
chmod +x "$T/bin/"*
export W PATH="$T/bin:$PATH" NO_TOKEN_CACHE=1 STUB_KEY_ARN=arn:aws:kms:us-west-2:123456789012:key/1111aaaa-2222-3333-4444-555566667777

# Install Secrets 03 made (backup_secrets reads them by name).
seed_secret() { mkdir -p "$W/secrets/$1"; printf '%s' "$3" > "$W/secrets/$1/$2"; }
seed_secret agent-relay-secrets selfhost-encryption-key SYNTH_ENC_KEY
seed_secret agent-relay-secrets SUMMARY_MASTER_KEYS SYNTH_SUMMARY_KEY
seed_secret agent-relay-secrets HOOPDB_MIGRATION_URL postgresql://hoopdb_owner:SYNTH_OWNER_PW@db.example.org/hoopdb
WTR=arn:aws:iam::123456789012:role/session-eraser   # the eraser role the FAW fence stage attests
reset() { rm -rf "$W/state.json" "$W"/job-*.json "$T/state/session-erase/worker-transition-"* "$W"/*.log "$W/pods-gone" "$W/secrets/session-erase-"* "$W/secrets/os-eraser"; printf '%s\n' "$VALUES0" > "$T/values.yaml"; }
run08() { ( cd "$SK" && "${ERASE_TEST_BASH:-bash}" 08-session-erase.sh "$@" 2>&1 ); }
run08s() { ( cd "$SK" && "${ERASE_TEST_BASH:-bash}" 08-session-erase.sh "$@" 2>"$T/stderr.txt" ); }   # stdout only; stderr in $T/stderr.txt
changed() { grep -qE '(^| )(create|patch|delete|label|annotate|scale|rollout restart|apply -f)( |$)' "$W/k.log" 2>/dev/null || grep -q ' upgrade ' "$W/helm.log" 2>/dev/null; }
hv() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -c1-64; }
noleak() { # value [output]: never in argv logs, evidence, VALUES, the state dir outside Secrets, or what the run printed
  local f files=() rc
  for f in "$W/k.log" "$W/helm.log" "$W/aws.log" "$SK/evidence" "$T/values.yaml" "$T/state"; do [[ -e "$f" ]] && files+=("$f"); done
  printf '%s' "${2:-}" > "$T/printed.txt"; files+=("$T/printed.txt")
  grep -rqF -- "$1" "${files[@]}"; rc=$?
  [[ $rc == 1 ]]   # 1 = no match; 0 = leaked; 2 = unreadable, which is not proof of no leak
}

# --- usage and refusals that need no cluster ------------------------------------
o="$(run08)"; rc=$?
expect "08 without an action prints usage and exits 2" '[[ $rc == 2 ]] && grep -q -- "--check" <<<"$o"'
o="$(run08 --stage fence --stage bytes)"; rc=$?
expect "08 refuses two stages in one run" '[[ $rc != 0 ]] && grep -q "one stage per run" <<<"$o"'
o="$(run08 --stage fence-off)"; rc=$?
expect "08 has no fence-off and says why" '[[ $rc != 0 ]] && grep -q "never removed" <<<"$o"'
o="$(run08 --stage)"; rc=$?
expect "08 --stage without a name is refused" '[[ $rc != 0 ]] && grep -q "needs a name" <<<"$o"'

# --- lib.sh set_values -------------------------------------------------------------
SV="$T/sv.yaml"
printf 'global:\n  operatorSessionErase:\n    fenceEnforced: false  # set by 08\n  other: "a # b"  # keep\nx: 1\n' > "$SV"
( cd "$SK" && KIT_NO_ENV=1 VALUES="$SV" bash -c 'source ./lib.sh; set_values "$1"' _ '[[["global","operatorSessionErase","fenceEnforced"],true,false],[["global","other"],"c # d",false]]' ) >/dev/null 2>&1
expect "set_values keeps a trailing inline comment on the replaced key" 'grep -qx "    fenceEnforced: true  # set by 08" "$SV" || grep -qx "    fenceEnforced: true # set by 08" "$SV"'
expect "set_values: a # inside a quoted value is not a comment; the real comment stays" 'grep -qx "  other: \"c # d\" # keep" "$SV" && grep -qx "x: 1" "$SV"'
printf 'a: {}\n' > "$SV"
( cd "$SK" && KIT_NO_ENV=1 VALUES="$SV" bash -c 'source ./lib.sh; set_values "$1"' _ '[[["a","n"],"123",false],[["a","y"],"yes",false],[["a","s"],"session-erase-s3",false],[["a","b"],true,false]]' ) >/dev/null 2>&1
expect "set_values quotes strings YAML would read as numbers/booleans (a Secret named 123 stays a string)" 'grep -qx "  n: \"123\"" "$SV" && grep -qx "  y: \"yes\"" "$SV" && grep -qx "  s: session-erase-s3" "$SV" && grep -qx "  b: true" "$SV"'

# --- release lookup, cluster capabilities, STATE_DIR --------------------------------
reset
o="$(run08 --check)"; rc=$?
expect "check: reads the release with helm history (Helm 4 has no list -a)" '[[ $rc == 0 ]] && grep -q " history agent-relay --max 1 -o json" "$W/helm.log" && ! grep -q " list " "$W/helm.log"'
expect "check: the render check passes the cluster version and API versions" 'grep -E "(^| )template " "$W/helm.log" | grep -q -- "--kube-version v1.31.4-eks-1a2b3c4 --api-versions apps/v1,batch/v1,networking.k8s.io/v1,policy/v1,autoscaling/v2,v1"'
o="$(STUB_NO_RELEASE=1 run08 --check)"; rc=$?
expect "check: no such release -> refused with the reason" '[[ $rc != 0 ]] && grep -q "no Helm release agent-relay in agent-relay" <<<"$o"'
reset
o="$(STUB_NO_CAPS=1 ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: cluster version/API versions unreadable -> refused before any change" '[[ $rc != 0 ]] && grep -q "Kubernetes version and API versions" <<<"$o" && ! changed && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
reset; printf 'x' > "$T/state/loose"; chmod 644 "$T/state/loose"
o="$(ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: a group/other-readable file in STATE_DIR -> refused, nothing changed" '[[ $rc != 0 ]] && grep -q "STATE_DIR .* is not private" <<<"$o" && grep -q "loose" <<<"$o" && ! changed'
rm -f "$T/state/loose"; chmod 755 "$T/state"
o="$(ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: a group/other-accessible STATE_DIR -> refused" '[[ $rc != 0 ]] && grep -q "is not private" <<<"$o" && ! changed'
chmod 700 "$T/state"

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
o2="$(STUB_WORKER_APP=worker STUB_WORKER_ACTIVE=1 run08 --check)"
expect "check: the running legacy Deployment is named under the label the chart renders (the subchart alias, worker)" 'grep -q "legacy Deployments still running: agent-relay-session-status-worker" <<<"$o2"'
expect "check: chart refusal for the next stage is reported, not fatal" 'grep -q "chart refuses the fence keys" <<<"$o"'
reset
o="$(STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "check: fence-aware workers stay on (no TODO)" '[[ $rc == 0 ]] && grep -q "PASS  fence-aware workers stay on: referee" <<<"$o" && ! grep -q "legacy worker Deployments active" <<<"$o" && ! grep -q "NO legacy Deployments still running" <<<"$o" && grep -q "next: bash 08-session-erase.sh --stage fence" <<<"$o"'
reset
o="$(STUB_FAW=1 STUB_FAW_NODIGEST=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "check: fence-aware mode without a capable image is a TODO" 'grep -q "no fence-capable worker image is listed" <<<"$o"'

# --- session-brief beside the erase: only when its live state proves every condition -----------
BI="ghcr.io/example/img@sha256:$(printf '0%.0s' {1..64})"; BO="ghcr.io/example/img@sha256:$(printf '1%.0s' {1..64})"
reset
o="$(STUB_BRIEF=1 STUB_FAW=1 run08 --check)"; rc=$?
expect "brief check: fenced, qualified and ready: no TODO for it" \
  '[[ $rc == 0 ]] && grep -q "PASS  session-brief stays on: agent-relay-worker-session-brief is ready" <<<"$o" && ! grep -q "legacy worker Deployments active" <<<"$o" && ! grep -q "legacy Deployments still running" <<<"$o" && ! grep -q "Missing:" <<<"$o"'
expect "brief check: read-only (no Helm upgrade, no kubectl write, VALUES untouched)" \
  '! changed && ! grep -qE " (apply|create|delete|patch|scale|rollout|annotate|edit|replace|set) " "$W/k.log" && ! grep -qE " (upgrade|install|rollback|uninstall) " "$W/helm.log" && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
# each missing condition on its own: today's refusal, and exactly that condition named
# shellcheck disable=SC2163  # "$@" holds NAME=value assignments
brief_no() { # name, text that must be named, env assignments...
  local n="$1" want="$2" o rc miss; shift 2
  reset
  o="$(export STUB_BRIEF=1 STUB_FAW=1 "$@"; run08 --check)"; rc=$?
  miss="$(sed -n 's/^ *TODO  session-brief is not verified to run beside the erase. Missing: //p' <<<"$o")"
  expect "brief check, $n: refused, names exactly that" \
    '[[ $rc == 0 && "$miss" == *"$want"* && "$miss" != *"; "* ]] && grep -q "TODO  legacy worker Deployments active: session-brief$" <<<"$o" && grep -q "components.session-brief.replicas: 0" <<<"$o" && ! changed'
  reset
  o="$(export STUB_BRIEF=1 STUB_FAW=1 ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes "$@"; run08 --stage fence)"; rc=$?
  expect "brief fence, $n: refused, nothing changed" \
    '[[ $rc != 0 ]] && grep -q "stage fence refused" <<<"$o" && grep -qF -- "$want" <<<"$o" && ! changed && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
}
brief_no "no fence env" "agent-relay-worker-session-brief does not carry SESSION_ERASE_FENCE_ENFORCED=1" 'STUB_BRIEF_ENV={"SESSION_ERASE_FENCE_ENFORCED":null}'
brief_no "the opt-in is not in the release" "eraseFence.enforced is not true in the release" STUB_BRIEF_NOENFORCE=1 ERASE_FENCE_AWARE_WORKERS=1
brief_no "image not listed for briefs" "$BI is not in global.operatorSessionErase.fenceCapableBriefDigests (fenceCapableWorkerDigests does not cover session-brief)" STUB_BRIEF_NODIGEST=1
brief_no "another image than the ingest edge" "runs $BO but the ingest edge runs $BI" "STUB_BRIEF_IMAGE=$BO" "STUB_BRIEF_LIST=$BO"
brief_no "a tag instead of a digest" "is not pinned to one image digest (ghcr.io/example/img:latest)" STUB_BRIEF_IMAGE=ghcr.io/example/img:latest
brief_no "not ready" "agent-relay-worker-session-brief is not ready (ready 0/1" STUB_BRIEF_UNREADY=1
brief_no "an old pod still runs" "agent-relay-worker-session-brief is not ready" STUB_UNROLLED=brief
brief_no "no /readyz probe" "has no readiness probe on /readyz" STUB_BRIEF_NOPROBE=1
brief_no "another bucket" "Locker bucket differs from the ingest edge" 'STUB_BRIEF_ENV={"LOCKER_BUCKET":"elsewhere"}'
brief_no "another region" "Locker region differs from the ingest edge" 'STUB_BRIEF_ENV={"LOCKER_REGION":"eu-west-1"}'
brief_no "another endpoint" "Locker endpoint differs from the ingest edge" 'STUB_BRIEF_ENV={"LOCKER_ENDPOINT":"https://s3.example.org"}'
brief_no "another key root" "key prefix (nativeBrief.keyPrefix) differs from ingestEdge.keyRoot" 'STUB_BRIEF_ENV={"PIPELINE_KEY_PREFIX":"other"}'
brief_no "another Locker provider" "runs on Locker provider azure-blob, not s3" 'STUB_BRIEF_ENV={"LOCKER_PROVIDER":"azure-blob"}'
brief_no "not the canonical sweep" "is not the canonical-input sweep worker" 'STUB_BRIEF_ENV={"SESSION_BRIEF_SWEEP_SECONDS":"0"}'
brief_no "push on" "has push on" 'STUB_BRIEF_ENV={"SESSION_BRIEF_MAX_DELAY_SECONDS":"900"}'
brief_no "first-summary lane on" "has the first-summary lane on" 'STUB_BRIEF_ENV={"SESSION_BRIEF_FIRST_SUMMARY_LANE":"backfill"}'
brief_no "model key not from a Secret" "does not read OPENAI_API_KEY from a Secret" STUB_BRIEF_NOKEY=1
brief_no "on in the values but not running" "no session-brief Deployment is running, so its fence cannot be verified" STUB_BRIEF_GONE=1
reset
o="$(STUB_BRIEF=1 STUB_FAW=1 STUB_BRIEF_NODIGEST=1 STUB_BRIEF_UNREADY=1 STUB_BRIEF_ENV='{"SESSION_ERASE_FENCE_ENFORCED":"0"}' run08 --check)"; rc=$?
expect "brief check: several missing conditions are all named" 'grep "Missing:" <<<"$o" | grep "does not carry SESSION_ERASE_FENCE_ENFORCED=1" | grep "fenceCapableBriefDigests" | grep -q "is not ready"'
reset
o="$(STUB_BRIEF=1 STUB_FAW=1 STUB_FAW_NODIGEST=1 run08 --check)"; rc=$?
expect "brief check: an image the worker transition would refuse is named before any change" 'grep -q "TODO  the services image $BI is not in global.operatorSessionErase.fenceCapableWorkerDigests" <<<"$o"'
# end to end: fence (and the worker transition), then bytes; then the brief loses its fence
reset
o="$(STUB_BRIEF=1 STUB_FAW=1 STUB_WORKER_ACTIVE=1 ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "brief fence: a verified session-brief keeps running through the fence, with referee; the transition is selected" \
  '[[ $rc == 0 ]] && changed && grep -q "PASS  session-brief (agent-relay-worker-session-brief) is fenced, qualified and ready" <<<"$o" && grep -q "PASS  fence-aware workers (agent-relay-session-status-worker) carry" <<<"$o" && [[ "$(jq -r .wtSelected "$W/state.json")" == true ]] && ! grep -q " scale " "$W/k.log"'
expect "brief fence: the stage never writes the brief's own opt-in" '! grep -q "session-brief" "$T/values.yaml"'
o="$(STUB_BRIEF=1 STUB_FAW=1 STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "brief check after the fence: verified, next is bytes" '[[ $rc == 0 ]] && grep -q "PASS  session-brief (agent-relay-worker-session-brief) is fenced, qualified and ready" <<<"$o" && grep -q "next: bash 08-session-erase.sh --stage bytes" <<<"$o"'
o="$(STUB_BRIEF=1 STUB_FAW=1 STUB_WORKER_ACTIVE=1 STUB_BRIEF_UNREADY=1 run08 --check)"; rc=$?
expect "brief check after the fence: not ready is a FAIL and the fence does not count as live" '[[ $rc != 0 ]] && grep -q "FAIL  session-brief (agent-relay-worker-session-brief) runs beside the erase fence without being verified. Missing: agent-relay-worker-session-brief is not ready" <<<"$o" && grep -q "next: bash 08-session-erase.sh --stage fence" <<<"$o"'
: > "$W/helm.log"; : > "$W/k.log"
o="$(STUB_BRIEF=1 STUB_FAW=1 STUB_WORKER_ACTIVE=1 STUB_BRIEF_ENV='{"SESSION_ERASE_FENCE_ENFORCED":null}' ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "brief bytes: refused while the running session-brief lacks the fence" \
  '[[ $rc != 0 ]] && grep -q "FAIL  session-brief is not verified to run beside the erase. Missing: agent-relay-worker-session-brief does not carry SESSION_ERASE_FENCE_ENFORCED=1" <<<"$o" && ! changed && [[ "$(jq -r .bytes "$W/state.json")" != true ]]'

# --- one worker container: every setting comes from it, never from a container beside it -----------
PC='["spec","template","spec","containers"'   # path of the containers in STUB_PATCH
FE='{"name":"SESSION_ERASE_FENCE_ENFORCED","value":"1"}'
PROXY='{"name":"proxy","image":"docker.io/example/proxy:1","env":[{"name":"LOG_LEVEL","value":"info"}],"envFrom":[{"configMapRef":{"name":"proxy"}}]}'
# what the pooled reading accepted: the worker lacks something, a container beside it has it
brief_no "two containers on one image, only the other one fenced" "agent-relay-worker-session-brief does not carry SESSION_ERASE_FENCE_ENFORCED=1" \
  'STUB_BRIEF_ENV={"SESSION_ERASE_FENCE_ENFORCED":null}' "STUB_PATCH={\"session-brief\":[$PC,\"+\",{\"name\":\"helper\",\"image\":\"$BI\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"helper\"},$FE]}]]}"
brief_no "the /readyz probe is on the first container, not the worker" "has no readiness probe on /readyz" \
  STUB_BRIEF_NOPROBE=1 "STUB_PATCH={\"session-brief\":[$PC,\"<\",{\"name\":\"helper\",\"image\":\"$BI\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"helper\"}],\"readinessProbe\":{\"httpGet\":{\"path\":\"/readyz\",\"port\":\"health\"}}}]]}"
brief_no "the right bucket is on the first container, not the worker" "Locker bucket differs from the ingest edge" \
  'STUB_BRIEF_ENV={"LOCKER_BUCKET":"elsewhere"}' "STUB_PATCH={\"session-brief\":[$PC,\"<\",{\"name\":\"helper\",\"image\":\"$BI\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"helper\"},{\"name\":\"LOCKER_BUCKET\",\"value\":\"sessions-bucket\"}],\"readinessProbe\":{\"httpGet\":{\"path\":\"/readyz\",\"port\":\"health\"}}}]]}"
brief_no "the health port name is another port" "has no readiness probe on /readyz" "STUB_PATCH={\"session-brief\":[$PC,0,\"ports\",[{\"name\":\"health\",\"containerPort\":9999}]]]}"
# no one clear worker container
brief_no "two session-brief containers, one unfenced" "2 containers run SERVICE=session-brief (c, second)" \
  "STUB_PATCH={\"session-brief\":[$PC,\"+\",{\"name\":\"second\",\"image\":\"$BI\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"session-brief\"}]}]]}"
brief_no "a second session-brief as a native sidecar" "2 containers run SERVICE=session-brief (c, second)" \
  "STUB_PATCH={\"session-brief\":[[\"spec\",\"template\",\"spec\",\"initContainers\",[{\"name\":\"second\",\"image\":\"$BI\",\"restartPolicy\":\"Always\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"session-brief\"}]}]]]}"
brief_no "the same image beside it with no SERVICE" "container second may run a second one (the same image, no SERVICE)" \
  "STUB_PATCH={\"session-brief\":[$PC,\"+\",{\"name\":\"second\",\"image\":\"$BI\"}]]}"
brief_no "another legacy worker beside it" "container second may run a second one (SERVICE=bob-costas)" \
  "STUB_PATCH={\"session-brief\":[$PC,\"+\",{\"name\":\"second\",\"image\":\"docker.io/example/other:1\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"bob-costas\"}]}]]}"
brief_no "SERVICE not a literal" "no container has the literal SERVICE=session-brief, container c: SERVICE comes from valueFrom, not a literal" \
  'STUB_BRIEF_ENV={"SERVICE":null}' "STUB_PATCH={\"session-brief\":[$PC,0,\"env\",\"+\",{\"name\":\"SERVICE\",\"valueFrom\":{\"configMapKeyRef\":{\"name\":\"x\",\"key\":\"s\"}}}]]}"
# values that are not one literal
VF='{"name":"LOCKER_BUCKET","valueFrom":{"configMapKeyRef":{"name":"x","key":"b"}}}'
brief_no "the bucket from valueFrom" "container c: LOCKER_BUCKET comes from valueFrom, not a literal" \
  'STUB_BRIEF_ENV={"LOCKER_BUCKET":null}' "STUB_PATCH={\"session-brief\":[$PC,0,\"env\",\"+\",$VF]]}"
brief_no "an endpoint from valueFrom on the ingest edge" "the settings of the ingest edge agent-relay-ingest-edge are not clear: container c: LOCKER_ENDPOINT comes from valueFrom" \
  "STUB_PATCH={\"ingest-edge\":[$PC,0,\"env\",\"+\",{\"name\":\"LOCKER_ENDPOINT\",\"valueFrom\":{\"configMapKeyRef\":{\"name\":\"x\",\"key\":\"e\"}}}]]}"
brief_no "envFrom on the worker" "container c uses envFrom, so its settings are not all literal" "STUB_PATCH={\"session-brief\":[$PC,0,\"envFrom\",[{\"secretRef\":{\"name\":\"x\"}}]]]}"
brief_no "a setting twice, with another value" "container c: LOCKER_BUCKET is set 2 times" "STUB_PATCH={\"session-brief\":[$PC,0,\"env\",\"+\",{\"name\":\"LOCKER_BUCKET\",\"value\":\"elsewhere\"}]]}"
brief_no "the fence twice, with one value" "container c: SESSION_ERASE_FENCE_ENFORCED is set 2 times" "STUB_PATCH={\"session-brief\":[$PC,0,\"env\",\"+\",$FE]]}"
brief_no "a setting that refers to another variable" "container c: LOCKER_REGION refers to another variable, not a literal" 'STUB_BRIEF_ENV={"LOCKER_REGION":"$(AWS_REGION)"}'
reset   # both sides unreadable the same way is not a match
o="$(STUB_PATCH="{\"ingest-edge\":[$PC,0,\"env\",\"+\",{\"name\":\"LOCKER_ENDPOINT\",\"valueFrom\":{\"configMapKeyRef\":{\"name\":\"x\",\"key\":\"e\"}}}]],\"session-brief\":[$PC,0,\"env\",\"+\",{\"name\":\"LOCKER_ENDPOINT\",\"valueFrom\":{\"configMapKeyRef\":{\"name\":\"y\",\"key\":\"e\"}}}]]}" \
  STUB_BRIEF=1 STUB_FAW=1 ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "brief fence: an endpoint from valueFrom on both the worker and the ingest edge is refused, nothing changed" \
  '[[ $rc != 0 ]] && grep "Missing:" <<<"$o" | grep "ingest edge agent-relay-ingest-edge are not clear" | grep -q "worker container of agent-relay-worker-session-brief is not clear: container c: LOCKER_ENDPOINT comes from valueFrom" && ! changed'
# a sidecar of its own image is harmless, first or last
for side in '"<"' '"+"'; do
  reset
  o="$(STUB_PATCH="{\"session-brief\":[$PC,$side,$PROXY]],\"session-status-worker\":[$PC,$side,$PROXY]],\"ingest-edge\":[$PC,$side,$PROXY]]}" STUB_BRIEF=1 STUB_FAW=1 STUB_WORKER_ACTIVE=1 ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
  expect "sidecar ($side) in the brief, referee and ingest pods: no false refusal; fenced and the transition attests the worker image" \
    '[[ $rc == 0 ]] && grep -q "PASS  session-brief (agent-relay-worker-session-brief) is fenced, qualified and ready" <<<"$o" && grep -q "PASS  fence-aware workers (agent-relay-session-status-worker) carry" <<<"$o" && grep -q "every active fence-aware worker run $BI" <<<"$o" && [[ "$(jq -r .wtSelected "$W/state.json")" == true ]]'
done
# an empty literal, as the API returns it (no value key), is a literal
reset
o="$(STUB_PATCH="{\"session-brief\":[$PC,0,\"env\",\"+\",{\"name\":\"LOCKER_ENDPOINT\"}]]}" STUB_BRIEF=1 STUB_FAW=1 run08 --check)"; rc=$?
expect "brief check: an empty LOCKER_ENDPOINT literal (no value key) equals an absent one" '[[ $rc == 0 ]] && ! grep -q "Missing:" <<<"$o"'
# referee: fenced by the stage, then its fence is only on a container beside it
reset
o="$(STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"
: > "$W/helm.log"; : > "$W/k.log"
HELPER="{\"session-status-worker\":[$PC,\"+\",{\"name\":\"helper\",\"image\":\"$BI\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"helper\"},$FE]}]]}"
o="$(STUB_WORKER_NOFENCE=1 STUB_PATCH="$HELPER" STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "referee: a fence on the container beside it does not count (check)" 'grep -q "fence-aware workers without SESSION_ERASE_FENCE_ENFORCED=1: agent-relay-session-status-worker" <<<"$o" && grep -q "next: bash 08-session-erase.sh --stage fence" <<<"$o"'
o="$(STUB_WORKER_NOFENCE=1 STUB_PATCH="$HELPER" STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "referee: a fence on the container beside it does not count (bytes refused)" '[[ $rc != 0 ]] && grep -q "the fence is not on everywhere yet" <<<"$o" && ! changed'
reset
o="$(STUB_PATCH="{\"session-status-worker\":[$PC,\"+\",{\"name\":\"second\",\"image\":\"$BI\",\"env\":[{\"name\":\"SERVICE\",\"value\":\"referee\"}]}]]}" STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "referee: two worker containers are refused before any change" '[[ $rc != 0 ]] && grep -q "FAIL  the worker container of a fence-aware worker is not clear: agent-relay-session-status-worker: 2 containers run SERVICE=referee" <<<"$o" && ! changed'

# --- zero replicas means gone: the scale-down observed and no worker pod left -------------------------
# name, text that must be named, env assignments...: --check names it, --stage fence refuses, nothing changed
# shellcheck disable=SC2163  # "$@" holds NAME=value assignments
left_no() {
  local n="$1" want="$2" o rc; shift 2
  reset
  o="$(export "$@"; run08 --check)"; rc=$?
  expect "at zero, $n: check names it as not stopped, read-only" \
    '[[ $rc == 0 ]] && grep -F "TODO  not only the current rollout runs: " <<<"$o" | grep -qF -- "$want" && ! changed && ! grep -qE " (apply|create|delete|patch|scale|rollout|wait|annotate) " "$W/k.log"'
  reset
  o="$(export ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes "$@"; run08 --stage fence)"; rc=$?
  expect "at zero, $n: the fence stage refuses, nothing changed" \
    '[[ $rc != 0 ]] && grep -F "FAIL  not only the current rollout runs: " <<<"$o" | grep -qF -- "$want" && grep -q "stage fence refused" <<<"$o" && ! changed && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
}
left_no "a terminating session-brief pod" "pod brief-old (session-brief, terminating)" STUB_BRIEF=1 STUB_BRIEF_ZERO=1 STUB_FAW=1 "STUB_PODS=brief-old session-brief terminating"
left_no "a session-brief pod that still runs" "pod brief-old (session-brief, Running)" STUB_BRIEF=1 STUB_BRIEF_ZERO=1 STUB_FAW=1 "STUB_PODS=brief-old session-brief Running"
left_no "the session-brief scale-down not seen by the controller" "agent-relay-worker-session-brief is set to 0 replicas but its scale-down is not observed yet" \
  STUB_BRIEF=1 STUB_BRIEF_ZERO=1 STUB_FAW=1 'STUB_PATCH={"session-brief":[["status","observedGeneration",2]]}'
left_no "session-brief replicas still counted" "agent-relay-worker-session-brief is set to 0 replicas but its scale-down is not observed yet" \
  STUB_BRIEF=1 STUB_BRIEF_ZERO=1 STUB_FAW=1 'STUB_PATCH={"session-brief":[["status","replicas",1]]}'
left_no "a session-brief pod whose Deployment is gone" "pod brief-old (session-brief, terminating)" "STUB_PODS=brief-old session-brief terminating"
left_no "a terminating bob-costas pod" "pod bob-old (session-summary-worker, terminating)" "STUB_PODS=bob-old session-summary-worker terminating"
left_no "a terminating bob-costas pod, fence-aware mode" "pod bob-old (session-summary-worker, terminating)" STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 "STUB_PODS=bob-old session-summary-worker terminating"
left_no "a terminating referee pod" "pod ref-old (session-status-worker, terminating)" "STUB_PODS=ref-old session-status-worker terminating"
left_no "the referee scale-down not seen by the controller" "agent-relay-session-status-worker is set to 0 replicas but its scale-down is not observed yet" \
  STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 'STUB_PATCH={"session-status-worker":[["spec","replicas",0],["status","observedGeneration",2]]}'
left_no "the pods can't be listed" "the pods of the release could not be listed (error: the server is currently unable" STUB_PODS_FAIL=1
reset
o="$(STUB_BRIEF=1 STUB_BRIEF_ZERO=1 STUB_FAW=1 STUB_PODS="migrate-x migration job" ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "at zero and gone: accepted (a finished migration Job pod is not a worker)" '[[ $rc == 0 ]] && changed && grep -q "PASS  only pods of the current rollout run" <<<"$o"'
# with the fence on: a draining worker means the fence is not live
: > "$W/helm.log"; : > "$W/k.log"
for p in "brief-old session-brief" "bob-old session-summary-worker" "ref-old session-status-worker"; do
  o="$(STUB_BRIEF=1 STUB_BRIEF_ZERO=1 STUB_FAW=1 STUB_PODS="$p terminating" run08 --check)"; rc=$?
  expect "fence on, ${p#* } at zero but terminating: check FAILs" '[[ $rc != 0 ]] && grep -q "FAIL  not only the current rollout runs: pod ${p% *} (${p#* }, terminating)" <<<"$o"'
  o="$(STUB_BRIEF=1 STUB_BRIEF_ZERO=1 STUB_FAW=1 STUB_PODS="$p terminating" ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
  expect "fence on, ${p#* } at zero but terminating: bytes refused" '[[ $rc != 0 ]] && grep -q "FAIL  the fence is not on everywhere yet" <<<"$o" && grep -q "FAIL  not only the current rollout runs: pod ${p% *}" <<<"$o" && ! changed'
done
# a replaced pod of a worker that stays on: the stage waits for it, and fails when it does not go
reset
faw_pod() { ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 STUB_PODS="ref-old session-status-worker terminating" STUB_PODS_AFTER=7 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence; }
o="$(faw_pod)"; rc=$?
expect "fence: waits for the replaced referee pod to finish, then counts the fence" '[[ $rc == 0 ]] && grep -q " wait --for=delete pod/ref-old " "$W/k.log" && grep -q "PASS  only pods of the current rollout run" <<<"$o" && [[ "$(jq -r .wtSelected "$W/state.json")" == true ]]'
reset
o="$(STUB_PODS_STUCK=1 faw_pod)"; rc=$?
expect "fence: a replaced referee pod that does not finish fails the stage; the worker transition is not selected" '[[ $rc != 0 ]] && grep -q "FAIL  not only the current rollout runs: pod ref-old (session-status-worker, terminating)" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log"'

# --- one rule for every role: only pods of the current rollout, and the fence on the serving container ---
# role, Deployment name suffix, component. Each runs with the fence on and every worker active; --stage bytes
# then asks whether the fence counts.
ROLES="reader:read-api:read-api consumer:search-indexer:search-indexer ingest:ingest-edge:ingest-edge brief:session-brief:session-brief referee:session-status-worker:session-status-worker bob:session-summary-worker:session-summary-worker"
reset
ALL_ON="STUB_BRIEF=1 STUB_BOB=1 STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_AWS_ROLE_ARN=$WTR ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes"
# shellcheck disable=SC2163,SC2086  # assignments
all_on() { ( export $ALL_ON; while [[ "$1" == *=* ]]; do export "$1"; shift; done; run08 "$@" </dev/null ); }
o="$(all_on --stage fence)"; rc=$?
expect "every role, clean: a healthy fence stage passes and selects the transition" '[[ $rc == 0 ]] && grep -q "PASS  only pods of the current rollout run" <<<"$o" && [[ "$(jq -r .wtSelected "$W/state.json")" == true ]]'
cp "$W/state.json" "$T/fenced.json"
fenced() { cp "$T/fenced.json" "$W/state.json"; rm -f "$W/pods-gone" "$W"/*.log; }
FENCE_OK="PASS  fence enforced on every read API, consumer and ingest replica"
fenced; o="$(all_on STUB_VERSIONING=empty --stage bytes)"
expect "every role, clean control: the fence counts" 'grep -qF "$FENCE_OK" <<<"$o" && ! changed'
# name, text that must be named, assignments: the fence must not count, nothing changes
role_no() {
  local n="$1" want="$2" o rc; shift 2; fenced
  o="$(all_on "$@" --stage bytes)"; rc=$?
  expect "$n: the fence does not count" '[[ $rc != 0 ]] && ! grep -qF "$FENCE_OK" <<<"$o" && grep -q "FAIL  the fence is not on everywhere yet" <<<"$o" && grep -qF -- "$want" <<<"$o" && ! changed'
}
for x in $ROLES; do
  r="${x%%:*}"; c="${x##*:}"; d="${x#*:}"; d="${d%%:*}"
  role_no "$r, terminating pod" "pod p-old ($c, terminating)" "STUB_PODS=p-old $c terminating old"
  role_no "$r, terminating pod of the current revision" "pod p-old ($c, terminating)" "STUB_PODS=p-old $c terminating current"
  role_no "$r, orphan pod" "pod p-orphan ($c, Running): nothing owns it" "STUB_PODS=p-orphan $c Running none"
  role_no "$r, pod of a deleted Deployment beside its replacement" "pod p-del ($c, Running): its ReplicaSet belongs to no listed Deployment" "STUB_PODS=p-del $c Running deleted"
  role_no "$r, pod whose ReplicaSet is gone" "pod p-del ($c, Running): its ReplicaSet unlisted-1 is not a listed ReplicaSet" "STUB_PODS=p-del $c Running unlisted"
  role_no "$r, running pod of the revision before" "pod p-old ($c, Running): not the current revision of agent-relay-" "STUB_PODS=p-old $c Running old"
  case "$r" in brief) w="does not carry SESSION_ERASE_FENCE_ENFORCED=1" ;; *) w="" ;; esac
  role_no "$r, the fence only on a container beside it" "$w" "STUB_FENCE_BESIDE=$d"
  fenced; o="$(all_on STUB_VERSIONING=empty "STUB_PODS=p-evicted $c ended current" --stage bytes)"
  expect "$r, an evicted pod whose containers are reported stopped does not block" 'grep -qF "$FENCE_OK" <<<"$o"'
  role_no "$r, a Failed pod not shown to have stopped" "then kubectl -n agent-relay delete pod p-evicted" "STUB_PODS=p-evicted $c Failed current"
done
role_no "every role, the pods can't be listed" "this login needs list on deployments, replicasets and pods in agent-relay" STUB_PODS_FAIL=1
role_no "every role, the ReplicaSets can't be listed" "the ReplicaSets of the release could not be listed (Error from server (Forbidden)" STUB_RS_FAIL=1
role_no "fewer pods listed than asked for" "agent-relay-read-api asks for 2 replica(s) but 1 pod(s) of its current revision are listed" \
  'STUB_PATCH={"read-api":[["spec","replicas",2],["status","replicas",2],["status","updatedReplicas",2],["status","availableReplicas",2]]}' STUB_SHORT=1
role_no "two read API containers on the serving image" "FAIL  the fence is not on everywhere yet" "STUB_PATCH={\"read-api\":[$PC,\"+\",{\"name\":\"second\",\"image\":\"$BI\"}]]}"
fenced; o="$(all_on STUB_VERSIONING=empty "STUB_PATCH={\"read-api\":[$PC,\"<\",$PROXY]],\"search-indexer\":[$PC,\"<\",$PROXY]],\"ingest-edge\":[$PC,\"<\",$PROXY]]}" --stage bytes)"
expect "read API, consumer and ingest with a harmless sidecar first: the fence counts" 'grep -qF "$FENCE_OK" <<<"$o"'
# --check: the same rule, read-only
fenced; o="$(all_on "STUB_PODS=p-orphan read-api Running none" --check)"; rc=$?
expect "check: an orphan read API pod is a FAIL with the pod to look at, read-only" '[[ $rc != 0 ]] && grep -q "FAIL  not only the current rollout runs: pod p-orphan" <<<"$o" && grep -q "delete pod p-orphan" <<<"$o" && ! changed && ! grep -qE " (apply|create|delete|patch|scale|wait|rollout) " "$W/k.log"'
# the fence stage rolls the serving roles: what it replaces is waited for, what it can't is refused before any change
for x in reader:read-api consumer:search-indexer ingest:ingest-edge; do
  r="${x%%:*}"; c="${x##*:}"
  reset; o="$(STUB_PODS="p-old $c terminating old" STUB_PODS_AFTER=7 ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
  expect "fence, $r: waits for the replaced pod, then passes without cleanup" '[[ $rc == 0 ]] && grep -q " wait --for=delete pod/p-old " "$W/k.log"'
  reset; o="$(STUB_PODS="p-old $c terminating old" ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
  expect "fence, $r: a pod already terminating before the stage does not refuse it" '[[ $rc == 0 ]]'
  reset; o="$(STUB_PODS="p-old $c terminating old" STUB_PODS_AFTER=7 STUB_PODS_STUCK=1 ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
  expect "fence, $r: a replaced pod that stays fails the stage" '[[ $rc != 0 ]] && grep -q "FAIL  not only the current rollout runs: pod p-old ($c, terminating)" <<<"$o"'
  reset; o="$(STUB_PODS="p-orphan $c Running none" ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
  expect "fence, $r: an orphan pod is refused before any change" '[[ $rc != 0 ]] && grep -q "FAIL  not only the current rollout runs: pod p-orphan" <<<"$o" && ! changed'
  reset; o="$(STUB_FENCE_BESIDE="$c" ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
  expect "fence, $r: a fence only beside the serving container fails the stage" '[[ $rc != 0 ]] && grep -q "FAIL  $r lacks SESSION_ERASE_FENCE_ENFORCED=1" <<<"$o"'
done
# "off" is proven the same way: bytes-off needs the erase API gone from every ingest and Control pod
off_state() { reset; echo '{"fence": true, "bytes": true, "s3Secret": "session-erase-s3", "osSecret": "os-eraser"}' > "$W/state.json"; }
off_state; o="$(ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "bytes-off, clean control: passes" '[[ $rc == 0 ]] && changed'
for x in "p-orphan ingest-edge Running none" "p-orphan relay-control Running none" "p-old ingest-edge terminating old" "p-old relay-control terminating old"; do
  off_state; o="$(STUB_PODS="$x" ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
  expect "bytes-off with ${x}: the erase API may still be served, refused" '[[ $rc != 0 ]] && grep -q "the erase API is still served" <<<"$o" && ! changed'
done
off_state; jq '.handoff = true | .url = "http://x" | .apiSecret = "a"' "$W/state.json" > "$W/s" && mv "$W/s" "$W/state.json"
o="$(STUB_CONTROL_NAME=acme-api STUB_VALUES_HANDOFF=off ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "bytes-off: a relay-control Deployment under another name still has the handoff: refused" '[[ $rc != 0 ]] && grep -q "the erase API is still served" <<<"$o" && ! changed'
reset; echo '{"fence": true}' > "$W/state.json"; o="$(STUB_JOBS_FAIL=1 run08 --check)"; rc=$?
expect "check: Jobs that can't be listed are not reported as free of the fence" '[[ $rc != 0 ]] && grep -q "FAIL  Jobs carry SESSION_ERASE_FENCE_ENFORCED.*could not be listed" <<<"$o"'

# --- fence ------------------------------------------------------------------------------
reset
o="$(STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: refused while a legacy worker runs; nothing changed" '[[ $rc != 0 ]] && grep -q "stage fence refused" <<<"$o" && ! changed && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
reset
o="$(ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "fence: fence-aware workers keep running through the fence" '[[ $rc == 0 ]] && changed && ! grep -qE "scale .*(referee|bob-costas|session-status-worker|session-summary-worker)" "$W/k.log" && grep -q "fence-aware worker agent-relay-session-status-worker rolled out" <<<"$o" && grep -q "PASS  fence-aware workers (agent-relay-session-status-worker) carry SESSION_ERASE_FENCE_ENFORCED=1" <<<"$o"'
reset
o="$(STUB_FAW=1 STUB_FAW_NODIGEST=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "fence: fence-aware mode without a capable worker image is refused, nothing changed" '[[ $rc != 0 ]] && grep -q "stage fence refused" <<<"$o" && grep -q "no fence-capable worker image is listed" <<<"$o" && ! changed'
reset
o="$(STUB_UNROLLED=worker ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "fence: a fence-aware worker rollout not finished (old pods) fails the fence; the worker transition is not selected" \
  '[[ $rc != 0 ]] && grep -q "FAIL  fence-aware worker rollout not finished (old pods still run): agent-relay-session-status-worker" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log"'
o="$(STUB_UNROLLED=worker STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "check: the fence is not live while a fence-aware worker rollout is unfinished: next stays fence" \
  'grep -q "fence-aware worker rollout not finished: agent-relay-session-status-worker" <<<"$o" && grep -q "next: bash 08-session-erase.sh --stage fence" <<<"$o"'
o="$(STUB_WORKER_APP=worker STUB_WORKER_NOFENCE=1 STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: refused the same way under the chart's worker label" '[[ $rc != 0 ]] && grep -q "the fence is not on everywhere yet" <<<"$o"'
o="$(STUB_WORKER_NOFENCE=1 STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: refused while an active fence-aware worker lacks the fence (its pods may still write unfenced)" \
  '[[ $rc != 0 ]] && grep -q "the fence is not on everywhere yet" <<<"$o" && [[ "$(jq -r .bytes "$W/state.json")" != true ]]'
reset
o="$(ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "fence: fence-aware mode writes the worker fences, the unverified outcome, the reader attestation and the worker transition with the fence" \
  '[[ $rc == 0 ]] && python3 -c "import sys,yaml; v=yaml.safe_load(open(sys.argv[1])); g=v[\"global\"][\"operatorSessionErase\"]; c=v[\"sessions-pipeline\"][\"worker\"][\"components\"]; assert g[\"fenceEnforced\"] is True and g[\"unverifiedOutcome\"][\"enabled\"] is True and g[\"compatibleReceiptReaders\"] is True and g[\"workerTransition\"][\"enabled\"] is True and c[\"bob-costas\"][\"eraseFence\"][\"enforced\"] is True and c[\"referee\"][\"eraseFence\"][\"enforced\"] is True" "$T/values.yaml"'
reset
o="$(ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: without the mode only fenceEnforced is written" \
  '[[ $rc == 0 ]] && python3 -c "import sys,yaml; g=yaml.safe_load(open(sys.argv[1]))[\"global\"][\"operatorSessionErase\"]; assert g == {\"fenceEnforced\": True}, g" "$T/values.yaml"'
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
o="$(STUB_HELM_UPGRADE_FAIL=after ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: helm fails after a new revision -> VALUES keeps the fence, reconcile first" '[[ $rc != 0 ]] && grep -q "revision 8" <<<"$o" && grep -q "VALUES KEEPS" <<<"$o" && grep -q "fenceEnforced: true" "$T/values.yaml"'
reset
o="$(ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: applies and verifies (exit 0)" '[[ $rc == 0 ]] && grep -q "reader carries SESSION_ERASE_FENCE_ENFORCED=1" <<<"$o" && grep -q "no Job carries the fence" <<<"$o"'
U="$(grep ' upgrade ' "$W/helm.log")"
expect "fence: one helm upgrade with --reuse-values and one -f overlay" '[[ $(grep -c " upgrade " "$W/helm.log") == 1 ]] && grep -q -- "--reuse-values" <<<"$U" && [[ $(grep -o -- " -f " <<<"$U" | wc -l | tr -d " ") == 1 ]]'
OV="$(ls "$SK"/evidence/*-08-session-erase-*/erase-fence-values.json | tail -1)"
expect "fence: the overlay holds only global.operatorSessionErase.fenceEnforced" '[[ "$(jq -c . "$OV")" == "{\"global\":{\"operatorSessionErase\":{\"fenceEnforced\":true}}}" ]]'
expect "fence: VALUES keeps the key for later 03/06 runs" 'grep -q "fenceEnforced: true" "$T/values.yaml" && ls "$T/values.yaml".erase.*.bak >/dev/null 2>&1'
expect "fence: records configured image references and running image IDs" 'f="$(ls "$T"/state/session-erase/*-fence-*/before.txt | tail -1)" && grep -q "^# configured image references" "$f" && grep -q "^# running image IDs" "$f" && grep -q "agent-relay-read-api-7d9f-abcde docker.io/example/img@sha256:1" "$f"'
expect "fence: private Secret backup and the recorded Helm revision" 'ls "$T"/state/backups/*-before-08-fence-*/secrets.json >/dev/null 2>&1 && grep -q "revision 7" "$T"/state/session-erase/*-fence-*/before.txt'
o="$(ERASE_CONFIRM=yes run08 --stage fence)"; rc=$?
expect "fence: rerun is a no-op" '[[ $rc == 0 ]] && grep -q "already on everywhere" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == 1 ]]'

o="$(STUB_OTHER_RELEASE=1 run08 --check)"; rc=$?
expect "check: another release in the namespace (erase off, a fenced Job) is ignored" '[[ $rc == 0 ]] && grep -q "next: bash 08-session-erase.sh --stage bytes" <<<"$o" && ! grep -q "other-" <<<"$o"'
o="$(STUB_UNROLLED=reader run08 --check)"; rc=$?
expect "check: an unfinished fence rollout is called out and the next stage stays fence" 'grep -q "reader rollout not finished: agent-relay-read-api (updated 1/1, available 2)" <<<"$o" && grep -q "next: bash 08-session-erase.sh --stage fence" <<<"$o"'
o="$(STUB_UNROLLED=consumer ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: refused while the fence rollout has not finished (old reader pods)" '[[ $rc != 0 ]] && grep -q "the fence is not on everywhere yet" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == 1 ]]'
# an install whose VALUES lacks the fence (enabled by hand, or an older VALUES)
printf '%s\n' "$VALUES0" > "$T/values.yaml"
o="$(run08 --check)"; rc=$?
expect "check: VALUES without the fence the release runs is a FAIL naming the fix" '[[ $rc == 1 ]] && grep -q "FAIL  VALUES lacks erase keys" <<<"$o" && grep -q -- "--stage fence (it writes them into VALUES" <<<"$o"'
o="$(run08 --stage fence </dev/null)"; rc=$?
expect "fence: already on -> no upgrade, but VALUES gets the fence (backup kept)" '[[ $rc == 0 ]] && grep -q "VALUES now carries the erase keys" <<<"$o" && grep -q "fenceEnforced: true" "$T/values.yaml" && [[ $(grep -c " upgrade " "$W/helm.log") == 1 ]]'
o="$(run08 --check)"; rc=$?
expect "check: VALUES carries the fence again" '[[ $rc == 0 ]] && grep -q "VALUES carries every erase key that is on" <<<"$o"'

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
seed_secret os-eraser SESSION_ERASE_OPENSEARCH_USERNAME eraser; seed_secret os-eraser SESSION_ERASE_OPENSEARCH_PASSWORD SYNTH_OS_PASSWORD_VALUE
o="$(ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: missing S3 key (everything else met) -> refused with the minimal IAM policy, no IAM call" '[[ $rc != 0 ]] && grep -q "S3 eraser Secret session-erase-s3 does not exist" <<<"$o" && grep -q "1 unmet requirement" <<<"$o" && grep -q "s3:ListBucketVersions" <<<"$o" && grep -q "s3:DeleteObjectVersion" <<<"$o" && grep -q "arn:aws:s3:::sessions-bucket/96bulls/\*" <<<"$o" && ! grep -qi " iam " "$W/aws.log"'
o="$(STUB_VERSIONING=empty ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"
expect "bytes: an unversioned bucket is refused" 'grep -q "versioning is Disabled" <<<"$o"'
o="$(STUB_VERSIONING=deny ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"
expect "bytes: unreadable versioning asks for ERASE_BUCKET_VERSIONED=yes" 'grep -q "ERASE_BUCKET_VERSIONED=yes" <<<"$o"'
o="$(STUB_OS_DENY=1 ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: OpenSearch access control unreadable -> refused, asks for ERASE_OPENSEARCH_BASIC_AUTH=yes" '[[ $rc != 0 ]] && grep -q "can.t read OpenSearch search-domain access control" <<<"$o"'
o="$(STUB_OS_DENY=1 ERASE_OPENSEARCH_BASIC_AUTH=yes ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"
expect "bytes: ERASE_OPENSEARCH_BASIC_AUTH=yes stands in when the domain is unreadable" '! grep -q "access control with this login" <<<"$o" && grep -q "confirmed by the operator: ERASE_OPENSEARCH_BASIC_AUTH=yes" <<<"$o"'
o="$(STUB_FGAC=false ERASE_OPENSEARCH_BASIC_AUTH=yes ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: ERASE_OPENSEARCH_BASIC_AUTH=yes never overrides a reported IAM-only domain" '[[ $rc != 0 ]] && grep -q "IAM/SigV4 only" <<<"$o"'
o="$(STUB_VERSIONING=Suspended ERASE_BUCKET_VERSIONED=yes ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: ERASE_BUCKET_VERSIONED=yes does not override a Suspended answer from AWS" '[[ $rc != 0 ]] && grep -q "versioning is Suspended" <<<"$o" && ! grep -q "confirmed by the operator" <<<"$o"'
o="$(STUB_VERSIONING=deny ERASE_BUCKET_VERSIONED=yes ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"
expect "bytes: ERASE_BUCKET_VERSIONED=yes stands in when versioning is unreadable" 'grep -q "confirmed by the operator" <<<"$o"'
seed_secret session-erase-s3 SESSION_ERASE_S3_ACCESS_KEY_ID ASIASTUBSTUBSTUBSTUB; seed_secret session-erase-s3 SESSION_ERASE_S3_SECRET_ACCESS_KEY SYNTHSECRETACCESSKEYVALUE0001
o="$(ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: an existing S3 Secret holding a temporary (ASIA) key is refused" '[[ $rc != 0 ]] && grep -q "holds a temporary (ASIA...) key" <<<"$o" && ! grep -q "ASIASTUB" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == 1 ]]'
rm -rf "$W/secrets/session-erase-s3"
o="$(printf 'ASIASTUBSTUBSTUBSTUB\nSYNTHSECRETACCESSKEYVALUE0001\n' | ERASE_OPENSEARCH_SECRET=os-eraser ERASE_S3_FROM_STDIN=1 ERASE_CONFIRM=yes run08 --stage bytes)"; rc=$?
expect "bytes: a temporary (ASIA) key is refused before any upgrade" '[[ $rc != 0 ]] && grep -q "temporary" <<<"$o" && ! grep -q "upgrade.*erase-bytes" "$W/helm.log" && [[ ! -d "$W/secrets/session-erase-s3" ]]'
S3ID=AKIASTUBSTUBSTUBSTUB; S3SK=SYNTHSECRETACCESSKEYVALUE0001
o="$(printf '%s\n%s\n' "$S3ID" "$S3SK" | ERASE_OPENSEARCH_SECRET=os-eraser ERASE_S3_FROM_STDIN=1 ERASE_CONFIRM=yes run08 --stage bytes)"; rc=$?
expect "bytes: applies with the key from stdin and the OpenSearch Secret (exit 0)" '[[ $rc == 0 ]] && grep -q "ingest carries SESSION_ERASE_BYTES_ENABLED=1" <<<"$o" && grep -q "reads the S3 key from Secret session-erase-s3" <<<"$o"'
expect "bytes: the S3 Secret holds exactly the typed key" '[[ "$(cat "$W/secrets/session-erase-s3/SESSION_ERASE_S3_ACCESS_KEY_ID")" == "$S3ID" && "$(cat "$W/secrets/session-erase-s3/SESSION_ERASE_S3_SECRET_ACCESS_KEY")" == "$S3SK" ]]'
expect "bytes: the S3 secret key never reaches argv, evidence, VALUES, STATE_DIR or the output" 'noleak "$S3SK" "$o" && noleak SYNTH_OS_PASSWORD_VALUE "$o"'
OV="$(ls -t "$SK"/evidence/*-08-session-erase-*/erase-bytes-values.json | head -1)"
expect "bytes: overlay = bytes.enabled + the two Secret names only" '[[ "$(jq -c "[paths(scalars)] | map(join(\".\"))" "$OV")" == "[\"sessions-pipeline.operatorSessionErase.bytes.enabled\",\"sessions-pipeline.operatorSessionErase.bytes.s3Credentials.existingSecret\",\"sessions-pipeline.operatorSessionErase.bytes.opensearch.existingSecret\"]" ]]'

mv "$W/secrets/os-eraser" "$W/os-eraser.away"
o="$(run08 --check)"; rc=$?
expect "check: bytes on with the OpenSearch eraser Secret gone is a FAIL" '[[ $rc == 1 ]] && grep -q "byte deletion is on but the OpenSearch eraser Secret is missing" <<<"$o"'
mv "$W/os-eraser.away" "$W/secrets/os-eraser"
cp "$W/secrets/session-erase-s3/SESSION_ERASE_S3_ACCESS_KEY_ID" "$W/s3id.keep"; printf 'ASIASTUBSTUBSTUBSTUB' > "$W/secrets/session-erase-s3/SESSION_ERASE_S3_ACCESS_KEY_ID"
o="$(run08 --check)"; rc=$?
expect "check: bytes on with a temporary key in the S3 Secret is a FAIL" '[[ $rc == 1 ]] && grep -q "holds a temporary (ASIA...) key" <<<"$o"'
cp "$W/s3id.keep" "$W/secrets/session-erase-s3/SESSION_ERASE_S3_ACCESS_KEY_ID"

# --- api ---------------------------------------------------------------------------------
o="$(ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "rollback: bytes-off with the API off rolls bytes back (fence stays)" '[[ $rc == 0 ]]'
# put bytes back on for the API stage (the API stage needs it)
o="$(ERASE_OPENSEARCH_SECRET=os-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "bytes: back on with the existing S3 Secret (no prompt needed)" '[[ $rc == 0 ]]'
mkdir -p "$W/secrets/session-erase-api"; printf '%s\n' "$(printf 'a%.0s' {1..40})" > "$W/secrets/session-erase-api/SESSION_ERASE_API_SECRET"
o="$(ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: an existing API bearer with a trailing newline is refused" '[[ $rc != 0 ]] && grep -q "shorter than 32 characters or has whitespace" <<<"$o"'
printf 'short secret' > "$W/secrets/session-erase-api/SESSION_ERASE_API_SECRET"
o="$(ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: an existing short/whitespace API Secret is refused and never overwritten" '[[ $rc != 0 ]] && grep -q "shorter than 32" <<<"$o" && [[ "$(cat "$W/secrets/session-erase-api/SESSION_ERASE_API_SECRET")" == "short secret" ]]'
rm -rf "$W/secrets/session-erase-api"
o="$(STUB_NETPOL=1 ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: an ingest NetworkPolicy without a relay-control peer is refused" '[[ $rc != 0 ]] && grep -q "no ingressFrom peer selects the relay-control pods" <<<"$o" && [[ ! -d "$W/secrets/session-erase-api" ]]'
for c in wrongkey otherns notin ipblock; do
  o="$(STUB_NETPOL=1 STUB_NETPOL_FROM=$c ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
  expect "api: NetworkPolicy peer '$c' does not select relay-control -> refused" '[[ $rc != 0 ]] && grep -q "no ingressFrom peer selects the relay-control pods" <<<"$o" && [[ ! -d "$W/secrets/session-erase-api" ]]'
done
for c in control nsonly expr; do
  o="$(STUB_NETPOL=1 STUB_NETPOL_FROM=$c ERASE_CONFIRM=yes run08 --check)"; rc=$?
  expect "check: NetworkPolicy peer '$c' admits relay-control" 'grep -q "ingest NetworkPolicy (ingressFrom) admits the relay-control pods" <<<"$o"'
done
# The erase database check: each blocker refuses the stage, with its fix line, before any change.
n0="$(grep -c " upgrade " "$W/helm.log")"
o="$(STUB_DB_DIGEST=login ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: a bulls96_digest_narrative that can log in refuses the stage with the NOLOGIN fix, before any change" \
  '[[ $rc != 0 ]] && grep -q "FAIL  bulls96_digest_narrative can log in" <<<"$o" && grep -q "fix: as the RDS master: ALTER ROLE bulls96_digest_narrative NOLOGIN;" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == $n0 && ! -d "$W/secrets/session-erase-api" ]]'
expect "api: the erase database check is one read-only Job as the HoopDb migration owner (URL from the Secret, TLS verified)" \
  'jq -e "(.spec.template.spec.containers[0].env | (map(select(.name == \"OWNER_URL\"))[0].valueFrom.secretKeyRef == {name: \"agent-relay-secrets\", key: \"HOOPDB_MIGRATION_URL\"}) and (map(select(.name == \"PGOPTIONS\"))[0].value == \"-c default_transaction_read_only=on\") and (map(select(.name == \"PGSSLMODE\"))[0].value == \"verify-full\")) and (.spec.template.spec.volumes | map(select(.name == \"ca\"))[0].configMap == {name: \"rds-ca\"})" "$W/job-kit-erase-db.json" >/dev/null && grep -qE "^kit-erase-db-[0-9a-f]{8}-[0-9a-f]{6}$" "$W/db-jobs.log" && grep -q "delete job kit-erase-db-" "$W/k.log" && grep -q "delete cm kit-erase-db-" "$W/k.log"'
expect "api: the erase database check never puts the owner URL in argv, evidence or output" 'noleak SYNTH_OWNER_PW "$o"'
expect "api: the erase database check Job owns its ConfigMap (removed with it after a Ctrl-C) and has a deadline" \
  'grep -qE "patch cm kit-erase-db-[0-9a-f]{8}-[0-9a-f]{6} --type merge -p .*\"ownerReferences\":\[\{\"apiVersion\":\"batch/v1\",\"kind\":\"Job\",\"name\":\"kit-erase-db-[0-9a-f]{8}-[0-9a-f]{6}\",\"uid\":\"uid-kit-erase-db-" "$W/k.log" && jq -e ".spec.activeDeadlineSeconds == 600" "$W/job-kit-erase-db.json" >/dev/null'
o="$(STUB_DB_BRIEF=1 STUB_DB_NARRATIVES=3 STUB_DB_COLLISIONS=2 ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: a live brief writer, cached narratives and colliding ids each refuse the stage with their fix" \
  '[[ $rc != 0 ]] && grep -q "FAIL  the session brief document writer is live" <<<"$o" && grep -q "SELECT sessions.set_session_brief_documents_live(false);" <<<"$o" && grep -q "FAIL  sessions.daily_digest_narratives holds 3 cached narrative(s)" <<<"$o" && grep -q "DELETE FROM sessions.daily_digest_narratives;" <<<"$o" && grep -q "FAIL  2 session id(s) are used by more than one harness" <<<"$o" && grep -q "ERASE_ACCEPT_SOURCE_COLLISIONS=yes" <<<"$o" && grep -qF "stage api refused: 3 unmet requirement(s)" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == $n0 ]]'
o="$(STUB_DB_ERROR=1 ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: an erase database check that could not run refuses the stage (never assumed clean)" \
  '[[ $rc != 0 ]] && grep -q "FAIL  the erase database check did not finish (psql: could not connect to server)" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == $n0 ]]'
o="$(STUB_DB_HANG=1 DBCHECK_WAIT_LOOPS=2 DBCHECK_POLL=0 ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: an erase database check Job that never finishes refuses the stage (polled to the limit)" \
  '[[ $rc != 0 ]] && grep -q "FAIL  the erase database check did not finish (the Job kit-erase-db-[0-9a-f]*-[0-9a-f]* did not complete (status ./.;" <<<"$o" && [[ $(grep -c "get job kit-erase-db-.* -o jsonpath={.status.succeeded}" "$W/k.log") -ge 2 ]] && [[ $(grep -c " upgrade " "$W/helm.log") == $n0 ]]'
o="$(STUB_MIG_EMPTY=1 STUB_REPAIR=1 STUB_WORKER_HOOPDB_SECRET=worker-hoopdb ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: databaseGuard.repair on, empty worker.migrations.hoopdb: its render-time fill (worker.hoopdb.existingSecret, key HOOPDB_MIGRATION_URL)" \
  '[[ $rc != 0 ]] && grep -q "no HoopDb migration owner URL in Secret worker-hoopdb (HOOPDB_MIGRATION_URL)" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") == $n0 ]]'
o="$(STUB_MIG_EMPTY=1 STUB_REPAIR=1 STUB_DB_DIGEST=login ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: databaseGuard.repair on, empty values, no worker.hoopdb Secret: worker.existingSecret with HOOPDB_MIGRATION_URL (the check runs; refused on its finding)" \
  'jq -e "(.spec.template.spec.containers[0].env | map(select(.name == \"OWNER_URL\"))[0].valueFrom.secretKeyRef) == {name: \"agent-relay-secrets\", key: \"HOOPDB_MIGRATION_URL\"}" "$W/job-kit-erase-db.json" >/dev/null'
rm -f "$W/job-kit-erase-db.json"
o="$(STUB_MIG_EMPTY=1 ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: databaseGuard.repair off, empty values: the migrate Job's own chain (worker.existingSecret, secretKeys.hoopdbUrl HOOPDB_URL), never HOOPDB_MIGRATION_URL" \
  '[[ $rc != 0 ]] && grep -q "no HoopDb migration owner URL in Secret agent-relay-secrets (HOOPDB_URL)" <<<"$o" && [[ ! -e "$W/job-kit-erase-db.json" && $(grep -c " upgrade " "$W/helm.log") == $n0 ]]'
o="$(STUB_MIG_EMPTY=1 STUB_NO_WORKER_SECRET=1 ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: repair off and no Secret anywhere: unknown, refused with the explicit-settings fix (never guessed)" \
  '[[ $rc != 0 ]] && grep -q "can.t tell from the release.s values which Secret and key hold the HoopDb migration owner URL" <<<"$o" && grep -q "set sessions-pipeline.worker.migrations.hoopdb.existingSecret and .key explicitly" <<<"$o" && [[ ! -e "$W/job-kit-erase-db.json" && $(grep -c " upgrade " "$W/helm.log") == $n0 ]]'
o="$(ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: applies, Control probe gets 401 (exit 0)" '[[ $rc == 0 ]] && grep -q "refused (401)" <<<"$o" && grep -q "relay-control calls http://agent-relay-ingest-edge.agent-relay.svc.cluster.local" <<<"$o"'
APIV="$(cat "$W/secrets/session-erase-api/SESSION_ERASE_API_SECRET" 2>/dev/null)"
expect "api: created a 64-character hex API secret" '[[ "$APIV" =~ ^[0-9a-f]{64}$ ]]'
expect "api: the API secret never reaches argv, evidence, VALUES, STATE_DIR or the output" '[[ -n "$APIV" ]] && noleak "$APIV" "$o"'
OV="$(ls -t "$SK"/evidence/*-08-session-erase-*/erase-api-values.json | head -1)"
expect "api: same Secret name/key on both sides and the exact ingest Service URL" '[[ "$(jq -r "[.\"sessions-pipeline\".operatorSessionErase.api.existingSecret, .\"relay-control\".sessionErasureApi.existingSecret, .\"sessions-pipeline\".operatorSessionErase.api.secretKey, .\"relay-control\".sessionErasureApi.secretKey, .\"relay-control\".sessionErasureApi.url] | join(\" \")" "$OV")" == "session-erase-api session-erase-api SESSION_ERASE_API_SECRET SESSION_ERASE_API_SECRET http://agent-relay-ingest-edge.agent-relay.svc.cluster.local" ]]'
o="$(run08 --check)"; rc=$?
expect "check: fully on -> all three stages on, probe 401, exit 0" '[[ $rc == 0 ]] && grep -q "all three stages are on" <<<"$o" && grep -q "refused (401)" <<<"$o"'
expect "VALUES keeps the Secret data keys the release reads the eraser Secrets with" 'grep -q "accessKeyIdKey: SESSION_ERASE_S3_ACCESS_KEY_ID" "$T/values.yaml" && grep -q "secretAccessKeyKey: SESSION_ERASE_S3_SECRET_ACCESS_KEY" "$T/values.yaml" && grep -q "usernameKey: SESSION_ERASE_OPENSEARCH_USERNAME" "$T/values.yaml" && grep -q "passwordKey: SESSION_ERASE_OPENSEARCH_PASSWORD" "$T/values.yaml"'
o="$(STUB_DB_DIGEST=login ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: already on, but bulls96_digest_narrative can log in: refused, never reported as done" \
  '[[ $rc != 0 ]] && grep -q "the API and the Control handoff are on, but the erase runtime refuses deletes: 1 database blocker(s)" <<<"$o" && grep -q "ALTER ROLE bulls96_digest_narrative NOLOGIN;" <<<"$o" && ! grep -q "already on (every rollout finished)" <<<"$o"'
o="$(STUB_DB_COLLISIONS=2 ERASE_ACCEPT_SOURCE_COLLISIONS=yes ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: ERASE_ACCEPT_SOURCE_COLLISIONS=yes accepts colliding ids (only those sessions stay refused)" \
  '[[ $rc == 0 ]] && grep -q "2 session id(s) are used by more than one harness in a workspace: those sessions stay refused" <<<"$o" && grep -q "already on (every rollout finished)" <<<"$o"'
o="$(ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: rerun with the right Control URL is a no-op" '[[ $rc == 0 ]] && grep -q "already on (every rollout finished)" <<<"$o"'
n0="$(grep -c " upgrade " "$W/helm.log")"
jq '.url = "http://wrong.example"' "$W/state.json" > "$W/s.tmp" && mv "$W/s.tmp" "$W/state.json"
o="$(ERASE_CONFIRM=yes run08 --stage api)"; rc=$?
expect "api: a Control handoff on the wrong URL is not a no-op: the stage upgrades to the ingest Service URL" '! grep -q "already on (every rollout finished)" <<<"$o" && [[ $(grep -c " upgrade " "$W/helm.log") -gt $n0 ]] && jq -e ".url == \"http://agent-relay-ingest-edge.agent-relay.svc.cluster.local\"" "$W/state.json" >/dev/null'

# --- rollback -------------------------------------------------------------------------------
o="$(ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "rollback: bytes-off while the API is on is refused" '[[ $rc != 0 ]] && grep -q -- "--stage api-off first" <<<"$o"'
printf '%s\n' "$VALUES0" > "$T/values.yaml"   # an older VALUES without any erase key
o="$(ERASE_CONFIRM=yes run08 --stage api-off)"; rc=$?
expect "rollback: api-off into a VALUES without the fence writes the fence and bytes too" '[[ $rc == 0 ]] && grep -q "fenceEnforced: true" "$T/values.yaml" && python3 -c "import re,sys; t=open(sys.argv[1]).read(); sys.exit(0 if re.search(r\"bytes:\n\s+enabled: true\", t) else 1)" "$T/values.yaml"'
expect "rollback: api-off turns both API switches off and keeps fence + bytes" '[[ $rc == 0 ]] && jq -e ".fence and .bytes and (.api | not) and (.handoff | not)" "$W/state.json" >/dev/null'
# A VALUES with the owner erase turned on by hand: api-off must clear it too, or the
# chart's ownerEnabled-requires-api.enabled guard would refuse the rollback render.
python3 - "$T/values.yaml" <<'X'
import sys, yaml
p = sys.argv[1]; v = yaml.safe_load(open(p))
v.setdefault("sessions-pipeline", {}).setdefault("operatorSessionErase", {}).setdefault("api", {})["ownerEnabled"] = True
open(p, "w").write(yaml.safe_dump(v))
X
o="$(ERASE_CONFIRM=yes run08 --stage api-off)"; rc=$?
expect "rollback: api-off also clears a hand-set operatorSessionErase.api.ownerEnabled" '[[ $rc == 0 ]] && python3 -c "import sys,yaml; a=yaml.safe_load(open(sys.argv[1]))[\"sessions-pipeline\"][\"operatorSessionErase\"][\"api\"]; sys.exit(0 if a.get(\"ownerEnabled\") is False and a.get(\"enabled\") is False else 1)" "$T/values.yaml"'
cat > "$T/handoff.py" <<'X'
import re, sys
# the relay-control.sessionErasureApi block of VALUES (block YAML, as set_values writes it)
lines = open(sys.argv[1]).read().split("\n")
def block(start, indent):
    out = []
    for l in lines[start:]:
        st = l.lstrip(" ")
        if st and not st.startswith("#") and len(l) - len(st) <= indent: break
        out.append(l)
    return out
rc = next(i for i, l in enumerate(lines) if l == "relay-control:")
sub = block(rc + 1, 0)
i = next(i for i, l in enumerate(sub) if l.strip() == "sessionErasureApi:")
ind = len(sub[i]) - len(sub[i].lstrip(" "))
kv = {}
for l in block(rc + 1 + i + 1, ind):
    m = re.match(r"^\s+([A-Za-z]+):\s*(.*?)\s*$", l)
    if m: kv[m.group(1)] = m.group(2)
ok = kv.get("enabled") == "false" and kv.get("url") == '""' and kv.get("existingSecret") == '""'
print(kv); sys.exit(0 if ok else 1)
X
expect "rollback: VALUES has the handoff off with url and existingSecret both empty" 'python3 "$T/handoff.py" "$T/values.yaml" >/dev/null'
o="$(STUB_UNROLLED=ingest ERASE_CONFIRM=yes run08 --stage bytes-off)"; rc=$?
expect "rollback: bytes-off refused while an old ingest pod may still serve the API (api-off rollout unfinished)" '[[ $rc != 0 ]] && grep -q "the erase API is still served" <<<"$o" && jq -e ".bytes" "$W/state.json" >/dev/null'
o="$(STUB_UNROLLED=control ERASE_CONFIRM=yes run08 --stage api-off)"; rc=$?
expect "rollback: api-off rerun while Control still rolls out is not a no-op (it reruns and waits)" '! grep -q "already off in every serving pod" <<<"$o"'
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
expect "print-s3-policy: valid JSON, scoped to bucket + key root, GovCloud partition" '[[ $rc == 0 ]] && jq -e ".Statement[0].Resource == \"arn:aws-us-gov:s3:::sessions-bucket\" and .Statement[0].Condition.StringLike[\"s3:prefix\"] == [\"96bulls/*\"] and .Statement[1].Resource == \"arn:aws-us-gov:s3:::sessions-bucket/96bulls/*\" and (.Statement | length) == 4" <<<"$o" >/dev/null'

o="$(STUB_SITE=1 run08 --print-s3-policy)"; rc=$?
expect "print-s3-policy: a site: block's bucket wins over the empty component value" '[[ $rc == 0 ]] && jq -e ".Statement[1].Resource == \"arn:aws:s3:::site-bucket/96bulls/*\"" <<<"$o" >/dev/null'

# --- role mode (EKS Pod Identity) ---------------------------------------------------------
ER=arn:aws:iam::123456789012:role/session-eraser
o="$(ERASE_AWS_ROLE_ARN=arn:aws:iam::1:role/x run08 --check)"; rc=$?
expect "role: an ERASE_AWS_ROLE_ARN that is not a role ARN is refused" '[[ $rc != 0 ]] && grep -q "ERASE_AWS_ROLE_ARN must be an IAM role ARN" <<<"$o"'
o="$(ERASE_AWS_ROLE_ARN=$ER run08 --print-iam-policy)"; rc=$?
expect "print-iam-policy: eraser permissions scoped to bucket + key root + index prefix" '[[ $rc == 0 ]] && jq -e ".eraserRolePermissions.Statement | map(.Action) == [\"s3:ListBucketVersions\",\"s3:DeleteObjectVersion\",[\"s3:PutObject\",\"s3:GetObject\"],[\"s3:GetBucketVersioning\",\"s3:GetLifecycleConfiguration\",\"s3:GetEncryptionConfiguration\"],\"es:ESHttpPost\"] and .[1].Resource == \"arn:aws:s3:::sessions-bucket/96bulls/*\" and .[4].Resource == \"arn:aws:es:us-west-2:123456789012:domain/search-domain/relayhistory-*/_delete_by_query\"" <<<"$o" >/dev/null'
expect "print-iam-policy: trust names the ingest Pod Identity role (read from EKS); ingest statement targets the eraser" 'jq -e ".eraserRoleTrust.Statement[0].Principal.AWS == \"arn:aws:iam::123456789012:role/agent-relay-ingest\" and .eraserRoleTrust.Statement[0].Action == [\"sts:AssumeRole\",\"sts:TagSession\"] and .ingestRoleStatement.Resource == \"$ER\"" <<<"$o" >/dev/null'
expect "print-iam-policy: FGAC role is the delete-only eraser role, mapped to the eraser" 'jq -e ".opensearchFgacRole.name == \"relayhistory_eraser\" and .opensearchFgacRole.body.index_permissions[0].index_patterns == [\"relayhistory-*\"] and .opensearchFgacMapping.backend_roles == [\"$ER\"]" <<<"$o" >/dev/null'
expect "print-iam-policy: reads IAM/EKS only, never writes" '! grep -qE " (create|put|attach|update|tag)-" "$W/aws.log"'
o="$(STUB_BACKEND=postgres run08 --print-iam-policy)"; rc=$?
expect "print-iam-policy: no role yet -> placeholder ARN; postgres -> no es statement or FGAC" '[[ $rc == 0 ]] && jq -e "(.ingestRoleStatement.Resource | test(\"<eraser role>\")) and (.eraserRolePermissions.Statement | length) == 4 and (has(\"opensearchFgacRole\") | not)" <<<"$o" >/dev/null'

# --- fence-aware workers (FAW): eraser permissions and the bucket preflight -------------------------
FAWGETS='["s3:GetBucketVersioning","s3:GetLifecycleConfiguration","s3:GetEncryptionConfiguration"]'
reset
o="$(ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08 --print-iam-policy)"; rc=$?
expect "FAW print-iam-policy: conditional PutObject (+GetObject) on the summary sentinels and the bucket settings reads, nothing else" \
  '[[ $rc == 0 ]] && jq -e --argjson g "$FAWGETS" ".eraserRolePermissions.Statement as \$s | (\$s | map(.Action)) == [\"s3:ListBucketVersions\",\"s3:DeleteObjectVersion\",[\"s3:PutObject\",\"s3:GetObject\"],\$g,\"es:ESHttpPost\"] and \$s[2].Resource == \"arn:aws:s3:::sessions-bucket/96bulls/*/summary/*.json.enc\" and \$s[3].Resource == \"arn:aws:s3:::sessions-bucket\"" <<<"$o" >/dev/null'
o="$(ERASE_FENCE_AWARE_WORKERS=1 STUB_REGION=us-gov-west-1 run08 --print-s3-policy)"; rc=$?
expect "FAW print-s3-policy: the same two statements, in the bucket's partition" \
  '[[ $rc == 0 ]] && jq -e --argjson g "$FAWGETS" "(.Statement | length) == 4 and .Statement[2].Action == [\"s3:PutObject\",\"s3:GetObject\"] and .Statement[2].Resource == \"arn:aws-us-gov:s3:::sessions-bucket/96bulls/*/summary/*.json.enc\" and .Statement[3].Action == \$g and .Statement[3].Resource == \"arn:aws-us-gov:s3:::sessions-bucket\"" <<<"$o" >/dev/null'
o="$(run08 --print-s3-policy)"; rc=$?
expect "print-s3-policy outside FAW: the same sentinel statements (every delete writes them conditionally, so GetObject too)" '[[ $rc == 0 ]] && jq -e "(.Statement | length) == 4 and .Statement[2].Action == [\"s3:PutObject\",\"s3:GetObject\"] and .Statement[2].Resource == \"arn:aws:s3:::sessions-bucket/96bulls/*/summary/*.json.enc\"" <<<"$o" >/dev/null'

# --- SSE-KMS bucket: the eraser's KMS statement (read-only: get-bucket-encryption, kms describe-key) ---
KMSSTMT='{"Sid":"UseSessionBucketKmsKey","Effect":"Allow","Action":["kms:GenerateDataKey","kms:Decrypt"],"Resource":"arn:aws:kms:us-west-2:123456789012:key/1111aaaa-2222-3333-4444-555566667777","Condition":{"StringEquals":{"kms:ViaService":"s3.us-west-2.amazonaws.com"}}}'
nokms() { jq -e 'all((.eraserRolePermissions // .).Statement[]; (.Sid != "UseSessionBucketKmsKey") and ([.Action] | flatten | all(startswith("kms:") | not)))' <<<"$1" >/dev/null; }
reset
o="$(STUB_ENC=kms-arn ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS by key ARN: eraserRolePermissions gets UseSessionBucketKmsKey (GenerateDataKey + Decrypt, via regional S3), after the S3 statements" \
  '[[ $rc == 0 ]] && jq -e --argjson k "$KMSSTMT" ".eraserRolePermissions.Statement as \$s | (\$s | map(.Sid)) == [\"ListSessionObjectVersions\",\"DeleteSessionObjectVersions\",\"WriteSummaryEraseSentinels\",\"ReadBucketEraseSettings\",\"UseSessionBucketKmsKey\",\"DeleteSessionSearchDocuments\"] and \$s[4] == \$k" <<<"$o" >/dev/null'
expect "KMS by key ARN: notes on stderr only (stdout is one JSON document), including the key policy" \
  'jq -e . <<<"$o" >/dev/null && grep -q "customer managed key $STUB_KEY_ARN" "$T/stderr.txt" && grep -q "key policy of $STUB_KEY_ARN must also allow the eraser role" "$T/stderr.txt"'
expect "KMS: read-only AWS calls (get-bucket-encryption, kms describe-key), never a write" \
  'grep -q "s3api get-bucket-encryption --bucket sessions-bucket" "$W/aws.log" && grep -q "kms describe-key --key-id $STUB_KEY_ARN --region us-west-2" "$W/aws.log" && ! grep -qE " (create|put|attach|update|tag|delete)-" "$W/aws.log"'
reset
o="$(STUB_ENC=kms-alias ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS by alias: resolved to its key ARN with kms describe-key in the bucket region" \
  '[[ $rc == 0 ]] && jq -e --argjson k "$KMSSTMT" "[.eraserRolePermissions.Statement[] | select(.Sid == \"UseSessionBucketKmsKey\")] == [\$k]" <<<"$o" >/dev/null && grep -q "kms describe-key --key-id alias/session-key --region us-west-2" "$W/aws.log" && grep -q "resolved from alias/session-key" "$T/stderr.txt"'
reset
o="$(STUB_ENC=kms-alias STUB_KMS=aws ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS alias of an AWS managed key: no KMS statement" '[[ $rc == 0 ]] && nokms "$o"'
reset
o="$(STUB_ENC=kms-aws ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS with the AWS managed aws/s3 key: no KMS statement, no note, no describe-key" \
  '[[ $rc == 0 ]] && nokms "$o" && ! grep -q NOTE "$T/stderr.txt" && ! grep -q "describe-key" "$W/aws.log"'
o="$(STUB_ENC=AES256 ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "SSE-S3 (AES256): no KMS statement, no note" '[[ $rc == 0 ]] && nokms "$o" && ! grep -q NOTE "$T/stderr.txt"'
o="$(ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "no default encryption: no KMS statement, no note" '[[ $rc == 0 ]] && nokms "$o" && ! grep -q NOTE "$T/stderr.txt"'
o="$(STUB_ENC=deny ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "encryption unreadable (AccessDenied): the policy still prints, without a KMS statement" '[[ $rc == 0 ]] && jq -e ".eraserRolePermissions.Statement | length == 5" <<<"$o" >/dev/null && nokms "$o"'
expect "encryption unreadable: stderr says the KMS statement is undecided and shows it to add by hand" \
  'grep -q "NOTE the KMS statement could not be decided: can.t read default encryption of bucket sessions-bucket with this login (AccessDenied; s3:GetEncryptionConfiguration)" "$T/stderr.txt" && grep -q "\"arn:aws:kms:us-west-2:<account>:key/<key id>\"" "$T/stderr.txt" && grep -q "kms:ViaService" "$T/stderr.txt"'
reset
o="$(STUB_ENC=kms-alias STUB_KMS=deny ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS alias not resolvable (kms:DescribeKey denied): no statement, an undecided note" \
  '[[ $rc == 0 ]] && nokms "$o" && grep -q "alias/session-key, which could not be resolved to a key ARN (AccessDeniedException; kms:DescribeKey)" "$T/stderr.txt"'
o="$(STUB_ENC=kms-arn STUB_KMS=deny ERASE_FENCE_AWARE_WORKERS=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS key ARN with kms:DescribeKey denied: the key ARN the bucket names is used as is" \
  '[[ $rc == 0 ]] && jq -e --argjson k "$KMSSTMT" "[.eraserRolePermissions.Statement[] | select(.Sid == \"UseSessionBucketKmsKey\")] == [\$k]" <<<"$o" >/dev/null'
reset
o="$(STUB_ENC=kms-arn ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS outside FAW: the same statement (every delete writes the summary sentinels)" \
  '[[ $rc == 0 ]] && jq -e --argjson k "$KMSSTMT" "[.eraserRolePermissions.Statement[] | select(.Sid == \"UseSessionBucketKmsKey\")] == [\$k]" <<<"$o" >/dev/null'
reset
o="$(AWS_REGION=eu-central-1 STUB_ENC=kms-arn ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS: the encryption is read in the bucket's region, not the CLI default region" \
  '[[ $rc == 0 ]] && grep -q "s3api get-bucket-encryption --bucket sessions-bucket --region us-west-2" "$W/aws.log" && jq -e --argjson k "$KMSSTMT" "[.eraserRolePermissions.Statement[] | select(.Sid == \"UseSessionBucketKmsKey\")] == [\$k]" <<<"$o" >/dev/null'
reset
o="$(STUB_ENC=deny ERASE_KMS_STRICT=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS undecided with ERASE_KMS_STRICT=1 (update.sh before an IAM write): no policy, fails and says why" \
  '[[ $rc != 0 && -z "$o" ]] && grep -q "could not be decided: can.t read default encryption.*ERASE_KMS_STRICT=1" "$T/stderr.txt"'
o="$(STUB_ENC=kms-arn ERASE_KMS_STRICT=1 ERASE_AWS_ROLE_ARN=$ER run08s --print-iam-policy)"; rc=$?
expect "KMS decided with ERASE_KMS_STRICT=1: the policy prints as usual" \
  '[[ $rc == 0 ]] && jq -e --argjson k "$KMSSTMT" "[.eraserRolePermissions.Statement[] | select(.Sid == \"UseSessionBucketKmsKey\")] == [\$k]" <<<"$o" >/dev/null'
o="$(STUB_ENC=kms-arn STUB_REGION=cn-north-1 STUB_KEY_ARN=arn:aws-cn:kms:cn-north-1:123456789012:key/k1 run08s --print-s3-policy)"; rc=$?
expect "KMS in China: aws-cn key ARN, kms:ViaService with the .amazonaws.com suffix (as in every partition)" \
  '[[ $rc == 0 ]] && jq -e ".Statement[-1].Resource == \"arn:aws-cn:kms:cn-north-1:123456789012:key/k1\" and .Statement[-1].Condition.StringEquals[\"kms:ViaService\"] == \"s3.cn-north-1.amazonaws.com\"" <<<"$o" >/dev/null'
o="$(STUB_ENC=kms-arn ERASE_FENCE_AWARE_WORKERS=1 STUB_REGION=us-gov-west-1 STUB_KEY_ARN=arn:aws-us-gov:kms:us-gov-west-1:123456789012:key/k1 run08s --print-s3-policy)"; rc=$?
expect "KMS print-s3-policy (static key): the same statement in the bucket partition/region; note names the IAM user" \
  '[[ $rc == 0 ]] && jq -e ".Statement[-1] == {Sid: \"UseSessionBucketKmsKey\", Effect: \"Allow\", Action: [\"kms:GenerateDataKey\",\"kms:Decrypt\"], Resource: \"arn:aws-us-gov:kms:us-gov-west-1:123456789012:key/k1\", Condition: {StringEquals: {\"kms:ViaService\": \"s3.us-gov-west-1.amazonaws.com\"}}}" <<<"$o" >/dev/null && grep -q "allow the eraser IAM user" "$T/stderr.txt"'
reset
o="$(STUB_ENC=kms-arn STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "KMS --check: reports the customer managed key and the grant the eraser needs, read-only" \
  'grep -q "WARN  Locker bucket default encryption is SSE-KMS with customer managed key $STUB_KEY_ARN: the eraser .* needs kms:GenerateDataKey and kms:Decrypt on it" <<<"$o" && ! grep -qE " (create|put|attach|update|tag|delete)-" "$W/aws.log"'

reset
o="$(STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 run08 --check)"; rc=$?
expect "FAW check: bucket preflight OK (versioning Enabled, no default encryption, no lifecycle rule), read-only" \
  '[[ $rc == 0 ]] && grep -q "PASS  Locker bucket sessions-bucket versioning Enabled" <<<"$o" && grep -q "PASS  Locker bucket sessions-bucket default encryption none" <<<"$o" && grep -q "PASS  no lifecycle rule on bucket sessions-bucket" <<<"$o" && ! changed && ! grep -qE "s3api (put|delete)-" "$W/aws.log"'
reset
o="$(run08 --check)"; rc=$?
expect "check outside FAW: no bucket encryption or lifecycle read" '[[ $rc == 0 ]] && ! grep -qE "get-bucket-(encryption|lifecycle)" "$W/aws.log" && ! grep -q "default encryption" <<<"$o"'
reset
o="$(STUB_ENC=AES256 STUB_LIFECYCLE=elsewhere ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "FAW fence: SSE-S3 and lifecycle rules outside the key root (or without expiry) pass" \
  '[[ $rc == 0 ]] && grep -q "default encryption AES256 (SSE-S3)" <<<"$o" && grep -q "no lifecycle rule expires objects or versions under 96bulls/" <<<"$o"'
reset
o="$(STUB_LIFECYCLE=disabled ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "FAW fence: a Disabled lifecycle rule does not count" '[[ $rc == 0 ]]'
for c in "STUB_ENC=aws:kms|default encryption is aws:kms|SSEAlgorithm" \
         "STUB_ENC=aws:kms:dsse|default encryption is aws:kms:dsse|SSEAlgorithm" \
         "STUB_VERSIONING=Suspended|versioning is Suspended|Status=Enabled" \
         "STUB_LIFECYCLE=expire|expire-sessions (Expiration)|put-bucket-lifecycle-configuration" \
         "STUB_LIFECYCLE=noncurrent|old-versions (NoncurrentVersionExpiration)|put-bucket-lifecycle-configuration" \
         "STUB_LIFECYCLE=marker|markers (ExpiredObjectDeleteMarker)|put-bucket-lifecycle-configuration"; do
  IFS='|' read -r kv want fix <<<"$c"
  reset
  # shellcheck disable=SC2163  # kv is NAME=value
  o="$(export "$kv"; ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
  expect "FAW fence: $kv is refused (NO with the fix), nothing changed" \
    '[[ $rc != 0 ]] && grep -q "FAIL  .*$want" <<<"$o" && grep -q "fix: .*$fix" <<<"$o" && grep -q "stage fence refused" <<<"$o" && ! changed && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
done
reset
o="$(STUB_VERSIONING=deny STUB_ENC=deny STUB_LIFECYCLE=deny ERASE_AWS_ROLE_ARN=$WTR STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 ERASE_CONFIRM=yes ERASE_RECEIPT_READERS_CONFIRMED=yes run08 --stage fence)"; rc=$?
expect "FAW fence: settings this login can't read are UNKNOWN (warned with what to confirm), not FAIL" \
  '[[ $rc == 0 ]] && [[ "$(grep -c "WARN  UNKNOWN can.t read" <<<"$o")" == 3 ]] && grep -q "AccessDenied; s3:GetEncryptionConfiguration" <<<"$o" && grep -q "to do: confirm with the AWS admin" <<<"$o" && ! grep -q "FAIL  .*bucket" <<<"$o"'

# --- FAW: the one-time worker transition (operator_erase_select_worker_transition_v1) ------------------
WTD="$T/state/session-erase/worker-transition-$(printf 'stub|agent-relay|agent-relay' | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:8])')"
faw08() { ERASE_RECEIPT_READERS_CONFIRMED="${ERASE_RECEIPT_READERS_CONFIRMED-yes}" ERASE_AWS_ROLE_ARN="$WTR" STUB_FAW=1 ERASE_FENCE_AWARE_WORKERS=1 STUB_WORKER_ACTIVE=1 run08 "$@"; }
wt_selects() { grep -c "create cm kit-erase-wt-select" "$W/k.log" 2>/dev/null; }
reset
o="$(faw08 --check)"; rc=$?
expect "FAW check: no record of the worker transition on this machine is UNKNOWN, not \"not selected\", with how to prove it (no Job, no database)" \
  '[[ $rc == 0 ]] && grep -q "WARN  UNKNOWN worker transition (one-time owner operation): this machine has no record of it .*does not mean it is not selected" <<<"$o" && grep -q "to do: to prove it, run bash 08-session-erase.sh --stage fence" <<<"$o" && ! grep -qE "(TODO|FAIL|PASS)  .*worker transition" <<<"$o" && ! grep -q "kit-erase" "$W/k.log" && ! changed'
reset
o="$(ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: after the rollout, the worker transition is selected once, as the HoopDb migration owner" \
  '[[ $rc == 0 ]] && grep -q "worker transition SELECTED" <<<"$o" && grep -q "public.operator_erase_select_worker_transition_v1(boolean, text, text) is installed" <<<"$o" && [[ "$(wt_selects)" == 1 && -f "$WTD/selected" && ! -e "$WTD/pending" ]] && jq -e ".spec.template.spec.containers[0].env | (map(select(.name == \"OWNER_URL\"))[0].valueFrom.secretKeyRef == {name: \"agent-relay-secrets\", key: \"HOOPDB_MIGRATION_URL\"}) and (map(select(.name == \"WT_STEP\"))[0].value == \"select\")" "$W/job-kit-erase-wt-select.json" >/dev/null'
rec="$(ls "$WTD"/attestation-*.json 2>/dev/null | head -n1)"
expect "FAW fence: the attestation record is canonical JSON (no trailing newline) with the install, the one services digest and the migrations" \
  '[[ -n "$rec" ]] && python3 -c "import json,sys; b=open(sys.argv[1],\"rb\").read(); d=json.loads(b); assert b == json.dumps(d, separators=(\",\",\":\")).encode() and not b.endswith(b\"\\n\"); assert list(d) == [\"install\",\"servicesDigest\",\"migrations\",\"workerTransitionEnv\",\"at\"]; assert d[\"install\"] == \"stub/agent-relay/agent-relay\" and d[\"servicesDigest\"] == \"sha256:\" + \"0\" * 64 and d[\"workerTransitionEnv\"] is True and d[\"migrations\"] == [\"96bulls:0007_summary_erase_cutover.sql\",\"upstream:20261208030000_operator_erase_unverified_receipts.sql\"]" "$rec"'
expect "FAW fence: the owner connection verifies TLS to RDS (PGSSLMODE=verify-full, the rds-ca ConfigMap, not optional)" \
  'jq -e "(.spec.template.spec.containers[0].env | map(select(.name == \"PGSSLMODE\"))[0].value == \"verify-full\") and (.spec.template.spec.volumes | map(select(.name == \"ca\"))[0].configMap == {name: \"rds-ca\"})" "$W/job-kit-erase-wt-select.json" >/dev/null'
expect "FAW fence: \$2 is the SHA-256 of the record bytes, \$3 of the eraser role ARN string" \
  '[[ "$(jq -r ".spec.template.spec.containers[0].env[] | select(.name == \"WT_RECORD_SHA\") | .value" "$W/job-kit-erase-wt-select.json")" == "$(hv "$rec")" && "$(jq -r ".spec.template.spec.containers[0].env[] | select(.name == \"WT_ROLE_SHA\") | .value" "$W/job-kit-erase-wt-select.json")" == "$(printf %s "$WTR" | python3 -c "import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())")" ]]'
o="$(faw08 --check)"; rc=$?
expect "FAW check: a local record is reported as a record, not as proof (a database restore would undo it)" \
  '[[ $rc == 0 ]] && grep -q "WARN  UNKNOWN worker transition (one-time owner operation): this machine recorded it as selected .*a database restore since then would undo it" <<<"$o" && ! grep -qE "(TODO|FAIL|PASS)  .*worker transition" <<<"$o"'
: > "$W/k.log"; : > "$W/helm.log"
o="$(faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence rerun: already selected, proven by one read of the database (not by the record): no select, no prompt, no Helm" \
  '[[ $rc == 0 ]] && grep -q "PASS  worker transition selected (read from the database now" <<<"$o" && grep -q "worker transition already selected for this install" <<<"$o" && [[ "$(wt_selects)" == 0 && "$(grep -c "create cm kit-erase-wt-read" "$W/k.log")" == 1 ]] && ! grep -q " upgrade " "$W/helm.log"'

reset
o="$(STUB_INGEST_IMAGE="ghcr.io/example/img@sha256:$(printf '1%.0s' {1..64})" ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: the ingest edge and a worker on different digests are refused; nothing selected" \
  '[[ $rc != 0 ]] && grep -q "run different images" <<<"$o" && grep -q "the worker transition is not selected" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log" && [[ ! -e "$WTD/selected" ]]'
reset
o="$(STUB_IMAGE="ghcr.io/example/other@sha256:$(printf '2%.0s' {1..64})" ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: one image, but not in fenceCapableWorkerDigests: refused" '[[ $rc != 0 ]] && grep -q "is not in global.operatorSessionErase.fenceCapableWorkerDigests" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log"'
reset
o="$(STUB_NO_RDS_CA=1 ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: no rds-ca ConfigMap: the worker transition is refused (no unverified TLS to RDS)" '[[ $rc != 0 ]] && grep -q "ConfigMap rds-ca missing" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log"'
reset
o="$(STUB_NO_WT_ENV=1 ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: the ingest edge without SESSION_ERASE_WORKER_TRANSITION=1 is refused" \
  '[[ $rc != 0 ]] && grep -q "lacks SESSION_ERASE_WORKER_TRANSITION=1" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log" && [[ ! -e "$WTD/selected" ]]'
# The pipeline declares named parameters (p_attested boolean, ...), and
# pg_get_function_identity_arguments includes those names, so the lookup must compare types only.
expect "FAW: the worker-transition lookup compares argument types (oidvectortypes), never names" \
  'grep -q "oidvectortypes(p.proargtypes) = .\$WT_FUNCTION_ARGS." "$SK/08-session-erase.sh" && ! grep -q "pg_get_function_identity_arguments(p.oid) = " "$SK/08-session-erase.sh"'
reset
o="$(STUB_MIG_EMPTY=1 STUB_NO_WORKER_SECRET=1 ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: the migration owner Secret can't be settled: refused with the explicit-settings fix, no worker-transition Job" \
  '[[ $rc != 0 ]] && grep -q "can.t tell from the release.s values which Secret and key hold the HoopDb migration owner URL" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log" && [[ ! -e "$WTD/selected" ]]'
reset
o="$(STUB_MIG_EMPTY=1 ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: repair off, empty values: the worker transition uses the migrate Job's chain (agent-relay-secrets HOOPDB_URL)" \
  '[[ $rc != 0 ]] && grep -q "no HoopDb migration owner URL in Secret agent-relay-secrets (HOOPDB_URL)" <<<"$o" && ! grep -q "kit-erase-wt" "$W/k.log"'
reset
o="$(STUB_WT_FUNC=missing ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: the function missing from pg_proc: the release's migrations have not run; nothing selected" \
  '[[ $rc != 0 ]] && grep -q "the release.s migrations have not run" <<<"$o" && [[ "$(wt_selects)" == 0 && ! -e "$WTD/selected" ]]'
reset
o="$(STUB_WT_MODE=selected ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: the database already shows it selected: skipped with OK, never run again, recorded" \
  '[[ $rc == 0 ]] && grep -q "already shows the worker transition selected" <<<"$o" && [[ "$(wt_selects)" == 0 && -f "$WTD/selected" ]]'
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
o="$(faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence already live: the worker transition still needs a confirmation (no terminal, no ERASE_CONFIRM: stops before the call)" \
  '[[ $rc != 0 ]] && grep -q "not a terminal: confirm with ERASE_CONFIRM=yes (Select the worker transition" <<<"$o" && [[ "$(wt_selects)" == 0 && ! -e "$WTD/selected" && ! -e "$WTD/pending" ]]'
o="$(ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence already live, confirmed: the worker transition is selected" '[[ $rc == 0 ]] && grep -q "worker transition SELECTED" <<<"$o" && [[ -f "$WTD/selected" ]]'
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
o="$(DBCHECK_WAIT_LOOPS=1 DBCHECK_POLL=0 STUB_WT_HANG=select ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW: a selection whose outcome is unknown keeps its pending marker" '[[ $rc != 0 ]] && grep -q "outcome is unknown" <<<"$o" && [[ -e "$WTD/pending" && ! -e "$WTD/selected" ]]'
: > "$W/k.log"
o="$(ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW: never re-run blindly (pending, the database does not show it): refused, no second call" \
  '[[ $rc != 0 ]] && grep -q "never re-run blindly" <<<"$o" && [[ "$(wt_selects)" == 0 ]]'
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
o="$(STUB_WT_REFUSE=1 ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW: the function refusing (a receipt exists) rolls back: nothing selected, no pending marker" \
  '[[ $rc != 0 ]] && grep -q "operator_erase_select_worker_transition_v1 refused" <<<"$o" && [[ ! -e "$WTD/pending" && ! -e "$WTD/selected" ]]'
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
o="$(faw08 --check)"; rc=$?
expect "FAW check: with the fence live and no record, the next stage is bytes, and the check says that stage refuses without the worker transition" \
  'grep -q "next: bash 08-session-erase.sh --stage bytes" <<<"$o" && grep -q "WARN  UNKNOWN worker transition" <<<"$o" && grep -q "stage bytes and --stage api read it too and refuse without it" <<<"$o"'
# --- before fence, bytes and api: the live Jobs, and (bytes, api) the database's own answer -------------
# No write: no upgrade, nothing created, patched or deleted (no Job of this script either), VALUES as it was.
still() { ! changed && cmp -s "$T/values.yaml" "$T/values.before"; }
# The database was only read: the cluster writes are the read Job and its ConfigMap, and no select.
only_read() { grep -q "create cm kit-erase-wt-read-" "$W/k.log" && [[ "$(wt_selects)" == 0 ]] && ! grep -q " upgrade " "$W/helm.log" && cmp -s "$T/values.yaml" "$T/values.before" \
  && ! grep -E '(^| )(create|patch|delete|label|annotate|scale|rollout restart)( |$)' "$W/k.log" | grep -vqE ' (create|delete|patch) (cm|job) kit-erase-(wt-read|db)-'; }
at() { rm -f "$W"/*.log "$W/pods-gone"; : > "$W/k.log"; : > "$W/helm.log"; cp "$T/at-$1.json" "$W/state.json"; cp "$T/at-$1.yaml" "$T/values.yaml"; cp "$T/values.yaml" "$T/values.before"; mkdir -p "$WTD"; cp "$T/at-record" "$WTD/selected"; rm -f "$WTD/pending" "$WTD/selected.stale-"*; }
keep() { cp "$W/state.json" "$T/at-$1.json"; cp "$T/values.yaml" "$T/at-$1.yaml"; }
restored() { jq 'del(.wtSelected)' "$W/state.json" > "$T/s.json" && cp "$T/s.json" "$W/state.json"; }   # the database restored to before the selection
yes08() { ERASE_OPENSEARCH_ROLE_MAPPED=yes ERASE_CONFIRM=yes faw08 "$@" </dev/null; }
reset; echo '{}' > "$W/state.json"; keep none
o="$(yes08 --stage fence)"; rc1=$?; keep fence; cp "$WTD/selected" "$T/at-record"
o="$(yes08 --stage bytes)"; rc2=$?; keep bytes
expect "FAW bytes: the selected transition is read from the database before the upgrade" \
  '[[ $rc1 == 0 && $rc2 == 0 ]] && grep -q "PASS  worker transition selected (read from the database now" <<<"$o" && grep -q "create cm kit-erase-wt-read-" "$W/k.log" && [[ "$(wt_selects)" == 1 ]]'
expect "FAW: the read runs as the migration owner from the Secret, TLS verified, and its session is read-only" \
  'jq -e ".spec.template.spec.containers[0].env | (map(select(.name == \"OWNER_URL\"))[0].valueFrom.secretKeyRef == {name: \"agent-relay-secrets\", key: \"HOOPDB_MIGRATION_URL\"}) and (map(select(.name == \"PGOPTIONS\"))[0].value == \"-c default_transaction_read_only=on\") and (map(select(.name == \"PGSSLMODE\"))[0].value == \"verify-full\")" "$W/job-kit-erase-wt-read.json" >/dev/null && ! grep -q PGOPTIONS "$W/job-kit-erase-wt-select.json"'
o="$(yes08 --stage api)"; rc=$?; keep api
expect "FAW api: the selected transition is read from the database, then the stage goes on" '[[ $rc == 0 ]] && grep -q "PASS  worker transition selected (read from the database now" <<<"$o"'
for x in "fence none" "bytes fence" "api bytes" "fence fence" "bytes bytes" "api api"; do
  stage="${x% *}"; from="${x#* }"; n="$stage, with the install at: $from"
  at "$from"; o="$(STUB_JOBS_FAIL=1 yes08 --stage "$stage")"; rc=$?
  expect "$n: Jobs that can't be listed refuse it, zero writes" '[[ $rc != 0 ]] && grep -q "FAIL  can.t tell if a Job carries SESSION_ERASE_FENCE_ENFORCED: the Jobs could not be listed" <<<"$o" && grep -q "fix: this login needs get and list on jobs" <<<"$o" && grep -q "nothing changed" <<<"$o" && still'
  at "$from"; o="$(STUB_JOB_FENCE=1 yes08 --stage "$stage")"; rc=$?
  expect "$n: an existing fenced Job refuses it, zero writes" '[[ $rc != 0 ]] && grep -q "FAIL  Jobs carry SESSION_ERASE_FENCE_ENFORCED" <<<"$o" && grep -q "nothing changed" <<<"$o" && still'
done
# kubectl and helm answers that exit 0 but are not one complete document of the expected form
bad=""; while IFS='|' read -r kind want doc; do
  printf '%b' "$doc" > "$T/doc.json"; got=no; ( cd "$SK" && KIT_NO_ENV=1 bash -c 'source ./lib.sh; read_json "$1" "$2/rj.out" "$2/rj.err" cat "$2/doc.json"' _ "$kind" "$T" ) && got=yes
  [[ "$got" == "$want" ]] && { [[ $got == yes ]] || { [[ ! -s "$T/rj.out" ]] && grep -q "not one complete JSON document" "$T/rj.err"; }; } || bad="$bad [$kind $doc => $got]"
done <<'EOF'
List|yes|{"kind":"List","items":[]}
List|yes|{"kind":"JobList","items":[{"metadata":{"name":"a"}}]}
List|no|
List|no| \n\t
List|no|null
List|no|{"kind":"List","items":[
List|no|{"kind":"List","items":[]}{"kind":"List","items":[]}
List|no|{"kind":"List","items":{}}
List|no|{"kind":"List","items":null}
List|no|{"kind":"List"}
List|no|{"items":[]}
List|no|[]
List|no|{"kind":"List","items":["a"]}
List|no|{"kind":"List","metadata":{"continue":"x"},"items":[]}
List|no|{"kind":"Status","status":"Failure"}
Values|yes|{}
Values|no|null
Values|no|
Values|no|{} {}
UserValues|yes|null
UserValues|no|
UserValues|no|[]
History|yes|[{"revision":1,"status":"deployed","chart":"a-1"}]
History|no|[]
History|no|[{"revision":1}]
Object/ns|yes|{"metadata":{"name":"ns"}}
Object/ns|no|{"metadata":{"name":"other"}}
Object/ns|no|
EOF
expect "read_json accepts exactly one complete document of the expected form$bad" '[[ -z "$bad" ]]'
for how in empty whitespace truncated two items; do
  for x in "fence none" "bytes fence" "api bytes" "fence fence" "bytes bytes" "api api"; do
    at "${x#* }"; o="$(STUB_BAD="jobs $how" yes08 --stage "${x% *}")"; rc=$?
    expect "${x% *}, with the install at: ${x#* }: a Job list that is $how (exit 0) is not \"no Job\": refused, zero writes" \
      '[[ $rc != 0 ]] && grep -q "FAIL  can.t tell if a Job carries SESSION_ERASE_FENCE_ENFORCED: the Job list could not be read" <<<"$o" && ! grep -q "no Job .*carries the fence" <<<"$o" && still'
  done
  at api; o="$(STUB_BAD="jobs $how" yes08 --stage api-off)"; rc1=$?; o2="$(STUB_BAD="jobs $how" yes08 --stage bytes-off)"; rc2=$?
  expect "a Job list that is $how: both rollbacks still work and warn" '[[ $rc1 == 0 && $rc2 == 0 ]] && grep -q "WARN  can.t tell if a Job .*(the rollback goes on)" <<<"$o" && grep -q "(the rollback goes on)" <<<"$o2" && ! grep -q "no Job .*carries the fence" <<<"$o$o2" && [[ "$(grep -c " upgrade " "$W/helm.log")" == 2 ]]'
done
at fence; o="$(STUB_BAD="jobs empty" yes08 --check)"; rc=$?
expect "check: an empty Job list answer is a FAIL, not \"no Job carries the fence\"" '[[ $rc != 0 ]] && grep -q "FAIL  Jobs carry .*could not be read" <<<"$o" && ! grep -q "no Job .*carries the fence" <<<"$o" && still'
for what in deploy replicasets pods history values uservalues; do for how in empty two; do
  at fence; o="$(STUB_BAD="$what $how" yes08 --stage bytes)"; rc=$?
  expect "bytes: a $what answer that is $how (exit 0) refuses it and says so, zero writes" '[[ $rc != 0 ]] && grep -q "not one complete JSON document" <<<"$o" && still'
done; done
# the Job scan: init containers, and settings whose value is not in the Job
while IFS='|' read -r what want spec; do
  at fence; o="$(STUB_JOB_SPEC="$spec" yes08 --stage bytes)"; rc=$?
  if [[ -n "$want" ]]; then expect "Job scan: $what: refused, zero writes" '[[ $rc != 0 ]] && grep -qF "or may carry it (bootstrap/migration Jobs must not): agent-relay-hoopdb-migrate${want#refused}" <<<"$o" && still'
  else expect "Job scan: $what: goes on" '[[ $rc == 0 ]] && grep -q "PASS  no Job of release agent-relay carries the fence" <<<"$o"'; fi
done <<'EOF'
the fence on an init container|refused|{"initContainers":[{"name":"i","env":[{"name":"SESSION_ERASE_FENCE_ENFORCED","value":"1"}]}]}
the fence from valueFrom| [from valueFrom|{"containers":[{"name":"m","env":[{"name":"SESSION_ERASE_FENCE_ENFORCED","valueFrom":{"configMapKeyRef":{"name":"c","key":"k"}}}]}]}
envFrom on a container| [uses envFrom|{"containers":[{"name":"m","envFrom":[{"configMapRef":{"name":"c"}}]}]}
envFrom on an init container| [uses envFrom|{"initContainers":[{"name":"i","envFrom":[{"secretRef":{"name":"s"}}]}]}
other settings from valueFrom, no envFrom||{"initContainers":[{"name":"i"}],"containers":[{"name":"m","env":[{"name":"DATABASE_URL","valueFrom":{"secretKeyRef":{"name":"s","key":"k"}}}]}]}
EOF
for k in STUB_JOBS_FAIL STUB_JOB_FENCE; do
  at api; o="$(export $k=1; yes08 --stage api-off)"; rc1=$?
  o2="$(export $k=1; yes08 --stage bytes-off)"; rc2=$?
  expect "$k: the rollbacks api-off and bytes-off still work; the Jobs are only warned about" \
    '[[ $rc1 == 0 && $rc2 == 0 ]] && grep -q "WARN  .*(the rollback goes on)" <<<"$o" && grep -q "WARN  .*(the rollback goes on)" <<<"$o2" && [[ "$(grep -c " upgrade " "$W/helm.log")" == 2 ]] && [[ "$(jq -c "[.fence, .bytes // false, .api // false]" "$W/state.json")" == "[true,false,false]" ]]'
done
for x in "bytes fence" "api bytes" "bytes bytes" "api api"; do
  stage="${x% *}"; from="${x#* }"; n="$stage, with the install at: $from"
  at "$from"; restored; o="$(yes08 --stage "$stage")"; rc=$?
  expect "$n: a stale record after a database restore does not count; only read, nothing changed" '[[ $rc != 0 ]] && grep -q "FAIL  the worker transition is not selected in the database .*is stale, as after a database restore" <<<"$o" && grep -q "fix: run --stage fence" <<<"$o" && grep -q "nothing changed" <<<"$o" && only_read'
  at "$from"; rm -f "$WTD/selected"; o="$(yes08 --stage "$stage")"; rc=$?
  expect "$n: no record on this machine, but the database shows it selected: goes on" '[[ $rc == 0 ]] && grep -q "PASS  worker transition selected (read from the database now" <<<"$o"'
done
for c in "STUB_WT_MODE=unknown|can.t tell from the database if the worker transition is selected" "STUB_WT_FUNC=missing|the database does not have operator_erase_select_worker_transition_v1" "STUB_WT_HANG=read|can.t read the worker transition from the database (the Job kit-erase-wt-read-.* did not complete"; do
  at fence; restored; o="$(export "${c%%|*}"; DBCHECK_WAIT_LOOPS=1 DBCHECK_POLL=0 yes08 --stage bytes)"; rc=$?
  expect "bytes: ${c%%|*}: no proof, refused, only read" '[[ $rc != 0 ]] && grep -q "FAIL  ${c#*|}" <<<"$o" && only_read'
  at fence; restored; o="$(export "${c%%|*}"; DBCHECK_WAIT_LOOPS=1 DBCHECK_POLL=0 yes08 --stage fence)"; rc=$?
  expect "fence rerun: ${c%%|*}: no proof, nothing selected, the record is not trusted" '[[ $rc != 0 ]] && grep -q "${c#*|}" <<<"$o" && only_read'
done
at fence; restored; rm -f "$WTD/selected"; o="$(STUB_WT_MODE=unknown yes08 --stage fence)"; rc=$?
expect "fence: no record and a mode that can't be read: the one-way select does not run" '[[ $rc != 0 ]] && grep -q "can.t tell from the database if the worker transition is selected" <<<"$o" && only_read'
at fence; o="$(STUB_NO_RDS_CA=1 yes08 --stage bytes)"; rc=$?
expect "bytes: no rds-ca ConfigMap: the transition can't be read, refused, zero writes" '[[ $rc != 0 ]] && grep -q "FAIL  ConfigMap rds-ca missing, so the worker transition can.t be read" <<<"$o" && still'
at api; restored; o="$(faw08 --stage fence </dev/null)"; rc=$?
expect "fence after a database restore: the stale record is set aside and the select asks again (no terminal: refused)" \
  '[[ $rc != 0 ]] && grep -q "the record is set aside" <<<"$o" && grep -q "confirm with ERASE_CONFIRM=yes (Select the worker transition" <<<"$o" && only_read && [[ ! -e "$WTD/selected" && ! -e "$WTD/pending" ]] && ls "$WTD"/selected.stale-* >/dev/null 2>&1'
o="$(yes08 --stage fence)"; rc=$?
expect "fence after a database restore, confirmed: every check again, then selected in the database" '[[ $rc == 0 ]] && grep -q "worker transition SELECTED" <<<"$o" && [[ "$(wt_selects)" == 1 && "$(jq -r .wtSelected "$W/state.json")" == true && -f "$WTD/selected" ]]'
at api; restored; rm -f "$W"/*.log; o="$(yes08 --stage api-off)"; rc=$?
expect "a stale record does not stop a rollback (no database read)" '[[ $rc == 0 ]] && ! grep -q "kit-erase-" "$W/k.log"'
# A malformed connection URL with a (fake) password: psql quotes parts of it. The psql Jobs' real scripts
# run here (STUB_PSQL_SAYS), and nothing they or 08 write may carry the URL or the password.
BADPW='fakePw7Zq9'; BADURL="postgresql://own%3A$BADPW:12/$BADPW@db-host.invalid:5432/hoop"
mkdir -p "$T/psqlbin"; printf '#!/bin/bash\n[[ "$1" == "$OWNER_URL" ]] || { echo "ERROR:  wrong url"; exit 3; }\nprintf "%%b" "$PSQL_SAYS" >&2; exit 2\n' > "$T/psqlbin/psql"; chmod +x "$T/psqlbin/psql"
nourl() { # 08's stdout and stderr, the Job log, and (noleak) evidence, argv logs, VALUES and the state dir
  local x; for x in "$BADPW" "$BADURL" "db-host.invalid" "own%3A" "own:"; do
    ! grep -qF -- "$x" "$T/so.txt" "$T/se.txt" "$W/job-log.txt" && noleak "$x" "$o" || return 1; done; }
says() { # stage psql-message: one run, stdout and stderr apart
  at "$1"; rm -rf "$W/job-log.txt" "$SK/evidence"; [[ "$2" != bytes ]] || restored
  ( export STUB_PSQL_SAYS="$3" STUB_PSQL_URL="$BADURL" STUB_PSQL_BIN="$T/psqlbin"; yes08 --stage "$2" ) > "$T/so.txt" 2> "$T/se.txt"; rc=$?; o="$(cat "$T/so.txt" "$T/se.txt")"; }
GEN="psql could not use the connection URL, or could not connect"
while IFS='|' read -r what msg want; do
  says bytes api "$msg"
  expect "api, erase database check: $what: refused; neither the URL nor the password in stdout, stderr, the Job log or evidence" \
    '[[ $rc != 0 ]] && grep -qF "ERROR $want" "$W/job-log.txt" && grep -qF "the erase database check did not finish ($want" <<<"$o" && [[ -n "$(ls -A "$SK/evidence")" ]] && nourl'
  says fence bytes "$msg"
  expect "bytes, worker transition read: $what: the same" \
    '[[ $rc != 0 ]] && grep -qF "ERROR $want" "$W/job-log.txt" && grep -qF "the worker transition from the database ($want" <<<"$o" && nourl'
done <<EOF
a part of the password as the port|psql: error: invalid integer value "$BADPW" for connection option "port"\n|$GEN
the whole URL|psql: error: missing "=" after "$BADURL" in connection info string\n|$GEN
a password that contains ERROR: and failed:|psql: error: invalid URI "ERROR:  42501: failed: $BADPW"\n|$GEN
a part of the password as the host|psql: error: could not translate host name "$BADPW@db-host.invalid" to address: unknown\n|host not found (check the host, and that special characters in the password are percent-encoded)
the password in the user name|psql: error: connection to server at "db-host.invalid" (192.0.2.1), port 5432 failed: FATAL:  password authentication failed for user "own:$BADPW"\nconnection to server at "db-host.invalid" (192.0.2.1), port 5432 failed: FATAL:  no pg_hba.conf entry for user "own:$BADPW"\n|authentication failed
the URL without its scheme, read as a database name|psql: error: connection to server on socket "/tmp/.s.PGSQL.5432" failed: FATAL:  database "own:$BADPW@db-host.invalid" does not exist\n|the database does not exist (or the connection URL is malformed)
the password in a server error|ERROR:  42501: permission denied for schema "$BADPW"\nLOCATION:  aclcheck_error, aclchk.c:1\n|permission denied, SQLSTATE 42501
the password in an unknown server error|ERROR:  XX000: odd $BADPW\n|database error (its text is not shown; see the PostgreSQL log), SQLSTATE XX000
EOF
# the fixed reasons, from the helper as the Job gets it
: > "$T/why.sh"; ( cd "$SK" && KIT_NO_ENV=1 bash -c 'source ./lib.sh; psql_why_into "$1"' _ "$T/why.sh" )
bad=""; while IFS='|' read -r msg want; do got="$(bash -c '. "$1"; why "$(printf "%b" "$2")"' _ "$T/why.sh" "$msg")"; [[ "$got" == "$want" ]] || bad="$bad [$msg => $got]"; done <<'EOF'
psql: error: connection to server at "h" (10.0.0.1), port 5432 failed: timeout expired\n|timeout
psql: error: connection to server at "h" (10.0.0.1), port 5432 failed: Connection refused\n\tIs the server running?\n|connection refused
psql: error: connection to server at "h" (10.0.0.1), port 5432 failed: SSL error: certificate verify failed\n|TLS failure
psql: error: connection to server at "h" (10.0.0.1), port 5432 failed: FATAL:  no pg_hba.conf entry for host "1.2.3.4", user "u"\n|the server has no access rule for this login (pg_hba.conf)
psql: error: connection to server at "h" (10.0.0.1), port 5432 failed: FATAL:  role "u" is not permitted to log in\n|the login may not log in (NOLOGIN)
ERROR:  42P01: relation "sessions.x" does not exist\nLINE 1: SELECT\n|missing relation, SQLSTATE 42P01
BEGIN\nERROR:  55000: operator erase: the worker transition needs an install with no erasure receipt\n|an erasure receipt already exists in this database, SQLSTATE 55000
ERROR:  55000: operator erase: the worker transition is bound to another eraser role\n|it is already bound to another eraser role, SQLSTATE 55000
ERROR:  57014: canceling statement due to statement timeout\n|timeout, SQLSTATE 57014
something else|database error (its text is not shown; see the PostgreSQL log)
EOF
expect "psql errors map to fixed reasons, with the SQLSTATE when the server gave one$bad" '[[ -z "$bad" ]]'
expect "a query's answer is kept without the warnings psql prints beside it" \
  '[[ "$(bash -c '"'"'. "$1"; ans "$(printf "WARNING:  database \"h\" has a collation version mismatch\nDETAIL:  x\nHINT:  y\nnologin")"'"'"' _ "$T/why.sh")" == nologin ]]'

# a select that reports an error: the mode is read again before the attempt is forgotten
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
o="$(STUB_WT_REFUSE=1 STUB_WT_MODE_AFTER=selected ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW: the call reports an error but the mode reads selected: recorded as done, no pending marker" \
  '[[ $rc == 0 ]] && grep -q "but sessions.operator_erase_install_mode shows it selected" <<<"$o" && [[ -f "$WTD/selected" && ! -e "$WTD/pending" ]]'
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
o="$(STUB_WT_REFUSE=1 STUB_WT_MODE_AFTER=unknown ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW: the call reports an error and the mode can't be read: outcome unknown, the pending marker stays" \
  '[[ $rc != 0 ]] && grep -q "the outcome is unknown, so" <<<"$o" && [[ -e "$WTD/pending" && ! -e "$WTD/selected" ]]'
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
o="$(STUB_WT_REFUSE=1 STUB_WT_MODE_AFTER=none ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW: the call reports an error and the mode reads none: refused, the pending marker cleared" \
  '[[ $rc != 0 ]] && grep -q "shows nothing selected" <<<"$o" && [[ ! -e "$WTD/pending" && ! -e "$WTD/selected" ]]'
# with provisional inputs (WT_FINAL=0) the one-way select refuses
reset; echo '{"fence": true, "transition": true, "wfence": true}' > "$W/state.json"
cp "$T/08-provisional.sh" "$SK/08-session-erase.sh"
o="$(ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
cp "$T/08-final.sh" "$SK/08-session-erase.sh"
expect "FAW: provisional inputs (WT_FINAL=0): the worker-transition select refuses: inputs are provisional; no select Job, no pending" \
  '[[ $rc != 0 ]] && grep -q "worker-transition inputs are provisional; awaiting pipeline review" <<<"$o" && [[ "$(wt_selects)" == 0 && ! -e "$WTD/pending" && ! -e "$WTD/selected" ]]'
# compatibleReceiptReaders is never written true silently. The proof is the deployed
# relay-control and relay-webapp image digests, never a local version string.
CTL_OK="registry.example/mirror/relay-control@sha256:64108eb700bf1bab429e14ad9326cca9000c273e54ad4ac6b26a6a9786f55dd2"
WEB_OK="ghcr.io/agentworkforce/relay-webapp@sha256:6cc056f48caf7f9f4819bc06e2daef09bf99df90e02e6de0f5f6e48d56ccdd77"
grep -q 'RECEIPT_READERS_CONTROL_DIGESTS="sha256:64108eb700bf1bab429e14ad9326cca9000c273e54ad4ac6b26a6a9786f55dd2 sha256:da548a1be9b4b9116fa9a6a7ef191a1fdf1f1f122f8db925b5b5986b8ca45a03 sha256:a0d6e0f9fe18e0a51de80522a56c71e13727ffe67428742f86edea5fd32478da"' "$T/08-final.sh" \
  && grep -q 'RECEIPT_READERS_WEBAPP_DIGESTS="sha256:6cc056f48caf7f9f4819bc06e2daef09bf99df90e02e6de0f5f6e48d56ccdd77 sha256:937afde4aad3a51c067f6d465cbcd26c14b3961dbe8f7596b5b2c06ba79e40b1 sha256:26a88b8645f481874bb93a6bed8d1f05d5713bfb1ee8e02a72d26711256f1996"' "$T/08-final.sh" \
  && ! grep -q 'RELEASE_VERSION' <(grep -n 'receipt_readers' "$T/08-final.sh") \
  && t_ok "the shipped receipt readers are relay-control 64108eb7/da548a1b and relay-webapp 6cc056f4/937afde4/26a88b86, not a version floor" \
  || t_bad "the shipped receipt readers are relay-control 64108eb7/da548a1b and relay-webapp 6cc056f4/937afde4/26a88b86, not a version floor"
reset
o="$(STUB_CONTROL_IMAGE="registry.example/mirror/relay-control@sha256:da548a1be9b4b9116fa9a6a7ef191a1fdf1f1f122f8db925b5b5986b8ca45a03" STUB_WEBAPP_IMAGE="ghcr.io/agentworkforce/relay-webapp@sha256:937afde4aad3a51c067f6d465cbcd26c14b3961dbe8f7596b5b2c06ba79e40b1" ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: relay-control 0.5.48 and relay-webapp 5ba740e8 are listed receipt readers too: no confirmation needed" \
  '[[ $rc == 0 ]] && grep -q "the cluster runs the receipt-reader images (" <<<"$o" && grep -q "compatibleReceiptReaders: true" <<<"$o"'
reset
o="$(ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: readers not proven (old Control image, no relay-webapp): its own confirmation is needed (ERASE_CONFIRM=yes is not it, no terminal): refused, nothing changed" \
  '[[ $rc != 0 ]] && grep -q "compatibleReceiptReaders needs a confirmation (" <<<"$o" && grep -q "not a listed receipt-reader digest" <<<"$o" && grep -q "no relay-webapp Deployment in this release" <<<"$o" && grep -q "ERASE_RECEIPT_READERS_CONFIRMED=yes" <<<"$o" && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null'
reset
o="$(STUB_CONTROL_IMAGE=$CTL_OK STUB_WEBAPP_IMAGE=$WEB_OK ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: both readers deployed at the listed digests (a mirror keeps the digest): no confirmation needed" \
  '[[ $rc == 0 ]] && grep -q "the cluster runs the receipt-reader images (" <<<"$o" && grep -q "compatibleReceiptReaders: true" <<<"$o"'
reset
cp "$SK/env.sh" "$T/env.sh.orig"
sed -i.bak 's/RELEASE_VERSION=2026.11.24/RELEASE_VERSION=2026.12.10/' "$SK/env.sh"
o="$(STUB_APP=2026.12.10 STUB_WEBAPP_IMAGE=$WEB_OK ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
cp "$T/env.sh.orig" "$SK/env.sh"; rm -f "$SK/env.sh.bak"
expect "FAW fence: a newer RELEASE_VERSION/app_version with an unlisted Control image still asks (a version string is not proof)" \
  '[[ $rc != 0 ]] && grep -q "compatibleReceiptReaders needs a confirmation (" <<<"$o" && grep -q "relay-control runs ghcr.io/example/img@sha256:0* (not a listed receipt-reader digest)" <<<"$o" && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null'
reset
o="$(STUB_CONTROL_IMAGE=$CTL_OK STUB_WEBAPP_IMAGE=ghcr.io/agentworkforce/relay-webapp:latest ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: a relay-webapp pinned by tag (no digest) is not proof: asks" \
  '[[ $rc != 0 ]] && grep -q "agent-relay-relay-webapp runs ghcr.io/agentworkforce/relay-webapp:latest (not a listed receipt-reader digest)" <<<"$o"'
reset
o="$(STUB_UNROLLED=webapp STUB_CONTROL_IMAGE=$CTL_OK STUB_WEBAPP_IMAGE=$WEB_OK ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: a relay-webapp rollout still in progress (an old pod serves) is not proof: asks" \
  '[[ $rc != 0 ]] && grep -q "agent-relay-relay-webapp has not finished its rollout" <<<"$o"'
reset
o="$(STUB_ZERO=webapp STUB_CONTROL_IMAGE=$CTL_OK STUB_WEBAPP_IMAGE=$WEB_OK ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: a relay-webapp scaled to zero (no reader runs) is not proof: asks" \
  '[[ $rc != 0 ]] && grep -q "agent-relay-relay-webapp runs no available pod (replicas 0, available 0)" <<<"$o"'
reset
o="$(STUB_CONTROL_NAME=acme-api STUB_CONTROL_IMAGE=$CTL_OK STUB_WEBAPP_IMAGE=$WEB_OK ERASE_RECEIPT_READERS_CONFIRMED='' ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: relay-control under a fullnameOverride is found by its app.kubernetes.io/name label" \
  '[[ $rc == 0 ]] && grep -q "acme-api=registry.example/mirror/relay-control@sha256:64108eb7" <<<"$o"'
reset
o="$(STUB_CONTROL_IMAGE=$CTL_OK STUB_WEBAPP_IMAGE=$WEB_OK ERASE_CONFIRM=yes faw08 --stage fence </dev/null)"; rc=$?
expect "FAW fence: readers proven AND ERASE_RECEIPT_READERS_CONFIRMED=yes: proceeds on the proof" '[[ $rc == 0 ]] && grep -q "the cluster runs the receipt-reader images" <<<"$o"'
reset; echo '{"fence": true, "wfence": true}' > "$W/state.json"
o="$(ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence over a fence without the worker-transition keys: not 'already on'; the upgrade applies them, then selects" \
  '[[ $rc == 0 ]] && ! grep -q "already on everywhere" <<<"$o" && [[ "$(grep -c " upgrade " "$W/helm.log")" == 1 ]] && jq -e ".transition == true" "$W/state.json" >/dev/null && grep -q "worker transition SELECTED" <<<"$o"'
expect "FAW: the Job and ConfigMap names carry the install hash and a per-run id; each run reads only its own Job's logs" \
  '[[ "$(wc -l < "$W/wt-jobs.log" | tr -d " ")" == 2 ]] && [[ "$(sort -u "$W/wt-jobs.log" | wc -l | tr -d " ")" == 2 ]] && ! grep -vqE "^kit-erase-wt-(read|select)-${WTD##*-}-[0-9a-f]{6}$" "$W/wt-jobs.log" && [[ "$(grep -oE "logs job/kit-erase-wt-[a-z0-9-]+" "$W/k.log" | cut -d/ -f2 | sort)" == "$(sort "$W/wt-jobs.log")" ]] && [[ "$(grep -oE "create cm kit-erase-wt-[a-z0-9-]+" "$W/k.log" | cut -d" " -f3 | sort)" == "$(sort "$W/wt-jobs.log")" ]] && ! grep -qE "delete (job|cm) kit-erase-wt-(read|select) " "$W/k.log"'
reset
o="$(STUB_ENC=nocode STUB_LIFECYCLE=nocode ERASE_CONFIRM=yes faw08 --stage fence)"; rc=$?
expect "FAW fence: a bucket read that fails with no error code is UNKNOWN (warned), and the remaining checks still run" \
  '[[ $rc == 0 ]] && grep -q "UNKNOWN can.t read default encryption of bucket sessions-bucket with this login (error" <<<"$o" && grep -q "UNKNOWN can.t read the lifecycle rules of bucket sessions-bucket with this login (error" <<<"$o" && grep -q "worker transition SELECTED" <<<"$o"'

reset; echo '{"fence": true}' > "$W/state.json"; run08 --stage fence </dev/null >/dev/null
o="$(STUB_FGAC=false ERASE_AWS_ROLE_ARN=$ER run08 --check)"; rc=$?
expect "role check: next is bytes, every role requirement met, no static-key instructions" '[[ $rc == 0 ]] && grep -q -- "--stage bytes" <<<"$o" && grep -q "PASS  eraser role $ER" <<<"$o" && ! grep -q "S3 eraser Secret" <<<"$o" && ! grep -q "IAM/SigV4-only OpenSearch: no basic-auth" <<<"$o" && ! grep -q "TODO" <<<"$o"'
o="$(STUB_TRUST=no STUB_FGAC=false ERASE_AWS_ROLE_ARN=$ER run08 --check)"; rc=$?
expect "role check: an unmet role requirement prints the role instructions" 'grep -q "TODO  the eraser role.s trust policy" <<<"$o" && grep -q "Role mode: the AWS admin creates the eraser role" <<<"$o"'
o="$(STUB_INGEST_CREDS=secret STUB_FGAC=false ERASE_AWS_ROLE_ARN=$ER ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: refused unless the ingest uses EKS Pod Identity" '[[ $rc != 0 ]] && grep -q "credentials.mode is secret" <<<"$o" && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null'
o="$(STUB_TRUST=no STUB_FGAC=false ERASE_AWS_ROLE_ARN=$ER ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: a trust policy without the ingest role is refused" '[[ $rc != 0 ]] && grep -q "trust policy does not let arn:aws:iam::123456789012:role/agent-relay-ingest assume it" <<<"$o"'
o="$(STUB_TRUST=conditional STUB_FGAC=false ERASE_AWS_ROLE_ARN=$ER run08 --check)"; rc=$?
o2="$(STUB_TRUST=conditional_other STUB_FGAC=false ERASE_AWS_ROLE_ARN=$ER run08 --check)"
expect "role check: a root principal narrowed by aws:PrincipalArn is accepted, deferred to the assume probe" '[[ $rc == 0 ]] && grep -q "under a Condition this check does not evaluate" <<<"$o" && ! grep -q "trust policy does not let" <<<"$o"'
expect "role check: a conditional trust whose principal is another account is refused" 'grep -q "trust policy does not let" <<<"$o2"'
o="$(STUB_INGEST_ROLE=$ER STUB_FGAC=false ERASE_AWS_ROLE_ARN=$ER ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: the ingest role as the eraser is refused" '[[ $rc != 0 ]] && grep -q "Pod Identity role IS the eraser role" <<<"$o"'
o="$(ERASE_AWS_ROLE_ARN=$ER ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: FGAC on without a recorded eraser mapping is refused, naming 02" '[[ $rc != 0 ]] && grep -q "not known to be mapped in OpenSearch FGAC" <<<"$o" && grep -q "ERASER_ROLE_ARN=$ER bash 02-opensearch-roles.sh" <<<"$o"'
printf 'search-domain %s\n' "$ER" > "$T/state/opensearch-eraser-mapping"
o="$(ERASE_AWS_ROLE_ARN=$ER ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: applies with the recorded FGAC mapping, no static Secret created" '[[ $rc == 0 ]] && grep -q "mapped to the eraser role (verified by 02-opensearch-roles.sh)" <<<"$o" && grep -q "ingest carries the eraser role $ER" <<<"$o" && grep -q "ingest signs S3 with the eraser role" <<<"$o" && grep -q "signs OpenSearch with the eraser role" <<<"$o" && grep -q "assumed the eraser role at startup" <<<"$o" && [[ ! -d "$W/secrets/session-erase-s3" ]]'
OV="$(ls -t "$SK"/evidence/*-08-session-erase-*/erase-bytes-values.json | head -1)"
expect "role bytes: overlay = enabled, role, S3 mode role, OpenSearch sigv4, static Secret names cleared" '[[ "$(jq -c "[paths(scalars)] | map(join(\".\"))" "$OV")" == "[\"sessions-pipeline.operatorSessionErase.bytes.enabled\",\"sessions-pipeline.operatorSessionErase.bytes.aws.roleArn\",\"sessions-pipeline.operatorSessionErase.bytes.s3Credentials.mode\",\"sessions-pipeline.operatorSessionErase.bytes.s3Credentials.existingSecret\",\"sessions-pipeline.operatorSessionErase.bytes.opensearch.auth\",\"sessions-pipeline.operatorSessionErase.bytes.opensearch.existingSecret\"]" ]] && jq -e ".[\"sessions-pipeline\"].operatorSessionErase.bytes | .aws.roleArn == \"$ER\" and .s3Credentials.existingSecret == \"\" and .opensearch.auth == \"sigv4\"" "$OV" >/dev/null'
expect "role bytes: VALUES keeps the role keys and no static key names" 'grep -qE "roleArn: \"?$ER\"?$" "$T/values.yaml" && grep -q "mode: role" "$T/values.yaml" && grep -q "auth: sigv4" "$T/values.yaml" && ! grep -q accessKeyIdKey "$T/values.yaml"'
o="$(STUB_ROLE_PROBE=failed run08 --check)"; rc=$?
expect "role check: a failed assume in the ingest log is a FAIL with its code" '[[ $rc == 1 ]] && grep -q "could not assume the eraser role (session_erase_aws_sts_http_403)" <<<"$o"'
o="$(run08 --check)"; rc=$?
expect "role check: role on, probe assumed, next is api, no S3 Secret listed" '[[ $rc == 0 ]] && grep -q "ingest carries SESSION_ERASE_AWS_ROLE_ARN" <<<"$o" && grep -q -- "--stage api" <<<"$o" && ! grep -q "S3 Secret session-erase-s3" <<<"$o"'
# switching an install already on with the static key is not done in place
reset; echo '{"fence": true, "bytes": true, "s3Secret": "session-erase-s3", "osSecret": "os-eraser"}' > "$W/state.json"
o="$(ERASE_AWS_ROLE_ARN=$ER ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: static bytes already on -> refused, names bytes-off then bytes" '[[ $rc != 0 ]] && grep -q "bytes-off, then --stage bytes" <<<"$o" && ! grep -q " upgrade " "$W/helm.log"'
# the API stage and an already-on bytes rerun need the serving ingest to have assumed the role
reset; echo "{\"fence\": true, \"bytes\": true, \"roleArn\": \"$ER\", \"s3Mode\": \"role\", \"osAuth\": \"sigv4\"}" > "$W/state.json"
o="$(STUB_ROLE_PROBE=failed ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: already on but the assume failed -> refused, not 'already on'" '[[ $rc != 0 ]] && ! grep -q "byte deletion is already on" <<<"$o" && grep -q "could not assume the eraser role (session_erase_aws_sts_http_403)" <<<"$o" && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null'
o="$(STUB_ROLE_PROBE=assumed-filtered run08 --check)"; rc=$?
expect "role: the released image's filtered probe line (message session erase, outcome assumed) counts as assumed (no role FAIL; this state's only FAIL is the VALUES keys, so rc 1)" '[[ $rc == 1 ]] && grep -q "assumed the eraser role at startup" <<<"$o" && ! grep -qE "FAIL .*(assume|eraser role)" <<<"$o" && [[ "$(grep -c "^ *FAIL " <<<"$o")" == 1 ]] && grep -q "FAIL  VALUES lacks erase keys" <<<"$o"'
o="$(STUB_ROLE_PROBE=failed-filtered run08 --check)"; rc=$?
expect "role: a filtered failed probe line refuses (fail closed)" '[[ $rc != 0 ]] && grep -q "could not assume the eraser role" <<<"$o" && ! grep -q "assumed the eraser role at startup" <<<"$o"'
o="$(STUB_ROLE_PROBE=none ERASE_CONFIRM=yes run08 --stage api </dev/null)"; rc=$?
expect "role api: no assume evidence in the ingest logs -> refused" '[[ $rc != 0 ]] && grep -q "no session_erase_aws_role line in the ingest logs" <<<"$o" && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null'
o="$(STUB_ROLE_PROBE=failed ERASE_CONFIRM=yes run08 --stage api </dev/null)"; rc=$?
expect "role api: a failed assume -> refused" '[[ $rc != 0 ]] && grep -q "could not assume the eraser role" <<<"$o" && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null'
reset; echo "{\"fence\": true, \"bytes\": true, \"api\": true, \"handoff\": true, \"apiSecret\": \"session-erase-api\", \"url\": \"http://agent-relay-ingest-edge.agent-relay.svc.cluster.local\", \"roleArn\": \"$ER\", \"s3Mode\": \"role\", \"osAuth\": \"sigv4\"}" > "$W/state.json"
o="$(STUB_ROLE_PROBE=failed ERASE_CONFIRM=yes run08 --stage api </dev/null)"; rc=$?
expect "role api: already on but the assume failed -> refused, not 'already on'" '[[ $rc != 0 ]] && ! grep -q "already on (every rollout finished)" <<<"$o" && grep -q "could not assume the eraser role" <<<"$o"'
o="$(STUB_ROLE_PROBE2=failed ERASE_CONFIRM=yes run08 --stage api </dev/null)"; rc=$?
expect "role api: one ingest replica failed its assume -> refused (every serving pod is read)" '[[ $rc != 0 ]] && grep -q "could not assume the eraser role" <<<"$o" && grep -q "logs pod/agent-relay-ingest-edge-7d9f-fghij" "$W/k.log"'
o="$(STUB_LIVE_ROLE=arn:aws:iam::123456789012:role/old-eraser ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
# (the stub keeps serving the old role after the upgrade, so the run's own verification then fails)
expect "role bytes: the ingest runs another role than the release names -> not 'already on', reapplied" '! grep -q "byte deletion is already on" <<<"$o" && grep -q " upgrade " "$W/helm.log" && grep -q "ingest does not carry SESSION_ERASE_AWS_ROLE_ARN=$ER" <<<"$o"'
: > "$W/helm.log"
o="$(STUB_LIVE_ROLE=arn:aws:iam::123456789012:role/old-eraser ERASE_CONFIRM=yes run08 --stage api </dev/null)"; rc=$?
expect "role api: the ingest runs another role than the release names -> refused before any upgrade, names --stage bytes" '[[ $rc != 0 ]] && grep -q "runs other eraser settings than the release names" <<<"$o" && grep -q -- "--stage bytes" <<<"$o" && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null'
o="$(STUB_LIVE_ROLE=arn:aws:iam::123456789012:role/old-eraser STUB_ROLE_PROBE=failed ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "role bytes: a stale role whose probe failed is still replaced (the old probe is not a gate)" '! grep -q "could not assume the eraser role (" <<<"$(grep -v "^    FAIL  ingest" <<<"$o" | sed -n "/preflight/,/helm upgrade/p")" && grep -q " upgrade " "$W/helm.log"'
o="$(STUB_PODS_FAIL=1 ERASE_CONFIRM=yes run08 --stage api </dev/null)"; rc=$?
expect "role api: the ingest pod list is unreadable -> no probe evidence, refused" '[[ $rc != 0 ]] && grep -q "no session_erase_aws_role line" <<<"$o"'
# mixed modes the chart allows stay as the release has them
reset; echo "{\"fence\": true, \"bytes\": true, \"roleArn\": \"$ER\", \"s3Mode\": \"role\", \"osAuth\": \"basic\", \"osSecret\": \"os-eraser\"}" > "$W/state.json"
o="$(run08 --check)"; rc=$?
expect "mixed S3 role + OpenSearch basic: --check names the split, lists the OpenSearch Secret, no S3 Secret" 'grep -q "S3; OpenSearch keeps its basic-auth user" <<<"$o" && grep -q "OpenSearch.*os-eraser" <<<"$o" && ! grep -q "S3 Secret session-erase-s3" <<<"$o"'
o="$(ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "mixed S3 role + OpenSearch basic: an already-on rerun keeps basic auth in VALUES (no sigv4)" '[[ $rc == 0 ]] && grep -q "byte deletion is already on" <<<"$o" && ! grep -q "auth: sigv4" "$T/values.yaml" && grep -q "os-eraser" "$T/values.yaml" && grep -q "mode: role" "$T/values.yaml"'
o="$(run08 --print-iam-policy)"; rc=$?
expect "mixed S3 role + OpenSearch basic: the role policy has the S3 statements only" '[[ $rc == 0 ]] && jq -e "(.eraserRolePermissions.Statement | map(.Action)) == [\"s3:ListBucketVersions\",\"s3:DeleteObjectVersion\",[\"s3:PutObject\",\"s3:GetObject\"],[\"s3:GetBucketVersioning\",\"s3:GetLifecycleConfiguration\",\"s3:GetEncryptionConfiguration\"]] and (has(\"opensearchFgacRole\") | not)" <<<"$o" >/dev/null'
reset; echo "{\"fence\": true, \"bytes\": true, \"roleArn\": \"$ER\", \"s3Mode\": \"secret\", \"s3Secret\": \"session-erase-s3\", \"osAuth\": \"sigv4\"}" > "$W/state.json"
mkdir -p "$W/secrets/session-erase-s3"; printf '%s' "$S3ID" > "$W/secrets/session-erase-s3/SESSION_ERASE_S3_ACCESS_KEY_ID"; printf '%s' "$S3SK" > "$W/secrets/session-erase-s3/SESSION_ERASE_S3_SECRET_ACCESS_KEY"
o="$(ERASE_CONFIRM=yes run08 --stage bytes </dev/null)"; rc=$?
expect "mixed S3 static + OpenSearch sigv4: an already-on rerun keeps the static key in VALUES, no S3 role mode" '[[ $rc == 0 ]] && grep -q "byte deletion is already on" <<<"$o" && grep -q "auth: sigv4" "$T/values.yaml" && grep -q accessKeyIdKey "$T/values.yaml" && ! grep -q "mode: role" "$T/values.yaml"'
o="$(run08 --print-iam-policy)"; rc=$?
expect "mixed S3 static + OpenSearch sigv4: the role policy has the es statement only" '[[ $rc == 0 ]] && jq -e "(.eraserRolePermissions.Statement | map(.Action)) == [\"es:ESHttpPost\"]" <<<"$o" >/dev/null'
o="$(STUB_SITE=1 STUB_SITE_OS=1 run08 --print-iam-policy)"; rc=$?
expect "print-iam-policy: with site.opensearchUrl the signing region is site.region" '[[ $rc == 0 ]] && jq -e ".eraserRolePermissions.Statement[0].Resource | startswith(\"arn:aws:es:eu-west-1:\")" <<<"$o" >/dev/null'
o="$(STUB_SITE=1 STUB_SITE_OS=1 STUB_OS_REGION=us-west-2 STUB_OS_URL=https://search.placeholder.company run08 --print-iam-policy)"; rc=$?
expect "print-iam-policy: the profile placeholder region beside the placeholder URL yields to site.region" '[[ $rc == 0 ]] && jq -e ".eraserRolePermissions.Statement[0].Resource | startswith(\"arn:aws:es:eu-west-1:\")" <<<"$o" >/dev/null'
o="$(STUB_SITE=1 STUB_SITE_OS=1 STUB_OS_REGION=us-west-2 run08 --print-iam-policy)"; rc=$?
expect "print-iam-policy: the profile placeholder region with no URL yields to site.region" '[[ $rc == 0 ]] && jq -e ".eraserRolePermissions.Statement[0].Resource | startswith(\"arn:aws:es:eu-west-1:\")" <<<"$o" >/dev/null'
o="$(STUB_SITE=1 STUB_SITE_OS=1 STUB_OS_REGION=ap-south-1 STUB_OS_URL=https://search.placeholder.company run08 --print-iam-policy)"; rc=$?
expect "print-iam-policy: an explicit non-placeholder component region stays" '[[ $rc == 0 ]] && jq -e ".eraserRolePermissions.Statement[0].Resource | startswith(\"arn:aws:es:ap-south-1:\")" <<<"$o" >/dev/null'
o="$(STUB_SITE=1 STUB_SITE_OS=1 STUB_OS_REGION=us-west-2 STUB_OS_URL=https://search.real.test run08 --print-iam-policy)"; rc=$?
expect "print-iam-policy: the placeholder region beside a real component URL stays" '[[ $rc == 0 ]] && jq -e ".eraserRolePermissions.Statement[0].Resource | startswith(\"arn:aws:es:us-west-2:\")" <<<"$o" >/dev/null'
# the placeholders 08 matches are the ones the shipped profile carries
prof="$(python3 -c 'import sys,yaml; o=yaml.safe_load(open(sys.argv[1]))["sessions-pipeline"]["searchIndexer"]["search"]["opensearch"]; print(o["url"], o["region"])' "$REPO/charts/agent-relay/values-eks-rds-native.yaml")"
mine="$(bash -c 'eval "$(grep "^OS_PROFILE_URL=" "$1")"; echo "$OS_PROFILE_URL $OS_PROFILE_REGION"' _ "$KIT/08-session-erase.sh")"
expect "08's OpenSearch placeholders match values-eks-rds-native.yaml" '[[ -n "$prof" && "$prof" == "$mine" ]]'
rm -f "$T/state/opensearch-eraser-mapping"

[[ -n "${KEEP_T:-}" ]] && { trap - EXIT; echo "kept $T"; }
echo; echo "session-erase tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
