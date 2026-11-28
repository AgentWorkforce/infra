import assert from "node:assert/strict";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import jpeg from "jpeg-js";
import { PNG } from "pngjs";
import { AgentLooks, decodeImage, HARNESS_LOGOS, harnessOf, renderBadge, type Rgba } from "../src/mirror-avatar.ts";
import { Mirror, ownerBlocks, type MirrorRelay } from "../src/mirror.ts";
import { MirrorStore } from "../src/mirror-store.ts";

const assetsDir = join(dirname(fileURLToPath(import.meta.url)), "..", "assets", "harness");

function solid(w: number, h: number, rgba: [number, number, number, number]): Rgba {
  const data = new Uint8Array(w * h * 4);
  for (let i = 0; i < w * h; i++) data.set(rgba, i * 4);
  return { width: w, height: h, data };
}

function px(png: Buffer, x: number, y: number): number[] {
  const img = PNG.sync.read(png);
  const i = (y * img.width + x) * 4;
  return [...img.data.subarray(i, i + 4)];
}

const redJpeg = () => Buffer.from(jpeg.encode({ width: 72, height: 72, data: Buffer.from(solid(72, 72, [220, 20, 20, 255]).data) }, 90).data);

test("harness: from session_kind, then the cli, then the agent name, as Desktop reads it", () => {
  assert.equal(harnessOf("api-work", { session_kind: "claude-terminal" }), "claude");
  assert.equal(harnessOf("x", { session_kind: "claude-cloud" }), "claude");
  assert.equal(harnessOf("x", { session_kind: "grok-open" }), "grok");
  assert.equal(harnessOf("x", { session_kind: "cursor-cli" }), "cursor");
  // Inherited object keys are not session kinds.
  assert.equal(harnessOf("x", { session_kind: "constructor" }), null);
  assert.equal(harnessOf("x", { session_kind: "toString", cli: "codex" }), "codex");
  assert.equal(harnessOf("x", { session_kind: "capy" }), "capy");
  assert.equal(harnessOf("x", { session_kind: "codex" }), "codex");
  assert.equal(harnessOf("x", { cli: "/usr/local/bin/claude-code --resume" }), "claude");
  assert.equal(harnessOf("x", { cli: "cursor-agent" }), "cursor");
  assert.equal(harnessOf("codex-test-node-848f43", {}), "codex");
  assert.equal(harnessOf("db-agent", {}), null);
  assert.equal(harnessOf("db-agent", { session_kind: "weird" }), null);
});

test("badge: the logo fills the square, the owner's photo sits in a white-ringed circle bottom-right", () => {
  const png = renderBadge(solid(96, 96, [0, 0, 255, 255]), decodeImage(redJpeg()));
  const img = PNG.sync.read(png);
  assert.equal(img.width, 96);
  assert.deepEqual(px(png, 10, 10), [0, 0, 255, 255]); // logo
  const [r, g, b] = px(png, 72, 72); // badge centre: the photo
  assert.ok(r! > 180 && g! < 70 && b! < 70, `badge centre ${r},${g},${b}`);
  const ring = px(png, 72, 52); // top of the badge: the white ring
  assert.ok(ring[0]! > 230 && ring[1]! > 230 && ring[2]! > 230, `ring ${ring}`);
  // A transparent logo corner stays transparent outside the badge.
  const clear = renderBadge(solid(48, 48, [0, 0, 0, 0]), decodeImage(redJpeg()));
  assert.equal(px(clear, 2, 2)[3], 0);
  assert.equal(px(clear, 72, 72)[3], 255);
  // The bundled logos decode.
  for (const f of new Set(Object.values(HARNESS_LOGOS))) {
    assert.equal(decodeImage(new AgentLooks({ assetsDir, agent: async () => null, slack: { call: async () => ({}) }, store: new MirrorStore(new DatabaseSync(":memory:")) }).logo(f)!).width, 512);
  }
  assert.throws(() => decodeImage(Buffer.from("<svg/>")), /not a PNG or JPEG/);
});

function looks(o: { publicUrl?: string; logoBaseUrl?: string; meta?: Record<string, unknown>; member?: boolean; slackFails?: string; photoHost?: string }) {
  const calls: string[] = [];
  const fetched: string[] = [];
  const store = new MirrorStore(new DatabaseSync(":memory:"));
  const l = new AgentLooks({
    assetsDir,
    publicUrl: o.publicUrl,
    logoBaseUrl: o.logoBaseUrl,
    store,
    agent: async (name) => (name === "gone" ? null : { metadata: o.meta ?? { session_kind: "claude-terminal", cloud_user_id: "user_1", owner_name: "sam-card" } }),
    member: o.member === false ? undefined : async (id) => (id === "user_1" ? { name: "Sam Rivera", email: "sam@example.com" } : null),
    slack: {
      call: async (method, body) => {
        calls.push(`${method} ${JSON.stringify(body)}`);
        if (o.slackFails) throw Object.assign(new Error(o.slackFails), { code: o.slackFails });
        return { ok: true, user: { id: "U1", profile: { display_name: "Sam", image_192: `https://${o.photoHost ?? "avatars.slack-edge.com"}/sam_192.jpg` } } };
      },
    },
    fetch: (async (u: URL) => {
      fetched.push(String(u));
      return new Response(redJpeg(), { status: 200 });
    }) as unknown as typeof fetch,
  });
  return { l, calls, fetched, store };
}

test("look: Claude Code logo, owner from relay-control and Slack, badged avatar served by the router", async () => {
  const { l, calls, fetched, store } = looks({ publicUrl: "https://slack.example.com/" });
  const look = await l.look("db-agent", "agent");
  assert.equal(look.username, "db-agent · Sam");
  assert.equal(look.harness, "claude");
  assert.equal(look.harnessLabel, "Claude Code");
  assert.deepEqual(look.owner, { name: "Sam", slackUser: "U1", image: "https://avatars.slack-edge.com/sam_192.jpg" });
  const m = /^https:\/\/slack\.example\.com\/mirror\/avatars\/([0-9a-f]{32})\.png$/.exec(look.iconUrl ?? "");
  assert.ok(m, look.iconUrl);
  assert.ok(l.avatar(m[1]!)!.length > 100);
  assert.ok(store.avatar(m[1]!));
  assert.deepEqual(fetched, ["https://avatars.slack-edge.com/sam_192.jpg"]);
  assert.match(calls[0]!, /^users\.lookupByEmail .*sam@example\.com/);
  // Cached: a second post asks nothing.
  await l.look("db-agent", "agent");
  assert.equal(calls.length, 1);
  assert.equal(fetched.length, 1);
});

test("look: without a public URL the badge is off; logos can come from logoBaseUrl", async () => {
  const none = await looks({}).l.look("db-agent");
  assert.equal(none.iconUrl, undefined);
  assert.equal(none.iconEmoji, ":robot_face:");
  assert.equal(none.username, "db-agent · Sam"); // the owner still shows in the name and the context line
  const cdn = await looks({ logoBaseUrl: "https://cdn.example.com/logos/" }).l.look("db-agent");
  // Versioned like the router-hosted logos, so Slack fetches changed art again.
  assert.match(cdn.iconUrl!, /^https:\/\/cdn\.example\.com\/logos\/claude\.png\?v=[0-9a-f]{10}$/);
});

test("look: owner fallbacks, unknown harnesses and humans", async () => {
  // No relay-control access: the name from the agent card, no photo, so the plain logo.
  const noMembers = await looks({ publicUrl: "https://r.example.com", member: false }).l.look("db-agent");
  assert.deepEqual(noMembers.owner, { name: "sam-card" });
  assert.match(noMembers.iconUrl ?? "", /^https:\/\/r\.example\.com\/mirror\/logos\/claude\.png\?v=[0-9a-f]{10}$/);
  // users:read.email missing: relay-control's name, no photo.
  const noScope = await looks({ publicUrl: "https://r.example.com", slackFails: "missing_scope" }).l.look("db-agent");
  assert.deepEqual(noScope.owner, { name: "Sam Rivera" });
  // A photo somewhere other than Slack's CDN is never fetched: plain logo.
  const odd = looks({ publicUrl: "https://r.example.com", photoHost: "169.254.169.254" });
  const oddLook = await odd.l.look("db-agent");
  assert.match(oddLook.iconUrl ?? "", /^https:\/\/r\.example\.com\/mirror\/logos\/claude\.png\?v=[0-9a-f]{10}$/);
  assert.deepEqual(odd.fetched, []);
  // No harness, no owner: name and robot.
  const bare = await looks({ publicUrl: "https://r.example.com", meta: {} }).l.look("db-agent");
  assert.deepEqual(bare, { username: "db-agent", iconEmoji: ":robot_face:" });
  const gone = await looks({ publicUrl: "https://r.example.com" }).l.look("gone");
  assert.equal(gone.username, "gone");
  // Every harness relay-node knows has a tile, remote ones and Oh My Pi included.
  const capy = await looks({ publicUrl: "https://r.example.com", meta: { session_kind: "capy" } }).l.look("t1");
  assert.match(capy.iconUrl ?? "", /^https:\/\/r\.example\.com\/mirror\/logos\/capy\.png\?v=[0-9a-f]{10}$/);
  assert.equal(capy.harnessLabel, "Capy");
  const omp = await looks({ publicUrl: "https://r.example.com", meta: { session_kind: "omp" } }).l.look("t1");
  assert.match(omp.iconUrl ?? "", /^https:\/\/r\.example\.com\/mirror\/logos\/pi\.png\?v=[0-9a-f]{10}$/);
  assert.equal(omp.harnessLabel, "Oh My Pi");
  for (const kind of ["droid", "pi", "omp", "codex", "claude-terminal", "claude-cloud", "grok", "grok-open", "opencode", "muse-open", "opencode-open", "devin", "cursor-cli", "copilot", "openclaw", "hermes", "antigravity", "capy", "cursor-cloud", "replicas"]) {
    const h = harnessOf("x", { session_kind: kind });
    assert.ok(h && HARNESS_LOGOS[h], `no tile for session_kind ${kind}`);
  }
  assert.deepEqual(await looks({}).l.look("ann", "human"), { username: "ann", iconEmoji: ":bust_in_silhouette:" });
});

test("only bundled logos and rendered badges are served", () => {
  const { l } = looks({});
  assert.ok(l.logo("claude.png"));
  assert.equal(l.logo("../../package.json"), null);
  assert.equal(l.logo("evil.png"), null);
  assert.equal(l.logo("../harness/claude.png"), null);
  assert.equal(l.avatar("0".repeat(32)), null);
  assert.equal(l.avatar("../ledger"), null);
});

test("owner line: sections, then a context line with the photo; plain text when too long", () => {
  const look = { username: "db-agent · Sam", harnessLabel: "Claude Code", owner: { name: "Sam <x>", image: "https://avatars.slack-edge.com/s.jpg" } };
  const blocks = ownerBlocks("hello", look)!;
  assert.deepEqual(blocks[0], { type: "section", text: { type: "mrkdwn", text: "hello" } });
  assert.deepEqual(blocks[1], {
    type: "context",
    elements: [
      { type: "image", image_url: "https://avatars.slack-edge.com/s.jpg", alt_text: "Sam <x>" },
      { type: "mrkdwn", text: "Sam &lt;x&gt;'s agent · Claude Code" },
    ],
  });
  const long = ownerBlocks(`${"a".repeat(2000)}\n${"b".repeat(2000)}`, look)!;
  assert.equal(long.length, 3);
  assert.equal(ownerBlocks("x".repeat(39000 * 4), look), null);
  assert.equal(ownerBlocks("hi", { username: "x" }), null);
});

test("mirror posts: avatar and name from the look; the owner line once per run of the same agent", async () => {
  const store = new MirrorStore(new DatabaseSync(":memory:"));
  store.upsert({ team: "T1", slackChannel: "CMIR", relayChannel: "diag", mode: "rw", createdBy: "U1" });
  const posts: Array<Record<string, unknown>> = [];
  let n = 0;
  const relay: MirrorRelay = {
    channels: { list: async () => [{ name: "diag" }], join: async () => undefined, leave: async () => undefined },
    subscribe: () => ({ unsubscribe() {} }),
    messages: async () => [],
  };
  const mirror = new Mirror({
    store,
    relay,
    slack: { call: async (method, body) => (method === "chat.postMessage" ? (posts.push(body), { ok: true, ts: `${++n}.0` }) : { ok: true }) },
    connectPerson: async () => {
      throw new Error("unused");
    },
    selfName: "slack-router",
    botUserId: "UBOT",
    looks: {
      look: async (name) =>
        name === "db-agent"
          ? { username: "db-agent · Sam", iconUrl: "https://r.example.com/mirror/avatars/abc.png", harnessLabel: "Claude Code", owner: { name: "Sam" } }
          : { username: name, iconEmoji: ":robot_face:" },
    },
  });
  await mirror.start();
  const ev = (id: string, agentName: string, extra: Record<string, unknown> = {}) => ({ type: "message.created", channel: "diag", ...extra, message: { id, agentName, agentType: "agent", text: `msg ${id}` } });
  await mirror.fromRelay(ev("m1", "db-agent"));
  await mirror.fromRelay(ev("m2", "db-agent"));
  await mirror.fromRelay({ ...ev("m3", "db-agent"), type: "thread.reply", parentId: "m1" });
  await mirror.fromRelay(ev("m4", "web-agent"));
  await mirror.fromRelay(ev("m5", "db-agent"));
  assert.equal(posts[0]!.username, "db-agent · Sam");
  assert.equal(posts[0]!.icon_url, "https://r.example.com/mirror/avatars/abc.png");
  assert.equal(posts[0]!.icon_emoji, undefined);
  assert.ok(posts[0]!.blocks, "first message from db-agent carries the owner line");
  assert.equal(posts[1]!.blocks, undefined, "same agent again: no repeat");
  assert.equal(posts[2]!.blocks, undefined, "thread replies never carry it");
  assert.equal(posts[3]!.icon_emoji, ":robot_face:");
  assert.equal(posts[3]!.blocks, undefined, "no owner, no line");
  assert.ok(posts[4]!.blocks, "db-agent after another speaker: the line again");
});
