// Socket Mode message intake. A committed "started" is a one-way door:
// on restart the operator must reconcile it, even if the first send failed.
import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import type { DatabaseSync } from "node:sqlite";
import { normalizeSlackEvent, type SlackEventEnvelope } from "./slack.ts";

type Options = {
  db: DatabaseSync;
  keyHex: string;
  team: string;
  bot: string;
  allowed: Set<string>;
  allowDms: boolean;
  handle: (p: SlackEventEnvelope) => Promise<void>;
  log: (line: string) => void;
};

export function requireInboxAbsent(db: DatabaseSync): void {
  if (db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='slack_inbox_identity'").get()) {
    throw new Error("Existing Slack inbox requires durable mode. Reconcile before rollback.");
  }
}

export class SlackInbox {
  readonly #o: Options;
  readonly #key: Buffer;
  readonly #identity: string;
  #started = false;
  #scheduled = false;
  #workers = 0;
  #scanned = 0;
  #fault = false;

  constructor(o: Options) {
    if (!o.team || !o.bot || !/^[0-9a-f]{64}$/i.test(o.keyHex)) throw new Error("Invalid Slack inbox identity or key");
    this.#o = o;
    this.#key = Buffer.from(o.keyHex, "hex");
    this.#identity = JSON.stringify([o.team, o.bot, createHash("sha256").update(this.#key).digest("hex")]);
    o.db.exec(`
      PRAGMA synchronous = FULL;
      CREATE TABLE IF NOT EXISTS slack_inbox_identity (
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), identity TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS slack_inbox (
        seq INTEGER PRIMARY KEY, event_id TEXT UNIQUE NOT NULL, received INTEGER NOT NULL,
        channel TEXT NOT NULL, slack_ts TEXT NOT NULL, thread_ts TEXT NOT NULL,
        state TEXT NOT NULL CHECK(state IN ('queued','started','held','handled')),
        body BLOB
      );
      CREATE INDEX IF NOT EXISTS slack_inbox_state ON slack_inbox(state, seq);
      CREATE TEMP TABLE IF NOT EXISTS slack_routing_blocks (
        channel TEXT NOT NULL, thread_ts TEXT NOT NULL, seq INTEGER PRIMARY KEY,
        UNIQUE(channel,thread_ts,seq)
      )
    `);
    o.db.prepare("INSERT OR IGNORE INTO slack_inbox_identity VALUES(1,?)").run(this.#identity);
    if (o.db.prepare("SELECT identity FROM slack_inbox_identity").get()?.identity !== this.#identity) {
      throw new Error("Slack inbox identity or key changed");
    }
  }

  /** Start only after the health server binds and Socket Mode confirms the connection. */
  start(): void {
    if (this.#started) return;
    const { db } = this.#o;
    db.exec("UPDATE slack_inbox SET state='held' WHERE state='started'; DELETE FROM temp.slack_routing_blocks");
    // Rebuild from authenticated events on every restart, including databases
    // created before routing and ingest-only messages were distinguished.
    for (const row of db.prepare("SELECT seq,event_id,body FROM slack_inbox WHERE state='held'").iterate()) {
      this.#trackRoute(Number(row.seq), this.#decrypt(String(row.event_id), row.body as Uint8Array));
    }
    this.#started = true;
    if (!this.ready()) this.#o.log("Slack inbox requires reconciliation");
    this.#schedule();
  }

  ready(): boolean {
    try {
      return this.#started && !this.#fault && !this.#o.db.prepare(
        "SELECT 1 FROM slack_inbox WHERE state='held' OR (state IN ('queued','started') AND received<?) LIMIT 1",
      ).get(Date.now() - 180_000);
    } catch {
      this.#fault = true;
      return false;
    }
  }

  /** Called synchronously before the WebSocket ACK. Never persist the outer Slack token. */
  accept(p: SlackEventEnvelope): void {
    const { db, team, bot, allowed, allowDms } = this.#o;
    const e = p.event;
    if (!e || (e.type !== "message" && e.type !== "app_mention")) return;
    if (e.hidden || e.bot_id || e.subtype || e.user === bot) return;
    if (typeof e.channel !== "string" || typeof e.user !== "string" || typeof e.ts !== "string" || typeof e.text !== "string") return;
    if (e.channel_type === "im" ? !allowDms : allowed.size > 0 && !allowed.has(e.channel)) return;
    const id = p.event_id;
    if (this.#fault || db.isTransaction || p.type !== "event_callback" || p.team_id !== team || typeof id !== "string" || !id) {
      throw new Error("Unable to accept Slack event");
    }
    const event = { type: e.type, channel: e.channel, user: e.user, ts: e.ts, text: e.text,
      thread_ts: typeof e.thread_ts === "string" ? e.thread_ts : undefined,
      channel_type: typeof e.channel_type === "string" ? e.channel_type : undefined };
    const iv = randomBytes(12);
    const cipher = createCipheriv("aes-256-gcm", this.#key, iv);
    cipher.setAAD(Buffer.from(this.#identity + id));
    const payload = Buffer.concat([cipher.update(JSON.stringify(event)), cipher.final()]);
    try {
      db.prepare(`INSERT INTO slack_inbox(event_id,received,channel,slack_ts,thread_ts,state,body)
                  VALUES(?,?,?,?,?,'queued',?) ON CONFLICT(event_id) DO NOTHING`)
        .run(id, Date.now(), e.channel, e.ts, event.thread_ts || e.ts, Buffer.concat([iv, cipher.getAuthTag(), payload]));
    } catch (err) {
      this.#fault = true;
      throw err;
    }
    this.#schedule();
  }

  #schedule(): void {
    if (!this.#started || this.#scheduled || this.#fault) return;
    this.#scheduled = true;
    setImmediate(() => {
      this.#scheduled = false;
      // Work across threads, never overtake a predecessor in the same thread.
      while (this.#workers < 4 && !this.#fault) {
        this.#workers++;
        void this.#drain().catch(() => {
          this.#fault = true;
          this.#o.log("Slack inbox unavailable. Check storage and restart after fencing the router.");
        }).finally(() => { this.#workers--; });
      }
    });
  }

  #decrypt(id: string, body: Uint8Array): Record<string, unknown> {
    const data = Buffer.from(body);
    const decipher = createDecipheriv("aes-256-gcm", this.#key, data.subarray(0, 12));
    decipher.setAAD(Buffer.from(this.#identity + id));
    decipher.setAuthTag(data.subarray(12, 28));
    return JSON.parse(Buffer.concat([decipher.update(data.subarray(28)), decipher.final()]).toString());
  }

  #trackRoute(seq: number, event: Record<string, unknown>): boolean {
    // Treat all possible thread replies as routable. The predecessor might
    // still be creating the thread. A mention's plain message twin never routes.
    const m = normalizeSlackEvent(event, { botUserId: this.#o.bot, isTrackedThread: () => true });
    if (!m) return false;
    this.#o.db.prepare("INSERT INTO temp.slack_routing_blocks VALUES(?,?,?)").run(m.channel, m.threadTs, seq);
    return true;
  }

  async #drain(): Promise<void> {
    const { db, team, handle, log } = this.#o;
    while (!this.#fault) {
      // Advance past blocked prefixes once. A completing predecessor rewinds
      // to its own position to reconsider any replies skipped while it ran.
      const row = db.prepare(`
        SELECT q.seq, q.event_id, q.body FROM slack_inbox q
        WHERE q.state='queued' AND q.seq>? AND NOT EXISTS (
          SELECT 1 FROM temp.slack_routing_blocks h WHERE h.channel=q.channel
            AND h.thread_ts=q.thread_ts AND h.seq<q.seq
        )
        ORDER BY q.seq LIMIT 1
      `).get(this.#scanned);
      if (!row) {
        this.#scanned = Number(db.prepare("SELECT max(seq) AS last FROM slack_inbox").get()?.last ?? 0);
        return;
      }
      const seq = this.#scanned = Number(row.seq);
      const id = String(row.event_id);
      const event = this.#decrypt(id, row.body as Uint8Array);
      if (!db.prepare("UPDATE slack_inbox SET state='started' WHERE event_id=? AND state='queued'").run(id).changes) continue;
      const routing = this.#trackRoute(seq, event);
      try {
        await handle({ type: "event_callback", team_id: team, event_id: id, event });
      } catch {
        db.prepare("UPDATE slack_inbox SET state='held' WHERE event_id=? AND state='started'").run(id);
        log("Slack inbox event held for reconciliation");
        continue;
      }
      db.prepare("UPDATE slack_inbox SET state='handled', body=NULL WHERE event_id=? AND state='started'").run(id);
      if (routing) {
        db.prepare("DELETE FROM temp.slack_routing_blocks WHERE seq=?").run(seq);
        this.#scanned = Math.min(this.#scanned, seq);
      }
    }
  }
}
