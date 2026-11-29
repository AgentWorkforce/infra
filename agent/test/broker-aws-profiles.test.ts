import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { test } from "node:test";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Broker } from "../broker/src/broker.ts";
import { defaultDeliverer } from "../broker/src/deliver.ts";
import { pippenLeaseSupport } from "../broker/src/pippen.ts";
import { checkWorkspaceAuto, decide, type Allowlist, type CredentialRequest, type Principal } from "../broker/src/policy.ts";

const list = JSON.parse(readFileSync(new URL("../broker/allowlist.json", import.meta.url), "utf8")) as Allowlist;
const profiles = JSON.parse(readFileSync(new URL("../broker/aws-profiles.json", import.meta.url), "utf8")) as Record<string, string>;
const requester: Principal = { name: "profile-test", address: "profile-test@node", kind: "agent", agentId: "profile-agent-id", workspaceId: list.workspaceAuto!.workspaceId };
const added = ["pippen-tooling", "pippen-mgmt"];

function request(account: string): CredentialRequest {
  return { account, purpose: "Read regional inventory for the assigned investigation", actions: ["ec2:DescribeRegions"], durationMinutes: 30, runTag: "profile-test", scope: "account", regions: ["us-west-2"], delivery: { kind: "file" } };
}

test("every configured local profile is inventoried with an explicit native or Pippen route", () => {
  assert.deepEqual(profiles, { "sessions-dev": "500268966557", "pippen-tooling": "537987988201", "pippen-mgmt": "904260146565", "sessions-prod": "941433935742", "agentrelay-prod": "786098391924", "aa-sbx": "380254366376" });
  for (const [profile, account] of Object.entries(profiles)) {
    if (profile === "aa-sbx") {
      assert.equal(pippenLeaseSupport.account, account);
      assert.equal(pippenLeaseSupport.route, "pippen-lease");
      assert.equal(pippenLeaseSupport.nativeBrokerFallback, false);
      assert.equal(list.accounts[account], undefined);
      continue;
    }
    assert.ok(list.accounts[account], account);
    assert.match(list.accounts[account]!.roles.elevated!, new RegExp(`^arn:aws:iam::${account}:role/agent-broker-`));
  }
});

test("Pippen lease account cannot reach native STS or use another profile as fallback", async (t) => {
  const stateDir = mkdtempSync(join(tmpdir(), "pippen-route-"));
  t.after(() => rmSync(stateDir, { recursive: true, force: true }));
  let minted = 0;
  const broker = new Broker({
    allowlist: list, stateDir,
    sts: { assumeRole: async () => { minted++; throw new Error("must never mint"); } },
    deliverer: defaultDeliverer(join(stateDir, "deliveries")),
  });
  for (const profile of [undefined, "pippen-tooling", "edge-dns"]) {
    const reply = await broker.request({ ...request(profiles["aa-sbx"]!), ...(profile ? { profile } : {}) }, requester);
    assert.equal(reply.outcome, "denied");
    assert.equal(reply.delivery, undefined);
  }
  assert.equal(minted, 0);
  assert.ok(!(list.workspaceAuto?.capabilities ?? []).some((capability) => capability.accounts.includes(profiles["aa-sbx"]!)));
});

test("new profiles always require approval and never inherit sandbox or workspace auto grants", () => {
  for (const profile of added) {
    const account = profiles[profile]!;
    const req = request(account);
    const decision = decide(req, requester, list, { namespace: "profile-test-01234567" });
    assert.equal(decision.outcome, "approval", profile);
    if (decision.outcome !== "approval") continue;
    assert.equal(decision.roleArn, `arn:aws:iam::${account}:role/agent-broker-profile-read`);
    assert.equal(decision.durationSeconds, 1800);
    assert.equal(checkWorkspaceAuto({ request: req, requester, sessionPolicy: decision.sessionPolicy }, list).ok, false);
    assert.ok(!(list.workspaceAuto?.capabilities ?? []).some((capability) => capability.accounts.includes(account)));
    assert.ok(!(list.delegatedApprovers ?? []).some((delegate) => delegate.capabilities.some((capability) => capability.accounts.includes(account))));
  }
});

test("new profiles retain duration, region and identity-never-issue restrictions", () => {
  for (const profile of added) {
    const req = request(profiles[profile]!);
    for (const over of [{ durationMinutes: 61 }, { durationMinutes: 14 }, { regions: ["eu-west-1"] }, { actions: ["sts:AssumeRole"] }, { actions: ["organizations:ListAccounts"] }, { actions: ["iam:CreateAccessKey"] }]) {
      assert.equal(decide({ ...req, ...over }, requester, list, { namespace: "profile-test-01234567" }).outcome, "deny", `${profile}: ${JSON.stringify(over)}`);
    }
  }
});

test("existing profile targets keep their previous limited roles", () => {
  assert.equal(list.accounts[profiles["sessions-dev"]!]!.roles.elevated, "arn:aws:iam::500268966557:role/agent-broker-elevated");
  assert.equal(list.accounts[profiles["sessions-prod"]!]!.roles.elevated, "arn:aws:iam::941433935742:role/agent-broker-sessions-read");
  assert.equal(list.accounts[profiles["agentrelay-prod"]!]!.roles.elevated, "arn:aws:iam::786098391924:role/agent-broker-prod-read");
});
