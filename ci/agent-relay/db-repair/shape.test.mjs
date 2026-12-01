// Unit tests of the databaseGuard.repair helpers (charts/agent-relay/files/db-repair/shape.mjs).
//   node --test ci/agent-relay/db-repair/shape.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { gzipSync, gunzipSync } from "node:zlib";
import { readValue, urlParts, buildUrl, newValue, loadSql, filterRoleSql, RepairError, migrateJobName, decodeHelmRelease } from "../../../charts/agent-relay/files/db-repair/shape.mjs";

const MANIFEST = `---
# Source: agent-relay/charts/relaycast/templates/migrate-job.yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: relaycast-migrate-bdac7e8c
  labels:
    app.kubernetes.io/component: migration
---
# Source: agent-relay/charts/sessions-pipeline/charts/worker/templates/jobs.yaml
apiVersion: batch/v1
kind: Job
metadata:
  labels:
    app.kubernetes.io/instance: agent-relay
    app.kubernetes.io/component: hoopdb-migrate
  name: agent-relay-worker-migrate-53425772
spec:
  template:
    metadata:
      name: not-this-one
`;

test("migrateJobName finds the rendered HoopDb migrate Job, not another Job", () => {
  assert.equal(migrateJobName(MANIFEST), "agent-relay-worker-migrate-53425772");
  assert.equal(migrateJobName(MANIFEST.replace("hoopdb-migrate", "other")), null);
});

test("decodeHelmRelease reads Helm 3's base64(gzip(json)) release record", () => {
  const helmValue = gzipSync(Buffer.from(JSON.stringify({ manifest: MANIFEST }))).toString("base64");
  const secretData = Buffer.from(helmValue).toString("base64");
  assert.equal(migrateJobName(decodeHelmRelease(secretData, gunzipSync).manifest), "agent-relay-worker-migrate-53425772");
});

const URL_T = { format: "url" };
const JSON_T = { format: "json", field: "hoopdb_url" };
const MASTER = "postgresql://postgres:pw@db.example:5432/hoopdb?sslmode=verify-full";

test("a bare URL in a URL key reads as is", () => {
  assert.deepEqual(readValue(URL_T, MASTER), { raw: MASTER, url: MASTER, obj: null, shapeOk: true });
});

test("a bare URL in a JSON key is found but has the wrong shape", () => {
  const r = readValue(JSON_T, MASTER);
  assert.equal(r.url, MASTER);
  assert.equal(r.shapeOk, false);
});

test("JSON keeps its other fields", () => {
  const raw = JSON.stringify({ hoopdb_url: MASTER, other: "keep" });
  const cur = readValue(JSON_T, raw);
  assert.equal(cur.shapeOk, true);
  const v = JSON.parse(newValue(JSON_T, cur, "postgresql://search_consumer_runtime:x@db.example:5432/hoopdb"));
  assert.deepEqual(v, { hoopdb_url: "postgresql://search_consumer_runtime:x@db.example:5432/hoopdb", other: "keep" });
});

test("a JSON key holding a bare URL is rewritten as JSON", () => {
  const cur = readValue(JSON_T, MASTER);
  assert.deepEqual(JSON.parse(newValue(JSON_T, cur, "postgresql://u:p@h:5432/hoopdb")), { hoopdb_url: "postgresql://u:p@h:5432/hoopdb" });
});

test("an unchanged value is not rewritten (a re-run is a no-op)", () => {
  assert.equal(newValue(URL_T, readValue(URL_T, MASTER), MASTER), null);
  assert.equal(newValue(JSON_T, readValue(JSON_T, JSON.stringify({ hoopdb_url: MASTER })), MASTER), null);
});

test("a missing or malformed value", () => {
  assert.equal(readValue(URL_T, undefined).url, null);
  assert.equal(readValue(JSON_T, "{not json").url, null);
  assert.equal(newValue(URL_T, readValue(URL_T, undefined), MASTER), MASTER);
});

test("JSON in a URL key: the URL is found, rewritten bare", () => {
  const cur = readValue(URL_T, JSON.stringify({ url: MASTER }));
  assert.equal(cur.url, MASTER);
  assert.equal(newValue(URL_T, cur, MASTER), MASTER);
});

test("URLs keep their scheme and query; verify-full by default", () => {
  assert.deepEqual(urlParts("postgres://a:b@h:5432/d?sslmode=require"), { scheme: "postgres", search: "?sslmode=require" });
  assert.equal(urlParts("mysql://h/d"), null);
  assert.equal(buildUrl({ scheme: "postgres", login: "relaycast_owner", password: "ab12", host: "h.rds.amazonaws.com", port: 5432, database: "relaycast" }),
    "postgres://relaycast_owner:ab12@h.rds.amazonaws.com:5432/relaycast?sslmode=verify-full");
  assert.equal(buildUrl({ scheme: "postgresql", login: "u", password: "p", host: "::1", port: 5433, database: "d", search: "?a=b" }),
    "postgresql://u:p@[::1]:5433/d?a=b&sslmode=verify-full");
});

test("loadSql drops ON_ERROR_STOP, inlines \\ir and refuses other meta-commands", () => {
  const dir = mkdtempSync(join(tmpdir(), "dbrepair-"));
  writeFileSync(join(dir, "a.sql"), "\\set ON_ERROR_STOP 1\nSELECT 1;\n\\ir b.sql\n");
  writeFileSync(join(dir, "b.sql"), "SELECT 2;\n");
  writeFileSync(join(dir, "c.sql"), "\\gexec\n");
  assert.equal(loadSql(dir, "a.sql"), "SELECT 1;\nSELECT 2;\n\n");
  assert.throws(() => loadSql(dir, "c.sql"), RepairError);
  assert.throws(() => loadSql(dir, "missing.sql"), RepairError);
});

test("filterRoleSql drops only the role's ALTER ROLE lines and refuses other role DDL", () => {
  const sql = "BEGIN;\nDO $r$ BEGIN\n    CREATE ROLE bulls96_read_api LOGIN;\nEND $r$;\nALTER ROLE bulls96_read_api LOGIN NOINHERIT;\nGRANT USAGE ON SCHEMA sessions TO bulls96_read_api;\nCOMMIT;";
  assert.equal(filterRoleSql(sql, "bulls96_read_api"),
    "BEGIN;\nDO $r$ BEGIN\n    CREATE ROLE bulls96_read_api LOGIN;\nEND $r$;\nGRANT USAGE ON SCHEMA sessions TO bulls96_read_api;\nCOMMIT;");
  assert.throws(() => filterRoleSql("ALTER ROLE other LOGIN;", "bulls96_read_api"), RepairError);
  assert.throws(() => filterRoleSql("alter\n  role bulls96_read_api\n  SUPERUSER;", "bulls96_read_api"), RepairError);
  assert.throws(() => filterRoleSql("CREATE USER x;", "bulls96_read_api"), RepairError);
});
