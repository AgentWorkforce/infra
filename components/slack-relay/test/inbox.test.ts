import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { once } from "node:events";
import { createServer } from "node:http";
import { serve } from "../src/main.ts";
import { test } from "node:test";
import { setImmediate as tick } from "node:timers/promises";
import { requireInboxAbsent, SlackInbox } from "../src/inbox.ts";
import { DeterministicOrchestrator } from "../src/orchestrator.ts";
import { Router } from "../src/router.ts";
import { Ledger } from "../src/ledger.ts";
import { SocketModeClient, type SlackEventEnvelope, type SlackWeb } from "../src/slack.ts";

const config = { keyHex: "af".repeat(32), bot: "UB", team: "T1", allowDms: true };
const msg = { type: "event_callback", team_id: "T1", event_id: "Ev1",
  event: { type: "message", channel_type: "im", channel: "D", user: "U", ts: "1.2", text: "synthetic DM" } };
const base = { ...config, allowed: new Set<string>(), log: () => {}, handle: async () => {} };

for (const phase of ["queued", "started"]) test("abrupt exit with " + phase + " delivery", async t => {
  const dir = mkdtempSync(join(tmpdir(), "slack-inbox-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const file = join(dir,"ledger.sqlite");
  const child = spawnSync(process.execPath, ["--input-type=module", "-e", `
    import { Ledger } from "${new URL("../src/ledger.ts", import.meta.url)}";
    import { SlackInbox } from "${new URL("../src/inbox.ts", import.meta.url)}";
    const db = new Ledger(${JSON.stringify(file)}).db;
    db.exec("CREATE TABLE transport (id TEXT)");
    const inbox = new SlackInbox({ ...${JSON.stringify(config)}, db, allowed: new Set(), log() {},
      async handle(p) {
        db.prepare("INSERT INTO transport VALUES(?)").run(p.event_id);
        process.exit(76);
      }
    });
    inbox.start();
    inbox.accept(${JSON.stringify(msg)});
    inbox.accept(${JSON.stringify({ ...msg, event_id: "Ev2", event: { ...msg.event, ts: "2.3" } })});
    if ("${phase}" === "queued") process.exit(75);
  `], { encoding: "utf8" });
  assert.equal(child.status, phase === "queued" ? 75 : 76, child.stderr);
  const ledger = new Ledger(file);
  t.after(() => ledger.close());
  const { db } = ledger;
  assert.throws(() => requireInboxAbsent(db), /requires durable/);
  assert.throws(() => new SlackInbox({ ...base, db, team: "other" }), /identity/);
  assert.throws(() => new SlackInbox({ ...base, db, keyHex: "00".repeat(32) }), /identity/);
  const inbox = new SlackInbox({ ...base, db, handle: async p => {
    assert.equal(p.event?.text, msg.event.text);
    db.prepare("INSERT INTO transport VALUES(?)").run(p.event_id!);
  } });
  await tick();
  assert.equal(inbox.ready(), false);
  assert.equal(db.prepare("SELECT state FROM slack_inbox WHERE event_id='Ev1'").get()?.state, phase);
  inbox.start();
  inbox.accept(msg);
  await tick();
  inbox.accept(msg);
  await tick();
  assert.deepEqual(db.prepare("SELECT id FROM transport ORDER BY rowid").all().map(r => r.id), ["Ev1", "Ev2"]);
  assert.equal(inbox.ready(), phase === "queued");
  assert.deepEqual(db.prepare("SELECT state FROM slack_inbox ORDER BY seq").all().map(r => r.state),
    [phase === "queued" ? "handled" : "held", "handled"]);
  assert.equal(db.prepare("SELECT body FROM slack_inbox WHERE event_id='Ev2'").get()?.body, null);
});

test("Socket ACK follows commit, retry is idempotent and storage failure withholds ACK", async t => {
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const { db } = ledger;
  let attempts = 0;
  const logs: string[] = [];
  const inbox = new SlackInbox({ ...base, db, log: line => logs.push(line), handle: async () => {
    attempts++;
    throw new Error(msg.event.text);
  } });
  const acks: string[] = [];
  let socket!: Fake;
  class Fake {
    constructor() { socket = this; }
    onmessage!: (message: { data: string }) => void;
    send(reply: string) {
      assert.ok(!db.isTransaction);
      const row = db.prepare("SELECT body FROM slack_inbox WHERE event_id='Ev1'").get()!;
      assert.ok(!Buffer.from(row.body as Uint8Array).includes(msg.event.text));
      acks.push(JSON.parse(reply).envelope_id);
    }
    receive(id: string, payload: SlackEventEnvelope) {
      this.onmessage({ data: JSON.stringify({ type: "events_api", envelope_id: id, payload }) });
    }
  }
  const old = globalThis.WebSocket;
  t.after(() => { globalThis.WebSocket = old; });
  globalThis.WebSocket = Fake as unknown as typeof WebSocket;
  const client = new SocketModeClient({ web: { openSocketUrl: async () => "mock" } as unknown as SlackWeb,
    onConnected: () => inbox.start(),
    appToken: "fixture", onEnvelope: () => assert.fail("legacy path"), beforeAck: p => inbox.accept(p) });
  await client.start();
  socket.receive("a", msg);
  socket.receive("b", msg);
  await tick();
  assert.equal(attempts, 0);
  socket.onmessage({ data: JSON.stringify({ type: "hello" }) });
  await tick();
  socket.receive("c", msg);
  socket.receive("bad-team", { ...msg, team_id: "other" });
  socket.receive("missing", { ...msg, event_id: undefined });
  db.exec("BEGIN");
  socket.receive("uncommitted", msg);
  db.exec("ROLLBACK");
  db.exec("PRAGMA query_only=ON");
  socket.receive("storage-failure", { ...msg, event_id: "Ev3" });
  await tick();
  assert.deepEqual(acks, ["a", "b", "c"]);
  assert.equal(attempts, 1);
  assert.equal(inbox.ready(), false);
  assert.equal(db.prepare("SELECT state FROM slack_inbox").get()?.state, "held");
  assert.ok(!logs.join("").includes(msg.event.text));
});

test("allowed channels only, no DMs or bot messages, aging and corrupted queues fail readiness", async t => {
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const { db } = ledger;
  requireInboxAbsent(db);
  const inbox = new SlackInbox({ ...base, db, allowDms: false, allowed: new Set(["C"]),
    handle: async () => assert.fail("no effect expected") });
  inbox.start();
  inbox.accept(msg);
  const event = { ...msg.event, channel_type: "channel", channel: "C" };
  for (const patch of [{ channel: "D" }, { user: "UB" }, { bot_id: "B" }, { hidden: true }, { subtype: "edit" }]) {
    inbox.accept({ ...msg, event: { ...event, ...patch } });
  }
  assert.equal(db.prepare("SELECT count(*) n FROM slack_inbox").get()?.n, 0);
  inbox.accept({ ...msg, event });
  assert.ok(inbox.ready());
  db.exec("UPDATE slack_inbox SET received=0");
  assert.equal(inbox.ready(), false);
  db.exec("UPDATE slack_inbox SET body=zeroblob(80)");
  await tick();
  assert.equal(db.prepare("SELECT state FROM slack_inbox").get()?.state, "queued");
  assert.throws(() => inbox.accept({ ...msg, event }));
});

test("failed health bind leaves pending deliveries untouched", async t => {
  const blocker = createServer();
  t.after(() => blocker.close());
  await once(blocker.listen(0), "listening");
  const address = blocker.address();
  assert.ok(address && typeof address !== "string");
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const { db } = ledger;
  let effects = 0;
  const inbox = new SlackInbox({ ...base, db, handle: async () => { effects++; } });
  inbox.accept(msg);
  await assert.rejects(serve(address.port, { ready: () => inbox.ready() }, async () => inbox.start()),
    { code: "EADDRINUSE" });
  await tick();
  assert.equal(effects, 0);
  assert.equal(db.prepare("SELECT state FROM slack_inbox").get()?.state, "queued");
  assert.equal(inbox.ready(), false);
});

test("failed mention before thread creation blocks its replies while unrelated messages progress", async t => {
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const { db } = ledger;
  const handled: string[] = [];
  const inbox = new SlackInbox({ ...base, db, handle: async p => {
    handled.push(p.event_id!);
    if (p.event_id === "Ev1") throw new Error("channel lookup failed");
  } });
  const event = { ...msg.event, channel_type: "channel", channel: "C" };
  inbox.start();
  inbox.accept({ ...msg, event: { ...event, type: "app_mention" } });
  inbox.accept({ ...msg, event_id: "reply", event: { ...event, thread_ts: event.ts, ts: "2.2" } });
  inbox.accept({ ...msg, event_id: "other", event: { ...event, ts: "3.3" } });
  await tick();
  assert.deepEqual(handled, ["Ev1", "other"]);
  assert.deepEqual(db.prepare("SELECT state FROM slack_inbox ORDER BY seq").all().map(r => r.state),
    ["held", "queued", "handled"]);
  assert.ok(db.prepare("SELECT body FROM slack_inbox WHERE event_id='reply'").get()?.body);
});

test("lost relay response retains inbound record and never solicits a resend", async t => {
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const committed: string[] = [];
  const posts: string[] = [];
  const router = new Router({
    ledger, durableInbox: true, ackReaction: "", retryDelaysMs: [1],
    relay: {
      send: async (_channel, _body, opts) => {
        committed.push(opts!.idempotencyKey!);
        throw new Error("response lost");
      },
      reply: async () => assert.fail("unexpected reply"),
    },
    slack: { postMessage: async p => { posts.push(p.text); return {}; } },
    orchestrator: new DeterministicOrchestrator(), channel: "slack", selfName: "router",
  });
  const inbound = { ...msg.event, team: "T1", threadTs: msg.event.ts, kind: "dm" as const };
  const inbox = new SlackInbox({ ...base, db: ledger.db, handle: async () => { await router.fromSlack(inbound); } });
  inbox.start();
  inbox.accept(msg);
  await tick();
  inbox.accept(msg);
  await tick();
  assert.deepEqual(committed, ["slack:T1:D:1.2"]);
  assert.deepEqual(posts, []);
  assert.equal(ledger.db.prepare("SELECT state FROM slack_inbox").get()?.state, "held");
  assert.equal(ledger.recordInbound(inbound), null);
});
