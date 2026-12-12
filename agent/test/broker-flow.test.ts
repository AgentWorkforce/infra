/**
 * The broker end to end with a fake STS and real file delivery: issue,
 * approval (digest-bound, single use, humans only), run-tag ownership, the
 * audit chain, sweep, and that no credential reaches a reply or the audit log.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, statSync, existsSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { appendAudit, verifyAudit } from "../broker/src/audit.ts";
import { Broker, withLock } from "../broker/src/broker.ts";
import { defaultDeliverer, onePasswordTemplate, type Deliverer, type OpRunner } from "../broker/src/deliver.ts";
import type { Allowlist, CredentialRequest, Principal } from "../broker/src/policy.ts";
import { assumeRoleArgs, type AssumeInput, type StsClient } from "../broker/src/sts.ts";

const base = JSON.parse(readFileSync(new URL("../broker/allowlist.json", import.meta.url), "utf8")) as Allowlist;
const SANDBOX = "805532413586";
const allowlist: Allowlist = {
  ...base,
  accounts: { ...base.accounts, "111122223333": { label: "prod-test", tier: "prod", roles: { elevated: "arn:aws:iam::111122223333:role/agent-broker-elevated" } } },
};
const SECRET = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYFAKEFAKEKEY";
const TOKEN = "IQoJb3JpZ2luX2VjEFAKE" + "x".repeat(300);
const requester: Principal = { name: "tersemigrationgrok", address: "tersemigrationgrok@linuyc-desktop", kind: "agent" };
const khaliq: Principal = { name: "khaliq-gant", address: "khaliq-gant@finn-mac-mini", kind: "human" };

function setup(start = new Date("2026-11-14T12:00:00Z"), over: { sts?: StsClient; deliverer?: (base: Deliverer) => Deliverer } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "broker-test-"));
  const calls: AssumeInput[] = [];
  let clock = start;
  let n = 0;
  const sts: StsClient = over.sts ?? {
    async assumeRole(input) {
      calls.push(input);
      return { accessKeyId: `ASIAFAKE${calls.length}`, secretAccessKey: SECRET, sessionToken: TOKEN, expiration: new Date(clock.getTime() + input.durationSeconds * 1000).toISOString() };
    },
  };
  const base = defaultDeliverer(join(dir, "creds"));
  const broker = new Broker({ allowlist, stateDir: join(dir, "state"), sts, deliverer: over.deliverer ? over.deliverer(base) : base, now: () => clock, newId: () => `cb-${(++n).toString(16).padStart(12, "0")}`, newNamespaceSuffix: () => "0a1b2c3d" });
  return { dir, broker, calls, tick: (min: number) => (clock = new Date(clock.getTime() + min * 60_000)) };
}

const req = (over: Partial<CredentialRequest> = {}): CredentialRequest => ({
  account: SANDBOX,
  purpose: "migration soak test queue",
  actions: ["sqs:CreateQueue", "sqs:SendMessage"],
  durationMinutes: 15,
  runTag: "terse-mig-42",
  delivery: { kind: "file" },
  ...over,
});

function noSecrets(text: string, where: string) {
  assert.ok(!text.includes(SECRET), `${where} holds the secret key`);
  assert.ok(!text.includes(TOKEN.slice(0, 30)), `${where} holds the session token`);
}

test("auto issue: STS gets the agent's name, tags and session policy; creds go to a 0600 file; the reply has none", async () => {
  const { broker, calls } = setup();
  const r = await broker.request(req(), requester, "msg-1");
  assert.equal(r.outcome, "issued", r.reasons.join("; "));
  assert.equal(calls.length, 1);
  const c = calls[0]!;
  assert.equal(c.roleArn, `arn:aws:iam::${SANDBOX}:role/agent-broker-sandbox-scoped`);
  assert.equal(c.sessionName, "tersemigrationgrok");
  assert.equal(c.sourceIdentity, "tersemigrationgrok");
  assert.equal(c.durationSeconds, 900);
  assert.deepEqual(c.tags, { "broker-request-id": r.requestId, "agent-run": "terse-mig-42", "agent-ns": "terse-mig-42-0a1b2c3d", agent: "tersemigrationgrok" });
  assert.equal(r.namespace, "terse-mig-42-0a1b2c3d", "the reply tells the agent how to name what it creates");
  assert.equal(r.delivery!.kind, "file");
  assert.equal(statSync(r.delivery!.ref).mode & 0o777, 0o600);
  const file = JSON.parse(readFileSync(r.delivery!.ref, "utf8")) as Record<string, unknown>;
  assert.equal(file.Version, 1);
  assert.equal(file.SecretAccessKey, SECRET);
  noSecrets(JSON.stringify(r), "reply");
  noSecrets(readFileSync(broker.auditPath, "utf8"), "audit log");
  assert.deepEqual(verifyAudit(broker.auditPath), []);
  const kinds = readFileSync(broker.auditPath, "utf8").trim().split("\n").map((l) => (JSON.parse(l) as { kind: string }).kind);
  assert.deepEqual(kinds, ["requested", "issued"]);
});

test("denied requests are audited and never reach STS", async () => {
  const { broker, calls } = setup();
  const r = await broker.request(req({ actions: ["sts:AssumeRole"] }), requester);
  assert.equal(r.outcome, "denied");
  assert.equal(calls.length, 0);
  assert.match(readFileSync(broker.auditPath, "utf8"), /"kind":"denied"/);
});

test("a run tag stays its first owner's: another agent's request for it needs approval (refused here: no elevated role)", async () => {
  const { broker } = setup();
  assert.equal((await broker.request(req(), requester)).outcome, "issued");
  const other: Principal = { name: "other-agent", address: "other-agent@linuyc-desktop", kind: "agent" };
  const r = await broker.request(req(), other);
  assert.equal(r.outcome, "denied", "the sandbox has no approval-tier role, so it is refused rather than parked");
  assert.match(r.reasons.join("; "), /belongs to tersemigrationgrok/);
});

test("approval: prompt names the digest; agents, wrong digests and late approvals are rejected; single use", async () => {
  const { broker, calls, tick } = setup();
  const r = await broker.request(req({ account: "111122223333", actions: ["sqs:SendMessage"] }), requester, "msg-7");
  assert.equal(r.outcome, "pending-approval");
  assert.match(r.approvalPrompt!, new RegExp(`approve ${r.requestId} ${r.policyDigest!.slice(0, 16)}`));
  assert.equal(calls.length, 0);

  const impostor: Principal = { name: "khaliq-gant", address: "khaliq-gant@linuyc-desktop", kind: "agent" };
  assert.match((await broker.approve(r.requestId, r.policyDigest!, impostor)).reasons[0]!, /not an approver/);
  assert.match((await broker.approve(r.requestId, r.policyDigest!, requester)).reasons[0]!, /not an approver/);
  assert.match((await broker.approve(r.requestId, "deadbeefdeadbeef", khaliq)).reasons[0]!, /digest does not match/);
  assert.match((await broker.approve(r.requestId, r.policyDigest!.slice(0, 6), khaliq)).reasons[0]!, /digest does not match/);
  assert.equal(calls.length, 0);

  tick(5);
  const ok = await broker.approve(r.requestId, r.policyDigest!.slice(0, 16), khaliq, "msg-8");
  assert.equal(ok.outcome, "issued", ok.reasons.join("; "));
  assert.equal(calls[0]!.roleArn, "arn:aws:iam::111122223333:role/agent-broker-elevated");
  assert.match(ok.reasons.join("; "), /approved by khaliq-gant/);
  assert.equal((await broker.approve(r.requestId, r.policyDigest!, khaliq)).outcome, "error", "single use");
  assert.equal(calls.length, 1);

  const late = await broker.request(req({ account: "111122223333", actions: ["sqs:SendMessage"], runTag: "terse-mig-43" }), requester);
  tick(31);
  assert.match((await broker.approve(late.requestId, late.policyDigest!, khaliq)).reasons[0]!, /approval window/);
  const log = readFileSync(broker.auditPath, "utf8");
  assert.match(log, /"kind":"approval-rejected"/);
  assert.match(log, /"kind":"approved".*"approver":\{"name":"khaliq-gant"/);
  assert.deepEqual(verifyAudit(broker.auditPath), []);
});

test("an approval never outlives a policy change: re-decided against the allowlist at approval time", async () => {
  const { broker } = setup();
  const r = await broker.request(req({ account: "111122223333", actions: ["sqs:SendMessage"] }), requester);
  delete (broker.deps.allowlist.accounts as Record<string, unknown>)["111122223333"];
  const res = await broker.approve(r.requestId, r.policyDigest!, khaliq);
  assert.equal(res.outcome, "error");
  assert.match(res.reasons[0]!, /allowlist now refuses/);
  allowlist.accounts["111122223333"] = { label: "prod-test", tier: "prod", roles: { elevated: "arn:aws:iam::111122223333:role/agent-broker-elevated" } };
});

test("refuse: by the approver or the requester, not by a third agent", async () => {
  const { broker } = setup();
  const r = await broker.request(req({ account: "111122223333", actions: ["sqs:SendMessage"] }), requester);
  assert.equal((await broker.refuse(r.requestId, { name: "x-agent", address: "x@y", kind: "agent" })).outcome, "error");
  assert.equal((await broker.refuse(r.requestId, khaliq)).outcome, "denied");
  assert.equal((await broker.approve(r.requestId, r.policyDigest!, khaliq)).outcome, "error");
});

test("sweep removes expired deliveries, and only those", async () => {
  const { broker, tick } = setup();
  const a = await broker.request(req({ durationMinutes: 15 }), requester);
  const b = await broker.request(req({ durationMinutes: 60 }), requester);
  tick(16);
  assert.equal(await broker.sweep(), 1);
  assert.ok(!existsSync(a.delivery!.ref));
  assert.ok(existsSync(b.delivery!.ref));
  assert.match(readFileSync(broker.auditPath, "utf8"), /"kind":"delivery-removed"/);
});

test("the audit chain detects an edited line", async () => {
  const { broker } = setup();
  await broker.request(req(), requester);
  await broker.request(req({ actions: ["sts:AssumeRole"] }), requester);
  const lines = readFileSync(broker.auditPath, "utf8").split("\n");
  lines[1] = lines[1]!.replace("tersemigrationgrok", "someone-else");
  writeFileSync(broker.auditPath, lines.join("\n"));
  assert.ok(verifyAudit(broker.auditPath).some((p) => /hash does not match/.test(p)));
});

test("1Password delivery: the template goes on stdin, never argv; the ref is op://vault/id", async () => {
  const seen: { args: string[]; stdin?: string }[] = [];
  const op: OpRunner = async (args, stdin) => {
    seen.push({ args, ...(stdin !== undefined ? { stdin } : {}) });
    return args[1] === "create" ? JSON.stringify({ id: "abc123xyz" }) : "";
  };
  const d = defaultDeliverer(mkdtempSync(join(tmpdir(), "broker-op-")), op);
  const creds = { accessKeyId: "ASIAFAKE", secretAccessKey: SECRET, sessionToken: TOKEN, expiration: "2026-11-14T13:00:00Z" };
  const ref = await d.deliver({ kind: "1password", vault: "agents" }, "tersemigrationgrok", "cb-000000000001", creds);
  assert.deepEqual(ref, { kind: "1password", ref: "op://agents/abc123xyz" });
  noSecrets(seen[0]!.args.join(" "), "op argv");
  assert.equal(seen[0]!.stdin, onePasswordTemplate("tersemigrationgrok", "cb-000000000001", creds));
  await d.remove(ref);
  assert.deepEqual(seen[1]!.args, ["item", "delete", "abc123xyz", "--vault", "agents"]);
});

test("the STS call: session policy and tags on argv (not secret), the broker profile, no credential", () => {
  const args = assumeRoleArgs({ roleArn: "arn:aws:iam::805532413586:role/r", sessionName: "a-b", sourceIdentity: "a-b", durationSeconds: 900, policy: { Version: "2012-10-17", Statement: [] }, tags: { "broker-request-id": "cb-1", "agent-run": "t1", agent: "a-b" } }, "aws-cred-broker");
  assert.deepEqual(args.slice(0, 4), ["sts", "assume-role", "--profile", "aws-cred-broker"]);
  assert.ok(args.includes("--source-identity"));
  assert.deepEqual(args.slice(-3), ["Key=broker-request-id,Value=cb-1", "Key=agent-run,Value=t1", "Key=agent,Value=a-b"]);
});

test("ordinary metadata is never mistaken for a credential: 40-char run tags, commit SHAs, long names", async () => {
  const { broker } = setup();
  const sha = "0123456789abcdef0123456789abcdef01234567";
  const r = await broker.request(req({ runTag: "a".repeat(40), purpose: `soak test for commit ${sha} and ${"B".repeat(48)}` }), { ...requester, name: "x".repeat(60) });
  assert.equal(r.outcome, "issued", r.reasons.join("; "));
  assert.deepEqual(verifyAudit(broker.auditPath), []);
});

test("the audit writer still refuses credential fields and the exact minted values", () => {
  const path = join(mkdtempSync(join(tmpdir(), "broker-audit-")), "audit.jsonl");
  const now = new Date();
  assert.throws(() => appendAudit(path, { kind: "issued", requestId: "cb-1", reasons: [SECRET] }, now, [SECRET, TOKEN]), /credential/);
  assert.throws(() => appendAudit(path, { kind: "issued", requestId: "cb-1", ...({ SessionToken: "x" } as object) }, now), /credential/);
  assert.doesNotThrow(() => appendAudit(path, { kind: "issued", requestId: "cb-1", reasons: ["a".repeat(64)] }, now, [SECRET, TOKEN]));
});

/** A separate process that takes the broker lock, says "held", and keeps it until killed. */
function holder(dir: string) {
  const url = new URL("../broker/src/lock.ts", import.meta.url).href;
  const code = `const { withLock } = await import(${JSON.stringify(url)});
    await withLock(${JSON.stringify(dir)}, () => new Promise(() => { console.log("held"); setInterval(() => {}, 1000); }));`;
  const p = spawn(process.execPath, ["--input-type=module", "-e", code], { stdio: ["ignore", "pipe", "inherit"] });
  const exited = new Promise<void>((resolve) => p.on("exit", () => resolve()));
  // Settles either way: "held", or the holder failing before it got there (error, exit, or 10 s).
  const held = new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("lock holder never reported held")), 10_000);
    p.stdout.on("data", (d: Buffer) => d.toString().includes("held") && (clearTimeout(timer), resolve()));
    p.on("error", (e) => (clearTimeout(timer), reject(e)));
    p.on("exit", (code) => (clearTimeout(timer), reject(new Error(`lock holder exited (${code}) before holding`))));
  });
  const kill = async () => {
    if (p.exitCode === null && p.signalCode === null) p.kill("SIGKILL");
    await exited;
  };
  return { p, held, kill };
}

test("the lock: a live holder keeps it however long it runs; when it dies (even SIGKILL) the kernel releases it", async () => {
  const dir = mkdtempSync(join(tmpdir(), "broker-lock-"));
  const h = holder(dir);
  try {
    await h.held;
    await assert.rejects(withLock(dir, async () => "stolen", 300), /locked by another run/);
  } finally {
    await h.kill(); // never leave a live holder behind, even if an assertion failed
  }
  assert.equal(await withLock(dir, async () => "ran", 5_000), "ran", "no stale lock to clean up");
  // Released after each run, and taken again straight away.
  assert.equal(await withLock(dir, async () => "again", 1_000), "again");
});

test("the run-tag claim and cleanup record are written before minting; a failed mint undoes both", async () => {
  let seenRecord = false;
  let stateDir = "";
  const failing: StsClient = {
    async assumeRole() {
      seenRecord = readdirSync(join(stateDir, "issued")).length === 1 && JSON.parse(readFileSync(join(stateDir, "run-tags.json"), "utf8"))["terse-mig-42"]?.owner === "tersemigrationgrok";
      throw new Error("sts assume-role failed: AccessDenied");
    },
  };
  const { broker } = setup(undefined, { sts: failing });
  stateDir = broker.deps.stateDir;
  const r = await broker.request(req(), requester);
  assert.equal(r.outcome, "error");
  assert.ok(seenRecord, "both were on disk while STS ran");
  assert.deepEqual(readdirSync(join(stateDir, "issued")), []);
  assert.deepEqual(JSON.parse(readFileSync(join(stateDir, "run-tags.json"), "utf8")), {}, "claim rolled back");
});

test("a delivery that fails partway is removed; if removal fails too, sweep still finds it from the planned record", async () => {
  // deliver writes the file, then throws (an op timeout after the item was created looks the same).
  const partial = (base: Deliverer): Deliverer => ({
    ...base,
    async deliver(d, agent, id, creds) {
      await base.deliver(d, agent, id, creds);
      throw new Error("timed out");
    },
  });
  const a = setup(undefined, { deliverer: partial });
  const r = await a.broker.request(req(), requester);
  assert.equal(r.outcome, "error");
  const planned = join(a.dir, "creds", "tersemigrationgrok", `${r.requestId}.json`);
  assert.ok(!existsSync(planned), "removed straight away");
  assert.deepEqual(readdirSync(join(a.broker.deps.stateDir, "issued")), []);
  noSecrets(readFileSync(a.broker.auditPath, "utf8"), "audit log");

  let removeFails = true;
  const stuck = (base: Deliverer): Deliverer => ({
    ...partial(base),
    async remove(ref) {
      if (removeFails) throw new Error("op unavailable");
      return base.remove(ref);
    },
  });
  const b = setup(undefined, { deliverer: stuck });
  const r2 = await b.broker.request(req(), requester);
  assert.equal(r2.outcome, "error");
  const path2 = join(b.dir, "creds", "tersemigrationgrok", `${r2.requestId}.json`);
  assert.ok(existsSync(path2), "still there: removal failed");
  removeFails = false;
  b.tick(17);
  assert.equal(await b.broker.sweep(), 1);
  assert.ok(!existsSync(path2), "sweep removed it from the planned record");
});

test("1Password: the planned ref is the item title, so an item whose id was never returned can still be deleted", () => {
  const d = defaultDeliverer(mkdtempSync(join(tmpdir(), "broker-op-")), async () => "");
  assert.deepEqual(d.planned({ kind: "1password", vault: "agents" }, "tersemigrationgrok", "cb-000000000001"), { kind: "1password", ref: "op://agents/aws-broker-cb-000000000001" });
});

const other: Principal = { name: "other-agent", address: "other-agent@linuyc-desktop", kind: "agent" };

test("a failed pre-mint write releases the claim: no credentials, so another agent can still take the tag", async () => {
  const { broker, calls } = setup();
  const issued = join(broker.deps.stateDir, "issued");
  chmodSync(issued, 0o500); // run-tags.json lands, the cleanup record can't
  try {
    const r = await broker.request(req(), requester);
    assert.equal(r.outcome, "error");
    assert.match(r.reasons[0]!, /could not record the issue/);
  } finally {
    chmodSync(issued, 0o700);
  }
  assert.equal(calls.length, 0, "nothing minted");
  assert.deepEqual(JSON.parse(readFileSync(join(broker.deps.stateDir, "run-tags.json"), "utf8")), {}, "claim rolled back");
  assert.equal((await broker.request(req(), other)).outcome, "issued", "the tag is free for the next agent");
});

test("a failed delivery that was cleaned up releases the claim; one that couldn't be cleaned up keeps it with the requester", async () => {
  const failing = (base: Deliverer): Deliverer => ({
    ...base,
    async deliver() {
      throw new Error("vault unavailable");
    },
  });
  const a = setup(undefined, { deliverer: failing });
  assert.equal((await a.broker.request(req(), requester)).outcome, "error");
  assert.deepEqual(JSON.parse(readFileSync(join(a.broker.deps.stateDir, "run-tags.json"), "utf8")), {});

  const stuck = (base: Deliverer): Deliverer => ({
    ...failing(base),
    async remove() {
      throw new Error("op unavailable");
    },
  });
  const b = setup(undefined, { deliverer: stuck });
  assert.equal((await b.broker.request(req(), requester)).outcome, "error");
  assert.deepEqual(JSON.parse(readFileSync(join(b.broker.deps.stateDir, "run-tags.json"), "utf8")), { "terse-mig-42": { owner: "tersemigrationgrok", namespace: "terse-mig-42-0a1b2c3d" } }, "kept: a leftover delivery may exist");
});

test("an existing claim is never released by a later failed issue", async () => {
  let fail = false;
  const sts: StsClient = {
    async assumeRole(input) {
      if (fail) throw new Error("sts assume-role failed: Throttling");
      return { accessKeyId: "ASIAFAKE1", secretAccessKey: SECRET, sessionToken: TOKEN, expiration: new Date(Date.now() + input.durationSeconds * 1000).toISOString() };
    },
  };
  const { broker } = setup(undefined, { sts });
  assert.equal((await broker.request(req(), requester)).outcome, "issued");
  fail = true;
  assert.equal((await broker.request(req(), requester)).outcome, "error");
  assert.deepEqual(JSON.parse(readFileSync(join(broker.deps.stateDir, "run-tags.json"), "utf8")), { "terse-mig-42": { owner: "tersemigrationgrok", namespace: "terse-mig-42-0a1b2c3d", delivered: true } });
});

/** A fake 1Password deliverer: the first delivery times out (an op create that may still commit), later ones succeed. */
function flakyVault() {
  const state = { failNext: true, removed: [] as string[] };
  const deliverer = (): Deliverer => ({
    planned: (_d, _a, id) => ({ kind: "1password", ref: `op://agents/aws-broker-${id}` }),
    async deliver(_d, _a, id) {
      if (state.failNext) {
        state.failNext = false;
        throw new Error("op item create timed out");
      }
      return { kind: "1password", ref: `op://agents/item${id.slice(3)}` };
    },
    async remove(ref) {
      state.removed.push(ref.ref);
    },
  });
  return { state, deliverer };
}

const claims = (b: Broker) => JSON.parse(readFileSync(join(b.deps.stateDir, "run-tags.json"), "utf8")) as Record<string, unknown>;

test("a timed-out 1Password delivery: the planned record stays and sweep releases the claim only after removing it", async () => {
  const v = flakyVault();
  const { broker, tick } = setup(undefined, { deliverer: v.deliverer });
  const r = await broker.request(req({ delivery: { kind: "1password", vault: "agents" } }), requester);
  assert.equal(r.outcome, "error");
  assert.ok(claims(broker)["terse-mig-42"], "held while a late create might still land");
  assert.equal(readdirSync(join(broker.deps.stateDir, "issued")).length, 1, "planned record kept for sweep");
  tick(17);
  assert.equal(await broker.sweep(), 1);
  assert.ok(v.state.removed.includes(`op://agents/aws-broker-${r.requestId}`), "deleted again by title after expiry");
  assert.deepEqual(claims(broker), {}, "released once nothing can hold credentials");
});

test("a successful retry makes the claim permanent: sweeping the earlier failed delivery never frees an active run", async () => {
  const v = flakyVault();
  const { broker, tick } = setup(undefined, { deliverer: v.deliverer });
  const op = { kind: "1password" as const, vault: "agents" };
  assert.equal((await broker.request(req({ delivery: op }), requester)).outcome, "error");
  const ok = await broker.request(req({ delivery: op }), requester);
  assert.equal(ok.outcome, "issued");
  tick(17);
  assert.equal(await broker.sweep(), 2);
  assert.deepEqual(claims(broker), { "terse-mig-42": { owner: "tersemigrationgrok", namespace: "terse-mig-42-0a1b2c3d", delivered: true } });
  assert.equal((await broker.request(req(), other)).outcome, "denied", "another agent still can't take the run");
});

test("the lock: processes competing after a holder is killed never run at the same time", async () => {
  const dir = mkdtempSync(join(tmpdir(), "broker-race-"));
  const log = join(dir, "log");
  writeFileSync(log, "");
  const h = holder(dir);
  try {
    await h.held;
  } catch (e) {
    await h.kill();
    throw e;
  }
  const brokerUrl = new URL("../broker/src/broker.ts", import.meta.url).href;
  const child = (id: number) =>
    new Promise<number>((resolve) => {
      const code = `
        import { appendFileSync } from "node:fs";
        const { withLock } = await import(${JSON.stringify(brokerUrl)});
        await withLock(${JSON.stringify(dir)}, async () => {
          appendFileSync(${JSON.stringify(log)}, "S${id}\\n");
          await new Promise((r) => setTimeout(r, 60));
          appendFileSync(${JSON.stringify(log)}, "E${id}\\n");
        }, 20000);`;
      const p = spawn(process.execPath, ["--input-type=module", "-e", code], { stdio: "inherit" });
      p.on("exit", (c) => resolve(c ?? 1));
    });
  const runs = [1, 2, 3, 4, 5, 6].map(child);
  await h.kill();
  const codes = await Promise.all(runs);
  assert.deepEqual(codes, [0, 0, 0, 0, 0, 0]);
  const lines = readFileSync(log, "utf8").trim().split("\n");
  assert.equal(lines.length, 12);
  for (let i = 0; i < lines.length; i += 2) {
    assert.match(lines[i]!, /^S\d$/, `entry ${i}: ${lines.join(" ")}`);
    assert.equal(lines[i + 1], `E${lines[i]!.slice(1)}`, `no overlap: ${lines.join(" ")}`);
  }
  assert.equal(await withLock(dir, async () => "free", 1_000), "free", "released after the last run");
});

test("platform role: always pending, issued only into the platform role, only on a human's approval", async () => {
  const { broker, calls } = setup();
  const platformReq = req({
    account: "500268966557", role: "platform", scope: "account", runTag: "layered-platform-1", durationMinutes: 60,
    purpose: "apply layered-agents infra/platform.run.ts (stage dev)",
    actions: ["iam:PutRolePolicy", "iam:CreatePolicyVersion", "s3:PutObject"],
    resources: ["arn:aws:iam::500268966557:role/layered-agent-deploy-relay-app-dev", "arn:aws:iam::500268966557:policy/layered-agent-host-boundary-relay-app-dev", "arn:aws:s3:::alchemy-state-layered-agents-500268966557-us-west-2-an/*"],
  });
  const r = await broker.request(platformReq, requester);
  assert.equal(r.outcome, "pending-approval", r.reasons.join("; "));
  assert.equal(r.roleArn, "arn:aws:iam::500268966557:role/agent-broker-layered-platform");
  assert.match(r.reasons.join("; "), /platform role is issued only on approval/);

  const agentApprover: Principal = { name: "skip", address: "skip@ip-10-98-0-46", kind: "agent", agentId: "a-skip" };
  assert.match((await broker.approve(r.requestId, r.policyDigest!, agentApprover)).reasons[0]!, /not an approver|platform-role request/);
  assert.equal(calls.length, 0);

  const ok = await broker.approve(r.requestId, r.policyDigest!.slice(0, 16), khaliq);
  assert.equal(ok.outcome, "issued", ok.reasons.join("; "));
  assert.equal(calls[0]!.roleArn, "arn:aws:iam::500268966557:role/agent-broker-layered-platform");

  const delegated = await broker.request({ ...platformReq, runTag: "layered-platform-2", delegate: "skip" }, requester);
  assert.equal(delegated.outcome, "denied");
  assert.match(delegated.reasons.join("; "), /only by a human approver/);
  const noRole = await broker.request({ ...platformReq, account: "111122223333", runTag: "layered-platform-3" }, requester);
  assert.equal(noRole.outcome, "denied");
  assert.match(noRole.reasons.join("; "), /no platform role configured/);
});
