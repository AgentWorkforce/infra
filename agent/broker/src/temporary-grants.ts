import { createHash } from "node:crypto";
import { existsSync, linkSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { principalApprovalProblem, sameRelayIdentity, type Allowlist, type CredentialRequest, type Principal } from "./policy.ts";
import { isRelayAgentId, isRelayPrincipalId } from "./relay.ts";

export const ACTIVATION_DIR = "/opt/aws-cred-broker/temporary-grants";
const GRANT_ID_RE = /^[a-z0-9-]{3,80}$/;
export const SHA256_RE = /^[0-9a-f]{64}$/;
const GRANT_LIFETIME_MS = 7 * 24 * 60 * 60_000;

export interface TemporaryGrant {
  /** Stable key for one reviewed owner authorization. A redeploy does not restart it. */
  grantId: string;
  grantedBy: string;
}

export interface RunTagRenewal extends TemporaryGrant {
  priorRequestIdSha256: string;
  requester: string;
  accountLabel: string;
  roleName: string;
  runTag: string;
  region: string;
  actions: string[];
}

export interface FullOwnerDelegate extends TemporaryGrant {
  agent: string;
  /** Legacy pin, used only when the grant has no principal digest. */
  agentIdSha256?: string;
  principalIdSha256?: string;
}

export function sha256(value: string): string {
  return createHash("sha256").update(value).digest("hex");
}

function grantIds(list: Allowlist): string[] {
  return [list.runTagRenewal, list.fullOwnerDelegate]
    .flatMap((grant) => grant && typeof grant.grantId === "string" && GRANT_ID_RE.test(grant.grantId) && list.humanApprovers.includes(grant.grantedBy) ? [grant.grantId] : []);
}

/**
 * Called only by root during installation of the verified broker revision.
 * Preserve each decision's first activation across updates and rollbacks. A
 * fresh host without the preceding broker installation cannot start a grant.
 */
export function recordGrantActivations(dir: string, current: Allowlist, previous: Allowlist | undefined, now: Date): void {
  const ids = grantIds(current);
  if (!ids.length) return;
  const alreadyInstalled = previous ? grantIds(previous) : [];
  mkdirSync(dir, { recursive: true, mode: 0o755 });
  for (const id of ids) {
    if (alreadyInstalled.includes(id)) continue;
    // A fresh install leaves a permanent inactive marker for this decision.
    const path = join(dir, id);
    if (existsSync(path)) continue;
    const scratch = mkdtempSync(join(dir, ".record-"));
    const stamp = join(scratch, "stamp");
    try {
      writeFileSync(stamp, previous ? now.toISOString() + "\n" : "inactive\n", { mode: 0o644 });
      linkSync(stamp, path);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
    } finally {
      rmSync(scratch, { force: true, recursive: true });
    }
  }
}

export function installedGrantActivation(dir: string, grantId: string): number | undefined {
  if (!GRANT_ID_RE.test(grantId)) return undefined;
  const path = join(dir, grantId);
  try {
    const info = lstatSync(path);
    if (!info.isFile() || info.uid !== 0 || (info.mode & 0o022) || info.size !== 25) return undefined;
    const stamp = readFileSync(path, "utf8").trim();
    const activated = Date.parse(stamp);
    return Number.isFinite(activated) && new Date(activated).toISOString() === stamp ? activated : undefined;
  } catch {
    return undefined;
  }
}

export function grantExpiry(grant: TemporaryGrant, list: Allowlist, activation: (id: string) => number | undefined, now: Date): Date | undefined {
  if (typeof grant.grantId !== "string" || !GRANT_ID_RE.test(grant.grantId) || !list.humanApprovers.includes(grant.grantedBy)) return undefined;
  if (list.runTagRenewal && list.fullOwnerDelegate && list.runTagRenewal.grantId === list.fullOwnerDelegate.grantId) return undefined;
  const start = activation(grant.grantId);
  if (start === undefined || !(start <= now.getTime() && now.getTime() < start + GRANT_LIFETIME_MS)) return undefined;
  return new Date(start + GRANT_LIFETIME_MS);
}

export function fullOwnerDelegateProblems(list: Allowlist): string[] {
  const grant = list.fullOwnerDelegate;
  if (grant === undefined) return [];
  if (!grant || typeof grant.grantId !== "string" || !GRANT_ID_RE.test(grant.grantId) ||
      !list.humanApprovers.includes(grant.grantedBy) || typeof grant.agent !== "string" ||
      !/^[a-zA-Z0-9][a-zA-Z0-9._@-]{0,127}$/.test(grant.agent) ||
      (grant.principalIdSha256 !== undefined && !isDigest(grant.principalIdSha256)) ||
      ((grant.agentIdSha256 !== undefined || grant.principalIdSha256 === undefined) && !isDigest(grant.agentIdSha256)) ||
      list.humanApprovers.includes(grant.agent) ||
      list.delegatedApprovers?.some((delegate) => delegate.agent === grant.agent || fullOwnerIdMatches(grant, delegate) || fullOwnerAgentIdMatches(grant, delegate.agentId)) ||
      list.runTagRenewal?.grantId === grant.grantId) return ["invalid full owner delegate grant"];
  return [];
}

function isDigest(value: unknown): value is string {
  return typeof value === "string" && SHA256_RE.test(value);
}

function fullOwnerAgentIdMatches(grant: FullOwnerDelegate, agentId: string | undefined): boolean {
  return isRelayAgentId(agentId) && sha256(agentId) === grant.agentIdSha256;
}

export function fullOwnerIdMatches(grant: FullOwnerDelegate, sender: Pick<Principal, "agentId" | "principalId">): boolean {
  if (grant.principalIdSha256 !== undefined) return isRelayPrincipalId(sender.principalId) && sha256(sender.principalId) === grant.principalIdSha256;
  return fullOwnerAgentIdMatches(grant, sender.agentId);
}

export function fullOwnerConflict(request: CredentialRequest, requester: Principal, delegate: FullOwnerDelegate, approver?: Principal): string | undefined {
  if (!requester.agentId) return "the requester must be verified by Relay";
  if (fullOwnerIdMatches(delegate, requester) || fullOwnerAgentIdMatches(delegate, requester.agentId) ||
      requester.name === delegate.agent || (approver && sameRelayIdentity(approver, requester))) {
    return "a requester cannot approve its own request";
  }
  if (delegate.principalIdSha256 !== undefined) {
    const problem = principalApprovalProblem(requester, approver ? approver.workspaceId : requester.workspaceId);
    if (problem) return problem;
  }
  if (!Array.isArray(request.involvedAgentIds) || !request.involvedAgentIds.every(isRelayAgentId)) {
    return "a full owner delegate requires the requester's builder and coordinator declaration";
  }
  if (request.involvedAgentIds.some((id) => id === approver?.agentId || fullOwnerAgentIdMatches(delegate, id))) {
    return "a delegate cannot approve a request it built or coordinated";
  }
  // A registration id can outlive its record. Relay cannot resolve an earlier
  // registration to a stable principal here, so defer these requests to the owner.
  if (delegate.principalIdSha256 !== undefined && request.involvedAgentIds.length > 0) {
    return "a principal-pinned delegate cannot verify the declared builders and coordinators";
  }
  return undefined;
}

// The installer calls this module itself with the pinned allowlist and the
// preceding legacy install's allowlist, before switching the current symlink.
if (import.meta.main) {
  if (process.getuid?.() !== 0) throw new Error("only the root installer can record broker grant activation");
  const [currentPath, previousPath] = process.argv.slice(2);
  if (!currentPath) throw new Error("missing pinned broker allowlist");
  const readList = (path: string) => JSON.parse(readFileSync(path, "utf8")) as Allowlist;
  const previous = previousPath && existsSync(previousPath) ? readList(previousPath) : undefined;
  recordGrantActivations(ACTIVATION_DIR, readList(currentPath), previous, new Date());
}
