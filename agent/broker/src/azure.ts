/** Azure Blob user-delegation SAS brokerage. The operator's OAuth token and
 * long-lived client secret never leave this process. Profiles fix each
 * storage account, container, permission set and maximum lifetime.
 */
import { createHmac, randomBytes } from "node:crypto";
import { existsSync, lstatSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { appendAudit } from "./audit.ts";
import { isPublicKey, seal, type Envelope } from "./envelope.ts";
import { withLock } from "./lock.ts";
import { requestFromText, verifiedMessage, type RelayApi } from "./relay.ts";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const ACCOUNT = /^[a-z0-9]{3,24}$/;
const CONTAINER = /^(?=.{3,63}$)[a-z0-9]+(?:-[a-z0-9]+)*$/;
const VERSION = "2023-11-03";
const AGENT_ID = /^[0-9]{6,32}$/;
const OPERATOR_CLIENT = "a544ef3e-421e-4cd9-981a-448552cef01f";
const OPERATOR_PRINCIPAL = "b9ccd17e-1c9c-47ae-9eeb-9ffab313376d";
export interface AzureCredential {
  tenantId: string; clientId: string; principalId: string; subscriptionId: string;
  clientSecret: string; expiresAt: string;
  purpose?: "azure-operator" | "azure-blob";
  blobScope?: { account: string; container: string };
}
export interface AzureProfile { account: string; container: string; permissions: "r" | "rl" | "racw" | "racwl"; maxMinutes: number; requesterIds: string[] }
export interface AzurePolicy { version: 1; workspaceId: string; subscriptionId: string; profiles: Record<string, AzureProfile> }
export interface AzureSas { sasToken: string; expiration: string }
export type AzureIssuer = (profile: AzureProfile, minutes: number) => Promise<AzureSas>;
export interface AzureReply {
  requestId: string; outcome: "issued" | "denied" | "error"; reasons: string[];
  subscriptionId?: string; account?: string; container?: string; permissions?: string; expiration?: string;
  delivery?: { kind: "encrypted"; ref: "inline"; envelope: Envelope };
}
export interface DelegationKey { signedOid: string; signedTid: string; signedStart: string; signedExpiry: string; signedService: string; signedVersion: string; value: string }

export function validateAzureCredential(value: unknown, now = new Date()): asserts value is AzureCredential {
  const c = value as AzureCredential;
  if (!c || ![c.tenantId, c.clientId, c.principalId, c.subscriptionId].every((id) => typeof id === "string" && UUID.test(id)) || typeof c.clientSecret !== "string" || c.clientSecret.length < 8 || c.clientSecret.length > 4096 || !Number.isFinite(Date.parse(c.expiresAt)) || Date.parse(c.expiresAt) <= now.getTime()) throw new Error("Azure broker credential is invalid or expired");
}
export function validateAzurePolicy(value: unknown): asserts value is AzurePolicy {
  const p = value as AzurePolicy;
  if (!p || p.version !== 1 || typeof p.workspaceId !== "string" || !p.workspaceId || !UUID.test(p.subscriptionId) || !p.profiles || typeof p.profiles !== "object" || Array.isArray(p.profiles)) throw new Error("invalid Azure broker policy");
  for (const [name, profile] of Object.entries(p.profiles)) {
    if (!/^[a-z][a-z0-9-]{2,63}$/.test(name) || !profile || !ACCOUNT.test(profile.account) || !CONTAINER.test(profile.container) || !["r", "rl", "racw", "racwl"].includes(profile.permissions) || !Number.isInteger(profile.maxMinutes) || profile.maxMinutes < 15 || profile.maxMinutes > 60 || !Array.isArray(profile.requesterIds) || profile.requesterIds.some((id) => typeof id !== "string" || !AGENT_ID.test(id)) || new Set(profile.requesterIds).size !== profile.requesterIds.length) throw new Error("invalid Azure Blob profile");
  }
}
function protectedJson(path: string, secret: boolean): unknown {
  const stat = lstatSync(path);
  if (!stat.isFile() || stat.uid !== 0 || (stat.mode & 0o022) !== 0 || (secret && (stat.mode & 0o007) !== 0)) throw new Error("Azure broker files must be root-owned regular files with protected permissions");
  return JSON.parse(readFileSync(path, "utf8"));
}
export function readAzurePolicy(path: string): AzurePolicy { const p = protectedJson(path, false); validateAzurePolicy(p); return p; }
export function readAzureCredential(path: string): AzureCredential { const c = protectedJson(path, true); validateAzureCredential(c); return c; }
export interface AzureStatus {
  ready: true; tenantId: string; clientId: string; principalId: string; subscriptionId: string;
  expiresAt: string; subscriptionState: "Enabled"; checkedAt: string; parameterVersion: number;
}
/** Broker-readable status is a root-generated, non-secret snapshot. Return
 * only named fields, and refuse stale snapshots after the refresh interval.
 */
export function readAzureStatus(path: string, now = new Date()): AzureStatus {
  const value = protectedJson(path, false) as AzureStatus;
  const age = now.getTime() - Date.parse(value.checkedAt);
  if (!value || value.ready !== true || ![value.tenantId, value.clientId, value.principalId, value.subscriptionId].every((id) => typeof id === "string" && UUID.test(id)) || value.clientId !== OPERATOR_CLIENT || value.principalId !== OPERATOR_PRINCIPAL || value.subscriptionState !== "Enabled" || !Number.isInteger(value.parameterVersion) || value.parameterVersion < 1 || !Number.isFinite(age) || age < -60_000 || age > 35 * 60_000 || !Number.isFinite(Date.parse(value.expiresAt)) || Date.parse(value.expiresAt) <= now.getTime()) throw new Error("Azure operator health snapshot is invalid, stale or expired");
  return { ready: true, tenantId: value.tenantId, clientId: value.clientId, principalId: value.principalId, subscriptionId: value.subscriptionId, expiresAt: value.expiresAt, subscriptionState: "Enabled", checkedAt: value.checkedAt, parameterVersion: value.parameterVersion };
}

/** Read-only operational proof for the installed identity. OAuth stays in
 * memory; only fixed identity/expiry metadata and subscription state return.
 */
export async function azureCredentialHealth(credential: AzureCredential, fetchImpl: typeof fetch = fetch): Promise<
  { ready: true; tenantId: string; clientId: string; principalId: string; subscriptionId: string; expiresAt: string; subscriptionState: string } |
  { ready: false; reason: string }
> {
  try {
    validateAzureCredential(credential);
    const auth = await fetchImpl(`https://login.microsoftonline.com/${credential.tenantId}/oauth2/v2.0/token`, { method: "POST", body: new URLSearchParams({ client_id: credential.clientId, client_secret: credential.clientSecret, grant_type: "client_credentials", scope: "https://management.azure.com/.default" }), signal: AbortSignal.timeout(15_000), redirect: "error" });
    if (!auth.ok) throw new Error();
    const token = await auth.json() as { access_token?: unknown };
    if (typeof token.access_token !== "string" || token.access_token.length < 20 || token.access_token.length > 32768) throw new Error();
    const response = await fetchImpl(`https://management.azure.com/subscriptions/${credential.subscriptionId}?api-version=2022-12-01`, { headers: { Authorization: `Bearer ${token.access_token}` }, signal: AbortSignal.timeout(15_000), redirect: "error" });
    if (!response.ok) throw new Error();
    const subscription = await response.json() as { subscriptionId?: unknown; state?: unknown };
    if (subscription.subscriptionId !== credential.subscriptionId || subscription.state !== "Enabled") throw new Error();
    return { ready: true, tenantId: credential.tenantId, clientId: credential.clientId, principalId: credential.principalId, subscriptionId: credential.subscriptionId, expiresAt: credential.expiresAt, subscriptionState: subscription.state };
  } catch {
    return { ready: false, reason: "Azure broker authentication or subscription verification failed; no credential printed" };
  }
}

/** Official 2020-12-06+ SAS signing layout, pinned below 2025-07-05. */
export function signContainerSas(profile: AzureProfile, key: DelegationKey, start: string, expiry: string): string {
  const fields = [profile.permissions, start, expiry, `/blob/${profile.account}/${profile.container}`,
    key.signedOid, key.signedTid, key.signedStart, key.signedExpiry, key.signedService, key.signedVersion,
    "", "", "", "", "https", VERSION, "c", "", "", "", "", "", "", ""];
  const signature = createHmac("sha256", Buffer.from(key.value, "base64")).update(fields.join("\n")).digest("base64");
  return new URLSearchParams({ sp: profile.permissions, st: start, se: expiry, spr: "https", sv: VERSION, sr: "c", skoid: key.signedOid, sktid: key.signedTid, skt: key.signedStart, ske: key.signedExpiry, sks: key.signedService, skv: key.signedVersion, sig: signature }).toString();
}

function delegationKey(xml: string): DelegationKey {
  if (xml.length > 16_384 || /<!DOCTYPE|<!ENTITY/i.test(xml)) throw new Error("invalid delegation key");
  const get = (tag: string) => {
    const matches = [...xml.matchAll(new RegExp(`<${tag}>([^<>]+)</${tag}>`, "g"))];
    if (matches.length !== 1) throw new Error("invalid delegation key");
    return matches[0]![1]!;
  };
  const k = { signedOid: get("SignedOid"), signedTid: get("SignedTid"), signedStart: get("SignedStart"), signedExpiry: get("SignedExpiry"), signedService: get("SignedService"), signedVersion: get("SignedVersion"), value: get("Value") };
  const value = Buffer.from(k.value, "base64");
  if (!UUID.test(k.signedOid) || !UUID.test(k.signedTid) || k.signedService !== "b" || k.signedVersion !== VERSION || value.length < 32 || value.length > 256 || value.toString("base64") !== k.value) throw new Error("invalid delegation key");
  return k;
}

export function azureBlobIssuer(credential: AzureCredential, fetchImpl: typeof fetch = fetch, now: () => Date = () => new Date()): AzureIssuer {
  return async (profile, minutes) => {
    validateAzureCredential(credential, now());
    validateAzurePolicy({ version: 1, workspaceId: "validated", subscriptionId: credential.subscriptionId, profiles: { validated: profile } });
    if (credential.purpose !== "azure-blob" || credential.clientId === OPERATOR_CLIENT || credential.principalId === OPERATOR_PRINCIPAL || credential.blobScope?.account !== profile.account || credential.blobScope?.container !== profile.container) throw new Error("Azure SAS requires a separate least-privileged Blob identity for this exact account and container; the parent operator identity is refused");
    if (!Number.isInteger(minutes) || minutes < 15 || minutes > profile.maxMinutes) throw new Error("invalid Azure token duration");
    const at = now();
    const start = new Date(at.getTime() - 5 * 60_000).toISOString().replace(/\.\d{3}Z$/, "Z");
    const expiration = new Date(at.getTime() + minutes * 60_000).toISOString().replace(/\.\d{3}Z$/, "Z");
    // Credentials in POST bodies only; redirects and raw error bodies refused.
    const auth = await fetchImpl(`https://login.microsoftonline.com/${credential.tenantId}/oauth2/v2.0/token`, { method: "POST", body: new URLSearchParams({ client_id: credential.clientId, client_secret: credential.clientSecret, grant_type: "client_credentials", scope: "https://storage.azure.com/.default" }), signal: AbortSignal.timeout(15_000), redirect: "error" });
    if (!auth.ok) throw new Error("Azure broker authentication failed");
    const token = await auth.json() as { access_token?: unknown };
    if (typeof token.access_token !== "string" || token.access_token.length < 20 || token.access_token.length > 32768) throw new Error("invalid Azure authentication response");
    const response = await fetchImpl(`https://${profile.account}.blob.core.windows.net/?restype=service&comp=userdelegationkey`, { method: "POST", headers: { Authorization: `Bearer ${token.access_token}`, "x-ms-version": VERSION, "x-ms-date": at.toUTCString(), "Content-Type": "application/xml" }, body: `<?xml version="1.0" encoding="utf-8"?><KeyInfo><Start>${start}</Start><Expiry>${expiration}</Expiry></KeyInfo>`, signal: AbortSignal.timeout(15_000), redirect: "error" });
    if (!response.ok) throw new Error("Azure delegation key request failed");
    const key = delegationKey(await response.text());
    if (key.signedOid !== credential.principalId || key.signedTid !== credential.tenantId || !Number.isFinite(Date.parse(key.signedStart)) || !Number.isFinite(Date.parse(key.signedExpiry)) || Date.parse(key.signedStart) > Date.parse(start) || Date.parse(key.signedExpiry) < Date.parse(expiration)) throw new Error("unexpected Azure delegation key identity or lifetime");
    return { sasToken: signContainerSas(profile, key, start, expiration), expiration };
  };
}

export async function requestAzure(input: { api: RelayApi; messageId: string; brokerName: string; stateDir: string; policy: AzurePolicy; issue: AzureIssuer; now?: () => Date }): Promise<AzureReply> {
  const now = input.now ?? (() => new Date());
  const requestId = `azcb-${randomBytes(6).toString("hex")}`;
  return withLock(input.stateDir, async () => {
    const auditPath = join(input.stateDir, "audit.jsonl");
    const audit = (kind: "requested" | "denied" | "issued" | "error", reasons: string[], metadata: { account?: string; roleArn?: string; sessionName?: string; runTag?: string; expiration?: string; requester?: { name: string; address: string; kind: string; agentId: string } } = {}, secrets: string[] = []) => appendAudit(auditPath, { kind, requestId, relayMessageId: input.messageId, reasons, ...metadata }, now(), secrets);
    let sas: string | undefined;
    try {
      validateAzurePolicy(input.policy);
      const verified = await verifiedMessage(input.api, input.messageId, now(), input.brokerName);
      if (verified.principal.kind !== "agent" || verified.principal.workspaceId !== input.policy.workspaceId) throw new Error("unverified requester");
      const usedPath = join(input.stateDir, "used-messages.json");
      const used = existsSync(usedPath) ? JSON.parse(readFileSync(usedPath, "utf8")) as Record<string, string> : {};
      if (used[input.messageId]) throw new Error("message already used");
      const cutoff = now().getTime() - 86_400_000;
      const kept = Object.fromEntries(Object.entries(used).filter(([, at]) => Date.parse(at) > cutoff));
      writeFileSync(`${usedPath}.tmp`, JSON.stringify({ ...kept, [input.messageId]: now().toISOString() }), { mode: 0o600 });
      renameSync(`${usedPath}.tmp`, usedPath);
      const req = requestFromText(verified.text) as Record<string, unknown>;
      if (Object.keys(req).some((key) => !["provider", "profile", "purpose", "runTag", "durationMinutes", "delivery"].includes(key)) || req.provider !== "azure" || typeof req.profile !== "string" || !Object.hasOwn(input.policy.profiles, req.profile)) throw new Error("unsupported Azure request");
      const profile = input.policy.profiles[req.profile]!;
      if (!verified.principal.agentId || !AGENT_ID.test(verified.principal.agentId) || !profile.requesterIds.includes(verified.principal.agentId)) throw new Error("requester ID is not authorized for this Azure profile");
      if (typeof req.purpose !== "string" || req.purpose.length < 8 || req.purpose.length > 500 || typeof req.runTag !== "string" || !/^(?=.{3,40}$)[a-z0-9]+(-[a-z0-9]+)*$/.test(req.runTag)) throw new Error("invalid request metadata");
      if (typeof req.durationMinutes !== "number" || !Number.isInteger(req.durationMinutes) || req.durationMinutes < 15 || req.durationMinutes > profile.maxMinutes) throw new Error("invalid duration");
      const delivery = req.delivery as { kind?: unknown; publicKey?: unknown } | undefined;
      if (!delivery || delivery.kind !== "encrypted" || !isPublicKey(delivery.publicKey) || Object.keys(delivery).some((key) => !["kind", "publicKey"].includes(key))) throw new Error("invalid delivery");
      const metadata = { account: input.policy.subscriptionId, roleArn: `https://${profile.account}.blob.core.windows.net/${profile.container}`, sessionName: verified.principal.name, runTag: req.runTag, requester: { name: verified.principal.name, address: verified.principal.address, kind: verified.principal.kind, agentId: verified.principal.agentId } };
      audit("requested", [`azure Blob profile ${req.profile}`], metadata);
      const creds = await input.issue(profile, req.durationMinutes);
      sas = creds.sasToken;
      const remaining = Date.parse(creds.expiration) - now().getTime();
      if (!sas || !Number.isFinite(remaining) || remaining <= 0 || remaining > req.durationMinutes * 60_000) throw new Error("invalid issuer lifetime");
      const envelope = seal(JSON.stringify({ provider: "azure", subscriptionId: input.policy.subscriptionId, account: profile.account, container: profile.container, permissions: profile.permissions, sasToken: sas, expiration: creds.expiration }), delivery.publicKey as string, requestId);
      audit("issued", ["azure encrypted SAS delivery"], { ...metadata, expiration: creds.expiration }, [sas]);
      return { requestId, outcome: "issued", reasons: ["Azure Blob user-delegation SAS; fixed container and permissions"], subscriptionId: input.policy.subscriptionId, account: profile.account, container: profile.container, permissions: profile.permissions, expiration: creds.expiration, delivery: { kind: "encrypted", ref: "inline", envelope } };
    } catch {
      const reason = sas ? "Azure issuance or delivery validation failed; no credential delivered" : "Azure request refused or issuance failed; check fixed profile, message freshness, duration and host credential";
      audit(sas ? "error" : "denied", [reason], {}, sas ? [sas] : []);
      return { requestId, outcome: sas ? "error" : "denied", reasons: [reason] };
    }
  });
}
