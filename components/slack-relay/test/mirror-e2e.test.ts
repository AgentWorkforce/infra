// The channel mirror end to end against a real Relaycast engine (skipped without one):
//   RELAYCAST_E2E_URL=http://localhost:8787 RELAYCAST_E2E_KEY=rk_live_... npm test
// Slack is a local fake Web API. Proves: an agent's relay message lands in the
// Slack mirror under its name; a Slack person's message reaches the relay as
// their own human participant with the agent's @handle intact (so the engine
// routes the mention); the mirror never posts that message back to Slack.
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { createServer, type Server } from "node:http";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { Mirror, type MirrorRelay } from "../src/mirror.ts";
import { MirrorStore } from "../src/mirror-store.ts";
import { connectAgent, ensureChannel } from "../src/relay.ts";
import { SlackWeb } from "../src/slack.ts";

const url = process.env.RELAYCAST_E2E_URL;
const key = process.env.RELAYCAST_E2E_KEY;

function fakeSlack(run: string): Promise<{ server: Server; base: string; posts: Array<Record<string, string>> }> {
  const posts: Array<Record<string, string>> = [];
  let n = 0;
  const server = createServer((req, res) => {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      const method = req.url?.split("/").pop();
      const j = Object.fromEntries(new URLSearchParams(body)) as Record<string, string>;
      res.setHeader("content-type", "application/json");
      if (method === "users.info") return void res.end(JSON.stringify({ ok: true, user: { id: j.user, name: "sam", profile: { display_name: `Sam ${run}` } } }));
      if (method === "chat.postMessage") {
        posts.push(j);
        return void res.end(JSON.stringify({ ok: true, ts: `9${++n}.0001` }));
      }
      res.end(JSON.stringify({ ok: true }));
    });
  });
  return new Promise((r) => server.listen(0, () => r({ server, base: `http://127.0.0.1:${(server.address() as { port: number }).port}/api`, posts })));
}

async function until<T>(fn: () => T | undefined | false | Promise<T | undefined | false>, ms = 15_000): Promise<T> {
  const start = Date.now();
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() - start > ms) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 100));
  }
}

// A hang fails the test instead of the whole CI job.
test("a relay channel and a Slack channel mirror each other, mentions intact", { skip: !url || !key, timeout: 90_000 }, async () => {
  const run = randomBytes(3).toString("hex");
  const log = () => {};
  const proofSecret = `mirror-e2e-${run}`;
  const relayChannel = `diag-${run}`;
  const slack = await fakeSlack(run);
  // Every relay client this test opens, closed at the end: an open socket keeps the test process alive.
  const clients: Array<{ disconnect(): Promise<unknown> }> = [];
  const open = async (o: Omit<Parameters<typeof connectAgent>[0], "baseUrl" | "workspaceKey" | "proofSecret" | "log">) => {
    const { agent } = await connectAgent({ baseUrl: url!, workspaceKey: key!, proofSecret, log, ...o });
    clients.push(agent);
    return agent;
  };
  let mirror: Mirror | undefined;
  try {
    const router = await open({ name: `mirror-router-${run}`, persona: "e2e" });
    const db = await open({ name: `db-agent-${run}`, persona: "e2e" });
    await ensureChannel(db, relayChannel, "mirror e2e");

    const store = new MirrorStore(new DatabaseSync(":memory:"));
    store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel, mode: "rw", createdBy: "U1" });
    const relay: MirrorRelay = {
      channels: { list: () => router.channels.list() as never, join: (n) => router.channels.join(n), leave: (n) => router.channels.leave(n) },
      subscribe: (chs, fn) => router.subscribe(chs, fn),
      messages: (ch, o) => router.messages(ch, o) as never,
    };
    mirror = new Mirror({
      store,
      relay,
      slack: new SlackWeb("xoxb-test", slack.base),
      selfName: `mirror-router-${run}`,
      botUserId: "UBOT",
      connectPerson: (name, persona) => open({ name, persona, type: "human" }),
    });
    await mirror.start();

    // Relay -> Slack, under the agent's name.
    const sent = await db.send(relayChannel, "lock wait on orders");
    const post = await until(() => slack.posts.find((p) => p.text === "lock wait on orders"));
    assert.equal(post.username, `db-agent-${run}`);
    assert.equal(post.channel, "CMIR");

    // Slack -> relay, as the person, replying in the agent's thread with an @mention.
    await mirror.fromSlack("T1", { type: "message", channel: "CMIR", user: "U1", ts: "100.1", thread_ts: post.ts ?? "91.0001", text: `@db-agent-${run} which table?` });
    const thread = await until(async () => {
      const t = await db.thread(sent.id);
      return t.replies.find((r) => r.text === `@db-agent-${run} which table?`) ?? false;
    });
    assert.notEqual(thread.agentName, `db-agent-${run}`);
    assert.equal(thread.agentName, `sam-${run}`);
    // Not echoed back into Slack.
    await new Promise((r) => setTimeout(r, 1000));
    assert.equal(slack.posts.filter((p) => p.text?.includes("which table?")).length, 0);
  } finally {
    mirror?.stop();
    await Promise.all(clients.map((c) => c.disconnect().catch(() => undefined)));
    slack.server.closeAllConnections();
    slack.server.close();
  }
});
