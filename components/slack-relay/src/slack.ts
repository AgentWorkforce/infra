// Slack side of the bridge: request verification, the Web API calls the bridge
// makes, Socket Mode, and turning a Slack event into a bridge message.
import { createHmac, timingSafeEqual } from "node:crypto";

export interface SlackInbound {
  team?: string;
  channel: string;
  /** Slack thread root: the message's thread_ts, or its own ts for a new thread. */
  threadTs: string;
  ts: string;
  user: string;
  text: string;
  kind: "mention" | "dm" | "thread";
}

export interface SlackEventEnvelope {
  type?: string;
  team_id?: string;
  event_id?: string;
  challenge?: string;
  event?: Record<string, unknown>;
}

const MAX_SKEW_SECONDS = 60 * 5;

/** Verifies Slack's v0 request signature (HTTP Events API mode). */
export function verifySlackSignature(opts: {
  signingSecret: string;
  timestamp: string | undefined;
  signature: string | undefined;
  rawBody: string;
  nowSeconds?: number;
}): boolean {
  const { signingSecret, timestamp, signature, rawBody } = opts;
  if (!signingSecret || !timestamp || !signature || !/^\d+$/.test(timestamp)) return false;
  const now = opts.nowSeconds ?? Math.floor(Date.now() / 1000);
  if (Math.abs(now - Number(timestamp)) > MAX_SKEW_SECONDS) return false;
  const expected = `v0=${createHmac("sha256", signingSecret).update(`v0:${timestamp}:${rawBody}`).digest("hex")}`;
  const a = Buffer.from(expected);
  const b = Buffer.from(signature);
  return a.length === b.length && timingSafeEqual(a, b);
}

/**
 * Maps a Slack event to a bridge message, or null when the bridge ignores it.
 * Bot messages (including our own), edits and other subtypes are ignored.
 * `isTrackedThread` lets plain channel replies through only in threads the
 * bridge already relays (a conversation that started with a mention).
 */
export function normalizeSlackEvent(
  event: Record<string, unknown> | undefined,
  opts: { botUserId?: string; teamId?: string; isTrackedThread?: (channel: string, threadTs: string) => boolean },
): SlackInbound | null {
  if (!event) return null;
  const type = str(event.type);
  if (event.bot_id || event.subtype || event.hidden) return null;
  const channel = str(event.channel);
  const ts = str(event.ts);
  const user = str(event.user);
  if (!channel || !ts || !user) return null;
  if (opts.botUserId && user === opts.botUserId) return null;
  const threadTs = str(event.thread_ts) || ts;
  const text = stripMention(str(event.text), opts.botUserId);
  if (!text) return null;
  const base = { team: str(event.team) || opts.teamId, channel, threadTs, ts, user, text };

  if (type === "app_mention") return { ...base, kind: "mention" };
  if (type !== "message") return null;
  if (str(event.channel_type) === "im") return { ...base, kind: "dm" };
  // A channel message that mentions the bot also arrives as app_mention; take
  // only replies in threads the bridge is already relaying.
  if (str(event.thread_ts) && opts.isTrackedThread?.(channel, threadTs)) {
    if (opts.botUserId && str(event.text).includes(`<@${opts.botUserId}>`)) return null;
    return { ...base, kind: "thread" };
  }
  return null;
}

/** Removes the bot's mention (and one space after it); keeps the message's own line breaks and spacing. */
function stripMention(text: string, botUserId?: string): string {
  const out = botUserId ? text.split(`<@${botUserId}> `).join("").split(`<@${botUserId}>`).join("") : text;
  return out.trim();
}

function str(v: unknown): string {
  return typeof v === "string" ? v : "";
}

/**
 * A human message in a channel (not a DM), for ingest: top-level or in a
 * thread, mention or not. Bots, edits and other subtypes are skipped.
 */
export function channelMessageOf(event: Record<string, unknown> | undefined, botUserId?: string): { channel: string; ts: string; threadTs?: string; user: string; text: string } | null {
  if (!event || event.type !== "message" || event.bot_id || event.subtype || event.hidden) return null;
  const channelType = str(event.channel_type);
  if (channelType === "im" || channelType === "mpim") return null;
  const channel = str(event.channel);
  const ts = str(event.ts);
  const user = str(event.user);
  const text = str(event.text);
  if (!channel || !ts || !user || !text || user === botUserId) return null;
  return { channel, ts, user, text, ...(str(event.thread_ts) ? { threadTs: str(event.thread_ts) } : {}) };
}

export interface ChannelInfo {
  id: string;
  name: string;
  isPrivate: boolean;
  /** True when the channel is shared outside the workspace (or that can't be ruled out). */
  isShared: boolean;
}

/** Any shared flag set, or a missing one, counts as shared: fail closed. */
export function channelInfoOf(c: Record<string, unknown>): ChannelInfo {
  const flags = [c.is_shared, c.is_ext_shared];
  const unknown = flags.some((f) => typeof f !== "boolean");
  const shared =
    unknown ||
    flags.some(Boolean) ||
    c.is_org_shared === true ||
    c.is_pending_ext_shared === true ||
    (Array.isArray(c.pending_shared) && c.pending_shared.length > 0);
  return { id: str(c.id), name: str(c.name) || str(c.id), isPrivate: c.is_private === true, isShared: shared };
}

/**
 * Caches conversations.info per channel (it gates answers, ingest and the
 * mirror on sharing): a minute by default, less when a caller asks. forget()
 * drops a channel at once (on channel_shared), and a lookup that was already
 * on its way when forget() ran asks again rather than answer (or cache) what
 * Slack said before; if the channel keeps changing it fails closed.
 */
export class ChannelDirectory {
  readonly #web: SlackWeb;
  readonly #clock: () => number;
  readonly #cache = new Map<string, { info: ChannelInfo; at: number }>();
  /** Bumped by forget(): a lookup started before it is answered but not cached. */
  readonly #epoch = new Map<string, number>();
  /** Lookups waiting on Slack, so simultaneous checks of one channel share a single call. */
  readonly #inflight = new Map<string, Promise<{ info: ChannelInfo; sampledAt: number }>>();
  constructor(web: SlackWeb, opts: { clock?: () => number } = {}) {
    this.#web = web;
    this.#clock = opts.clock ?? Date.now;
  }
  /**
   * A channel's info, from the cache when younger than `maxAgeMs` (default 60 s). An answer from Slack
   * is never older than that either: one that took longer to arrive (a rate-limit wait, say) is asked
   * again once, and rejected if the second is late too, so callers fail closed.
   */
  async get(id: string, opts: { now?: number; maxAgeMs?: number } = {}): Promise<ChannelInfo> {
    const now = opts.now ?? this.#clock();
    const maxAge = opts.maxAgeMs ?? 60_000;
    const hit = this.#cache.get(id);
    if (hit && now - hit.at < maxAge) return hit.info;
    let late: Promise<{ info: ChannelInfo; sampledAt: number }> | undefined;
    for (let attempt = 0; attempt < 2; attempt++) {
      // Joining is safe even across a forget(): the shared lookup re-asks Slack if the channel was forgotten while it waited.
      // A retry never rejoins the late lookup, but does join a replacement another caller started after it settled,
      // so a burst of callers behind one slow answer asks Slack once more, not once each.
      let pending = this.#inflight.get(id);
      if (pending === late) pending = undefined;
      if (!pending) {
        const started: Promise<{ info: ChannelInfo; sampledAt: number }> = this.#lookup(id, now).finally(() => {
          if (this.#inflight.get(id) === started) this.#inflight.delete(id);
        });
        pending = started;
        this.#inflight.set(id, started);
      }
      const r = await pending;
      if (this.#clock() - r.sampledAt <= maxAge) return r.info;
      late = pending;
    }
    throw new Error(`channel ${id}: Slack's answer arrived after ${maxAge}ms twice`);
  }
  async #lookup(id: string, now: number): Promise<{ info: ChannelInfo; sampledAt: number }> {
    for (let attempt = 0; attempt < 3; attempt++) {
      const epoch = this.#epoch.get(id) ?? 0;
      const sampledAt = this.#clock();
      const r = await this.#web.call("conversations.info", { channel: id });
      if ((this.#epoch.get(id) ?? 0) !== epoch) continue; // forgotten mid-lookup: this answer may predate the share
      const info = channelInfoOf(r.channel as Record<string, unknown>);
      this.#cache.set(id, { info, at: now });
      return { info, sampledAt };
    }
    throw new Error(`channel ${id} changed during every lookup`);
  }
  /** Drops a channel's cached answer, so the next lookup asks Slack (on channel_shared). */
  forget(id: string): void {
    this.#cache.delete(id);
    this.#epoch.set(id, (this.#epoch.get(id) ?? 0) + 1);
  }
}

export interface SlackWebLike {
  postMessage(args: { channel: string; text: string; threadTs?: string }): Promise<{ ts?: string }>;
  /** reactions.add; rejects with a SlackApiError carrying Slack's error code. */
  addReaction?(args: { channel: string; timestamp: string; name: string }): Promise<void>;
}

/** A Web API call Slack answered with ok:false (or a non-2xx status). `code` is Slack's error code only. */
export class SlackApiError extends Error {
  readonly code: string;
  constructor(method: string, status: number, code: string) {
    super(`slack ${method} failed: ${status} ${code}`);
    this.name = "SlackApiError";
    this.code = code;
  }
}

/** Slack form arguments: strings as-is, everything else JSON (Slack's convention for blocks etc.). */
export function formBody(body: Record<string, unknown>): string {
  const form = new URLSearchParams();
  for (const [k, v] of Object.entries(body)) {
    if (v === undefined || v === null) continue;
    form.set(k, typeof v === "string" ? v : typeof v === "object" ? JSON.stringify(v) : String(v));
  }
  return form.toString();
}

export interface SlackCallOptions {
  /** Asked before resending after a 429; false gives up (SlackApiError code RETRY_WITHHELD). */
  beforeRetry?: () => Promise<boolean>;
}
/** The code of a call given up because beforeRetry said no. */
export const RETRY_WITHHELD = "retry_withheld";

/** The few Slack Web API calls the bridge makes. */
export class SlackWeb implements SlackWebLike {
  readonly #token: string;
  readonly #baseUrl: string;

  readonly #timeoutMs?: number;

  constructor(token: string, baseUrl = "https://slack.com/api", timeoutMs?: number) {
    this.#timeoutMs = timeoutMs;
    this.#token = token;
    this.#baseUrl = baseUrl.replace(/\/$/, "");
  }

  /**
   * One Web API call, retried up to three times on 429. `beforeRetry`, when given, is asked after each wait:
   * false gives up with a `retry_withheld` error instead of sending (the mirror re-checks the channel there).
   */
  async call(method: string, body: Record<string, unknown>, token = this.#token, opts: SlackCallOptions = {}): Promise<Record<string, unknown>> {
    for (let attempt = 0; ; attempt++) {
      const res = await fetch(`${this.#baseUrl}/${method}`, {
        signal: this.#timeoutMs ? AbortSignal.timeout(this.#timeoutMs) : undefined,
        method: "POST",
        // Form-encoded: every Web API method accepts it, while read methods
        // (conversations.info/history/replies) ignore JSON bodies.
        headers: { authorization: `Bearer ${token}`, "content-type": "application/x-www-form-urlencoded" },
        body: formBody(body),
      });
      if (res.status === 429 && attempt < 3) {
        const wait = Number(res.headers.get("retry-after") ?? "1");
        await new Promise((r) => setTimeout(r, Math.min(Math.max(wait, 1), 30) * 1000));
        if (opts.beforeRetry && !(await opts.beforeRetry().catch(() => false))) throw new SlackApiError(method, 429, RETRY_WITHHELD);
        continue;
      }
      const json = (await res.json().catch(() => ({}))) as Record<string, unknown>;
      if (!res.ok || json.ok !== true) {
        throw new SlackApiError(method, res.status, String(json.error ?? "unknown_error"));
      }
      return json;
    }
  }

  async authTest(): Promise<{ userId: string; teamId: string; team: string }> {
    const r = await this.call("auth.test", {});
    return { userId: String(r.user_id ?? ""), teamId: String(r.team_id ?? ""), team: String(r.team ?? "") };
  }

  async postMessage(args: { channel: string; text: string; threadTs?: string }): Promise<{ ts?: string }> {
    const r = await this.call("chat.postMessage", {
      channel: args.channel,
      text: args.text,
      ...(args.threadTs ? { thread_ts: args.threadTs } : {}),
      unfurl_links: false,
    });
    return { ts: typeof r.ts === "string" ? r.ts : undefined };
  }

  async addReaction(args: { channel: string; timestamp: string; name: string }): Promise<void> {
    await this.call("reactions.add", { channel: args.channel, timestamp: args.timestamp, name: args.name });
  }

  async openSocketUrl(appToken: string): Promise<string> {
    const r = await this.call("apps.connections.open", {}, appToken);
    if (typeof r.url !== "string") throw new Error("slack apps.connections.open returned no url");
    return r.url;
  }
}

/**
 * Slack Socket Mode: an outbound WebSocket, so the bridge needs no public
 * ingress. Each envelope is acknowledged before it is handled; Slack asks for
 * an ack within 3 seconds. Reconnects when Slack sends `disconnect` or the
 * socket drops.
 */
export class SocketModeClient {
  readonly #web: SlackWeb;
  readonly #appToken: string;
  readonly #onConnected?: () => void;
  readonly #beforeAck: ((payload: SlackEventEnvelope) => void) | undefined;
  readonly #onEnvelope: (payload: SlackEventEnvelope) => void;
  readonly #onInteractive: ((payload: Record<string, unknown>) => void) | undefined;
  readonly #log: (msg: string) => void;
  #ws: WebSocket | null = null;
  #stopped = false;
  #attempt = 0;
  connected = false;

  constructor(opts: {
    web: SlackWeb;
    appToken: string;
    /** Replaces onEnvelope with synchronous durable admission. Throw to withhold the ACK. */
    beforeAck?: (p: SlackEventEnvelope) => void;
    onConnected?: () => void;
    onEnvelope: (p: SlackEventEnvelope) => void;
    /** Block Kit actions (App Home buttons and the like). */
    onInteractive?: (p: Record<string, unknown>) => void;
    log?: (m: string) => void;
  }) {
    this.#web = opts.web;
    this.#appToken = opts.appToken;
    this.#beforeAck = opts.beforeAck;
    this.#onConnected = opts.onConnected;
    this.#onEnvelope = opts.onEnvelope;
    this.#onInteractive = opts.onInteractive;
    this.#log = opts.log ?? (() => {});
  }

  async start(): Promise<void> {
    this.#stopped = false;
    await this.#connect();
  }

  stop(): void {
    this.#stopped = true;
    this.#ws?.close();
  }

  async #connect(): Promise<void> {
    while (!this.#stopped) {
      try {
        const url = await this.#web.openSocketUrl(this.#appToken);
        this.#open(url);
        return;
      } catch (err) {
        const delay = Math.min(30_000, 1000 * 2 ** this.#attempt++);
        this.#log(`socket mode connect failed (${(err as Error).message}); retrying in ${delay}ms`);
        await new Promise((r) => setTimeout(r, delay));
      }
    }
  }

  #open(url: string): void {
    const ws = new WebSocket(url);
    this.#ws = ws;
    ws.onopen = () => {
      this.#attempt = 0;
    };
    ws.onmessage = (ev: MessageEvent) => {
      if (this.#stopped || this.#ws !== ws) return;
      let msg: Record<string, unknown>;
      try {
        msg = JSON.parse(String(ev.data)) as Record<string, unknown>;
      } catch {
        return;
      }
      if (msg.type === "hello") {
        try {
          this.#onConnected?.();
        } catch {
          this.connected = false;
          this.#log("Socket Mode recovery failed. Repair storage and restart the router.");
          this.stop();
          return;
        }
        this.connected = true;
        this.#log("socket mode connected");
        return;
      }
      if (msg.type === "disconnect") {
        this.#log(`socket mode disconnect requested (${String(msg.reason ?? "")})`);
        ws.close();
        return;
      }
      if (msg.type === "events_api" && this.#beforeAck) {
        if (!msg.payload || typeof msg.payload !== "object" || typeof msg.envelope_id !== "string") return;
        try {
          this.#beforeAck(msg.payload as SlackEventEnvelope);
          ws.send(JSON.stringify({ envelope_id: msg.envelope_id }));
        } catch {
          this.#log("Slack inbox admission or ACK failed");
        }
        return;
      }
      if (typeof msg.envelope_id === "string") ws.send(JSON.stringify({ envelope_id: msg.envelope_id }));
      if (msg.type === "events_api" && msg.payload && typeof msg.payload === "object") {
        this.#onEnvelope(msg.payload as SlackEventEnvelope);
      }
      if (msg.type === "interactive" && msg.payload && typeof msg.payload === "object") {
        this.#onInteractive?.(msg.payload as Record<string, unknown>);
      }
    };
    ws.onclose = () => {
      if (this.#ws !== ws) return;
      this.connected = false;
      this.#ws = null;
      if (!this.#stopped) void this.#connect();
    };
    ws.onerror = () => {
      // onclose follows and reconnects.
    };
  }
}
