"use strict";
// All driver and filesystem boundaries are fakes. No DNS or database access.
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const path = require("node:path");
const vm = require("node:vm");
const probe = require("node:fs").readFileSync(path.join(__dirname, "../connection-prod/probe.cjs"), "utf8");
const host = "db.abcdefghijklmnopqrst.supabase.co";
const script = probe.replace("34e352584eea6899dd1e754072cac5b607e75c405cf22d3229c0714b16847321",
  crypto.createHash("sha256").update(host).digest("hex"));
const secret = "SYNTHETIC_PRIVATE_VALUE";
const uri = "postgres://reader:" + secret + "@" + host + "/relaycontrol?sslmode=disable&options=unsafe";
async function test(stage, {code, raw = uri, identity = {}, tls = true} = {}) {
  let output = "", queries = 0, connections = 0;
  const result = new Promise((resolve, reject) => {
    const fs = {
      readFileSync(name) {
        if (name.includes("secrets") ? stage === "credential_mount" : stage === "ca_mount") throw Error(secret);
        return name.includes("secrets") ? raw : "synthetic CA";
      },
      writeSync(fd, chunk) { assert.equal(fd, 1); output += chunk; },
    };
    class Client {
      constructor(config) {
        try {
          assert.equal(config.ssl.rejectUnauthorized, true);
          assert.equal(config.ssl.minVersion, "TLSv1.2");
          assert.equal(config.ssl.servername, host);
          assert.equal(config.ssl.ca, "synthetic CA");
          assert.equal(config.host, host);
          assert.equal(config.port, 5432);
          assert.equal(config.password, secret);
          assert.match(config.options, /default_transaction_read_only=on/);
          assert(!config.options.includes("unsafe") && !config.connectionString);
        } catch (e) { reject(e); }
        this.connection = {stream: {encrypted: tls, authorized: tls}};
      }
      on() {}
      async connect() {
        connections++;
        if (code) throw Object.assign(Error(secret), {code});
      }
      async query(sql) {
        queries++;
        if (!/^SELECT current_database\(\)/.test(sql) || /;|\bFROM\b|ledger|migration|\block\b/i.test(sql))
          reject(Error("unexpected statement"));
        if (stage === "identity_query") throw Error(secret);
        return {rows: [{database: "relaycontrol", db_user: "reader", read_only: "on",
          default_read_only: "on", in_recovery: false, version_num: "170006", ...identity}]};
      }
      async end() { if (stage === "disconnect") throw Error(secret); }
    }
    vm.runInNewContext(script, {
      process: {on() {}, exit: resolve}, setTimeout() {}, URL,
      require(name) {
        if (name === "node:fs") return fs;
        if (name === "node:crypto") return {...crypto, X509Certificate: class {
          constructor() { if (stage === "ca_format") throw Error(secret); }
        }};
        if (name === "node:module") return {createRequire: () => () => {
          if (stage === "driver_load") throw Error(secret);
          return {Client};
        }};
        throw Error("unexpected dependency");
      },
    });
  });
  const exit = await result;
  assert.equal(exit, stage === "complete" ? 0 : 1);
  assert.deepEqual(JSON.parse(output), {check: "control_connection", ok: exit === 0, stage,
    retry_authorized: false, api_promotion_authorized: false});
  assert(!output.includes(secret));
  assert(connections <= 1 && queries <= 1);
  if (stage === "complete") assert(queries === 1 && connections === 1);
  if (stage === "target_mismatch" || stage === "uri_format") assert.equal(connections, 0);
}
(async () => {
  for (const stage of ["complete", "driver_load", "credential_mount", "ca_mount", "ca_format", "identity_query", "disconnect"]) await test(stage);
  for (const [code, stage] of Object.entries({ENOTFOUND:"dns", EHOSTUNREACH:"network", CERT_HAS_EXPIRED:"tls",
    "28P01":"authentication", "3D000":"database", ETIMEDOUT:"timeout", [secret]:"connect"})) await test(stage, {code});
  for (const raw of [uri.replace(host, "other"), uri.replace(host, host+":6543"), uri.replace("relaycontrol", "other")])
    await test("target_mismatch", {raw});
  await test("uri_format", {raw: secret});
  await test("tls", {tls: false});
  await test("identity_mismatch", {identity: {db_user: "other"}});
  await test("read_only", {identity: {default_read_only: "off"}});
  await test("primary", {identity: {in_recovery: true}});
  await test("server_version", {identity: {version_num: "160000"}});
  console.log("all probe checks passed");
})().catch(() => { process.exitCode = 1; });
