import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { verifyAudit } from "../broker/src/audit.ts";
import { newKeyPair, open } from "../broker/src/envelope.ts";
import { azureBlobIssuer, azureCredentialHealth, readAzureCredential, readAzurePolicy, readAzureStatus, requestAzure, signContainerSas, validateAzurePolicy, type AzureCredential, type AzurePolicy, type DelegationKey } from "../broker/src/azure.ts";
import { dmChannelId, type RelayApi, type RelayMessage } from "../broker/src/relay.ts";

const NOW = new Date("2026-11-29T06:00:00Z");
const SECRET = "fake-long-lived-secret-never-printed";
const SAS = "fake-short-lived-sas-never-printed";
const policy: AzurePolicy = { version: 1, workspaceId: "workspace1", subscriptionId: "a5f39ad9-0259-4d39-b758-d95fbbdd3939", profiles: { "azure-read": { account: "brokerfixture", container: "run-container", permissions: "rl", maxMinutes: 60, requesterIds: ["1000002"] } } };
const credential: AzureCredential = { tenantId: "22222222-2222-2222-2222-222222222222", clientId: "33333333-3333-3333-3333-333333333333", principalId: "11111111-1111-1111-1111-111111111111", subscriptionId: policy.subscriptionId, clientSecret: SECRET, expiresAt: "2027-11-29T06:00:00Z", purpose: "azure-blob", blobScope: { account: "brokerfixture", container: "run-container" } };
const delegation: DelegationKey = { signedOid: credential.principalId, signedTid: credential.tenantId, signedStart: "2026-11-29T05:55:00Z", signedExpiry: "2026-11-29T06:30:00Z", signedService: "b", signedVersion: "2023-11-03", value: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" };

function setup() {
  const stateDir = mkdtempSync(join(tmpdir(), "azure-broker-"));
  const key = newKeyPair();
  const req = { provider: "azure", profile: "azure-read", purpose: "Read approved synthetic Azure objects", runTag: "azure-read", durationMinutes: 30, delivery: { kind: "encrypted", publicKey: key.publicKey } };
  const messages = new Map<string, RelayMessage>();
  const api: RelayApi = {
    message: async (id) => messages.get(id),
    agentByName: async (name) => name === "broker" ? { id: "1000003", name, type: "agent", workspaceId: "workspace1" } : name === "requester" ? { id: "1000002", name, type: "agent", workspaceId: "workspace1" } : undefined,
  };
  let calls = 0;
  const input = { api, messageId: "1000001", brokerName: "broker", stateDir, policy, now: () => NOW, issue: async () => { calls++; return { sasToken: SAS, expiration: "2026-11-29T06:30:00Z" }; } };
  const set = (body: unknown = req, changes: Partial<RelayMessage> = {}) => messages.set(input.messageId, { id: input.messageId, agentId: "1000002", agentName: "requester", channelId: dmChannelId("workspace1", "1000002", "1000003"), createdAt: NOW.toISOString(), text: JSON.stringify(body), ...changes });
  set();
  return { stateDir, req, input, key, set, calls: () => calls, cleanup: () => rmSync(stateDir, { recursive: true, force: true }) };
}

test("Azure issues encrypted SAS only, writes audit without secrets and consumes its Relay message", async (t) => {
  const s = setup(); t.after(s.cleanup);
  const reply = await requestAzure(s.input);
  assert.equal(reply.outcome, "issued");
  assert.equal(reply.permissions, "rl");
  assert.equal(JSON.stringify(reply).includes(SAS), false);
  const doc = JSON.parse(open(reply.delivery!.envelope, s.key.privateKey, reply.requestId));
  assert.equal(doc.sasToken, SAS);
  assert.equal(doc.account, "brokerfixture");
  assert.equal(doc.container, "run-container");
  assert.equal(readFileSync(join(s.stateDir, "audit.jsonl"), "utf8").includes(SAS), false);
  assert.deepEqual(verifyAudit(join(s.stateDir, "audit.jsonl")), []);
  const issuedAudit = readFileSync(join(s.stateDir, "audit.jsonl"), "utf8").trim().split("\n").map((line) => JSON.parse(line)).find((line) => line.kind === "issued");
  assert.equal(issuedAudit.requester.agentId, "1000002");
  assert.equal((await requestAzure(s.input)).outcome, "denied");
  assert.equal(s.calls(), 1);
});

test("Azure shares the AWS replay ledger and never mints a consumed message", async (t) => {
  const s = setup(); t.after(s.cleanup);
  writeFileSync(join(s.stateDir, "used-messages.json"), JSON.stringify({ [s.input.messageId]: NOW.toISOString() }));
  assert.equal((await requestAzure(s.input)).outcome, "denied");
  assert.equal(s.calls(), 0);
});

test("Azure refuses forged, stale and cross-channel identity before cloud calls", async (t) => {
  for (const changes of [{ agentId: "forged" }, { channelId: "ch_general" }, { createdAt: "2026-11-29T05:00:00Z" }, { channelId: dmChannelId("workspace1", "a1", "other") }]) {
    const s = setup(); t.after(s.cleanup); s.set(s.req, changes);
    assert.equal((await requestAzure(s.input)).outcome, "denied");
    assert.equal(s.calls(), 0);
  }
});

test("Azure profiles cannot be widened with request fields, delivery or duration", async (t) => {
  for (const changes of [{ account: "other" }, { permissions: "racwdl" }, { profile: "unknown" }, { provider: "gcp" }, { durationMinutes: 14 }, { durationMinutes: 61 }, { delivery: { kind: "file" } }, { delivery: { kind: "encrypted", publicKey: "invalid" } }]) {
    const s = setup(); t.after(s.cleanup); s.set({ ...s.req, ...changes });
    assert.equal((await requestAzure(s.input)).outcome, "denied");
    assert.equal(s.calls(), 0);
  }
  const s = setup(); t.after(s.cleanup);
  assert.equal((await requestAzure({ ...s.input, policy: { ...policy, workspaceId: "other" } })).outcome, "denied");
  assert.equal(s.calls(), 0);
});

test("Azure policy rejects endpoints and permissions outside the supported fixed Blob surface", () => {
  for (const changes of [{ account: "evil.example.com" }, { container: "../other" }, { permissions: "racwdl" }, { maxMinutes: 61 }, { requesterIds: undefined }, { requesterIds: ["requester"] }, { requesterIds: ["1000002", "1000002"] }]) {
    assert.throws(() => validateAzurePolicy({ ...policy, profiles: { "azure-read": { ...policy.profiles["azure-read"], ...changes } } }));
  }
});

test("Azure per-profile stable requester IDs deny unknown, re-registered and absent identities", async (t) => {
  const denied = setup(); t.after(denied.cleanup);
  const empty = { ...policy, profiles: { "azure-read": { ...policy.profiles["azure-read"]!, requesterIds: [] } } };
  assert.equal((await requestAzure({ ...denied.input, policy: empty })).outcome, "denied");
  assert.equal(denied.calls(), 0);
  for (const id of ["1000004", "", undefined]) {
    const s = setup(); t.after(s.cleanup);
    const senderId = id as string;
    s.set(s.req, { agentId: senderId, channelId: dmChannelId("workspace1", senderId, "1000003") });
    const originalLookup = s.input.api.agentByName;
    s.input.api.agentByName = async (name) => name === "requester" ? { id: senderId, name, type: "agent", workspaceId: "workspace1" } : originalLookup(name);
    assert.equal((await requestAzure(s.input)).outcome, "denied");
    assert.equal(s.calls(), 0);
  }
});

test("Azure SAS refuses the parent Owner identity and a Blob identity for another resource", async () => {
  let calls = 0;
  const fetchImpl: typeof fetch = async () => { calls++; throw new Error("must not reach OAuth"); };
  const profile = policy.profiles["azure-read"]!;
  for (const changed of [
    { purpose: undefined },
    { clientId: "a544ef3e-421e-4cd9-981a-448552cef01f" },
    { principalId: "b9ccd17e-1c9c-47ae-9eeb-9ffab313376d" },
    { blobScope: { account: "otheraccount", container: "run-container" } },
  ]) {
    await assert.rejects(azureBlobIssuer({ ...credential, ...changed }, fetchImpl, () => NOW)(profile, 30));
  }
  assert.equal(calls, 0);
});

test("Azure rejects writable and symlinked protected files and world-readable secrets", (t) => {
  const s = setup(); t.after(s.cleanup);
  const path = join(s.stateDir, "policy.json");
  writeFileSync(path, JSON.stringify(policy)); chmodSync(path, 0o666);
  assert.throws(() => readAzurePolicy(path));
  symlinkSync(path, join(s.stateDir, "policy-link.json"));
  assert.throws(() => readAzurePolicy(join(s.stateDir, "policy-link.json")));
  const secret = join(s.stateDir, "secret.json");
  writeFileSync(secret, JSON.stringify(credential)); chmodSync(secret, 0o644);
  assert.throws(() => readAzureCredential(secret));
});

test("Azure broker status reads a fresh non-secret root snapshot only", (t) => {
  const s = setup(); t.after(s.cleanup);
  const file = join(s.stateDir, "status.json");
  const status = { ready: true, tenantId: credential.tenantId, clientId: "a544ef3e-421e-4cd9-981a-448552cef01f", principalId: "b9ccd17e-1c9c-47ae-9eeb-9ffab313376d", subscriptionId: credential.subscriptionId, expiresAt: credential.expiresAt, subscriptionState: "Enabled", parameterVersion: 1, checkedAt: NOW.toISOString(), clientSecret: SECRET };
  const save = (value: unknown) => { writeFileSync(file, JSON.stringify(value)); chmodSync(file, 0o640); };
  save(status);
  if (process.getuid?.() === 0) {
    assert.equal(readAzureStatus(file, NOW).ready, true);
    assert.equal(JSON.stringify(readAzureStatus(file, NOW)).includes(SECRET), false);
    save({ ...status, checkedAt: "2026-11-29T05:24:00Z" });
    assert.throws(() => readAzureStatus(file, NOW));
    save({ ...status, expiresAt: "2026-11-29T05:24:00Z" });
    assert.throws(() => readAzureStatus(file, NOW));
  } else assert.throws(() => readAzureStatus(file, NOW));
});

test("Azure cloud errors and invalid issued lifetimes never leak credentials", async (t) => {
  const s = setup(); t.after(s.cleanup);
  const reply = await requestAzure({ ...s.input, issue: async () => { throw new Error(SECRET); } });
  assert.equal(reply.outcome, "denied");
  assert.equal(JSON.stringify(reply).includes(SECRET), false);
  assert.equal(readFileSync(join(s.stateDir, "audit.jsonl"), "utf8").includes(SECRET), false);
  const s2 = setup(); t.after(s2.cleanup);
  const bad = await requestAzure({ ...s2.input, issue: async () => ({ sasToken: SAS, expiration: "2026-11-29T07:01:00Z" }) });
  assert.equal(bad.outcome, "error"); assert.equal(bad.delivery, undefined);
  assert.equal(JSON.stringify(bad).includes(SAS), false);
});

test("Azure SAS signature matches the Azure Storage Python SDK 12.19.1 fixture", () => {
  // Independently generated with Microsoft's azure-storage-blob 12.19.1,
  // BlobSharedAccessSignature.generate_container (Storage version 2023-11-03).
  const sas = new URLSearchParams(signContainerSas(policy.profiles["azure-read"]!, delegation, delegation.signedStart, delegation.signedExpiry));
  assert.equal(sas.get("sig"), "3q28aUPUUNddRaClVhObuCpHIseco9Gur+jkmkMwXvk=");
  assert.equal(sas.get("spr"), "https"); assert.equal(sas.get("sr"), "c"); assert.equal(sas.get("sp"), "rl");
});

test("Azure issuer sends the long-lived secret in OAuth POST only and validates delegation identity", async () => {
  const seen: { url: string; body: string; headers?: unknown; redirect?: string }[] = [];
  const xml = (oid: string) => `<UserDelegationKey><SignedOid>${oid}</SignedOid><SignedTid>${delegation.signedTid}</SignedTid><SignedStart>${delegation.signedStart}</SignedStart><SignedExpiry>${delegation.signedExpiry}</SignedExpiry><SignedService>b</SignedService><SignedVersion>2023-11-03</SignedVersion><Value>${delegation.value}</Value></UserDelegationKey>`;
  let oid = credential.principalId;
  const fakeFetch: typeof fetch = async (url, options) => {
    const text = String(url); seen.push({ url: text, body: String(options?.body ?? ""), headers: options?.headers, redirect: options?.redirect });
    return text.includes("login.microsoftonline.com") ? new Response(JSON.stringify({ access_token: "fake-oauth-token-not-to-be-delivered" })) : new Response(xml(oid));
  };
  const issue = azureBlobIssuer(credential, fakeFetch, () => NOW);
  const result = await issue(policy.profiles["azure-read"]!, 30);
  assert.ok(result.sasToken.includes("sig="));
  assert.equal(seen.length, 2);
  assert.equal(seen[0]!.url.includes(SECRET), false); assert.ok(seen[0]!.body.includes(SECRET));
  assert.equal(seen[1]!.url, "https://brokerfixture.blob.core.windows.net/?restype=service&comp=userdelegationkey");
  assert.equal(seen.every((call) => call.redirect === "error"), true);
  assert.equal(result.sasToken.includes(SECRET), false);
  oid = "44444444-4444-4444-4444-444444444444";
  await assert.rejects(issue(policy.profiles["azure-read"]!, 30));
});

test("Azure health proves only the fixed subscription identity and never returns OAuth or client secrets", async () => {
  const token = "fake-ARM-OAuth-token-must-never-be-returned";
  const seen: string[] = [];
  const fakeFetch: typeof fetch = async (url) => {
    const text = String(url); seen.push(text);
    return text.includes("login.microsoftonline.com") ? new Response(JSON.stringify({ access_token: token })) : new Response(JSON.stringify({ subscriptionId: credential.subscriptionId, state: "Enabled" }));
  };
  const result = await azureCredentialHealth(credential, fakeFetch);
  assert.equal(result.ready, true);
  assert.equal(JSON.stringify(result).includes(token), false);
  assert.equal(JSON.stringify(result).includes(SECRET), false);
  assert.equal(seen[1], `https://management.azure.com/subscriptions/${credential.subscriptionId}?api-version=2022-12-01`);
  const failed = await azureCredentialHealth(credential, async () => { throw new Error(SECRET); });
  assert.equal(failed.ready, false);
  assert.equal(JSON.stringify(failed).includes(SECRET), false);
  const wrong = await azureCredentialHealth(credential, async (url) => String(url).includes("login.microsoftonline.com") ? new Response(JSON.stringify({ access_token: token })) : new Response(JSON.stringify({ subscriptionId: "another-subscription", state: "Enabled" })));
  assert.equal(wrong.ready, false);
});
