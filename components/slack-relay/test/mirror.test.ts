import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { Mirror, MIRROR_SOURCE, type MirrorOptions, type MirrorRelay, type PersonRelay } from "../src/mirror.ts";
import { homeView, PAGE_SIZE } from "../src/mirror-home.ts";
import { MirrorStore } from "../src/mirror-store.ts";
import { ChannelDirectory } from "../src/slack.ts";
import { handleCandidates, relayChannelForSlackName, relayHandleFor, relayToSlackText, slackNameForRelayChannel, slackToRelayText } from "../src/mirror-text.ts";

// --- naming and text --------------------------------------------------------

test("naming convention: #relay-<name> and #relay_<name> mirror relay channel <name>", () => {
  assert.equal(relayChannelForSlackName("relay-diag"), "diag");
  assert.equal(relayChannelForSlackName("relay_diag-123"), "diag-123");
  assert.equal(relayChannelForSlackName("#relay-ops_db"), "ops_db");
  assert.equal(relayChannelForSlackName("relay-"), null);
  assert.equal(relayChannelForSlackName("general"), null);
  assert.equal(relayChannelForSlackName("agents-diag", "agents"), "diag");
  assert.deepEqual(slackNameForRelayChannel("diag-123"), { name: "relay-diag-123", exact: true });
  // Slack names are lowercase: an uppercase relay channel needs an explicit mapping.
  assert.deepEqual(slackNameForRelayChannel("DB.Incidents"), { name: "relay-db-incidents", exact: false });
  assert.ok(slackNameForRelayChannel("x".repeat(200)).name.length <= 80);
});

test("relay handles for Slack people are relay-safe, with fallbacks when taken", () => {
  assert.equal(relayHandleFor("Sam Rivera", "U1"), "sam-rivera");
  assert.equal(relayHandleFor("José", "U1"), "jose");
  assert.equal(relayHandleFor("🙂", "U1ABC"), "slack-u1abc");
  assert.deepEqual(handleCandidates("sam", "U01ABCD"), ["sam", "sam-slack", "sam-abcd", "slack-u01abcd"]);
});

test("Slack markup to relay text: mentions become relay handles", () => {
  const names = { person: (id: string) => ({ U1: "sam" })[id], displayName: (id: string) => ({ U9: "Pat" })[id], group: (id: string) => ({ S1: "db-agent" })[id] };
  assert.equal(slackToRelayText("<@U1> and <!subteam^S1|@db-agent> check <#C1|ops>", names), "@sam and @db-agent check #ops");
  assert.equal(slackToRelayText("ask <@U9>", names), "ask @Pat");
  assert.equal(slackToRelayText("<!subteam^S2|@other-agent> hi", names), "@other-agent hi");
  assert.equal(slackToRelayText("<!here> see <https://x.dev/a|the doc> and <https://y.dev>", names), "@here see the doc (https://x.dev/a) and https://y.dev");
  assert.equal(slackToRelayText("a &lt; b &amp;&amp; c &gt; d", names), "a < b && c > d");
});

test("relay text to Slack: known people become real mentions, others stay as typed", () => {
  const names = { person: (h: string) => ({ sam: "U1" })[h], group: (h: string) => ({ "db-agent": "S1" })[h] };
  assert.equal(relayToSlackText("@sam can you look? cc @db-agent and @nobody", names), "<@U1> can you look? cc <!subteam^S1> and @nobody");
  assert.equal(relayToSlackText("x < y & email a@sam.dev", names), "x &lt; y &amp; email a@sam.dev");
});

// --- fakes -----------------------------------------------------------------

interface Call {
  method: string;
  body: Record<string, unknown>;
}

function fakeSlack(users: Record<string, Record<string, unknown>> = {}) {
  const calls: Call[] = [];
  let n = 0;
  const fail = new Map<string, string>();
  return {
    calls,
    fail,
    posts: () => calls.filter((c) => c.method === "chat.postMessage").map((c) => c.body),
    async call(method: string, body: Record<string, unknown>, _token?: string, _opts?: import("../src/slack.ts").SlackCallOptions): Promise<Record<string, unknown>> {
      calls.push({ method, body });
      const code = fail.get(method);
      if (code) throw Object.assign(new Error(code), { code });
      if (method === "users.info") {
        const u = users[String(body.user)];
        if (!u) throw Object.assign(new Error("user_not_found"), { code: "user_not_found" });
        return { ok: true, user: u };
      }
      if (method === "chat.postMessage") return { ok: true, ts: `${++n}.000` };
      if (method === "conversations.create") return { ok: true, channel: { id: "CNEW", name: body.name } };
      if (method === "conversations.info") return { ok: true, channel: { id: body.channel, name: "relay-diag" } };
      return { ok: true };
    },
  };
}

const person = (name: string, extra: Record<string, unknown> = {}) => ({ name, profile: { display_name: name }, ...extra });

function fakeRelay(channels = [{ name: "diag", topic: "db locks" }, { name: "slack" }]) {
  const handlers = new Map<string, (raw: unknown) => void>();
  const joined: string[] = [];
  const left: string[] = [];
  const relay: MirrorRelay = {
    channels: {
      list: async () => channels,
      join: async (name) => void joined.push(name),
      leave: async (name) => void left.push(name),
    },
    subscribe: (chs, fn) => {
      for (const c of chs) handlers.set(c, fn);
      return { unsubscribe: () => chs.forEach((c) => handlers.delete(c)) };
    },
    messages: async () => [
      { id: "old2", agentName: "db-agent", text: "second", createdAt: "2026-11-26T10:01:00Z" },
      { id: "old1", agentName: "web-agent", text: "first", createdAt: "2026-11-26T10:00:00Z" },
    ],
  };
  return { relay, handlers, joined, left };
}

function fakePeople(taken: string[] = []) {
  const sent: Array<{ as: string; kind: "send" | "reply"; to: string; text: string; data?: Record<string, unknown> }> = [];
  const connected: Array<{ name: string; persona: string }> = [];
  let id = 0;
  const connectPerson = async (name: string, persona: string): Promise<PersonRelay> => {
    if (taken.includes(name)) throw Object.assign(new Error("recover failed"), { status: 401 });
    connected.push({ name, persona });
    return {
      send: async (to, text, opts) => (sent.push({ as: name, kind: "send", to, text, data: opts?.data }), { id: `r${++id}` }),
      reply: async (to, text, opts) => (sent.push({ as: name, kind: "reply", to, text, data: opts?.data }), { id: `r${++id}` }),
      channels: { join: async () => undefined },
    };
  };
  return { sent, connected, connectPerson };
}

function setup(opts: { users?: Record<string, Record<string, unknown>>; taken?: string[]; admins?: string[]; allowWrites?: boolean; channelOk?: (c: string) => Promise<boolean>; extra?: Partial<MirrorOptions> } = {}) {
  const store = new MirrorStore(new DatabaseSync(":memory:"));
  const slack = fakeSlack(opts.users ?? { U1: person("Sam"), U2: person("Ann"), UG: person("Gus", { is_restricted: true }) });
  const r = fakeRelay();
  const people = fakePeople(opts.taken);
  const mirror = new Mirror({
    store,
    relay: r.relay,
    slack,
    connectPerson: people.connectPerson,
    selfName: "slack-router",
    botUserId: "UBOT",
    admins: new Set(opts.admins ?? []),
    allowWrites: opts.allowWrites ?? true,
    hiddenChannels: new Set(["slack"]),
    channelOk: opts.channelOk,
    ...opts.extra,
  });
  return { store, slack, mirror, people, ...r };
}

const relayEvent = (type: string, id: string, agentName: string, text: string, extra: Record<string, unknown> = {}) => ({
  type,
  channel: "diag",
  ...extra,
  message: { id, agentName, agentType: "agent", text, ...(extra.data ? { data: extra.data } : {}) },
});

async function mirrored() {
  const s = setup();
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  return s;
}

// --- relay -> Slack --------------------------------------------------------

test("relay messages post into the mirror under each agent's name, threads line up", async () => {
  const s = await mirrored();
  assert.deepEqual(s.joined, ["diag"]);
  s.handlers.get("diag")!(relayEvent("message.created", "m1", "db-agent", "locks on orders <table>"));
  await s.mirror.fromRelay(relayEvent("thread.reply", "m2", "web-agent", "on it", { parentId: "m1" }) as never);
  await new Promise((r) => setTimeout(r, 10));
  const [top, reply] = s.slack.posts();
  assert.equal(top!.channel, "CMIR");
  assert.equal(top!.username, "db-agent");
  assert.equal(top!.icon_emoji, ":robot_face:");
  assert.equal(top!.text, "locks on orders &lt;table&gt;");
  assert.equal(top!.thread_ts, undefined);
  assert.equal(reply!.username, "web-agent");
  assert.equal(reply!.thread_ts, "1.000");
  // The same relay message is never posted twice.
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "locks") as never), 0);
});

test("loop guard: messages the mirror sent for Slack people are not posted back", async () => {
  const s = await mirrored();
  s.store.savePerson({ team: "T1", slackUser: "U1", relayName: "sam", displayName: "Sam" });
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m1", "sam", "hi") as never), 0);
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m2", "x", "hi", { data: { source: MIRROR_SOURCE } }) as never), 0);
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m3", "slack-router", "hi") as never), 0);
  assert.equal(s.slack.posts().length, 0);
});

test("an agent's @mention of a Slack person becomes a real Slack mention", async () => {
  const s = await mirrored();
  s.store.savePerson({ team: "T1", slackUser: "U1", relayName: "sam", displayName: "Sam" });
  await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "@sam found it") as never);
  assert.equal(s.slack.posts()[0]!.text, "<@U1> found it");
});

// --- Slack -> relay --------------------------------------------------------

const slackMsg = (user: string, ts: string, text: string, extra: Record<string, unknown> = {}) => ({ type: "message", channel: "CMIR", user, ts, text, ...extra });

test("a Slack message goes to the relay as the person, mentions as relay handles", async () => {
  const s = await mirrored();
  s.store.savePerson({ team: "T1", slackUser: "U2", relayName: "ann", displayName: "Ann" });
  assert.equal(await s.mirror.fromSlack("T1", slackMsg("U1", "50.1", "<!subteam^S1|@db-agent> is <@U2> right?")), true);
  assert.deepEqual(s.people.connected, [{ name: "sam", persona: "Sam (in Slack)" }]);
  const [sent] = s.people.sent;
  assert.equal(sent!.as, "sam");
  assert.equal(sent!.kind, "send");
  assert.equal(sent!.to, "diag");
  assert.equal(sent!.text, "@db-agent is @ann right?");
  assert.equal((sent!.data as { source: string }).source, MIRROR_SOURCE);
  assert.equal(s.store.person("T1", "U1")?.relayName, "sam");
  // A Slack retry sends nothing.
  await s.mirror.fromSlack("T1", slackMsg("U1", "50.1", "again"));
  assert.equal(s.people.sent.length, 1);
});

test("a Slack reply in an agent's thread is a relay thread reply", async () => {
  const s = await mirrored();
  await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "found locks") as never);
  const agentTs = String(s.slack.posts()[0]!.ts ?? "1.000");
  await s.mirror.fromSlack("T1", slackMsg("U1", "60.1", "which table?", { thread_ts: agentTs }));
  assert.deepEqual(
    s.people.sent.map((x) => [x.kind, x.to]),
    [["reply", "m1"]],
  );
});

test("a taken relay handle falls back to the next candidate", async () => {
  const s = setup({ taken: ["sam"] });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.fromSlack("T1", slackMsg("U1", "70.1", "hi"));
  assert.equal(s.people.sent[0]!.as, "sam-slack");
  assert.equal(s.store.person("T1", "U1")?.relayName, "sam-slack");
});

test("read-only mirrors and guests don't reach the relay; they're told once", async () => {
  const s = await mirrored();
  await s.mirror.fromSlack("T1", slackMsg("UG", "80.1", "hello"));
  s.store.setMode("T1", "CMIR", "ro");
  await s.mirror.fromSlack("T1", slackMsg("U1", "80.2", "hello"));
  await s.mirror.fromSlack("T1", slackMsg("U1", "80.3", "hello again"));
  assert.equal(s.people.sent.length, 0);
  assert.equal(s.slack.calls.filter((c) => c.method === "chat.postEphemeral").length, 2);
});

test("bot messages, edits, and unmirrored channels are left alone", async () => {
  const s = await mirrored();
  assert.equal(await s.mirror.fromSlack("T1", slackMsg("U1", "90.1", "x", { bot_id: "B1" })), true);
  assert.equal(await s.mirror.fromSlack("T1", slackMsg("U1", "90.2", "x", { subtype: "message_changed" })), true);
  assert.equal(await s.mirror.fromSlack("T1", { ...slackMsg("U1", "90.3", "x"), channel: "COTHER" }), false);
  assert.equal(s.people.sent.length, 0);
});

// --- App Home and actions --------------------------------------------------

const action = (action_id: string, extra: Record<string, unknown> = {}, user = "U1") => ({
  type: "block_actions",
  user: { id: user },
  team: { id: "T1" },
  view: { type: "home" },
  actions: [{ action_id, ...extra }],
});

const homeBlocks = (s: ReturnType<typeof setup>) => {
  const views = s.slack.calls.filter((c) => c.method === "views.publish");
  return JSON.stringify((views.at(-1)!.body.view as { blocks: unknown[] }).blocks);
};

test("App Home lists relay channels with mirror buttons, hiding the router's channel", async () => {
  const s = setup();
  await s.mirror.publishHome("T1", "U1");
  const blocks = homeBlocks(s);
  assert.match(blocks, /\*diag\*\\ndb locks/);
  assert.match(blocks, /Not mirrored · 1/);
  assert.match(blocks, /Create #relay-diag/);
  assert.match(blocks, /mirror\.map/);
  assert.doesNotMatch(blocks, /"style":"primary"/);
  assert.doesNotMatch(blocks, /\*slack\*/);
  // Guests see the list without buttons.
  await s.mirror.publishHome("T1", "UG");
  assert.doesNotMatch(homeBlocks(s), /mirror\.create/);
});

test("App Home groups mirrors, manages them from a ⋯ menu, and maps an existing channel from one picker", async () => {
  const s = setup();
  const home = (values: Record<string, unknown>) => ({ type: "home", state: { values } });
  // Picking only the relay channel changes nothing yet.
  await s.mirror.onAction({ ...action("mirror.pick", { block_id: "map:existing", selected_option: { value: "diag" } }), view: home({}) });
  assert.equal(s.store.bySlack("T1", "CEXIST"), null);
  assert.equal(s.slack.calls.filter((c) => c.method === "views.publish").length, 0);
  // Then the Slack channel: mapped.
  await s.mirror.onAction({
    ...action("mirror.map", { block_id: "map:existing:k1", selected_conversation: "CEXIST" }),
    view: home({ "map:existing:k1": { "mirror.pick": { selected_option: { value: "diag" } } } }),
  });
  assert.equal(s.store.bySlack("T1", "CEXIST")?.relayChannel, "diag");
  const blocks = homeBlocks(s);
  assert.match(blocks, /Mirrored · 1/);
  assert.match(blocks, /\*diag\*  →  <#CEXIST>/);
  assert.match(blocks, /mirror\.manage/);
  // The ⋯ menu: read-only, then stop.
  await s.mirror.onAction(action("mirror.manage", { selected_option: { value: "mode:CEXIST" } }));
  assert.equal(s.store.bySlack("T1", "CEXIST")?.mode, "ro");
  await s.mirror.onAction(action("mirror.manage", { selected_option: { value: "remove:CEXIST" } }));
  assert.equal(s.store.bySlack("T1", "CEXIST"), null);
});

test("Create #relay-<name> makes the channel, invites the person and starts mirroring", async () => {
  const s = setup();
  await s.mirror.onAction(action("mirror.create", { value: "diag" }));
  const create = s.slack.calls.find((c) => c.method === "conversations.create")!;
  assert.equal(create.body.name, "relay-diag");
  assert.deepEqual(s.slack.calls.find((c) => c.method === "conversations.invite")!.body, { channel: "CNEW", users: "U1" });
  assert.equal(s.store.bySlack("T1", "CNEW")?.relayChannel, "diag");
  assert.ok(s.handlers.has("diag"));
  const posts = s.slack.posts();
  assert.match(String(posts[0]!.text), /started mirroring/);
  // Recent history, oldest first, in one thread.
  assert.match(String(posts[1]!.text), /Recent messages in \*diag\* \(2\)/);
  assert.deepEqual(posts.slice(2).map((p) => p.text), ["*web-agent*: first", "*db-agent*: second"]);
  assert.match(homeBlocks(s), /Created <#CNEW>/);
});

test("Map to existing, toggle mode, and stop mirroring", async () => {
  const s = setup();
  await s.mirror.onAction(action("mirror.map", { block_id: "map:diag", selected_conversation: "CEXIST" }));
  assert.ok(s.slack.calls.some((c) => c.method === "conversations.join" && c.body.channel === "CEXIST"));
  assert.equal(s.store.bySlack("T1", "CEXIST")?.mode, "rw");
  await s.mirror.onAction(action("mirror.mode", { value: "CEXIST" }));
  assert.equal(s.store.bySlack("T1", "CEXIST")?.mode, "ro");
  await s.mirror.onAction(action("mirror.remove", { value: "CEXIST" }));
  assert.equal(s.store.bySlack("T1", "CEXIST"), null);
  assert.ok(!s.handlers.has("diag"));
  assert.deepEqual(s.left, ["diag"]);
});

test("a relay channel mirrors into one Slack channel per team", async () => {
  const s = await mirrored();
  await s.mirror.onAction(action("mirror.map", { block_id: "map:diag", selected_conversation: "COTHER" }));
  assert.match(homeBlocks(s), /already mirrored to <#CMIR>/);
  assert.equal(s.store.bySlack("T1", "COTHER"), null);
});

test("only mirror admins can change mirrors when admins are set", async () => {
  const s = setup({ admins: ["U2"] });
  await s.mirror.onAction(action("mirror.create", { value: "diag" }, "U1"));
  assert.ok(!s.slack.calls.some((c) => c.method === "conversations.create"));
  assert.match(homeBlocks(s), /Only mirror admins/);
  await s.mirror.onAction(action("mirror.create", { value: "diag" }, "U2"));
  assert.ok(s.slack.calls.some((c) => c.method === "conversations.create"));
});

test("a mirror that can't post is not left half set up", async () => {
  const s = setup();
  s.slack.fail.set("chat.postMessage", "not_in_channel");
  await s.mirror.onAction(action("mirror.map", { block_id: "map:diag", selected_conversation: "CPRIV" }));
  assert.equal(s.store.bySlack("T1", "CPRIV"), null);
  assert.match(homeBlocks(s), /invite the app to <#CPRIV> first/);
  assert.ok(!s.handlers.has("diag"));
  assert.deepEqual(s.left, ["diag"]);
});

test("inviting the bot to #relay-<name> offers to mirror; accepting starts it", async () => {
  const s = setup();
  await s.mirror.onBotJoined("T1", "CJOIN");
  const prompt = s.slack.posts()[0]!;
  assert.match(JSON.stringify(prompt.blocks), /mirror\.enable/);
  await s.mirror.onAction({ ...action("mirror.enable", { value: "diag" }), view: undefined, channel: { id: "CJOIN" }, message: { ts: "1.000" } });
  assert.equal(s.store.bySlack("T1", "CJOIN")?.relayChannel, "diag");
  assert.ok(s.slack.calls.some((c) => c.method === "chat.update" && c.body.ts === "1.000"));
});

test("Create #relay-<name> from App Home doesn't also offer to mirror when the bot joins", async () => {
  const s = setup();
  // Slack tells the app the bot joined the channel it just created, while Create is still running.
  const call = s.slack.call.bind(s.slack);
  let joined: Promise<void> | undefined;
  s.slack.call = async (method, body) => {
    const r = await call(method, body);
    if (method === "conversations.create") joined = s.mirror.onBotJoined("T1", "CNEW");
    return r;
  };
  await s.mirror.onAction(action("mirror.create", { value: "diag" }));
  await joined;
  assert.ok(!s.slack.posts().some((p) => JSON.stringify(p.blocks ?? "").includes("mirror.enable")));
  assert.match(String(s.slack.posts()[0]!.text), /started mirroring/);
});

test("an open Start mirroring prompt is removed when the channel is mapped from App Home", async () => {
  const s = setup();
  await s.mirror.onBotJoined("T1", "CJOIN");
  assert.match(JSON.stringify(s.slack.posts()[0]!.blocks), /mirror\.enable/);
  await s.mirror.onAction(action("mirror.map", { block_id: "map:diag", selected_conversation: "CJOIN" }));
  assert.equal(s.store.bySlack("T1", "CJOIN")?.relayChannel, "diag");
  assert.deepEqual(s.slack.calls.find((c) => c.method === "chat.delete")?.body, { channel: "CJOIN", ts: "1.000" });
});

test("with writes off every new mirror is read-only", async () => {
  const s = setup({ allowWrites: false });
  await s.mirror.onAction(action("mirror.create", { value: "diag" }));
  assert.equal(s.store.bySlack("T1", "CNEW")?.mode, "ro");
});

// --- review fixes ----------------------------------------------------------

test("stopping a mirror forgets its threads: a reply to an old thread goes to the new relay channel", async () => {
  const s = await mirrored();
  await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "old thread") as never);
  const oldTs = String(s.slack.posts()[0]!.ts ?? "1.000");
  await s.mirror.onAction(action("mirror.remove", { value: "CMIR" }));
  assert.equal(s.store.relayIdFor("T1", "CMIR", oldTs), null);
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "ops", mode: "rw", createdBy: "U1" });
  await s.mirror.fromSlack("T1", slackMsg("U1", "60.1", "hello", { thread_ts: oldTs }));
  assert.deepEqual(s.people.sent.map((x) => [x.kind, x.to]), [["send", "ops"]]);
});

test("a relay post still waiting when a mirror stops is never posted", async () => {
  const s = await mirrored();
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  const call = s.slack.call.bind(s.slack);
  let first = true;
  s.slack.call = async (method, body) => {
    if (method === "chat.postMessage" && first) {
      first = false;
      await gate;
    }
    return call(method, body);
  };
  const a = s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "one") as never);
  const stop = s.mirror.onAction(action("mirror.remove", { value: "CMIR" }));
  await new Promise((r) => setTimeout(r, 10)); // the stop is now queued behind "one"
  const b = s.mirror.fromRelay(relayEvent("message.created", "m2", "db-agent", "two") as never);
  release();
  await Promise.all([a, b, stop]);
  const texts = s.slack.posts().map((p) => p.text);
  assert.ok(texts.includes("one"));
  assert.ok(!texts.includes("two"));
});

test("a Slack message still waiting when a mirror turns read-only is not sent", async () => {
  const s = await mirrored();
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  const call = s.slack.call.bind(s.slack);
  let first = true;
  s.slack.call = async (method, body) => {
    if (method === "users.info" && body.user === "U1" && first) {
      first = false;
      await gate;
    }
    return call(method, body);
  };
  const a = s.mirror.fromSlack("T1", slackMsg("U1", "70.1", "first"));
  const ro = s.mirror.onAction(action("mirror.mode", { value: "CMIR" }, "U2"));
  await new Promise((r) => setTimeout(r, 10)); // the change is now queued behind "first"
  const b = s.mirror.fromSlack("T1", slackMsg("U1", "70.2", "second"));
  release();
  await Promise.all([a, b, ro]);
  assert.deepEqual(s.people.sent.map((x) => x.text), ["first"]);
});

test("relay messages are withheld from a mirror whose channel is no longer allowed (shared outside)", async () => {
  let ok = true;
  const s = setup({ channelOk: async () => ok });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  // Allowed at first: posts go through.
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m0", "db-agent", "hello") as never), 1);
  // Then the channel is shared: the very next post is withheld (no allowed answer is kept around), and notices too.
  ok = false;
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "secret") as never), 0);
  assert.deepEqual(s.slack.posts().map((p) => p.text), ["hello"]);
  await s.mirror.onAction({ ...action("mirror.remove", { value: "CMIR" }, "UG"), view: undefined, channel: { id: "CMIR" } });
  assert.equal(s.slack.calls.filter((c) => c.method === "chat.postEphemeral").length, 0);
});

test("a relay post waiting on a channel lookup is withheld when channel_shared arrives mid-lookup", async () => {
  // Wired as main.ts wires it: a ChannelDirectory with the 15 s window, failing closed.
  let shared = false;
  let release!: () => void;
  let hold: Promise<void> | null = null;
  let lookups = 0;
  const dir = new ChannelDirectory({
    call: async () => {
      lookups++;
      const answer = shared; // what Slack says when the call is made
      if (hold) await hold;
      return { channel: { id: "CMIR", name: "relay-diag", is_shared: answer, is_ext_shared: answer } };
    },
  } as never);
  const s = setup({ channelOk: (c) => dir.get(c, { maxAgeMs: 15_000 }).then((i) => !i.isShared, () => false) });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  dir.forget("CMIR"); // nothing saved: the post below has to ask Slack
  hold = new Promise((r) => (release = r));
  const post = s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "secret") as never);
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(lookups, 1, "the post is waiting on Slack's (pre-share) answer");
  shared = true;
  dir.forget("CMIR"); // channel_shared lands while the lookup is in flight
  hold = null;
  release();
  assert.equal(await post, 0);
  assert.equal(lookups, 2, "the invalidated lookup asked Slack again");
  assert.deepEqual(s.slack.posts().map((p) => p.text), []);
});

test("a relay post queued for a stopped mirror is dropped even if the same mirror is set up again", async () => {
  const s = await mirrored();
  const gates: Array<() => void> = [];
  const call = s.slack.call.bind(s.slack);
  let n = 0;
  s.slack.call = async (method, body) => {
    // Hold the first two posts: "one", then the stop notice.
    if (method === "chat.postMessage" && n++ < 2) await new Promise<void>((r) => gates.push(r));
    return call(method, body);
  };
  const tick = () => new Promise((r) => setTimeout(r, 10));
  const a = s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "one") as never);
  const stop = s.mirror.onAction(action("mirror.remove", { value: "CMIR" }));
  await tick();
  const b = s.mirror.fromRelay(relayEvent("message.created", "m2", "db-agent", "two") as never); // queued behind the stop
  gates.shift()!();
  await a;
  await tick(); // the stop is now posting its notice
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  gates.shift()!();
  await Promise.all([b, stop]);
  assert.ok(!s.slack.posts().some((p) => p.text === "two"));
});

test("a failed setup drops work queued for it, even when the same mirror is set up again", async () => {
  const s = setup();
  const call = s.slack.call.bind(s.slack);
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  let fail = true;
  s.slack.call = async (method, body) => {
    // The setup's "started mirroring" post waits, then fails: the bot isn't in the channel.
    if (method === "chat.postMessage" && fail && String(body.text).includes("started mirroring")) {
      fail = false;
      await gate;
      throw Object.assign(new Error("not_in_channel"), { code: "not_in_channel" });
    }
    return call(method, body);
  };
  // The same mirror is set up again the moment the rollback lets go of the relay channel:
  // still inside the failed setup's turn, so before the queued post below can run.
  let recreated = false;
  const leave = s.relay.channels.leave;
  s.relay.channels.leave = async (name) => {
    await leave(name);
    s.store.upsert({ team: "T1", slackChannel: "CNEW", relayChannel: "diag", mode: "rw", createdBy: "U1" });
    recreated = true;
  };
  const begin = s.mirror.onAction(action("mirror.create", { value: "diag" }));
  await new Promise((r) => setTimeout(r, 10));
  // A relay message arrives while setup waits: queued behind it under the failing mirror.
  const queued = s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "early") as never);
  release();
  await Promise.all([begin, queued]);
  assert.ok(recreated, "the rollback ran before the queued post");
  assert.equal(s.store.bySlack("T1", "CNEW")?.relayChannel, "diag");
  assert.ok(!s.slack.posts().some((p) => p.text === "early"));
});

test("a stop waits for setup and its backfill to finish, then nothing more is posted", async () => {
  const s = setup();
  const call = s.slack.call.bind(s.slack);
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  let held = false;
  s.slack.call = async (method, body) => {
    if (method === "chat.postMessage" && !held && String(body.text).includes("started mirroring")) {
      held = true;
      await gate;
    }
    return call(method, body);
  };
  const begin = s.mirror.onAction(action("mirror.create", { value: "diag" }));
  await new Promise((r) => setTimeout(r, 10));
  const channel = s.store.list("T1")[0]!.slackChannel;
  const stop = s.mirror.onAction(action("mirror.remove", { value: channel }));
  release();
  await Promise.all([begin, stop]);
  const texts = s.slack.posts().map((p) => String(p.text));
  const stopped = texts.findIndex((t) => t.includes("no longer mirrors"));
  const backfilled = texts.findIndex((t) => t.includes("second"));
  assert.ok(backfilled >= 0, "setup posted its backfill");
  assert.ok(stopped > backfilled, "the backfill finished before the stop");
  assert.equal(stopped, texts.length - 1, "nothing was posted after the stop");
});

test("App Home pages long lists, mirrors first, so every mirror keeps its controls", () => {
  const mirrorOf = (i: number) => ({ team: "T1", slackChannel: `C${i}`, relayChannel: `m${i}`, mode: "rw" as const, status: "active" as const, createdBy: "U1", createdAt: 0 });
  const channels = [
    ...Array.from({ length: 5 }, (_, i) => ({ name: `open${i}`, topic: null, mirror: null })),
    ...Array.from({ length: 90 }, (_, i) => ({ name: `m${i}`, topic: null, mirror: mirrorOf(i) })),
  ];
  const view = (page: number) => homeView({ channels, canManage: true, prefix: "relay", writesAllowed: true, page });
  const count = (v: unknown, re: RegExp) => (JSON.stringify(v).match(re) ?? []).length;
  const first = view(0);
  assert.equal(count(first, /"mirror\.manage"/g), PAGE_SIZE);
  assert.equal(count(first, /"mirror\.create"/g), 0);
  assert.ok(JSON.stringify(first).includes("mirror.page.next"));
  assert.ok(!JSON.stringify(first).includes("mirror.page.prev"));
  assert.ok((first.blocks as unknown[]).length <= 100);
  const second = view(1);
  assert.equal(count(second, /"mirror\.manage"/g), 90 - PAGE_SIZE);
  assert.equal(count(second, /"mirror\.create"/g), 5);
  assert.ok(JSON.stringify(second).includes("mirror.page.prev"));
  assert.equal(JSON.parse(String(second.private_metadata)).page, 1);
  // Each page's picker offers that page's unmirrored channels.
  assert.equal(count(first, /"static_select"/g), 0);
  assert.equal(count(second, /"value":"open\d"/g), 5 * 2); // the Create buttons and the picker's options
  // Past the end shows the last page (the picker's block id changes each publish, so it is left out).
  const stable = (v: Record<string, unknown>) => JSON.stringify(v).replace(/map:existing:[0-9a-z]+/g, "map:existing");
  assert.equal(stable(view(9)), stable(second));
});

test("App Home shows a read-write mirror as read-only when the install is read-only", () => {
  const mirror = { team: "T1", slackChannel: "C1", relayChannel: "diag", mode: "rw" as const, status: "active" as const, createdBy: "U1", createdAt: 0 };
  const text = JSON.stringify(homeView({ channels: [{ name: "diag", topic: null, mirror }], canManage: true, prefix: "relay", writesAllowed: false }));
  assert.ok(text.includes("Read-only"));
  assert.ok(!text.includes("Replies go to the agents"));
});

test("anyone may page the App Home, not only mirror admins", async () => {
  const s = setup({ admins: ["U2"] });
  await s.mirror.onAction(action("mirror.page.next", { value: "1" }));
  const views = s.slack.calls.filter((c) => c.method === "views.publish");
  assert.equal(views.length, 1);
  assert.ok(!JSON.stringify(views[0]!.body).includes("Only mirror admins can change mirrors."));
});

test("a Slack person never gets the router's relay name", async () => {
  const s = setup({ users: { U1: person("Slack Router") } });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  await s.mirror.fromSlack("T1", slackMsg("U1", "80.1", "hi"));
  assert.equal(s.people.connected.length, 1, "the person still connects");
  const handle = s.people.connected[0]!.name;
  assert.notEqual(handle, "slack-router");
  assert.equal(handle, "slack-router-slack", "the next handle in line");
  assert.equal(s.people.sent.length, 1, "and their message is sent");
  assert.equal(s.people.sent[0]!.as, handle);
  assert.equal(s.people.sent[0]!.text, "hi");
});

test("a read-only install can't open a mirror for replies", async () => {
  const s = setup({ allowWrites: false });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "ro", createdBy: "U1" });
  await s.mirror.onAction(action("mirror.mode", { value: "CMIR" }));
  assert.equal(s.store.bySlack("T1", "CMIR")?.mode, "ro");
  await s.mirror.publishHome("T1", "U1");
  const view = JSON.stringify(s.slack.calls.filter((c) => c.method === "views.publish").at(-1)!.body);
  assert.ok(!view.includes("Allow replies"));
  assert.ok(view.includes("Stop mirroring"));
});

test("a relay message sent while a mirror starts is posted once, not by both the backfill and the live feed", async () => {
  const s = setup();
  const call = s.slack.call.bind(s.slack);
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  let held = false;
  s.slack.call = async (method, body, ...rest) => {
    if (method === "chat.postMessage" && !held && String(body.text).includes("started mirroring")) {
      held = true;
      await gate;
    }
    return call(method, body, ...rest);
  };
  const begin = s.mirror.onAction(action("mirror.create", { value: "diag" }));
  await new Promise((r) => setTimeout(r, 10));
  // "old2" arrives live while setup is still running; the backfill will show it too.
  s.handlers.get("diag")!(relayEvent("message.created", "old2", "db-agent", "second"));
  const fresh = s.mirror.fromRelay(relayEvent("message.created", "new1", "db-agent", "third") as never);
  release();
  await begin;
  await fresh;
  await new Promise((r) => setTimeout(r, 10));
  const texts = s.slack.posts().map((p) => String(p.text));
  assert.equal(texts.filter((t) => t.includes("second")).length, 1, texts.join(" | "));
  assert.equal(texts.filter((t) => t.includes("third")).length, 1, "messages the backfill didn't show still go through");
});

test("a rate-limited post re-checks the channel before it is resent, and is withheld once the channel is shared", async () => {
  let ok = true;
  const s = setup({ channelOk: async () => ok });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  const { RETRY_WITHHELD, SlackApiError } = await import("../src/slack.ts");
  const call = s.slack.call.bind(s.slack);
  // Like SlackWeb.call on a 429: wait, then ask beforeRetry before sending again.
  s.slack.call = async (method, body, token, opts) => {
    if (method === "chat.postMessage" && opts?.beforeRetry) {
      ok = false; // channel_shared during the wait
      if (!(await opts.beforeRetry())) throw new SlackApiError(method, 429, RETRY_WITHHELD);
    }
    return call(method, body, token, opts);
  };
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "secret") as never), 0);
  assert.deepEqual(s.slack.posts(), []);
});

const tick = (ms = 10) => new Promise((r) => setTimeout(r, ms));

test("a saved mirror that couldn't subscribe at start tries again, and posts once the relay is back", async () => {
  const s = setup({ extra: { activateRetryMs: 20 } });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  let down = true;
  const join = s.relay.channels.join;
  s.relay.channels.join = async (name) => {
    if (down) throw Object.assign(new Error("relay unavailable"), { status: 503 });
    return join(name);
  };
  await s.mirror.start();
  assert.equal(s.handlers.has("diag"), false, "not subscribed while the relay is down");
  down = false;
  await tick(60);
  assert.equal(s.handlers.has("diag"), true, "subscribed on the retry");
  s.handlers.get("diag")!(relayEvent("message.created", "m1", "db-agent", "back"));
  await tick();
  assert.deepEqual(s.slack.posts().map((p) => p.text), ["back"]);
  s.mirror.stop();
});

test("a stopped router stops retrying mirrors that couldn't subscribe", async () => {
  const s = setup({ extra: { activateRetryMs: 10 } });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  let joins = 0;
  s.relay.channels.join = async () => {
    joins++;
    throw Object.assign(new Error("relay unavailable"), { status: 503 });
  };
  await s.mirror.start();
  s.mirror.stop();
  await tick(50);
  assert.equal(joins, 1);
});

test("one Slack channel failing doesn't keep a relay message from the other mirrors", async () => {
  const s = setup();
  s.store.upsert({ team: "T1", slackChannel: "CBAD", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  s.store.upsert({ team: "T2", slackChannel: "CGOOD", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  const call = s.slack.call.bind(s.slack);
  s.slack.call = async (method, body, ...rest) => {
    if (method === "chat.postMessage" && body.channel === "CBAD") throw Object.assign(new Error("not_in_channel"), { code: "not_in_channel" });
    return call(method, body, ...rest);
  };
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "hello") as never), 1);
  assert.deepEqual(s.slack.posts().map((p) => p.channel), ["CGOOD"]);
});

test("the join offer on a read-only install doesn't promise replies", async () => {
  for (const allowWrites of [false, true]) {
    const s = setup({ allowWrites });
    await s.mirror.onBotJoined("T1", "CJOIN");
    const offer = JSON.stringify(s.slack.posts().at(-1));
    if (allowWrites) assert.ok(offer.includes("full members can reply"), offer);
    else {
      assert.ok(offer.includes("read-only"), offer);
      assert.ok(!offer.includes("can reply"), offer);
    }
  }
});

test("setup rolls back when Slack won't take its announcement (the channel is refused by then)", async () => {
  // A new channel skips the up-front check; the announcement's check refuses it.
  const s = setup({ channelOk: async () => false });
  await s.mirror.onAction(action("mirror.create", { value: "diag" }));
  assert.deepEqual(s.store.list("T1"), [], "no mirror left behind");
  assert.deepEqual(s.left, ["diag"], "the relay channel is left again");
  assert.deepEqual(s.slack.posts(), []);
  const home = JSON.stringify(s.slack.calls.filter((c) => c.method === "views.publish").at(-1)!.body);
  assert.ok(home.includes("can't take mirror posts"), home);
});

test("backfill skips messages the mirror sent for Slack people and the router's own", async () => {
  const s = setup();
  s.store.savePerson({ team: "T1", slackUser: "U1", relayName: "sam", displayName: "Sam" });
  s.relay.messages = async () => [
    { id: "a", agentName: "db-agent", text: "from an agent", createdAt: "1" },
    { id: "b", agentName: "sam", text: "from Sam in Slack", createdAt: "2" },
    { id: "c", agentName: "someone", text: "tagged", createdAt: "3", data: { source: MIRROR_SOURCE } },
    { id: "d", agentName: "slack-router", text: "router", createdAt: "4" },
  ];
  await s.mirror.onAction(action("mirror.create", { value: "diag" }));
  const texts = s.slack.posts().map((p) => String(p.text));
  assert.ok(texts.some((t) => t.includes("(1), before this mirror started")), texts.join(" | "));
  assert.ok(texts.some((t) => t.includes("from an agent")));
  for (const t of ["from Sam in Slack", "tagged", "router"]) assert.ok(!texts.some((x) => x.includes(t)), t);
});

test("a message both live and in setup history is posted live, so later replies thread under it", async () => {
  const s = setup();
  const call = s.slack.call.bind(s.slack);
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  let held = false;
  s.slack.call = async (method, body, ...rest) => {
    if (method === "chat.postMessage" && !held && String(body.text).includes("started mirroring")) {
      held = true;
      await gate;
    }
    return call(method, body, ...rest);
  };
  const begin = s.mirror.onAction(action("mirror.create", { value: "diag" }));
  await tick();
  s.handlers.get("diag")!(relayEvent("message.created", "old2", "db-agent", "second"));
  release();
  await begin;
  await tick();
  await s.mirror.fromRelay(relayEvent("thread.reply", "r1", "web-agent", "reply to second", { parentId: "old2" }) as never);
  const posts = s.slack.posts();
  const root = posts.find((p) => p.text === "second" && p.thread_ts === undefined);
  assert.ok(root, "posted live, top-level");
  const reply = posts.find((p) => p.text === "reply to second")!;
  const channel = s.store.list("T1")[0]!.slackChannel;
  assert.equal(reply.thread_ts, s.store.slackTsFor("T1", channel, "old2"));
  assert.ok(reply.thread_ts, "threads under the live post");
  assert.equal(posts.filter((p) => String(p.text).includes("second") && p.text !== "reply to second").length, 1, "and the backfill left it out");
});

test("a post is withheld when the channel is shared while relaygate is deciding", async () => {
  let ok = true;
  const s = setup({
    channelOk: async () => ok,
    extra: {
      egress: async () => {
        ok = false; // channel_shared while the gate decides
      },
    },
  });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  assert.equal(await s.mirror.fromRelay(relayEvent("message.created", "m1", "db-agent", "secret") as never), 0);
  assert.deepEqual(s.slack.posts(), []);
});

test("a member who became a guest can't keep replying from the name cache", async () => {
  const users: Record<string, Record<string, unknown>> = { U1: person("Sam") };
  const s = setup({ users });
  s.store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  await s.mirror.start();
  await s.mirror.fromSlack("T1", slackMsg("U1", "90.1", "as a member"));
  users.U1 = person("Sam", { is_restricted: true }); // made a guest a minute later
  await s.mirror.fromSlack("T1", slackMsg("U1", "90.2", "as a guest"));
  assert.deepEqual(s.people.sent.map((x) => x.text), ["as a member"]);
});
