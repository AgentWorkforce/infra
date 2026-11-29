// The channel mirror: a Slack channel that shows a relay channel's
// conversation as it happens, and lets people in Slack join it.
//
//   relay #diag ──subscription──▶ Mirror.fromRelay ──chat.postMessage (as the agent)──▶ Slack #relay-diag
//   Slack #relay-diag ──message event──▶ Mirror.fromSlack ──send (as the person)──▶ relay #diag
//
// Each agent posts in Slack under its own name. Each Slack person talks on
// the relay as their own `human` participant, registered the first time they
// post and recovered from a stable secret afterwards, so their @mentions
// route on the relay like anyone else's and agents can @mention them back.
// Relay threads and Slack threads line up through mirror_messages.
//
// Loop guard: relay messages sent by the mirror's own people (or by the
// router) are never posted back to Slack, and Slack bot messages (including
// the mirror's own posts) are never sent to the relay.
import { GateDenied } from "./gate.ts";
import { dataOf, type RelayEventLike } from "./protocol.ts";
import { RETRY_WITHHELD, SlackApiError, type SlackCallOptions } from "./slack.ts";
import { fitSlack, handleCandidates, relayChannelForSlackName, relayHandleFor, relayToSlackText, slackNameForRelayChannel, slackToRelayText } from "./mirror-text.ts";
import { EXISTING_BLOCK, homeView, PAGE_ACTION, PICK_ACTION, type HomeChannel } from "./mirror-home.ts";
import type { AgentLook } from "./mirror-avatar.ts";
import type { MirrorMode, MirrorRow, MirrorStore } from "./mirror-store.ts";

/** The router's own relay client, as the mirror uses it. */
export interface MirrorRelay {
  channels: {
    list(): Promise<Array<{ name: string; topic?: string | null; isArchived?: boolean }>>;
    join(name: string): Promise<unknown>;
    leave(name: string): Promise<unknown>;
  };
  subscribe(channels: string[], onMessage: (raw: unknown) => void): { unsubscribe(): void };
  messages(channel: string, opts?: { limit?: number }): Promise<Array<{ id: string; agentName?: string; text?: string; createdAt?: string; data?: Record<string, unknown> }>>;
}

/** A Slack person's relay client: they send and reply as themselves. */
export interface PersonRelay {
  send(channel: string, text: string, opts?: { data?: Record<string, unknown>; idempotencyKey?: string }): Promise<{ id: string }>;
  reply(id: string, text: string, opts?: { data?: Record<string, unknown>; idempotencyKey?: string }): Promise<{ id: string }>;
  channels: { join(name: string): Promise<unknown> };
}

export interface MirrorSlack {
  /** `opts.beforeRetry` is asked before a rate-limited call is sent again (SlackWeb.call). */
  call(method: string, body: Record<string, unknown>, token?: string, opts?: SlackCallOptions): Promise<Record<string, unknown>>;
}

/** Marks relay messages the mirror sent for a Slack person. */
export const MIRROR_SOURCE = "slack-mirror";

interface SlackUser {
  id: string;
  name: string;
  isBot: boolean;
  isGuest: boolean;
  deleted: boolean;
}

export interface MirrorOptions {
  store: MirrorStore;
  relay: MirrorRelay;
  slack: MirrorSlack;
  /** Registers (first time) or recovers a Slack person's relay identity under `name`. Rejects when the name is someone else's. */
  connectPerson: (name: string, persona: string) => Promise<PersonRelay>;
  /** The router's relay name: its messages are never mirrored. */
  selfName: string;
  botUserId: string;
  /** Slack channel name prefix for the naming convention (default "relay"). */
  prefix?: string;
  /** Slack user IDs allowed to set up mirrors. Empty: any full member of the workspace (not guests). */
  admins?: Set<string>;
  /** Relay messages posted into a new mirror as recent history (0 turns it off). */
  backfill?: number;
  /** False forces every mirror read-only (Slack messages are not sent to the relay). */
  allowWrites?: boolean;
  /** Relay channels never offered for mirroring (the router's own thread channel). */
  hiddenChannels?: Set<string>;
  /** Asked before every Slack post (relaygate); rejects to withhold. */
  egress?: (ref: { team: string; channel: string; thread_ts: string }, text: string) => Promise<void>;
  /** May the mirror post in this Slack channel? (refuses channels shared outside the workspace) */
  channelOk?: (slackChannel: string) => Promise<boolean>;
  /** How each relay participant looks in Slack (mirror-avatar.ts); without it, a name and an emoji. */
  looks?: { look(name: string, type?: string): Promise<AgentLook> };
  log?: (m: string) => void;
  /** First wait before a mirror that couldn't subscribe at start tries again (doubles, up to 5 minutes). */
  activateRetryMs?: number;
}

type Optional = "egress" | "channelOk" | "looks";
type Resolved = Required<Omit<MirrorOptions, Optional>> & Pick<MirrorOptions, Optional>;

export class Mirror {
  readonly #o: Resolved;
  readonly #subs = new Map<string, { unsubscribe(): void }>();
  readonly #people = new Map<string, Promise<PersonRelay>>();
  readonly #joined = new Set<string>();
  readonly #users = new Map<string, { user: SlackUser; at: number }>();
  readonly #chains = new Map<string, Promise<unknown>>();
  readonly #noticed = new Map<string, number>();
  /** Who posted the last top-level message in each Slack channel: an agent's owner line shows when the speaker changes. */
  readonly #lastSpeaker = new Map<string, string>();
  /** Open "Start mirroring" prompts, by team/channel, so they can be closed when a mirror starts another way. */
  readonly #offers = new Map<string, string>();
  /** Slack channel names the App Home is creating right now: the bot joining them is not an invitation. */
  readonly #creating = new Set<string>();
  /**
   * Bumped each time a Slack channel's mirror stops, so work queued for an
   * earlier mirror is dropped even if the same mapping is set up again.
   */
  readonly #generation = new Map<string, number>();
  /** Live relay messages waiting in a Slack channel's queue (by message id): a setup's backfill leaves them to the live path. */
  readonly #queuedLive = new Map<string, Map<string, number>>();
  /** Retries for mirrors that couldn't subscribe at start, by relay channel. */
  readonly #retries = new Map<string, ReturnType<typeof setTimeout>>();

  constructor(opts: MirrorOptions) {
    this.#o = {
      prefix: "relay",
      admins: new Set(),
      backfill: 20,
      allowWrites: true,
      hiddenChannels: new Set(),
      log: () => {},
      activateRetryMs: 30_000,
      ...opts,
    };
  }

  /** Subscribes to every active mirror's relay channel (on router start). */
  async start(): Promise<void> {
    for (const m of this.#o.store.list()) {
      if (m.status !== "active") continue;
      await this.#activateOrRetry(m.relayChannel, this.#o.activateRetryMs);
    }
  }

  /** Subscribes a saved mirror's relay channel; if the relay can't be reached yet, tries again later instead of staying silent. */
  async #activateOrRetry(relayChannel: string, wait: number): Promise<void> {
    this.#retries.delete(relayChannel);
    if (!this.#o.store.allByRelay(relayChannel).some((m) => m.status === "active")) return; // stopped meanwhile
    try {
      await this.#activate(relayChannel);
    } catch (err) {
      this.#o.log(`mirror ${relayChannel}: not active (${(err as Error).message}); trying again in ${Math.round(wait / 1000)}s`);
      const timer = setTimeout(() => void this.#activateOrRetry(relayChannel, Math.min(wait * 2, 5 * 60_000)), wait);
      timer.unref?.();
      this.#retries.set(relayChannel, timer);
    }
  }

  /** Stops following every relay channel (on shutdown); mirrors stay saved for the next start. */
  stop(): void {
    for (const sub of this.#subs.values()) sub.unsubscribe();
    this.#subs.clear();
    for (const t of this.#retries.values()) clearTimeout(t);
    this.#retries.clear();
  }

  /** True when a Slack channel is mirrored: its messages belong to the mirror, not the thread router. */
  isMirrored(team: string, slackChannel: string): boolean {
    return this.#o.store.bySlack(team, slackChannel)?.status === "active";
  }

  /** A relay message in a mirrored channel, posted into each Slack channel that mirrors it. */
  async fromRelay(ev: RelayEventLike): Promise<number> {
    if (ev.type !== "message.created" && ev.type !== "thread.reply") return 0;
    const relayChannel = (ev.channel ?? "").replace(/^#/, "");
    const msg = ev.message;
    if (!relayChannel || !msg?.id || !msg.text || !msg.agentName) return 0;
    if (this.#fromMirror(msg.agentName, dataOf(msg))) return 0;
    const mirrors = this.#o.store.allByRelay(relayChannel).filter((m) => m.status === "active");
    let posted = 0;
    const generations = mirrors.map((m) => this.#gen(m.team, m.slackChannel));
    for (const [i, m] of mirrors.entries()) {
      const key = `${m.team}/${m.slackChannel}`;
      const queued = this.#queuedLive.get(key) ?? new Map<string, number>();
      this.#queuedLive.set(key, queued);
      queued.set(msg.id, (queued.get(msg.id) ?? 0) + 1);
      try {
        const ok = await this.#serial(m.slackChannel, () => {
          // Re-read inside the queue: the mirror may have stopped, moved or been set up again while this waited.
          const now = this.#current(m.team, m.slackChannel, m.relayChannel, generations[i]!);
          return now ? this.#postRelayMessage(now, { ...msg, agentName: msg.agentName!, text: msg.text! }, ev.parentId) : Promise.resolve(false);
        });
        if (ok) posted++;
      } catch (err) {
        // One Slack channel failing (not_in_channel, say) doesn't keep the message from the others.
        this.#o.log(`mirror relay ${msg.id} -> slack ${m.slackChannel} failed: ${(err as Error).message}`);
      } finally {
        const left = (queued.get(msg.id) ?? 1) - 1;
        if (left > 0) queued.set(msg.id, left);
        else queued.delete(msg.id);
        if (!queued.size) this.#queuedLive.delete(key);
      }
    }
    return posted;
  }

  /**
   * A Slack event in a mirrored channel. Returns true when the mirror took it
   * (the thread router must then leave it alone), false when the channel is
   * not mirrored.
   */
  async fromSlack(team: string, event: Record<string, unknown>): Promise<boolean> {
    const channel = str(event.channel);
    const mirror = channel ? this.#o.store.bySlack(team, channel) : null;
    if (!mirror || mirror.status !== "active") return false;
    // Mentions of the app arrive twice (app_mention and message); the message is enough.
    if (event.type !== "message") return true;
    if (event.bot_id || event.subtype || event.hidden) return true;
    const user = str(event.user);
    const ts = str(event.ts);
    const text = str(event.text);
    if (!user || !ts || !text || user === this.#o.botUserId) return true;
    const generation = this.#gen(team, channel);
    await this.#serial(channel, async () => {
      // Re-read inside the queue: the mirror may have been stopped, set up again or made read-only while this waited.
      const now = this.#current(team, channel, mirror.relayChannel, generation);
      if (!now) return;
      if (this.#o.store.relayIdFor(team, channel, ts)) return; // Slack retry
      if (!this.#o.allowWrites || now.mode === "ro") {
        return this.#notice(team, channel, user, "This channel mirrors an Agent Relay channel read-only: your message was not sent to the agents.");
      }
      // Asked fresh, not from the name cache: a member who became a guest must not keep writing.
      const who = await this.#user(user, { fresh: true });
      if (!who || who.isBot || who.deleted) return;
      if (who.isGuest) return this.#notice(team, channel, user, "Guests can read this mirror but can't send messages to the agents.");
      const person = await this.#person(team, who);
      if (!person) return this.#notice(team, channel, user, "Couldn't connect you to Agent Relay; your message was not sent.");
      await this.#join(person.name, person.client, now.relayChannel);
      const relayText = await this.#toRelay(team, text);
      const threadTs = str(event.thread_ts);
      const parentRelayId = threadTs && threadTs !== ts ? this.#o.store.relayIdFor(team, channel, threadTs) : null;
      const opts = {
        data: { source: MIRROR_SOURCE, slack: { team, channel, ts, user } },
        idempotencyKey: `slack-mirror:${team}:${channel}:${ts}`,
      };
      const sent = parentRelayId ? await person.client.reply(parentRelayId, relayText, opts) : await person.client.send(now.relayChannel, relayText, opts);
      this.#o.store.link(team, channel, ts, sent.id, "slack");
      this.#o.log(`mirror slack ${channel}:${ts} -> relay #${now.relayChannel} ${sent.id} as @${person.name}`);
    });
    return true;
  }

  /**
   * The bot was added to a Slack channel. A channel named by the convention
   * (`#relay-<name>`) gets an offer to start mirroring the relay channel
   * `<name>`; nothing starts until someone allowed to set up mirrors accepts.
   */
  async onBotJoined(team: string, slackChannel: string): Promise<void> {
    if (this.#o.store.bySlack(team, slackChannel)) return;
    const info = await this.#o.slack.call("conversations.info", { channel: slackChannel });
    const name = str((info.channel as Record<string, unknown> | undefined)?.name);
    const relayChannel = relayChannelForSlackName(name, this.#o.prefix);
    if (!relayChannel || this.#creating.has(`${team}/${name}`)) return;
    const exists = (await this.#relayChannels()).some((c) => c.name === relayChannel);
    if (!exists) {
      await this.#post({ team, channel: slackChannel }, { text: `There's no Agent Relay channel named \`${relayChannel}\`, so nothing is mirrored here.` });
      return;
    }
    if (this.#o.store.bySlack(team, slackChannel)) return;
    const ts = await this.#post(
      { team, channel: slackChannel },
      {
        text: `Mirror the Agent Relay channel ${relayChannel} here?`,
        blocks: [
          { type: "section", text: { type: "mrkdwn", text: `This channel's name matches the Agent Relay channel *${relayChannel}*. Mirror it here? ${this.#o.allowWrites ? "Everyone in this channel will see the agents' conversation, and full members can reply to them." : "Everyone in this channel will see the agents' conversation (read-only: replies don't reach the agents)."}` } },
          { type: "actions", elements: [{ type: "button", style: "primary", action_id: "mirror.enable", value: relayChannel, text: { type: "plain_text", text: "Start mirroring" } }] },
        ],
      },
    );
    if (!ts) return;
    this.#offers.set(`${team}/${slackChannel}`, ts);
    // A mirror may have started (App Home) while the prompt was being posted.
    if (this.#o.store.bySlack(team, slackChannel)) await this.#closeOffer(team, slackChannel);
  }

  /** Removes an open "Start mirroring" prompt: the channel is already mirrored. */
  async #closeOffer(team: string, channel: string): Promise<void> {
    const key = `${team}/${channel}`;
    const ts = this.#offers.get(key);
    if (!ts) return;
    this.#offers.delete(key);
    await this.#o.slack.call("chat.delete", { channel, ts }).catch(() => undefined);
  }

  /** Publishes the App Home tab for a person: every relay channel and where it is mirrored. */
  async publishHome(team: string, user: string, notice?: string, page = 0): Promise<void> {
    const canManage = await this.canManage(user);
    const mirrors = new Map(this.#o.store.list(team).map((m) => [m.relayChannel, m] as const));
    const channels: HomeChannel[] = (await this.#relayChannels()).map((c) => ({ name: c.name, topic: c.topic ?? null, mirror: mirrors.get(c.name) ?? null }));
    // Mirrors of relay channels that are gone still show, so they can be removed.
    for (const m of mirrors.values()) if (!channels.some((c) => c.name === m.relayChannel)) channels.push({ name: m.relayChannel, topic: null, mirror: m, missing: true });
    await this.#o.slack.call("views.publish", {
      user_id: user,
      view: homeView({ channels, canManage, prefix: this.#o.prefix, writesAllowed: this.#o.allowWrites, notice, page }),
    });
  }

  /** A Block Kit action from the App Home tab or a mirror prompt. */
  async onAction(payload: Record<string, unknown>): Promise<void> {
    if (payload.type !== "block_actions") return;
    const user = str((payload.user as Record<string, unknown> | undefined)?.id);
    const team = str((payload.team as Record<string, unknown> | undefined)?.id) || str((payload.user as Record<string, unknown> | undefined)?.team_id);
    const action = ((payload.actions as Array<Record<string, unknown>> | undefined) ?? [])[0];
    if (!user || !team || !action) return;
    const id = str(action.action_id);
    if (!id.startsWith("mirror.")) return;
    const view = payload.view as Record<string, unknown> | undefined;
    const fromHome = view?.type === "home";
    // Paging through the Home tab changes nothing, so anyone may.
    if (id.startsWith(`${PAGE_ACTION}.`)) return void (fromHome && (await this.publishHome(team, user, undefined, Number(str(action.value)) || 0)));
    const page = fromHome ? homePage(view) : 0;
    if (!(await this.canManage(user))) {
      if (fromHome) await this.publishHome(team, user, "Only mirror admins can change mirrors.", page);
      else await this.#ephemeral(str((payload.channel as Record<string, unknown> | undefined)?.id), user, "Only mirror admins can change mirrors.");
      return;
    }
    let notice: string | null;
    try {
      notice = await this.#act(team, user, id, action, payload);
      if (notice === null) return; // half of the existing-channel picker: wait for the other half
    } catch (err) {
      notice = `That didn't work: ${(err as Error).message}`;
      this.#o.log(`mirror action ${id} by ${user} failed: ${(err as Error).message}`);
      if (!fromHome) await this.#ephemeral(str((payload.channel as Record<string, unknown> | undefined)?.id), user, notice);
    }
    if (fromHome) await this.publishHome(team, user, notice ?? undefined, page);
  }

  /** Mirror admins, or (with none configured) any full member of the workspace. */
  async canManage(user: string): Promise<boolean> {
    if (this.#o.admins.size > 0) return this.#o.admins.has(user);
    const who = await this.#user(user, { fresh: true });
    return Boolean(who && !who.isBot && !who.isGuest && !who.deleted);
  }

  async #act(team: string, user: string, id: string, action: Record<string, unknown>, payload: Record<string, unknown>): Promise<string | null> {
    // The ⋯ menu on a mirror row: "mode:<channel>" or "remove:<channel>".
    if (id === "mirror.manage") {
      const picked = str((action.selected_option as Record<string, unknown> | undefined)?.value);
      const [verb, channel] = [picked.slice(0, picked.indexOf(":")), picked.slice(picked.indexOf(":") + 1)];
      if (verb === "mode" || verb === "remove") return this.#act(team, user, `mirror.${verb}`, { value: channel }, payload);
      return "Unknown action.";
    }
    const value = str(action.value);
    switch (id) {
      case PICK_ACTION:
        return this.#mapExisting(team, user, action, payload);
      case "mirror.create":
        return this.#create(team, user, value);
      case "mirror.map": {
        if (str(action.block_id).startsWith(EXISTING_BLOCK)) return this.#mapExisting(team, user, action, payload);
        const relayChannel = str(action.block_id).replace(/^map:/, "");
        return this.#map(team, user, relayChannel, str(action.selected_conversation), true);
      }
      case "mirror.enable": {
        const channel = str((payload.channel as Record<string, unknown> | undefined)?.id);
        this.#offers.delete(`${team}/${channel}`); // this prompt is updated below, not deleted
        const notice = await this.#map(team, user, value, channel, false);
        const ts = str((payload.message as Record<string, unknown> | undefined)?.ts) || str((payload.container as Record<string, unknown> | undefined)?.message_ts);
        if (ts) await this.#o.slack.call("chat.update", { channel, ts, text: notice, blocks: [{ type: "context", elements: [{ type: "mrkdwn", text: notice }] }] }).catch(() => undefined);
        return notice;
      }
      case "mirror.remove":
        // In the channel's queue: nothing already waiting there is posted or sent once it's stopped.
        return this.#serial(value, () => this.#remove(team, value));
      case "mirror.mode":
        return this.#serial(value, async () => {
          const m = this.#o.store.bySlack(team, value);
          if (!m) return "That mirror is gone.";
          const mode: MirrorMode = m.mode === "rw" ? "ro" : "rw";
          if (mode === "rw" && !this.#o.allowWrites) return "This install is read-only: mirrors can't take replies.";
          this.#o.store.setMode(team, value, mode);
          await this.#post({ team, channel: value }, { text: mode === "ro" ? `<@${user}> made this mirror read-only.` : `<@${user}> opened this mirror for replies to the agents.` });
          return `<#${value}> is now ${mode === "ro" ? "read-only" : "read-write"}.`;
        });
      default:
        return "Unknown action.";
    }
  }

  /**
   * The App Home's shared picker: a relay channel and an existing Slack
   * channel, chosen in either order. Maps once both are set; until then
   * nothing changes (null: the Home tab isn't republished).
   */
  async #mapExisting(team: string, user: string, action: Record<string, unknown>, payload: Record<string, unknown>): Promise<string | null> {
    const state = (((payload.view as Record<string, unknown> | undefined)?.state as Record<string, unknown> | undefined)?.values ?? {}) as Record<string, Record<string, Record<string, unknown>>>;
    const block = Object.entries(state).find(([id]) => id === EXISTING_BLOCK || id.startsWith(`${EXISTING_BLOCK}:`))?.[1] ?? {};
    const relayChannel =
      str((action.selected_option as Record<string, unknown> | undefined)?.value) ||
      str((block[PICK_ACTION]?.selected_option as Record<string, unknown> | undefined)?.value);
    const channel = str(action.selected_conversation) || str(block["mirror.map"]?.selected_conversation);
    if (!relayChannel || !channel) return null;
    return this.#map(team, user, relayChannel, channel, true);
  }

  /** Creates `#relay-<name>`, invites the person, and starts mirroring into it. */
  async #create(team: string, user: string, relayChannel: string): Promise<string> {
    if (!(await this.#relayChannels()).some((c) => c.name === relayChannel)) return `There's no Agent Relay channel named \`${relayChannel}\`.`;
    const existing = this.#o.store.byRelay(team, relayChannel);
    if (existing) return `\`${relayChannel}\` is already mirrored to <#${existing.slackChannel}>.`;
    const { name } = slackNameForRelayChannel(relayChannel, this.#o.prefix);
    let created: Record<string, unknown>;
    const creating = `${team}/${name}`;
    this.#creating.add(creating);
    try {
      try {
        created = await this.#o.slack.call("conversations.create", { name, is_private: false });
      } catch (err) {
        if (slackCode(err) === "name_taken") return `A Slack channel named #${name} already exists. Use "Map to existing" to mirror into it.`;
        throw err;
      }
      const channel = str((created.channel as Record<string, unknown> | undefined)?.id);
      if (!channel) throw new Error("Slack created no channel id");
      await this.#o.slack.call("conversations.invite", { channel, users: user }).catch((err) => {
        if (slackCode(err) !== "already_in_channel" && slackCode(err) !== "cant_invite_self") throw err;
      });
      await this.#begin(team, user, relayChannel, channel);
      return `Created <#${channel}>: it mirrors \`${relayChannel}\`.`;
    } finally {
      this.#creating.delete(creating);
    }
  }

  /** Mirrors a relay channel into an existing Slack channel. */
  async #map(team: string, user: string, relayChannel: string, channel: string, joinFirst: boolean): Promise<string> {
    if (!channel) return "Pick a Slack channel.";
    if (!(await this.#relayChannels()).some((c) => c.name === relayChannel)) return `There's no Agent Relay channel named \`${relayChannel}\`.`;
    const byRelay = this.#o.store.byRelay(team, relayChannel);
    if (byRelay && byRelay.slackChannel !== channel) return `\`${relayChannel}\` is already mirrored to <#${byRelay.slackChannel}>. Remove that mirror first.`;
    const bySlack = this.#o.store.bySlack(team, channel);
    if (bySlack && bySlack.relayChannel !== relayChannel) return `<#${channel}> already mirrors \`${bySlack.relayChannel}\`. Remove that mirror first.`;
    if (bySlack) return `<#${channel}> already mirrors \`${relayChannel}\`.`;
    if (this.#o.channelOk && !(await this.#o.channelOk(channel))) return `<#${channel}> is shared outside this workspace (or not allowed), so it can't be a mirror.`;
    if (joinFirst) {
      await this.#o.slack.call("conversations.join", { channel }).catch((err) => {
        // Private channels can't be joined; the bot has to be invited, and posting below says if it wasn't.
        const code = slackCode(err);
        if (code !== "method_not_supported_for_channel_type" && code !== "already_in_channel" && code !== "channel_not_found") throw err;
      });
    }
    await this.#begin(team, user, relayChannel, channel);
    return `<#${channel}> now mirrors \`${relayChannel}\`.`;
  }

  /**
   * Sets up a mirror in the Slack channel's queue, like every other change to
   * it: a stop waits until setup (backfill included) is done, and work queued
   * meanwhile runs after it, against the mirror as setup left it.
   */
  #begin(team: string, user: string, relayChannel: string, channel: string): Promise<void> {
    return this.#serial(channel, async () => {
      // Checked again in the queue: another setup may have taken the channel while this waited.
      const taken = this.#o.store.bySlack(team, channel);
      if (taken) throw new Error(`<#${channel}> already mirrors \`${taken.relayChannel}\``);
      const m = this.#o.store.upsert({ team, slackChannel: channel, relayChannel, mode: this.#o.allowWrites ? "rw" : "ro", createdBy: user });
      await this.#closeOffer(team, channel);
      try {
        await this.#activate(relayChannel);
        const how = m.mode === "rw" ? "Replies here go to the agents, and you can @mention them." : "It's read-only: messages here don't reach the agents.";
        const announced = await this.#post({ team, channel }, { text: `<@${user}> started mirroring the Agent Relay channel *${relayChannel}* here. ${how}` });
        // Withheld (shared outside the workspace since the check above, or a retry refused): not a mirror.
        if (!announced) throw new Error(`<#${channel}> can't take mirror posts (shared outside this workspace, or not allowed)`);
        await this.#backfill(m);
      } catch (err) {
        // Not left half set up: a mirror that can't post or subscribe is removed again, and
        // work queued for it is dropped even if the same mirror is set up again later.
        this.#o.store.remove(team, channel);
        this.#bump(team, channel);
        await this.#release(relayChannel);
        if (slackCode(err) === "not_in_channel" || slackCode(err) === "channel_not_found") throw new Error(`invite the app to <#${channel}> first`);
        throw err;
      }
      this.#o.log(`mirror on: relay #${relayChannel} <-> slack ${team}/${channel} by ${user}`);
    });
  }

  async #remove(team: string, channel: string): Promise<string> {
    const m = this.#o.store.remove(team, channel);
    if (!m) return "That mirror is gone.";
    this.#bump(team, channel);
    await this.#release(m.relayChannel);
    await this.#post({ team, channel }, { text: `This channel no longer mirrors the Agent Relay channel *${m.relayChannel}*.` }).catch(() => undefined);
    this.#o.log(`mirror off: relay #${m.relayChannel} -/- slack ${team}/${channel}`);
    return `<#${channel}> no longer mirrors \`${m.relayChannel}\`.`;
  }

  /** Stops following a relay channel once no Slack channel mirrors it. */
  async #release(relayChannel: string): Promise<void> {
    if (this.#o.store.allByRelay(relayChannel).length > 0) return;
    this.#subs.get(relayChannel)?.unsubscribe();
    this.#subs.delete(relayChannel);
    await this.#o.relay.channels.leave(relayChannel).catch(() => undefined);
  }

  async #activate(relayChannel: string): Promise<void> {
    if (this.#subs.has(relayChannel)) return;
    await this.#o.relay.channels.join(relayChannel).catch((err) => {
      if ((err as { status?: number }).status !== 409) throw err;
    });
    const sub = this.#o.relay.subscribe([relayChannel], (raw) => {
      void this.fromRelay(toRelayEvent(raw)).catch((err) => this.#o.log(`mirror relay -> slack failed: ${(err as Error).message}`));
    });
    this.#subs.set(relayChannel, sub);
  }

  async #backfill(m: MirrorRow): Promise<void> {
    if (this.#o.backfill <= 0) return;
    // Messages already waiting in the live queue are left to it: posted once, as threads that later replies can find.
    const live = this.#queuedLive.get(`${m.team}/${m.slackChannel}`);
    const msgs = (await this.#o.relay.messages(m.relayChannel, { limit: this.#o.backfill }).catch(() => []))
      .filter((x) => x.text && x.agentName && !this.#fromMirror(x.agentName, x.data) && !live?.has(x.id))
      .sort((a, b) => String(a.createdAt ?? "").localeCompare(String(b.createdAt ?? "")));
    if (!msgs.length) return;
    const head = await this.#post({ team: m.team, channel: m.slackChannel }, { text: `Recent messages in *${m.relayChannel}* (${msgs.length}), before this mirror started:` });
    if (!head) return;
    for (const x of msgs) {
      await this.#post({ team: m.team, channel: m.slackChannel, threadTs: head }, { text: fitSlack(`*${x.agentName}*: ${relayToSlackText(x.text!, this.#slackNames(m.team))}`) });
    }
  }

  async #postRelayMessage(m: MirrorRow, msg: { id: string; agentName: string; text: string; agentType?: string }, parentId?: string): Promise<boolean> {
    if (this.#o.store.slackTsFor(m.team, m.slackChannel, msg.id)) return false; // already posted
    const threadTs = parentId ? this.#o.store.slackTsFor(m.team, m.slackChannel, parentId) ?? undefined : undefined;
    const text = fitSlack(relayToSlackText(msg.text, this.#slackNames(m.team)));
    const look = this.#o.looks
      ? await this.#o.looks.look(msg.agentName, msg.agentType).catch(() => null)
      : null;
    const icon = look?.iconUrl
      ? { icon_url: look.iconUrl }
      : { icon_emoji: look?.iconEmoji ?? (msg.agentType === "human" ? ":bust_in_silhouette:" : ":robot_face:") };
    const speakerKey = `${m.team}/${m.slackChannel}`;
    // Whose agent this is, once per run of top-level messages from the same agent.
    const ownerLine = !threadTs && look?.owner && this.#lastSpeaker.get(speakerKey) !== msg.agentName ? ownerBlocks(text, look) : null;
    let ts: string | null;
    try {
      ts = await this.#post(
        { team: m.team, channel: m.slackChannel, threadTs },
        {
          text,
          username: look?.username ?? msg.agentName.slice(0, 80),
          ...icon,
          ...(ownerLine ? { blocks: ownerLine } : {}),
        },
      );
    } catch (err) {
      if (!(err instanceof GateDenied)) throw err;
      this.#o.log(`mirror relay ${msg.id} @${msg.agentName} withheld from slack ${m.slackChannel} (${err.code})`);
      return false;
    }
    if (ts) this.#o.store.link(m.team, m.slackChannel, ts, msg.id, "relay");
    if (ts && !threadTs) this.#lastSpeaker.set(speakerKey, msg.agentName);
    return Boolean(ts);
  }

  /** Every Slack post goes through here: relaygate is asked first when configured. Returns the message ts. */
  async #post(ref: { team: string; channel: string; threadTs?: string }, body: Record<string, unknown> & { text: string }): Promise<string | null> {
    // Checked on every post, not only at setup: a mirror's channel can be shared outside the workspace later.
    if (!(await this.#channelAllowed(ref.channel))) {
      this.#o.log(`mirror post to ${ref.channel} withheld (shared outside the workspace, or not allowed)`);
      return null;
    }
    if (this.#o.egress) {
      await this.#o.egress({ team: ref.team, channel: ref.channel, thread_ts: ref.threadTs ?? "" }, body.text);
      // The gate can take a while: the channel may have been shared meanwhile.
      if (!(await this.#channelAllowed(ref.channel))) {
        this.#o.log(`mirror post to ${ref.channel} withheld after relaygate (shared outside the workspace, or not allowed)`);
        return null;
      }
    }
    let r: Record<string, unknown>;
    try {
      r = await this.#o.slack.call(
        "chat.postMessage",
        { channel: ref.channel, ...(ref.threadTs ? { thread_ts: ref.threadTs } : {}), unfurl_links: false, ...body },
        undefined,
        // A rate-limited post waits before it is resent; the channel may have been shared meanwhile.
        { beforeRetry: () => this.#channelAllowed(ref.channel) },
      );
    } catch (err) {
      if (!(err instanceof SlackApiError && err.code === RETRY_WITHHELD)) throw err;
      this.#o.log(`mirror post to ${ref.channel} withheld on retry (shared outside the workspace, or not allowed)`);
      return null;
    }
    return typeof r.ts === "string" ? r.ts : null;
  }

  /**
   * channelOk, asked on every post with no cache of its own: the router's
   * channel lookup trusts an answer for 15 seconds at most and forgets a
   * channel as soon as Slack reports it shared (channel_shared). Fails closed.
   */
  async #channelAllowed(channel: string): Promise<boolean> {
    if (!this.#o.channelOk) return true;
    return this.#o.channelOk(channel).catch(() => false);
  }

  #gen(team: string, slackChannel: string): number {
    return this.#generation.get(`${team}/${slackChannel}`) ?? 0;
  }

  /** A Slack channel's mirror ended (stopped, or a failed setup rolled back). */
  #bump(team: string, slackChannel: string): void {
    this.#generation.set(`${team}/${slackChannel}`, this.#gen(team, slackChannel) + 1);
  }

  /** The mirror of a Slack channel if it is the same mirror as when the work was queued: still active, same relay channel, never stopped since. */
  #current(team: string, slackChannel: string, relayChannel: string, generation: number): MirrorRow | null {
    if (this.#gen(team, slackChannel) !== generation) return null;
    const m = this.#o.store.bySlack(team, slackChannel);
    return m && m.status === "active" && m.relayChannel === relayChannel ? m : null;
  }

  /** Tells one person something in the channel, at most once an hour per message. */
  async #notice(team: string, channel: string, user: string, text: string): Promise<void> {
    const key = `${team}/${channel}/${user}/${text}`;
    const last = this.#noticed.get(key) ?? 0;
    if (Date.now() - last < 60 * 60_000) return;
    this.#noticed.set(key, Date.now());
    await this.#ephemeral(channel, user, text);
  }

  async #ephemeral(channel: string, user: string, text: string): Promise<void> {
    if (!channel) return;
    // Same rule as #post: nothing goes into a channel shared outside the workspace.
    if (!(await this.#channelAllowed(channel))) return void this.#o.log(`mirror notice in ${channel} withheld (shared outside the workspace, or not allowed)`);
    await this.#o.slack.call("chat.postEphemeral", { channel, user, text }, undefined, { beforeRetry: () => this.#channelAllowed(channel) }).catch((err) => this.#o.log(`mirror ephemeral failed: ${(err as Error).message}`));
  }

  /** Messages sent through the mirror (by its people or the router) are never mirrored back. */
  #fromMirror(agentName: string, data: Record<string, unknown> | undefined): boolean {
    return agentName === this.#o.selfName || data?.source === MIRROR_SOURCE || this.#o.store.personByRelayName(agentName) !== null;
  }

  #slackNames(team: string) {
    return {
      person: (handle: string) => {
        const p = this.#o.store.personByRelayName(handle);
        return p && p.team === team ? p.slackUser : undefined;
      },
    };
  }

  async #toRelay(team: string, text: string): Promise<string> {
    // Display names of mentioned people the mirror has no handle for, so the relay text still says who.
    const ids = [...text.matchAll(/<@([A-Z0-9]+)(?:\|[^>]*)?>/g)].map((x) => x[1]!).filter((id) => !this.#o.store.person(team, id));
    const names = new Map<string, string>();
    for (const id of new Set(ids)) {
      const who = await this.#user(id).catch(() => null);
      if (who) names.set(id, who.name);
    }
    return slackToRelayText(text, {
      person: (id) => this.#o.store.person(team, id)?.relayName,
      displayName: (id) => names.get(id),
    });
  }

  /** The person's relay identity: the saved one, or a new one under the first free handle. */
  async #person(team: string, who: SlackUser): Promise<{ name: string; client: PersonRelay } | null> {
    const saved = this.#o.store.person(team, who.id);
    if (saved) {
      const client = await this.#connect(saved.relayName, who).catch((err) => {
        this.#o.log(`mirror person ${who.id} as @${saved.relayName}: ${(err as Error).message}`);
        return null;
      });
      return client ? { name: saved.relayName, client } : null;
    }
    for (const name of handleCandidates(relayHandleFor(who.name, who.id), who.id)) {
      if (name === this.#o.selfName || this.#o.store.relayNameTaken(name)) continue;
      try {
        const client = await this.#connect(name, who);
        this.#o.store.savePerson({ team, slackUser: who.id, relayName: name, displayName: who.name });
        this.#o.log(`mirror person ${team}/${who.id} is @${name} on the relay`);
        return { name, client };
      } catch (err) {
        // Taken by a relay participant that isn't this person: try the next handle.
        this.#o.log(`mirror person ${who.id}: @${name} unavailable (${(err as Error).message})`);
      }
    }
    return null;
  }

  #connect(name: string, who: SlackUser): Promise<PersonRelay> {
    let p = this.#people.get(name);
    if (!p) {
      p = this.#o.connectPerson(name, `${who.name} (in Slack)`);
      this.#people.set(name, p);
      p.catch(() => this.#people.delete(name));
    }
    return p;
  }

  async #join(name: string, client: PersonRelay, relayChannel: string): Promise<void> {
    const key = `${name}/${relayChannel}`;
    if (this.#joined.has(key)) return;
    await client.channels.join(relayChannel).catch((err) => {
      if ((err as { status?: number }).status !== 409) throw err;
    });
    this.#joined.add(key);
  }

  /** A Slack user. The cached answer (10 minutes) is for names; `fresh` asks Slack, for anything that authorizes. */
  async #user(id: string, opts: { fresh?: boolean } = {}): Promise<SlackUser | null> {
    const hit = this.#users.get(id);
    if (!opts.fresh && hit && Date.now() - hit.at < 10 * 60_000) return hit.user;
    const r = await this.#o.slack.call("users.info", { user: id }).catch((err) => {
      this.#o.log(`mirror users.info ${id}: ${(err as Error).message}`);
      return null;
    });
    const u = r?.user as Record<string, unknown> | undefined;
    if (!u) return null;
    const profile = (u.profile ?? {}) as Record<string, unknown>;
    const user: SlackUser = {
      id,
      name: str(profile.display_name) || str(profile.real_name) || str(u.real_name) || str(u.name) || id,
      isBot: u.is_bot === true || id === "USLACKBOT",
      isGuest: u.is_restricted === true || u.is_ultra_restricted === true,
      deleted: u.deleted === true,
    };
    this.#users.set(id, { user, at: Date.now() });
    return user;
  }

  async #relayChannels(): Promise<Array<{ name: string; topic?: string | null }>> {
    const all = await this.#o.relay.channels.list();
    return all.filter((c) => !c.isArchived && !this.#o.hiddenChannels.has(c.name)).sort((a, b) => a.name.localeCompare(b.name));
  }

  /** One Slack channel's posts in order: a thread reply never lands before its parent. */
  #serial<T>(key: string, fn: () => Promise<T>): Promise<T> {
    const prev = this.#chains.get(key) ?? Promise.resolve();
    const next = prev.then(fn, fn);
    const settled = next.catch(() => undefined);
    this.#chains.set(key, settled);
    void settled.then(() => {
      if (this.#chains.get(key) === settled) this.#chains.delete(key);
    });
    return next;
  }
}

/**
 * The message as sections, then a context line saying whose agent it is
 * ("[photo] Sam's agent · Claude Code"). The photo is the owner's Slack
 * profile photo, which Slack serves itself. Null when the text is too long
 * to fit in blocks: the plain text is posted instead.
 */
export function ownerBlocks(text: string, look: AgentLook): Array<Record<string, unknown>> | null {
  if (!look.owner) return null;
  const sections: Array<Record<string, unknown>> = [];
  let rest = text;
  while (rest.length > 0) {
    let cut = rest.length <= 3000 ? rest.length : rest.lastIndexOf("\n", 3000);
    if (cut <= 0) cut = 3000;
    sections.push({ type: "section", text: { type: "mrkdwn", text: rest.slice(0, cut) } });
    rest = rest.slice(cut).replace(/^\n/, "");
    if (sections.length > 45) return null;
  }
  const who = `${escapeMrkdwn(look.owner.name)}'s agent${look.harnessLabel ? ` · ${escapeMrkdwn(look.harnessLabel)}` : ""}`;
  const elements: Array<Record<string, unknown>> = [];
  if (look.owner.image) elements.push({ type: "image", image_url: look.owner.image, alt_text: look.owner.name.slice(0, 200) });
  elements.push({ type: "mrkdwn", text: who });
  return [...sections, { type: "context", elements }];
}

function escapeMrkdwn(s: string): string {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

/** A raw relay WebSocket event (camelized by the SDK, or snake_case from older engines). */
export function toRelayEvent(raw: unknown): RelayEventLike {
  const r = (raw ?? {}) as Record<string, unknown>;
  const m = (r.message ?? {}) as Record<string, unknown>;
  return {
    type: String(r.type ?? ""),
    channel: (r.channel as string | undefined) ?? undefined,
    parentId: (r.parentId ?? r.parent_id) as string | undefined,
    message: {
      id: String(m.id ?? ""),
      agentName: (m.agentName ?? m.agent_name) as string | undefined,
      agentType: (m.agentType ?? m.agent_type) as string | undefined,
      text: m.text as string | undefined,
      metadata: m.metadata as Record<string, unknown> | undefined,
      data: m.data as Record<string, unknown> | undefined,
    },
  };
}

function str(v: unknown): string {
  return typeof v === "string" ? v : "";
}

function slackCode(err: unknown): string {
  return String((err as { code?: string })?.code ?? "");
}

/** The page a Home tab was showing (homeView keeps it in private_metadata). */
function homePage(view: Record<string, unknown> | undefined): number {
  try {
    const page = (JSON.parse(str(view?.private_metadata) || "{}") as { page?: unknown }).page;
    return typeof page === "number" && Number.isInteger(page) && page >= 0 ? page : 0;
  } catch {
    return 0;
  }
}
