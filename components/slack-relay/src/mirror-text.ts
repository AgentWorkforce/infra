// Naming and text translation for the channel mirror (mirror.ts): which Slack
// channel name goes with which relay channel, and how mentions and Slack's
// markup change on the way across, so an @mention means the same participant
// on both sides.

/** Relay handles, as Relaycast's mention parser reads them (engine/mentions.ts). */
const HANDLE = /^[\w-]+$/;
const SLACK_CHANNEL_MAX = 80;

/**
 * The relay channel a Slack channel name stands for by the naming convention:
 * `relay-<name>` or `relay_<name>` (with the configured prefix). Null otherwise.
 */
export function relayChannelForSlackName(slackName: string, prefix = "relay"): string | null {
  const p = prefix.toLowerCase();
  const n = slackName.replace(/^#/, "");
  for (const sep of ["-", "_"]) {
    if (n.startsWith(`${p}${sep}`)) {
      const rest = n.slice(p.length + 1);
      return rest && HANDLE.test(rest) ? rest : null;
    }
  }
  return null;
}

/**
 * The Slack channel name the convention gives a relay channel: `relay-<name>`,
 * lowercased, with anything Slack doesn't allow in a channel name replaced by
 * `-`, at most 80 characters. `exact` says whether the convention maps it back
 * to the same relay channel; when it doesn't, the mirror is stored as an
 * explicit mapping instead.
 */
export function slackNameForRelayChannel(relayName: string, prefix = "relay"): { name: string; exact: boolean } {
  const body = relayName
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/-{2,}/g, "-")
    .replace(/^-+|-+$/g, "");
  const name = `${prefix.toLowerCase()}-${body || "channel"}`.slice(0, SLACK_CHANNEL_MAX).replace(/-+$/, "");
  return { name, exact: relayChannelForSlackName(name, prefix) === relayName };
}

/**
 * A relay handle for a Slack person, from their Slack display name: lowercase,
 * `[a-z0-9_-]`, at most 32 characters. Falls back to `slack-<user id>`.
 */
export function relayHandleFor(displayName: string, slackUser: string): string {
  const h = displayName
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/-{2,}/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 32)
    .replace(/-+$/, "");
  return h || `slack-${slackUser.toLowerCase()}`;
}

/** Handles tried, in order, when a person's preferred handle is taken on the relay. */
export function handleCandidates(preferred: string, slackUser: string): string[] {
  const u = slackUser.toLowerCase();
  return [preferred, `${preferred}-slack`, `${preferred}-${u.slice(-4)}`, `slack-${u}`].filter((h, i, all) => HANDLE.test(h) && all.indexOf(h) === i);
}

export interface SlackToRelayNames {
  /** The relay handle for a Slack user, when the mirror knows them. */
  person(slackUser: string): string | undefined;
  /** The relay handle for a Slack user group (an agent's group), when it is one. */
  group?(subteamId: string): string | undefined;
  /** A Slack user's display name, for people the mirror has no handle for. */
  displayName?(slackUser: string): string | undefined;
}

/**
 * Slack message text to relay text. Mentions become relay handles, so the
 * relay routes them like any other @mention:
 *   <@U123>            -> @sam           (a person the mirror knows)
 *   <!subteam^S1|@db>  -> @db            (an agent's user group)
 *   <#C1|general>      -> #general
 *   <https://x|label>  -> label (https://x)
 *   <!here>            -> @here
 * and Slack's &amp; &lt; &gt; escapes are undone.
 */
export function slackToRelayText(text: string, names: SlackToRelayNames): string {
  const out = text.replace(/<([^<>]+)>/g, (_m, inner: string) => {
    const [target, label] = splitLabel(inner);
    if (target.startsWith("@")) {
      const id = target.slice(1);
      const handle = names.person(id);
      if (handle) return `@${handle}`;
      const display = label ?? names.displayName?.(id);
      return display ? `@${display.replace(/^@/, "")}` : "@someone";
    }
    if (target.startsWith("!subteam^")) {
      const id = target.slice("!subteam^".length);
      const handle = names.group?.(id) ?? label?.replace(/^@/, "");
      return handle ? `@${handle}` : "@group";
    }
    if (target.startsWith("!")) {
      const special = target.slice(1).split("^")[0];
      return special === "here" || special === "channel" || special === "everyone" ? `@${special}` : label ?? "";
    }
    if (target.startsWith("#")) return `#${label ?? target.slice(1)}`;
    // A link: Slack shows the label, the relay keeps both.
    return label && label !== target ? `${label} (${target})` : target;
  });
  return unescapeSlack(out);
}

export interface RelayToSlackNames {
  /** The Slack user a relay handle belongs to (a person who talks through the mirror). */
  person(handle: string): string | undefined;
  /** The Slack user group of an agent handle, when the mirror made one. */
  group?(handle: string): string | undefined;
}

/**
 * Relay message text to Slack text: Slack's three escapes first, then each
 * @handle that is a known person becomes a real Slack mention (it notifies
 * them) and each agent with a user group becomes that group's mention.
 * Unknown handles stay as typed.
 */
export function relayToSlackText(text: string, names: RelayToSlackNames): string {
  const escaped = text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  return escaped.replace(/(^|\s)@([\w-]+)/g, (m, lead: string, handle: string) => {
    const user = names.person(handle);
    if (user) return `${lead}<@${user}>`;
    const group = names.group?.(handle);
    if (group) return `${lead}<!subteam^${group}>`;
    return m;
  });
}

/** Slack allows 40,000 characters in a message; long relay messages are cut with a note. */
export function fitSlack(text: string, max = 39_000): string {
  if (text.length <= max) return text;
  return `${text.slice(0, max)}\n… (cut: ${text.length - max} more characters on the relay)`;
}

function splitLabel(inner: string): [string, string | undefined] {
  const i = inner.indexOf("|");
  return i < 0 ? [inner, undefined] : [inner.slice(0, i), inner.slice(i + 1)];
}

function unescapeSlack(text: string): string {
  return text.replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
}
