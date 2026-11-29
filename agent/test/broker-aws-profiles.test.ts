/** Infra owns example/runtime configuration and IAM provisioning. Broker
 * authorization and credential protocol tests live with the shared engine.
 */
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { test } from "node:test";

const read = (path: string) => readFileSync(new URL(path, import.meta.url), "utf8");
const profiles = JSON.parse(read("../broker/aws-profiles.example.json")) as Record<string, string>;
const policy = JSON.parse(read("../broker/terraform/profile-accounts/tests/fixtures/allowlist.json")) as {
  accounts: Record<string, { tier: string; roles: { scoped?: string; elevated?: string } }>;
};

test("public profile examples use synthetic accounts and exclude lease issuance from native policy", () => {
  assert.deepEqual(profiles, { broker: "100000000001", tooling: "100000000002", management: "100000000003", jobs: "100000000004", production: "100000000005", lease: "100000000006" });
  for (const account of Object.values(profiles)) assert.match(account, /^10000000000[1-8]$/);
  for (const name of ["broker", "tooling", "management", "jobs", "production"] as const) assert.ok(policy.accounts[profiles[name]!], name);
  assert.equal(policy.accounts[profiles.lease!], undefined, "a lease account has no native target or fallback");
  for (const name of ["tooling", "management"] as const) {
    assert.equal(policy.accounts[profiles[name]!]!.tier, "prod");
    assert.equal(policy.accounts[profiles[name]!]!.roles.elevated, `arn:aws:iam::${profiles[name]}:role/agent-broker-profile-read`);
  }
  assert.equal(existsSync(new URL("../broker/aws-profiles.json", import.meta.url)), false, "no live inventory is packaged");
});

test("provisioning reads explicitly supplied private inputs instead of extending the legacy baseline", () => {
  const main = read("../broker/terraform/profile-accounts/main.tf");
  const variables = read("../broker/terraform/profile-accounts/variables.tf");
  assert.match(main, /jsondecode\(file\(var\.profile_inventory_path\)\)/);
  assert.match(main, /jsondecode\(file\(var\.allowlist_path\)\)\.accounts/);
  assert.doesNotMatch(main, /file\("\$\{path\.module\}\/\.\.\/\.\.\/(?:allowlist|aws-profiles)\.json"\)/);
  for (const name of ["profile_inventory_path", "allowlist_path", "broker_profile", "tooling_profile", "management_profile", "sessions_profile"]) assert.match(variables, new RegExp(`variable "${name}"`));
  const legacy = JSON.parse(read("../broker/allowlist.json")) as typeof policy;
  assert.equal(Object.keys(legacy.accounts).length, 5, "retain the pre-existing committed baseline only");
  assert.ok(Object.values(legacy.accounts).every((account) => !account.roles.elevated?.endsWith("/agent-broker-profile-read")), "additional read grants belong in private runtime inputs");
});

test("backend example grants only its exact state, lock and listing prefixes", () => {
  const example = JSON.parse(read("../broker/terraform/profile-accounts/backend-policy.example.json")) as {
    Statement: { Sid: string; Action: string | string[]; Resource: string; Condition?: { StringEquals: { "s3:prefix": string[] } } }[];
  };
  const by = (sid: string) => example.Statement.find((statement) => statement.Sid === sid)!;
  assert.deepEqual(by("ReadWriteThisStateObject").Action, ["s3:GetObject", "s3:PutObject"]);
  assert.equal(by("ReadWriteThisStateObject").Resource, "arn:aws:s3:::example-broker-state/aws-cred-broker/profile-accounts.tfstate");
  assert.deepEqual(by("ManageOnlyThisLockObject").Action, ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]);
  assert.equal(by("ManageOnlyThisLockObject").Resource, `${by("ReadWriteThisStateObject").Resource}.tflock`);
  assert.deepEqual(by("ListOnlyThisRootsStatePrefixes").Condition!.StringEquals["s3:prefix"], ["aws-cred-broker/profile-accounts.tfstate", "profile-accounts-workspaces/"]);
  assert.equal(JSON.stringify(example).includes("*"), false, "no wildcard state or bucket grant");
});
