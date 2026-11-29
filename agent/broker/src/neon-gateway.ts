/** Read-only Neon metadata gateway. Its bearer tokens are broker capabilities,
 * never Neon API keys. Upstream credentials never leave this process.
 */
import { createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { lstatSync, readFileSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";

export const NEON_AUDIENCE = "neon-readonly-gateway/v1";
const ID = /^[a-zA-Z0-9][a-zA-Z0-9-]{2,79}$/;
const PROFILE = /^[a-z][a-z0-9-]{2,63}$/;
const MAX_UPSTREAM_BYTES = 1 << 20;

export interface NeonGatewayPolicy {
  version: 1;
  workspaceId: string;
  profiles: Record<string, { projects: string[]; requesterIds: string[]; maxMinutes: number }>;
}
export interface NeonCapability {
  v: 1; aud: typeof NEON_AUDIENCE; jti: string;
  project: string; profile: string; requesterId: string; workspaceId: string;
  iat: number; exp: number;
}
export type NeonReadKind = "project" | "branches" | "endpoints" | "operations" | "databases";
export interface NeonReadRoute { project: string; kind: NeonReadKind; path: string; branch?: string }
export interface NeonGatewayAudit { kind: "read" | "refused"; requestId: string; requesterId: string; project: string; resource: NeonReadKind | "unknown" }

export function validateNeonGatewayPolicy(value: unknown): asserts value is NeonGatewayPolicy {
  const p = value as NeonGatewayPolicy;
  if (!p || p.version !== 1 || typeof p.workspaceId !== "string" || !p.workspaceId || typeof p.profiles !== "object" || !p.profiles || Array.isArray(p.profiles)) throw new Error("invalid Neon gateway policy");
  for (const [name, profile] of Object.entries(p.profiles)) {
    if (!PROFILE.test(name) || !profile || !Number.isInteger(profile.maxMinutes) || profile.maxMinutes < 15 || profile.maxMinutes > 60 || !Array.isArray(profile.projects) || !profile.projects.length || profile.projects.length > 100 || profile.projects.some((project) => typeof project !== "string" || !ID.test(project)) || new Set(profile.projects).size !== profile.projects.length) throw new Error("invalid Neon gateway profile");
    // A profile name is only a selector. Entitlement must name the immutable
    // agent ids verified by Relay; an empty list deliberately grants nobody.
    if (!Array.isArray(profile.requesterIds) || profile.requesterIds.length > 1000 || profile.requesterIds.some((id) => typeof id !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(id)) || new Set(profile.requesterIds).size !== profile.requesterIds.length) throw new Error("invalid Neon profile requester ids");
  }
}

/** Fixed /etc and /run parents are root-managed at activation. No symlinks,
 * group-writable files or world-readable secret files are accepted.
 */
export function readNeonProtectedFile(path: string): string {
  const stat = lstatSync(path);
  if (!stat.isFile() || stat.uid !== 0 || (stat.mode & 0o027) !== 0 || stat.size > 64 * 1024) throw new Error("Neon runtime file must be root-owned and protected");
  return readFileSync(path, "utf8").trim();
}

export function readNeonSigningKey(path: string): Buffer {
  const value = readNeonProtectedFile(path);
  const key = Buffer.from(value, "base64");
  if (key.length !== 32 || key.toString("base64") !== value) throw new Error("invalid Neon signing key");
  return key;
}

export function signNeonCapability(claims: NeonCapability, key: Buffer): string {
  if (key.length !== 32) throw new Error("invalid Neon signing key");
  const body = Buffer.from(JSON.stringify(claims)).toString("base64url");
  const signature = createHmac("sha256", key).update(`neon-cap-v1.${body}`).digest("base64url");
  return `neon-cap-v1.${body}.${signature}`;
}

/** Caller supplies identity only after Relay verifiedMessage, never from a
 * request body. request-neon.ts is the supported issuance entry point.
 */
export function mintNeonCapability(policy: NeonGatewayPolicy, key: Buffer, input: { project: string; profile: string; requesterId: string; workspaceId: string; durationMinutes: number }, now = new Date()): { token: string; claims: NeonCapability } {
  validateNeonGatewayPolicy(policy);
  if (input.workspaceId !== policy.workspaceId || typeof input.requesterId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(input.requesterId) || !Object.hasOwn(policy.profiles, input.profile)) throw new Error("Neon capability denied");
  const profile = policy.profiles[input.profile]!;
  if (!profile.requesterIds.includes(input.requesterId) || !profile.projects.includes(input.project) || !Number.isInteger(input.durationMinutes) || input.durationMinutes < 15 || input.durationMinutes > profile.maxMinutes) throw new Error("Neon capability denied");
  const iat = Math.floor(now.getTime() / 1000);
  if (!Number.isFinite(iat)) throw new Error("invalid clock");
  const claims: NeonCapability = { v: 1, aud: NEON_AUDIENCE, jti: randomBytes(16).toString("hex"), project: input.project, profile: input.profile, requesterId: input.requesterId, workspaceId: input.workspaceId, iat, exp: iat + input.durationMinutes * 60 };
  return { token: signNeonCapability(claims, key), claims };
}

export function verifyNeonCapability(token: string, key: Buffer, policy: NeonGatewayPolicy, now = new Date()): NeonCapability {
  if (key.length !== 32 || typeof token !== "string" || token.length > 4096) throw new Error("Neon capability denied");
  const match = /^neon-cap-v1\.([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]{43})$/.exec(token);
  if (!match) throw new Error("Neon capability denied");
  const expected = createHmac("sha256", key).update(`neon-cap-v1.${match[1]}`).digest();
  const signature = Buffer.from(match[2]!, "base64url");
  if (signature.toString("base64url") !== match[2] || signature.length !== expected.length || !timingSafeEqual(signature, expected)) throw new Error("Neon capability denied");
  const bytes = Buffer.from(match[1]!, "base64url");
  if (bytes.toString("base64url") !== match[1]) throw new Error("Neon capability denied");
  const claims = JSON.parse(bytes.toString("utf8")) as NeonCapability;
  validateNeonGatewayPolicy(policy);
  const clock = Math.floor(now.getTime() / 1000);
  if (!claims || Object.keys(claims).sort().join(",") !== "aud,exp,iat,jti,profile,project,requesterId,v,workspaceId" || claims.v !== 1 || claims.aud !== NEON_AUDIENCE || claims.workspaceId !== policy.workspaceId || !/^[a-f0-9]{32}$/.test(claims.jti) || typeof claims.requesterId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(claims.requesterId) || !Number.isInteger(claims.iat) || !Number.isInteger(claims.exp) || !Number.isFinite(clock) || claims.iat > clock + 30 || claims.exp <= clock || claims.exp - claims.iat < 900 || claims.exp - claims.iat > 3600 || typeof claims.profile !== "string" || !Object.hasOwn(policy.profiles, claims.profile)) throw new Error("Neon capability denied");
  const profile = policy.profiles[claims.profile]!;
  if (!profile.requesterIds.includes(claims.requesterId) || !profile.projects.includes(claims.project) || claims.exp - claims.iat > profile.maxMinutes * 60) throw new Error("Neon capability denied");
  return claims;
}

/** Validate the raw HTTP request target before URL parsing could normalize
 * dot-segments, encoded slashes, alternate hosts or backslashes for us.
 * No query parameters, bodies or override headers are supported.
 */
export function neonReadRoute(method: string | undefined, rawTarget: string | undefined, headers: Record<string, string | string[] | undefined>): NeonReadRoute {
  if (method !== "GET" || !rawTarget || rawTarget.length > 512 || !/^\/[A-Za-z0-9/-]+$/.test(rawTarget) || rawTarget.includes("//") || headers["transfer-encoding"] !== undefined || (headers["content-length"] !== undefined && headers["content-length"] !== "0")) throw new Error("Neon read route denied");
  for (const name of ["x-http-method-override", "x-method-override", "x-http-method", "x-original-url", "x-rewrite-url", "forwarded", "x-forwarded-host"]) if (headers[name] !== undefined) throw new Error("Neon read route denied");
  const match = /^\/api\/v2\/projects\/([A-Za-z0-9][A-Za-z0-9-]{2,79})(?:\/(branches|endpoints|operations))?$/.exec(rawTarget);
  if (match) return { project: match[1]!, kind: (match[2] ?? "project") as NeonReadKind, path: rawTarget };
  const databases = /^\/api\/v2\/projects\/([A-Za-z0-9][A-Za-z0-9-]{2,79})\/branches\/(br-[A-Za-z0-9-]{1,76})\/databases$/.exec(rawTarget);
  if (databases) return { project: databases[1]!, branch: databases[2]!, kind: "databases", path: rawTarget };
  throw new Error("Neon read route denied");
}

const FIELDS: Record<NeonReadKind, readonly string[]> = {
  project: ["id", "name", "region_id", "pg_version", "created_at", "updated_at"],
  branches: ["id", "project_id", "name", "current_state", "pending_state", "primary", "default", "protected", "parent_id", "created_at", "updated_at"],
  endpoints: ["id", "project_id", "branch_id", "type", "current_state", "pending_state", "autoscaling_limit_min_cu", "autoscaling_limit_max_cu", "created_at", "updated_at"],
  operations: ["id", "project_id", "branch_id", "endpoint_id", "action", "status", "created_at", "updated_at"],
  databases: ["id", "branch_id", "name"],
};

export function curateNeonMetadata(value: unknown, route: NeonReadRoute, forbidden: string[]): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("invalid Neon response");
  const body = value as Record<string, unknown>;
  const one = (value: unknown): Record<string, unknown> | undefined => {
    if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
    const item = value as Record<string, unknown>;
    if (route.kind === "project" ? item.id !== route.project : route.kind === "databases" ? item.branch_id !== route.branch : item.project_id !== route.project) return undefined;
    const out: Record<string, unknown> = {};
    for (const field of FIELDS[route.kind]) {
      const v = item[field];
      if (typeof v === "string" && v.length <= 1024 && !forbidden.some((secret) => secret.length > 0 && v.includes(secret))) out[field] = v;
      else if (typeof v === "boolean" || (typeof v === "number" && Number.isFinite(v))) out[field] = v;
    }
    return out;
  };
  if (route.kind === "project") {
    const project = one(body.project);
    if (!project) throw new Error("invalid Neon project response");
    return { project };
  }
  if (!Array.isArray(body[route.kind])) throw new Error("invalid Neon list response");
  const items = body[route.kind] as unknown[];
  const pagination = body.pagination && typeof body.pagination === "object" && !Array.isArray(body.pagination) ? body.pagination as Record<string, unknown> : {};
  // Neon branches return pagination.next; operations return pagination.cursor.
  // Signal incomplete data without returning an opaque cursor or allowing
  // callers to bypass the gateway's no-query boundary to follow it.
  const hasContinuation = [pagination.next, pagination.cursor].some((cursor) => typeof cursor === "string" && cursor.length > 0);
  return {
    [route.kind]: items.slice(0, 100).flatMap((item) => { const safe = one(item); return safe ? [safe] : []; }),
    ...(items.length > 100 || hasContinuation ? { truncated: true } : {}),
  };
}

async function boundedJson(response: Response): Promise<unknown> {
  if (!response.ok || response.status !== 200 || response.redirected || !response.body || !/^application\/json(?:;|$)/i.test(response.headers.get("content-type") ?? "")) throw new Error("Neon upstream refused");
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  try {
    while (true) {
      const part = await reader.read();
      if (part.done) break;
      length += part.value.length;
      if (length > MAX_UPSTREAM_BYTES) throw new Error("Neon response too large");
      chunks.push(part.value);
    }
    return JSON.parse(Buffer.concat(chunks).toString("utf8")) as unknown;
  } finally { await reader.cancel().catch(() => {}); }
}

export function neonGatewayHandler(deps: { policy: NeonGatewayPolicy; signingKey: Buffer; parentApiKey: string; audit: (event: NeonGatewayAudit) => void; fetchImpl?: typeof fetch; now?: () => Date }): (req: IncomingMessage, res: ServerResponse) => void {
  validateNeonGatewayPolicy(deps.policy);
  if (!/^[A-Za-z0-9._~-]{20,4096}$/.test(deps.parentApiKey) || deps.signingKey.length !== 32) throw new Error("invalid Neon gateway credentials");
  const send = (res: ServerResponse, status: number, body: unknown) => { res.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" }); res.end(JSON.stringify(body)); };
  return (req, res) => { void (async () => {
    let claims: NeonCapability | undefined;
    let route: NeonReadRoute | undefined;
    try {
      const auth = req.headers.authorization;
      if (typeof auth !== "string" || req.rawHeaders.filter((_, index) => index % 2 === 0 && req.rawHeaders[index]!.toLowerCase() === "authorization").length !== 1 || !auth.startsWith("Bearer ")) throw new Error();
      claims = verifyNeonCapability(auth.slice(7), deps.signingKey, deps.policy, (deps.now ?? (() => new Date()))());
      route = neonReadRoute(req.method, req.url, req.headers);
      if (route.project !== claims.project) throw new Error();
    } catch {
      req.resume();
      try {
        // Never record the supplied bearer, raw path, headers or body. Only
        // claims authenticated before the refusal can identify a requester.
        deps.audit({ kind: "refused", requestId: claims?.jti ?? "unverified", requesterId: claims?.requesterId ?? "unverified", project: claims?.project ?? "unverified", resource: route?.kind ?? "unknown" });
      } catch { send(res, 503, { error: "Neon gateway unavailable" }); return; }
      send(res, 403, { error: "Neon read access denied" }); return;
    }
    try {
      const response = await (deps.fetchImpl ?? fetch)(`https://console.neon.tech${route.path}`, { method: "GET", headers: { Authorization: `Bearer ${deps.parentApiKey}`, Accept: "application/json", "User-Agent": "layered-neon-readonly-gateway/1" }, redirect: "error", signal: AbortSignal.timeout(10_000) });
      const data = curateNeonMetadata(await boundedJson(response), route, [deps.parentApiKey, req.headers.authorization!.slice(7)]);
      deps.audit({ kind: "read", requestId: claims.jti, requesterId: claims.requesterId, project: claims.project, resource: route.kind });
      send(res, 200, data);
    } catch {
      try { deps.audit({ kind: "refused", requestId: claims.jti, requesterId: claims.requesterId, project: claims.project, resource: route.kind }); } catch { /* Never disclose cloud, audit or credential errors. */ }
      send(res, 502, { error: "Neon metadata unavailable" });
    }
  })().catch(() => { if (!res.headersSent) send(res, 503, { error: "Neon gateway unavailable" }); else res.destroy(); }); };
}
