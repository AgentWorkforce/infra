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
import { GateDenied, GateUnavailable } from "../src/gate.ts";
import { requestId, SlackIngest } from "../src/ingest.ts";
import { McpToolError } from "../src/mcp.ts";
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
  const replies: string[] = [];
  const posts: string[] = [];
  const router = new Router({
    ledger, durableInbox: true, ackReaction: "", retryDelaysMs: [1],
    relay: {
      send: async (_channel, _body, opts) => {
        committed.push(opts!.idempotencyKey!);
        throw new Error("response lost");
      },
      reply: async id => { replies.push(id); return { id: "response" }; },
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
  // Rehearse offline reconciliation with a verified original parent receipt.
  const parent = "verified-root";
  assert.equal(ledger.thread(inbound)?.relayParentId, null);
  assert.equal(ledger.threadByRelayParent(parent), null);
  ledger.db.exec("BEGIN IMMEDIATE");
  ledger.setRelayParent(inbound, parent);
  assert.equal(ledger.threadByRelayParent(parent)?.threadTs, inbound.threadTs);
  ledger.db.exec("UPDATE slack_inbox SET state='handled', body=NULL WHERE event_id='Ev1' AND state='held'; COMMIT");
  await router.fromSlack({ ...inbound, ts: "2.3" });
  assert.deepEqual(replies, [parent]);
  assert.equal(committed.length, 1);
});

test("durable ingest skips a final policy denial but holds an unavailable gate", async () => {
  const message = { ...msg.event, channelName: "general" };
  const brain = { callTool: async () => assert.fail("policy refusal must precede writes") };
  for (const denial of [new GateDenied("blocked"), new GateUnavailable("timeout")]) {
    const ingest = new SlackIngest({ brain, durableInbox: true, beforeWrite: async () => { throw denial; } });
    if (denial instanceof GateDenied) assert.equal(await ingest.add(message), null);
    else await assert.rejects(ingest.add(message), GateUnavailable);
  }
});

for (const outcome of ["committed", "failed", "missing", "unavailable"]) {
  test("durable append requires a final receipt: " + outcome, async t => {
    const ledger = new Ledger(":memory:");
    t.after(() => ledger.close());
    const { db } = ledger;
    const message = { ...msg.event, channelName: "general" };
    const append = requestId("append", message.channel, message.ts);
    const toolError = (code: string) => new McpToolError(JSON.stringify({ code }), "fixture");
    let writes = 0;
    let resume!: () => void;
    const paused = new Promise<void>(resolve => { resume = resolve; });
    const ingest = new SlackIngest({ durableInbox: true, pollMs: 1, commitTimeoutMs: 100,
      brain: { async callTool(tool, args) {
        if (tool === "append_page") { writes++; throw toolError("write_pending"); }
        if (args.request_id !== append) throw toolError("not_found");
        await paused;
        if (outcome === "unavailable") throw new Error("unknown tool");
        return outcome === "missing" ? {} : { request_id: append, state: outcome };
      } },
    });
    const inbox = new SlackInbox({ ...base, db, handle: async () => { await ingest.add(message); } });
    inbox.start();
    inbox.accept(msg);
    await tick();
    const row = () => db.prepare("SELECT state, body FROM slack_inbox WHERE event_id='Ev1'").get()!;
    assert.equal(row().state, "started");
    assert.ok(row().body);
    resume();
    for (let i = 0; i < 100 && row().state === "started"; i++) await new Promise(resolve => setTimeout(resolve, 5));
    assert.equal(writes, 1);
    assert.equal(row().state, outcome === "committed" ? "handled" : "held");
    assert.equal(row().body === null, outcome === "committed");
  });
}

test("a stalled MCP stream is cancelled, other threads progress and same-thread replies wait", { timeout: 6000 }, async t => {
  const { McpClient } = await import("../src/mcp.ts");
  let cancelled!: () => void;
  const closed = new Promise<void>(resolve => { cancelled = resolve; });
  const server = createServer(async (req, res) => {
    if (req.url === "/token") return void res.end(JSON.stringify({ access_token: "fixture" }));
    let data = "";
    for await (const part of req) data += part;
    const { method, id } = JSON.parse(data);
    if (method === "initialize") return void res.end(JSON.stringify({ id, result: {} }));
    if (!id) return void res.writeHead(202).end();
    res.on("close", cancelled);
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write("data: {}\n\n");
  });
  t.after(() => { server.closeAllConnections(); server.close(); });
  await once(server.listen(0, "127.0.0.1"), "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const url = "http://127.0.0.1:" + address.port;
  const client = new McpClient({ name: "fixture", url, tokenUrl: url + "/token", clientId: "fixture", clientSecret: "fixture" },
    undefined, 500);
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const { db } = ledger;
  const inbox = new SlackInbox({ ...base, db, handle: async p => {
    if (p.event_id === "Ev1") await client.callTool("append_page", {});
  } });
  inbox.start();
  inbox.accept(msg);
  inbox.accept({ ...msg, event_id: "reply", event: { ...msg.event, thread_ts: msg.event.ts, ts: "2.2" } });
  inbox.accept({ ...msg, event_id: "other", event: { ...msg.event, ts: "3.3" } });
  const states = () => db.prepare("SELECT state FROM slack_inbox ORDER BY seq").all().map(r => r.state);
  await tick();
  assert.deepEqual(states(), ["started", "queued", "handled"]);
  await closed;
  await tick();
  assert.deepEqual(states(), ["held", "queued", "handled"]);
});

test("durable ingest rejects conflicting, unrelated and nested receipts", async () => {
  const message = { ...msg.event, channelName: "general" };
  const request_id = requestId("create", message.channel, message.ts);
  const good = { request_id, state: "committed" };
  const text = (value: unknown) => [{ type: "text", text: JSON.stringify(value) }];
  for (const receipt of [
    { state: "committed" },
    { structuredContent: { state: "committed" } },
    { content: text({ state: "committed" }) },
    { ...good, request_id: "wrong" },
    { structuredContent: { ...good, request_id: "wrong" } },
    { content: text({ history: good, state: "failed" }) },
    { content: text({ history: good }) },
    { structuredContent: good, content: text({ state: "failed" }) },
    { content: [{ text: 'invalid "state":"committed"' }] },
  ]) {
    const ingest = new SlackIngest({ durableInbox: true, brain: { callTool: async () => receipt } });
    await assert.rejects(ingest.add(message));
  }
  const ingest = new SlackIngest({ durableInbox: true, brain: {
    callTool: async () => ({ structuredContent: good, content: text(good) }),
  } });
  assert.ok(await ingest.add(message));
});

test("a held ingest-only message never blocks its mention, including after restart", async t => {
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const { db } = ledger;
  const event = { ...msg.event, channel_type: "channel", channel: "C", text: "<@UB> help" };
  const seen: string[] = [];
  const opts = { ...base, db, handle: async (p: SlackEventEnvelope) => {
    seen.push(p.event_id!);
    if (p.event?.type === "message") throw new Error("ingest unavailable");
  } };
  const inbox = new SlackInbox(opts);
  inbox.start();
  inbox.accept({ ...msg, event });
  await tick();
  inbox.accept({ ...msg, event_id: "mention", event: { ...event, type: "app_mention" } });
  await tick();
  assert.deepEqual(seen, ["Ev1", "mention"]);
  const restored = new SlackInbox(opts);
  restored.accept({ ...msg, event_id: "later", event: { ...event, type: "app_mention", ts: "2.3", thread_ts: event.ts } });
  restored.start();
  await tick();
  assert.deepEqual(seen, ["Ev1", "mention", "later"]);
  assert.equal(db.prepare("SELECT state FROM slack_inbox WHERE event_id='Ev1'").get()?.state, "held");
});

test("successful routing reconsiders skipped replies after unrelated work", async t => {
  const ledger = new Ledger(":memory:");
  t.after(() => ledger.close());
  const seen: string[] = [];
  let release!: () => void;
  const pause = new Promise<void>(resolve => { release = resolve; });
  const inbox = new SlackInbox({ ...base, db: ledger.db, handle: async p => {
    seen.push(p.event_id!);
    if (p.event_id === "Ev1") await pause;
  } });
  inbox.start();
  inbox.accept(msg);
  inbox.accept({ ...msg, event_id: "reply", event: { ...msg.event, ts: "1.3", thread_ts: msg.event.ts } });
  inbox.accept({ ...msg, event_id: "other", event: { ...msg.event, ts: "1.4" } });
  await tick();
  assert.deepEqual(seen, ["Ev1", "other"]);
  release();
  await tick();
  assert.deepEqual(seen, ["Ev1", "other", "reply"]);
});

test("failed Socket Mode recovery stays disconnected and stops intake without leaking details", async t => {
  let socket!: Fake;
  let closed = false;
  class Fake {
    constructor() { socket = this; }
    onmessage!: (message: { data: string }) => void;
    close() { closed = true; }
    send() { assert.fail("no ACK"); }
  }
  const old = globalThis.WebSocket;
  t.after(() => { globalThis.WebSocket = old; });
  globalThis.WebSocket = Fake as unknown as typeof WebSocket;
  const logs: string[] = [];
  const client = new SocketModeClient({
    web: { openSocketUrl: async () => "mock" } as unknown as SlackWeb,
    appToken: "fixture", log: line => logs.push(line),
    onConnected: () => { throw new Error("private detail"); },
    onEnvelope: () => assert.fail("no dispatch"),
  });
  await client.start();
  socket.onmessage({ data: JSON.stringify({ type: "hello" }) });
  assert.equal(client.connected, false);
  assert.equal(closed, true);
  assert.equal(logs.length, 1);
  assert.doesNotMatch(logs.join(""), /private detail/);
  socket.onmessage({ data: JSON.stringify({ type: "events_api", envelope_id: "ignored", payload: msg }) });
});

test("durable gbrain errors outlive the display clip, notices do not replace receipt evidence", async () => {
  const message = { ...msg.event, channelName: "general" };
  const append = requestId("append", message.channel, message.ts);
  const missing = new McpToolError(JSON.stringify({ code: "not_found", fix: { why: "x".repeat(700) } }), "get_write_request");
  assert.equal(missing.message.length, 500);
  const calls: string[] = [];
  const ingest = new SlackIngest({ durableInbox: true, brain: {
    async callTool(tool, args) {
      calls.push(tool);
      if (args.request_id !== append) throw missing;
      if (tool === "append_page") return {};
      return {
        content: [
          { type: "text", text: JSON.stringify({ request_id: append, state: "committed" }) },
          { type: "text", text: "[gbrain notice example kind=info]\nwhy: fixture" },
        ],
        _meta: { gbrain_notices: [{ code: "example", kind: "info" }] },
      };
    },
  } });
  assert.ok(await ingest.add(message));
  assert.deepEqual(calls, ["get_write_request", "append_page", "get_write_request"]);
});

test("durable ingest confirms running and recovering create receipts without another write", async () => {
  const message = { ...msg.event, channelName: "general" };
  const id = requestId("create", message.channel, message.ts);
  for (const first of ["running", "recovering"]) {
    const calls: string[] = [];
    const ingest = new SlackIngest({ durableInbox: true, brain: {
      async callTool(tool) {
        calls.push(tool);
        return { request_id: id, state: calls.length === 1 ? first : "committed" };
      },
    } });
    assert.ok(await ingest.add(message));
    assert.deepEqual(calls, ["get_write_request", "get_write_request"]);
  }
});
