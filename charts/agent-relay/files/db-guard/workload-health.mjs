// Workload and search-health predicates for the install status table
// (status.mjs). Pure functions over Kubernetes objects, so
// ci/agent-relay/db-guard/workload-health.test.mjs can test them without a
// cluster. Never returns a URL or a Secret value.

// A container waiting for one of these reasons does not recover by itself.
const BAD_WAITING = new Set([
  "CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "InvalidImageName",
  "CreateContainerConfigError", "CreateContainerError", "RunContainerError",
]);
// A container that restarted this often and crashed this recently is
// crash-looping even when a probe snapshot catches it Running and Ready.
export const FLAP_RESTARTS = 3;
export const FLAP_WINDOW_MS = 120_000;

// Container messages are free text (a log tail): mask anything credential-like
// before it reaches the table. Best effort, the same shapes the support
// tools redact: URLs (userinfo included), key=value / key: value / "key":"value"
// for credential-named keys, Authorization schemes, AWS access key ids and long
// opaque tokens (Kubernetes/DNS names, paths and words are kept).
const CRED_KEY = String.raw`[A-Za-z0-9_.-]*(?:pass(?:word|wd)?|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|master[_-]?keys?|encryption[_-]?key|credential|authorization|cookie|session[_-]?key)[A-Za-z0-9_.-]*`;
const CRED_KV = new RegExp(String.raw`(["']?${CRED_KEY}["']?\s*[:=]\s*)("(?:[^"\\]|\\.)*"|'[^']*'|[^\s,;}\]]+)`, "giu");
const OPAQUE_KEEP = (t) => /^[a-z0-9]+(?:[-._][a-z0-9]+){2,}$/u.test(t) || /^[A-Za-z_-]+$/u.test(t) || (t.includes("/") && !/[0-9]/u.test(t));
export const scrub = (s) => String(s ?? "")
  .replace(/[a-z][a-z0-9+.-]*:\/\/[^\s"']+/giu, "<url>")
  .replace(/\b(Bearer|Basic|SSWS)\s+[A-Za-z0-9._~+/=-]{8,}/gu, "$1 <redacted>")
  // "credentials: <cause>" is the search preflight's check name, not a value.
  .replace(CRED_KV, (m, k, v) => (/^credentials\s*:\s*$/u.test(k) ? m : `${k}${/^["']/u.test(v) ? v[0] : ""}<redacted>${/^["']/u.test(v) ? v[0] : ""}`))
  .replace(/\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/gu, "<redacted>")
  .replace(/(?<![A-Za-z0-9_:/.-])[A-Za-z0-9_+/=-]{32,}(?![A-Za-z0-9_])/gu, (t) => (OPAQUE_KEEP(t) ? t : "<redacted>"))
  .trim();
// The line that names the error (a stack trace may follow it), else the last line.
const lastLine = (s) => {
  const lines = scrub(s).split("\n").map((l) => l.trim()).filter(Boolean);
  return lines.findLast((l) => /\b(error|fatal|failed|denied|refused|invalid)\b/iu.test(l) && !/^at\s/u.test(l)) ?? lines.pop() ?? "";
};

/** Pods a Deployment selects (spec.selector.matchLabels; matchExpressions are not used by these charts). */
export function podsOf(deployment, pods) {
  const want = deployment?.spec?.selector?.matchLabels ?? {};
  const keys = Object.keys(want);
  if (!keys.length) return [];
  return pods.filter((p) => keys.every((k) => p.metadata?.labels?.[k] === want[k]))
    // Finished (Succeeded/Failed) pods are history, not the workload.
    .filter((p) => !["Succeeded", "Failed"].includes(p.status?.phase));
}

/**
 * The first reason a pod's containers are unhealthy, or "" when none is:
 * waiting in a non-recovering state, or restarted FLAP_RESTARTS+ times with the
 * last crash inside FLAP_WINDOW_MS. The cause is the last line the container
 * left (terminationMessagePolicy FallbackToLogsOnError puts its log tail there).
 */
export function podTrouble(pod, now = Date.now()) {
  const statuses = [...(pod.status?.initContainerStatuses ?? []), ...(pod.status?.containerStatuses ?? [])];
  for (const c of statuses) {
    const waiting = c.state?.waiting?.reason;
    const last = c.lastState?.terminated;
    const cause = lastLine(last?.message) || (last?.reason && last.reason !== "Error" ? last.reason : "")
      || (last ? `exit code ${last.exitCode}` : lastLine(c.state?.waiting?.message));
    const where = `pod ${pod.metadata?.name} container ${c.name}`;
    if (waiting && BAD_WAITING.has(waiting))
      return `${where} ${waiting} (${c.restartCount ?? 0} restart(s))${cause ? `: ${cause.slice(0, 300)}` : ""}`;
    const finished = Date.parse(last?.finishedAt ?? "");
    if ((c.restartCount ?? 0) >= FLAP_RESTARTS && last && last.exitCode !== 0 && Number.isFinite(finished) && now - finished < FLAP_WINDOW_MS)
      return `${where} crash-looping (${c.restartCount} restarts, last ${Math.round((now - finished) / 1000)} s ago)${cause ? `: ${cause.slice(0, 300)}` : ""}`;
  }
  return "";
}

/**
 * One Deployment's row: { status: "ok" | "FAIL" | "skip", detail }. Fully
 * rolled out on the current revision with every replica ready and available,
 * and no pod of it crash-looping or stuck (podTrouble). `pods` null means the
 * Pod list could not be read (podsError): a rolled-out Deployment is then skip,
 * never ok, because the crash-loop check did not run.
 */
export function deploymentHealth(d, pods = [], now = Date.now(), podsError = "") {
  const want = d.spec?.replicas ?? 1;
  const st = d.status ?? {};
  const ready = st.readyReplicas ?? 0;
  const updated = st.updatedReplicas ?? 0;
  // Old pods stay ready during a stuck rollout: count only the current revision.
  const current = (st.observedGeneration ?? 0) >= (d.metadata?.generation ?? 1);
  // Old-revision pods still count as ready/available: require that none remain.
  const rolled = current && updated >= want && (st.replicas ?? updated) === updated && ready >= want && (st.availableReplicas ?? 0) >= want;
  const trouble = pods === null ? "" : podsOf(d, pods).map((p) => podTrouble(p, now)).find(Boolean) ?? "";
  if (rolled && pods === null)
    return { status: "skip", detail: `${ready}/${want} ready, but the Pod list failed (${podsError || "unreadable"}): crash-loop check did not run` };
  if (rolled && !trouble) return { status: "ok", detail: `${ready}/${want} ready` };
  const counts = `${ready}/${want} ready, ${updated}/${want} on the current revision${current ? "" : " (rollout not observed yet)"}`;
  return { status: "FAIL", detail: trouble ? `${counts}; ${trouble}` : counts };
}

/**
 * Rows for the search workloads the values turn on (cfg.searchWorkloads:
 * [{ role: "indexer" | "reader", deployment }]). `deps` is null when the
 * status test cannot read the Kubernetes API (no rbac.create): skip rows that
 * say how to check by hand.
 */
export function searchWorkloadRows({ workloads = [], deps, pods = [], podsError = "", namespace, howTo, now = Date.now() }) {
  const rows = [];
  for (const w of workloads) {
    const label = w.role === "indexer" ? "search indexer" : "read API (search reader)";
    if (deps === null) {
      rows.push({ check: w.role, status: "skip", detail: `${label} not checked: ${howTo}: kubectl -n ${namespace} get deploy/${w.deployment} && kubectl -n ${namespace} get pods` });
      continue;
    }
    const d = deps.find((x) => x.metadata?.name === w.deployment);
    if (!d) { rows.push({ check: w.role, status: "FAIL", detail: `${label}: Deployment ${w.deployment} not found in namespace ${namespace} although the values enable it` }); continue; }
    const h = deploymentHealth(d, pods, now, podsError);
    rows.push({ check: w.role, status: h.status,
      detail: h.status !== "FAIL" ? `${label} deployment/${w.deployment} ${h.detail}`
        : `${label} deployment/${w.deployment} ${h.detail} | log: kubectl -n ${namespace} logs deploy/${w.deployment} --previous`
          + (w.role === "indexer" ? "; cause lookup: scripts/support/diagnose-install.py --only search" : "") });
  }
  return rows;
}

/**
 * Rows for the sessions-pipeline search preflight helm test Pods
 * (app.kubernetes.io/name=search-preflight, no job-name: the hook Jobs' Pods
 * are not tests). They run before this Pod (hook weight). A failed one is a
 * FAIL with the cause it left in its termination message. Only `roles` (the
 * preflight test Pods this release renders) count: Helm keeps test Pods, so one
 * from before a role or the preflight was turned off is ignored.
 */
export function preflightRows(pods = [], namespace, roles = []) {
  const tests = pods.filter((p) => p.metadata?.labels?.["app.kubernetes.io/name"] === "search-preflight" && !p.metadata?.labels?.["job-name"]
    && roles.includes(p.metadata?.labels?.["app.kubernetes.io/component"]));
  const rows = [];
  for (const p of tests.sort((a, b) => a.metadata.name.localeCompare(b.metadata.name))) {
    const role = p.metadata.labels?.["app.kubernetes.io/component"] ?? p.metadata.name;
    const term = (p.status?.containerStatuses ?? []).map((c) => c.state?.terminated).find(Boolean);
    const msg = scrub(term?.message).split("\n").filter(Boolean);
    const when = term?.finishedAt ? ` (finished ${term.finishedAt})` : "";
    const log = `kubectl -n ${namespace} logs ${p.metadata.name}`;
    if (p.status?.phase === "Succeeded")
      rows.push({ check: `preflight ${role}`, status: "ok", detail: msg.length ? `passed with warnOnly findings${when}: ${msg[0].slice(0, 300)} | ${log}` : `passed${when}` });
    else if (p.status?.phase === "Failed")
      rows.push({ check: `preflight ${role}`, status: "FAIL", detail: `${msg.length ? msg.slice(0, 3).join("; ").slice(0, 600) : `exit code ${term?.exitCode ?? "?"}`}${when} | fix lines: ${log}` });
    else rows.push({ check: `preflight ${role}`, status: "FAIL", detail: `not finished (${p.status?.phase ?? "unknown"}); rerun helm test | ${log}` });
  }
  return rows;
}
