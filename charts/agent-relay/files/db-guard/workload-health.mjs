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

const scrub = (s) => String(s ?? "").replace(/[a-z][a-z0-9+.-]*:\/\/[^\s"']+/giu, "<url>").trim();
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
 * One Deployment's row: { status: "ok" | "FAIL", detail }. Fully rolled out on
 * the current revision with every replica ready and available, and no pod of it
 * crash-looping or stuck (podTrouble).
 */
export function deploymentHealth(d, pods = [], now = Date.now()) {
  const want = d.spec?.replicas ?? 1;
  const st = d.status ?? {};
  const ready = st.readyReplicas ?? 0;
  const updated = st.updatedReplicas ?? 0;
  // Old pods stay ready during a stuck rollout: count only the current revision.
  const current = (st.observedGeneration ?? 0) >= (d.metadata?.generation ?? 1);
  // Old-revision pods still count as ready/available: require that none remain.
  const rolled = current && updated >= want && (st.replicas ?? updated) === updated && ready >= want && (st.availableReplicas ?? 0) >= want;
  const trouble = podsOf(d, pods).map((p) => podTrouble(p, now)).find(Boolean) ?? "";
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
export function searchWorkloadRows({ workloads = [], deps, pods = [], namespace, howTo, now = Date.now() }) {
  const rows = [];
  for (const w of workloads) {
    const label = w.role === "indexer" ? "search indexer" : "read API (search reader)";
    if (deps === null) {
      rows.push({ check: w.role, status: "skip", detail: `${label} not checked: ${howTo}: kubectl -n ${namespace} get deploy/${w.deployment} && kubectl -n ${namespace} get pods` });
      continue;
    }
    const d = deps.find((x) => x.metadata?.name === w.deployment);
    if (!d) { rows.push({ check: w.role, status: "FAIL", detail: `${label}: Deployment ${w.deployment} not found in namespace ${namespace} although the values enable it` }); continue; }
    const h = deploymentHealth(d, pods, now);
    rows.push({ check: w.role, status: h.status,
      detail: h.status === "ok" ? `${label} deployment/${w.deployment} ${h.detail}`
        : `${label} deployment/${w.deployment} ${h.detail} | log: kubectl -n ${namespace} logs deploy/${w.deployment} --previous`
          + (w.role === "indexer" ? "; cause lookup: scripts/support/diagnose-install.py --only search" : "") });
  }
  return rows;
}

/**
 * Rows for the sessions-pipeline search preflight helm test Pods
 * (app.kubernetes.io/name=search-preflight, no job-name: the hook Jobs' Pods
 * are not tests). They run before this Pod (hook weight). A failed one is a
 * FAIL with the cause it left in its termination message.
 */
export function preflightRows(pods = [], namespace) {
  const tests = pods.filter((p) => p.metadata?.labels?.["app.kubernetes.io/name"] === "search-preflight" && !p.metadata?.labels?.["job-name"]);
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
