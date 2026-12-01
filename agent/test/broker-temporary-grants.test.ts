import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test, type TestContext } from "node:test";
import { verifyAudit, type AuditLine } from "../broker/src/audit.ts";
import { Broker, type Reply } from "../broker/src/broker.ts";
import { defaultDeliverer } from "../broker/src/deliver.ts";
import { delegationConfigProblems, type Allowlist, type CredentialRequest } from "../broker/src/policy.ts";
import { dmChannelId, type RelayAgent, type RelayApi, type RelayMessage } from "../broker/src/relay.ts";
import type { StsClient } from "../broker/src/sts.ts";
import { fullOwnerDelegateProblems, grantExpiry, recordGrantActivations, sha256, type FullOwnerDelegate } from "../broker/src/temporary-grants.ts";

const shipped = JSON.parse(readFileSync(new URL("../broker/allowlist.json", import.meta.url), "utf8")) as Allowlist;
const renewal = shipped.runTagRenewal!;
const skipId = "301000000000000001";
const full = { grantId: "full-owner-test-v1", grantedBy: "khaliq-gant", agent: "skip", agentIdSha256: sha256(skipId) };
const sessionsAccount = "111122223333";
const otherAccount = "111122224444";
const sessionsRole = `arn:aws:iam::${sessionsAccount}:role/${renewal.roleName}`;
const activated = new Date("2026-11-30T12:00:00Z");
const expires = new Date("2026-12-07T12:00:00Z");
const workspaceId = "rw_test0001";
const brokerName = "layered-infra-ops";
const mkAgent = (name: string, id: string, type = "agent"): RelayAgent => ({ name, id, type, workspaceId });
const owner = mkAgent("khaliq-gant", "301000000000000002", "human");
const watcher = mkAgent(renewal.requester, "301000000000000003");
const skip = mkAgent(full.agent, skipId);
const other = mkAgent("other-agent", "301000000000000004");
const brokerIdentity = mkAgent(brokerName, "301000000000000005");

test("shipped Skip grant is valid and independent of existing delegations", () => {
  assert.equal(shipped.fullOwnerDelegate?.agent, "skip");
  assert.deepEqual(fullOwnerDelegateProblems(shipped), []);
  assert.deepEqual(delegationConfigProblems(shipped), []);
});

function setup(t: TestContext, fullOwnerDelegate: FullOwnerDelegate = full) {
  const dir = mkdtempSync(join(tmpdir(), "broker-temporary-grants-"));
  t.after(() => rmSync(dir, { force: true, recursive: true }));
  const allowlist: Allowlist = {
    ...shipped,
    accounts: {
      [sessionsAccount]: { label: renewal.accountLabel, tier: "prod", regions: [renewal.region], roles: { elevated: sessionsRole } },
      [otherAccount]: { label: "unrelated-fixture", tier: "prod", regions: [renewal.region], roles: { elevated: `arn:aws:iam::${otherAccount}:role/test-read` } },
    },
    fullOwnerDelegate,
    runTagRenewal: { ...renewal, priorRequestIdSha256: sha256("cb-000000000001") },
  };
  let clock = new Date(activated);
  let sequence = 0;
  let messages = 100000;
  const calls: Parameters<StsClient["assumeRole"]>[0][] = [];
  const broker = new Broker({
    allowlist,
    stateDir: join(dir, "state"),
    now: () => clock,
    newId: () => `cb-${(++sequence).toString(16).padStart(12, "0")}`,
    newNamespaceSuffix: () => "0a1b2c3d",
    grantActivation: () => activated.getTime(),
    deliverer: defaultDeliverer(join(dir, "creds")),
    sts: { async assumeRole(input) {
      calls.push(input);
      return {
        accessKeyId: "ASIATEST",
        secretAccessKey: "s".repeat(40),
        sessionToken: "t".repeat(300),
        expiration: new Date(clock.getTime() + input.durationSeconds * 1000).toISOString(),
      };
    } },
  });
  function relay(sender: RelayAgent, text: string): [RelayApi, string, string] {
    const id = String(++messages);
    const message: RelayMessage = {
      id,
      agentId: sender.id,
      agentName: sender.name,
      principalId: sender.principalId,
      text,
      channelId: dmChannelId(workspaceId, sender.id, brokerIdentity.id),
      createdAt: clock.toISOString(),
    };
    return [{
      async message(requested) { return requested === id ? message : undefined; },
      async agentByName(name) { return [sender, brokerIdentity].find((p) => p.name === name); },
    }, id, brokerName];
  }
  return {
    broker, calls,
    now: (date: Date) => { clock = date; },
    request: (sender: RelayAgent, req: CredentialRequest) => broker.requestViaRelay(...relay(sender, JSON.stringify(req))),
    approve: (sender: RelayAgent, r: Reply) => broker.decideViaRelay(...relay(sender, `approve ${r.requestId} ${r.policyDigest}`)),
    audit: () => readFileSync(broker.auditPath, "utf8").trim().split("\n").map((s) => JSON.parse(s) as AuditLine),
  };
}

function watcherRequest(): CredentialRequest {
  const queue = `arn:aws:sqs:us-east-1:${sessionsAccount}:test-session-events`;
  const logGroup = `arn:aws:logs:us-east-1:${sessionsAccount}:log-group:/aws/lambda/test-indexer`;
  const { publicKey } = generateKeyPairSync("x25519");
  return {
    account: sessionsAccount, runTag: renewal.runTag, scope: "account", regions: [renewal.region],
    durationMinutes: 60, actions: renewal.actions,
    purpose: "measure sessions indexer latency with read-only monitoring",
    resources: [queue, `${queue}-dlq`, logGroup, `${logGroup}:*`],
    delivery: { kind: "encrypted", publicKey: publicKey.export({ type: "spki", format: "der" }).subarray(-32).toString("base64") },
  };
}

test("renews exactly the owner-approved issuance in verified Relay mode", async (t) => {
  const { request, approve, calls, now, broker } = setup(t);
  const original = watcherRequest();
  const pending = await request(watcher, original);
  assert.equal(pending.outcome, "pending-approval");
  assert.equal((await approve(owner, pending)).outcome, "issued");

  const fresh = { ...watcherRequest(), actions: original.actions.slice().reverse(), resources: original.resources!.slice().reverse() };
  const renewed = await request(watcher, fresh);
  assert.equal(renewed.outcome, "issued", renewed.reasons.join(", "));
  assert.equal(calls[1]!.roleArn, sessionsRole);
  assert.equal(calls[1]!.durationSeconds, 3600);
  assert.deepEqual(calls[1]!.policy.Statement.slice(0, -1), calls[0]!.policy.Statement);
  assert.deepEqual(calls[1]!.policy.Statement.at(-1), {
    Sid: "DenyAfterRenewalExpiry", Effect: "Deny", Action: ["*"], Resource: "*",
    Condition: { DateGreaterThanEquals: { "aws:CurrentTime": "2026-12-07T12:00:00Z" } },
  });

  for (const variant of [
    { runTag: "different-run" },
    { account: otherAccount },
    { actions: [...original.actions, "sqs:ReceiveMessage"] },
    { actions: [...original.actions, "sqs:SendMessage"] },
    { actions: [...original.actions, "logs:FilterLogEvents"] },
    { actions: original.actions.slice(1) },
    { resources: [...original.resources!, original.resources![0]!.replace(/events$/, "unrelated")] },
    { durationMinutes: 59 },
    { regions: undefined },
  ]) assert.equal((await request(watcher, { ...fresh, ...variant })).outcome, "pending-approval", JSON.stringify(variant));
  assert.equal((await request(other, fresh)).outcome, "pending-approval");
  assert.equal((await request({ ...watcher, id: other.id }, fresh)).outcome, "pending-approval");
  assert.equal((await broker.request(fresh, { name: watcher.name, agentId: watcher.id, address: watcher.name, kind: "agent" })).outcome, "pending-approval");
  now(expires);
  assert.equal((await request(watcher, fresh)).outcome, "pending-approval");
  assert.equal(calls.length, 2);
  assert.deepEqual(verifyAudit(broker.auditPath), []);
});

function ownerTierRequest(over: Partial<CredentialRequest> = {}): CredentialRequest {
  return {
    account: otherAccount, purpose: "approve an owner-tier request for the test fixture",
    actions: ["secretsmanager:DeleteSecret"], scope: "account", runTag: "test-owner-delegate",
    resources: [`arn:aws:secretsmanager:us-east-1:${otherAccount}:secret:test-fixture-AbC123`], regions: ["us-east-1"],
    durationMinutes: 15, delivery: { kind: "file" }, delegate: full.agent, involvedAgentIds: [], ...over,
  };
}

test("full owner grant counts only the pinned identity and records the approval", async (t) => {
  const { request, approve, calls, audit, broker } = setup(t);
  const pending = await request(other, ownerTierRequest());
  assert.equal(pending.outcome, "pending-approval");
  assert.equal(pending.approver, full.agent);
  assert.match(pending.approvalPrompt!, /ask khaliq-gant to decide/);
  const namesake = mkAgent(skip.name, "301000000000000006");
  assert.equal((await approve(namesake, pending)).outcome, "error");
  const approved = await approve({ ...skip, name: "renamed-skip" }, pending);
  assert.equal(approved.outcome, "issued", approved.reasons.join(", "));
  assert.ok(approved.ownerNotice);
  assert.ok(!approved.ownerNotice.includes(skip.id));
  assert.equal(calls.length, 1);
  assert.deepEqual(audit().find((event) => event.kind === "approved")?.ownerDelegation, {
    agentId: skip.id, grantedBy: owner.name, expiresAt: expires.toISOString(), source: "allowlist",
  });
  assert.deepEqual(verifyAudit(broker.auditPath), []);
});

test("Skip is excluded when filing, building or coordinating a request and the owner can decide it", async (t) => {
  const { request, approve, now, calls } = setup(t);
  for (const [sender, involvedAgentIds] of [
    [{ ...skip, name: "renamed-skip" }, []],
    [other, [skip.id]],
    [other, undefined],
  ] as const) {
    const pending = await request(sender, ownerTierRequest({ involvedAgentIds: involvedAgentIds && [...involvedAgentIds] }));
    assert.equal(pending.approver, owner.name);
    assert.equal((await approve(skip, pending)).outcome, "error");
    assert.equal((await approve(owner, pending)).outcome, "issued");
  }
  now(expires);
  const pending = await request(other, ownerTierRequest({ delegate: undefined }));
  assert.equal((await approve(skip, pending)).outcome, "error");
  assert.equal((await approve(owner, pending)).outcome, "issued");
  assert.equal(calls.length, 4);
});

test("a full owner principal pin follows a rotation and refuses a namesake, legacy fallback and another workspace", async (t) => {
  const principalId = "prn_801000000000000001";
  const requester = { ...other, principalId: "prn_801000000000000002" };
  for (const agentIdSha256 of [full.agentIdSha256, undefined]) {
    const grant = { ...full, agentIdSha256, principalIdSha256: sha256(principalId) };
    const { request, approve, calls, audit } = setup(t, grant);
    const pending = await request(requester, ownerTierRequest());
    assert.equal(pending.approver, full.agent);
    const rotated = { ...skip, id: "301000000000000006", principalId };
    for (const namesake of [
      { ...rotated, principalId: "prn_801000000000000003" },
      { ...skip, principalId: "prn_801000000000000003" },
      skip,
    ]) assert.equal((await approve(namesake, pending)).outcome, "error");
    const crossWorkspace = await approve({ ...rotated, workspaceId: "rw_test0002" }, pending);
    assert.match(crossWorkspace.reasons.join(" "), /isn't in the broker's Relay workspace/);
    const approved = await approve(rotated, pending);
    assert.equal(approved.outcome, "issued", approved.reasons.join(", "));
    assert.equal(calls.length, 1);
    assert.equal(audit().find((event) => event.kind === "approved")?.ownerDelegation?.agentId, rotated.id);
  }
});

test("a principal-pinned full owner cannot self-approve across names or agent ids", async (t) => {
  const principalId = "prn_801000000000000004";
  const delegate = { ...skip, principalId };
  const { request, approve, calls } = setup(t, { ...full, principalIdSha256: sha256(principalId) });
  const alias = { ...other, principalId };
  const pending = await request(alias, ownerTierRequest());
  assert.equal(pending.approver, owner.name);
  assert.match((await approve(delegate, pending)).reasons.join(" "), /cannot approve its own request/);
  const legacy = await request(other, ownerTierRequest());
  assert.equal(legacy.approver, owner.name);
  assert.match((await approve(delegate, legacy)).reasons.join(" "), /requester's stable principal must be verified/);
  const involved = await request({ ...other, principalId: "prn_801000000000000005" }, ownerTierRequest({ involvedAgentIds: [delegate.id] }));
  assert.match((await approve(delegate, involved)).reasons.join(" "), /built or coordinated/);
  assert.equal(calls.length, 0);
});

test("a dormant agent-id pin does not create a self-approval conflict on a principal pin", async (t) => {
  const principalId = "prn_801000000000000041";
  const { request, approve } = setup(t, { ...full, principalIdSha256: sha256(principalId) });
  const requester = { ...other, id: skip.id, principalId: "prn_801000000000000042" };
  const pending = await request(requester, ownerTierRequest());
  assert.equal(pending.approver, skip.name);
  const rotated = { ...skip, id: "301000000000000041", principalId };
  const approved = await approve(rotated, pending);
  assert.equal(approved.outcome, "issued", approved.reasons.join(" "));
});

test("unresolved historical participants route principal-pinned approvals to the owner", async (t) => {
  const principalId = "prn_801000000000000007";
  const earlierRegistration = "301000000000000008";
  const rotated = { ...skip, id: "301000000000000009", principalId };
  const requester = { ...other, principalId: "prn_801000000000000010" };
  const declared = ownerTierRequest({ involvedAgentIds: [earlierRegistration] });
  for (const agentIdSha256 of [full.agentIdSha256, undefined]) {
    const { request, approve, calls } = setup(t, { ...full, agentIdSha256, principalIdSha256: sha256(principalId) });
    const pending = await request(requester, declared);
    assert.equal(pending.approver, owner.name);
    const denied = await approve(rotated, pending);
    assert.equal(denied.outcome, "error");
    assert.match(denied.reasons.join(" "), /cannot verify the declared builders and coordinators/);
    assert.equal(calls.length, 0);
    assert.equal((await approve(owner, pending)).outcome, "issued");
  }
  const legacy = setup(t);
  const pending = await legacy.request(other, declared);
  assert.equal(pending.approver, full.agent);
  assert.equal((await legacy.approve(skip, pending)).outcome, "issued");
});

test("full owner pin validation accepts a principal-only pin and rejects missing or malformed pins", () => {
  const problems = (grant: FullOwnerDelegate) => fullOwnerDelegateProblems({ ...shipped, fullOwnerDelegate: grant });
  const principalIdSha256 = sha256("prn_801000000000000006");
  assert.deepEqual(problems({ ...full, agentIdSha256: undefined, principalIdSha256 }), []);
  for (const fields of [
    { agentIdSha256: undefined },
    { principalIdSha256: "" },
    { agentIdSha256: "malformed", principalIdSha256 },
  ]) assert.deepEqual(problems({ ...full, ...fields }), ["invalid full owner delegate grant"]);
});

test("grant activation is fixed across reinstalls and absent on a replacement host", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "broker-grant-activation-"));
  t.after(() => rmSync(dir, { force: true, recursive: true }));
  const current = { ...shipped, fullOwnerDelegate: full };
  const prior = { ...shipped, runTagRenewal: undefined, fullOwnerDelegate: undefined };
  const read = (where: string, id: string) => Date.parse(readFileSync(join(where, id), "utf8").trim());
  const active = join(dir, "active");
  recordGrantActivations(active, current, prior, activated);
  recordGrantActivations(active, current, prior, expires);
  assert.equal(read(active, renewal.grantId), activated.getTime());
  assert.equal(read(active, full.grantId), activated.getTime());
  const load = (id: string) => read(active, id);
  assert.equal(grantExpiry(full, current, load, new Date(expires.getTime() - 1))?.getTime(), expires.getTime());
  assert.equal(grantExpiry(full, current, load, expires), undefined);
  assert.equal(grantExpiry(full, current, () => undefined, activated), undefined);
  const replacement = join(dir, "replacement");
  recordGrantActivations(replacement, current, undefined, activated);
  recordGrantActivations(replacement, current, prior, expires);
  assert.ok(Number.isNaN(read(replacement, full.grantId)));
  assert.deepEqual(fullOwnerDelegateProblems(current), []);
  assert.deepEqual(delegationConfigProblems(current), []);
});
