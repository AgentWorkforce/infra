/**
 * setup-lane.sh: the credential broker's Relaycast follows the lane's Relay
 * profile, and each Relaycast has its own observer token. The production token
 * is never read for, or sent to, staging; a missing staging token leaves no
 * token file, so the broker refuses everything. Runs the two marked blocks of
 * the real script under bash, with aws and install stubbed.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const lane = readFileSync(new URL("../setup-lane.sh", import.meta.url), "utf8");

function block(name: string): string {
  const start = lane.indexOf(`# ${name}:begin\n`);
  const end = lane.indexOf(`# ${name}:end\n`);
  assert.ok(start >= 0 && end > start, `setup-lane.sh marks the ${name} block`);
  return lane.slice(start, end);
}

const PROD_PARAM = "/infra-ops/dev/relay-observer-token";
const STAGING_PARAM = "/infra-ops/dev/relay-observer-token-staging";

interface Run {
  api: string;
  tokenFile: string;
  stateDir: string;
  auditStream: string;
  inactiveStateDir: string;
  inactiveAuditStream: string;
  /** The token files in BROKER_HOME after the run, by name. */
  files: Record<string, string>;
  /** Every parameter the stubbed aws CLI was asked for. */
  awsCalls: string[];
  stderr: string;
}

function runLane(opts: { env: Record<string, string>; params?: Record<string, string>; shared?: boolean; pinCapable?: boolean; existing?: Record<string, string> }): Run {
  const dir = mkdtempSync(join(tmpdir(), "setup-lane-relay-"));
  const home = join(dir, "home");
  const dest = join(dir, "dest");
  mkdirSync(home);
  mkdirSync(join(dest, "src"), { recursive: true });
  mkdirSync(join(dir, "params"));
  // The pin probe runs the installed policy: this tree's broker, or an older one whose approverCounts ignores requirePin.
  if (opts.pinCapable === false) writeFileSync(join(dest, "src", "policy.ts"), "export function approverCounts(p, list) { return p.kind === 'human' && list.humanApprovers.includes(p.name); }\n");
  else cpSync(new URL("../broker/src", import.meta.url), join(dest, "src"), { recursive: true });
  for (const [name, value] of Object.entries(opts.params ?? {})) writeFileSync(join(dir, "params", name.replaceAll("/", "_")), `${value}\n`);
  for (const [name, value] of Object.entries(opts.existing ?? {})) writeFileSync(join(home, name), value);
  const script = [
    "set -euo pipefail",
    `BROKER_HOME=${JSON.stringify(home)}`,
    `broker_dest=${JSON.stringify(dest)}`,
    `broker_shared=${opts.shared ? "true" : "false"}`,
    "AWS_REGION=us-west-2",
    // aws ssm get-parameter ... --name NAME ...: the value from params/, or an error for a missing parameter.
    `aws() { local name=""; while [ $# -gt 0 ]; do [ "$1" = --name ] && name=$2; shift; done; echo "$name" >> ${JSON.stringify(join(dir, "aws-calls"))}; local f=${JSON.stringify(join(dir, "params"))}/\${name//\\//_}; [ -f "$f" ] || return 254; cat "$f"; }`,
    // install -m 0600 -o credbroker -g credbroker SRC DEST: a copy (no owner change in the test).
    'install() { cp "${@: -2:1}" "${@: -1}"; }',
    block("broker-relay-profile"),
    block("broker-relay-token"),
    `printf '%s\\n%s\\n%s\\n%s\\n%s\\n%s\\n' "$broker_relay_api" "$broker_token_file" "$broker_state_dir" "$broker_audit_stream" "$broker_inactive_state_dir" "$broker_inactive_audit_stream" > ${JSON.stringify(join(dir, "out"))}`,
  ].join("\n");
  const env: Record<string, string> = { PATH: process.env.PATH ?? "/usr/bin:/bin", ...opts.env };
  const r = spawnSync("bash", ["-c", script], { env, encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  const [api, tokenFile, stateDir, auditStream, inactiveStateDir, inactiveAuditStream] = readFileSync(join(dir, "out"), "utf8").trim().split("\n") as [string, string, string, string, string, string];
  const files: Record<string, string> = {};
  for (const name of ["relay-observer-token", "relay-observer-token-staging"]) if (existsSync(join(home, name))) files[name] = readFileSync(join(home, name), "utf8").trim();
  const callsPath = join(dir, "aws-calls");
  const awsCalls = existsSync(callsPath) ? readFileSync(callsPath, "utf8").trim().split("\n") : [];
  return { api, tokenFile: tokenFile.slice(home.length + 1), stateDir: stateDir.slice(home.length + 1), auditStream, inactiveStateDir: inactiveStateDir.slice(home.length + 1), inactiveAuditStream, files, awsCalls, stderr: r.stderr };
}

const lanes = { RELAY_OBSERVER_TOKEN_PARAM: PROD_PARAM, RELAY_OBSERVER_TOKEN_STAGING_PARAM: STAGING_PARAM };
const both = { [PROD_PARAM]: "obs_production", [STAGING_PARAM]: "obs_staging" };

test("production (unset or explicit): cast.agentrelay.com and the production token, exactly as before", () => {
  for (const profile of [undefined, "production"]) {
    const r = runLane({ env: { ...lanes, ...(profile ? { RELAY_PROFILE: profile } : {}) }, params: both });
    assert.equal(r.api, "https://cast.agentrelay.com", String(profile));
    assert.equal(r.tokenFile, "relay-observer-token");
    assert.equal(r.stateDir, "state", "the production state directory, as before");
    assert.equal(r.auditStream, "layered-infra-ops");
    assert.equal(r.inactiveStateDir, "state-staging");
    assert.equal(r.inactiveAuditStream, "layered-infra-ops-staging");
    assert.deepEqual(r.files, { "relay-observer-token": "obs_production" });
    assert.deepEqual(r.awsCalls, [PROD_PARAM], "the staging parameter is never read");
    assert.doesNotMatch(r.stderr, /setup-lane:/, "no warning");
  }
});

test("production: a failed read keeps the installed token, as before", () => {
  const r = runLane({ env: lanes, params: {}, existing: { "relay-observer-token": "obs_previous" } });
  assert.deepEqual(r.files, { "relay-observer-token": "obs_previous" });
  assert.match(r.stderr, /no Relay observer token/);
});

test("staging: the staging Relaycast and its own token, in its own file; the production token is never read", () => {
  const r = runLane({ env: { ...lanes, RELAY_PROFILE: "staging" }, params: both, existing: { "relay-observer-token": "obs_production_old" } });
  assert.equal(r.api, "https://cast.public-staging.agentrelay.com");
  assert.equal(r.tokenFile, "relay-observer-token-staging");
  assert.equal(r.stateDir, "state-staging", "run claims, pending requests and used message ids never cross Relaycasts");
  assert.equal(r.auditStream, "layered-infra-ops-staging", "its own audit chain, in its own stream");
  assert.equal(r.inactiveStateDir, "state", "production's state is still maintained");
  assert.equal(r.inactiveAuditStream, "layered-infra-ops");
  assert.equal(r.files["relay-observer-token-staging"], "obs_staging");
  assert.deepEqual(r.awsCalls, [STAGING_PARAM]);
  assert.equal(r.files["relay-observer-token"], "obs_production_old", "the production file is left alone, and the wrapper never names it");
});

test("staging without its token: no token file (a stale one is removed), never the production token", () => {
  // The parameter is named but missing in SSM.
  const missing = runLane({ env: { ...lanes, RELAY_PROFILE: "staging" }, params: { [PROD_PARAM]: "obs_production" }, existing: { "relay-observer-token-staging": "obs_stale" } });
  assert.equal(missing.api, "https://cast.public-staging.agentrelay.com");
  assert.equal(missing.files["relay-observer-token-staging"], undefined);
  assert.deepEqual(missing.awsCalls, [STAGING_PARAM]);
  assert.match(missing.stderr, /no Relay observer token/);
  // The lane names no staging parameter at all.
  const unnamed = runLane({ env: { RELAY_OBSERVER_TOKEN_PARAM: PROD_PARAM, RELAY_PROFILE: "staging" }, params: both, existing: { "relay-observer-token-staging": "obs_stale" } });
  assert.equal(unnamed.files["relay-observer-token-staging"], undefined);
  assert.deepEqual(unnamed.awsCalls, [], "the production parameter is never read for staging");
  assert.match(unnamed.stderr, /no staging Relay observer token parameter/);
});

test("staging with a broker that can't pin human approvers: no token, so it refuses everything", () => {
  for (const opts of [{ pinCapable: false }, { shared: true }]) {
    const r = runLane({ env: { ...lanes, RELAY_PROFILE: "staging" }, params: both, existing: { "relay-observer-token-staging": "obs_stale" }, ...opts });
    assert.equal(r.files["relay-observer-token-staging"], undefined, JSON.stringify(opts));
    assert.deepEqual(r.awsCalls, [], JSON.stringify(opts));
    assert.match(r.stderr, /can't pin human approvers/);
  }
});

test("production removes a staging token left from an earlier run", () => {
  const r = runLane({ env: lanes, params: both, existing: { "relay-observer-token-staging": "obs_stale" } });
  assert.deepEqual(r.files, { "relay-observer-token": "obs_production" });
});

test("the stale staging token goes before any gate: a failed broker install or a missing role still removes it", () => {
  const profile = block("broker-relay-profile");
  const token = lane.indexOf("# broker-relay-token:begin");
  assert.ok(profile.includes('rm -f "$BROKER_HOME/relay-observer-token-staging"\n'), "removed in the profile block, unconditionally");
  assert.ok(lane.indexOf("# broker-relay-profile:end") < lane.indexOf('if [ -n "${CRED_BROKER_ROLE_ARN:-}" ] && [ "$broker_pin_valid" = true ]'), "before the role and pin gates");
  assert.ok(lane.indexOf("# broker-relay-profile:end") < token);
});

test("the inactive profile's state is still maintained: swept and shipped, to its own stream, with no Relay token", () => {
  const svc = lane.split("\n").find((l) => l.includes("aws-cred-broker-ship-audit.service") && l.includes("ExecStart"))!;
  assert.match(svc, /ExecStart=\/usr\/local\/libexec\/aws-cred-broker ship-audit\\nExecStart=-\/usr\/local\/libexec\/aws-cred-broker-inactive ship-audit\\nExecStart=-\/usr\/local\/libexec\/aws-cred-broker-inactive sweep\\n/);
  const gen = lane.slice(lane.indexOf("  # The other Relaycast's state"), lane.indexOf("> /usr/local/libexec/aws-cred-broker-inactive.new"));
  assert.match(gen, /case "\$\{1:-\}" in sweep \| ship-audit\) ;; \*\) echo "only sweep and ship-audit" >&2; exit 2 ;; esac/);
  assert.match(gen, /\[ -d %q \] \|\| exit 0\\n' "\$broker_inactive_state_dir"/);
  assert.match(gen, /BROKER_STATE_DIR=%s BROKER_DELIVERY_DIR=%s\/creds BROKER_AWS_PROFILE=aws-cred-broker\\n' "\$broker_inactive_state_dir"/);
  assert.match(gen, /BROKER_AUDIT_LOG_STREAM=%s\\n' "\$BROKER_AUDIT_LOG_GROUP" "\$BROKER_AUDIT_LOG_REGION" "\$broker_inactive_audit_stream"/);
  assert.match(gen, /unset BROKER_RELAY_TOKEN_FILE BROKER_RELAY_API/);
  assert.doesNotMatch(gen, /relay-observer-token/);
  const sudoers = lane.split("\n").find((l) => l.includes("NOPASSWD"))!;
  assert.doesNotMatch(sudoers, /inactive/, "never callable by the agent user");
});

test("an unknown profile warns and stays on production", () => {
  const r = runLane({ env: { ...lanes, RELAY_PROFILE: "qa-east" }, params: both });
  assert.equal(r.api, "https://cast.agentrelay.com");
  assert.equal(r.tokenFile, "relay-observer-token");
  assert.deepEqual(r.files, { "relay-observer-token": "obs_production" });
  assert.deepEqual(r.awsCalls, [PROD_PARAM]);
  assert.match(r.stderr, /unknown RELAY_PROFILE; the credential broker stays on production Relaycast/);
});

test("the wrapper names the selected token file and Relaycast", () => {
  assert.match(lane, /printf 'export BROKER_RELAY_TOKEN_FILE=%s BROKER_RELAY_API=%s BROKER_RELAY_NAME=%s\\n' "\$broker_token_file" "\$broker_relay_api"/);
  assert.match(lane, /printf 'export BROKER_STATE_DIR=%s BROKER_DELIVERY_DIR=%s\/creds BROKER_AWS_PROFILE=aws-cred-broker\\n' "\$broker_state_dir" "\$BROKER_HOME"/);
  assert.match(lane, /BROKER_AUDIT_LOG_STREAM=%s\\n' "\$BROKER_AUDIT_LOG_GROUP" "\$BROKER_AUDIT_LOG_REGION" "\$broker_audit_stream"/);
  assert.doesNotMatch(lane, /BROKER_RELAY_API=https:\/\/cast\.agentrelay\.com BROKER_RELAY_NAME/, "no hard-coded production Relaycast in the wrapper");
});
