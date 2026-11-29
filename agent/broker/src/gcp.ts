/** GCP access is a fixed service-account profile, never the operator identity.
 * Only verified Relay DMs can issue; replies contain an encrypted envelope.
 * Policy lives outside the checkout in a root-owned, non-writable file.
 */
import { execFile } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, lstatSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { appendAudit } from "./audit.ts";
import { isPublicKey, seal, type Envelope } from "./envelope.ts";
import { withLock } from "./lock.ts";
import { requestFromText, verifiedMessage, type RelayApi } from "./relay.ts";

export interface GcpPolicy {
  version: 1;
  workspaceId: string;
  profiles: Record<string, { project: string; serviceAccount: string; maxMinutes: number }>;
}
export interface GcpReply {
  requestId: string;
  outcome: "issued" | "denied" | "error";
  reasons: string[];
  project?: string;
  serviceAccount?: string;
  expiration?: string;
  delivery?: { kind: "encrypted"; ref: "inline"; envelope: Envelope };
}
export interface GcpToken { accessToken: string; expiration: string }
export type GcpIssuer = (serviceAccount: string, seconds: number) => Promise<GcpToken>;
export function verifyGcpTokenIdentity(identity: { email?: unknown; expires_in?: unknown; exp?: unknown }, serviceAccount: string, expiration: string, maxMinutes: number, at = Date.now()): void {
  const remaining = Date.parse(expiration) - at;
  const actualSeconds = Number(identity.expires_in);
  if (!Number.isInteger(maxMinutes) || maxMinutes < 15 || maxMinutes > 60 || !Number.isFinite(remaining) || remaining <= 0 || remaining > maxMinutes * 60_000 || identity.email !== serviceAccount || !Number.isFinite(actualSeconds) || actualSeconds <= 0 || actualSeconds > maxMinutes * 60 || actualSeconds * 1000 > remaining + 30_000) throw new Error("GCP token identity or actual expiry did not match the request");
  if (identity.exp !== undefined && (!Number.isFinite(Number(identity.exp)) || Number(identity.exp) * 1000 > Date.parse(expiration) + 30_000)) throw new Error("GCP token actual expiry exceeds declared expiry");
}
const PROJECT = /^[a-z][a-z0-9-]{4,28}[a-z0-9]$/;
const PROFILE = /^[a-z][a-z0-9-]{2,63}$/;

export function validateGcpPolicy(value: unknown): asserts value is GcpPolicy {
  const p = value as GcpPolicy;
  if (!p || p.version !== 1 || typeof p.workspaceId !== "string" || !p.workspaceId || !p.profiles || typeof p.profiles !== "object" || Array.isArray(p.profiles)) throw new Error("invalid GCP policy");
  for (const [name, profile] of Object.entries(p.profiles)) {
    if (!PROFILE.test(name) || !profile || !PROJECT.test(profile.project) || !Number.isInteger(profile.maxMinutes) || profile.maxMinutes < 15 || profile.maxMinutes > 60) throw new Error("invalid GCP profile");
    // Dedicated broker targets only: a policy cannot accidentally vend the
    // existing infra-ops Owner identity, including through another project.
    const suffix = `@${profile.project}.iam.gserviceaccount.com`;
    if (typeof profile.serviceAccount !== "string" || !/^agent-cred-[a-z0-9-]+@/.test(profile.serviceAccount) || !profile.serviceAccount.endsWith(suffix) || profile.serviceAccount.length > 130) throw new Error("GCP profile must name a dedicated agent-cred-* service account in its project");
  }
}

export function readGcpPolicy(path: string): GcpPolicy {
  const stat = lstatSync(path);
  if (!stat.isFile() || stat.uid !== 0 || (stat.mode & 0o022) !== 0) throw new Error("GCP policy must be a root-owned regular file, not writable by group or others");
  const value: unknown = JSON.parse(readFileSync(path, "utf8"));
  validateGcpPolicy(value);
  return value;
}

/** gcloud captures the token on a pipe. Neither stderr nor a child error is
 * exposed: either can contain credential material in an authentication error.
 * The fixed workload-identity config avoids relying on an interactive login.
 */
export function gcloudIssuer(credentialFile: string, runtimeDir = "/run/gcp-cred-broker"): GcpIssuer {
  return async (serviceAccount, seconds) => {
    // Even an override caches source WIF tokens: isolate this cache in tmpfs.
    const configDir = mkdtempSync(join(runtimeDir, "gcloud-"));
    const started = Date.now();
    try { return await new Promise<GcpToken>((resolve, reject) => execFile("gcloud", ["auth", "print-access-token", `--impersonate-service-account=${serviceAccount}`, `--lifetime=${seconds}s`, "--quiet", "--verbosity=error"], {
      timeout: 30_000, maxBuffer: 64 * 1024, killSignal: "SIGKILL",
      env: { PATH: process.env.PATH, HOME: process.env.HOME, CLOUDSDK_CONFIG: configDir, CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE: credentialFile, CLOUDSDK_CORE_DISABLE_PROMPTS: "1", CLOUDSDK_CORE_LOG_HTTP: "false", CLOUDSDK_CORE_DISABLE_FILE_LOGGING: "1" },
    }, (error, stdout) => {
      const token = stdout.trim();
      if (error || !/^[A-Za-z0-9._~-]{20,16384}$/.test(token)) return reject(new Error("GCP token issuance failed; check host authentication and target IAM permissions"));
      // Conservative bound: the token was minted after the process began.
      resolve({ accessToken: token, expiration: new Date(started + seconds * 1000).toISOString() });
    })); } finally { rmSync(configDir, { recursive: true, force: true }); }
  };
}

export async function requestGcp(input: {
  api: RelayApi; messageId: string; brokerName: string; stateDir: string;
  policy: GcpPolicy; issue: GcpIssuer; now?: () => Date;
}): Promise<GcpReply> {
  const now = input.now ?? (() => new Date());
  const requestId = `gcb-${randomBytes(6).toString("hex")}`;
  // The AWS CLI already creates and protects stateDir before calling us.
  return withLock(input.stateDir, async () => {
    const auditPath = join(input.stateDir, "audit.jsonl");
    const audit = (kind: "requested" | "denied" | "issued" | "error", reasons: string[], metadata: Record<string, string> = {}, forbidden: string[] = []) => appendAudit(auditPath, { kind, requestId, relayMessageId: input.messageId, reasons, ...metadata }, now(), forbidden);
    let token: string | undefined;
    try {
      validateGcpPolicy(input.policy);
      const verified = await verifiedMessage(input.api, input.messageId, now(), input.brokerName);
      if (verified.principal.kind !== "agent" || verified.principal.workspaceId !== input.policy.workspaceId) throw new Error("GCP issuance requires a verified agent in the configured workspace");
      // Shared with AWS: the same message cannot issue through two providers.
      const usedPath = join(input.stateDir, "used-messages.json");
      const used = existsSync(usedPath) ? JSON.parse(readFileSync(usedPath, "utf8")) as Record<string, string> : {};
      if (used[input.messageId]) throw new Error("Relay message was already acted on; send a new request");
      const cutoff = now().getTime() - 86_400_000;
      const kept = Object.fromEntries(Object.entries(used).filter(([, at]) => Date.parse(at) > cutoff));
      writeFileSync(`${usedPath}.tmp`, JSON.stringify({ ...kept, [input.messageId]: now().toISOString() }), { mode: 0o600 });
      renameSync(`${usedPath}.tmp`, usedPath);
      const req = requestFromText(verified.text) as Record<string, unknown>;
      if (Object.keys(req).some((key) => !["provider", "profile", "purpose", "runTag", "durationMinutes", "delivery"].includes(key))) throw new Error("unknown GCP request field; access is determined by the named profile only");
      if (req.provider !== "gcp" || typeof req.profile !== "string" || !Object.hasOwn(input.policy.profiles, req.profile)) throw new Error("unknown GCP profile");
      const profile = input.policy.profiles[req.profile]!;
      if (typeof req.purpose !== "string" || req.purpose.length < 8 || req.purpose.length > 500 || typeof req.runTag !== "string" || !/^(?=.{3,40}$)[a-z0-9]+(-[a-z0-9]+)*$/.test(req.runTag)) throw new Error("GCP request needs a purpose (8–500 characters) and a runTag (3–40 lowercase letters, digits and single hyphens)");
      if (typeof req.durationMinutes !== "number" || !Number.isInteger(req.durationMinutes) || req.durationMinutes < 15 || req.durationMinutes > profile.maxMinutes) throw new Error("GCP duration must be 15 minutes through the profile maximum (at most 60)");
      const delivery = req.delivery as { kind?: unknown; publicKey?: unknown } | undefined;
      if (!delivery || delivery.kind !== "encrypted" || !isPublicKey(delivery.publicKey) || Object.keys(delivery).some((key) => !["kind", "publicKey"].includes(key))) throw new Error("GCP delivery requires an encrypted one-time public key");
      const metadata = { account: profile.project, roleArn: profile.serviceAccount, sessionName: verified.principal.name, runTag: req.runTag };
      // No purpose or other free text is written into the audit log.
      audit("requested", [`gcp profile ${req.profile}`], metadata);
      const creds = await input.issue(profile.serviceAccount, req.durationMinutes * 60);
      token = creds.accessToken;
      const remaining = Date.parse(creds.expiration) - now().getTime();
      if (!token || !Number.isFinite(remaining) || remaining <= 0 || remaining > req.durationMinutes * 60_000) throw new Error("GCP issuer returned an invalid token lifetime");
      const envelope = seal(JSON.stringify({ provider: "gcp", project: profile.project, serviceAccount: profile.serviceAccount, accessToken: token, expiration: creds.expiration }), delivery.publicKey as string, requestId);
      // Audit must succeed before a token can leave the broker.
      audit("issued", ["gcp encrypted delivery"], { ...metadata, expiration: creds.expiration }, [token]);
      return { requestId, outcome: "issued", reasons: ["GCP service-account profile; permissions are enforced by target IAM"], project: profile.project, serviceAccount: profile.serviceAccount, expiration: creds.expiration, delivery: { kind: "encrypted", ref: "inline", envelope } };
    } catch {
      // Do not echo untrusted request data, cloud errors or token values.
      const reason = token ? "GCP issuance or delivery validation failed; no credential delivered" : "GCP request refused or token issuance failed; check policy, message freshness, duration and host IAM";
      audit(token ? "error" : "denied", [reason], {}, token ? [token] : []);
      return { requestId, outcome: token ? "error" : "denied", reasons: [reason] };
    }
  });
}
