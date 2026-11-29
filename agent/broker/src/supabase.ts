/** Supabase Management API OAuth issuance, restricted to a reviewed project
 * and a fixed read-only scope. This is an issuer adapter, not a Relay entry
 * point: the caller must verify the DM and serialize refresh-token rotation.
 * No PAT, database password, anon key or service_role key is accepted here.
 */

export interface SupabaseReadonlyProfile {
  projectRef: string;
  /** Initial profile deliberately permits metadata only, never secret reads. */
  scopes: ["projects:read"];
  maxLifetimeSeconds: number;
}

export interface SupabaseOAuthSecrets {
  clientId: string;
  clientSecret: string;
  refreshToken: string;
}

export interface SupabaseOAuthStore {
  load(): Promise<SupabaseOAuthSecrets>;
  /** Atomically save a rotated refresh token before any access-token delivery.
   * It stays in broker-only custody and must never be included in a reply.
   */
  rotate(refreshToken: string): Promise<void>;
}

export interface SupabaseReadonlyToken {
  provider: "supabase";
  access: "read-only";
  projectRef: string;
  scopes: ["projects:read"];
  accessToken: string;
  expiration: string;
}

const OAUTH_ENDPOINT = "https://api.supabase.com/v1/oauth/token";
const REF_RE = /^[a-z]{20}$/;
const SAFE_TOKEN = /^[^\s\x00-\x1f\x7f]{20,16384}$/;

export function validateSupabaseReadonlyProfile(value: unknown): asserts value is SupabaseReadonlyProfile {
  const p = value as SupabaseReadonlyProfile;
  if (!p || !REF_RE.test(p.projectRef) || !Array.isArray(p.scopes) || p.scopes.length !== 1 || p.scopes[0] !== "projects:read" || !Number.isInteger(p.maxLifetimeSeconds) || p.maxLifetimeSeconds < 1 || p.maxLifetimeSeconds > 3600) {
    throw new Error("Supabase requires an exact project, projects:read only, and a maximum lifetime of 3600 seconds");
  }
}

/** A configured OAuth app must already be authorized for projects:read only
 * and exactly this project. Refresh does not manufacture a narrower grant.
 * A provider response with broader scope/project access is refused even when
 * the configured profile says read-only.
 */
export function supabaseReadonlyIssuer(input: {
  profile: SupabaseReadonlyProfile;
  store: SupabaseOAuthStore;
  fetchImpl?: typeof fetch;
  now?: () => Date;
}): (maxLifetimeSeconds?: number) => Promise<SupabaseReadonlyToken> {
  validateSupabaseReadonlyProfile(input.profile);
  // Snapshot the reviewed profile: caller mutation cannot widen it mid-flight.
  const projectRef = input.profile.projectRef;
  const profileMaximum = input.profile.maxLifetimeSeconds;
  const fetchImpl = input.fetchImpl ?? fetch;
  const now = input.now ?? (() => new Date());
  return async (requestedMaximum = profileMaximum) => {
    try {
      if (!Number.isInteger(requestedMaximum) || requestedMaximum < 1 || requestedMaximum > profileMaximum) throw new Error();
      const secrets = await input.store.load();
      if (typeof secrets.clientId !== "string" || !secrets.clientId || secrets.clientId.includes(":")) throw new Error();
      if (typeof secrets.clientSecret !== "string" || !secrets.clientSecret || typeof secrets.refreshToken !== "string" || !SAFE_TOKEN.test(secrets.refreshToken)) throw new Error();
      const issuedAfter = now().getTime();
      if (!Number.isFinite(issuedAfter)) throw new Error();
      const response = await fetchImpl(OAUTH_ENDPOINT, {
        method: "POST",
        redirect: "error",
        headers: {
          Authorization: `Basic ${Buffer.from(`${secrets.clientId}:${secrets.clientSecret}`, "utf8").toString("base64")}`,
          "Content-Type": "application/x-www-form-urlencoded",
          Accept: "application/json",
        },
        body: new URLSearchParams({ grant_type: "refresh_token", refresh_token: secrets.refreshToken }),
        signal: AbortSignal.timeout(15_000),
      });
      if (!response.ok) throw new Error();
      const body = await response.json() as Record<string, unknown>;
      // Preserve rotation even if an unsafe scope/lifetime causes refusal.
      // The refresh token stays in broker custody for recovery or revocation.
      if (body.refresh_token !== undefined) {
        if (typeof body.refresh_token !== "string" || !SAFE_TOKEN.test(body.refresh_token)) throw new Error();
        await input.store.rotate(body.refresh_token);
      }
      if (body.token_type !== "Bearer" || typeof body.access_token !== "string" || !SAFE_TOKEN.test(body.access_token)) throw new Error();
      if (body.scope !== "projects:read") throw new Error();
      if (!Array.isArray(body.project_refs) || body.project_refs.length !== 1 || body.project_refs[0] !== projectRef) throw new Error();
      if (typeof body.expires_in !== "number" || !Number.isInteger(body.expires_in) || body.expires_in < 1 || body.expires_in > requestedMaximum) throw new Error();
      const expiration = new Date(issuedAfter + body.expires_in * 1000).toISOString();
      if (Date.parse(expiration) <= now().getTime()) throw new Error();
      return { provider: "supabase", access: "read-only", projectRef, scopes: ["projects:read"], accessToken: body.access_token, expiration };
    } catch {
      // Never echo a provider response, fetch error, credential or secret store
      // exception: any of those can contain access/refresh/client secrets.
      throw new Error("Supabase read-only issuance unavailable: verify OAuth onboarding, exact project, scope, lifetime and secret custody");
    }
  };
}

export const supabaseBrokerAvailability = {
  provider: "supabase",
  access: "read-only",
  issuance: "unavailable",
  reason: "No exact project and verified read-only Management OAuth grant are configured. Broad PATs and project API keys are not fallback credentials.",
} as const;
