"use strict";
// Only static categories ever leave this process, including driver startup errors.
const fs = require("node:fs");
const crypto = require("node:crypto");
const {createRequire} = require("node:module");
let stage = "driver_load", finished = false;

function finish(category) {
  if (finished) return;
  finished = true;
  const ok = category === "complete";
  const result = {check: "control_connection", ok, stage: category,
    retry_authorized: false, api_promotion_authorized: false};
  fs.writeSync(1, JSON.stringify(result) + "\n");
  process.exit(ok ? 0 : 1);
}

function failure(error) {
  let reason = stage;
  if (stage === "connect") {
    const code = error?.code;
    if (["ENOTFOUND", "EAI_AGAIN", "ENODATA"].includes(code)) reason = "dns";
    else if (["ECONNREFUSED", "EHOSTUNREACH", "ENETUNREACH", "ECONNRESET", "EPIPE"].includes(code)) reason = "network";
    else if (code === "ETIMEDOUT" || error?.message === "timeout expired") reason = "timeout";
    else if (["28P01", "28000"].includes(code)) reason = "authentication";
    else if (code === "3D000") reason = "database";
    else if (typeof code === "string" && /^(ERR_TLS_|ERR_SSL_|CERT_|UNABLE_TO_|DEPTH_ZERO_|SELF_SIGNED_)/.test(code)) reason = "tls";
  }
  finish(reason);
}

process.on("uncaughtException", failure);
process.on("unhandledRejection", failure);
setTimeout(() => finish("timeout"), 20000);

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
  const host = u.hostname.toLowerCase();
  const user = decodeURIComponent(u.username), password = decodeURIComponent(u.password);
  if (!["postgres:", "postgresql:"].includes(u.protocol) || !user || !password || u.hash ||
      user.includes("\0") || password.includes("\0")) return finish(stage);
  stage = "target_mismatch";
  if (!/^db[.][a-z0-9]{20}[.]supabase[.]co$/.test(host) ||
      crypto.createHash("sha256").update(host).digest("hex") !== "34e352584eea6899dd1e754072cac5b607e75c405cf22d3229c0714b16847321" ||
      (u.port && u.port !== "5432") || u.pathname !== "/relaycontrol") return finish(stage);

  // Never pass the URI or its query parameters to the driver.
  stage = "connect";
  const client = new Client({host, port: 5432, database: "relaycontrol", user, password,
    ssl: {ca, rejectUnauthorized: true, servername: host, minVersion: "TLSv1.2"},
    application_name: "control-connection-check", connectionTimeoutMillis: 3000, query_timeout: 6000,
    options: "-c default_transaction_read_only=on -c statement_timeout=5000 -c lock_timeout=500 -c idle_in_transaction_session_timeout=5000"});
  client.on("error", failure);
  await client.connect();
  stage = "tls";
  const socket = client.connection.stream;
  if (socket.encrypted !== true || socket.authorized !== true) return finish(stage);
  stage = "identity_query";
  const {rows} = await client.query("SELECT current_database() AS database,current_user AS db_user,current_setting('transaction_read_only') AS read_only,current_setting('default_transaction_read_only') AS default_read_only,pg_is_in_recovery() AS in_recovery,current_setting('server_version_num') AS version_num");
  if (rows.length !== 1 || rows[0].database !== "relaycontrol" || rows[0].db_user !== user) return finish("identity_mismatch");
  if (rows[0].read_only !== "on" || rows[0].default_read_only !== "on") return finish("read_only");
  if (rows[0].in_recovery !== false) return finish("primary");
  if (typeof rows[0].version_num !== "string" || !/^17[0-9]{4}$/.test(rows[0].version_num)) return finish("server_version");
  stage = "disconnect";
  await client.end();
  finish("complete");
}
probe().catch(failure);
