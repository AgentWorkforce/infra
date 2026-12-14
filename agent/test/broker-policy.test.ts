/**
 * The credential broker's policy engine: which requests are refused, issued
 * automatically or held for Khaliq, and the session policy each one gets.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { approvalScope, approverCounts, decide as decideWith, globsIntersect, ownNamedResources, RUN_NAMESPACE_RE, RUN_TAG_RE, sessionName, SESSION_POLICY_MAX_CHARS, TAG_ACTIONS, UNTAG_ACTIONS, type Allowlist, type CredentialRequest, type PolicyStatement, type Principal, type SessionPolicy } from "../broker/src/policy.ts";

const allowlist = JSON.parse(readFileSync(new URL("../broker/allowlist.json", import.meta.url), "utf8")) as Allowlist;
const SANDBOX = "805532413586";
const PROD = "111122223333";
// The shipped allowlist has no prod account yet; tests add a fake one with an approval-tier role.
const withProd: Allowlist = {
  ...allowlist,
  accounts: {
    ...allowlist.accounts,
    [PROD]: { label: "prod-test", tier: "prod", roles: { elevated: `arn:aws:iam::${PROD}:role/agent-broker-elevated` } },
    [SANDBOX]: { ...allowlist.accounts[SANDBOX]!, roles: { ...allowlist.accounts[SANDBOX]!.roles, elevated: `arn:aws:iam::${SANDBOX}:role/agent-broker-sandbox-elevated` } },
  },
};
const SUFFIX = "0a1b2c3d";
// The broker passes the run's claim (owner and namespace); a test's namespace is "<runTag>-0a1b2c3d".
const decide = (r: CredentialRequest, p: Principal, l: Allowlist, owner?: string) => decideWith(r, p, l, { ...(owner ? { owner } : {}), namespace: `${r.runTag}-${SUFFIX}` });
const NS = `terse-mig-42-${SUFFIX}`;
const agent: Principal = { name: "tersemigrationgrok", address: "tersemigrationgrok@linuyc-desktop", kind: "agent" };

interface IamContext {
  action: string;
  resource: string;
  region: string;
  agentTag: string;
  lambdaFunctionArn?: string;
}

const list = (v: string | string[] | undefined): string[] => v === undefined ? [] : Array.isArray(v) ? v : [v];

function iamPatternMatches(pattern: string, value: string, caseInsensitive = false): boolean {
  const source = pattern.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replaceAll("*", ".*");
  return new RegExp(`^${source}$`, caseInsensitive ? "i" : "").test(value);
}

/** Narrow offline IAM intersection evaluator for this regression's StringEquals/StringNotEquals statements. */
function statementMatches(s: PolicyStatement, c: IamContext): boolean {
  const actions = list(s.Action);
  const notActions = list(s.NotAction);
  if (actions.length ? !actions.some((a) => iamPatternMatches(a, c.action, true)) : !notActions.length || notActions.some((a) => iamPatternMatches(a, c.action, true))) return false;
  const resources = list(s.Resource);
  const notResources = list(s.NotResource);
  if (resources.length ? !resources.some((r) => iamPatternMatches(r, c.resource)) : !notResources.length || notResources.some((r) => iamPatternMatches(r, c.resource))) return false;
  const values: Record<string, string | undefined> = {
    "aws:PrincipalTag/agent": c.agentTag,
    "aws:RequestedRegion": c.region,
    "lambda:FunctionArn": c.lambdaFunctionArn,
  };
  for (const [operator, conditions] of Object.entries(s.Condition ?? {})) {
    for (const [key, expected] of Object.entries(conditions)) {
      const actual = values[key];
      if (operator === "StringEquals" && (actual === undefined || !list(expected).includes(actual))) return false;
      if (operator === "StringNotEquals" && actual !== undefined && list(expected).includes(actual)) return false;
      if (operator === "Null" && list(expected).some((v) => v === "true") !== (actual === undefined)) return false;
      if (operator !== "StringEquals" && operator !== "StringNotEquals" && operator !== "Null") throw new Error(`unsupported condition ${operator} in ${s.Sid}`);
    }
  }
  return true;
}

function effectiveAllow(session: SessionPolicy, identity: SessionPolicy, c: IamContext): boolean {
  for (const policy of [session, identity]) {
    if (policy.Statement.some((s) => s.Effect === "Deny" && statementMatches(s, c))) return false;
    if (!policy.Statement.some((s) => s.Effect === "Allow" && statementMatches(s, c))) return false;
  }
  return true;
}

const req = (over: Partial<CredentialRequest> = {}): CredentialRequest => ({
  account: SANDBOX,
  purpose: "migration soak test queue",
  actions: ["sqs:CreateQueue", "sqs:SendMessage", "sqs:DeleteQueue"],
  durationMinutes: 30,
  runTag: "terse-mig-42",
  delivery: { kind: "1password", vault: "agents" },
  ...over,
});

test("the shipped allowlist: auto only in the sandbox, the agent-hosts account approval-only, Khaliq the only approver, 15 to 60 minutes", () => {
  const PROD = Object.keys(allowlist.accounts).find((k) => allowlist.accounts[k]!.label === "agentrelay-prod")!;
  const SESSIONS = Object.keys(allowlist.accounts).find((k) => allowlist.accounts[k]!.label === "sessions-prod")!;
  assert.deepEqual(Object.keys(allowlist.accounts), [SANDBOX, "500268966557", "154551280135", PROD, SESSIONS]);
  assert.deepEqual(Object.values(allowlist.accounts).map((a) => a.label), ["sandbox", "agent-hosts", "agentrelay-dev", "agentrelay-prod", "sessions-prod"]);
  assert.equal(allowlist.accounts[SANDBOX]!.tier, "sandbox");
  assert.equal(allowlist.accounts[SANDBOX]!.roles.scoped, `arn:aws:iam::${SANDBOX}:role/agent-broker-sandbox-scoped`);
  assert.equal(allowlist.accounts[SANDBOX]!.roles.elevated, undefined, "no approval-tier role in the sandbox");
  // The broker's own account (the agent hosts'): no automatic issue at all, only Khaliq-approved sessions.
  const hosts = allowlist.accounts["500268966557"]!;
  assert.equal(hosts.tier, "dev", "a lower environment: no approval hop outside IAM, identity, audit, wildcards and the platform role");
  // platform: the approval-only layered-agents platform apply role (role: "platform" requests only).
  assert.deepEqual(hosts.roles, { elevated: "arn:aws:iam::500268966557:role/agent-broker-elevated", platform: "arn:aws:iam::500268966557:role/agent-broker-layered-platform" });
  // The dev account: approval-tier role only, us-west-2 only (the role itself is read-only, terraform/dev).
  const dev = allowlist.accounts["154551280135"]!;
  assert.equal(dev.tier, "dev");
  assert.deepEqual(dev.regions, ["us-west-2"]);
  assert.deepEqual(dev.roles, { elevated: "arn:aws:iam::154551280135:role/agent-broker-dev-read" });
  // The prod account: approval-tier role only, us-west-2 only; the role itself can describe one cluster and nothing else (terraform/prod).
  const prod = allowlist.accounts[PROD]!;
  assert.equal(prod.tier, "prod");
  assert.deepEqual(prod.regions, ["us-west-2"]);
  assert.deepEqual(prod.roles, { elevated: `arn:aws:iam::${PROD}:role/agent-broker-prod-read` });
  // The sessions account: approval-tier role only, us-east-1 only, and no workspaceAuto capability, so every request there goes to the approver.
  // The role itself can read one Lambda's configuration and its one log group (terraform/sessions).
  const sessions = allowlist.accounts[SESSIONS]!;
  assert.equal(sessions.tier, "prod");
  assert.deepEqual(sessions.regions, ["us-east-1"]);
  assert.deepEqual(sessions.roles, { elevated: `arn:aws:iam::${SESSIONS}:role/agent-broker-sessions-read` });
  assert.ok(!JSON.stringify(allowlist.workspaceAuto ?? {}).includes(SESSIONS), "nothing in the sessions account is issued without approval");
  assert.ok(!JSON.stringify(allowlist.delegatedApprovers ?? []).includes(SESSIONS), "no delegate approves in the sessions account");
  assert.deepEqual(allowlist.humanApprovers, ["khaliq-gant"]);
  assert.deepEqual(allowlist.duration, { minMinutes: 15, maxMinutes: 60, autoMaxMinutes: 60 });
  for (const r of allowlist.autoRules) for (const a of r.actions) {
    assert.ok(!a.includes("*"), `${r.id}: ${a} is literal`);
    assert.ok(!allowlist.neverIssue.some((n) => globsIntersect(a, n)), `${a} is never-issue`);
    assert.ok(!allowlist.approvalOnly.some((n) => globsIntersect(a, n)), `${a} is approval-only`);
  }
});

test("globsIntersect: case-insensitive, wildcards on either side", () => {
  assert.ok(globsIntersect("iam:Create*", "iam:CreateAccessKey"));
  assert.ok(globsIntersect("IAM:createaccesskey", "iam:*"));
  assert.ok(globsIntersect("s*:Get*", "sts:*"));
  assert.ok(!globsIntersect("s3:GetObject", "sts:*"));
  assert.ok(!globsIntersect("sqs:CreateQueue", "iam:*"));
});

test("sandbox, own run tag, allowlisted actions: issued automatically, scoped to the tag and regions", () => {
  const d = decide(req(), agent, allowlist);
  assert.equal(d.outcome, "auto");
  if (d.outcome !== "auto") return;
  assert.equal(d.roleArn, `arn:aws:iam::${SANDBOX}:role/agent-broker-sandbox-scoped`);
  assert.equal(d.durationSeconds, 1800);
  const by = (sid: string) => d.sessionPolicy.Statement.find((s) => s.Sid === sid)!;
  const create = by("SqsCreate");
  assert.deepEqual(create.Action, ["sqs:CreateQueue"]);
  assert.equal(create.Resource, "arn:aws:sqs:*:*:terse-mig-42-0a1b2c3d--*", "creates are named for the run");
  assert.deepEqual(create.Condition, { StringEquals: { "aws:RequestTag/agent-run": "terse-mig-42" } });
  const own = by("OwnRunTagged");
  assert.deepEqual(own.Action, ["sqs:SendMessage", "sqs:DeleteQueue"]);
  assert.equal(own.Condition!.StringEquals!["aws:ResourceTag/agent-run"], "terse-mig-42");
  // Every Allow is tag- or read-scoped; deletes only ever on the run's own tag.
  for (const s of d.sessionPolicy.Statement.filter((x) => x.Effect === "Allow")) {
    const deletes = (s.Action ?? []).filter((a) => /:(Delete|Terminate)/.test(a));
    if (deletes.length) assert.equal(s.Condition?.StringEquals?.["aws:ResourceTag/agent-run"], "terse-mig-42", s.Sid);
  }
  assert.equal(by("DenyForeignRunTagOnCreate").Effect, "Deny");
  assert.deepEqual(by("DenyOutsideRegions").Condition, { StringNotEquals: { "aws:RequestedRegion": ["us-east-1", "us-west-2"] } });
  assert.ok(JSON.stringify(d.sessionPolicy).length <= SESSION_POLICY_MAX_CHARS);
});

test("tagged creates carry their tag-on-create permission, only on resources named for the run", () => {
  const cases: [string, string[], string][] = [
    ["sqs:CreateQueue", ["sqs:TagQueue"], "arn:aws:sqs:*:*:terse-mig-42-0a1b2c3d--*"],
    ["sns:CreateTopic", ["sns:TagResource"], "arn:aws:sns:*:*:terse-mig-42-0a1b2c3d--*"],
    ["logs:CreateLogGroup", ["logs:TagResource", "logs:TagLogGroup"], "arn:aws:logs:*:*:log-group:terse-mig-42-0a1b2c3d--*"],
    ["dynamodb:CreateTable", ["dynamodb:TagResource"], "arn:aws:dynamodb:*:*:table/terse-mig-42-0a1b2c3d--*"],
    ["secretsmanager:CreateSecret", ["secretsmanager:TagResource"], "arn:aws:secretsmanager:*:*:secret:terse-mig-42-0a1b2c3d--*"],
  ];
  for (const [create, tags, resource] of cases) {
    const d = decide(req({ actions: [create] }), agent, allowlist);
    assert.equal(d.outcome, "auto", create);
    if (d.outcome !== "auto") continue;
    const allows = d.sessionPolicy.Statement.filter((s) => s.Effect === "Allow");
    const tagAllow = allows.find((s) => tags.every((t) => s.Action?.includes(t)))!;
    assert.ok(tagAllow, `${create} also gets ${tags.join(", ")}`);
    assert.equal(tagAllow.Resource, resource);
    assert.equal(tagAllow.Condition!.StringEquals!["aws:RequestTag/agent-run"], "terse-mig-42");
    // The deny that keeps the run tag off anything else exempts exactly the run's own names.
    const deny = d.sessionPolicy.Statement.find((s) => s.Sid === "DenyRunTagOnOthers")!;
    assert.ok(tags.every((t) => deny.Action!.includes(t)), `${create}: guard covers its tag action`);
    assert.ok(deny.NotResource!.includes(resource));
    assert.ok(!allows.some((s) => s.Action?.some((a) => /Untag|DeleteTags/.test(a))), "never an untag");
  }
});

test("run namespaces are disjoint: no run's names match another run's, even when one tag prefixes the other", () => {
  const tags = ["foo", "foo-bar", "foo-bar-baz", "foob", "build", "build-other", "a1b", "a1b-2"];
  for (const t of tags) assert.ok(RUN_TAG_RE.test(t), t);
  // Namespaces as the broker makes them, including two runs whose random parts collide on a prefix.
  const spaces = tags.flatMap((t) => [`${t}-${SUFFIX}`, `${t}-0a1b2c3e`]);
  for (const ns of spaces) assert.ok(RUN_NAMESPACE_RE.test(ns), ns);
  for (const mine of spaces) {
    for (const theirs of spaces) {
      if (mine === theirs) continue;
      for (const [pattern, theirName] of ownNamedResources(mine).map((p, i) => [p, ownNamedResources(theirs)[i]!.replace(/\*$/, "work").replaceAll("*", "x1")] as const)) {
        assert.ok(!globsIntersect(pattern, theirName), `${mine}'s ${pattern} must not match ${theirs}'s ${theirName}`);
      }
    }
    for (const [p, i] of ownNamedResources(mine).map((p, i) => [p, i] as const)) assert.ok(globsIntersect(p, ownNamedResources(mine)[i]!.replace(/\*$/, "work").replaceAll("*", "x1")), `${mine} owns its own names`);
  }
});

test("a name chosen before the claim never matches: tag-on-create applies only under the broker-assigned namespace", () => {
  // An untagged queue someone made earlier, named as if it were run foo's.
  for (const existing of ["arn:aws:sqs:us-east-1:805532413586:foo--shared", "arn:aws:sqs:us-east-1:805532413586:foo-shared"]) {
    for (const pattern of ownNamedResources(`foo-${SUFFIX}`)) assert.ok(!globsIntersect(pattern, existing), `${pattern} vs ${existing}`);
  }
  const d = decide(req({ actions: ["sqs:CreateQueue"] }), agent, allowlist);
  assert.equal(d.outcome, "auto");
  if (d.outcome !== "auto") return;
  assert.equal(d.sessionPolicy.Statement.find((s) => s.Sid === "SqsTagOnCreate")!.Resource, `arn:aws:sqs:*:*:${NS}--*`);
  // The broker never decides with a namespace that isn't "<this run tag>-<8 hex>".
  for (const namespace of ["terse-mig-42", "other-run-0a1b2c3d", "terse-mig-42--0a1b2c3d", "terse-mig-42-XYZ"]) {
    const bad = decideWith(req(), agent, allowlist, { namespace });
    assert.equal(bad.outcome, "deny", namespace);
    assert.match(bad.reasons.join("; "), /bad run namespace/);
  }
});

test("a resource already carrying another run's tag can't be re-tagged by this session", () => {
  const d = decide(req({ actions: ["sqs:CreateQueue", "sqs:TagQueue"] }), agent, allowlist);
  assert.equal(d.outcome, "auto");
  if (d.outcome !== "auto") return;
  const g = d.sessionPolicy.Statement.find((s) => s.Sid === "DenyOverwritingAnotherRunsTag")!;
  assert.deepEqual(g.Action, ["sqs:TagQueue"]);
  assert.deepEqual(g.Condition, {
    "ForAnyValue:StringEquals": { "aws:TagKeys": ["agent-run"] },
    StringNotEquals: { "aws:ResourceTag/agent-run": "terse-mig-42" },
    Null: { "aws:ResourceTag/agent-run": "false" },
  });
  assert.ok(JSON.stringify(d.sessionPolicy).length <= SESSION_POLICY_MAX_CHARS);
});

test("approval scoping by verb: only Create/Run are tagged creates; Put and other updates act on tagged resources", () => {
  assert.equal(approvalScope("s3:CreateBucket"), "request-tag");
  assert.equal(approvalScope("ec2:RunInstances"), "request-tag");
  assert.equal(approvalScope("secretsmanager:PutResourcePolicy"), "resource-tag");
  assert.equal(approvalScope("s3:PutObject"), "resource-tag");
  assert.equal(approvalScope("ssm:PutParameter"), "resource-tag");
  assert.equal(approvalScope("ec2:RegisterImage"), "resource-tag");
  assert.equal(approvalScope("ec2:DescribeInstances"), "any");
  const d = decide(req({ account: PROD, actions: ["secretsmanager:PutResourcePolicy"] }), agent, withProd);
  assert.equal(d.outcome, "approval");
  if (d.outcome !== "approval") return;
  const s = d.sessionPolicy.Statement.find((x) => x.Sid === "ApprovedOnRunTagged")!;
  assert.deepEqual(s.Action, ["secretsmanager:PutResourcePolicy"]);
  assert.equal(s.Condition!.StringEquals!["aws:ResourceTag/agent-run"], "terse-mig-42");
});

test("the session guard and the role ceiling name the same tag actions and run-owned resources", () => {
  const tf = readFileSync(new URL("../broker/terraform/modules/scoped-role/main.tf", import.meta.url), "utf8");
  const block = (name: string) => /\[([^\]]*)\]/.exec(tf.slice(tf.indexOf(`${name} = [`)))![1]!.match(/"[^"]+"/g)!.map((x) => x.slice(1, -1));
  assert.deepEqual(block("tag_actions"), TAG_ACTIONS);
  assert.deepEqual(block("untag_actions"), UNTAG_ACTIONS);
  assert.deepEqual(block("own_named_resources"), ownNamedResources("${local.own_namespace}"));
});

test("ec2 RunInstances: tag required on what it creates, inputs (image, subnet, sg) untagged, CreateTags at launch implied", () => {
  const d = decide(req({ actions: ["ec2:RunInstances", "ec2:TerminateInstances"] }), agent, allowlist);
  assert.equal(d.outcome, "auto");
  if (d.outcome !== "auto") return;
  const tagged = d.sessionPolicy.Statement.find((s) => s.Sid === "Ec2RunInstancesTagged")!;
  assert.ok((tagged.Resource as string[]).includes("arn:aws:ec2:*:*:instance/*"));
  assert.equal(tagged.Condition!.StringEquals!["aws:RequestTag/agent-run"], "terse-mig-42");
  const inputs = d.sessionPolicy.Statement.find((s) => s.Sid === "Ec2RunInstancesInputs")!;
  assert.equal(inputs.Condition, undefined, "image, subnet and security group carry no request tag");
  const tagOnCreate = d.sessionPolicy.Statement.find((s) => s.Sid === "Ec2TagOnCreate")!;
  assert.deepEqual(tagOnCreate.Action, ["ec2:CreateTags"]);
  assert.deepEqual(tagOnCreate.Condition!.StringEquals!["ec2:CreateAction"], ["RunInstances", "CreateVolume"]);
  assert.ok(d.sessionPolicy.Statement.some((s) => s.Sid === "DenyEc2TagsAfterCreate"));
});

test("refused outright: unknown account, never-issue actions, bad shape", () => {
  const cases: [Partial<CredentialRequest>, RegExp][] = [
    [{ account: "999999999999" }, /not on the broker allowlist/],
    [{ actions: ["sts:AssumeRole"] }, /never issued/],
    [{ actions: ["iam:CreateAccessKey"] }, /never issued/],
    [{ actions: ["iam:Create*"] }, /never issued/],
    [{ actions: ["organizations:ListAccounts"] }, /never issued/],
    [{ actions: ["*"] }, /never issued/],
    [{ durationMinutes: 5 }, /durationMinutes/],
    [{ durationMinutes: 61 }, /durationMinutes/],
    [{ durationMinutes: 720 }, /durationMinutes/],
    [{ runTag: "Has Spaces" }, /runTag/],
    [{ runTag: "foo--bar" }, /runTag/],
    [{ runTag: "foo-" }, /runTag/],
    [{ runTag: "-foo" }, /runTag/],
    [{ runTag: "ab" }, /runTag/],
    [{ purpose: "x" }, /purpose/],
    [{ regions: ["eu-west-1"] }, /not allowed in sandbox/],
    [{ regions: [] }, /at least one region/],
    [{ delivery: { kind: "relay" } as unknown as CredentialRequest["delivery"] }, /delivery.kind/],
  ];
  for (const [over, re] of cases) {
    const d = decide(req(over), agent, withProd);
    assert.equal(d.outcome, "deny", JSON.stringify(over));
    assert.match(d.reasons.join("; "), re, JSON.stringify(over));
  }
});

test("held for approval: prod, IAM, wildcards, account-wide changes, off-list actions, someone else's run tag", () => {
  const cases: [Partial<CredentialRequest>, string | undefined, RegExp][] = [
    [{ account: PROD, actions: ["sqs:SendMessage"] }, undefined, /prod account/],
    [{ actions: ["iam:PassRole"] }, undefined, /IAM/],
    [{ actions: ["s3:Get*"] }, undefined, /wildcard/],
    [{ scope: "account", actions: ["ec2:TerminateInstances"] }, undefined, /outside the run's own tag/],
    [{ actions: ["s3:DeleteBucket"] }, undefined, /not on the auto allowlist/],
    [{}, "some-other-agent", /belongs to some-other-agent/],
  ];
  for (const [over, owner, re] of cases) {
    const d = decide(req(over), agent, withProd, owner);
    assert.equal(d.outcome, "approval", JSON.stringify(over));
    assert.match(d.reasons.join("; "), re);
    if (d.outcome === "approval") assert.match(d.roleArn, /elevated$/);
  }
});

test("approval tier without an elevated role is refused, not parked: Khaliq is never asked for something un-issuable", () => {
  const d = decide(req({ actions: ["iam:PassRole"] }), agent, allowlist);
  assert.equal(d.outcome, "deny");
  assert.match(d.reasons.join("; "), /no approval-tier role/);
});

test("account-wide reads stay automatic", () => {
  const d = decide(req({ scope: "account", actions: ["ec2:DescribeInstances", "sqs:ListQueues"] }), agent, allowlist);
  assert.equal(d.outcome, "auto");
});

test("approved run-tag sessions give each action the condition IAM can enforce for it", () => {
  const d = decide(req({ account: PROD, actions: ["ec2:DescribeInstances", "s3:CreateBucket", "s3:DeleteBucket", "sqs:CreateQueue", "sqs:SendMessage"] }), agent, withProd);
  assert.equal(d.outcome, "approval");
  if (d.outcome !== "approval") return;
  const by = (sid: string) => d.sessionPolicy.Statement.find((s) => s.Sid === sid);
  // Account-level reads: no resource to carry a tag, so unconditioned (and listed as such in the prompt).
  // ec2:DescribeInstances has no resource-level permissions, so it gets its own "*" statement.
  assert.deepEqual(by("ReadDescribeAnyResource")!.Action, ["ec2:DescribeInstances"]);
  assert.equal(by("ReadDescribeAnyResource")!.Resource, "*");
  assert.equal(by("ReadDescribeAnyResource")!.Condition, undefined);
  // Creates the allowlist covers keep its name scope and tag-on-create; others must carry the run tag.
  assert.ok(by("SqsTagOnCreate"));
  assert.deepEqual(by("ApprovedCreatesWithRunTag")!.Action, ["s3:CreateBucket"]);
  assert.equal(by("ApprovedCreatesWithRunTag")!.Condition!.StringEquals!["aws:RequestTag/agent-run"], "terse-mig-42");
  // Everything else only on resources carrying the run tag.
  assert.deepEqual(by("ApprovedOnRunTagged")!.Action, ["s3:DeleteBucket"]);
  assert.equal(by("ApprovedOnRunTagged")!.Condition!.StringEquals!["aws:ResourceTag/agent-run"], "terse-mig-42");
  assert.equal(by("ApprovedActions"), undefined);
});

test("approved account-wide sessions: the requested resources, no tag condition, guards that overlap kept", () => {
  const wide = decide(req({ account: PROD, scope: "account", actions: ["s3:DeleteBucket", "sqs:TagQueue"], resources: ["arn:aws:s3:::old-bucket"] }), agent, withProd);
  assert.equal(wide.outcome, "approval");
  if (wide.outcome !== "approval") return;
  const w = wide.sessionPolicy.Statement.find((s) => s.Sid === "ApprovedAccountWide")!;
  assert.equal(w.Resource, "arn:aws:s3:::old-bucket");
  assert.equal(w.Condition, undefined);
  const guard = wide.sessionPolicy.Statement.find((s) => s.Sid === "DenyRunTagOnOthers")!;
  assert.deepEqual(guard.Action, ["sqs:TagQueue"], "only the guard actions the session could otherwise use");
});

test("a runner request in the agent-hosts (dev) account: a wildcard session ARN and TerminateSession keep it on approval, named resources, wildcard-only reads apart, at most 60 minutes", () => {
  // Fake identifiers (CONTRIBUTING.md): the shape of legacy-copy's request.
  const RES = [
    "arn:aws:secretsmanager:us-east-1:500268966557:secret:example/runner-secret-AbCdEf",
    "arn:aws:ec2:us-east-1:500268966557:instance/i-0123456789abcdef0",
    "arn:aws:ssm:us-east-1::document/AWS-RunShellScript",
    "arn:aws:ssm:us-east-1:500268966557:session/*",
  ];
  const runner = (over: Partial<CredentialRequest> = {}): CredentialRequest => ({
    account: "500268966557",
    purpose: "drive a copy job on the runner over SSM",
    actions: ["secretsmanager:PutSecretValue", "ssm:StartSession", "ssm:SendCommand", "ssm:GetCommandInvocation", "ssm:ListCommandInvocations", "ssm:TerminateSession", "ssm:DescribeSessions", "ssm:ResumeSession"],
    durationMinutes: 60,
    runTag: "example-runner-copy",
    scope: "account",
    resources: RES,
    regions: ["us-east-1"],
    delivery: { kind: "encrypted", publicKey: Buffer.alloc(32, 9).toString("base64") },
    ...over,
  });
  const d = decide(runner(), agent, allowlist);
  assert.equal(d.outcome, "approval", d.reasons.join("; "));
  if (d.outcome !== "approval") return;
  assert.equal(d.roleArn, "arn:aws:iam::500268966557:role/agent-broker-elevated");
  const by = (sid: string) => d.sessionPolicy.Statement.find((s) => s.Sid === sid)!;
  // The secret write only on the secret; the session and commands only on the runner, document and sessions: one statement per service.
  assert.equal(by("ApprovedAccountWide"), undefined, "a mixed request has no single all-actions-on-all-resources statement");
  assert.deepEqual(by("ApprovedAccountWideSecretsmanager").Action, ["secretsmanager:PutSecretValue"]);
  assert.equal(by("ApprovedAccountWideSecretsmanager").Resource, RES[0]);
  assert.deepEqual(by("ApprovedAccountWideSsm").Action, ["ssm:StartSession", "ssm:SendCommand", "ssm:TerminateSession", "ssm:ResumeSession"]);
  assert.deepEqual(by("ApprovedAccountWideSsm").Resource, RES.slice(1));
  // The reads IAM authorizes only on "*": their own statement, so AWS doesn't refuse them.
  assert.deepEqual(by("ApprovedWithoutResourceLevelPermissions").Action, ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations", "ssm:DescribeSessions"]);
  assert.equal(by("ApprovedWithoutResourceLevelPermissions").Resource, "*");
  assert.deepEqual(by("DenyOutsideRegions").Condition, { StringNotEquals: { "aws:RequestedRegion": ["us-east-1"] } });
  assert.match(d.reasons.join("; "), /agent-hosts is a dev account/);
  assert.equal(decide(runner({ durationMinutes: 720 }), agent, allowlist).outcome, "deny", "12 h is refused: at most 60 minutes per request");
  // IAM matches actions case-insensitively, so a differently capitalised read still lands on "*".
  const mixed = decide(runner({ actions: ["ssm:SendCommand", "ssm:getcommandinvocation", "ssm:DESCRIBESESSIONS"] }), agent, allowlist);
  assert.equal(mixed.outcome, "approval", mixed.reasons.join("; "));
  if (mixed.outcome !== "approval") return;
  const mixedBy = (sid: string) => mixed.sessionPolicy.Statement.find((s) => s.Sid === sid)!;
  assert.deepEqual(mixedBy("ApprovedAccountWide").Action, ["ssm:SendCommand"]);
  assert.deepEqual(mixedBy("ApprovedWithoutResourceLevelPermissions").Action, ["ssm:getcommandinvocation", "ssm:DESCRIBESESSIONS"]);
  assert.equal(mixedBy("ApprovedWithoutResourceLevelPermissions").Resource, "*");
});

test("dev tier: IAM, identity and audit actions, wildcards, another owner's run tag and the platform role still go to approval", () => {
  const base: CredentialRequest = {
    account: "500268966557", purpose: "dev change", actions: ["ssm:SendCommand"], durationMinutes: 30, runTag: "example-dev", scope: "account",
    resources: ["arn:aws:ec2:us-west-2:500268966557:instance/i-0123456789abcdef0"], regions: ["us-west-2"],
    delivery: { kind: "encrypted", publicKey: Buffer.alloc(32, 9).toString("base64") },
  };
  assert.equal(decide(base, agent, allowlist).outcome, "auto");
  const dev = decide({ ...base, account: "154551280135", resources: ["arn:aws:ec2:us-west-2:154551280135:instance/i-0123456789abcdef0"] }, agent, allowlist);
  assert.equal(dev.outcome, "auto", "agentrelay-dev is dev too: " + dev.reasons.join("; "));
  const iam = decide({ ...base, actions: ["iam:PassRole"], resources: ["arn:aws:iam::500268966557:role/example"] }, agent, allowlist);
  assert.equal(iam.outcome, "approval", iam.reasons.join("; "));
  const wild = decide({ ...base, actions: ["ssm:*"] }, agent, allowlist);
  assert.equal(wild.outcome, "approval", wild.reasons.join("; "));
  const platform = decide({ ...base, role: "platform" }, agent, allowlist);
  assert.equal(platform.outcome, "approval", platform.reasons.join("; "));
  const issued = decide(base, agent, allowlist);
  if (issued.outcome !== "auto") return assert.fail(issued.reasons.join("; "));
  const deny = issued.sessionPolicy.Statement.filter((s) => s.Sid.startsWith("DenyProtected"));
  assert.deepEqual(allowlist.accounts["500268966557"]!.protectedTags, { "layered-agent:name": ["infra-ops"] }, "the broker's own host is protected");
  assert.deepEqual(deny.map((s) => [s.Action, s.Condition]), [
    [["*"], { StringEquals: { "aws:ResourceTag/layered-agent:name": ["infra-ops"] } }],
    [["ssm:*"], { StringEquals: { "ssm:resourceTag/layered-agent:name": ["infra-ops"] } }],
  ], "a dev auto session can never touch the broker host, and cannot retag it");
  // Review on #776: only the dev auto-issue list issues without approval; indirect execution,
  // delete-capable batch writes and tagging APIs stay on approval.
  for (const [action, resource] of [
    ["ssm:UpdateAssociation", "arn:aws:ssm:us-west-2:500268966557:association/0123456789abcdef0"],
    ["ssm:CreateAssociation", "arn:aws:ssm:us-west-2::document/AWS-RunShellScript"],
    ["ssm:StartAutomationExecution", "arn:aws:ssm:us-west-2::automation-definition/AWS-RunShellScript:$DEFAULT"],
    ["dynamodb:BatchWriteItem", "arn:aws:dynamodb:us-west-2:500268966557:table/example"],
    ["ecr:TagResource", "arn:aws:ecr:us-west-2:500268966557:repository/example"],
    ["ec2:ModifyInstanceAttribute", "arn:aws:ec2:us-west-2:500268966557:instance/i-0123456789abcdef0"],
  ]) {
    const held = decide({ ...base, actions: [action!], resources: [resource!] }, agent, allowlist);
    assert.equal(held.outcome, "approval", `${action} is not on the dev auto-issue list: ` + held.reasons.join("; "));
    assert.match(held.reasons.join("; "), /not on the dev auto-issue list/);
  }
  // Review on #778: no browsing of SSM command history (those reads are "*" only, past every instance deny).
  for (const a of ["ssm:ListCommandInvocations", "ssm:ListCommands"]) assert.ok(!allowlist.devAutoActions!.includes(a), `${a} is not on the dev list`);
  const status = decide({ ...base, actions: ["ec2:DescribeInstanceStatus"] }, agent, allowlist);
  if (status.outcome !== "auto") return assert.fail(status.reasons.join("; "));
  assert.ok(status.sessionPolicy.Statement.some((s) => s.Action?.includes("ec2:DescribeInstanceStatus") && s.Resource === "*"), "DescribeInstanceStatus is granted on *, the only resource EC2 accepts");
  assert.ok(allowlist.devAutoActions!.every((a) => !allowlist.approvalOnly.some((p) => a.toLowerCase() === p.toLowerCase())), "nothing approval-only is on the dev list");
  const human = decide(base, { name: "someone", address: "someone@example", kind: "human" }, allowlist);
  assert.equal(human.outcome, "approval", "a human requester (not an approver) still goes to approval: " + human.reasons.join("; "));
  const wildRes = decide({ ...base, resources: ["arn:aws:ec2:us-west-2:500268966557:instance/*"] }, agent, allowlist);
  assert.equal(wildRes.outcome, "approval", "a wildcard resource goes to approval: " + wildRes.reasons.join("; "));
  const noRes = decide({ ...base, resources: undefined }, agent, allowlist);
  assert.equal(noRes.outcome, "approval", "no named resources goes to approval: " + noRes.reasons.join("; "));
  for (const action of ["ecr:BatchDeleteImage", "ecr:DeleteRepository", "s3:DeleteObject", "ec2:TerminateInstances", "ssm:DeregisterManagedInstance"]) {
    const one = decide({ ...base, actions: [action], resources: ["arn:aws:ecr:us-west-2:500268966557:repository/example"] }, agent, allowlist);
    assert.equal(one.outcome, "approval", `${action} alone goes to approval: ` + one.reasons.join("; "));
  }
  const del = decide({ ...base, actions: ["ecr:BatchDeleteImage", "ecr:DeleteRepository"], resources: ["arn:aws:ecr:us-west-2:500268966557:repository/example"] }, agent, allowlist);
  assert.equal(del.outcome, "approval", "deletes go to approval: " + del.reasons.join("; "));
  const prod = decide({ ...base, account: "786098391924", resources: ["arn:aws:ec2:us-west-2:786098391924:instance/i-0123456789abcdef0"] }, agent, allowlist);
  assert.equal(prod.outcome, "approval", "a prod account is unchanged: " + prod.reasons.join("; "));
});

test("the session pipeline Lambda in the sessions account: approval only, its configuration and its log group, nothing else", () => {
  // The account id comes from the allowlist by label; the names are the ones terraform/sessions grants.
  const SESSIONS = Object.keys(allowlist.accounts).find((k) => allowlist.accounts[k]!.label === "sessions-prod")!;
  const FN = `arn:aws:lambda:us-east-1:${SESSIONS}:function:96bulls-aws-sessions-prod-session-pipeline`;
  const LOGS = `arn:aws:logs:us-east-1:${SESSIONS}:log-group:/aws/lambda/96bulls-aws-sessions-prod-session-pipeline`;
  const read = (over: Partial<CredentialRequest> = {}): CredentialRequest => ({
    account: SESSIONS,
    purpose: "read the indexing Lambda's configuration and logs",
    actions: ["lambda:GetFunctionConfiguration", "lambda:ListVersionsByFunction", "lambda:ListAliases", "logs:DescribeLogStreams", "logs:GetLogEvents", "logs:FilterLogEvents"],
    durationMinutes: 60,
    runTag: "example-pipeline-read",
    scope: "account",
    resources: [FN, LOGS, `${LOGS}:*`],
    regions: ["us-east-1"],
    delivery: { kind: "encrypted", publicKey: Buffer.alloc(32, 9).toString("base64") },
    ...over,
  });
  const d = decide(read(), agent, allowlist);
  assert.equal(d.outcome, "approval", d.reasons.join("; "));
  if (d.outcome !== "approval") return;
  assert.equal(d.roleArn, `arn:aws:iam::${SESSIONS}:role/agent-broker-sessions-read`);
  assert.match(d.reasons.join("; "), /sessions-prod is a prod account/);
  const by = (sid: string) => d.sessionPolicy.Statement.find((s) => s.Sid === sid)!;
  // One statement per service: the Lambda reads only on the function, the log reads only on the log group and its streams.
  assert.deepEqual(by("ApprovedAccountWideLambda").Action, ["lambda:GetFunctionConfiguration", "lambda:ListVersionsByFunction", "lambda:ListAliases"]);
  assert.equal(by("ApprovedAccountWideLambda").Resource, FN);
  assert.deepEqual(by("ApprovedAccountWideLogs").Action, ["logs:DescribeLogStreams", "logs:GetLogEvents", "logs:FilterLogEvents"]);
  assert.deepEqual(by("ApprovedAccountWideLogs").Resource, [LOGS, `${LOGS}:*`]);
  assert.equal(by("ApprovedWithoutResourceLevelPermissions"), undefined, "none of the six actions needs \"*\"");
  assert.deepEqual(by("DenyOutsideRegions").Condition, { StringNotEquals: { "aws:RequestedRegion": ["us-east-1"] } });
  assert.ok(JSON.stringify(d.sessionPolicy).length <= SESSION_POLICY_MAX_CHARS);
  // Never automatic, whoever asks and whatever the scope; another region is refused.
  assert.equal(decide(read({ scope: undefined, resources: undefined, actions: ["logs:DescribeLogStreams"] }), agent, allowlist).outcome, "approval");
  assert.equal(decide(read({ regions: ["us-west-2"] }), agent, allowlist).outcome, "deny");
});

test("the sessions latency watcher: regional reads use wildcard while mixed named-resource reads stay narrow", () => {
  const SESSIONS = Object.keys(allowlist.accounts).find((k) => allowlist.accounts[k]!.label === "sessions-prod")!;
  const QUEUE = `arn:aws:sqs:us-east-1:${SESSIONS}:96bulls-aws-sessions-prod-session-events`;
  const DLQ = `${QUEUE}-dlq`;
  const LOGS = `arn:aws:logs:us-east-1:${SESSIONS}:log-group:/aws/lambda/96bulls-aws-sessions-prod-session-pipeline`;
  const FN = `arn:aws:lambda:us-east-1:${SESSIONS}:function:96bulls-aws-sessions-prod-session-pipeline`;
  const MAPPING = `arn:aws:lambda:us-east-1:${SESSIONS}:event-source-mapping:00000000-1111-2222-3333-444444444444`;
  const resources = [QUEUE, DLQ, LOGS, `${LOGS}:*`, FN, MAPPING];
  const regional = ["cloudwatch:GetMetricData", "cloudwatch:ListMetrics", "lambda:ListEventSourceMappings"];
  const request: CredentialRequest = {
    account: SESSIONS,
    purpose: "measure the sessions indexing latency without reading messages",
    actions: [
      "sqs:GetQueueAttributes",
      "sqs:GetQueueUrl",
      "logs:FilterLogEvents",
      "logs:StartQuery",
      "logs:GetQueryResults",
      "lambda:GetFunctionConfiguration",
      "lambda:GetEventSourceMapping",
      ...regional,
    ],
    durationMinutes: 60,
    runTag: "sessions-latency-watch",
    scope: "account",
    resources,
    regions: ["us-east-1"],
    delivery: { kind: "encrypted", publicKey: Buffer.alloc(32, 9).toString("base64") },
  };

  const d = decide(request, { ...agent, name: "sessions-latency-owner" }, allowlist);
  assert.equal(d.outcome, "approval", d.reasons.join("; "));
  if (d.outcome !== "approval") return;
  const by = (sid: string) => d.sessionPolicy.Statement.find((s) => s.Sid === sid)!;

  assert.deepEqual(by("ApprovedWithoutResourceLevelPermissions").Action, regional);
  assert.equal(by("ApprovedWithoutResourceLevelPermissions").Resource, "*", "regional APIs cannot be authorized on named ARNs");

  assert.deepEqual(by("ApprovedAccountWideSqs").Action, ["sqs:GetQueueAttributes", "sqs:GetQueueUrl"]);
  assert.deepEqual(by("ApprovedAccountWideSqs").Resource, [QUEUE, DLQ]);
  assert.deepEqual(by("ApprovedAccountWideLogs").Action, ["logs:FilterLogEvents", "logs:StartQuery", "logs:GetQueryResults"]);
  assert.deepEqual(by("ApprovedAccountWideLogs").Resource, [LOGS, `${LOGS}:*`]);
  assert.deepEqual(by("ApprovedAccountWideLambda").Action, ["lambda:GetFunctionConfiguration", "lambda:GetEventSourceMapping"]);
  assert.deepEqual(by("ApprovedAccountWideLambda").Resource, [FN, MAPPING]);

  const otherQueue = `arn:aws:sqs:us-east-1:${SESSIONS}:another-queue`;
  const namedAllows = d.sessionPolicy.Statement.filter((s) => s.Effect === "Allow" && s.Resource !== "*");
  assert.ok(namedAllows.every((s) => s.Resource !== otherQueue && !(Array.isArray(s.Resource) && s.Resource.includes(otherQueue))), "another named resource is not granted");
  assert.deepEqual(by("DenyOutsideRegions").Condition, { StringNotEquals: { "aws:RequestedRegion": ["us-east-1"] } });
  assert.equal(decide({ ...request, regions: ["us-west-2"] }, { ...agent, name: "sessions-latency-owner" }, allowlist).outcome, "deny", "another region is rejected before STS");
  assert.ok(JSON.stringify(d.sessionPolicy).length <= SESSION_POLICY_MAX_CHARS);

  // Offline composition contract: #603 at cd734fe4, rendered with the same
  // synthetic sessions account resources. This deliberately distinguishes the
  // generator assertions above from the role/session intersection below. It is
  // not IAM Simulator or live AWS evidence.
  const latency = { StringEquals: { "aws:PrincipalTag/agent": "sessions-latency-owner" } };
  const identity: SessionPolicy = {
    Version: "2012-10-17",
    Statement: [
      { Sid: "ReadTheFunctionConfiguration", Effect: "Allow", Action: ["lambda:GetFunctionConfiguration"], Resource: [FN, `${FN}:*`] },
      { Sid: "ReadTheFunctionLogs", Effect: "Allow", Action: ["logs:FilterLogEvents"], Resource: [LOGS, `${LOGS}:*`] },
      { Sid: "ReadIndexerDeadLetterQueueDepth", Effect: "Allow", Action: ["sqs:GetQueueAttributes"], Resource: DLQ, Condition: { StringEquals: { "aws:PrincipalTag/agent": "pipeline-handoff-sfmini" } } },
      { Sid: "ReadLatencyQueueAttributes", Effect: "Allow", Action: ["sqs:GetQueueAttributes", "sqs:GetQueueUrl"], Resource: [QUEUE, DLQ], Condition: latency },
      { Sid: "QueryIndexerLogs", Effect: "Allow", Action: ["logs:StartQuery", "logs:GetQueryResults"], Resource: [LOGS, `${LOGS}:*`], Condition: latency },
      { Sid: "ReadIndexerMapping", Effect: "Allow", Action: ["lambda:GetEventSourceMapping"], Resource: `arn:aws:lambda:us-east-1:${SESSIONS}:event-source-mapping:*`, Condition: { StringEquals: { "aws:PrincipalTag/agent": "sessions-latency-owner", "lambda:FunctionArn": FN } } },
      { Sid: "RegionalMetricAndMappingReadout", Effect: "Allow", Action: regional, Resource: "*", Condition: { StringEquals: { "aws:PrincipalTag/agent": "sessions-latency-owner", "aws:RequestedRegion": "us-east-1" } } },
      { Sid: "ExcludeSfMiniFunctionConfiguration", Effect: "Deny", Action: ["lambda:GetFunctionConfiguration"], Resource: "*", Condition: { StringEquals: { "aws:PrincipalTag/agent": "pipeline-handoff-sfmini" } } },
    ],
  };
  const check = (action: string, resource: string, over: Partial<IamContext> = {}) => effectiveAllow(d.sessionPolicy, identity, {
    action,
    resource,
    region: "us-east-1",
    agentTag: "sessions-latency-owner",
    ...(action === "lambda:GetEventSourceMapping" ? { lambdaFunctionArn: FN } : {}),
    ...over,
  });

  for (const action of regional) assert.ok(check(action, "*"), `${action}: generator and #603 role intersect in us-east-1`);
  const namedReads = [
    ["sqs:GetQueueAttributes", QUEUE],
    ["sqs:GetQueueUrl", DLQ],
    ["logs:FilterLogEvents", LOGS],
    ["logs:StartQuery", LOGS],
    ["logs:GetQueryResults", `${LOGS}:*`],
    ["lambda:GetFunctionConfiguration", FN],
    ["lambda:GetEventSourceMapping", MAPPING],
  ] as const;
  for (const [action, resource] of namedReads) assert.ok(check(action, resource), `${action}: requested named resource is effective`);

  const OTHER_QUEUE = `arn:aws:sqs:us-east-1:${SESSIONS}:another-queue`;
  const OTHER_LOGS = `arn:aws:logs:us-east-1:${SESSIONS}:log-group:/aws/lambda/another-function`;
  const OTHER_FN = `arn:aws:lambda:us-east-1:${SESSIONS}:function:another-function`;
  const OTHER_MAPPING = `arn:aws:lambda:us-east-1:${SESSIONS}:event-source-mapping:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee`;
  for (const [action, resource] of [
    ["sqs:GetQueueAttributes", OTHER_QUEUE],
    ["logs:StartQuery", OTHER_LOGS],
    ["lambda:GetFunctionConfiguration", OTHER_FN],
    ["lambda:GetEventSourceMapping", OTHER_MAPPING],
  ] as const) assert.ok(!check(action, resource), `${action}: another named resource stays denied`);
  for (const action of regional) assert.ok(!check(action, "*", { region: "us-west-2" }), `${action}: another region stays denied`);
  for (const [action, resource] of namedReads) assert.ok(!check(action, resource, { region: "us-west-2" }), `${action}: generated session denies a named read in another region`);

  const sfMini = { agentTag: "pipeline-handoff-sfmini" };
  assert.ok(check("sqs:GetQueueAttributes", DLQ, sfMini), "SF mini keeps its intended DLQ attributes read");
  assert.ok(!check("sqs:GetQueueAttributes", QUEUE, sfMini), "SF mini cannot read source-queue attributes");
  for (const [action, resource] of [
    ["sqs:GetQueueUrl", DLQ],
    ["logs:StartQuery", LOGS],
    ["logs:GetQueryResults", LOGS],
    ["lambda:GetEventSourceMapping", MAPPING],
    ["lambda:GetFunctionConfiguration", FN],
    ...regional.map((action) => [action, "*"] as const),
  ] as const) assert.ok(!check(action, resource, sfMini), `${action}: SF mini does not inherit a latency-only read`);
});

test("only a human on the list approves; an agent never does, whatever its name", () => {
  assert.ok(approverCounts({ name: "khaliq-gant", address: "khaliq-gant@finn-mac-mini", kind: "human" }, allowlist));
  assert.ok(!approverCounts({ name: "khaliq-gant", address: "khaliq-gant@linuyc-desktop", kind: "agent" }, allowlist));
  assert.ok(!approverCounts({ name: "someone-else", address: "x@y", kind: "human" }, allowlist));
});

test("session name is the agent name, in STS's character set", () => {
  assert.equal(sessionName(agent), "tersemigrationgrok");
  assert.equal(sessionName({ ...agent, name: "a b/c" }), "a-b-c");
  assert.throws(() => sessionName({ ...agent, name: "x" }));
});

test("the staging summaries application profile cannot fall through to sandbox AWS issuance", () => {
  const aws = req();
  assert.equal(decide(aws, agent, allowlist).outcome, "auto");
  const result = decide({ ...aws, profile: "staging-short-summary-status" }, agent, allowlist);
  assert.equal(result.outcome, "deny");
  assert.match(result.reasons.join(" "), /Staging application issuer/);
});
