import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomBytes } from "node:crypto";
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer, request, type Server } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";
import { verifyAudit } from "../broker/src/audit.ts";
import { newKeyPair, open, seal } from "../broker/src/envelope.ts";
import { curateNeonMetadata, mintNeonCapability, neonGatewayHandler, neonReadRoute, readNeonProtectedFile, readNeonSigningKey, signNeonCapability, validateNeonGatewayPolicy, verifyNeonCapability, type NeonGatewayAudit, type NeonGatewayPolicy } from "../broker/src/neon-gateway.ts";
import { dmChannelId, type RelayApi } from "../broker/src/relay.ts";
import { requestNeon } from "../broker/src/request-neon.ts";

const NOW = new Date("2026-11-29T06:00:00Z");
const KEY = randomBytes(32);
const PARENT = "napi_fake-private-parent-that-must-never-be-forwarded-to-consumer";
const PROJECT = "safe-project-123";
const policy: NeonGatewayPolicy = { version: 1, workspaceId: "workspace1", profiles: { "metadata-read": { projects: [PROJECT], requesterIds: ["agent1"], maxMinutes: 60 } } };
const input = { profile: "metadata-read", project: PROJECT, requesterId: "agent1", workspaceId: "workspace1", durationMinutes: 30 };
const mint = () => mintNeonCapability(policy, KEY, input, NOW);
const exec = promisify(execFile);

async function start(server: Server): Promise<number> {
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return address.port;
}
async function close(server: Server): Promise<void> { server.closeAllConnections(); await new Promise<void>((resolve) => server.close(() => resolve())); }
async function read(port: number, path: string, token = mint().token, method = "GET", headers: Record<string, string> = {}): Promise<{ status: number; text: string; headers: Record<string, unknown> }> {
  return new Promise((resolve, reject) => {
    const req = request({ hostname: "127.0.0.1", port, path, method, headers: { Authorization: `Bearer ${token}`, Connection: "close", ...headers } }, (res) => {
      let text = ""; res.on("data", (chunk) => text += String(chunk)); res.on("end", () => resolve({ status: res.statusCode!, text, headers: res.headers }));
    });
    req.on("error", reject); req.end();
  });
}

test("Neon capability is limited to one project, requester, profile and 15–60 minutes", () => {
  const { token, claims } = mint();
  assert.equal(verifyNeonCapability(token, KEY, policy, NOW).requesterId, "agent1");
  assert.equal(claims.exp - claims.iat, 1800);
  for (const changes of [{ project: "other-project-123" }, { workspaceId: "different" }, { requesterId: "agent2" }, { profile: "admin" }, { durationMinutes: 14 }, { durationMinutes: 61 }, { durationMinutes: 30.1 }]) assert.throws(() => mintNeonCapability(policy, KEY, { ...input, ...changes }, NOW));
  assert.throws(() => verifyNeonCapability(token, randomBytes(32), policy, NOW));
  assert.throws(() => verifyNeonCapability(token, KEY, policy, new Date(NOW.getTime() + 1800_000)));
  assert.throws(() => verifyNeonCapability(token, KEY, { ...policy, profiles: {} }, NOW));
  assert.throws(() => verifyNeonCapability(token.slice(0, -1) + (token.endsWith("a") ? "b" : "a"), KEY, policy, NOW));
  assert.throws(() => verifyNeonCapability(signNeonCapability({ ...claims, exp: claims.iat + 3601 }, KEY), KEY, policy, NOW));
  assert.throws(() => verifyNeonCapability(signNeonCapability({ ...claims, iat: claims.iat + 1000, exp: claims.exp + 1000 }, KEY), KEY, policy, NOW));
});

test("Neon profile requester lists are mandatory and empty lists revoke existing capabilities", () => {
  for (const requesterIds of [undefined, null, "agent1", [""], ["*"], ["agent1", "agent1"], [42]]) {
    assert.throws(() => validateNeonGatewayPolicy({ ...policy, profiles: { "metadata-read": { projects: [PROJECT], maxMinutes: 60, requesterIds } } }));
  }
  const denyAll: NeonGatewayPolicy = { ...policy, profiles: { "metadata-read": { ...policy.profiles["metadata-read"]!, requesterIds: [] } } };
  assert.doesNotThrow(() => validateNeonGatewayPolicy(denyAll));
  assert.throws(() => mintNeonCapability(denyAll, KEY, input, NOW));
  assert.throws(() => verifyNeonCapability(mint().token, KEY, denyAll, NOW));
  const changedRequester: NeonGatewayPolicy = { ...policy, profiles: { "metadata-read": { ...policy.profiles["metadata-read"]!, requesterIds: ["agent2"] } } };
  assert.throws(() => verifyNeonCapability(mint().token, KEY, changedRequester, NOW));
});

test("Relay agent re-registered under the same name has no Neon profile entitlement", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "neon-entitlement-test-")); t.after(() => rmSync(root, { recursive: true, force: true }));
  const key = newKeyPair();
  const body = { provider: "neon", profile: "metadata-read", project: PROJECT, purpose: "Read metadata for my investigation", runTag: "neon-read-test", durationMinutes: 30, delivery: { kind: "encrypted", publicKey: key.publicKey } };
  // The name and workspace are unchanged; only the server-resolved agent id
  // has changed since the operator pinned agent1 in the profile.
  const api: RelayApi = { message: async (id) => ({ id, agentId: "agent2", agentName: "requester", channelId: dmChannelId("workspace1", "agent2", "broker1"), createdAt: NOW.toISOString(), text: JSON.stringify(body) }), agentByName: async (name) => ({ id: name === "broker" ? "broker1" : "agent2", name, type: "agent", workspaceId: "workspace1" }) };
  const reply = await requestNeon({ api, messageId: "1000002", brokerName: "broker", stateDir: root, policy, signingKey: KEY, now: () => NOW });
  assert.equal(reply.outcome, "denied");
  assert.equal(reply.delivery, undefined);
  assert.equal(readFileSync(join(root, "audit.jsonl"), "utf8").includes('"kind":"issued"'), false);
});

test("runtime credentials refuse symlinks, writable/world-readable files and malformed signing keys", (t) => {
  const root = mkdtempSync(join(tmpdir(), "neon-runtime-test-")); t.after(() => rmSync(root, { recursive: true, force: true }));
  const path = join(root, "key");
  writeFileSync(path, KEY.toString("base64"), { mode: 0o644 });
  assert.throws(() => readNeonProtectedFile(path));
  chmodSync(path, 0o666); assert.throws(() => readNeonProtectedFile(path));
  chmodSync(path, 0o640);
  symlinkSync(path, join(root, "link")); assert.throws(() => readNeonProtectedFile(join(root, "link")));
  if (process.getuid?.() === 0) {
    assert.deepEqual(readNeonSigningKey(path), KEY);
    writeFileSync(path, "not-a-canonical-32-byte-key"); assert.throws(() => readNeonSigningKey(path));
  }
});

test("raw path gate refuses normalization, queries, mutation routes, bodies and overrides", () => {
  const good = `/api/v2/projects/${PROJECT}`;
  for (const path of [good + "/roles", good + "/connection_uri", good + "/credentials", good + "/branches/br-main/roles", good + "/branches/../roles", good + "/branches/%2e%2e/roles", good + "/branches%2Fbr-main", good + "/branches?method=DELETE", good + "/branches#fragment", "/api//v2/projects/" + PROJECT, "https://evil.example" + good, "//evil.example" + good, good + "\\roles", good + "/branches/"]) assert.throws(() => neonReadRoute("GET", path, {}), path);
  for (const method of ["POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]) assert.throws(() => neonReadRoute(method, good, {}));
  for (const headers of [{ "content-length": "1" }, { "transfer-encoding": "chunked" }, { "x-http-method-override": "DELETE" }, { "x-method-override": "GET" }, { "x-original-url": "/users/me" }, { "x-forwarded-host": "evil.example" }]) assert.throws(() => neonReadRoute("GET", good, headers));
  assert.equal(neonReadRoute("GET", good + "/branches/br-main/databases", {}).branch, "br-main");
});

test("gateway forwards only fixed upstream GET and strips credentials, nested data, headers and other-project metadata", async (t) => {
  let calls = 0;
  const audit: unknown[] = [];
  const server = createServer(neonGatewayHandler({ policy, signingKey: KEY, parentApiKey: PARENT, now: () => NOW, audit: (e) => { audit.push(e); }, fetchImpl: async (url, init) => {
    calls++;
    assert.equal(String(url), `https://console.neon.tech/api/v2/projects/${PROJECT}/branches`);
    assert.equal(init?.method, "GET"); assert.equal(init?.redirect, "error");
    assert.deepEqual(init?.headers, { Authorization: `Bearer ${PARENT}`, Accept: "application/json", "User-Agent": "layered-neon-readonly-gateway/1" });
    return new Response(JSON.stringify({ branches: [{ id: "br-main", project_id: PROJECT, name: "main", role_password: PARENT, connection_uri: "postgres://secret", settings: { secrets: PARENT } }, { id: "br-other", project_id: "other-project-123", name: "private" }, { id: "br-echo", project_id: PROJECT, name: PARENT }], connection_uris: [PARENT] }), { headers: { "Content-Type": "application/json", "Set-Cookie": PARENT, Location: "https://evil.example" } });
  } }));
  const port = await start(server); t.after(() => close(server));
  const reply = await read(port, `/api/v2/projects/${PROJECT}/branches`, mint().token, "GET", { Cookie: "consumer-cookie", "X-Caller-Secret": "consumer-private" });
  assert.equal(reply.status, 200);
  assert.deepEqual(JSON.parse(reply.text), { branches: [{ id: "br-main", project_id: PROJECT, name: "main" }, { id: "br-echo", project_id: PROJECT }] });
  assert.equal(reply.text.includes(PARENT), false); assert.equal(reply.text.includes("postgres://"), false);
  assert.equal(reply.headers["set-cookie"], undefined); assert.equal(reply.headers.location, undefined);
  assert.equal(calls, 1); assert.equal(audit.length, 1);
});

test("gateway rejects writes, forged tokens, wrong projects and unknown GETs before fetching", async (t) => {
  let calls = 0;
  const server = createServer(neonGatewayHandler({ policy, signingKey: KEY, parentApiKey: PARENT, now: () => NOW, audit() {}, fetchImpl: async () => { calls++; throw new Error(PARENT); } }));
  const port = await start(server); t.after(() => close(server));
  const base = `/api/v2/projects/${PROJECT}`;
  for (const [path, method, token] of [[base, "DELETE", mint().token], [base + "/connection_uri", "GET", mint().token], [base + "/branches?method=POST", "GET", mint().token], ["/api/v2/projects/other-project-123/branches", "GET", mint().token], [base, "GET", "forged-token"]]) assert.equal((await read(port, path!, token!, method!)).status, 403);
  assert.equal((await read(port, base, mint().token, "GET", { "X-Http-Method-Override": "DELETE" })).status, 403);
  assert.equal(calls, 0);
});

test("bad tokens, writes and cross-project requests produce bounded sanitized refusal audits", async (t) => {
  const audit: NeonGatewayAudit[] = [];
  const server = createServer(neonGatewayHandler({ policy, signingKey: KEY, parentApiKey: PARENT, now: () => NOW, audit: (event) => { audit.push(event); }, fetchImpl: async () => { assert.fail("a refused request cannot reach Neon"); } }));
  const port = await start(server); t.after(() => close(server));
  const { token, claims } = mint();
  assert.equal((await read(port, `/api/v2/projects/${PROJECT}?secret=${PARENT}`, PARENT)).status, 403);
  assert.equal((await read(port, `/api/v2/projects/${PROJECT}`, token, "DELETE")).status, 403);
  assert.equal((await read(port, "/api/v2/projects/other-project-123/branches", token)).status, 403);
  assert.deepEqual(audit, [
    { kind: "refused", requestId: "unverified", requesterId: "unverified", project: "unverified", resource: "unknown" },
    { kind: "refused", requestId: claims.jti, requesterId: "agent1", project: PROJECT, resource: "unknown" },
    { kind: "refused", requestId: claims.jti, requesterId: "agent1", project: PROJECT, resource: "branches" },
  ]);
  const text = JSON.stringify(audit);
  for (const untrusted of [PARENT, token, "other-project-123", "DELETE", "?secret=", "/api/v2"]) assert.equal(text.includes(untrusted), false);
});

test("upstream redirects, errors, oversized output and audit failures reveal no upstream secrets", async (t) => {
  const responses = [() => new Response(PARENT, { status: 302, headers: { Location: "https://evil.example" } }), () => new Response(PARENT, { status: 403 }), () => new Response("x".repeat((1 << 20) + 1), { headers: { "Content-Type": "application/json" } }), () => { throw new Error(PARENT); }];
  for (const response of responses) {
    const server = createServer(neonGatewayHandler({ policy, signingKey: KEY, parentApiKey: PARENT, now: () => NOW, audit() {}, fetchImpl: async () => response() }));
    const port = await start(server); t.after(() => close(server));
    const result = await read(port, `/api/v2/projects/${PROJECT}`);
    assert.equal(result.status, 502); assert.equal(result.text.includes(PARENT), false); assert.equal(result.headers.location, undefined);
  }
  const server = createServer(neonGatewayHandler({ policy, signingKey: KEY, parentApiKey: PARENT, now: () => NOW, audit() { throw new Error(PARENT); }, fetchImpl: async () => Response.json({ project: { id: PROJECT, name: "must-not-leave-without-audit" } }) }));
  const port = await start(server); t.after(() => close(server));
  assert.equal((await read(port, `/api/v2/projects/${PROJECT}`)).status, 502);
});

test("curated output has finite scalar fields only and binds database metadata to the requested branch", () => {
  const route = neonReadRoute("GET", `/api/v2/projects/${PROJECT}/branches/br-main/databases`, {});
  assert.deepEqual(curateNeonMetadata({ databases: [{ id: 1, branch_id: "br-main", name: "neondb", owner_name: "admin", password: PARENT }, { id: 2, branch_id: "br-other", name: "private" }] }, route, [PARENT]), { databases: [{ id: 1, branch_id: "br-main", name: "neondb" }] });
});

test("metadata list limits and provider continuation are visible without leaking cursors", () => {
  const route = neonReadRoute("GET", `/api/v2/projects/${PROJECT}/branches`, {});
  const item = { id: "br-main", project_id: PROJECT, name: "main" };
  const full = curateNeonMetadata({ branches: Array.from({ length: 101 }, () => item) }, route, [PARENT]);
  assert.equal((full.branches as unknown[]).length, 100);
  assert.equal(full.truncated, true);
  assert.deepEqual(curateNeonMetadata({ branches: [item] }, route, [PARENT]), { branches: [item] });
  assert.deepEqual(curateNeonMetadata({ branches: [item], pagination: { next: "", cursor: null } }, route, [PARENT]), { branches: [item] });
  for (const pagination of [{ next: PARENT }, { cursor: PARENT }]) {
    const data = curateNeonMetadata({ branches: [item], pagination }, route, [PARENT]);
    assert.deepEqual(data, { branches: [item], truncated: true });
    assert.equal(JSON.stringify(data).includes(PARENT), false);
  }
});

test("Relay issuance encrypts capability, audits requester identity, and consumes the shared replay receipt", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "neon-broker-test-")); t.after(() => rmSync(root, { recursive: true, force: true }));
  const key = newKeyPair();
  const body = { provider: "neon", profile: "metadata-read", project: PROJECT, purpose: "Read metadata for my investigation", runTag: "neon-read-test", durationMinutes: 30, delivery: { kind: "encrypted", publicKey: key.publicKey } };
  const api: RelayApi = { message: async (id) => ({ id, agentId: "agent1", agentName: "requester", channelId: dmChannelId("workspace1", "agent1", "broker1"), createdAt: NOW.toISOString(), text: JSON.stringify(body) }), agentByName: async (name) => ({ id: name === "broker" ? "broker1" : "agent1", name, type: "agent", workspaceId: "workspace1" }) };
  const args = { api, messageId: "1000001", brokerName: "broker", stateDir: root, policy, signingKey: KEY, now: () => NOW };
  const reply = await requestNeon(args);
  assert.equal(reply.outcome, "issued");
  const doc = JSON.parse(open(reply.delivery!.envelope, key.privateKey, reply.requestId));
  assert.equal(verifyNeonCapability(doc.capabilityToken, KEY, policy, NOW).requesterId, "agent1");
  assert.equal(JSON.stringify(reply).includes(doc.capabilityToken), false);
  const audit = readFileSync(join(root, "audit.jsonl"), "utf8");
  assert.equal(audit.includes(doc.capabilityToken), false); assert.equal(audit.includes("agent1"), true);
  assert.deepEqual(verifyAudit(join(root, "audit.jsonl")), []);
  assert.equal((await requestNeon(args)).outcome, "denied");
});

test("Neon client stores only a broker token and dedicated reader uses loopback with no native key", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "neon-client-test-")); t.after(() => rmSync(root, { recursive: true, force: true }));
  const kp = newKeyPair(); mkdirSync(join(root, "keys")); writeFileSync(join(root, "keys", "my-neon-read.key"), kp.privateKey, { mode: 0o600 });
  const { token, claims } = mintNeonCapability(policy, KEY, input);
  const requestId = "ncb-abcdef123456";
  const envelope = seal(JSON.stringify({ provider: "neon-gateway", project: PROJECT, profile: "metadata-read", capabilityToken: token, expiration: new Date(claims.exp * 1000).toISOString() }), kp.publicKey, requestId);
  const child = exec(process.execPath, ["agent/broker/src/neon-client.ts", "--name=my-neon-read", `--project=${PROJECT}`, "--profile=metadata-read", `--dir=${root}`], { cwd: new URL("../../", import.meta.url), encoding: "utf8" });
  child.child.stdin!.end(JSON.stringify({ requestId, provider: "neon-gateway", outcome: "issued", reasons: [], delivery: { kind: "encrypted", ref: "inline", envelope } }));
  const result = await child;
  assert.equal(result.stdout.includes(token), false); assert.equal(result.stderr, "");
  const path = JSON.parse(result.stdout).capabilityFile as string;
  assert.equal(statSync(path).mode & 0o777, 0o600);
  const server = createServer(neonGatewayHandler({ policy, signingKey: KEY, parentApiKey: PARENT, audit() {}, fetchImpl: async () => Response.json({ project: { id: PROJECT, name: "safe" } }) }));
  const port = await start(server); t.after(() => close(server));
  const read = await exec(process.execPath, ["agent/broker/src/neon-read.ts", `--capability-file=${path}`, `--project=${PROJECT}`, "--resource=project", `--port=${port}`], { cwd: new URL("../../", import.meta.url), encoding: "utf8" });
  assert.deepEqual(JSON.parse(read.stdout), { project: { id: PROJECT, name: "safe" } });
  assert.equal(read.stderr, "");
});

test("a Neon capability cannot survive a workspace cutover with the same signing key", () => {
  const { token } = mintNeonCapability(policy, KEY, input, NOW);
  assert.throws(() => verifyNeonCapability(token, KEY, { ...policy, workspaceId: "other-workspace" }, NOW));
});
