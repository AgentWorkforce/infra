// Optional native, disposable Unix-socket PostgreSQL fixture. Never a deployed DB.
// The runner must own the fixture, initialize user bootstrap_guard_test with local
// trust, disable TCP listeners, and stop/remove it after this file. No real URL,
// password, cloud adapter or application database belongs in these tests.
import assert from "node:assert/strict";
import { test } from "node:test";
import { createRequire } from "node:module";
import { executeBootstrapGuard, migrationReadiness } from "../../charts/sessions-pipeline/files/search-indexer-bootstrap-guard.mjs";
const socket = process.env.SEARCH_BOOTSTRAP_PG_TEST_SOCKET;
const enabled = typeof socket === "string" && socket.startsWith("/");
const expected = { names: ["upstream:fixture.sql"], shas: { "upstream:fixture.sql": "a".repeat(64) }, generation: "b".repeat(64) };
const rules = { resolveRenamedLedger: physical => ({ effective: physical, adopted: [], refusals: [] }), migrationChecksumMatches: (_name, actual, want) => actual === want };
async function fixture(work) {
  const require = createRequire(import.meta.url);
  const pg = require(process.env.SEARCH_BOOTSTRAP_PG_TEST_MODULE ?? "pg");
  const make = () => new pg.Client({ host: socket, user: "bootstrap_guard_test", database: "postgres", ssl: false, connectionTimeoutMillis: 2000, query_timeout: 2000 });
  const admin = make(), guard = make();await admin.connect();
  try {
    const identity = await admin.query("SELECT current_user AS who, current_database() AS db, inet_server_addr() IS NULL AS unix_only");
    assert.deepEqual(identity.rows, [{ who: "bootstrap_guard_test", db: "postgres", unix_only: true }]);
    await admin.query("DROP SCHEMA IF EXISTS sessions CASCADE; CREATE SCHEMA sessions");
    await work({ admin, guard, make });
  } finally { await guard.end().catch(() => {});await admin.end(); }
}
async function migrate(admin) {
  await admin.query("BEGIN");
  await admin.query("CREATE TABLE sessions.__96bulls_migrations(name text PRIMARY KEY, sha256 text NOT NULL); CREATE TABLE sessions.__96bulls_role_validation(name text PRIMARY KEY, generation text NOT NULL, status text NOT NULL)");
  await admin.query("INSERT INTO sessions.__96bulls_migrations VALUES($1,$2)", [expected.names[0], expected.shas[expected.names[0]]]);
  await admin.query("INSERT INTO sessions.__96bulls_role_validation VALUES('session_directory_search_worker',$1,'pass')", [expected.generation]);
  await admin.query("COMMIT");
}
function config() {
  let clock = 0;
  return { waitForRuntimeRole: false, roleWaitSeconds: 3, rolePollSeconds: 1, maxAttempts: 3, delaySeconds: 1, now: () => clock, log: () => {}, sleep: async ms => { clock += ms; }, migrationReady: client => migrationReadiness(client, expected, rules) };
}
test("native PostgreSQL: bootstrap-first releases lock before migrator and holds it across child", { skip: !enabled }, async () => fixture(async ({ admin, guard }) => {
  let children = 0, waits = 0;const c = config(), sleep = c.sleep;
  c.sleep = async ms => { waits++;assert.equal((await admin.query("SELECT pg_try_advisory_lock(961996,1) AS got")).rows[0].got, true);await migrate(admin);await admin.query("SELECT pg_advisory_unlock(961996,1)");await sleep(ms); };
  c.runBootstrap = async () => { children++;assert.equal((await admin.query("SELECT pg_try_advisory_lock(961996,1) AS got")).rows[0].got, false);return { code: 0, output: "" }; };
  assert.equal(await executeBootstrapGuard(guard, c), 0);assert.equal(children, 1);assert.equal(waits, 1);
  assert.equal((await admin.query("SELECT pg_try_advisory_lock(961996,1) AS got")).rows[0].got, true);await admin.query("SELECT pg_advisory_unlock(961996,1)");
}));
test("native PostgreSQL: migrator-first finishes before bootstrap acquires", { skip: !enabled }, async () => fixture(async ({ admin, guard }) => {
  await admin.query("SELECT pg_advisory_lock(961996,1)");let children = 0;const c = config(), sleep = c.sleep;
  c.sleep = async ms => { await migrate(admin);await admin.query("SELECT pg_advisory_unlock(961996,1)");await sleep(ms); };
  c.runBootstrap = async () => { children++;return { code: 0, output: "" }; };
  assert.equal(await executeBootstrapGuard(guard, c), 0);assert.equal(children, 1);
}));
test("native PostgreSQL: absent schema deadline never starts child or strands lock", { skip: !enabled }, async () => fixture(async ({ admin, guard }) => {
  let children = 0;const c = { ...config(), runBootstrap: async () => { children++; } };
  await assert.rejects(executeBootstrapGuard(guard, c), /timed out waiting/);assert.equal(children, 0);
  assert.equal((await admin.query("SELECT pg_try_advisory_lock(961996,1) AS got")).rows[0].got, true);await admin.query("SELECT pg_advisory_unlock(961996,1)");
}));
