// databaseGuard.repair and bulls96_digest_narrative (charts/agent-relay/files/db-repair/repair.mjs, helpers in shape.mjs):
// a fresh HoopDb gets the role NOLOGIN with its password set unless the narrative
// writer is enabled, and an existing role is reported, never changed.
//   node --test ci/agent-relay/db-repair/digest-narrative.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";

const { hoopDbSql, digestNarrativeFinding } = await import("../../../charts/agent-relay/files/db-repair/shape.mjs");

const lit = (s) => `'${s}'`;
const pw = new Proxy({}, { get: (_, r) => `pw-${String(r)}` });

test("a fresh HoopDb gets bulls96_digest_narrative NOLOGIN, with its password, timeouts and CONNECT", () => {
  const sql = hoopDbSql(lit, '"hoopdb"', pw);
  const create = sql.split("\n").find((l) => l.startsWith("CREATE ROLE bulls96_digest_narrative "));
  assert.equal(create, "CREATE ROLE bulls96_digest_narrative NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD 'pw-bulls96_digest_narrative';");
  assert.ok(sql.includes("ALTER ROLE bulls96_digest_narrative SET statement_timeout = '5s';"));
  assert.match(sql, /GRANT CONNECT ON DATABASE "hoopdb" TO [^;]*bulls96_digest_narrative/);
  // Every other password login is unchanged.
  assert.ok(sql.includes("CREATE ROLE bulls96_read_api LOGIN NOINHERIT"));
});

test("digestNarrativeLogin creates it LOGIN; nothing else in the transaction changes", () => {
  const off = hoopDbSql(lit, '"hoopdb"', pw);
  const on = hoopDbSql(lit, '"hoopdb"', pw, { digestNarrativeLogin: true });
  assert.ok(on.includes("CREATE ROLE bulls96_digest_narrative LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD 'pw-bulls96_digest_narrative';"));
  assert.equal(on.replace("bulls96_digest_narrative LOGIN", "bulls96_digest_narrative NOLOGIN"), off);
});

test("an existing role is reported with its fix", () => {
  const [level, msg] = digestNarrativeFinding("login", false);
  assert.equal(level, "warning");
  assert.match(msg, /operator session erase refuses every delete/);
  assert.match(msg, /ALTER ROLE bulls96_digest_narrative NOLOGIN;/);
  assert.equal(digestNarrativeFinding("nologin", true)[0], "warning");
  assert.match(digestNarrativeFinding("nologin", true)[1], /ALTER ROLE bulls96_digest_narrative LOGIN;/);
  assert.equal(digestNarrativeFinding("nologin", false)[0], "ok");
  assert.equal(digestNarrativeFinding("login", true)[0], "ok");
  assert.equal(digestNarrativeFinding("absent", false)[0], "ok");
  assert.equal(digestNarrativeFinding("absent", true)[0], "warning");
  assert.match(digestNarrativeFinding("absent", true)[1], /does not exist, but the digest narrative writer is enabled/);
});
