// Unit tests of the status table's workload and search predicates
// (charts/agent-relay/files/db-guard/workload-health.mjs).
//   node --test ci/agent-relay/db-guard/workload-health.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  podsOf, podTrouble, deploymentHealth, searchWorkloadRows, preflightRows, FLAP_WINDOW_MS,
} from "../../../charts/agent-relay/files/db-guard/workload-health.mjs";

const NOW = Date.parse("2026-12-01T12:00:00Z");
const ago = (ms) => new Date(NOW - ms).toISOString();
const sel = { "app.kubernetes.io/name": "search-indexer", "app.kubernetes.io/instance": "agent-relay" };

const dep = (name, { replicas = 1, ready = replicas, updated = replicas, available = ready, gen = 2, observed = 2, total = updated, labels = sel } = {}) => ({
  metadata: { name, generation: gen },
  spec: { replicas, selector: { matchLabels: labels } },
  status: { observedGeneration: observed, replicas: total, readyReplicas: ready, updatedReplicas: updated, availableReplicas: available },
});
const pod = (name, containers, { labels = sel, phase = "Running" } = {}) => ({
  metadata: { name, labels },
  status: { phase, containerStatuses: containers },
});
// The customer's crash: the search indexer read a bare URL where it needs JSON.
const crashing = (restarts = 7) => ({
  name: "search-indexer", restartCount: restarts, ready: false,
  state: { waiting: { reason: "CrashLoopBackOff", message: "back-off 5m0s restarting failed container" } },
  lastState: { terminated: { exitCode: 1, reason: "Error", finishedAt: ago(30_000),
    message: "starting search indexer\nerror: pipeline consumer secret is not JSON\n    at parse (/app/x.js:1:1)" } },
});
const healthy = { name: "search-indexer", restartCount: 0, ready: true, state: { running: { startedAt: ago(600_000) } } };

test("a crash-looping indexer pod is trouble, with the cause line and no stack frame", () => {
  const t = podTrouble(pod("idx-1", [crashing()]), NOW);
  assert.match(t, /^pod idx-1 container search-indexer CrashLoopBackOff \(7 restart\(s\)\): error: pipeline consumer secret is not JSON$/);
});

test("a cause holding a URL never prints it", () => {
  const c = crashing();
  c.lastState.terminated.message = "error: connect failed postgres://u:secretpw@db.internal:5432/hoopdb";
  const t = podTrouble(pod("idx-1", [c]), NOW);
  assert.ok(!t.includes("secretpw") && !t.includes("db.internal"), t);
  assert.match(t, /<url>/);
});

test("stuck image pulls and config errors are trouble", () => {
  for (const reason of ["ImagePullBackOff", "ErrImagePull", "CreateContainerConfigError"]) {
    const t = podTrouble(pod("p", [{ name: "c", restartCount: 0, state: { waiting: { reason, message: "secret \"x\" not found" } } }]), NOW);
    assert.match(t, new RegExp(reason), reason);
  }
  // ContainerCreating is ordinary startup, not trouble.
  assert.equal(podTrouble(pod("p", [{ name: "c", restartCount: 0, state: { waiting: { reason: "ContainerCreating" } } }]), NOW), "");
});

test("a pod caught Running between crashes is still crash-looping", () => {
  const c = { ...crashing(5), state: { running: { startedAt: ago(5_000) } }, ready: true };
  assert.match(podTrouble(pod("idx-1", [c]), NOW), /crash-looping \(5 restarts, last 30 s ago\): error: pipeline consumer secret is not JSON/);
});

test("old restarts and a few startup restarts are not trouble", () => {
  const old = { ...crashing(9), state: { running: {} }, lastState: { terminated: { exitCode: 1, finishedAt: ago(FLAP_WINDOW_MS + 1000) } } };
  assert.equal(podTrouble(pod("p", [old]), NOW), "");
  const few = { ...crashing(2), state: { running: {} } };
  assert.equal(podTrouble(pod("p", [few]), NOW), "");
  // A clean exit (exit 0) restarted by the kubelet is not a crash.
  const clean = { ...crashing(4), state: { running: {} }, lastState: { terminated: { exitCode: 0, finishedAt: ago(1000) } } };
  assert.equal(podTrouble(pod("p", [clean]), NOW), "");
  assert.equal(podTrouble(pod("p", [healthy]), NOW), "");
});

test("init containers count", () => {
  const p = pod("p", [healthy]);
  p.status.initContainerStatuses = [{ name: "wait-db", restartCount: 4, state: { waiting: { reason: "CrashLoopBackOff" } }, lastState: { terminated: { exitCode: 2, finishedAt: ago(1000), reason: "Error" } } }];
  assert.match(podTrouble(p, NOW), /container wait-db CrashLoopBackOff.*exit code 2/);
});

test("podsOf matches the selector and drops finished pods", () => {
  const d = dep("agent-relay-search-indexer");
  const pods = [pod("a", [healthy]), pod("b", [healthy], { labels: { "app.kubernetes.io/name": "read-api", "app.kubernetes.io/instance": "agent-relay" } }),
    pod("c", [healthy], { phase: "Failed" })];
  assert.deepEqual(podsOf(d, pods).map((p) => p.metadata.name), ["a"]);
  assert.deepEqual(podsOf({ spec: { selector: {} } }, pods), [], "no selector selects nothing");
});

test("deploymentHealth: fully rolled out and quiet is ok", () => {
  assert.deepEqual(deploymentHealth(dep("d"), [pod("a", [healthy])], NOW), { status: "ok", detail: "1/1 ready" });
});

test("deploymentHealth: 0/1 ready with the crash cause", () => {
  const h = deploymentHealth(dep("d", { ready: 0, available: 0 }), [pod("a", [crashing()])], NOW);
  assert.equal(h.status, "FAIL");
  assert.match(h.detail, /^0\/1 ready, 1\/1 on the current revision; pod a container search-indexer CrashLoopBackOff/);
});

test("deploymentHealth: counts look ready but a pod flaps: FAIL", () => {
  const c = { ...crashing(6), state: { running: {} }, ready: true };
  const h = deploymentHealth(dep("d"), [pod("a", [c])], NOW);
  assert.equal(h.status, "FAIL");
  assert.match(h.detail, /^1\/1 ready, .*crash-looping/);
});

test("deploymentHealth: stuck rollouts stay FAIL (old pods ready, not observed, extra old replicas)", () => {
  assert.equal(deploymentHealth(dep("d", { updated: 0 }), [], NOW).status, "FAIL");
  assert.match(deploymentHealth(dep("d", { observed: 1 }), [], NOW).detail, /rollout not observed yet/);
  assert.equal(deploymentHealth(dep("d", { total: 2 }), [], NOW).status, "FAIL");
});

const W = [{ role: "indexer", deployment: "agent-relay-search-indexer" }, { role: "reader", deployment: "agent-relay-read-api" }];
const readerDep = dep("agent-relay-read-api", { labels: { "app.kubernetes.io/name": "session-read-api" } });

test("searchWorkloadRows: the customer's broken install fails the indexer row", () => {
  const rows = searchWorkloadRows({ workloads: W, deps: [dep("agent-relay-search-indexer", { ready: 0, available: 0 }), readerDep],
    pods: [pod("idx-1", [crashing()])], namespace: "agent-relay", howTo: "h", now: NOW });
  assert.deepEqual(rows.map((r) => [r.check, r.status]), [["indexer", "FAIL"], ["reader", "ok"]]);
  assert.match(rows[0].detail, /pipeline consumer secret is not JSON \| log: kubectl -n agent-relay logs deploy\/agent-relay-search-indexer --previous/);
});

test("searchWorkloadRows: a Deployment the values enable but that is missing is a FAIL", () => {
  const rows = searchWorkloadRows({ workloads: W, deps: [readerDep], pods: [], namespace: "ns", howTo: "h", now: NOW });
  assert.equal(rows[0].status, "FAIL");
  assert.match(rows[0].detail, /Deployment agent-relay-search-indexer not found in namespace ns/);
});

test("searchWorkloadRows: an unhealthy reader fails", () => {
  const rows = searchWorkloadRows({ workloads: W, deps: [dep("agent-relay-search-indexer"), dep("agent-relay-read-api", { ready: 0, available: 0 })], pods: [], namespace: "ns", howTo: "h", now: NOW });
  assert.deepEqual(rows.map((r) => r.status), ["ok", "FAIL"]);
});

test("searchWorkloadRows: without the Kubernetes API, skip rows that say how to check", () => {
  const rows = searchWorkloadRows({ workloads: W, deps: null, namespace: "ns", howTo: "set rbac", now: NOW });
  assert.deepEqual(rows.map((r) => [r.check, r.status]), [["indexer", "skip"], ["reader", "skip"]]);
  assert.match(rows[0].detail, /search indexer not checked: set rbac: kubectl -n ns get deploy\/agent-relay-search-indexer/);
  assert.deepEqual(searchWorkloadRows({ workloads: [], deps: [], namespace: "ns", howTo: "h" }), [], "search off: no rows");
});

const pf = (role, phase, message, exitCode = phase === "Failed" ? 1 : 0) => ({
  metadata: { name: `agent-relay-search-preflight-${role}-test`, labels: { "app.kubernetes.io/name": "search-preflight", "app.kubernetes.io/instance": "agent-relay", "app.kubernetes.io/component": role } },
  status: { phase, containerStatuses: [{ name: "preflight", state: phase === "Running" ? { running: {} } : { terminated: { exitCode, message, finishedAt: ago(10_000) } } }] },
});

test("preflightRows: a failed preflight is a FAIL row with its cause", () => {
  const rows = preflightRows([pf("indexer", "Failed", "mget: 403 security_exception no permissions for [indices:data/read/mget[shard]]"), pf("reader", "Succeeded")], "agent-relay");
  assert.deepEqual(rows.map((r) => [r.check, r.status]), [["preflight indexer", "FAIL"], ["preflight reader", "ok"]]);
  assert.match(rows[0].detail, /indices:data\/read\/mget.*\| fix lines: kubectl -n agent-relay logs agent-relay-search-preflight-indexer-test/);
});

test("preflightRows: warnOnly findings pass but are shown; unfinished fails; Job pods ignored", () => {
  const job = pf("indexer", "Failed", "x");
  job.metadata.labels["job-name"] = "agent-relay-search-preflight-indexer";
  const rows = preflightRows([pf("indexer", "Succeeded", "credentials: no Pod Identity association"), pf("reader", "Running"), job], "ns");
  assert.deepEqual(rows.map((r) => [r.check, r.status]), [["preflight indexer", "ok"], ["preflight reader", "FAIL"]]);
  assert.match(rows[0].detail, /warnOnly findings.*no Pod Identity association/);
  assert.match(rows[1].detail, /not finished \(Running\)/);
  assert.deepEqual(preflightRows([], "ns"), []);
});
