// The App Home tab for the channel mirror: every relay channel, where it is
// mirrored in Slack, and (for mirror admins) the controls to change that.
//
// Laid out to stay calm with many channels: one line per channel, grouped
// into "Mirrored" and "Not mirrored". Each row has a single control on the
// right (a ⋯ menu on mirrors, a plain "Create #relay-<name>" button on the
// rest), and one shared picker at the bottom mirrors into a channel that
// already exists.
import type { MirrorRow } from "./mirror-store.ts";
import { slackNameForRelayChannel } from "./mirror-text.ts";

export interface HomeChannel {
  name: string;
  topic: string | null;
  mirror: MirrorRow | null;
  /** The relay channel is gone (archived or deleted) but a mirror of it remains. */
  missing?: boolean;
}

/** Block ids and action ids the mirror's action handler reads back. */
export const EXISTING_BLOCK = "map:existing";
export const PICK_ACTION = "mirror.pick";
/** Prefix of the Home tab's Previous/Next buttons; their value is the page to show. */
export const PAGE_ACTION = "mirror.page";

/** Slack allows 100 blocks in a view; each channel takes one, so long lists go over pages. */
export const PAGE_SIZE = 70;

export function homeView(opts: { channels: HomeChannel[]; canManage: boolean; prefix: string; writesAllowed: boolean; notice?: string; page?: number }): Record<string, unknown> {
  // Mirrors come first, then the rest; every channel is on some page, so every mirror keeps its controls
  // (including mirrors of relay channels that are gone).
  const allMirrored = opts.channels.filter((c) => c.mirror);
  const allOpen = opts.channels.filter((c) => !c.mirror);
  const pages = Math.max(1, Math.ceil(opts.channels.length / PAGE_SIZE));
  const page = Math.min(Math.max(0, Math.floor(opts.page ?? 0)), pages - 1);
  const start = page * PAGE_SIZE;
  const mirrored = allMirrored.slice(start, start + PAGE_SIZE);
  const open = allOpen.slice(Math.max(0, start - allMirrored.length), Math.max(0, start + PAGE_SIZE - allMirrored.length));
  const blocks: Array<Record<string, unknown>> = [
    { type: "header", text: { type: "plain_text", text: "Channel mirrors" } },
    {
      type: "context",
      elements: [
        {
          type: "mrkdwn",
          text:
            `Show an Agent Relay channel's conversation in Slack as it happens` +
            (opts.writesAllowed ? `; replies there go back to the agents.` : ` (read-only on this install).`) +
            ` Slack channels named \`#${opts.prefix}-<name>\` mirror the relay channel \`<name>\`.`,
        },
      ],
    },
  ];
  if (opts.notice) blocks.push({ type: "context", elements: [{ type: "mrkdwn", text: `*${opts.notice}*` }] });

  if (!opts.channels.length) {
    blocks.push({ type: "divider" }, { type: "section", text: { type: "mrkdwn", text: "There are no Agent Relay channels yet." } });
  }
  if (mirrored.length) {
    blocks.push({ type: "divider" }, group(`Mirrored · ${allMirrored.length}`));
    for (const c of mirrored) blocks.push(mirroredRow(c, opts));
  }
  if (open.length) {
    blocks.push({ type: "divider" }, group(`Not mirrored · ${allOpen.length}`));
    for (const c of open) blocks.push(openRow(c, opts));
  }
  // The picker offers this page's unmirrored channels (at most PAGE_SIZE, within Slack's 100 options).
  if (opts.canManage && open.length) blocks.push(...existingPicker(open));
  if (pages > 1) blocks.push(...pager(page, pages));
  if (!opts.canManage) {
    blocks.push({ type: "context", elements: [{ type: "mrkdwn", text: "Only mirror admins can add or change mirrors." }] });
  }
  // The page rides along, so acting on a row (or a refused action) shows the same page again.
  return { type: "home", private_metadata: JSON.stringify({ page }), blocks };
}

function pager(page: number, pages: number): Array<Record<string, unknown>> {
  const button = (dir: "prev" | "next", text: string, to: number) => ({
    type: "button",
    action_id: `${PAGE_ACTION}.${dir}`,
    value: String(to),
    text: { type: "plain_text", text },
  });
  const elements = [
    ...(page > 0 ? [button("prev", "Previous", page - 1)] : []),
    ...(page < pages - 1 ? [button("next", "Next", page + 1)] : []),
  ];
  return [
    { type: "context", elements: [{ type: "mrkdwn", text: `Page ${page + 1} of ${pages}` }] },
    { type: "actions", elements },
  ];
}

const group = (text: string) => ({ type: "context", elements: [{ type: "mrkdwn", text: `*${text}*` }] });

function topicOf(c: HomeChannel): string {
  return c.topic ? c.topic.replace(/\s+/g, " ").slice(0, 120) : "";
}

function mirroredRow(c: HomeChannel, opts: { canManage: boolean; writesAllowed: boolean }): Record<string, unknown> {
  const m = c.mirror!;
  const status = c.missing
    ? ":warning: The Agent Relay channel is gone"
    : m.mode === "rw" && opts.writesAllowed
      ? "Replies go to the agents"
      : "Read-only";
  const detail = [status, c.missing ? "" : topicOf(c)].filter(Boolean).join(" · ");
  const row: Record<string, unknown> = { type: "section", text: { type: "mrkdwn", text: `*${c.name}*  →  <#${m.slackChannel}>\n${detail}` } };
  if (opts.canManage) {
    row.accessory = {
      type: "overflow",
      action_id: "mirror.manage",
      options: [
        // A read-only install never offers "Allow replies": replies would be refused anyway.
        ...(m.mode === "rw" || opts.writesAllowed
          ? [{ text: { type: "plain_text", text: m.mode === "rw" ? "Make read-only" : "Allow replies" }, value: `mode:${m.slackChannel}` }]
          : []),
        { text: { type: "plain_text", text: "Stop mirroring" }, value: `remove:${m.slackChannel}` },
      ],
    };
  }
  return row;
}

function openRow(c: HomeChannel, opts: { canManage: boolean; prefix: string }): Record<string, unknown> {
  const topic = topicOf(c);
  const row: Record<string, unknown> = { type: "section", text: { type: "mrkdwn", text: `*${c.name}*${topic ? `\n${topic}` : ""}` } };
  if (opts.canManage) {
    const { name } = slackNameForRelayChannel(c.name, opts.prefix);
    row.accessory = { type: "button", action_id: "mirror.create", value: c.name, text: { type: "plain_text", text: `Create #${name}`.slice(0, 75) } };
  }
  return row;
}

/** One picker for all unmirrored channels: which relay channel, into which existing Slack channel. */
function existingPicker(open: HomeChannel[]): Array<Record<string, unknown>> {
  return [
    { type: "context", elements: [{ type: "mrkdwn", text: "Or mirror into a Slack channel that already exists:" }] },
    {
      type: "actions",
      // A fresh block id each time the tab is published, so Slack clears the picks once a mirror starts.
      block_id: `${EXISTING_BLOCK}:${Date.now().toString(36)}`,
      elements: [
        {
          type: "static_select",
          action_id: PICK_ACTION,
          placeholder: { type: "plain_text", text: "Agent Relay channel" },
          options: open.slice(0, 100).map((c) => ({ text: { type: "plain_text", text: c.name.slice(0, 75) }, value: c.name })),
        },
        {
          type: "conversations_select",
          action_id: "mirror.map",
          placeholder: { type: "plain_text", text: "Slack channel" },
          filter: { include: ["public", "private"], exclude_bot_users: true, exclude_external_shared_channels: true },
        },
      ],
    },
  ];
}
