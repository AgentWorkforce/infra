"use strict";
const SQL = "@@SQL@@";
const EXPECTED_STATE = "@@STATE@@";
function validateIdentity(row, expected, urlUser) {
  if (!row || row.database !== expected.database || row.db_user !== urlUser || row.read_only !== "on" ||
      row.default_read_only !== "on" || row.in_recovery !== false || typeof row.version_num !== "string" || !/^17[0-9]{4}$/.test(row.version_num)) {
    throw new Error("database identity or read-only mismatch");
  }
}
function connectionConfig(raw, ca) {
  const u = new URL(raw.trim());
  const host = "agent-relay-staging-pg.clu8a8gkemp8.us-west-2.rds.amazonaws.com";
  if (!["postgres:", "postgresql:"].includes(u.protocol) || u.hostname !== host ||
      (u.port && u.port !== "5432") || u.pathname !== "/relaycontrol" || u.hash || !u.username || !u.password ||
      typeof ca !== "string" || !ca.includes("-----BEGIN CERTIFICATE-----")) throw new Error("connection target mismatch");
  // Deliberately ignore URI query parameters: they cannot override TLS or session restrictions.
  return {host, port:5432, database:"relaycontrol", user:decodeURIComponent(u.username), password:decodeURIComponent(u.password),
    ssl:{ca,rejectUnauthorized:true,servername:host,minVersion:"TLSv1.2"},
    application_name:"control-staging-ledger-0182", connectionTimeoutMillis:3000, query_timeout:6000,
    options:"-c default_transaction_read_only=on -c statement_timeout=5000 -c lock_timeout=500 -c idle_in_transaction_session_timeout=5000"};
}

function verifyRows(rows) {
  if (!Array.isArray(rows) || rows.length !== 2) throw new Error("unexpected audit groups");
  const baseline = rows.find(row => row.state === "baseline_match");
  const next = rows.find(row => row.state === EXPECTED_STATE);
  if (baseline?.files !== "173" || baseline.exceptions !== null || next?.files !== "1" ||
      !Array.isArray(next.exceptions) || next.exceptions.length !== 1 ||
      next.exceptions[0] !== "0182_mcp_chat_callback_timing.sql") throw new Error("ledger mismatch");
}

async function observe(client, config) {
  await client.connect();
  const stream = client.connection.stream;
  if (stream.encrypted !== true || stream.authorized !== true) throw new Error("TLS required");
  await client.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY");
  try {
    const identity = await client.query(`SELECT current_database() AS database, current_user AS db_user,
      current_setting('transaction_read_only') AS read_only,
      current_setting('default_transaction_read_only') AS default_read_only,
      pg_is_in_recovery() AS in_recovery, current_setting('server_version_num') AS version_num`);
    validateIdentity(identity.rows[0], config, config.user);
    const result = await client.query(SQL);
    verifyRows(result.rows);
  } finally {
    if ((await client.query("ROLLBACK")).command !== "ROLLBACK") throw new Error("rollback required");
  }
}

function fail() {
  process.stdout.write('{"ok":false,"reason":"diagnostic_failed"}\n');
  process.exit(1);
}
process.on("uncaughtException", fail);
process.on("unhandledRejection", fail);
const deadline = setTimeout(fail, 20000);
(async () => {
  const fs = require("node:fs");
  const {Client} = require("node:module").createRequire("/app/node_modules/relay-control/package.json")("pg");
  const config = connectionConfig(fs.readFileSync("/var/run/agent-relay/secrets/database-migrations-url","utf8"),
    fs.readFileSync("/etc/postgres-ca/ca.crt","utf8"));
  const client = new Client(config);
  try {
    await observe(client, config);
  } finally {
    await client.end();
  }
  clearTimeout(deadline);
  process.stdout.write(JSON.stringify({
    check: "control_staging_0182", ok: true, target_match: true, tls_verified: true, primary_pg17: true,
    read_only: true, sql_sha256: require("node:crypto").createHash("sha256").update(SQL).digest("hex"),
    baseline_matches: 173, transition: EXPECTED_STATE, new_names_exact_match: true,
    pending_count: EXPECTED_STATE === "pending" ? 1 : 0, new_matches: EXPECTED_STATE === "already_applied" ? 1 : 0,
    retry_authorized: false, api_promotion_authorized: false
  }) + "\n");
})().catch(fail);
