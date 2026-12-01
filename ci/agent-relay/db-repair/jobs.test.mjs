// Unit tests of the repair's Job recreation (charts/agent-relay/files/db-repair/common.mjs
// deleteFailedJobs) against a fake Kubernetes API.
//   node --test ci/agent-relay/db-repair/jobs.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const dir = mkdtempSync(join(tmpdir(), "dbrepair-jobs-"));
writeFileSync(join(dir, "config.json"), JSON.stringify({ release: "agent-relay", namespace: "agent-relay" }));
process.env.DB_REPAIR_CONFIG = join(dir, "config.json");
const { deleteFailedJobs } = await import("../../../charts/agent-relay/files/db-repair/common.mjs");

const job = (rv, status = { failed: 1 }) => ({
  metadata: { name: "relaycast-migrate-abc", uid: "u1", resourceVersion: String(rv) },
  status,
  spec: { template: { spec: { containers: [{ env: [{ name: "X", valueFrom: { secretKeyRef: { name: "agent-relay-secrets", key: "k" } } }] }] } } },
});
const httpErr = (status) => Object.assign(new Error(`HTTP ${status}`), { status });
const opts = (api, extra = {}) => ({ allow: ["relaycast-migrate-abc"], api, sleep: async () => {}, waitSeconds: 1, ...extra });

test("a DELETE 409 is retried with the fresh resourceVersion until the Job is gone", async () => {
  const calls = [];
  let deletes = 0;
  let gets = 0;
  const api = async (method, path, body) => {
    calls.push([method, body?.preconditions?.resourceVersion ?? ""]);
    if (method === "GET" && path.includes("labelSelector")) return { items: [job(1, { active: 1 })] };
    if (method === "DELETE") {
      deletes++;
      if (deletes === 1) throw httpErr(409); // its status changed after the list
      return {};
    }
    gets++;
    if (gets === 1) return job(2, { failed: 1 }); // re-read after the 409: still incomplete
    throw httpErr(404); // gone after the second DELETE
  };
  const deleted = await deleteFailedJobs(["agent-relay-secrets"], opts(api));
  assert.deepEqual(deleted, ["relaycast-migrate-abc"]);
  assert.deepEqual(calls.filter(([m]) => m === "DELETE").map(([, rv]) => rv), ["1", "2"]);
});

test("a Job that completed between the list and the DELETE is left for Helm", async () => {
  const api = async (method, path) => {
    if (method === "GET" && path.includes("labelSelector")) return { items: [job(1, { active: 1 })] };
    if (method === "DELETE") throw httpErr(409);
    return job(2, { succeeded: 1, conditions: [{ type: "Complete", status: "True" }] });
  };
  assert.deepEqual(await deleteFailedJobs(["agent-relay-secrets"], opts(api)), []);
});

test("a Job still there when the wait ends is a failure, never reported deleted", async () => {
  const api = async (method, path) => {
    if (method === "GET" && path.includes("labelSelector")) return { items: [job(1)] };
    if (method === "DELETE") return {};
    return job(1); // a finalizer keeps it
  };
  await assert.rejects(deleteFailedJobs(["agent-relay-secrets"], opts(api, { waitSeconds: 0 })), /still being deleted/u);
});

test("a Job that keeps changing stops after bounded retries", async () => {
  let rv = 1;
  let deletes = 0;
  const api = async (method, path) => {
    if (method === "GET" && path.includes("labelSelector")) return { items: [job(1)] };
    if (method === "DELETE") { deletes++; if (deletes > 10) throw new Error("unbounded retries"); throw httpErr(409); }
    return job(++rv);
  };
  await assert.rejects(deleteFailedJobs(["agent-relay-secrets"], opts(api)), /kept changing/u);
  assert.equal(deletes, 10);
});

test("a Job replaced under the same name after a 409 is never adopted or deleted", async () => {
  const deletes = [];
  const api = async (method, path, body) => {
    if (method === "GET" && path.includes("labelSelector")) return { items: [job(1)] };
    if (method === "DELETE") { deletes.push(body.preconditions.uid); throw httpErr(409); }
    return { ...job(5, { active: 1 }), metadata: { name: "relaycast-migrate-abc", uid: "u2", resourceVersion: "5" } };
  };
  assert.deepEqual(await deleteFailedJobs(["agent-relay-secrets"], opts(api)), ["relaycast-migrate-abc"]);
  assert.deepEqual(deletes, ["u1"]);
});

test("a succeeded Job, or one reading no changed Secret, is never deleted", async () => {
  const api = async (method, path) => {
    if (method === "GET" && path.includes("labelSelector")) return { items: [job(1, { succeeded: 1 })] };
    throw new Error("must not be called");
  };
  assert.deepEqual(await deleteFailedJobs(["agent-relay-secrets"], opts(api)), []);
  assert.deepEqual(await deleteFailedJobs(["other-secret"], opts(async (m, p) => ({ items: [job(1)] }))), []);
});
