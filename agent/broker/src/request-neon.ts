/** Neon capability issuance: verified Relay message -> encrypted broker token.
 * The Neon API key is never needed by, or exposed to, this process.
 */
import { randomBytes } from "node:crypto";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { appendAudit } from "./audit.ts";
import { isPublicKey, seal, type Envelope } from "./envelope.ts";
import { withLock } from "./lock.ts";
import { mintNeonCapability, type NeonGatewayPolicy } from "./neon-gateway.ts";
import { requestFromText, verifiedMessage, type RelayApi } from "./relay.ts";

export interface NeonCapabilityReply {
  requestId: string; outcome: "issued" | "denied";
  provider: "neon-gateway"; reasons: string[]; project?: string; expiration?: string;
  delivery?: { kind: "encrypted"; ref: "inline"; envelope: Envelope };
}

export async function requestNeon(input: { api: RelayApi; messageId: string; brokerName: string; stateDir: string; policy: NeonGatewayPolicy; signingKey: Buffer; now?: () => Date }): Promise<NeonCapabilityReply> {
  const now = input.now ?? (() => new Date());
  const requestId = `ncb-${randomBytes(6).toString("hex")}`;
  return withLock(input.stateDir, async () => {
    const auditPath = join(input.stateDir, "audit.jsonl");
    try {
      const v = await verifiedMessage(input.api, input.messageId, now(), input.brokerName);
      if (v.principal.kind !== "agent" || !v.principal.agentId || v.principal.workspaceId !== input.policy.workspaceId) throw new Error();
      const usedPath = join(input.stateDir, "used-messages.json");
      const used = existsSync(usedPath) ? JSON.parse(readFileSync(usedPath, "utf8")) as Record<string, string> : {};
      if (used[input.messageId]) throw new Error();
      const cutoff = now().getTime() - 86_400_000;
      const kept = Object.fromEntries(Object.entries(used).filter(([, at]) => Date.parse(at) > cutoff));
      writeFileSync(`${usedPath}.tmp`, JSON.stringify({ ...kept, [input.messageId]: now().toISOString() }), { mode: 0o600 });
      renameSync(`${usedPath}.tmp`, usedPath);
      const req = requestFromText(v.text) as Record<string, unknown>;
      if (Object.keys(req).some((key) => !["provider", "profile", "project", "purpose", "runTag", "durationMinutes", "delivery"].includes(key)) || req.provider !== "neon" || typeof req.profile !== "string" || typeof req.project !== "string" || typeof req.durationMinutes !== "number" || typeof req.purpose !== "string" || req.purpose.length < 8 || req.purpose.length > 500 || typeof req.runTag !== "string" || !/^(?=.{3,40}$)[a-z0-9]+(-[a-z0-9]+)*$/.test(req.runTag)) throw new Error();
      const d = req.delivery as { kind?: unknown; publicKey?: unknown } | undefined;
      if (!d || d.kind !== "encrypted" || !isPublicKey(d.publicKey) || Object.keys(d).some((key) => !["kind", "publicKey"].includes(key))) throw new Error();
      const { token, claims } = mintNeonCapability(input.policy, input.signingKey, { project: req.project, profile: req.profile, requesterId: v.principal.agentId, workspaceId: v.principal.workspaceId, durationMinutes: req.durationMinutes }, now());
      const expiration = new Date(claims.exp * 1000).toISOString();
      const envelope = seal(JSON.stringify({ provider: "neon-gateway", project: claims.project, profile: claims.profile, capabilityToken: token, expiration }), d.publicKey as string, requestId);
      appendAudit(auditPath, { kind: "issued", requestId, relayMessageId: input.messageId, requester: { name: v.principal.name, address: v.principal.address, kind: v.principal.kind }, account: claims.project, sessionName: claims.requesterId, runTag: req.runTag, expiration, reasons: [`neon gateway readonly profile ${claims.profile}`, `gateway capability ${claims.jti}`] }, now(), [token]);
      return { requestId, provider: "neon-gateway", outcome: "issued", reasons: ["Broker-owned read-only Neon metadata capability; not a Neon API key"], project: claims.project, expiration, delivery: { kind: "encrypted", ref: "inline", envelope } };
    } catch {
      const reason = "Neon capability refused: verify host policy, Relay identity, project, duration and encrypted delivery";
      appendAudit(auditPath, { kind: "denied", requestId, relayMessageId: input.messageId, reasons: [reason] }, now());
      return { requestId, provider: "neon-gateway", outcome: "denied", reasons: [reason] };
    }
  });
}
