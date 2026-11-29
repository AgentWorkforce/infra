import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { verifyAudit } from "../broker/src/audit.ts";
import { newKeyPair, open } from "../broker/src/envelope.ts";
import { gcloudIssuer, readGcpPolicy, requestGcp, validateGcpPolicy, verifyGcpTokenIdentity, type GcpPolicy } from "../broker/src/gcp.ts";
import { dmChannelId, type RelayApi, type RelayMessage } from "../broker/src/relay.ts";

const NOW = new Date("2026-11-29T06:00:00Z");
const TOKEN = "fake-gcp-token-that-must-never-appear-in-output";
const SA = "agent-cred-reader@agent-relay-internal.iam.gserviceaccount.com";
const policy: GcpPolicy = { version: 1, workspaceId: "workspace1", profiles: { "internal-readonly": { project: "agent-relay-internal", serviceAccount: SA, maxMinutes: 60 } } };

function setup() {
  const stateDir = mkdtempSync(join(tmpdir(), "gcp-broker-"));
  const key = newKeyPair();
  const request = { provider: "gcp", profile: "internal-readonly", purpose: "Investigate the internal project inventory", runTag: "gcp-test-read", durationMinutes: 30, delivery: { kind: "encrypted", publicKey: key.publicKey } };
  const messages = new Map<string, RelayMessage>();
  const api: RelayApi = {
    message: async (id) => messages.get(id),
    agentByName: async (name) => name === "broker" ? { id: "b1", name, type: "agent", workspaceId: "workspace1" } : name === "requester" ? { id: "a1", name, type: "agent", workspaceId: "workspace1" } : undefined,
  };
  let calls = 0;
  const input = { api, messageId: "1000001", brokerName: "broker", stateDir, policy, now: () => NOW, issue: async (target: string, seconds: number) => {
    calls++;
    assert.equal(target, SA);
    return { accessToken: TOKEN, expiration: new Date(NOW.getTime() + seconds * 1000).toISOString() };
  } };
  const setMessage = (body: unknown = request, changes: Partial<RelayMessage> = {}) => messages.set(input.messageId, { id: input.messageId, agentId: "a1", agentName: "requester", channelId: dmChannelId("workspace1", "a1", "b1"), createdAt: NOW.toISOString(), text: JSON.stringify(body), ...changes });
  setMessage();
  return { stateDir, key, request, input, messages, setMessage, calls: () => calls, cleanup: () => rmSync(stateDir, { recursive: true, force: true }) };
}

test("GCP issues only an encrypted limited-lifetime token and shares AWS audit/replay state", async (t) => {
  const s = setup(); t.after(s.cleanup);
  const reply = await requestGcp(s.input);
  assert.equal(reply.outcome, "issued");
  assert.equal(s.calls(), 1);
  assert.equal(reply.serviceAccount, SA);
  assert.equal(JSON.stringify(reply).includes(TOKEN), false);
  const decrypted = JSON.parse(open(reply.delivery!.envelope, s.key.privateKey, reply.requestId));
  assert.equal(decrypted.accessToken, TOKEN);
  assert.equal(decrypted.serviceAccount, SA);
  assert.equal(decrypted.expiration, "2026-11-29T06:30:00.000Z");
  assert.equal(readFileSync(join(s.stateDir, "audit.jsonl"), "utf8").includes(TOKEN), false);
  assert.deepEqual(verifyAudit(join(s.stateDir, "audit.jsonl")), []);
  assert.equal((await requestGcp(s.input)).outcome, "denied");
  assert.equal(s.calls(), 1);
});

test("a message already consumed by AWS cannot issue GCP credentials", async (t) => {
  const s = setup(); t.after(s.cleanup);
  writeFileSync(join(s.stateDir, "used-messages.json"), JSON.stringify({ [s.input.messageId]: NOW.toISOString() }));
  assert.equal((await requestGcp(s.input)).outcome, "denied");
  assert.equal(s.calls(), 0);
});

test("unverified, stale and wrong-channel messages cannot reach GCP minting", async (t) => {
  for (const changes of [{ agentId: "forged" }, { channelId: "ch_general" }, { createdAt: "2026-11-29T05:00:00Z" }, { channelId: dmChannelId("workspace1", "a1", "someone-else") }]) {
    const s = setup(); t.after(s.cleanup); s.setMessage(s.request, changes);
    assert.equal((await requestGcp(s.input)).outcome, "denied");
    assert.equal(s.calls(), 0);
  }
});

test("profiles cannot be selected across workspaces or by unknown target fields", async (t) => {
  for (const changes of [{ profile: "owner" }, { serviceAccount: "infra-ops-agent@agent-relay-internal.iam.gserviceaccount.com" }, { actions: ["*" ] }, { account: "another-project" }, { provider: "aws" }, { durationMinutes: 61 }, { durationMinutes: 14 }, { durationMinutes: 30.5 }, { delivery: { kind: "file" } }, { delivery: { kind: "encrypted", publicKey: "invalid" } }]) {
    const s = setup(); t.after(s.cleanup); s.setMessage({ ...s.request, ...changes });
    assert.equal((await requestGcp(s.input)).outcome, "denied");
    assert.equal(s.calls(), 0);
  }
  const s = setup(); t.after(s.cleanup);
  assert.equal((await requestGcp({ ...s.input, policy: { ...policy, workspaceId: "other-workspace" } })).outcome, "denied");
  assert.equal(s.calls(), 0);
});

test("operator identities, overlong lifetimes and writable/symlink policies fail closed", (t) => {
  assert.throws(() => validateGcpPolicy({ ...policy, profiles: { owner: { project: "agent-relay-internal", serviceAccount: "infra-ops-agent@agent-relay-internal.iam.gserviceaccount.com", maxMinutes: 60 } } }));
  assert.throws(() => validateGcpPolicy({ ...policy, profiles: { reader: { ...policy.profiles["internal-readonly"], maxMinutes: 61 } } }));
  const s = setup(); t.after(s.cleanup);
  const file = join(s.stateDir, "policy.json");
  writeFileSync(file, JSON.stringify(policy), { mode: 0o666 });
  chmodSync(file, 0o666);
  assert.throws(() => readGcpPolicy(file));
  symlinkSync(file, join(s.stateDir, "symlink.json"));
  assert.throws(() => readGcpPolicy(join(s.stateDir, "symlink.json")));
});

test("mint failures cannot echo a token into replies or audit, and cannot be retried", async (t) => {
  const s = setup(); t.after(s.cleanup);
  const input = { ...s.input, issue: async () => { throw new Error(`credential error ${TOKEN}`); } };
  const reply = await requestGcp(input);
  assert.equal(reply.outcome, "denied");
  assert.equal(JSON.stringify(reply).includes(TOKEN), false);
  assert.equal(readFileSync(join(s.stateDir, "audit.jsonl"), "utf8").includes(TOKEN), false);
  assert.equal((await requestGcp(s.input)).outcome, "denied");
  assert.equal(s.calls(), 0);
});

test("invalid mint expiration cannot deliver a token", async (t) => {
  for (const expiration of ["invalid", NOW.toISOString(), "2026-11-29T07:01:00Z"]) {
    const s = setup(); t.after(s.cleanup);
    const reply = await requestGcp({ ...s.input, issue: async () => ({ accessToken: TOKEN, expiration }) });
    assert.equal(reply.outcome, "error");
    assert.equal(reply.delivery, undefined);
    assert.equal(JSON.stringify(reply).includes(TOKEN), false);
  }
});

test("gcloud's source cache is temporary and removed after success and error", async (t) => {
  const s = setup(); t.after(s.cleanup);
  const previousPath = process.env.PATH;
  t.after(() => { process.env.PATH = previousPath; });
  const bin = join(s.stateDir, "bin"); mkdirSync(bin);
  const runtime = join(s.stateDir, "runtime"); mkdirSync(runtime);
  process.env.PATH = `${bin}:${previousPath}`;
  const script = join(bin, "gcloud");
  for (const fail of [false, true]) {
    writeFileSync(script, `#!/bin/sh\nprintf 'source-cache' > "$CLOUDSDK_CONFIG/access_tokens.db"\n${fail ? "exit 1" : `printf '%s' '${TOKEN}'`}\n`, { mode: 0o755 });
    const mint = gcloudIssuer("/fixed/workload-identity.json", runtime);
    if (fail) await assert.rejects(mint(SA, 900));
    else assert.equal((await mint(SA, 900)).accessToken, TOKEN);
    assert.deepEqual(readdirSync(runtime), []);
  }
});

test("the requester checks Google's actual expiry, not an untrusted envelope's claim", () => {
  const expiration = "2026-11-29T06:30:00Z";
  const good = { email: SA, expires_in: 1800, exp: NOW.getTime() / 1000 + 1800 };
  verifyGcpTokenIdentity(good, SA, expiration, 30, NOW.getTime());
  for (const identity of [{ ...good, email: "other@example.com" }, { ...good, expires_in: 3600 }, { ...good, exp: NOW.getTime() / 1000 + 3600 }, { ...good, expires_in: "invalid" }]) assert.throws(() => verifyGcpTokenIdentity(identity, SA, expiration, 30, NOW.getTime()));
});
