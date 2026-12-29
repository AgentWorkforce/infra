// The router: the flow-shaped, deterministic core. Each Slack message runs the
// same steps in order:
//
//   1. record    write the message to the ledger (dedupes Slack retries)
//   2. route     the ledger's owner for this thread, if any
//   3. decide    only an unowned thread asks the orchestrator, whose choice
//                is written to the ledger and never asked again
//   4. deliver   post to the relay thread for that Slack thread, addressed to
//                the owning agent, with its session and the roster
//   0. ack       an :eyes: reaction on the human's message as soon as the
//                router takes it, fire-and-forget (never delays routing)
//   5. return    an agent's reply in that relay thread goes back to the Slack
//                thread the ledger maps it to
//
// The orchestrator is the only model call here; everything else is a lookup.
import { GateDenied } from "./gate.ts";
import { sessionIdFor } from "./session-id.ts";
import type { Ledger, ThreadKey } from "./ledger.ts";
import type { Orchestrator } from "./orchestrator.ts";
import { dataOf, replyOf, type InboundData, type RelayEventLike, type RelayMessageLike, type RosterEntry } from "./protocol.ts";
import { SlackApiError, type SlackInbound, type SlackWebLike } from "./slack.ts";

export interface RouterRelay {
  message?(id: string): Promise<RelayMessageLike>;
  send(channel: string, text: string, opts?: { data?: Record<string, unknown>; idempotencyKey?: string }): Promise<{ id: string }>;
  reply(id: string, text: string, opts?: { data?: Record<string, unknown>; idempotencyKey?: string }): Promise<{ id: string }>;
}


export class Router {
  readonly #ledger: Ledger;
  readonly #relay: RouterRelay;
  readonly #slack: SlackWebLike;
  readonly #orchestrator: Orchestrator;
  readonly #channel: string;
  readonly #self: string;
  readonly #log: (m: string) => void;
  readonly #chains = new Map<string, Promise<unknown>>();
  readonly #durableInbox: boolean;
  readonly #retryDelaysMs: number[];
  readonly #egress: ((ref: { team: string; channel: string; thread_ts: string }, text: string) => Promise<void>) | undefined;
  /** Reaction name for step 0; empty when off (or after Slack said the token lacks reactions:write). */
  #ackReaction: string;

  constructor(opts: {
    ledger: Ledger;
    relay: RouterRelay;
    slack: SlackWebLike;
    orchestrator: Orchestrator;
    channel: string;
    selfName: string;
    log?: (m: string) => void;
    /** Waits between relay delivery attempts. */
    retryDelaysMs?: number[];
    /** The durable inbox holds ambiguous delivery failures for receipt reconciliation. */
    durableInbox?: boolean;
    /**
     * Asked before every Slack post (relaygate /v1/check). Resolves to post;
     * rejects to withhold. Absent: posts go straight out.
     */
    egress?: (ref: { team: string; channel: string; thread_ts: string }, text: string) => Promise<void>;
    /** Reaction added to each message the router takes (default "eyes"); "" turns it off. */
    ackReaction?: string;
  }) {
    this.#ledger = opts.ledger;
    this.#relay = opts.relay;
    this.#slack = opts.slack;
    this.#orchestrator = opts.orchestrator;
    this.#channel = opts.channel.replace(/^#/, "");
    this.#self = opts.selfName;
    this.#log = opts.log ?? (() => {});
    this.#durableInbox = opts.durableInbox === true;
    this.#retryDelaysMs = this.#durableInbox ? [] : opts.retryDelaysMs ?? [500, 2000, 5000];
    this.#egress = opts.egress;
    this.#ackReaction = (opts.ackReaction ?? "eyes").trim().replace(/^:|:$/g, "");
  }

  /**
   * Slack threads the ledger already knows: plain replies in them are relayed
   * without a mention. A thread counts from its first recorded message, so a
   * reply that arrives while the owner is still being chosen waits behind it.
   */
  isTrackedThread = (team: string, channel: string, threadTs: string): boolean =>
    this.#ledger.thread({ team, channel, threadTs }) !== null;

  /** Steps 1-4 for one Slack message. Serialized per Slack thread. */
  fromSlack(m: SlackInbound & { team: string }): Promise<string | null> {
    // Every message reaching here is one the router routes (the caller has
    // already dropped ignored ones), so acknowledge it now, before it waits
    // behind earlier messages in its thread or for the orchestrator.
    this.#ack(m.channel, m.ts);
    const key: ThreadKey = { team: m.team, channel: m.channel, threadTs: m.threadTs };
    const chainKey = `${key.team}/${key.channel}/${key.threadTs}`;
    const prior = this.#chains.get(chainKey) ?? Promise.resolve();
    const run = prior.catch(() => undefined).then(() => this.#route(m, key));
    this.#chains.set(chainKey, run);
    const cleanup = () => {
      if (this.#chains.get(chainKey) === run) this.#chains.delete(chainKey);
    };
    run.then(cleanup, cleanup);
    return run;
  }

  async #route(m: SlackInbound & { team: string }, key: ThreadKey): Promise<string | null> {
    // 1. record
    const decision = this.#ledger.recordInbound({ ...key, ts: m.ts, user: m.user, text: m.text });
    if (!decision) return null;

    // 2-3. route, or decide once
    let agentName: string;
    let brief: string | undefined;
    if (decision.kind === "owned") {
      agentName = decision.agent.agentName;
      if (decision.wake) this.#log(`waking ${agentName} for ${m.channel}:${m.threadTs}`);
    } else {
      const choice = await this.#orchestrator.decide({
        thread: key,
        text: m.text,
        user: m.user,
        participants: this.#ledger.participants(key),
        roster: this.#ledger.roster(),
      });
      agentName = choice.agent;
      brief = choice.brief;
      this.#ledger.assign(key, agentName, choice.by, choice.reason);
      this.#log(`assigned ${m.channel}:${m.threadTs} -> ${agentName} (${choice.by}: ${choice.reason})`);
    }

    // 4. deliver
    const agent = this.#ledger.agent(agentName);
    const sessionId = agent?.sessionId ?? sessionIdFor(agentName);
    const resume = Boolean(agent?.lastWakeAt);
    const data: InboundData = {
      kind: "slack.inbound",
      slack: { ...{ team: key.team, channel: key.channel, thread_ts: key.threadTs }, ts: m.ts, user: m.user, participants: this.#ledger.participants(key) },
      target: agentName,
      session: { id: sessionId, resume },
      ...(brief ? { brief } : {}),
      roster: this.#roster(agentName),
    };
    if (!agent?.sessionId) this.#ledger.setAgentStatus(agentName, agent?.status ?? "spawning", { sessionId });
    const body = `[slack <@${m.user}>${m.kind === "dm" ? " dm" : ""}] ${m.text}`;
    // One key per Slack message: a retry after a write that committed but
    // whose response was lost can't post the message twice.
    const idempotencyKey = `slack:${key.team}:${key.channel}:${m.ts}`;
    let relayId: string;
    try {
      relayId = await withRetry(async () => {
        const thread = this.#ledger.thread(key);
        if (thread?.relayParentId) {
          return (await this.#relay.reply(thread.relayParentId, body, { data: data as unknown as Record<string, unknown>, idempotencyKey })).id;
        }
        const id = (await this.#relay.send(this.#channel, `@${agentName} ${body}`, { data: data as unknown as Record<string, unknown>, idempotencyKey })).id;
        this.#ledger.setRelayParent(key, id);
        return id;
      }, this.#retryDelaysMs);
    } catch (err) {
      // A provider may have committed before the response was lost. Preserve
      // the inbound receipt and never ask for a second message with a new ID.
      if (this.#durableInbox) throw err;
      // Undelivered: forget it, so the same Slack message can be routed again,
      // and say so in the thread rather than leave it unanswered.
      this.#ledger.forgetInbound(key, m.ts);
      this.#log(`relay delivery failed for ${m.channel}:${m.ts}: ${(err as Error).message}`);
      await this.#post(key, "I couldn't reach the agent for this thread just now. Please send that again in a minute.").catch(() => undefined);
      throw err;
    }
    this.#log(`slack ${m.kind} ${m.channel}:${m.ts} -> relay ${relayId} @${agentName}${resume ? " (resume)" : ""}`);
    return relayId;
  }

  /**
   * Step 0: react to the human's message. Fire-and-forget: routing never waits
   * on it or fails with it. Only Slack's error code is logged, never the text.
   * A token without reactions:write is reported once and not asked again.
   */
  #ack(channel: string, ts: string): void {
    const name = this.#ackReaction;
    if (!name || !this.#slack.addReaction) return;
    let pending: Promise<void>;
    try {
      pending = this.#slack.addReaction({ channel, timestamp: ts, name });
    } catch (err) {
      pending = Promise.reject(err);
    }
    pending.catch((err: unknown) => {
      const code = err instanceof SlackApiError ? err.code : "request_failed";
      if (code === "already_reacted") return;
      if (code === "missing_scope") {
        if (!this.#ackReaction) return;
        this.#ackReaction = "";
        this.#log(`ack reaction off: the bot token lacks reactions:write (add reactions:write and reinstall the app)`);
        return;
      }
      this.#log(`ack reaction failed for ${channel}:${ts} (${code})`);
    });
  }

  /** Step 5: an agent's reply in a relay thread goes back to its Slack thread. */
  async fromRelay(ev: RelayEventLike): Promise<boolean> {
    if (ev.type !== "thread.reply" || !ev.parentId) return false;
    if (ev.channel && ev.channel.replace(/^#/, "") !== this.#channel) return false;
    const msg = ev.message;
    if (!msg?.id || !msg.text || msg.agentName === this.#self) return false;
    const thread = this.#ledger.threadByRelayParent(ev.parentId);
    if (!thread) return false;
    // Only the owner answers into Slack; other agents may talk in the relay thread.
    if (thread.agentName && msg.agentName !== thread.agentName) return false;
    let reply = replyOf(dataOf(msg));
    if (!reply && this.#relay.message) reply = replyOf(dataOf(await this.#relay.message(msg.id).catch(() => undefined)));
    let posted: { ts?: string };
    try {
      posted = await this.#post(thread, msg.text);
    } catch (err) {
      if (!(err instanceof GateDenied)) throw err;
      // Withheld by policy: nothing of the answer leaves; the thread is told.
      // The agent still finished its turn, so its status and session are kept.
      this.#ledger.setAgentStatus(msg.agentName!, reply?.error ? "failed" : "active", {
        ...(reply?.session_id ? { sessionId: reply.session_id } : {}),
        ...(reply?.summary ? { summary: reply.summary } : {}),
      });
      this.#ledger.recordWithheld(thread, msg.agentName!, err.code);
      this.#log(`relay ${msg.id} @${msg.agentName} withheld from slack ${thread.channel}:${thread.threadTs} (${err.code})`);
      await this.#post(thread, "That answer was withheld by policy.").catch(() => undefined);
      return false;
    }
    this.#ledger.setAgentStatus(msg.agentName!, reply?.error ? "failed" : "active", {
      ...(reply?.session_id ? { sessionId: reply.session_id } : {}),
      ...(reply?.summary ? { summary: reply.summary } : {}),
    });
    this.#ledger.recordOutbound(thread, msg.agentName!, posted.ts);
    this.#log(`relay ${msg.id} @${msg.agentName} -> slack ${thread.channel}:${thread.threadTs}`);
    return true;
  }

  /** Every Slack post goes through here: asked of relaygate first when one is configured. */
  async #post(key: ThreadKey, text: string): Promise<{ ts?: string }> {
    if (this.#egress) await this.#egress({ team: key.team, channel: key.channel, thread_ts: key.threadTs }, text);
    return this.#slack.postMessage({ channel: key.channel, threadTs: key.threadTs, text });
  }

  /** Marks agents silent for `idleMs` as released; the next message wakes them. */
  sweepIdle(idleMs: number): string[] {
    const released = this.#ledger.idleAgents(idleMs).map((a) => a.agentName);
    for (const name of released) this.#ledger.setAgentStatus(name, "released");
    return released;
  }

  #roster(except: string): RosterEntry[] {
    return this.#ledger
      .roster()
      .filter((a) => a.agentName !== except)
      .slice(0, 25)
      .map((a) => ({ name: a.agentName, status: a.status, summary: a.summary, threads: a.threads.length }));
  }
}

export { sessionIdFor };

async function withRetry<T>(fn: () => Promise<T>, delaysMs: number[]): Promise<T> {
  for (let attempt = 0; ; attempt++) {
    try {
      return await fn();
    } catch (err) {
      if (attempt >= delaysMs.length) throw err;
      await new Promise((r) => setTimeout(r, delaysMs[attempt]));
    }
  }
}
