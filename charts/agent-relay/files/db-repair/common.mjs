// Shared by the databaseGuard.repair hooks (repair.mjs, activate.mjs).
// Never prints a URL, a password or a Secret value.
import { readFileSync, writeFileSync } from "node:fs";
import https from "node:https";
import { RepairError, refuse } from "./shape.mjs";

export { RepairError, refuse };

export const config = JSON.parse(readFileSync(process.env.DB_REPAIR_CONFIG, "utf8"));

/** Runs a hook; a refusal is one line (also the Pod's termination message). */
export async function run(main, prefix) {
  try {
    await main();
    process.exit(0);
  } catch (err) {
    const msg = err instanceof RepairError ? err.message : `unexpected error: ${scrub(String(err?.message ?? err))}`;
    const line = `${prefix}: ${msg}`;
    console.error(line);
    try {
      writeFileSync("/dev/termination-log", line.slice(0, 4000));
    } catch {}
    process.exit(1);
  }
}
/** Removes anything that looks like a connection URL. */
export function scrub(text) {
  return text.replace(/postgres(ql)?:\/\/\S+/giu, "<url>");
}
export const log = (m) => console.log(m);

// --- Kubernetes API (the hook's own ServiceAccount) ------------------------------
const SA = "/var/run/secrets/kubernetes.io/serviceaccount";
export function kube(method, path, body, contentType = "application/json") {
  const payload = body === undefined ? undefined : JSON.stringify(body);
  return new Promise((resolve, reject) => {
    const req = https.request({
      host: process.env.KUBERNETES_SERVICE_HOST, port: process.env.KUBERNETES_SERVICE_PORT || 443, path, method,
      ca: readFileSync(`${SA}/ca.crt`),
      headers: {
        authorization: `Bearer ${readFileSync(`${SA}/token`, "utf8").trim()}`,
        accept: "application/json",
        ...(payload === undefined ? {} : { "content-type": contentType, "content-length": Buffer.byteLength(payload) }),
      },
      timeout: 15000,
    }, (res) => {
      let data = "";
      res.on("error", reject);
      res.on("data", (d) => (data += d));
      res.on("end", () => {
        let parsed = null;
        try { parsed = data ? JSON.parse(data) : null; } catch {}
        if (res.statusCode >= 200 && res.statusCode < 300) resolve(parsed);
        else reject(Object.assign(new Error(`Kubernetes API ${method} ${path.split("?")[0]}: HTTP ${res.statusCode}${parsed?.message ? ` (${scrub(parsed.message).slice(0, 200)})` : ""}`), { status: res.statusCode }));
      });
    });
    req.on("timeout", () => req.destroy(new Error("Kubernetes API timeout")));
    req.on("error", reject);
    if (payload !== undefined) req.write(payload);
    req.end();
  });
}
export const nsPath = () => `/api/v1/namespaces/${encodeURIComponent(config.namespace)}`;
export const appsPath = () => `/apis/apps/v1/namespaces/${encodeURIComponent(config.namespace)}`;

/** Names of the Secrets a pod template reads (env, envFrom, volumes). */
export function secretsOf(podSpec) {
  const out = new Set();
  for (const c of [...(podSpec?.containers ?? []), ...(podSpec?.initContainers ?? [])]) {
    for (const e of c.env ?? []) if (e.valueFrom?.secretKeyRef?.name) out.add(e.valueFrom.secretKeyRef.name);
    for (const e of c.envFrom ?? []) if (e.secretRef?.name) out.add(e.secretRef.name);
  }
  for (const v of podSpec?.volumes ?? []) {
    if (v.secret?.secretName) out.add(v.secret.secretName);
    for (const s of v.projected?.sources ?? []) if (s.secret?.name) out.add(s.secret.name);
  }
  return out;
}

/**
 * Rollout-restarts the release's Deployments that read any of `secrets`
 * (all of them, or with onlyUnready only those not fully available). The Role
 * may patch only `allow` (the Deployment names the chart rendered into it);
 * any other reader is reported with the command to restart it by hand.
 * Returns {restarted, manual}.
 */
export async function restartReaders(secrets, { onlyUnready = false, reason, allow = [] }) {
  const wanted = new Set(secrets);
  const allowed = new Set(allow);
  const restarted = [];
  const manual = [];
  if (wanted.size === 0) return { restarted, manual };
  const sel = encodeURIComponent(`app.kubernetes.io/instance=${config.release}`);
  const list = await kube("GET", `${appsPath()}/deployments?labelSelector=${sel}`);
  for (const d of list.items ?? []) {
    const reads = [...secretsOf(d.spec?.template?.spec)].filter((s) => wanted.has(s));
    if (reads.length === 0) continue;
    if (onlyUnready) {
      const want = d.spec?.replicas ?? 1;
      const st = d.status ?? {};
      const seen = (st.observedGeneration ?? 0) >= (d.metadata.generation ?? 1);
      if (seen && (st.availableReplicas ?? 0) >= want && (st.updatedReplicas ?? 0) >= want && !st.unavailableReplicas) continue;
    }
    if (!allowed.has(d.metadata.name)) {
      manual.push(`kubectl -n ${config.namespace} rollout restart deployment/${d.metadata.name}`);
      continue;
    }
    await kube("PATCH", `${appsPath()}/deployments/${encodeURIComponent(d.metadata.name)}`, {
      spec: { template: { metadata: { annotations: {
        "kubectl.kubernetes.io/restartedAt": new Date().toISOString(),
        "agentworkforce.dev/db-repair-restart": reason,
      } } } },
    }, "application/merge-patch+json");
    restarted.push(d.metadata.name);
  }
  return { restarted, manual };
}

const isComplete = (j) => (j.status?.conditions ?? []).some((c) => c.type === "Complete" && c.status === "True") || (j.status?.succeeded ?? 0) > 0;

/**
 * Deletes the release's failed or unfinished Jobs that read any of `secrets` (a migrate Job
 * that failed on the master login keeps its name, so Helm would never rerun
 * it): Helm creates each again in this upgrade, with the repaired Secret.
 * Only names in `allow` (rendered into the Role); returns the deleted names.
 */
export async function deleteFailedJobs(secrets, { allow = [], api = kube, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), waitSeconds = config.jobDeleteWaitSeconds ?? 120 } = {}) {
  const wanted = new Set(secrets);
  const allowed = new Set(allow);
  const deleted = [];
  if (wanted.size === 0 || allowed.size === 0) return deleted;
  const ns = encodeURIComponent(config.namespace);
  const sel = encodeURIComponent(`app.kubernetes.io/instance=${config.release}`);
  const list = await api("GET", `/apis/batch/v1/namespaces/${ns}/jobs?labelSelector=${sel}`);
  for (const listed of list.items ?? []) {
    if (!allowed.has(listed.metadata.name)) continue;
    // Failed, or still running/pending: its Pods hold the credentials they
    // started with (the master login) and would fail after this run. Only a
    // Job that already succeeded is left alone.
    if (isComplete(listed)) continue;
    if (![...secretsOf(listed.spec?.template?.spec)].some((s) => wanted.has(s))) continue;
    const name = listed.metadata.name;
    const path = `/apis/batch/v1/namespaces/${ns}/jobs/${encodeURIComponent(name)}`;
    // Preconditions (uid, resourceVersion) never delete a Job that completed
    // after it was read. A 409 means only that it changed: read it again and
    // retry while it is still incomplete; never treat it as done.
    let j = listed;
    let gone = false;
    for (let attempt = 1; ; attempt++) {
      try {
        await api("DELETE", path, { kind: "DeleteOptions", apiVersion: "v1", propagationPolicy: "Foreground",
          preconditions: { uid: j.metadata.uid, resourceVersion: j.metadata.resourceVersion } });
        break;
      } catch (err) {
        if (err.status === 404) { gone = true; break; }
        if (err.status !== 409) throw err;
      }
      try {
        j = await api("GET", path);
      } catch (err) {
        if (err.status === 404) { gone = true; break; }
        throw err;
      }
      // Replaced by a new Job of the same name: the listed one is gone, and the
      // new one was created after the Secrets were repaired. Never adopt it.
      if (j.metadata?.uid !== listed.metadata.uid) { gone = true; break; }
      if (isComplete(j)) { j = null; break; } // finished meanwhile: Helm keeps it
      if (attempt >= 10) throw new Error(`Job ${name} kept changing; could not delete it (tried ${attempt} times)`);
    }
    if (j === null) continue;
    // Its Pods must be gone before Helm creates the Job again under the same
    // name. Not gone in time is a failure: the run stops and keeps its plan,
    // so the next run deletes it again.
    const deadline = Date.now() + waitSeconds * 1000;
    while (!gone) {
      try {
        const cur = await api("GET", path);
        if (cur?.metadata?.uid !== listed.metadata.uid) { gone = true; break; } // already replaced
      } catch (err) {
        if (err.status === 404) { gone = true; break; }
        throw err;
      }
      if (Date.now() >= deadline) throw new Error(`Job ${name} was still being deleted after ${waitSeconds}s (a finalizer or stuck Pod?)`);
      await sleep(2000);
    }
    deleted.push(name);
  }
  return deleted;
}
