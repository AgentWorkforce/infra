/** Exercise source selection and installation failures without root, network,
 * credentials, package hooks or a running host. */
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const lane = readFileSync(new URL("../setup-lane.sh", import.meta.url), "utf8");
const sharedRef = "a".repeat(40), legacyRef = "b".repeat(40);

test("blank shared pin preserves legacy selection; malformed shared pin cannot fall back", () => {
  const dir = mkdtempSync(join(tmpdir(), "broker-selection-"));
  try {
    const selection = lane.slice(lane.indexOf("broker_engine_ref=$("), lane.indexOf('if [ -n "${CRED_BROKER_ROLE_ARN:-}" ] && [ "$broker_pin_valid"'));
    writeFileSync(join(dir, "broker.ref"), legacyRef + "\n");
    for (const [pin, expected] of [["", `false true /opt/aws-cred-broker/${legacyRef}`], [sharedRef, `true true /opt/layered-credential-broker/${sharedRef}`], ["main", "true false /opt/layered-credential-broker/main"]]) {
      writeFileSync(join(dir, "broker-engine.ref"), pin!);
      const script = selection.replaceAll("/opt/agent-host/", dir + "/") + '\nprintf "%s %s %s" "$broker_shared" "$broker_pin_valid" "$broker_dest"';
      assert.equal(execFileSync("bash", ["--noprofile", "--norc", "-eu", "-c", script], { encoding: "utf8", env: { ...process.env, BASH_ENV: "/dev/null" } }), expected);
    }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("legacy installation leaves the current revision in place when a grant stamp fails", () => {
  const dir = mkdtempSync(join(tmpdir(), "broker-grant-install-"));
  try {
    const dest = join(dir, "opt", "aws-cred-broker", legacyRef);
    mkdirSync(join(dest, "src"), { recursive: true });
    writeFileSync(join(dest, "src", "temporary-grants.ts"), "// fixture\n");
    const start = lane.indexOf('  if [ "$broker_shared" = true ]; then\n    if install_shared_broker');
    const end = lane.indexOf('\n  if [ "$broker_install_ok" = true ]; then', start);
    const activation = lane.slice(start, end).replaceAll("/opt/aws-cred-broker", join(dir, "opt", "aws-cred-broker"));
    const script = `
broker_shared=false
broker_ref=${legacyRef}
broker_dest=${dest}
broker_install_ok=false
install_broker() { return 0; }
node() { [ "$TEMPORARY_GRANT_STAMP" = success ]; }
${activation}
printf '%s' "$broker_install_ok"
`;
    for (const [stamp, expected] of [["failure", "false"], ["success", "true"]]) {
      const output = execFileSync("bash", ["--noprofile", "--norc", "-c", script], {
        encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], env: { ...process.env, BASH_ENV: "/dev/null", TEMPORARY_GRANT_STAMP: stamp! },
      });
      assert.equal(output, expected);
    }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("shared install activates only verified source and dependencies without legacy fallback", () => {
  const dir = mkdtempSync(join(tmpdir(), "broker-install-"));
  try {
    const fixture = join(dir, "fixture");
    mkdirSync(join(fixture, "src", "broker"), { recursive: true });
    writeFileSync(join(fixture, "src", "broker", "cli.ts"), "// fixture\n");
    writeFileSync(join(fixture, "package.json"), '{"type":"module"}');
    writeFileSync(join(fixture, "package-lock.json"), "{}");
    const start = lane.indexOf("  install_shared_broker() {");
    const end = lane.indexOf('\n  if [ "$broker_install_ok" = true ]; then', start);
    const source = lane.slice(start, end).replaceAll("/opt/", dir + "/opt/");
    for (const failure of ["fetch", "mismatch", "npm", "none"]) {
      const script = `set -euo pipefail
umask 077
broker_shared=true
broker_engine_ref=${sharedRef}
broker_ref=${legacyRef}
broker_install_ok=false
install_broker() { printf 'UNEXPECTED LEGACY FALLBACK'; return 0; }
git() {
  case "$*" in
    *'init -q'*) return 0 ;;
    *'fetch -q --depth'*) [ "$FAILURE" != fetch ] ;;
    *'rev-parse FETCH_HEAD'*) if [ "$FAILURE" = mismatch ]; then printf '%s' ${legacyRef}; else printf '%s' ${sharedRef}; fi ;;
    *'archive FETCH_HEAD'*) tar -cf - -C "$FIXTURE" src/broker package.json package-lock.json ;;
    *) return 1 ;;
  esac
}
npm() {
  [ "$FAILURE" != npm ] || return 1
  mkdir -p node_modules/example/bin node_modules/example/lib
  printf '#!/bin/sh\\nexit 0\\n' > node_modules/example/bin/run
  chmod 700 node_modules/example/bin/run
  printf '{}' > node_modules/example/lib/data.json
}
# Emulate root-only metadata operations while installing into the private fixture tree.
chown() { [ "$FAILURE" != repair ]; }
install() {
  local args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac
  done
  command install "\${args[@]}"
}
${source}
printf '%s' "$broker_install_ok"
`;
      assert.equal(execFileSync("bash", ["--noprofile", "--norc", "-c", script], { encoding: "utf8", env: { ...process.env, BASH_ENV: "/dev/null", FAILURE: failure, FIXTURE: fixture } }), failure === "none" ? "true" : "false");
      assert.equal(existsSync(join(dir, "opt", "layered-credential-broker", sharedRef, ".installed")), failure === "none");
      if (failure === "none") {
        const dest = join(dir, "opt", "layered-credential-broker", sharedRef);
        const entries = (path: string): string[] => [path, ...(statSync(path).isDirectory() ? readdirSync(path).flatMap((name) => entries(join(path, name))) : [])];
        const readable = () => {
          for (const path of entries(dest)) {
            const info = statSync(path);
            assert.equal(info.mode & 0o022, 0, `${path}: source is never writable by broker/others`);
            assert.equal(info.mode & 0o044, 0o044, `${path}: all source and dependencies are readable`);
            if (info.isDirectory()) assert.equal(info.mode & 0o011, 0o011, `${path}: directories are traversable`);
          }
          assert.equal(statSync(join(dest, "node_modules/example/bin/run")).mode & 0o055, 0o055, "dependency executables keep read/execute access");
        };
        readable();
        for (const path of entries(dest)) {
          const info = statSync(path);
          chmodSync(path, info.isDirectory() || (info.mode & 0o111) ? 0o700 : 0o600);
        }
        assert.equal(statSync(dest).mode & 0o077, 0, "simulate an earlier root-only cached installation");
        const retry = (cause: string) => execFileSync("bash", ["--noprofile", "--norc", "-c", script], { encoding: "utf8", env: { ...process.env, BASH_ENV: "/dev/null", FAILURE: cause, FIXTURE: fixture } });
        assert.equal(retry("repair"), "false", "ownership repair failure cannot activate the cache");
        assert.equal(retry("fetch"), "true", "a cached retry repairs access without fetching or silently falling back");
        readable();
      }
    }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("shared wrapper supplies protected inputs and keeps custody and state explicit", () => {
  assert.match(lane, /https:\/\/github\.com\/AgentWorkforce\/layered-agents\.git "\$ref"/);
  assert.match(lane, /npm ci --omit=dev --omit=peer --ignore-scripts/);
  assert.match(lane, /BROKER_ALLOWLIST=\/etc\/layered-credential-broker\/aws-allowlist\.json BROKER_CONFIG_DIR=\/etc\/layered-credential-broker BROKER_RUNTIME_DIR=\/run\/layered-credential-broker/);
  assert.match(lane, /d \/run\/layered-credential-broker\/gcp-cache 0700 credbroker credbroker -/);
  assert.match(lane, /BROKER_GCP_CACHE_DIR=\/run\/layered-credential-broker\/gcp-cache/);
  assert.match(lane, /BROKER_AZURE_STATUS_FILE=\/run\/agent-host\/azure-agentrelay-status\.json/);
  assert.match(lane, /BROKER_HOME=\/var\/lib\/aws-cred-broker/);
  assert.equal(readFileSync(new URL("../broker-engine.ref", import.meta.url), "utf8").trim(), "", "this change activates no shared pin");
  const hydration = readFileSync(new URL("../load-secrets-lane.sh", import.meta.url), "utf8");
  assert.match(hydration, /protected_root_file "\$broker_gcp_expected"/);
  assert.match(hydration, /--slurpfile expected "\$broker_gcp_expected"/);
  assert.doesNotMatch(hydration, /projects\/\d{12}|aws-\d{12}|infra-ops-agent@/);
});


test("protected identity expectations reject symlinks, non-root owners and writable metadata", () => {
  const dir = mkdtempSync(join(tmpdir(), "broker-wif-"));
  try {
    const file = join(dir, "expected.json");
    writeFileSync(file, "{}");
    symlinkSync(file, join(dir, "linked.json"));
    const hydration = readFileSync(new URL("../load-secrets-lane.sh", import.meta.url), "utf8");
    const helper = hydration.slice(hydration.indexOf("protected_root_file() {"), hydration.indexOf("gcp_broker_identity_matches() {"));
    for (const [owner, mode, path, expected] of [["0", "640", file, "yes"], ["1000", "640", file, "no"], ["0", "660", file, "no"], ["0", "644", join(dir, "linked.json"), "no"]]) {
      const script = `stat() { if [ "$2" = %u ]; then printf '%s' "$OWNER"; else printf '%s' "$MODE"; fi; }\n${helper}\nif protected_root_file "$TARGET"; then printf yes; else printf no; fi`;
      assert.equal(execFileSync("bash", ["--noprofile", "--norc", "-eu", "-c", script], { encoding: "utf8", env: { ...process.env, BASH_ENV: "/dev/null", OWNER: owner!, MODE: mode!, TARGET: path! } }), expected);
    }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});


test("Azure operator deployment stays an explicit infrastructure procedure", () => {
  assert.doesNotMatch(lane, /azure-hydrate\.(?:py|service|timer)/, "neither shared nor legacy broker pins select the root-only helper");
  const config = readFileSync(new URL("../agent.config.ts", import.meta.url), "utf8");
  assert.doesNotMatch(config, /azure-hydrate\.(?:py|service|timer)/, "operator assets do not inflate EC2 bootstrap");
  const guide = readFileSync(new URL("../broker/INSTALL.md", import.meta.url), "utf8");
  assert.match(guide, /replacement host needs the separately installed helper/);
});
