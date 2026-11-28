// How an agent looks in a Slack mirror: its harness's logo as the avatar
// (Claude Code agents get the Claude Code icon), and, when Agent Relay knows
// whose agent it is, that person's name next to the agent's and their Slack
// photo as a badge in the avatar's bottom-right corner.
//
// Two layers:
//   - always: the logo (served by the router, or from logoBaseUrl), the name
//     "agent · owner", and a small "Sam's agent · Claude Code" context line
//     with the owner's Slack photo (Slack renders that from Slack's own CDN,
//     so it needs nothing public from the router);
//   - with a public URL for the router: the badged avatar, a PNG rendered
//     here once per (harness, owner photo) and served at
//     /mirror/avatars/<key>.png. Slack fetches avatars itself, so a router
//     Slack can't reach (Socket Mode, no ingress) gets the plain logo.
//
// The harness comes from the agent's relay metadata, read the way Agent Relay
// Desktop reads it (relay-node roster_metadata.rs provider_of): session_kind,
// then the cli, then the agent name's first word. The owner comes from
// cloud_user_id (relay-control membership -> email -> Slack users.lookupByEmail)
// or, failing that, the name in owner_name / owner.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import jpeg from "jpeg-js";
import { PNG } from "pngjs";
import type { MirrorStore } from "./mirror-store.ts";

/** Harnesses Agent Relay knows, as Desktop names them. */
const KNOWN = ["codex", "claude", "grok", "opencode", "cursor", "cursor-cloud", "muse", "capy", "replicas", "amp"] as const;

/** session_kind values (relay-node SessionKind) that name their harness differently. */
const KIND_SOURCE: Record<string, string> = {
  "claude-terminal": "claude",
  "claude-cloud": "claude",
  "grok-open": "grok",
  "opencode-open": "opencode",
  "muse-open": "muse",
  "cursor-cli": "cursor",
};
const SESSION_KINDS = new Set(["droid", "pi", "omp", "codex", "grok", "opencode", "devin", "copilot", "openclaw", "hermes", "antigravity", "capy", "cursor-cloud", "replicas"]);

/** The harness an agent runs on, or null when its metadata and name don't say. */
export function harnessOf(name: string, metadata: Record<string, unknown> | undefined): string | null {
  const m = metadata ?? {};
  const kind = typeof m.session_kind === "string" ? m.session_kind : "";
  if (Object.hasOwn(KIND_SOURCE, kind)) return KIND_SOURCE[kind]!;
  if (SESSION_KINDS.has(kind)) return kind;
  const cli = typeof m.cli === "string" ? m.cli.trim().toLowerCase() : "";
  if (cli) {
    const exe = (cli.split(/\s+/)[0] ?? "").split("/").pop() ?? "";
    const bare = exe.replace(/-agent$/, "");
    const harness = ["claude-code", "claude_code", "claudecode"].includes(bare) ? "claude" : bare;
    if ((KNOWN as readonly string[]).includes(harness)) return harness;
  }
  const prefix = (name.split("-")[0] ?? "").toLowerCase();
  return (KNOWN as readonly string[]).includes(prefix) ? prefix : null;
}

/**
 * Logo files bundled in assets/harness: each harness's mark (Agent Relay
 * Desktop's agent icons) full-bleed on a square in its brand colour, 512 px
 * (Slack rounds the corners itself and keeps a 48 px copy).
 * Every harness relay-node knows has one; Oh My Pi shares Pi's.
 */
export const HARNESS_LOGOS: Record<string, string> = Object.fromEntries(
  ["claude", "codex", "cursor", "grok", "muse", "opencode", "devin", "copilot", "droid", "openclaw", "hermes", "pi", "antigravity", "capy", "replicas", "amp"].map((h) => [h, `${h}.png`]),
);
HARNESS_LOGOS["cursor-cloud"] = "cursor.png";
HARNESS_LOGOS.omp = "pi.png";
const LOGO_FILES = new Set(Object.values(HARNESS_LOGOS));

export const HARNESS_LABELS: Record<string, string> = {
  claude: "Claude Code",
  codex: "Codex",
  cursor: "Cursor",
  "cursor-cloud": "Cursor Cloud",
  grok: "Grok",
  muse: "Muse",
  opencode: "OpenCode",
  capy: "Capy",
  replicas: "Replicas",
  devin: "Devin",
  copilot: "Copilot",
  droid: "Factory Droid",
  openclaw: "OpenClaw",
  hermes: "Hermes",
  pi: "Pi",
  omp: "Oh My Pi",
  antigravity: "Antigravity",
  amp: "Amp",
};

export interface AgentOwner {
  name: string;
  /** Their Slack user, when found by email. */
  slackUser?: string;
  /** Their Slack profile photo (public, on Slack's CDN). */
  image?: string;
}

export interface AgentLook {
  username: string;
  iconUrl?: string;
  iconEmoji?: string;
  harness?: string;
  harnessLabel?: string;
  owner?: AgentOwner;
}

export interface LooksOptions {
  /** Directory holding the bundled logos (assets/harness). */
  assetsDir: string;
  /** The router's public base URL: logos are served at <url>/mirror/logos/, badges at <url>/mirror/avatars/. */
  publicUrl?: string;
  /** Logos hosted elsewhere instead, as <logoBaseUrl>/<file> (e.g. a CDN, for a router Slack can't reach). */
  logoBaseUrl?: string;
  /** Render the owner's photo into the avatar (needs publicUrl). Default true. */
  badges?: boolean;
  /** An agent's relay record (metadata), or null. */
  agent: (name: string) => Promise<{ metadata?: Record<string, unknown> } | null>;
  /** A relay-control member by cloud user id (name, email), when the router may read memberships. */
  member?: (cloudUserId: string) => Promise<{ name: string | null; email: string | null } | null>;
  slack: { call(method: string, body: Record<string, unknown>): Promise<Record<string, unknown>> };
  store: MirrorStore;
  fetch?: typeof fetch;
  log?: (m: string) => void;
}

/** Hosts a Slack profile photo may be fetched from for a badge. */
const PHOTO_HOSTS = [/\.slack-edge\.com$/, /^secure\.gravatar\.com$/, /\.slack\.com$/];
const MAX_PHOTO_BYTES = 2 * 1024 * 1024;
const TTL = 10 * 60_000;

export class AgentLooks {
  readonly #o: LooksOptions & { badges: boolean; log: (m: string) => void; fetch: typeof fetch };
  readonly #looks = new Map<string, { look: AgentLook; at: number }>();
  readonly #bySlackEmail = new Map<string, { user: { id: string; name: string; image?: string } | null; at: number }>();
  readonly #rendering = new Map<string, Promise<string | null>>();
  readonly #logos = new Map<string, Buffer>();
  #warned = new Set<string>();

  constructor(o: LooksOptions) {
    this.#o = { badges: true, log: () => {}, fetch: globalThis.fetch, ...o };
    if (this.#o.publicUrl) this.#o.publicUrl = this.#o.publicUrl.replace(/\/+$/, "");
    if (this.#o.logoBaseUrl) this.#o.logoBaseUrl = this.#o.logoBaseUrl.replace(/\/+$/, "");
  }

  /** How a relay participant posts in Slack. Never throws: anything unknown falls back to an emoji. */
  async look(name: string, type?: string): Promise<AgentLook> {
    if (type === "human") return { username: name.slice(0, 80), iconEmoji: ":bust_in_silhouette:" };
    const hit = this.#looks.get(name);
    if (hit && Date.now() - hit.at < TTL) return hit.look;
    const look = await this.#build(name).catch((err) => {
      this.#o.log(`mirror look @${name}: ${(err as Error).message}`);
      return { username: name.slice(0, 80), iconEmoji: ":robot_face:" } satisfies AgentLook;
    });
    this.#looks.set(name, { look, at: Date.now() });
    return look;
  }

  /** A bundled logo, by file name (only the bundled ones). */
  logo(file: string): Buffer | null {
    if (!LOGO_FILES.has(file)) return null;
    let b = this.#logos.get(file);
    if (!b) {
      b = readFileSync(join(this.#o.assetsDir, file));
      this.#logos.set(file, b);
    }
    return b;
  }

  /**
   * A short hash of a bundled logo. Slack keeps its own copy of an avatar per
   * URL, so a changed logo needs a changed URL (and badge key) to show up.
   */
  #version(file: string): string {
    const b = this.logo(file);
    return b ? createHash("sha256").update(b).digest("hex").slice(0, 10) : "0";
  }

  /** A rendered badge, by key (only ones this router rendered). */
  avatar(key: string): Buffer | null {
    return /^[0-9a-f]{32}$/.test(key) ? this.#o.store.avatar(key) : null;
  }

  async #build(name: string): Promise<AgentLook> {
    const rec = await this.#o.agent(name).catch(() => null);
    const meta = rec?.metadata ?? {};
    const harness = harnessOf(name, meta) ?? undefined;
    const file = harness ? HARNESS_LOGOS[harness] : undefined;
    const logoUrl = file
      ? this.#o.logoBaseUrl
        ? `${this.#o.logoBaseUrl}/${file}?v=${this.#version(file)}`
        : this.#o.publicUrl
          ? `${this.#o.publicUrl}/mirror/logos/${file}?v=${this.#version(file)}`
          : undefined
      : undefined;
    const owner = (await this.#owner(meta)) ?? undefined;
    let iconUrl = logoUrl;
    if (file && owner?.image && this.#o.badges && this.#o.publicUrl) {
      const key = await this.#badge(file, owner.image);
      if (key) iconUrl = `${this.#o.publicUrl}/mirror/avatars/${key}.png`;
    }
    return {
      username: (owner ? `${name} · ${owner.name}` : name).slice(0, 80),
      ...(iconUrl ? { iconUrl } : { iconEmoji: ":robot_face:" }),
      ...(harness ? { harness, harnessLabel: HARNESS_LABELS[harness] ?? harness } : {}),
      ...(owner ? { owner } : {}),
    };
  }

  async #owner(meta: Record<string, unknown>): Promise<AgentOwner | null> {
    const named = str(meta.owner_name) || str(meta.owner);
    const cloudId = str(meta.cloud_user_id);
    if (cloudId && this.#o.member) {
      const m = await this.#o.member(cloudId).catch((err) => {
        this.#once("member", `mirror owner lookup unavailable: ${(err as Error).message}`);
        return null;
      });
      const slack = m?.email ? await this.#slackByEmail(m.email) : null;
      const name = slack?.name || m?.name || named;
      if (name) return { name, ...(slack ? { slackUser: slack.id, ...(slack.image ? { image: slack.image } : {}) } : {}) };
    }
    return named ? { name: named } : null;
  }

  async #slackByEmail(email: string): Promise<{ id: string; name: string; image?: string } | null> {
    const key = email.toLowerCase();
    const hit = this.#bySlackEmail.get(key);
    if (hit && Date.now() - hit.at < 6 * TTL) return hit.user;
    let user: { id: string; name: string; image?: string } | null = null;
    try {
      const r = await this.#o.slack.call("users.lookupByEmail", { email });
      const u = (r.user ?? {}) as Record<string, unknown>;
      const p = (u.profile ?? {}) as Record<string, unknown>;
      if (typeof u.id === "string" && u.deleted !== true) {
        const image = str(p.image_192) || str(p.image_72);
        user = { id: u.id, name: str(p.display_name) || str(p.real_name) || str(u.name), ...(image ? { image } : {}) };
      }
    } catch (err) {
      const code = String((err as { code?: string }).code ?? (err as Error).message);
      // users_not_found is an answer; missing_scope means the app needs users:read.email.
      if (code !== "users_not_found") this.#once(`lookup:${code}`, `mirror owner photos: users.lookupByEmail failed (${code})`);
    }
    this.#bySlackEmail.set(key, { user, at: Date.now() });
    return user;
  }

  /** Renders (once) the logo with the owner's photo badged on; returns its key, or null to use the plain logo. */
  #badge(file: string, photoUrl: string): Promise<string | null> {
    const key = createHash("sha256").update(`${file}\n${this.#version(file)}\n${photoUrl}`).digest("hex").slice(0, 32);
    if (this.#o.store.avatar(key)) return Promise.resolve(key);
    let p = this.#rendering.get(key);
    if (!p) {
      p = (async () => {
        try {
          const face = decodeImage(await this.#photo(photoUrl));
          const png = renderBadge(decodeImage(this.logo(file)!), face);
          this.#o.store.saveAvatar(key, png);
          return key;
        } catch (err) {
          this.#o.log(`mirror badge ${file}: ${(err as Error).message}`);
          return null;
        } finally {
          this.#rendering.delete(key);
        }
      })();
      this.#rendering.set(key, p);
    }
    return p;
  }

  async #photo(url: string): Promise<Buffer> {
    const u = new URL(url);
    if (u.protocol !== "https:" || !PHOTO_HOSTS.some((h) => h.test(u.hostname))) throw new Error(`photo host ${u.hostname} not allowed`);
    const res = await this.#o.fetch(u, { redirect: "error", signal: AbortSignal.timeout(10_000) });
    if (!res.ok) {
      await res.body?.cancel().catch(() => undefined);
      throw new Error(`photo ${res.status}`);
    }
    if (Number(res.headers.get("content-length") ?? 0) > MAX_PHOTO_BYTES) throw new Error("photo too large");
    const buf = Buffer.from(await res.arrayBuffer());
    if (buf.length > MAX_PHOTO_BYTES) throw new Error("photo too large");
    return buf;
  }

  #once(key: string, m: string): void {
    if (this.#warned.has(key)) return;
    this.#warned.add(key);
    this.#o.log(m);
  }
}

// --- Rendering ------------------------------------------------------------

export interface Rgba {
  width: number;
  height: number;
  /** RGBA, 4 bytes per pixel, not premultiplied. */
  data: Uint8Array;
}

/** A PNG or JPEG, decoded to RGBA. */
export function decodeImage(buf: Buffer): Rgba {
  if (buf.length > 8 && buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47) {
    const png = PNG.sync.read(buf);
    if (png.width * png.height > 4_000_000) throw new Error("image too large");
    return { width: png.width, height: png.height, data: png.data };
  }
  if (buf.length > 3 && buf[0] === 0xff && buf[1] === 0xd8) {
    const img = jpeg.decode(buf, { useTArray: true, formatAsRGBA: true, maxResolutionInMP: 4, maxMemoryUsageInMB: 64 });
    return { width: img.width, height: img.height, data: img.data };
  }
  throw new Error("not a PNG or JPEG");
}

/** Bilinear sample at (x, y) in pixel-center coordinates, clamped to the edges; alpha-weighted. */
function sample(img: Rgba, x: number, y: number): [number, number, number, number] {
  const cx = Math.min(Math.max(x, 0), img.width - 1);
  const cy = Math.min(Math.max(y, 0), img.height - 1);
  const x0 = Math.floor(cx);
  const y0 = Math.floor(cy);
  const x1 = Math.min(x0 + 1, img.width - 1);
  const y1 = Math.min(y0 + 1, img.height - 1);
  const fx = cx - x0;
  const fy = cy - y0;
  let r = 0, g = 0, b = 0, a = 0;
  for (const [px, py, w] of [[x0, y0, (1 - fx) * (1 - fy)], [x1, y0, fx * (1 - fy)], [x0, y1, (1 - fx) * fy], [x1, y1, fx * fy]] as const) {
    const i = (py * img.width + px) * 4;
    const pa = (img.data[i + 3]! / 255) * w;
    r += img.data[i]! * pa;
    g += img.data[i + 1]! * pa;
    b += img.data[i + 2]! * pa;
    a += pa;
  }
  return a > 0 ? [r / a, g / a, b / a, a] : [0, 0, 0, 0];
}

/** Straight-alpha "over": src (alpha sa) onto out at i. */
function over(out: Uint8Array, i: number, r: number, g: number, b: number, sa: number): void {
  const da = out[i + 3]! / 255;
  const oa = sa + da * (1 - sa);
  if (oa <= 0) return;
  out[i] = Math.round((r * sa + out[i]! * da * (1 - sa)) / oa);
  out[i + 1] = Math.round((g * sa + out[i + 1]! * da * (1 - sa)) / oa);
  out[i + 2] = Math.round((b * sa + out[i + 2]! * da * (1 - sa)) / oa);
  out[i + 3] = Math.round(oa * 255);
}

/**
 * The harness logo filling a size×size square, with the owner's photo as a
 * round badge (white ring) in the bottom-right corner. Returns a PNG.
 */
export function renderBadge(logo: Rgba, face: Rgba, size = 96): Buffer {
  const out = new Uint8Array(size * size * 4);
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const [r, g, b, a] = sample(logo, ((x + 0.5) * logo.width) / size - 0.5, ((y + 0.5) * logo.height) / size - 0.5);
      over(out, (y * size + x) * 4, r, g, b, a);
    }
  }
  const d = Math.round(size * 0.46);
  const ro = d / 2;
  const ri = ro - Math.max(2, Math.round(size * 0.035));
  const c = size - ro - 0.5;
  // The photo's centered square, scaled to the inner circle.
  const m = Math.min(face.width, face.height);
  const ox = (face.width - m) / 2;
  const oy = (face.height - m) / 2;
  for (let y = Math.floor(c - ro - 1); y < size; y++) {
    for (let x = Math.floor(c - ro - 1); x < size; x++) {
      if (x < 0 || y < 0) continue;
      const dist = Math.hypot(x + 0.5 - (c + 0.5), y + 0.5 - (c + 0.5));
      const outer = Math.min(Math.max(ro - dist + 0.5, 0), 1);
      if (outer <= 0) continue;
      const inner = Math.min(Math.max(ri - dist + 0.5, 0), 1);
      let [r, g, b] = [255, 255, 255];
      if (inner > 0) {
        const u = (x + 0.5 - (c + 0.5 - ri)) / (2 * ri);
        const v = (y + 0.5 - (c + 0.5 - ri)) / (2 * ri);
        const [fr, fg, fb, fa] = sample(face, ox + u * m - 0.5, oy + v * m - 0.5);
        // Photo over the white disc, then the disc's edge blends into the ring.
        const k = fa * inner;
        r = fr * k + 255 * (1 - k);
        g = fg * k + 255 * (1 - k);
        b = fb * k + 255 * (1 - k);
      }
      over(out, (y * size + x) * 4, r, g, b, outer);
    }
  }
  const png = new PNG({ width: size, height: size });
  png.data = Buffer.from(out);
  return PNG.sync.write(png);
}

function str(v: unknown): string {
  return typeof v === "string" ? v.trim() : "";
}
