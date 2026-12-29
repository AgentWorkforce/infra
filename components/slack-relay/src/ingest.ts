// Continuous Slack ingest into a knowledge base (a gbrain "company brain")
// over MCP. Every human message in a channel the app is in is appended, as it
// arrives, to one page per channel per UTC day: slack/<channel>/<YYYY-MM-DD>.
// append_page is idempotent by request_id (derived from the Slack message), so
// Slack retries and router restarts never duplicate a line.
import { createHash } from "node:crypto";
import { GateDenied } from "./gate.ts";
import { McpToolError } from "./mcp.ts";

export interface IngestMessage {
  channel: string;
  channelName: string;
  /** Private channels can go to their own source (privateSourceId). */
  isPrivate?: boolean;
  ts: string;
  threadTs?: string;
  user: string;
  text: string;
}

export interface ToolCaller {
  callTool(name: string, args: Record<string, unknown>, preserveEnvelope?: boolean): Promise<unknown>;
}

/** Messages that look like they carry credentials are withheld from the brain. */
const SECRET_RE = /(xox[abposr]-[A-Za-z0-9-]{10,}|xapp-\d-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{10,}|sk-[A-Za-z0-9]{32,}|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{30,}|-----BEGIN [A-Z ]*PRIVATE KEY-----)/;

export function requestId(...parts: string[]): string {
  const h = createHash("sha256").update(parts.join("/")).digest("hex");
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-5${h.slice(13, 16)}-8${h.slice(17, 20)}-${h.slice(20, 32)}`;
}

/** slack/<channel name>-<channel id>/<YYYY-MM-DD>: readable, and distinct even when two names normalize alike. */
export function pageSlug(prefix: string, channelName: string, ts: string, channelId: string): string {
  const day = new Date(Number(ts.split(".")[0]) * 1000).toISOString().slice(0, 10);
  const name = channelName.toLowerCase().replace(/[^a-z0-9-]+/g, "-").replace(/^-+|-+$/g, "") || "channel";
  return `${prefix}/${name}-${channelId.toLowerCase()}/${day}`;
}

/** A gbrain tool error's code (its JSON body's "code"), if any. */
export function toolCode(err: unknown): string | undefined {
  if (!(err instanceof McpToolError)) return undefined;
  return /"code"\s*:\s*"([a-z_]+)"/.exec(err.message)?.[1];
}

/** The state in a get_write_request result (structured or as JSON text). */
export function receiptState(r: unknown): string {
  const o = r as { structuredContent?: { state?: string }; content?: Array<{ text?: string }>; state?: string } | undefined;
  if (typeof o?.state === "string") return o.state;
  if (typeof o?.structuredContent?.state === "string") return o.structuredContent.state;
  const text = o?.content?.map((c) => c.text ?? "").join("") ?? "";
  return /"state"\s*:\s*"([a-z_]+)"/.exec(text)?.[1] ?? "";
}

// Only explicit, consistent top-level evidence can retire an encrypted event.
// Historical or nested states in the text are never proof of this request.
function durableReceiptState(value: unknown, requestId: string): string {
  const invalid = () => new Error("unverified brain receipt");
  if (!value || typeof value !== "object" || Array.isArray(value)) throw invalid();
  const envelope = value as Record<string, unknown>;
  const states = new Set<string>();
  function accept(receipt: unknown) {
    if (!receipt || typeof receipt !== "object" || Array.isArray(receipt)) throw invalid();
    const r = receipt as Record<string, unknown>;
    if (r.request_id !== requestId) throw invalid();
    if (typeof r.state !== "string" || !/^[a-z_]+$/.test(r.state)) throw invalid();
    states.add(r.state);
  }
  if ("request_id" in envelope && envelope.request_id !== requestId) throw invalid();
  if ("state" in envelope) accept(envelope);
  if ("structuredContent" in envelope) accept(envelope.structuredContent);
  if ("content" in envelope) {
    if (!Array.isArray(envelope.content)) throw invalid();
    for (const [index, item] of envelope.content.entries()) {
      if (typeof item?.text !== "string") throw invalid();
      // gbrain v0.60.542.0 emits the JSON result first, followed by
      // human-readable notices. Only skip notices matching their metadata.
      const metadata = envelope._meta as { gbrain_notices?: unknown[] } | undefined;
      const notice = metadata?.gbrain_notices?.[index - 1] as { code?: string; kind?: string } | undefined;
      if (index > 0 && notice?.code && notice.kind &&
          item.text.startsWith(`[gbrain notice ${notice.code} kind=${notice.kind}]\n`)) continue;
      accept(JSON.parse(item.text));
    }
  }
  if (states.size !== 1) throw invalid();
  return [...states][0]!;
}

function durableErrorCode(err: unknown): string | undefined {
  return err instanceof McpToolError ? err.envelopeCode : undefined;
}

/** The server has no get_write_request tool at all (JSON-RPC method/tool unknown). */
export function noReceipts(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err);
  return /-32601|unknown tool|tool not found|no such tool|method not found/i.test(msg);
}

/** A write gbrain accepted but hasn't applied yet (write_pending) is accepted: it is idempotent by request_id. */
async function write(brain: ToolCaller, name: string, args: Record<string, unknown>): Promise<void> {
  try {
    await brain.callTool(name, args);
  } catch (err) {
    if (err instanceof McpToolError && (err.envelopeCode ?? toolCode(err)) === "write_pending") return;
    throw err;
  }
}

export function lineFor(m: IngestMessage): string {
  const time = new Date(Number(m.ts.split(".")[0]) * 1000).toISOString().slice(11, 16);
  const thread = m.threadTs && m.threadTs !== m.ts ? ` (in thread ${m.threadTs})` : "";
  const text = m.text.replace(/\r?\n/g, "\n  ");
  return `- ${time} UTC <@${m.user}>${thread}: ${text}`;
}

/** A channel-name rule: channels whose name matches go to `sourceId`. First match wins. */
export interface SourceRule {
  match: string;
  sourceId: string;
}

export class SlackIngest {
  readonly #brain: ToolCaller;
  readonly #brains: Map<string, ToolCaller>;
  readonly #sourceId: string | undefined;
  readonly #privateSourceId: string | undefined;
  readonly #rules: Array<{ re: RegExp; sourceId: string }>;
  readonly #prefix: string;
  readonly #log: (m: string) => void;
  readonly #chains = new Map<string, Promise<unknown>>();
  readonly #durableInbox: boolean;
  readonly #commitTimeoutMs: number;
  readonly #pollMs: number;

  readonly #beforeWrite: ((slug: string, text: string, sourceId: string | undefined) => Promise<void>) | undefined;

  constructor(opts: {
    brain: ToolCaller;
    /**
     * A writer per source. gbrain lets a remote client write only to its own
     * write source, so each source other than the default needs its own
     * client. A source with no entry here uses `brain`.
     */
    brains?: Record<string, ToolCaller>;
    sourceId?: string;
    privateSourceId?: string;
    rules?: SourceRule[];
    prefix?: string;
    log?: (m: string) => void;
    /** Asked before each write (relaygate /v1/check); rejects to skip it. */
    beforeWrite?: (slug: string, text: string, sourceId: string | undefined) => Promise<void>;
    /** How long to wait for a page create to commit before appending to it. */
    commitTimeoutMs?: number;
    /** Require a committed receipt before releasing a durable Slack message. */
    durableInbox?: boolean;
    pollMs?: number;
  }) {
    this.#durableInbox = opts.durableInbox === true;
    this.#commitTimeoutMs = opts.commitTimeoutMs ?? 60_000;
    this.#pollMs = opts.pollMs ?? 1_000;
    this.#beforeWrite = opts.beforeWrite;
    this.#brain = opts.brain;
    this.#brains = new Map(Object.entries(opts.brains ?? {}));
    this.#sourceId = opts.sourceId || undefined;
    this.#privateSourceId = opts.privateSourceId || undefined;
    this.#rules = (opts.rules ?? []).map((r) => ({ re: new RegExp(r.match), sourceId: r.sourceId }));
    this.#prefix = opts.prefix ?? "slack";
    this.#log = opts.log ?? (() => {});
  }

  /** Appends one message; per-page appends are serialized. Resolves to the page slug, or null if withheld. */
  add(m: IngestMessage): Promise<string | null> {
    if (!m.text.trim()) return Promise.resolve(null);
    if (SECRET_RE.test(m.text)) {
      this.#log(`ingest: withheld a message in #${m.channelName} that looks like a credential`);
      return Promise.resolve(null);
    }
    const slug = pageSlug(this.#prefix, m.channelName, m.ts, m.channel);
    const prior = this.#chains.get(slug) ?? Promise.resolve();
    const run = prior.catch(() => undefined).then(() => this.#append(slug, m)).catch(err => {
      // A final pre-write policy denial is an intentional skip. An unavailable
      // gate or any uncertain transport result still requires reconciliation.
      if (this.#durableInbox && err instanceof GateDenied) {
        this.#log("ingest: withheld by policy");
        return null;
      }
      throw err;
    });
    this.#chains.set(slug, run);
    const cleanup = () => {
      if (this.#chains.get(slug) === run) this.#chains.delete(slug);
    };
    run.then(cleanup, cleanup);
    return run;
  }

  /** The source a channel's messages go to: name rules first, then private, then the default. */
  sourceFor(channelName: string, isPrivate: boolean): string | undefined {
    const rule = this.#rules.find((r) => r.re.test(channelName));
    if (rule) return rule.sourceId;
    if (isPrivate && this.#privateSourceId) return this.#privateSourceId;
    return this.#sourceId;
  }

  /** True when this message's create request is on record (gbrain get_write_request). */
  async #created(brain: ToolCaller, m: IngestMessage): Promise<boolean> {
    const id = requestId("create", m.channel, m.ts);
    let receipt: unknown;
    try {
      receipt = await brain.callTool("get_write_request", { request_id: id }, this.#durableInbox);
    } catch (err) {
      if (this.#durableInbox && durableErrorCode(err) !== "not_found") throw err;
      // not_found, a server without receipts (unknown tool) or a failed lookup:
      // treat it as not created and append. The append itself still fails loudly
      // if the server is unreachable; at worst a replayed first line repeats.
      return false;
    }
    if (this.#durableInbox) {
      const state = durableReceiptState(receipt, id);
      if (state === "committed") return true;
      if (!["pending", "queued", "processing", "running", "recovering"].includes(state)) throw new Error("unverified create receipt");
    }
    // Created by this message before (maybe still pending): its page must
    // exist before anything after it is appended.
    await this.#committed(brain, id);
    return true;
  }

  async #append(slug: string, m: IngestMessage): Promise<string> {
    const line = lineFor(m);
    const sourceId = this.sourceFor(m.channelName, m.isPrivate === true);
    if (this.#beforeWrite) await this.#beforeWrite(slug, line, sourceId);
    const source = sourceId ? { source_id: sourceId } : {};
    const brain = (sourceId && this.#brains.get(sourceId)) || this.#brain;
    // The day's first message created the page under its "create" request;
    // a replay (backfill, Slack retry) would append it again under "append".
    if (await this.#created(brain, m)) return slug;
    const appendId = requestId("append", m.channel, m.ts);
    try {
      await write(brain, "append_page", { slug, text: line, request_id: appendId, ...source });
    } catch (err) {
      if (this.#durableInbox && durableErrorCode(err) !== "page_not_found") throw err;
      if (!this.#durableInbox && (!(err instanceof McpToolError) || !/not.?found|no such page|does not exist|unknown page/i.test(err.message))) throw err;
      // First message of the day in this channel: create the page with it.
      const day = slug.split("/").pop();
      const content = `# #${m.channelName}: ${day}\n\nSlack messages in #${m.channelName} (${m.channel}) on ${day}, ingested as they were posted.\n\n${line}\n`;
      // relaygate's rule: what is written is exactly what was checked.
      if (this.#beforeWrite) await this.#beforeWrite(slug, content, sourceId);
      const createId = requestId("create", m.channel, m.ts);
      try {
        await write(brain, "put_page", { slug, content, request_id: createId, ...source });
      } catch (e) {
        // Another writer created it first: append after all.
        if (!(e instanceof McpToolError) || (this.#durableInbox && durableErrorCode(e) !== "already_exists")) throw e;
        await write(brain, "append_page", { slug, text: line, request_id: appendId, ...source });
        if (this.#durableInbox) await this.#committed(brain, appendId);
        return slug;
      }
      // gbrain applies writes asynchronously: the page exists only once the
      // create commits, so the next append to it (serialized behind this one)
      // waits for that.
      await this.#committed(brain, createId);
      return slug;
    }
    if (this.#durableInbox) await this.#committed(brain, appendId);
    return slug;
  }

  /** Waits until a write request is committed (gbrain get_write_request); throws if it ends otherwise or times out. */
  async #committed(brain: ToolCaller, id: string): Promise<void> {
    const deadline = Date.now() + this.#commitTimeoutMs;
    for (;;) {
      let result: unknown;
      let found = false;
      try {
        result = await brain.callTool("get_write_request", { request_id: id }, this.#durableInbox);
        found = true;
      } catch (err) {
        // Only a server that has no receipt tool ends the wait; not_found
        // (the receipt isn't visible yet) and transient failures keep polling.
        if (noReceipts(err)) {
          if (this.#durableInbox) throw new Error("brain receipt lookup unavailable");
          return;
        }
      }
      const state = !found ? "pending" : this.#durableInbox ? durableReceiptState(result, id) : receiptState(result) || "committed";
      if (state === "committed") return;
      if (/conflict|failed|refused|rejected|cancel/.test(state)) throw new Error(`brain write ${id} ended ${state}`);
      if (Date.now() > deadline) throw new Error(`brain write ${id} still ${state} after ${this.#commitTimeoutMs} ms`);
      await new Promise((r) => setTimeout(r, this.#pollMs));
    }
  }
}
