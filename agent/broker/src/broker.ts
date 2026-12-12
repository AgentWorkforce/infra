/**
 * The broker: takes one request (with the requester from the Relay envelope),
 * decides it, and either refuses it, issues it (STS, out-of-band delivery,
 * audit) or parks it for Khaliq's approval. Approvals are bound to the exact
 * request by a digest, single use and time-limited; only a human on the
 * allowlist's humanApprovers counts, never an agent.
 *
 * State lives in one directory (single writer, serialized by a kernel lock, lock.ts):
 *   pending/<id>.json   requests waiting for approval
 *   issued/<id>.json    delivery refs to remove after expiry (no credentials),
 *                       written before minting so a delivery is never untracked
 *   run-tags.json       run tag -> its claim: the agent that first got
 *                       credentials for it and the namespace the broker gave it
 *   audit.jsonl         the hash-chained audit log
 */
import { createHash, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { appendAudit, type AuditEvent } from "./audit.ts";
import type { Deliverer, DeliveryRef } from "./deliver.ts";
import { withLock } from "./lock.ts";
import { decisionFromText, RelayVerificationError, requestFromText, verifiedMessage, type Decision as RelayDecision, type RelayApi, type Verified } from "./relay.ts";
import { noOwnerDelegates, type OwnerDelegateSource } from "./owner-delegates.ts";
import { approverCounts, humanApproverPinProblem, capabilityGuards, checkDelegatedApproval, checkOwnerDelegateApproval, checkWorkspaceAuto, delegationIdentityMatches, ownerDelegableProblem, ownerDelegatesProblems, sameRelayIdentity, SESSION_POLICY_MAX_CHARS, WORKSPACE_GUARD_PREFIX, workspaceAutoProblems, decide, NAMESPACE_TAG_KEY, newNamespace, sessionName, type Allowlist, type CredentialRequest, type Decision, type OwnerDelegateGrant, type Principal, type RunClaim, type SessionPolicy } from "./policy.ts";
import type { StsClient } from "./sts.ts";
import { fullOwnerConflict, fullOwnerDelegateProblems, fullOwnerIdMatches, grantExpiry, sha256, SHA256_RE, type FullOwnerDelegate } from "./temporary-grants.ts";

export { withLock };

export interface BrokerDeps {
  allowlist: Allowlist;
  stateDir: string;
  sts: StsClient;
  deliverer: Deliverer;
  now?: () => Date;
  newId?: () => string;
  /** 8 hex characters for a new run namespace (random by default). */
  newNamespaceSuffix?: () => string;
  /** Where owner-delegate grants are read from (owner-delegates.ts). Unset: there are none. Used only when the allowlist has an ownerDelegates block. */
  ownerDelegates?: OwnerDelegateSource;
  /** First deployment of a temporary grant, recorded by the broker installer. */
  grantActivation?: (grantId: string) => number | undefined;
  /**
   * A human approval counts only when pinned (allowlist humanApproverIds) for
   * the sender's workspace. The CLI sets it for any Relaycast other than
   * production (relay.ts isProductionRelayApi); unset, production behaviour.
   */
  requireHumanApproverPin?: boolean;
}

/** What the broker sends back over Relay. Never a credential: a pointer, the expiry and ids for CloudTrail. */
export interface Reply {
  requestId: string;
  outcome: "issued" | "denied" | "pending-approval" | "error";
  reasons: string[];
  account?: string;
  roleArn?: string;
  sessionName?: string;
  delivery?: DeliveryRef;
  expiration?: string;
  accessKeyId?: string;
  policyDigest?: string;
  /** The run's namespace: name SQS queues, SNS topics, log groups, DynamoDB tables and secrets "<namespace>--…". */
  namespace?: string;
  /** For pending-approval: the message the broker DMs to the approver, verbatim. */
  approvalPrompt?: string;
  /** For pending-approval: who to send approvalPrompt to (the named delegate when it can approve this, else Khaliq). */
  approver?: string;
  /** For pending-approval, when the allowlist has an ownerDelegates block: could an owner delegate with a live grant approve this one? `approver` stays the human either way. */
  ownerDelegable?: boolean;
  /** On an approval by an owner delegate: the one line the lead DMs to the owner, verbatim, so the owner sees what was approved in their name. */
  ownerNotice?: string;
}

interface Pending {
  requestId: string;
  request: CredentialRequest;
  requester: Principal;
  relayMessageId?: string;
  roleArn: string;
  sessionPolicy: SessionPolicy;
  durationSeconds: number;
  digest: string;
  createdAt: string;
  reasons: string[];
  /** The namespace the policy was built with (the run's claim, or the one it gets if issued). */
  namespace: string;
}

interface Issued {
  requestId: string;
  delivery: DeliveryRef;
  expiration: string;
  /** Set when a delivery failed: sweep releases this issue's new claim once it has removed the delivery. */
  releaseClaim?: { runTag: string; owner: string };
}

const MIN_DIGEST_CHARS = 12;

export function requestDigest(p: { request: CredentialRequest; requester: Principal; roleArn: string; sessionPolicy: SessionPolicy; durationSeconds: number }): string {
  const canonical = JSON.stringify({ request: p.request, requester: { name: p.requester.name, address: p.requester.address }, roleArn: p.roleArn, sessionPolicy: p.sessionPolicy, durationSeconds: p.durationSeconds });
  return createHash("sha256").update(canonical).digest("hex");
}

function newRequestId(): string {
  return `cb-${randomBytes(6).toString("hex")}`;
}

function readJson<T>(path: string, fallback: T): T {
  return existsSync(path) ? (JSON.parse(readFileSync(path, "utf8")) as T) : fallback;
}

function writeJson(path: string, value: unknown): void {
  const tmp = `${path}.tmp`;
  writeFileSync(tmp, JSON.stringify(value, null, 2) + "\n", { mode: 0o600 });
  renameSync(tmp, path);
}

export class Broker {
  readonly deps: Required<BrokerDeps>;

  constructor(deps: BrokerDeps) {
    this.deps = { now: () => new Date(), newId: newRequestId, newNamespaceSuffix: () => randomBytes(4).toString("hex"), ownerDelegates: noOwnerDelegates, grantActivation: () => undefined, ...deps, requireHumanApproverPin: deps.requireHumanApproverPin === true };
    for (const d of ["", "pending", "issued", "consumed"]) mkdirSync(join(deps.stateDir, d), { recursive: true, mode: 0o700 });
  }

  get auditPath(): string {
    return join(this.deps.stateDir, "audit.jsonl");
  }

  private audit(event: AuditEvent, forbidden: string[] = []): void {
    appendAudit(this.auditPath, event, this.deps.now(), forbidden);
  }

  private runTags(): Record<string, RunClaim> {
    return readJson(join(this.deps.stateDir, "run-tags.json"), {} as Record<string, RunClaim>);
  }

  /** The run's claim, or for an unclaimed tag a fresh namespace (recorded only if credentials are issued). */
  private runFor(runTag: string): { owner?: string; namespace: string; delivered?: boolean } {
    const claim = this.runTags()[runTag];
    return claim ?? { namespace: newNamespace(String(runTag), this.deps.newNamespaceSuffix) };
  }

  /** Releases a claim no credentials were ever delivered for. Once a run has had credentials, its claim stays. */
  private releaseClaim(runTag: string, owner: string): void {
    try {
      const now = this.runTags();
      if (now[runTag]?.owner === owner && !now[runTag]!.delivered) {
        delete now[runTag];
        writeJson(join(this.deps.stateDir, "run-tags.json"), now);
      }
    } catch {
      // a leftover claim only keeps the tag with the agent that asked for it
    }
  }

  private base(requestId: string, req: CredentialRequest, requester: Principal, relayMessageId?: string): AuditEvent {
    return {
      kind: "requested",
      requestId,
      requester: { name: requester.name, address: requester.address, kind: requester.kind },
      ...(relayMessageId ? { relayMessageId } : {}),
      account: String(req.account),
      runTag: String(req.runTag),
      purpose: String(req.purpose).slice(0, 500),
      actions: Array.isArray(req.actions) ? req.actions.map(String) : [],
    };
  }

  /**
   * Marks a Relay message as acted on, once: a second use of the same message
   * id returns the reason it is refused. Entries older than a day are pruned
   * (verifiedMessage refuses messages older than 15 minutes anyway).
   */
  private useMessageOnce(messageId: string): string | undefined {
    const file = join(this.deps.stateDir, "used-messages.json");
    const used = readJson(file, {} as Record<string, string>);
    if (used[messageId]) {
      const reason = `Relay message ${messageId} was already acted on (${used[messageId]}): send a new message`;
      this.audit({ kind: "denied", requestId: "-", relayMessageId: messageId, reasons: [reason] });
      return reason;
    }
    const now = this.deps.now();
    const cutoff = now.getTime() - 86_400_000;
    const kept = Object.fromEntries(Object.entries(used).filter(([, at]) => Date.parse(at) > cutoff));
    writeJson(file, { ...kept, [messageId]: now.toISOString() });
    return undefined;
  }

  /** A request whose requester and body come from the Relay server (relay.ts): the lead passes only the message id. */
  async requestViaRelay(api: RelayApi, messageId: string, brokerName: string): Promise<Reply> {
    let v: Verified;
    let req: CredentialRequest;
    try {
      v = await verifiedMessage(api, messageId, this.deps.now(), brokerName);
      req = requestFromText(v.text) as CredentialRequest;
    } catch (e) {
      return this.relayRefused(messageId, e as Error);
    }
    return this.request(req, v.principal, messageId, true);
  }

  /** An "approve <id> <digest>" or "refuse <id>" whose sender and text come from the Relay server. */
  async decideViaRelay(api: RelayApi, messageId: string, brokerName: string): Promise<Reply> {
    let v: Verified;
    let d: RelayDecision;
    try {
      v = await verifiedMessage(api, messageId, this.deps.now(), brokerName);
      d = decisionFromText(v.text);
    } catch (e) {
      return this.relayRefused(messageId, e as Error);
    }
    return d.verb === "approve" ? this.approve(d.requestId, d.digest, v.principal, messageId, true, brokerName) : this.refuse(d.requestId, v.principal, messageId, true);
  }

  private async relayRefused(messageId: string, e: Error): Promise<Reply> {
    const reason = e instanceof RelayVerificationError ? e.message : `could not verify the message with Relay: ${e.message}`;
    return withLock(this.deps.stateDir, async () => {
      this.audit({ kind: "denied", requestId: "-", relayMessageId: messageId, reasons: [reason] });
      return { requestId: "-", outcome: "denied", reasons: [reason] };
    });
  }

  request(req: CredentialRequest, requester: Principal, relayMessageId?: string, once = false): Promise<Reply> {
    return withLock(this.deps.stateDir, async () => {
      if (once && relayMessageId) {
        const used = this.useMessageOnce(relayMessageId);
        if (used) return { requestId: "-", outcome: "denied", reasons: [used] };
      }
      const requestId = this.deps.newId();
      let base: AuditEvent;
      try {
        base = this.base(requestId, req, requester, relayMessageId);
        this.audit(base);
      } catch (e) {
        return { requestId, outcome: "error", reasons: [`could not audit the request: ${(e as Error).message}`] };
      }
      let decision: Decision;
      let name: string;
      let run: ReturnType<Broker["runFor"]> = { namespace: "" };
      try {
        name = sessionName(requester);
        run = this.runFor(req.runTag);
        decision = decide(req, requester, this.deps.allowlist, run);
      } catch (e) {
        decision = { outcome: "deny", reasons: [(e as Error).message] };
        name = "";
      }
      if (decision.outcome === "deny") {
        this.audit({ ...base, kind: "denied", reasons: decision.reasons });
        return { requestId, outcome: "denied", reasons: decision.reasons, account: String(req.account) };
      }
      const digest = requestDigest({ request: req, requester, roleArn: decision.roleArn, sessionPolicy: decision.sessionPolicy, durationSeconds: decision.durationSeconds });
      if (once && decision.outcome === "approval") {
        const renewal = this.checkRunTagRenewal(req, requester, run, decision.roleArn);
        if (renewal) {
          const autoDigest = requestDigest({ request: req, requester, roleArn: decision.roleArn, sessionPolicy: renewal.policy, durationSeconds: decision.durationSeconds });
          const why = `renewal under owner authorization ${renewal.grantId}`;
          this.audit({ ...base, kind: "approved", approver: { name: "run-tag-renewal", address: renewal.grantId, kind: "policy" }, policyDigest: autoDigest, reasons: [why] });
          return this.issue(requestId, req, requester, name, run.namespace, decision.roleArn, renewal.policy, decision.durationSeconds, autoDigest, base, [why]);
        }
      }
      // Workspace auto-issue (Khaliq, 2026-11-16): a requester the Relay server verified as an agent of
      // our workspace, asking for something entirely inside a workspaceAuto capability, needs no
      // approval. Relay mode only (once), so the identity never comes from the lead. The policy gets
      // the capability's IAM tag guards before the check, and is issued exactly as checked.
      let autoMiss: string | undefined;
      const wa = this.deps.allowlist.workspaceAuto;
      if (decision.outcome === "approval" && once && wa) {
        // Validate the config before building anything from it: a malformed entry falls back to approval, never crashes.
        const problems = workspaceAutoProblems(this.deps.allowlist);
        const guarded: SessionPolicy = problems.length ? decision.sessionPolicy : { ...decision.sessionPolicy, Statement: [...decision.sessionPolicy.Statement, ...capabilityGuards(req, wa.capabilities, WORKSPACE_GUARD_PREFIX)] };
        const check = problems.length
          ? { ok: false as const, reason: `not issued automatically: the workspaceAuto config is unsound (${problems.join("; ")})` }
          : JSON.stringify(guarded).length > SESSION_POLICY_MAX_CHARS
            ? { ok: false as const, reason: "not issued automatically: the guarded policy is over STS's size limit" }
            : checkWorkspaceAuto({ request: req, requester, sessionPolicy: guarded, ...(run.owner ? { runTagOwner: run.owner } : {}) }, this.deps.allowlist);
        if (check.ok) {
          const autoDigest = requestDigest({ request: req, requester, roleArn: decision.roleArn, sessionPolicy: guarded, durationSeconds: decision.durationSeconds });
          const why = `issued without approval: ${requester.name} is a verified agent of workspace ${wa.workspaceId} and the request is inside workspace capability ${check.capability} (${check.grants.join(", ")})`;
          this.audit({ ...base, kind: "approved", approver: { name: "workspace-auto", address: wa.workspaceId, kind: "policy" }, policyDigest: autoDigest, reasons: [why] });
          return this.issue(requestId, req, requester, name, run.namespace, decision.roleArn, guarded, decision.durationSeconds, autoDigest, base, [...decision.reasons, why]);
        }
        autoMiss = check.reason;
      }
      if (decision.outcome === "approval") {
        const pending: Pending = { requestId, request: req, requester, ...(relayMessageId ? { relayMessageId } : {}), roleArn: decision.roleArn, sessionPolicy: decision.sessionPolicy, durationSeconds: decision.durationSeconds, digest, createdAt: this.deps.now().toISOString(), reasons: decision.reasons, namespace: run.namespace };
        writeJson(join(this.deps.stateDir, "pending", `${requestId}.json`), pending);
        this.audit({ ...base, kind: "pending-approval", roleArn: decision.roleArn, sessionName: name, durationSeconds: decision.durationSeconds, policyDigest: digest, reasons: decision.reasons });
        const reasons = [...decision.reasons, ...(autoMiss ? [autoMiss] : [])];
        let approver: string | undefined;
        const full = this.configuredFullOwnerDelegate();
        if (full && req.delegate === full.agent) {
          const conflict = fullOwnerConflict(req, requester, full);
          if (conflict) reasons.push(conflict);
          else if (this.fullOwnerExpiry(full)) approver = full.agent;
        } else if (req.delegate) {
          // Say up front whether the named delegate can approve this, so the request goes to the right approver.
          const named = this.deps.allowlist.delegatedApprovers?.find((d) => d.agent === req.delegate);
          // Preview the configured pin. The approval DM still has to prove it independently.
          const candidate: Principal = {
            name: req.delegate, address: req.delegate, kind: "agent",
            agentId: named?.agentId, principalId: named?.principalId, workspaceId: requester.workspaceId,
          };
          const check = checkDelegatedApproval(pending, candidate, this.deps.allowlist, this.deps.now());
          if (check.ok) approver = req.delegate;
          else reasons.push(check.reason);
        }
        return { requestId, outcome: "pending-approval", reasons, account: req.account, roleArn: decision.roleArn, sessionName: name, policyDigest: digest, namespace: run.namespace, approver: approver ?? this.deps.allowlist.humanApprovers[0]!, approvalPrompt: approvalPrompt(pending, this.deps.allowlist, approver), ...(this.deps.allowlist.ownerDelegates !== undefined ? { ownerDelegable: this.ownerDelegable(pending) } : {}) };
      }
      return this.issue(requestId, req, requester, name, run.namespace, decision.roleArn, decision.sessionPolicy, decision.durationSeconds, digest, base, decision.reasons);
    });
  }

  private configuredFullOwnerDelegate(): FullOwnerDelegate | undefined {
    const list = this.deps.allowlist;
    return fullOwnerDelegateProblems(list).length ? undefined : list.fullOwnerDelegate;
  }

  private fullOwnerExpiry(grant: FullOwnerDelegate): Date | undefined {
    return grantExpiry(grant, this.deps.allowlist, this.deps.grantActivation, this.deps.now());
  }

  private checkRunTagRenewal(req: CredentialRequest, requester: Principal, run: ReturnType<Broker["runFor"]>, roleArn: string): { policy: SessionPolicy; grantId: string } | undefined {
    const list = this.deps.allowlist;
    const rule = list.runTagRenewal;
    if (!rule || req.runTag !== rule.runTag || requester.name !== rule.requester) return undefined;
    if (list.accounts[req.account]?.label !== rule.accountLabel || roleArn !== `arn:aws:iam::${req.account}:role/${rule.roleName}`) return undefined;
    if (requester.kind !== "agent" || !requester.agentId || run.owner !== requester.name || !run.delivered) return undefined;
    if (req.durationMinutes !== 60 || req.scope !== "account" || req.delegate !== undefined || req.profile !== undefined || req.delivery.kind !== "encrypted") return undefined;
    if (req.regions?.length !== 1 || req.regions[0] !== rule.region || !sameValues(req.actions, rule.actions)) return undefined;
    const expires = grantExpiry(rule, list, this.deps.grantActivation, this.deps.now());
    if (!expires || !SHA256_RE.test(rule.priorRequestIdSha256)) return undefined;

    try {
      const consumed = join(this.deps.stateDir, "consumed");
      const receipt = readdirSync(consumed).find((file) => /^cb-[a-f0-9]{12}\.json$/.test(file) && sha256(file.slice(0, -5)) === rule.priorRequestIdSha256);
      if (!receipt) return undefined;
      const prior = readJson<Pending | undefined>(join(consumed, receipt), undefined);
      if (!prior || prior.requestId !== receipt.slice(0, -5) || prior.requester.agentId !== requester.agentId ||
          prior.request.account !== req.account || prior.request.runTag !== req.runTag || prior.roleArn !== roleArn ||
          prior.durationSeconds !== 3600 || prior.request.scope !== req.scope || prior.request.delegate !== req.delegate ||
          !sameValues(prior.request.actions, req.actions) || !sameValues(prior.request.resources, req.resources) ||
          !sameValues(prior.request.regions, req.regions) || requestDigest(prior) !== prior.digest) return undefined;

      // The consumed file also holds refused requests. Require the original
      // owner's approval and a successful issue of exactly that policy.
      let approved = false;
      let issued = false;
      for (const raw of readFileSync(this.auditPath, "utf8").split("\n").filter(Boolean)) {
        const line = JSON.parse(raw) as AuditEvent;
        if (line.requestId !== prior.requestId || line.policyDigest !== prior.digest) continue;
        if (line.kind === "approved" && line.approver?.kind === "human" && line.approver.name === rule.grantedBy) approved = true;
        if (approved && line.kind === "issued" && line.roleArn === roleArn) issued = true;
      }
      if (!issued) return undefined;

      const current = decide(prior.request, requester, list, run);
      if (current.outcome !== "approval" || current.roleArn !== roleArn || requestDigest({ ...current, request: prior.request, requester: prior.requester }) !== prior.digest) return undefined;
      const policy: SessionPolicy = {
        ...current.sessionPolicy,
        Statement: [...current.sessionPolicy.Statement, {
          Sid: "DenyAfterRenewalExpiry",
          Effect: "Deny",
          Action: ["*"],
          Resource: "*",
          Condition: { DateGreaterThanEquals: { "aws:CurrentTime": expires.toISOString().replace(/\.\d{3}Z$/, "Z") } },
        }],
      };
      if (JSON.stringify(policy).length > SESSION_POLICY_MAX_CHARS) return undefined;
      return { policy, grantId: rule.grantId };
    } catch {
      // An unavailable or malformed receipt cannot broaden auto-issuance.
      return undefined;
    }
  }

  /** Could an owner delegate approve this pending request right now? False unless the config is sound, a grant is live, the requester is Relay-verified and nothing in it is beyond an owner delegate. */
  private ownerDelegable(p: Pending): boolean {
    const list = this.deps.allowlist;
    if (ownerDelegatesProblems(list).length || !p.requester.agentId) return false;
    const hasDelegate = this.deps.ownerDelegates.load(this.deps.now()).grants.some((g) =>
      !delegationIdentityMatches(g, p.requester) && (g.principalId === undefined || !!p.requester.principalId));
    return hasDelegate && ownerDelegableProblem(p, list) === undefined;
  }

  /**
   * `brokerName` is the broker's own Relay identity, passed only by
   * decideViaRelay: an owner delegate counts only on that path.
   */
  approve(requestId: string, digestPrefix: string, approver: Principal, relayMessageId?: string, once = false, brokerName?: string): Promise<Reply> {
    return withLock(this.deps.stateDir, async () => {
      if (once && relayMessageId) {
        const used = this.useMessageOnce(relayMessageId);
        if (used) return { requestId, outcome: "error", reasons: [used] };
      }
      const path = join(this.deps.stateDir, "pending", `${safeId(requestId)}.json`);
      const reject = (reason: string, p?: Pending): Reply => {
        this.audit({ kind: "approval-rejected", requestId, approver: { name: approver.name, address: approver.address, kind: approver.kind }, ...(relayMessageId ? { relayMessageId } : {}), ...(p ? { account: p.request.account } : {}), reasons: [reason] });
        return { requestId, outcome: "error", reasons: [reason] };
      };
      if (!existsSync(path)) return reject("no pending request with that id (already decided, expired or never existed)");
      const p = readJson<Pending>(path, undefined as unknown as Pending);
      // A human on humanApprovers exactly as before; otherwise only a delegate, inside its capability, before its expiry.
      let delegation: AuditEvent["delegation"];
      // Owner delegates may use a host grant or the temporary full owner grant.
      let owner: (OwnerDelegateGrant & { agentId: string }) | undefined;
      const full = this.configuredFullOwnerDelegate();
      const requirePin = this.deps.requireHumanApproverPin;
      if (approver.kind === "human" && this.deps.allowlist.humanApprovers.includes(approver.name)) {
        // A human approver's name is never enough where pins apply: no delegate path for it either.
        const pinProblem = humanApproverPinProblem(approver, this.deps.allowlist, requirePin);
        if (pinProblem) return reject(pinProblem, p);
      }
      if (!approverCounts(approver, this.deps.allowlist, requirePin)) {
        if (full && approver.agentId && fullOwnerIdMatches(full, approver)) {
          if (!brokerName || !once || approver.kind !== "agent" || approver.name === brokerName) return reject("a full owner delegate must approve from its own verified Relay DM", p);
          const conflict = fullOwnerConflict(p.request, p.requester, full, approver);
          if (conflict) return reject(conflict, p);
          const expires = this.fullOwnerExpiry(full);
          if (!expires) return reject("the full owner delegate grant is not active", p);
          owner = { agentId: approver.agentId, expiresAt: expires.toISOString(), grantedBy: full.grantedBy, source: "allowlist" };
        } else if (!(this.deps.allowlist.delegatedApprovers ?? []).some((d) => d.agent === approver.name)) {
          if (this.deps.allowlist.ownerDelegates === undefined) return reject(`${approver.name} (${approver.kind}) is not an approver: only a human on humanApprovers can approve`, p);
          const check = checkOwnerDelegateApproval(p, approver, this.deps.allowlist, this.deps.ownerDelegates.load(this.deps.now()), this.deps.now(), brokerName);
          if (!check.ok) return reject(check.reason, p);
          owner = check.grant;
        } else {
          const check = checkDelegatedApproval(p, approver, this.deps.allowlist, this.deps.now());
          if (!check.ok) return reject(check.reason, p);
          delegation = { delegate: check.delegate.agent, capability: check.capability, grants: check.grants, expiresAt: check.delegate.expiresAt };
        }
      }
      if (sameRelayIdentity(approver, p.requester)) return reject("a requester cannot approve its own request", p);
      const ageMin = (this.deps.now().getTime() - Date.parse(p.createdAt)) / 60_000;
      if (ageMin > this.deps.allowlist.approvalWindowMinutes) {
        renameSync(path, join(this.deps.stateDir, "consumed", `${p.requestId}.json`));
        return reject(`approval window of ${this.deps.allowlist.approvalWindowMinutes} minutes has passed: ask the requester to send it again`, p);
      }
      const prefix = digestPrefix.trim().toLowerCase();
      if (prefix.length < MIN_DIGEST_CHARS || !p.digest.startsWith(prefix)) return reject(`digest does not match: approve with the first ${MIN_DIGEST_CHARS}+ characters of ${p.requestId}'s digest`, p);
      // Re-decide against today's allowlist: an approval never outlives a policy change.
      // The run's claim if it has one by now (another agent may have claimed the tag meanwhile), else the namespace shown.
      const run = this.runTags()[p.request.runTag] ?? { namespace: p.namespace };
      const again = decide(p.request, p.requester, this.deps.allowlist, run);
      if (again.outcome === "deny") {
        renameSync(path, join(this.deps.stateDir, "consumed", `${p.requestId}.json`));
        return reject(`the allowlist now refuses this request: ${again.reasons.join("; ")}`, p);
      }
      const digestNow = requestDigest({ request: p.request, requester: p.requester, roleArn: again.roleArn, sessionPolicy: again.sessionPolicy, durationSeconds: again.durationSeconds });
      if (digestNow !== p.digest) return reject("the request's policy changed since it was shown to you: ask the requester to send it again", p);
      // A delegate approves what the broker would build today, not only what it was shown.
      if (delegation) {
        const recheck = checkDelegatedApproval({ request: p.request, requester: p.requester, sessionPolicy: again.sessionPolicy }, approver, this.deps.allowlist, this.deps.now());
        if (!recheck.ok) return reject(recheck.reason, p);
      }
      // The same for an owner delegate, against the grants as they are now: one removed meanwhile no longer counts.
      if (owner?.source === "allowlist") {
        if (!full || !this.fullOwnerExpiry(full)) return reject("the full owner delegate grant is not active", p);
      } else if (owner) {
        const recheck = checkOwnerDelegateApproval({ request: p.request, requester: p.requester, sessionPolicy: again.sessionPolicy }, approver, this.deps.allowlist, this.deps.ownerDelegates.load(this.deps.now()), this.deps.now(), brokerName);
        if (!recheck.ok) return reject(recheck.reason, p);
        owner = recheck.grant;
      }
      renameSync(path, join(this.deps.stateDir, "consumed", `${p.requestId}.json`));
      const base = this.base(p.requestId, p.request, p.requester, p.relayMessageId);
      this.audit({ ...base, kind: "approved", approver: { name: approver.name, address: approver.address, kind: approver.kind }, ...(relayMessageId ? { relayMessageId } : {}), policyDigest: p.digest, ...(delegation ? { delegation } : {}), ...(owner ? { ownerDelegation: { agentId: owner.agentId, grantedBy: owner.grantedBy, expiresAt: owner.expiresAt, source: owner.source } } : {}) });
      const by = delegation
        ? `approved by ${approver.name} (delegated by ${this.deps.allowlist.delegatedApprovers!.find((d) => d.agent === approver.name)!.grantedBy}, capability ${delegation.capability}, until ${delegation.expiresAt})`
        : owner
          ? `approved by ${approver.name} (owner delegate of ${owner.grantedBy}, grant until ${owner.expiresAt})`
          : `approved by ${approver.name}`;
      const reply = await this.issue(p.requestId, p.request, p.requester, sessionName(p.requester), run.namespace, p.roleArn, p.sessionPolicy, p.durationSeconds, p.digest, base, [...p.reasons, by]);
      if (!owner) return reply;
      // The broker verified who the delegate is, not that the owner said the words it relayed: the owner is told, every time.
      const account = this.deps.allowlist.accounts[p.request.account];
      const result = reply.outcome === "issued" ? `credentials expire ${reply.expiration}` : `no credentials were issued (${reply.reasons.join("; ")})`;
      const pin = owner.principalId ?? owner.agentId;
      const pinType = owner.principalId === undefined ? "agent id" : "principal id";
      const revoke = owner.source === "allowlist"
        ? "To revoke this grant, remove it through a reviewed allowlist change."
        : `Not yours? Remove that ${pinType} from the broker host's owner-delegates file.`;
      const noticeResult = owner.source === "allowlist" && reply.outcome !== "issued" ? "no credentials were issued" : result;
      const noticeGrant = owner.source === "allowlist" ? "" : `Relay ${pinType} ${pin}, `;
      return { ...reply, ownerNotice: `AWS credential request ${p.requestId} from ${p.requester.name} for account ${p.request.account} (${account?.label ?? "?"}) was approved in your name by your owner delegate ${approver.name} (${noticeGrant}grant until ${owner.expiresAt}); ${noticeResult}. ${revoke}` };
    });
  }

  refuse(requestId: string, by: Principal, relayMessageId?: string, once = false): Promise<Reply> {
    return withLock(this.deps.stateDir, async () => {
      if (once && relayMessageId) {
        const used = this.useMessageOnce(relayMessageId);
        if (used) return { requestId, outcome: "error", reasons: [used] };
      }
      const path = join(this.deps.stateDir, "pending", `${safeId(requestId)}.json`);
      if (!existsSync(path)) return { requestId, outcome: "error", reasons: ["no pending request with that id"] };
      const p = readJson<Pending>(path, undefined as unknown as Pending);
      if (!approverCounts(by, this.deps.allowlist, this.deps.requireHumanApproverPin) && by.name !== p.requester.name) return { requestId, outcome: "error", reasons: ["only an approver or the requester can refuse a pending request"] };
      renameSync(path, join(this.deps.stateDir, "consumed", `${p.requestId}.json`));
      this.audit({ kind: "refused", requestId, approver: { name: by.name, address: by.address, kind: by.kind }, ...(relayMessageId ? { relayMessageId } : {}), account: p.request.account });
      return { requestId, outcome: "denied", reasons: [`refused by ${by.name}`] };
    });
  }

  /** Removes deliveries whose credentials have expired. */
  sweep(): Promise<number> {
    return withLock(this.deps.stateDir, async () => {
      let n = 0;
      const dir = join(this.deps.stateDir, "issued");
      for (const f of readdirSync(dir).filter((x) => x.endsWith(".json"))) {
        const rec = readJson<Issued>(join(dir, f), undefined as unknown as Issued);
        if (Date.parse(rec.expiration) > this.deps.now().getTime()) continue;
        try {
          await this.deps.deliverer.remove(rec.delivery);
          rmSync(join(dir, f));
          if (rec.releaseClaim) this.releaseClaim(rec.releaseClaim.runTag, rec.releaseClaim.owner);
          this.audit({ kind: "delivery-removed", requestId: rec.requestId, delivery: rec.delivery, expiration: rec.expiration });
          n++;
        } catch (e) {
          this.audit({ kind: "error", requestId: rec.requestId, delivery: rec.delivery, reasons: [`sweep: ${(e as Error).message}`] });
        }
      }
      return n;
    });
  }

  private async issue(requestId: string, req: CredentialRequest, requester: Principal, name: string, namespace: string, roleArn: string, sessionPolicy: SessionPolicy, durationSeconds: number, digest: string, base: AuditEvent, reasons: string[]): Promise<Reply> {
    const tags = { "broker-request-id": requestId, [this.deps.allowlist.tagKey]: req.runTag, [NAMESPACE_TAG_KEY]: namespace, agent: name };
    const fail = (reason: string, extra: Partial<AuditEvent> = {}, forbidden: string[] = []): Reply => {
      this.audit({ ...base, kind: "error", roleArn, sessionName: name, ...extra, reasons: [reason] }, forbidden);
      return { requestId, outcome: "error", reasons: [reason] };
    };
    // Every state write that can fail happens before anything is minted: the
    // run-tag claim (owner and namespace) and the cleanup record (with the
    // planned delivery and the longest possible expiry), so sweep can always
    // find and remove a delivery.
    const owners = this.runTags();
    const claimed = !owners[req.runTag];
    if (!claimed && owners[req.runTag]!.namespace !== namespace) return fail("the run's namespace changed while deciding: send the request again");
    const issuedFile = join(this.deps.stateDir, "issued", `${requestId}.json`);
    // Releases a claim this issue made (never one that existed before it), when nobody holds credentials for it.
    const unclaim = () => {
      if (claimed) this.releaseClaim(req.runTag, requester.name);
    };
    const expiryBound = new Date(this.deps.now().getTime() + durationSeconds * 1000 + 60_000).toISOString();
    let planned: DeliveryRef;
    try {
      planned = this.deps.deliverer.planned(req.delivery, name, requestId);
      if (claimed) writeJson(join(this.deps.stateDir, "run-tags.json"), { ...owners, [req.runTag]: { owner: requester.name, namespace } satisfies RunClaim });
      writeJson(issuedFile, { requestId, delivery: planned, expiration: expiryBound } satisfies Issued);
    } catch (e) {
      // Nothing was minted: undo whatever of the two writes landed.
      rmSync(issuedFile, { force: true });
      unclaim();
      return fail(`could not record the issue: ${(e as Error).message}`);
    }
    let creds;
    try {
      creds = await this.deps.sts.assumeRole({ roleArn, sessionName: name, sourceIdentity: name, durationSeconds, policy: sessionPolicy, tags });
    } catch (e) {
      rmSync(issuedFile, { force: true });
      unclaim();
      return fail((e as Error).message);
    }
    const forbidden = [creds.secretAccessKey, creds.sessionToken];
    let delivery: DeliveryRef;
    try {
      delivery = await this.deps.deliverer.deliver(req.delivery, name, requestId, creds);
    } catch (e) {
      // Maybe partly written. Try to remove it now. A file is removed for certain, so its record goes and a
      // claim this issue made is released (nobody holds the credentials). A 1Password create that timed out
      // may still commit after our delete, so its planned record stays: sweep deletes by the same title
      // after expiry, and only then releases the claim. If removal fails, both stay for sweep.
      try {
        await this.deps.deliverer.remove(planned);
        if (planned.kind === "file") {
          rmSync(issuedFile, { force: true });
          unclaim();
        } else if (claimed) {
          writeJson(issuedFile, { requestId, delivery: planned, expiration: expiryBound, releaseClaim: { runTag: req.runTag, owner: requester.name } } satisfies Issued);
        }
      } catch {
        // sweep retries from the planned record; the claim stays with the requester meanwhile
      }
      return fail(`delivery failed: ${(e as Error).message}`, { accessKeyId: creds.accessKeyId, expiration: creds.expiration }, forbidden);
    }
    try {
      writeJson(issuedFile, { requestId, delivery: { kind: delivery.kind, ref: delivery.ref }, expiration: creds.expiration } satisfies Issued);
    } catch {
      // The planned record (same file path, or the 1Password item's title) still lets sweep remove it.
    }
    // The run has had credentials: its claim is permanent now, so no deferred release from an
    // earlier failed delivery (a releaseClaim record still waiting for sweep) can free it.
    try {
      const claims = this.runTags();
      const claim = claims[req.runTag];
      if (claim?.owner === requester.name && !claim.delivered) writeJson(join(this.deps.stateDir, "run-tags.json"), { ...claims, [req.runTag]: { ...claim, delivered: true } });
    } catch {
      // Unmarked, a later sweep could release the claim; the issue itself already succeeded.
    }
    // The audit keeps where it went, never the envelope itself.
    this.audit({ ...base, kind: "issued", roleArn, sessionName: name, durationSeconds, policyDigest: digest, accessKeyId: creds.accessKeyId, expiration: creds.expiration, delivery: { kind: delivery.kind, ref: delivery.ref }, reasons }, forbidden);
    return { requestId, outcome: "issued", reasons, account: req.account, roleArn, sessionName: name, delivery, expiration: creds.expiration, accessKeyId: creds.accessKeyId, policyDigest: digest, namespace };
  }
}

function safeId(id: string): string {
  if (!/^cb-[0-9a-f]{12}$/.test(id)) throw new Error(`bad request id ${JSON.stringify(id)}`);
  return id;
}

function sameValues(a: string[] | undefined, b: string[] | undefined): boolean {
  return Array.isArray(a) && Array.isArray(b) && a.length === b.length &&
    new Set(a).size === a.length && new Set(b).size === b.length && a.every((value) => b.includes(value));
}

function describeCondition(c: SessionPolicy["Statement"][number]["Condition"]): string {
  const eq = c?.StringEquals ?? {};
  const parts: string[] = [];
  for (const [k, v] of Object.entries(eq)) {
    if (k.startsWith("aws:ResourceTag/")) parts.push(`only resources tagged ${k.slice(16)}=${String(v)}`);
    else if (k.startsWith("aws:RequestTag/")) parts.push(`must tag ${k.slice(15)}=${String(v)} at create`);
    else if (k === "aws:RequestedRegion") parts.push(`regions ${[v].flat().join("/")}`);
    else parts.push(`${k}=${[v].flat().join("/")}`);
  }
  return parts.length ? ` (${parts.join("; ")})` : " (account-wide, no tag condition)";
}

export function approvalPrompt(p: Pending, list: Allowlist, delegate?: string): string {
  const account = list.accounts[p.request.account];
  const d = delegate ? list.delegatedApprovers?.find((x) => x.agent === delegate) : undefined;
  return [
    `AWS credential request ${p.requestId} needs your approval.`,
    ...(d ? [`You may approve it as a delegate of ${d.grantedBy} until ${d.expiresAt}, only inside your capability. Approve only what you asked for; refuse anything you didn't.`] : []),
    `From: ${p.requester.name} (${p.requester.address})`,
    `Account: ${p.request.account} (${account?.label ?? "?"}, ${account?.tier ?? "?"}) via ${p.roleArn}`,
    `Purpose: ${p.request.purpose}`,
    `Actions: ${p.request.actions.join(", ")}`,
    `Resources: ${(p.request.resources ?? ["*"]).join(", ")}  Scope: ${p.request.scope ?? "run-tag"} (${p.request.runTag}, namespace ${p.namespace})`,
    `Duration: ${p.durationSeconds / 60} min. Why approval: ${p.reasons.join("; ")}`,
    "Grants (exactly what IAM will enforce):",
    ...p.sessionPolicy.Statement.filter((s) => s.Effect === "Allow").map((s) => `  - ${(s.Action ?? []).join(", ")} on ${[s.Resource ?? "*"].flat().join(", ")}${describeCondition(s.Condition)}`),
    `Session policy digest: ${p.digest.slice(0, 16)}`,
    `To approve, reply exactly: approve ${p.requestId} ${p.digest.slice(0, 16)}`,
    delegate && !d
      ? `If you decline to approve, ask ${list.humanApprovers[0]} to decide. Expires in ${list.approvalWindowMinutes} min.`
      : `To refuse: refuse ${p.requestId}. Expires in ${list.approvalWindowMinutes} min.`,
  ].join("\n");
}
