// Entrypoint. ROLE=router runs the Slack app + ledger + orchestrator;
// ROLE=host runs the per-thread agents. Both are long-running relay agents.
import { readFileSync } from "node:fs";
import { once } from "node:events";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { dirname, join } from "node:path";
import { mkdirSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { AgentHost, claudeTurn } from "./host.ts";
import { requireInboxAbsent, SlackInbox } from "./inbox.ts";
import { Ledger } from "./ledger.ts";
import { ClaudeOrchestrator, DeterministicOrchestrator, ThreadPolicy, type KnownAgent, type Orchestrator } from "./orchestrator.ts";
import { connectAgent, ensureChannel, scopedSecret } from "./relay.ts";
import { Router } from "./router.ts";
import { checkWithRetry, inboxStreamId, kbStreamId, RelaygateClient, slackStreamId } from "./gate.ts";
import { oauthServersFromEnv, TokenSource } from "./mcp.ts";
import { ingestFromEnv } from "./ingest-config.ts";
import { EnrollmentCredential, SessionUploader } from "./sessions-upload.ts";
import { MemberDirectory, SessionReadCredential, SessionsReadProxy } from "./sessions-read.ts";
import { sessionsMcpServer } from "./sessions-mcp.ts";
import { agentsMcpServer, GATED_RELAYCAST_DENIED } from "./agents-mcp.ts";
import { channelMessageOf, ChannelDirectory, normalizeSlackEvent, SlackWeb, SocketModeClient, verifySlackSignature, type SlackEventEnvelope } from "./slack.ts";
import { Mirror, toRelayEvent, type MirrorRelay } from "./mirror.ts";
import { MirrorStore } from "./mirror-store.ts";
import { AgentLooks } from "./mirror-avatar.ts";

const env = process.env;
const log = (m: string) => console.log(`${new Date().toISOString()} [${env.ROLE ?? "?"}] ${m}`);

function secret(name: string, required = true): string {
  const file = env[`${name}_FILE`];
  const v = file ? readFileSync(file, "utf8").trim() : (env[name] ?? "").trim();
  if (!v && required) throw new Error(`${name} (or ${name}_FILE) is required`);
  return v;
}

function int(name: string, dflt: number): number {
  const v = Number(env[name] ?? "");
  return Number.isFinite(v) && v > 0 ? v : dflt;
}

// relaygate (opt-in): agents register through it and every Relaycast call goes
// through it; the workspace key is then never needed (or present).
const gateUrl = (env.RELAYGATE_URL ?? "").trim();
const relayBase = gateUrl || (env.RELAYCAST_BASE_URL ?? "");
function relaygate(): RelaygateClient | undefined {
  return gateUrl ? new RelaygateClient({ url: gateUrl, enrollmentKey: secret("RELAYGATE_ENROLLMENT_KEY") }) : undefined;
}
/** The workspace key (direct mode) and the stable secret agent identities are recovered with. */
function identity(): { workspaceKey: string; proofSecret: string } {
  if (gateUrl) return { workspaceKey: "", proofSecret: secret("AGENT_IDENTITY_SECRET") };
  const workspaceKey = secret("RELAYCAST_WORKSPACE_KEY");
  return { workspaceKey, proofSecret: secret("AGENT_IDENTITY_SECRET", false) || workspaceKey };
}
const channel = (env.RELAY_CHANNEL ?? "slack").replace(/^#/, "");
const routerName = env.ROUTER_AGENT_NAME ?? "slack-router";

/** SDK events arrive camelized; older engines send snake_case. Accept both. */
export const toEvent = toRelayEvent;

type Health = { ready: () => boolean; extra?: (req: IncomingMessage, res: ServerResponse) => boolean };

export async function serve(port: number, h: Health, afterBind?: () => Promise<void>): Promise<void> {
  const server = createServer((req, res) => {
    if (h.extra?.(req, res)) return;
    if (req.url === "/healthz") return void res.writeHead(200).end("ok");
    if (req.url === "/readyz") return void res.writeHead(h.ready() ? 200 : 503).end(h.ready() ? "ready" : "not ready");
    res.writeHead(404).end();
  });
  await once(server.listen(port), "listening");
  log(`listening on :${port}`);
  await afterBind?.();
}

async function runRouter(): Promise<void> {
  const { workspaceKey, proofSecret } = identity();
  const gate = relaygate();
  if (gate) log(`relaygate: on (${gate.url})`);
  const botToken = secret("SLACK_BOT_TOKEN");
  const mode = (env.SLACK_MODE ?? "socket") as "socket" | "http";
  const allowed = new Set((env.SLACK_ALLOWED_CHANNELS ?? "").split(",").map((s) => s.trim()).filter(Boolean));
  const allowDms = env.SLACK_ALLOW_DMS === "true";

  const ledgerPath = env.LEDGER_PATH ?? "/data/ledger.sqlite";
  mkdirSync(dirname(ledgerPath), { recursive: true });
  const ledger = new Ledger(ledgerPath);
  if (!["true", "false"].includes(env.SLACK_DURABLE_INBOX ?? "false")) throw new Error("Invalid SLACK_DURABLE_INBOX");
  const durable = env.SLACK_DURABLE_INBOX === "true";
  if (durable && (mode !== "socket" || env.MIRROR_ENABLED === "true" || ledgerPath === ":memory:" || !ledgerPath)) {
    throw new Error("Durable Slack intake requires Socket Mode, a persistent ledger and mirrors off");
  }
  if (!durable) requireInboxAbsent(ledger.db);
  const slack = new SlackWeb(botToken, env.SLACK_API_URL, durable ? 20_000 : undefined);
  const me = await slack.authTest();
  log(`slack bot ${me.userId} in team ${me.teamId}; mode ${mode}; channels ${allowed.size ? [...allowed].join(",") : "(any the bot is in)"}`);

  const { agent, relay: routerRelay, token: routerToken } = await connectAgent({ baseUrl: relayBase, workspaceKey, name: routerName, persona: "Slack router", proofSecret, log, gate });
  await ensureChannel(agent, channel, "Slack threads routed to agents");

  const known: KnownAgent[] = env.KNOWN_AGENTS_JSON ? (JSON.parse(env.KNOWN_AGENTS_JSON) as KnownAgent[]) : [];
  const anthropicKey = secret("ANTHROPIC_API_KEY", false);
  const prefix = env.AGENT_PREFIX ?? "slack";
  const model: Orchestrator = anthropicKey && env.ORCHESTRATOR !== "deterministic"
    ? new ClaudeOrchestrator({ apiKey: anthropicKey, model: env.ORCHESTRATOR_MODEL ?? "claude-fable-5-2", known, prefix, log })
    : new DeterministicOrchestrator(prefix);
  const allowReuse = env.ALLOW_AGENT_REUSE === "true";
  const orchestrator = new ThreadPolicy({ inner: model, known, allowReuse, prefix, log });
  log(`routing: one agent per thread${allowReuse ? " (reuse allowed)" : ""}; pinned agents: ${known.map((k) => k.name).join(", ") || "none"}`);

  const router = new Router({
    durableInbox: durable,
    ledger,
    relay: agent,
    slack,
    orchestrator,
    channel,
    selfName: routerName,
    log,
    ackReaction: env.SLACK_ACK_REACTION ?? "eyes",
    // Slack posts don't pass through relaygate, so each one is asked about first.
    egress: gate ? (ref, text) => checkWithRetry(gate, routerToken, { op: "w", resource: { kind: "stream", id: slackStreamId(ref) }, content: text }) : undefined,
  });

  agent.subscribe([channel], (raw: unknown) => {
    void router.fromRelay(toEvent(raw as Record<string, unknown>)).catch((err) => log(`relay -> slack failed: ${(err as Error).message}`));
  });

  const refuseShared = env.SLACK_REFUSE_SHARED_CHANNELS !== "false";
  const directory = new ChannelDirectory(slack);
  // A mirror never lands in a channel shared outside the workspace (fail closed when Slack can't say).
  // It asks before every post, trusting an answer for 15 seconds at most (about four conversations.info
  // calls a minute per busy mirror, and checks made at once share one call); channel_shared drops the answer sooner. A pending share already
  // counts as shared, so the channel is refused before the other organization accepts and can read it.
  const mirrorChannelOk = async (id: string): Promise<boolean> => {
    if (!refuseShared) return true;
    return directory.get(id, { maxAgeMs: 15_000 }).then((info) => !info.isShared, () => false);
  };
  const mirrored = env.MIRROR_ENABLED === "true" ? channelMirror({ ledger, ledgerPath, agent, routerRelay, slack, me, gate, routerToken, routerName, channel, mirrorChannelOk }) : null;
  const mirror = mirrored?.mirror ?? null;
  if (mirror) await mirror.start();
  // Continuous ingest of channel messages into a knowledge base over MCP.
  const ingestCfg = ingestFromEnv(env, {
    durableInbox: durable,
    log,
    // Knowledge-base writes are egress relaygate can't see either.
    beforeWrite: gate
      ? (server, slug, text) => checkWithRetry(gate, routerToken, { op: "w", resource: { kind: "stream", id: kbStreamId(server, slug) }, content: text })
      : undefined,
  });
  const ingest = ingestCfg?.ingest ?? null;
  const ingestPrivate = ingestCfg?.privateChannels ?? false;
  log(`ingest: ${ingestCfg ? ingestCfg.describe : "off"}; shared channels ${refuseShared ? "refused" : "allowed"}`);

  // Channels shared outside the workspace are refused for answers and ingest
  // (needs channels:read / groups:read). Fail closed when Slack can't say.
  const channelOk = async (id: string): Promise<{ ok: boolean; name: string; isPrivate: boolean; known: boolean }> => {
    if (allowed.size > 0 && !allowed.has(id)) return { ok: false, name: id, isPrivate: true, known: false };
    // Ingest needs the channel's real name and privacy to pick its source, so
    // look it up whenever ingest is on, not only to refuse shared channels.
    if (!refuseShared && ingest === null) return { ok: true, name: id, isPrivate: true, known: false };
    try {
      const info = await directory.get(id);
      return { ok: !refuseShared || !info.isShared, name: info.name, isPrivate: info.isPrivate, known: true };
    } catch (err) {
      if (durable) throw new Error("Slack channel details unavailable");
      log(`channel ${id}: info unavailable (${(err as Error).message}); ${refuseShared ? "refusing" : "answering without ingest"}`);
      return { ok: !refuseShared, name: id, isPrivate: true, known: false };
    }
  };

  const handle = async (p: SlackEventEnvelope) => {
    const team = p.team_id ?? me.teamId;
    // A channel was just shared outside the workspace: stop trusting its cached "not shared".
    if (p.event?.type === "channel_shared" && typeof p.event.channel === "string") directory.forget(p.event.channel);
    if (mirror && p.event) {
      const ev = p.event;
      if (ev.type === "app_home_opened" && ev.tab === "home" && typeof ev.user === "string") return void (await mirror.publishHome(team, ev.user));
      if (ev.type === "member_joined_channel" && ev.user === me.userId && typeof ev.channel === "string") {
        if (await mirrorChannelOk(ev.channel)) await mirror.onBotJoined(team, ev.channel);
        return;
      }
      // A mirrored channel's messages belong to the mirror, not the thread router.
      if (typeof ev.channel === "string" && mirror.isMirrored(team, ev.channel)) {
        if (!(await mirrorChannelOk(ev.channel))) return void log(`ignored message in mirrored ${ev.channel} (shared outside the workspace)`);
        // Ingest still sees it, on the same terms as any other channel (slack.allowedChannels included).
        const cm = ingest ? channelMessageOf(ev, me.userId) : null;
        if (cm && ingest) {
          const g = await channelOk(ev.channel);
          if (g.ok && g.known && (!g.isPrivate || ingestPrivate)) {
            void ingest.add({ ...cm, channelName: g.name, isPrivate: g.isPrivate }).catch((err) => log(`ingest failed in #${g.name}: ${(err as Error).message}`));
          }
        }
        await mirror.fromSlack(team, ev);
        return;
      }
    }
    const cm = ingest ? channelMessageOf(p.event, me.userId) : null;
    const m = normalizeSlackEvent(p.event, {
      botUserId: me.userId,
      teamId: team,
      isTrackedThread: (ch, ts) => router.isTrackedThread(team, ch, ts),
    });
    if (!m && !cm) return;
    if (m?.kind === "dm") {
      if (!allowDms) return void log(`ignored dm (DMs off)`);
      return void (await router.fromSlack({ ...m, team }));
    }
    const id = (m ?? cm)!.channel;
    const gate = await channelOk(id);
    if (!gate.ok) return void log(`ignored message in ${id} (not allowed or shared)`);
    // In durable mode, settle both independent effects before retiring the envelope.
    const write = cm && ingest && gate.known && (!gate.isPrivate || ingestPrivate)
      ? ingest.add({ ...cm, channelName: gate.name, isPrivate: gate.isPrivate })
      : undefined;
    if (durable) {
      const results = await Promise.allSettled([write, m && router.fromSlack({ ...m, team })]);
      if (results.some(r => r.status === "rejected")) throw new Error("Incomplete Slack delivery");
    } else {
      void write?.catch((err) => log(`ingest failed in #${gate.name}: ${(err as Error).message}`));
      if (m) await router.fromSlack({ ...m, team });
    }
  };
  const onEnvelope = (p: SlackEventEnvelope) => {
    void handle(p).catch((err) => log(`slack -> relay failed: ${(err as Error).message}`));
  };

  const onInteractive = (p: Record<string, unknown>) => {
    void mirror?.onAction(p).catch((err) => log(`mirror action failed: ${(err as Error).message}`));
  };

  const appToken = mode === "socket" ? secret("SLACK_APP_TOKEN") : "";
  const inbox = durable ? new SlackInbox({
    db: ledger.db, team: me.teamId, bot: me.userId, keyHex: secret("SLACK_INBOX_KEY"),
    allowed, allowDms, handle, log,
  }) : null;
  let socket: SocketModeClient | null = null;
  if (mode === "socket") {
    socket = new SocketModeClient({
      web: slack, appToken, onEnvelope, onInteractive, log,
      onConnected: () => inbox?.start(),
      ...(inbox ? { beforeAck: (p: SlackEventEnvelope) => {
        // Revoke cached access immediately, even if a prior turn is waiting on Slack.
        if (p.event?.type === "channel_shared" && typeof p.event.channel === "string") directory.forget(p.event.channel);
        inbox.accept(p);
      } } : {}),
    });
    if (!inbox) await socket.start();
  }
  const signingSecret = mode === "http" ? secret("SLACK_SIGNING_SECRET") : "";

  const idleMs = int("IDLE_RELEASE_MINUTES", 30) * 60_000;
  setInterval(() => {
    const released = router.sweepIdle(idleMs);
    if (released.length) log(`ledger: released ${released.join(", ")}`);
  }, 60_000).unref();

  await serve(int("PORT", 8080), {
    ready: () => (socket ? socket.connected : true) && (!inbox || inbox.ready()),
    extra: (req, res) => {
      if (req.method === "GET" && req.url === "/ledger/roster") {
        res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(ledger.roster(), null, 2));
        return true;
      }
      if (req.method === "GET" && req.url === "/ledger/mirrors") {
        res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(mirror ? new MirrorStore(ledger.db).list() : [], null, 2));
        return true;
      }
      // Agent avatars for Slack (public when the router is: Slack fetches them itself).
      const img = req.method === "GET" && mirrored ? /^\/mirror\/(logos|avatars)\/([A-Za-z0-9._-]+?)(?:\.png)?$/.exec((req.url ?? "").split("?")[0]!) : null;
      if (img) {
        const png = img[1] === "logos" ? mirrored!.looks.logo(`${img[2]}.png`) : mirrored!.looks.avatar(img[2]!);
        if (!png) {
          res.writeHead(404).end();
          return true;
        }
        res.writeHead(200, { "content-type": "image/png", "cache-control": img[1] === "avatars" ? "public, max-age=31536000, immutable" : "public, max-age=86400", "x-content-type-options": "nosniff" }).end(png);
        return true;
      }
      if (req.method === "GET" && req.url?.startsWith("/ledger/events")) {
        res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(ledger.events(200), null, 2));
        return true;
      }
      if (mode === "http" && req.method === "POST" && (req.url === "/slack/events" || req.url === "/slack/interactivity")) {
        readSignedSlackBody(req, res, signingSecret, (body) => {
          if (req.url === "/slack/interactivity") {
            // Block Kit actions arrive form-encoded: payload=<json>.
            let payload: Record<string, unknown>;
            try {
              payload = JSON.parse(new URLSearchParams(body).get("payload") ?? "") as Record<string, unknown>;
            } catch {
              return void res.writeHead(400).end();
            }
            res.writeHead(200).end();
            onInteractive(payload);
            return;
          }
          let p: SlackEventEnvelope;
          try {
            p = JSON.parse(body) as SlackEventEnvelope;
          } catch {
            return void res.writeHead(400).end();
          }
          if (p.type === "url_verification") return void res.writeHead(200, { "content-type": "text/plain" }).end(p.challenge ?? "");
          res.writeHead(200).end();
          if (p.type === "event_callback") onEnvelope(p);
        });
        return true;
      }
      return false;
    },
  }, inbox && socket ? () => socket.start() : undefined);
}

/**
 * Reads a Slack request body and checks its signature, then hands it on.
 * Bounded before the signature check: an unsigned caller can't make the
 * router buffer an arbitrarily large body.
 */
function readSignedSlackBody(req: IncomingMessage, res: ServerResponse, signingSecret: string, onBody: (body: string) => void): void {
  const MAX_BODY = 1024 * 1024;
  const chunks: Buffer[] = [];
  let size = 0;
  let tooLarge = false;
  req.on("data", (c: Buffer) => {
    if (tooLarge) return;
    size += c.length;
    if (size > MAX_BODY) {
      tooLarge = true;
      res.writeHead(413, { connection: "close" }).end();
      req.destroy();
      return;
    }
    chunks.push(c);
  });
  req.on("end", () => {
    if (tooLarge) return;
    // Decoded once, whole: a multibyte character split across chunks stays intact for the signature.
    const body = Buffer.concat(chunks).toString("utf8");
    const ok = verifySlackSignature({
      signingSecret,
      timestamp: req.headers["x-slack-request-timestamp"] as string | undefined,
      signature: req.headers["x-slack-signature"] as string | undefined,
      rawBody: body,
    });
    if (!ok) return void res.writeHead(401).end();
    onBody(body);
  });
}

/**
 * The channel mirror (MIRROR_ENABLED=true): relay channels shown in Slack
 * channels, with Slack people talking back as their own relay participants.
 * Behind relaygate it is read-only: people's relay identities would bypass
 * the gate's enrollment.
 */
function channelMirror(o: {
  ledger: Ledger;
  ledgerPath: string;
  agent: Awaited<ReturnType<typeof connectAgent>>["agent"];
  routerRelay: Awaited<ReturnType<typeof connectAgent>>["relay"];
  slack: SlackWeb;
  me: { userId: string };
  gate: RelaygateClient | undefined;
  routerToken: string;
  routerName: string;
  channel: string;
  mirrorChannelOk: (id: string) => Promise<boolean>;
}): { mirror: Mirror; looks: AgentLooks } {
  const { workspaceKey, proofSecret } = identity();
  const readOnly = Boolean(o.gate) || env.MIRROR_READ_ONLY === "true";
  const admins = new Set((env.MIRROR_ADMINS ?? "").split(",").map((s) => s.trim()).filter(Boolean));
  const prefix = (env.MIRROR_CHANNEL_PREFIX ?? "relay").trim() || "relay";
  log(`mirror: on (#${prefix}-<name>; ${readOnly ? "read-only" : "read-write"}${o.gate ? " behind relaygate" : ""}; admins ${admins.size ? [...admins].join(",") : "any full member"})`);
  const relay: MirrorRelay = {
    channels: {
      list: () => o.agent.channels.list() as Promise<Array<{ name: string; topic?: string | null; isArchived?: boolean }>>,
      join: (name) => o.agent.channels.join(name),
      leave: (name) => o.agent.channels.leave(name),
    },
    subscribe: (channels, onMessage) => o.agent.subscribe(channels, onMessage),
    messages: (ch, opts) => o.agent.messages(ch, opts) as Promise<Array<{ id: string; agentName?: string; text?: string; createdAt?: string; data?: Record<string, unknown> }>>,
  };
  const gate = o.gate;
  const store = new MirrorStore(o.ledger.db);
  const looks = new AgentLooks({
    assetsDir: join(dirname(fileURLToPath(import.meta.url)), "..", "assets", "harness"),
    publicUrl: (env.MIRROR_PUBLIC_URL ?? "").trim() || undefined,
    logoBaseUrl: (env.MIRROR_LOGO_BASE_URL ?? "").trim() || undefined,
    badges: env.MIRROR_AVATAR_BADGES !== "false",
    agent: async (name) => (await o.routerRelay.agents.get(name)) as { metadata?: Record<string, unknown> },
    member: mirrorMembers(o.ledgerPath),
    slack: o.slack,
    store,
    log,
  });
  log(`mirror avatars: logos ${env.MIRROR_LOGO_BASE_URL ? "from MIRROR_LOGO_BASE_URL" : env.MIRROR_PUBLIC_URL ? "served by the router" : "off (no public URL: emoji)"}; owner badges ${env.MIRROR_PUBLIC_URL && env.MIRROR_AVATAR_BADGES !== "false" ? "on" : "off"}`);
  const mirror = new Mirror({
    store,
    looks,
    relay,
    slack: o.slack,
    selfName: o.routerName,
    botUserId: o.me.userId,
    prefix,
    admins,
    backfill: Number(env.MIRROR_BACKFILL ?? "20") || 0,
    allowWrites: !readOnly,
    hiddenChannels: new Set([o.channel]),
    channelOk: o.mirrorChannelOk,
    egress: gate ? (ref, text) => checkWithRetry(gate, o.routerToken, { op: "w", resource: { kind: "stream", id: slackStreamId(ref) }, content: text }) : undefined,
    connectPerson: async (name, persona) => {
      // People's proofs come from their own secret: a person can never recover the router's or a thread agent's identity.
      const { agent } = await connectAgent({ baseUrl: relayBase, workspaceKey, name, persona, proofSecret: scopedSecret(proofSecret, "mirror-person"), log, type: "human" });
      return agent;
    },
    log,
  });
  return { mirror, looks };
}

/**
 * Who owns an agent, by its cloud_user_id: the organization's members from relay-control, read with the router's
 * own Desktop enrollment (MIRROR_ENROLLMENT_KEY, exchanged once and kept beside the ledger). Off without one: owners
 * are then named only from the agent's owner_name metadata, without a photo.
 */
function mirrorMembers(ledgerPath: string): ((id: string) => Promise<{ name: string | null; email: string | null } | null>) | undefined {
  const controlUrl = (env.MIRROR_RELAY_CONTROL_URL ?? "").trim();
  const orgId = (env.MIRROR_ORG_ID ?? "").trim();
  if (!controlUrl || !orgId || !secret("MIRROR_ENROLLMENT_KEY", false)) return undefined;
  const directory = new MemberDirectory({
    controlUrl,
    orgId,
    control: new EnrollmentCredential({
      controlUrl,
      enrollmentKey: () => secret("MIRROR_ENROLLMENT_KEY", false),
      stateFile: join(dirname(ledgerPath), "mirror", ".credential.json"),
      hostName: routerName,
    }),
  });
  log(`mirror owners: relay-control members (${controlUrl}, org ${orgId})`);
  return async (id) => (await directory.list()).find((m) => m.id === id) ?? null;
}

/** What session upload and session reads share: the Sessions proxy, the account, and the uploader user's session. */
interface SessionsSettings {
  baseUrl: string;
  orgId: string;
  workspaceId: string;
  controlUrl: string;
  /** The uploader user's relay-control session (from a Desktop enrollment key); one instance, so refreshes never race. */
  credential?: EnrollmentCredential;
}

function sessionsSettings(dataDir: string, hostName: string): SessionsSettings | undefined {
  const upload = env.SESSIONS_UPLOAD === "true";
  const reads = env.SESSIONS_MCP === "true";
  if (!upload && !reads) return undefined;
  if (!gateUrl) {
    log("sessions: upload and agent reads need relaygate (RELAYGATE_URL); off");
    return undefined;
  }
  const orgId = (env.SESSIONS_ORG_ID ?? "").trim();
  const workspaceId = (env.SESSIONS_WORKSPACE_ID ?? "").trim();
  if (!orgId || !workspaceId) throw new Error("SESSIONS_UPLOAD and SESSIONS_MCP need SESSIONS_ORG_ID and SESSIONS_WORKSPACE_ID");
  const baseUrl = (env.SESSIONS_BASE_URL ?? "").trim() || `${gateUrl.replace(/\/$/, "")}/sessions`;
  const controlUrl = (env.RELAY_CONTROL_URL ?? "").trim();
  const credential = controlUrl
    ? new EnrollmentCredential({
        controlUrl,
        // Read when needed: once exchanged, the stored session is used and the key may be gone.
        enrollmentKey: () => secret("SESSIONS_ENROLLMENT_KEY", false),
        stateFile: join(dataDir, "sessions-upload", ".credential.json"),
        hostName,
      })
    : undefined;
  return { baseUrl, orgId, workspaceId, controlUrl, credential };
}

/**
 * Session upload (opt-in, relaygate only): each agent's Claude session goes to relaygate's Sessions proxy with the
 * agent's rg_ token, so the agent owns it and it takes the agent's group. The Sessions credential is either the
 * host's own (a Desktop enrollment key exchanged at relay-control) or relaygate's SESSIONS_TOKEN.
 */
function sessionUploader(s: SessionsSettings | undefined, dataDir: string, hostName: string): SessionUploader | undefined {
  if (!s || env.SESSIONS_UPLOAD !== "true") return undefined;
  log(`sessions: upload on (${s.baseUrl}; credential: ${s.credential ? "host enrollment" : "relaygate SESSIONS_TOKEN"})`);
  return new SessionUploader({ baseUrl: s.baseUrl, stateDir: join(dataDir, "sessions-upload", "cursors"), home: join(dataDir, "home"), orgId: s.orgId, workspaceId: s.workspaceId, credential: s.credential, instance: hostName, log });
}

/**
 * Agent session reads (opt-in, relaygate only): a loopback proxy that adds a read credential minted for the uploader
 * user and forwards each agent's reads to relaygate with the agent's own rg_ token, so relaygate decides as the
 * agent. The credential never reaches an agent (sessions-read.ts).
 */
async function sessionsReadProxy(s: SessionsSettings | undefined, isAgentToken: (t: string) => boolean): Promise<SessionsReadProxy | undefined> {
  if (!s || env.SESSIONS_MCP !== "true") return undefined;
  if (!s.credential) throw new Error("SESSIONS_MCP needs RELAY_CONTROL_URL and SESSIONS_ENROLLMENT_KEY (read credentials are minted as the uploader user)");
  const proxy = new SessionsReadProxy({
    baseUrl: s.baseUrl,
    workspaceId: s.workspaceId,
    credential: new SessionReadCredential({ controlUrl: s.controlUrl, workspaceId: s.workspaceId, control: s.credential }),
    members: new MemberDirectory({ controlUrl: s.controlUrl, orgId: s.orgId, control: s.credential }),
    isAgentToken,
    log,
  });
  await proxy.listen();
  log(`sessions: agent reads on (mcp__sessions, through ${s.baseUrl})`);
  return proxy;
}

async function runHost(): Promise<void> {
  const { workspaceKey, proofSecret } = identity();
  const gate = relaygate();
  if (gate) log(`relaygate: on (${gate.url})`);
  const anthropicKey = secret("ANTHROPIC_API_KEY");
  const dataDir = env.DATA_DIR ?? "/data";
  const hostName = env.HOST_AGENT_NAME ?? "slack-agent-host";
  mkdirSync(join(dataDir, "agents"), { recursive: true });

  const { agent: hostAgent } = await connectAgent({ baseUrl: relayBase, workspaceKey, name: hostName, persona: "Hosts Slack thread agents", proofSecret, log, gate });
  await ensureChannel(hostAgent, channel, "Slack threads routed to agents");

  const listed = env.AGENT_MCP_SERVERS ? env.AGENT_MCP_SERVERS.split(",").map((n) => n.trim()) : null;
  const agentServers = oauthServersFromEnv(env)
    // Unlisted, agents get only read-scoped servers: ingest writers (one per
    // source) are the router's, not the agents'. Listing one opts it in.
    .filter((s) => (listed ? listed.includes(s.name) : !/\bwrite\b/.test(s.scope ?? "")))
    // Behind relaygate, agents only get read-scoped servers: their writes would
    // go straight to the server and never be checked.
    .filter((s) => {
      const writes = /\bwrite\b/.test(s.scope ?? "");
      if (gateUrl && writes) log(`agent MCP server ${s.name}: not given to agents (write scope bypasses relaygate)`);
      return !(gateUrl && writes);
    })
    .map((s) => [s, new TokenSource(s)] as const);
  if (agentServers.length) log(`agent MCP servers: ${agentServers.map(([s]) => s.name).join(", ")}`);
  const mcpEntry = env.RELAYCAST_MCP_ENTRY ?? join(dirname(fileURLToPath(import.meta.url)), "..", "node_modules", "@relaycast", "mcp", "dist", "stdio.js");
  // Path-scoped: an agent reads only its own workdir (./**). With dontAsk,
  // anything else (other agents' workdirs, /proc, env) is refused.
  const tools = (env.AGENT_ALLOWED_TOOLS ?? "Read(./**) Glob(./**) Grep(./**) mcp__relaycast").split(/[\s,]+/).filter(Boolean);
  const settings = sessionsSettings(dataDir, hostName);
  // The rg_ token each hosted agent holds now: only these may read through the proxy.
  const agentTokens = new Map<string, string>();
  const readProxy = await sessionsReadProxy(settings, (t) => [...agentTokens.values()].includes(t));
  if (readProxy && !tools.includes("mcp__sessions")) tools.push("mcp__sessions");
  const sessionsMcpEntry = join(dirname(fileURLToPath(import.meta.url)), "sessions-mcp.ts");
  const denied = (env.AGENT_DISALLOWED_TOOLS ?? "Bash WebFetch WebSearch Read(//proc/**)").split(/[\s,]+/).filter(Boolean);
  // Behind relaygate there is no workspace key (relaygate holds it), so relaycast's agent.list and workspace tools
  // can only fail. The agents see the relay's agents through relaygate as themselves instead (agents-mcp.ts).
  const agentsTools = Boolean(gateUrl) && env.RELAY_AGENTS_MCP !== "false";
  const agentsMcpEntry = join(dirname(fileURLToPath(import.meta.url)), "agents-mcp.ts");
  if (agentsTools) {
    if (!tools.includes("mcp__relay_agents")) tools.push("mcp__relay_agents");
    for (const t of GATED_RELAYCAST_DENIED) if (!denied.includes(t)) denied.push(t);
    log("relay agents: on (mcp__relay_agents, through relaygate as each agent)");
  }
  const uploader = sessionUploader(settings, dataDir, hostName);
  // Behind relaygate every DM answer is checked first, so an agent never even
  // attempts a write the gate hasn't allowed (its proxy checks the send again,
  // against the same policy). REPLY_TO_OUTSIDE can't turn that off: it only
  // means something without relaygate, where there are no groups.
  if (gate && env.REPLY_TO_OUTSIDE === "true") log("host.replyToOutside ignored: behind relaygate a DM is answered only if the gate allows it");
  const host = new AgentHost({
    routerName,
    channel,
    dataDir,
    persona: env.AGENT_PERSONA,
    idleMs: int("IDLE_RELEASE_MINUTES", 15) * 60_000,
    gated: Boolean(gateUrl),
    agentsTools,
    dmCheck: gate ? (token, to, content) => checkWithRetry(gate, token, { op: "w", resource: { kind: "stream", id: inboxStreamId(to) }, content }) : undefined,
    log,
    sessionUpload: uploader ? (u) => uploader.upload(u) : undefined,
    getMessage: (id) => hostAgent.message(id) as never,
    connect: async (name) => {
      const { agent, token } = await connectAgent({ baseUrl: relayBase, workspaceKey, name, persona: "Slack thread agent", proofSecret, log, gate });
      await ensureChannel(agent, channel, "Slack threads routed to agents");
      agentTokens.set(name, token);
      return { client: agent, token };
    },
    // Relay tools bound to the agent's own token, plus any OAuth MCP servers
    // (e.g. a company brain), each with a fresh bearer token per turn.
    mcpConfig: async (name, token) => {
      const mcpServers: Record<string, unknown> = {};
      if (env.RELAYCAST_MCP !== "false") {
        mcpServers.relaycast = {
          command: process.execPath,
          args: [mcpEntry],
          env: { RELAY_BASE_URL: relayBase, RELAY_AGENT_TOKEN: token, RELAY_AGENT_NAME: name, RELAY_SKIP_BOOTSTRAP: "1", RELAYCAST_TELEMETRY_DISABLED: "1" },
        };
      }
      if (agentsTools) mcpServers.relay_agents = agentsMcpServer({ entry: agentsMcpEntry, baseUrl: gateUrl, token });
      if (readProxy) {
        // Read-only Sessions tools as this agent. Only the proxy URL and the agent's own rg_ token go here: the
        // read credential stays in the host process.
        mcpServers.sessions = sessionsMcpServer({ entry: sessionsMcpEntry, proxyUrl: readProxy.url, token });
      }
      for (const [s, tokens] of agentServers) {
        // The built-in sessions and relay_agents servers keep their names: an OAuth server can't replace them.
        if ((s.name === "sessions" || s.name === "relay_agents") && mcpServers[s.name]) {
          log(`agent MCP server ${s.name}: name taken by a built-in server; skipped`);
          continue;
        }
        try {
          mcpServers[s.name] = { type: "http", url: s.url, headers: { Authorization: `Bearer ${await tokens.get()}` } };
        } catch (err) {
          // The agent still answers, without this server, rather than not at all.
          log(`${name}: ${s.name} unavailable this turn (${(err as Error).message})`);
        }
      }
      return Object.keys(mcpServers).length ? { mcpServers } : null;
    },
    runTurn: claudeTurn({
      bin: env.CLAUDE_BIN,
      model: env.AGENT_MODEL ?? "claude-opus-5-5",
      timeoutMs: int("TURN_TIMEOUT_SECONDS", 600) * 1000,
      permissionMode: env.AGENT_PERMISSION_MODE ?? "dontAsk",
      allowedTools: tools,
      disallowedTools: denied,
      env: {
        PATH: env.PATH,
        HOME: join(dataDir, "home"),
        ANTHROPIC_API_KEY: anthropicKey,
        DISABLE_TELEMETRY: "1",
        DISABLE_AUTOUPDATER: "1",
        CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
      },
    }),
  });

  hostAgent.subscribe([channel], (raw: unknown) => {
    void host.onEvent(toEvent(raw as Record<string, unknown>)).catch((err) => log(`agent turn failed: ${(err as Error).message}`));
  });
  // Health first, then re-join known agents in the background (retrying the
  // ones that fail), so a slow relay can't hold the pod unready.
  void host.rejoinKnown().then((names) => names.length && log(`rejoined ${names.length} agent(s): ${names.join(", ")}`));
  await serve(int("PORT", 8080), {
    ready: () => true,
    extra: (req, res) => {
      if (req.method === "GET" && req.url === "/agents") {
        res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ live: host.liveAgents }));
        return true;
      }
      return false;
    },
  });
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const role = env.ROLE;
  const run = role === "router" ? runRouter : role === "host" ? runHost : null;
  if (!run) {
    console.error("ROLE must be router or host");
    process.exit(2);
  }
  if (!relayBase) {
    console.error("RELAYCAST_BASE_URL (or RELAYGATE_URL) is required");
    process.exit(2);
  }
  run().catch((err) => {
    console.error(err);
    process.exit(1);
  });
  for (const sig of ["SIGTERM", "SIGINT"] as const) process.on(sig, () => process.exit(0));
}
