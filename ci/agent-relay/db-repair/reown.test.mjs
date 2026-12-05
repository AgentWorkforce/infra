// Unit tests of databaseGuard.repair.reownMasterObjects
// (charts/agent-relay/files/db-repair/reown.mjs): the decision, and the one
// transaction it runs, against a fake pg client.
//   node --test ci/agent-relay/db-repair/reown.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { ownershipDecision, reownMasterObjects, REOWN_DO, RELAYCAST_RUNTIME_GRANTS, FOREIGN_OWNED_RELATIONS_SQL, MASTER_OTHER_OBJECTS_SQL } from "../../../charts/agent-relay/files/db-repair/reown.mjs";
import { RepairError } from "../../../charts/agent-relay/files/db-repair/shape.mjs";

const base = { db: "relaycontrol", owner: "control_owner", master: "postgres" };

test("nothing owned by another login: nothing to do", () => {
  assert.deepEqual(ownershipDecision({ ...base, rows: [], reown: false }), { action: "ok" });
  assert.deepEqual(ownershipDecision({ ...base, rows: [], reown: true }), { action: "ok" });
});

test("master-owned tables, flag off: refused, and the message names the flag and keeps the reset path", () => {
  const d = ownershipDecision({ ...base, rows: [{ owner: "postgres", n: 110 }], reown: false });
  assert.equal(d.action, "refuse");
  assert.match(d.message, /110 relation\(s\) owned by "postgres"/u);
  assert.match(d.message, /--set databaseGuard\.repair\.reownMasterObjects=true/u);
  assert.match(d.message, /nothing dropped, every row kept/u);
  assert.match(d.message, /configure-rds\.sh --reset-databases/u);
});

test("master-owned schemas, types or routines alone are named as objects, not tables", () => {
  const d = ownershipDecision({ ...base, rows: [{ owner: "postgres", n: 3, kind: "schema/type/routine object(s)" }], reown: false });
  assert.match(d.message, /3 schema\/type\/routine object\(s\) owned by "postgres"/u);
  assert.doesNotMatch(d.message, /relation\(s\)/u);
});

test("master-owned tables, flag on: re-owned", () => {
  assert.deepEqual(ownershipDecision({ ...base, rows: [{ owner: "postgres", n: 110 }], reown: true }), { action: "reown", n: 110 });
});

test("another login's tables are refused even with the flag (and the flag is not offered)", () => {
  for (const rows of [[{ owner: "someone_else", n: 3 }], [{ owner: "postgres", n: 110 }, { owner: "someone_else", n: 1 }]]) {
    const d = ownershipDecision({ ...base, rows, reown: true });
    assert.equal(d.action, "refuse");
    assert.match(d.message, /only objects the master login "postgres" owns, never another login's/u);
    assert.doesNotMatch(d.message, /reownMasterObjects=true/u);
  }
});

function fakeClient({ failOn, notice = "REOWNED schemas=1 relations=110 sequences=2 types=3 routines=0" } = {}) {
  const c = new EventEmitter();
  c.calls = [];
  c.query = async (sql, params) => {
    c.calls.push({ sql: sql.slice(0, 40), params });
    if (failOn && sql.startsWith(failOn)) throw Object.assign(new Error("REOWN: the master login still owns 1 object(s)"), { code: "P0001" });
    if (sql.startsWith("DO $reown$") && notice) c.emit("notice", { message: notice });
    return { rows: [] };
  };
  return c;
}

test("one transaction: BEGIN, lock timeout, the owner as a bound parameter, the DO block, COMMIT", async () => {
  const c = fakeClient();
  const moved = await reownMasterObjects(c, "relaycontrol", "control_owner");
  assert.equal(moved, "schemas=1 relations=110 sequences=2 types=3 routines=0");
  assert.deepEqual(c.calls.map((x) => x.sql.split(" ")[0]), ["BEGIN", "SET", "SELECT", "DO", "COMMIT"]);
  // A lock it cannot get within 30 s fails the repair instead of blocking it.
  assert.equal(c.calls[1].sql, "SET LOCAL lock_timeout = '30s'".slice(0, 40));
  assert.deepEqual(c.calls[2].params, ["control_owner"]);
  assert.equal(c.listenerCount("notice"), 0);
});

test("relaycast: the runtime grants run inside the same transaction, as relaycast_owner, ledger read-only", async () => {
  const c = fakeClient();
  await reownMasterObjects(c, "relaycast", "relaycast_owner", { after: RELAYCAST_RUNTIME_GRANTS });
  const order = c.calls.map((x) => x.sql.split(" ")[0]);
  assert.deepEqual(order, ["BEGIN", "SET", "SELECT", "DO", "SET", "GRANT", "GRANT", "DO", "RESET", "COMMIT"]);
  assert.match(RELAYCAST_RUNTIME_GRANTS[0], /^SET LOCAL ROLE relaycast_owner$/u);
  assert.match(RELAYCAST_RUNTIME_GRANTS[3], /REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public\._engine_migrations FROM relaycast_runtime/u);
  assert.ok(!RELAYCAST_RUNTIME_GRANTS.some((s) => /TO PUBLIC|GRANT ALL/u.test(s)));
});

test("a failed grant after the re-own rolls the whole transaction back", async () => {
  const c = fakeClient({ failOn: "GRANT SELECT, USAGE" });
  await assert.rejects(reownMasterObjects(c, "relaycast", "relaycast_owner", { after: RELAYCAST_RUNTIME_GRANTS }), RepairError);
  assert.equal(c.calls.at(-1).sql, "ROLLBACK");
});

test("a failure rolls back and refuses, naming the database and owner", async () => {
  const c = fakeClient({ failOn: "DO $reown$" });
  await assert.rejects(reownMasterObjects(c, "relaycontrol", "control_owner"), (err) => {
    assert.ok(err instanceof RepairError);
    assert.match(err.message, /relaycontrol's master-owned objects to control_owner .*rolled back, nothing changed/u);
    return true;
  });
  assert.deepEqual(c.calls.map((x) => x.sql.split(" ")[0]), ["BEGIN", "SET", "SELECT", "DO", "ROLLBACK"]);
  assert.equal(c.listenerCount("notice"), 0);
});

test("no NOTICE from the DO block is not success", async () => {
  await assert.rejects(reownMasterObjects(fakeClient({ notice: "" }), "relaycast", "relaycast_owner"), RepairError);
});

test("the SQL never drops, refuses the master or a privileged owner, needs PostgreSQL 16 and checks what is left", () => {
  assert.doesNotMatch(REOWN_DO, /\bDROP\b|\bTRUNCATE\b|\bDELETE\b|REASSIGN OWNED/u);
  assert.match(REOWN_DO, /server_version_num'\)::int < 160000/u);
  assert.match(REOWN_DO, /tgt = current_user OR \(SELECT rolsuper OR rolcreaterole OR rolcreatedb/u);
  assert.match(REOWN_DO, /pg_catalog\.pg_shdepend/u);
  assert.match(REOWN_DO, /e\.deptype = 'e'/u); // extension members are left alone
  // The schema pattern reaches PostgreSQL as pg\_toast (a literal underscore).
  assert.ok(REOWN_DO.includes("NOT LIKE 'pg\\_toast%'"));
});

test("the decision counts standalone composite types the master owns, as REOWN_DO moves them", () => {
  // CREATE TYPE ... AS (...): typtype 'c' backed by a relkind 'c' class. The
  // relation count leaves relkind 'c' out, so the type count must include it,
  // or a composite-only database reads as nothing to do and stays the master's.
  // reown-postgres-test.sh runs this against real PostgreSQL 16-18.
  const composite = "(t.typtype = 'c' AND (SELECT relkind FROM pg_catalog.pg_class WHERE oid = t.typrelid) = 'c')";
  assert.ok(MASTER_OTHER_OBJECTS_SQL.includes(composite));
  assert.ok(REOWN_DO.includes(composite));
  assert.doesNotMatch(FOREIGN_OWNED_RELATIONS_SQL, /'c'/u);
});
