"use strict";
// All driver and filesystem boundaries are fakes. No DNS or database access.
// stdin: {runner, target, files}, rendered by the controller from the reviewed sources with a synthetic target.
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const vm = require("node:vm");
const {runner, target, files, project, host, applied = false} = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
const secret = "SYNTHETIC_PRIVATE_VALUE";
const direct = target.connection === "direct";
const port = target.connection === "transaction_pooler" ? 6543 : 5432;
const user = direct ? "reader" : "reader." + project;
const make = ({h = host, p = port, u = user, d = "relaycontrol"} = {}) =>
  `postgres://${u}:${secret}@${h}:${p}/${d}?sslmode=disable&options=unsafe`;
const good = [{state: "baseline_match", files: String(files.baseline), exceptions: null},
  {state: applied ? "already_applied" : "pending", files: String(files.pending.length), exceptions: files.pending}];

async function test(stage, {code, message = secret, raw = make(), identity = {}, tls = true, ledger = good, facts, at, hang} = {}) {
  let output = "", connections = 0;
  const statements = [];
  let expire;
  // A step that never answers, ended by the 20-second timer.
  const stall = (where) => hang === where && (setImmediate(expire), new Promise(() => {}));
  const exit = await new Promise((resolve, reject) => {
    const fail = (where) => { if (at ? at === where : stage === where) throw Object.assign(Error(message), {code}); };
    const fs = {
      readFileSync(name) {
        fail(name.includes("secrets") ? "credential_mount" : "ca_mount");
        return name.includes("secrets") ? raw : "synthetic CA";
      },
      writeSync(fd, chunk) { assert.equal(fd, 1); output += chunk; },
    };
    class Client {
      constructor(config) {
        try {
          assert.deepEqual({...config.ssl}, {ca: "synthetic CA", rejectUnauthorized: true, servername: host, minVersion: "TLSv1.2"});
          assert.equal(config.host, host);
          assert.equal(config.port, port);
          assert.equal(config.user, user);
          assert.equal(config.password, secret);
          assert(!config.connectionString);
          // Session-wide settings only on a backend nobody else shares.
          if (direct) assert.match(config.options, /default_transaction_read_only=on/);
          else assert.equal(config.options, undefined);
        } catch (error) { reject(error); }
        this.connection = {stream: {encrypted: tls, authorized: tls}};
      }
      on() {}
      async connect() {
        connections++;
        if (hang === "connect") await stall("connect");
        if (code && !at) throw Object.assign(Error(message), {code});
      }
      async query(sql) {
        statements.push(sql);
        if (/^BEGIN/.test(sql)) return fail("begin");
        if (/^(SET LOCAL|ROLLBACK)/.test(sql)) return;
        if (/^SELECT current_database/.test(sql)) {
          fail("identity_query");
          return {rows: [{database: "relaycontrol", db_user: "reader", read_only: "on", default_read_only: direct ? "on" : "off",
            isolation: "repeatable read", lock_timeout: "500ms", statement_timeout: "4s", in_recovery: false,
            version_num: "170006", ...identity}]};
        }
        if (!sql.includes("public.control_schema_migrations")) reject(Error("unexpected statement"));
        fail("ledger_query");
        if (hang === "ledger_query") await stall("ledger_query");
        return {rows: ledger};
      }
      async end() { fail("disconnect"); }
    }
    vm.runInNewContext(runner, {
      process: {on() {}, exit: resolve}, setTimeout(callback, ms) { assert.equal(ms, 20000); expire = callback; }, URL,
      require(name) {
        if (name === "node:fs") return fs;
        if (name === "node:crypto") return {...crypto, createHash: crypto.createHash, X509Certificate: class {
          constructor() { fail("ca_format"); }
        }};
        if (name === "node:module") return {createRequire: () => () => { fail("driver_load"); return {Client}; }};
        throw Error("unexpected dependency");
      },
    });
  });
  const result = JSON.parse(output);
  assert.equal(result.stage, stage);
  assert.equal(exit, stage === "complete" ? 0 : 1);
  assert.equal(result.ok, exit === 0);
  assert.equal(result.migration_authorized, false);
  assert.equal(result.retry_authorized, false);
  assert(!output.includes(secret) && !output.includes(host) && !output.includes(project));
  assert.equal(result.target !== null, stage === "target_mismatch");
  assert.equal(result.ledger !== null, ["complete", "ledger_mismatch"].includes(stage));
  if (["target_mismatch", "uri_format"].includes(stage)) assert.equal(connections, 0);
  for (const sql of statements) {
    assert(/^(BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY$|SET LOCAL |SELECT |-- Control |ROLLBACK$)/.test(sql));
    assert(!/\b(INSERT|UPDATE|DELETE|ALTER|CREATE|DROP|GRANT|LOCK|TRUNCATE|set_config|pg_advisory)\b/i.test(sql));
  }
  if (statements.length) assert.match(statements[0], /^BEGIN .* READ ONLY$/);
  if (facts) {
    const {host_sha256, ...rest} = result.target;
    assert.match(host_sha256, /^[0-9a-f]{64}$/);
    assert.deepEqual(rest, {kind: target.connection, kind_matches: true, host_matches: true, project_matches: true,
      database_matches: true, ...facts});
  }
  return result;
}

(async () => {
  const done = await test("complete");
  assert.deepEqual(done.ledger[applied ? "already_applied" : "pending"], files.pending);
  assert.deepEqual(done.ledger[applied ? "pending" : "already_applied"], []);
  const version = files.baseline === 173 ? "0182" : "0181";
  assert.equal(done.check, "control_ledger_" + version + (applied ? "_applied" : ""));
  for (const stage of ["driver_load", "credential_mount", "ca_mount", "ca_format", "begin", "identity_query", "ledger_query", "disconnect"])
    await test(stage);
  for (const [code, stage] of Object.entries({ENOTFOUND: "dns", EHOSTUNREACH: "network", CERT_HAS_EXPIRED: "tls",
    "28P01": "authentication", "3D000": "database", ETIMEDOUT: "timeout", [secret]: "connect"})) await test(stage, {code});
  for (const [code, stage] of Object.entries({"42P01": "ledger_missing", "42501": "ledger_permission", "55P03": "ledger_timeout"}))
    await test(stage, {code, at: "ledger_query"});

  await test("timeout", {hang: "connect"});
  await test("ledger_query", {hang: "ledger_query", at: "none"});

  // Each part of a wrong target is reported by itself.
  const other = "z".repeat(20);
  await test("target_mismatch", {raw: make({d: "postgres"}), facts: {database_matches: false}});
  await test("target_mismatch", {raw: make({h: "database.example.com", u: "reader"}),
    facts: {kind: "other", kind_matches: false, host_matches: false, project_matches: false}});
  await test("target_mismatch", {raw: make({h: "x.us-west-2.rds.amazonaws.com", p: 5432, u: "reader"}),
    facts: {kind: "rds", kind_matches: false, host_matches: false, project_matches: false}});
  await test("target_mismatch", {raw: make({p: 5433}), facts: {kind: "other", kind_matches: false}});
  if (direct) {
    await test("target_mismatch", {raw: make({p: 6543}), facts: {kind: "direct_6543", kind_matches: false}});
    await test("target_mismatch", {raw: make({h: `db.${other}.supabase.co`}), facts: {host_matches: false, project_matches: false}});
    // The likely real case: the right project through the pooler.
    for (const [p, kind] of [[5432, "session_pooler"], [6543, "transaction_pooler"]])
      await test("target_mismatch", {raw: make({h: "aws-0-example.pooler.supabase.com", p, u: "reader." + project}),
        facts: {kind, kind_matches: false, host_matches: false}});
  } else {
    // The pooler host is shared, so another project on the same host must be refused.
    await test("target_mismatch", {raw: make({u: "reader." + other}), facts: {project_matches: false}});
    await test("target_mismatch", {raw: make({u: "reader"}), facts: {project_matches: false}});
    await test("target_mismatch", {raw: make({p: port === 5432 ? 6543 : 5432}),
      facts: {kind: port === 5432 ? "transaction_pooler" : "session_pooler", kind_matches: false}});
  }
  await test("uri_format", {raw: secret});
  await test("tls", {tls: false});
  await test("identity_mismatch", {identity: {db_user: "other"}});
  await test("identity_mismatch", {identity: {database: "other"}});
  await test("read_only", {identity: {read_only: "off"}});
  if (direct) await test("read_only", {identity: {default_read_only: "off"}});
  await test("session_settings", {identity: {lock_timeout: "0"}});
  await test("session_settings", {identity: {isolation: "read committed"}});
  await test("primary", {identity: {in_recovery: true}});
  await test("server_version", {identity: {version_num: "160000"}});

  const row = (state, count, exceptions = null) => ({state, files: String(count), exceptions});
  for (const ledger of [
    [row("already_applied", 1, files.pending.slice(0, 1)), good[0], row("pending", 5, files.pending.slice(1))],
    [good[0], row(applied ? "pending" : "already_applied", files.pending.length, files.pending)],
    [good[0], row(good[1].state, 6, [...files.pending].reverse())],
    [row("baseline_match", files.baseline - 1), row("missing_baseline", 1), good[1]],
    [row("baseline_match", files.baseline - 1), row("checksum_drift", 1), good[1]],
    [...good, row("extra", 1)],
    [row("extra", 3)],
  ]) await test("ledger_mismatch", {ledger});
  for (const ledger of [[row("other", 1)], [good[0], good[0]], [row("baseline_match", 0)], [good[0], row("pending", 1, ["private.sql"])]])
    await test("ledger_shape", {ledger});
  console.log("all probe checks passed");
})().catch((error) => { console.error(error); process.exitCode = 1; });
