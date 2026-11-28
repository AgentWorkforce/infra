// What the channel mirror remembers, in the router's ledger database: which
// Slack channel mirrors which relay channel, which Slack message is which
// relay message (so threads line up and nothing is posted twice), and the
// relay handle each Slack person talks through.
import type { DatabaseSync } from "node:sqlite";

export type MirrorMode = "rw" | "ro";
export type MirrorStatus = "active" | "paused";

export interface MirrorRow {
  team: string;
  slackChannel: string;
  relayChannel: string;
  mode: MirrorMode;
  status: MirrorStatus;
  createdBy: string;
  createdAt: number;
}

export interface MirrorPerson {
  team: string;
  slackUser: string;
  relayName: string;
  displayName: string;
}

const SCHEMA = `
CREATE TABLE IF NOT EXISTS mirrors (
  team TEXT NOT NULL, slack_channel TEXT NOT NULL, relay_channel TEXT NOT NULL,
  mode TEXT NOT NULL DEFAULT 'rw', status TEXT NOT NULL DEFAULT 'active',
  created_by TEXT NOT NULL, created_at INTEGER NOT NULL,
  PRIMARY KEY (team, slack_channel),
  UNIQUE (team, relay_channel)
);
CREATE TABLE IF NOT EXISTS mirror_messages (
  team TEXT NOT NULL, slack_channel TEXT NOT NULL, slack_ts TEXT NOT NULL,
  relay_id TEXT NOT NULL, origin TEXT NOT NULL, at INTEGER NOT NULL,
  PRIMARY KEY (team, slack_channel, slack_ts)
);
CREATE INDEX IF NOT EXISTS mirror_messages_relay ON mirror_messages(relay_id);
CREATE TABLE IF NOT EXISTS mirror_people (
  team TEXT NOT NULL, slack_user TEXT NOT NULL, relay_name TEXT NOT NULL UNIQUE,
  display_name TEXT NOT NULL, created_at INTEGER NOT NULL,
  PRIMARY KEY (team, slack_user)
);
-- Agent avatars with the owner's photo badged on (mirror-avatar.ts), served to Slack by key.
CREATE TABLE IF NOT EXISTS mirror_avatars (
  key TEXT PRIMARY KEY, png BLOB NOT NULL, created_at INTEGER NOT NULL
);
`;

/** Badged avatars kept; older ones are dropped (Slack re-renders from the newest). */
const MAX_AVATARS = 1000;

export class MirrorStore {
  readonly #db: DatabaseSync;
  readonly #now: () => number;

  constructor(db: DatabaseSync, opts: { now?: () => number } = {}) {
    this.#db = db;
    this.#db.exec(SCHEMA);
    this.#now = opts.now ?? Date.now;
  }

  /** Adds or replaces the mirror for a Slack channel. A relay channel is mirrored to one Slack channel per team. */
  upsert(m: Omit<MirrorRow, "createdAt" | "status"> & { status?: MirrorStatus }): MirrorRow {
    this.#db
      .prepare(
        `INSERT INTO mirrors (team, slack_channel, relay_channel, mode, status, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT (team, slack_channel) DO UPDATE SET relay_channel = excluded.relay_channel, mode = excluded.mode, status = excluded.status`,
      )
      .run(m.team, m.slackChannel, m.relayChannel, m.mode, m.status ?? "active", m.createdBy, this.#now());
    return this.bySlack(m.team, m.slackChannel)!;
  }

  setMode(team: string, slackChannel: string, mode: MirrorMode): void {
    this.#db.prepare("UPDATE mirrors SET mode = ? WHERE team = ? AND slack_channel = ?").run(mode, team, slackChannel);
  }

  setStatus(team: string, slackChannel: string, status: MirrorStatus): void {
    this.#db.prepare("UPDATE mirrors SET status = ? WHERE team = ? AND slack_channel = ?").run(status, team, slackChannel);
  }

  remove(team: string, slackChannel: string): MirrorRow | null {
    const row = this.bySlack(team, slackChannel);
    if (!row) return null;
    this.#db.prepare("DELETE FROM mirrors WHERE team = ? AND slack_channel = ?").run(team, slackChannel);
    // Its message links go too: a reply to an old thread must not reach the relay channel this used to mirror.
    this.#db.prepare("DELETE FROM mirror_messages WHERE team = ? AND slack_channel = ?").run(team, slackChannel);
    return row;
  }

  bySlack(team: string, slackChannel: string): MirrorRow | null {
    const r = this.#db.prepare("SELECT * FROM mirrors WHERE team = ? AND slack_channel = ?").get(team, slackChannel) as Record<string, unknown> | undefined;
    return r ? toMirror(r) : null;
  }

  /** The mirror of a relay channel in a team. */
  byRelay(team: string, relayChannel: string): MirrorRow | null {
    const r = this.#db.prepare("SELECT * FROM mirrors WHERE team = ? AND relay_channel = ?").get(team, relayChannel) as Record<string, unknown> | undefined;
    return r ? toMirror(r) : null;
  }

  /** Every mirror of a relay channel, across teams. */
  allByRelay(relayChannel: string): MirrorRow[] {
    return (this.#db.prepare("SELECT * FROM mirrors WHERE relay_channel = ?").all(relayChannel) as Array<Record<string, unknown>>).map(toMirror);
  }

  list(team?: string): MirrorRow[] {
    const rows = team
      ? this.#db.prepare("SELECT * FROM mirrors WHERE team = ? ORDER BY relay_channel").all(team)
      : this.#db.prepare("SELECT * FROM mirrors ORDER BY relay_channel").all();
    return (rows as Array<Record<string, unknown>>).map(toMirror);
  }

  /** Records that a Slack message and a relay message are the same message. */
  link(team: string, slackChannel: string, slackTs: string, relayId: string, origin: "slack" | "relay"): void {
    this.#db
      .prepare(
        `INSERT INTO mirror_messages (team, slack_channel, slack_ts, relay_id, origin, at) VALUES (?, ?, ?, ?, ?, ?)
         ON CONFLICT DO NOTHING`,
      )
      .run(team, slackChannel, slackTs, relayId, origin, this.#now());
  }

  relayIdFor(team: string, slackChannel: string, slackTs: string): string | null {
    const r = this.#db.prepare("SELECT relay_id FROM mirror_messages WHERE team = ? AND slack_channel = ? AND slack_ts = ?").get(team, slackChannel, slackTs) as
      | { relay_id: string }
      | undefined;
    return r?.relay_id ?? null;
  }

  slackTsFor(team: string, slackChannel: string, relayId: string): string | null {
    const r = this.#db.prepare("SELECT slack_ts FROM mirror_messages WHERE team = ? AND slack_channel = ? AND relay_id = ?").get(team, slackChannel, relayId) as
      | { slack_ts: string }
      | undefined;
    return r?.slack_ts ?? null;
  }

  savePerson(p: MirrorPerson): void {
    this.#db
      .prepare(
        `INSERT INTO mirror_people (team, slack_user, relay_name, display_name, created_at) VALUES (?, ?, ?, ?, ?)
         ON CONFLICT (team, slack_user) DO UPDATE SET display_name = excluded.display_name`,
      )
      .run(p.team, p.slackUser, p.relayName, p.displayName, this.#now());
  }

  person(team: string, slackUser: string): MirrorPerson | null {
    const r = this.#db.prepare("SELECT * FROM mirror_people WHERE team = ? AND slack_user = ?").get(team, slackUser) as Record<string, unknown> | undefined;
    return r ? toPerson(r) : null;
  }

  personByRelayName(relayName: string): MirrorPerson | null {
    const r = this.#db.prepare("SELECT * FROM mirror_people WHERE relay_name = ?").get(relayName) as Record<string, unknown> | undefined;
    return r ? toPerson(r) : null;
  }

  /** True when the relay handle is taken by a person in the mirror (another Slack user, or another team). */
  relayNameTaken(relayName: string): boolean {
    return this.#db.prepare("SELECT 1 FROM mirror_people WHERE relay_name = ?").get(relayName) !== undefined;
  }

  avatar(key: string): Buffer | null {
    const r = this.#db.prepare("SELECT png FROM mirror_avatars WHERE key = ?").get(key) as { png: Uint8Array } | undefined;
    return r ? Buffer.from(r.png) : null;
  }

  saveAvatar(key: string, png: Buffer): void {
    this.#db.prepare("INSERT OR REPLACE INTO mirror_avatars (key, png, created_at) VALUES (?, ?, ?)").run(key, png, this.#now());
    this.#db
      .prepare("DELETE FROM mirror_avatars WHERE key NOT IN (SELECT key FROM mirror_avatars ORDER BY created_at DESC LIMIT ?)")
      .run(MAX_AVATARS);
  }
}

function toMirror(r: Record<string, unknown>): MirrorRow {
  return {
    team: String(r.team),
    slackChannel: String(r.slack_channel),
    relayChannel: String(r.relay_channel),
    mode: r.mode === "ro" ? "ro" : "rw",
    status: r.status === "paused" ? "paused" : "active",
    createdBy: String(r.created_by),
    createdAt: Number(r.created_at),
  };
}

function toPerson(r: Record<string, unknown>): MirrorPerson {
  return { team: String(r.team), slackUser: String(r.slack_user), relayName: String(r.relay_name), displayName: String(r.display_name) };
}
