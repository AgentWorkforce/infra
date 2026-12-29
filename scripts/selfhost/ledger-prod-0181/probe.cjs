"use strict";
// Read-only ledger check. Only fixed categories, counts, reviewed file names and one host hash leave this process.
// TARGET, FILES and SQL are filled in by ci_ledger_prod_0181.py; the rendered program is pinned by hash there.
const fs = require("node:fs");
const crypto = require("node:crypto");
const {createRequire} = require("node:module");
const TARGET = "@@TARGET@@";
const FILES = "@@FILES@@";
const SQL = "@@SQL@@";
let stage = "driver_load", finished = false;

function finish(category, facts = {}) {
  if (finished) return;
  finished = true;
  const ok = category === "complete";
  const result = {check: "control_ledger_0181", ok, stage: category, target: null, ledger: null, ...facts,
    retry_authorized: false, migration_authorized: false};
  fs.writeSync(1, JSON.stringify(result) + "\n");
  process.exit(ok ? 0 : 1);
}

function failure(error) {
  let reason = stage;
  const code = error?.code;
  if (stage === "connect") {
    if (["ENOTFOUND", "EAI_AGAIN", "ENODATA"].includes(code)) reason = "dns";
    else if (["ECONNREFUSED", "EHOSTUNREACH", "ENETUNREACH", "ECONNRESET", "EPIPE"].includes(code)) reason = "network";
    else if (code === "ETIMEDOUT" || error?.message === "timeout expired") reason = "timeout";
    else if (["28P01", "28000"].includes(code)) reason = "authentication";
    else if (code === "3D000") reason = "database";
    else if (typeof code === "string" && /^(ERR_TLS_|ERR_SSL_|CERT_|UNABLE_TO_|DEPTH_ZERO_|SELF_SIGNED_)/.test(code)) reason = "tls";
  } else if (stage === "ledger_query") {
    if (code === "42P01") reason = "ledger_missing";
    else if (code === "42501") reason = "ledger_permission";
    else if (["55P03", "57014"].includes(code)) reason = "ledger_timeout";
  }
  finish(reason);
}

process.on("uncaughtException", failure);
process.on("unhandledRejection", failure);
// After the connection, name the step that hung instead of blaming the network.
setTimeout(() => finish(stage === "connect" ? "timeout" : stage), 20000);

const sha256 = (value) => crypto.createHash("sha256").update(value).digest("hex");

// Compare every part of the target before any DNS lookup, so one refused run says all that differs.
function inspect(u, user) {
  const host = u.hostname.toLowerCase();
  const direct = /^db[.]([a-z0-9]{20})[.]supabase[.]co$/.exec(host);
  const pooler = /^[a-z0-9-]+[.]pooler[.]supabase[.]com$/.test(host);
  const port = u.port || "5432";
  let kind = "other";
  if (direct) kind = port === "5432" ? "direct" : port === "6543" ? "direct_6543" : "other";
  else if (pooler) kind = port === "5432" ? "session_pooler" : port === "6543" ? "transaction_pooler" : "other";
  else if (/[.]rds[.]amazonaws[.]com$/.test(host)) kind = "rds";
  // A pooler host is shared by many customers. Its user name carries the project, so pin that too.
  const pooled = pooler ? /^(.+)[.]([a-z0-9]{20})$/.exec(user) : null;
  const project = direct?.[1] ?? pooled?.[2];
  const facts = {
    kind,
    kind_matches: kind === TARGET.connection,
    host_matches: sha256(host) === TARGET.database_host_sha256,
    project_matches: project !== undefined && sha256("db." + project + ".supabase.co") === TARGET.project_host_sha256,
    database_matches: u.pathname === "/" + TARGET.database,
    host_sha256: sha256(host),
  };
  return {host, port: Number(port), role: pooled ? pooled[1] : user, facts,
    ok: facts.kind_matches && facts.host_matches && facts.project_matches && facts.database_matches};
}

function classify(rows) {
  const states = ["baseline_match", "pending", "already_applied", "missing_baseline", "checksum_drift", "extra"];
  const counts = Object.fromEntries(states.map((state) => [state, 0]));
  let pending = [], applied = [];
  for (const row of rows) {
    const count = Number(row.files);
    if (!states.includes(row.state) || counts[row.state] || !Number.isSafeInteger(count) || count < 1) throw Error();
    counts[row.state] = count;
    if (row.state === "pending") pending = row.exceptions;
    if (row.state === "already_applied") applied = row.exceptions;
  }
  // Both lists can only hold reviewed names, and names of any other row are never reported.
  for (const list of [pending, applied]) if (!Array.isArray(list) || list.some((name) => !FILES.pending.includes(name))) throw Error();
  const exact = counts.baseline_match === FILES.baseline && JSON.stringify(pending) === JSON.stringify(FILES.pending) &&
    states.slice(2).every((state) => counts[state] === 0);
  return {exact, ledger: {counts, pending, already_applied: applied}};
}

async function probe() {
  const {Client} = createRequire("/app/node_modules/relay-control/package.json")("pg");
  stage = "credential_mount";
  const raw = fs.readFileSync("/var/run/agent-relay/secrets/database-migrations-url", "utf8");
  stage = "ca_mount";
  const ca = fs.readFileSync("/etc/postgres-ca/ca.crt", "utf8");
  stage = "ca_format";
  new crypto.X509Certificate(ca);
  stage = "uri_format";
  const u = new URL(raw.trim());
  const user = decodeURIComponent(u.username), password = decodeURIComponent(u.password);
  if (!["postgres:", "postgresql:"].includes(u.protocol) || !user || !password || u.hash ||
      user.includes("\0") || password.includes("\0")) return finish(stage);
  stage = "target_mismatch";
  const target = inspect(u, user);
  if (!target.ok) return finish(stage, {target: target.facts});

  // Never pass the URI or its query parameters to the driver.
  stage = "connect";
  const direct = TARGET.connection === "direct";
  const client = new Client({host: target.host, port: target.port, database: TARGET.database, user, password,
    ssl: {ca, rejectUnauthorized: true, servername: target.host, minVersion: "TLSv1.2"},
    application_name: "control-ledger-check", connectionTimeoutMillis: 3000, query_timeout: 6000,
    // A pooler drops these. It also shares its backends, so never set anything there for the whole session.
    ...(direct && {options: "-c default_transaction_read_only=on -c statement_timeout=5000 -c lock_timeout=500 -c idle_in_transaction_session_timeout=5000"})});
  client.on("error", failure);
  await client.connect();
  stage = "tls";
  const socket = client.connection.stream;
  if (socket.encrypted !== true || socket.authorized !== true) return finish(stage);

  // Everything runs in one READ ONLY transaction, which a pooler keeps on one backend in either mode.
  stage = "begin";
  await client.query("BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY");
  await client.query("SET LOCAL lock_timeout='500ms'");
  await client.query("SET LOCAL statement_timeout='4s'");
  await client.query("SET LOCAL idle_in_transaction_session_timeout='5s'");
  stage = "identity_query";
  const {rows} = await client.query("SELECT current_database() AS database,current_user AS db_user,current_setting('transaction_read_only') AS read_only,current_setting('default_transaction_read_only') AS default_read_only,current_setting('transaction_isolation') AS isolation,current_setting('lock_timeout') AS lock_timeout,current_setting('statement_timeout') AS statement_timeout,pg_is_in_recovery() AS in_recovery,current_setting('server_version_num') AS version_num");
  const [row] = rows;
  if (rows.length !== 1 || row.database !== TARGET.database || row.db_user !== target.role) return finish("identity_mismatch");
  if (row.read_only !== "on" || (direct && row.default_read_only !== "on")) return finish("read_only");
  if (row.isolation !== "repeatable read" || row.lock_timeout !== "500ms" || row.statement_timeout !== "4s") return finish("session_settings");
  if (row.in_recovery !== false) return finish("primary");
  if (typeof row.version_num !== "string" || !/^17[0-9]{4}$/.test(row.version_num)) return finish("server_version");
  stage = "ledger_query";
  const audit = await client.query(SQL);
  stage = "ledger_shape";
  const {exact, ledger} = classify(audit.rows);
  stage = "disconnect";
  await client.query("ROLLBACK");
  await client.end();
  finish(exact ? "complete" : "ledger_mismatch", {ledger});
}
probe().catch(failure);
