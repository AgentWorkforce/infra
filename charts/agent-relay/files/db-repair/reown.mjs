// databaseGuard.repair.reownMasterObjects (off by default): relay-control's or
// relaycast's migrations ran as the master login (an install whose Secrets
// held the master), so the master owns that database's tables. The dedicated
// owner's migrations cannot change them, and the repair refuses. On, the
// repair hands exactly those objects to the dedicated owner, in place:
//   - only the release's Control and Relaycast databases (never HoopDb);
//   - only objects the master login owns (another owner is still refused);
//   - in one transaction per database: schemas first (the new owner needs
//     CREATE on each object's schema), then tables, views, materialized views,
//     foreign tables, the sequences no table owns (a table's own move with
//     it), types and routines; extension members are left alone;
//   - if the master still owns anything else there afterwards, the whole
//     transaction rolls back and the repair refuses, naming it;
//   - nothing is dropped and every row is kept. PostgreSQL 16+ (the master
//     holds ADMIN on the owner it created, and SET on it from the repair).
// scripts/selfhost/configure-rds.sh --reown-master-objects runs the same SQL.
import { refuse } from "./shape.mjs";

/**
 * What to do about a Control/Relaycast database's objects not owned by its
 * dedicated owner. rows: [{owner, n}] (relations by owner).
 * Returns { action: "ok" } | { action: "reown", n } | { action: "refuse", message }.
 */
export function ownershipDecision({ db, owner, master, rows, reown }) {
  if (!rows.length) return { action: "ok" };
  const what = rows.map((r) => `${r.n} table(s) owned by "${r.owner}"`).join(", ");
  const others = rows.filter((r) => r.owner !== master);
  const n = rows.reduce((a, r) => a + Number(r.n), 0);
  if (others.length) {
    return { action: "refuse", message: `database ${db} already holds ${what}; the repair hands over only objects the master login "${master}" owns, never another login's. Re-own or drop those yourself, or, if ${db} holds no data you need, drop it (scripts/selfhost/configure-rds.sh --reset-databases does) and run helm again` };
  }
  if (!reown) {
    return { action: "refuse", message: `database ${db} already holds ${what}, created before its dedicated owner ${owner} existed (an earlier run as the master login). To hand them to ${owner} in place (nothing dropped, every row kept), run helm again with --set databaseGuard.repair.reownMasterObjects=true; or, if ${db} holds no data you need, drop it (scripts/selfhost/configure-rds.sh --reset-databases does) and run helm again` };
  }
  return { action: "reown", n };
}

// Run with the custom setting agent_relay.reown_owner = the dedicated owner.
// Raises (and so rolls back) on anything it cannot hand over; on success its
// NOTICE says what moved.
export const REOWN_DO = `DO $reown$
DECLARE
  tgt text := current_setting('agent_relay.reown_owner');
  me oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user);
  r record;
  n_sch int := 0; n_rel int := 0; n_seq int := 0; n_typ int := 0; n_fn int := 0;
  left_n int; left_list text;
BEGIN
  IF current_setting('server_version_num')::int < 160000 THEN
    RAISE EXCEPTION 'REOWN: PostgreSQL 16 or later is required';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = tgt) THEN
    RAISE EXCEPTION 'REOWN: role % does not exist', tgt;
  END IF;
  IF tgt = current_user OR (SELECT rolsuper OR rolcreaterole OR rolcreatedb FROM pg_catalog.pg_roles WHERE rolname = tgt) THEN
    RAISE EXCEPTION 'REOWN: % is not a dedicated owner login (it is the master, or has SUPERUSER, CREATEROLE or CREATEDB)', tgt;
  END IF;
  IF NOT pg_catalog.pg_has_role(current_user, tgt, 'SET') THEN
    RAISE EXCEPTION 'REOWN: the master login may not SET ROLE % (GRANT % TO CURRENT_USER WITH SET TRUE)', tgt, tgt;
  END IF;
  FOR r IN SELECT n.nspname FROM pg_catalog.pg_namespace n
           WHERE n.nspowner = me AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND n.nspname NOT LIKE 'pg\\_toast%' AND n.nspname NOT LIKE 'pg\\_temp\\_%'
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_namespace'::regclass AND e.objid = n.oid)
           ORDER BY 1 LOOP
    EXECUTE format('ALTER SCHEMA %I OWNER TO %I', r.nspname, tgt);
    n_sch := n_sch + 1;
  END LOOP;
  FOR r IN SELECT c.oid, c.relkind FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
           WHERE c.relowner = me AND c.relkind IN ('r', 'p', 'f', 'v', 'm')
             AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_toast%'
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_class'::regclass AND e.objid = c.oid)
           ORDER BY c.oid LOOP
    CONTINUE WHEN (SELECT relowner FROM pg_catalog.pg_class WHERE oid = r.oid) <> me;
    EXECUTE format('ALTER %s %s OWNER TO %I',
      CASE r.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END,
      r.oid::regclass, tgt);
    n_rel := n_rel + 1;
  END LOOP;
  FOR r IN SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
           WHERE c.relowner = me AND c.relkind = 'S'
             AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_class'::regclass AND e.objid = c.oid)
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_class'::regclass AND d.objid = c.oid
                               AND d.refclassid = 'pg_catalog.pg_class'::regclass AND d.deptype IN ('a', 'i'))
           ORDER BY c.oid LOOP
    EXECUTE format('ALTER SEQUENCE %s OWNER TO %I', r.oid::regclass, tgt);
    n_seq := n_seq + 1;
  END LOOP;
  FOR r IN SELECT t.oid, t.typtype FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
           WHERE t.typowner = me AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND (t.typtype IN ('e', 'd', 'r', 'm') OR (t.typtype = 'c' AND (SELECT relkind FROM pg_catalog.pg_class WHERE oid = t.typrelid) = 'c'))
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_type'::regclass AND e.objid = t.oid)
           ORDER BY t.typtype = 'm', t.oid LOOP
    CONTINUE WHEN (SELECT typowner FROM pg_catalog.pg_type WHERE oid = r.oid) <> me;
    EXECUTE format('ALTER %s %s OWNER TO %I', CASE r.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END, r.oid::regtype, tgt);
    n_typ := n_typ + 1;
  END LOOP;
  FOR r IN SELECT p.oid FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
           WHERE p.proowner = me AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_proc'::regclass AND e.objid = p.oid)
           ORDER BY p.oid LOOP
    EXECUTE format('ALTER ROUTINE %s OWNER TO %I', r.oid::regprocedure, tgt);
    n_fn := n_fn + 1;
  END LOOP;
  SELECT count(*), string_agg(pg_catalog.pg_describe_object(d.classid, d.objid, d.objsubid), '; ' ORDER BY d.classid, d.objid)
    INTO left_n, left_list
    FROM pg_catalog.pg_shdepend d
   WHERE d.dbid = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
     AND d.refclassid = 'pg_catalog.pg_authid'::regclass AND d.refobjid = me AND d.deptype = 'o'
     AND d.classid NOT IN ('pg_catalog.pg_extension'::regclass, 'pg_catalog.pg_default_acl'::regclass)
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = d.classid AND e.objid = d.objid);
  IF left_n > 0 THEN
    RAISE EXCEPTION 'REOWN: the master login still owns % object(s) this re-own does not move (%); the transaction was rolled back, nothing changed', left_n, left(left_list, 600);
  END IF;
  RAISE NOTICE 'REOWNED schemas=% relations=% sequences=% types=% routines=%', n_sch, n_rel, n_seq, n_typ, n_fn;
END
$reown$`;

/**
 * Hands the master's objects in the database `client` is connected to (as the
 * master) to `owner`, in one transaction. Returns the NOTICE's counts line.
 * Refuses (after a rollback) on any error.
 */
export async function reownMasterObjects(client, db, owner) {
  let moved = "";
  const onNotice = (n) => {
    const m = /^REOWNED (.*)$/u.exec(n?.message ?? "");
    if (m) moved = m[1];
  };
  client.on("notice", onNotice);
  try {
    await client.query("BEGIN");
    await client.query("SET LOCAL lock_timeout = '30s'");
    await client.query("SELECT pg_catalog.set_config('agent_relay.reown_owner', $1, true)", [owner]);
    await client.query(REOWN_DO);
    await client.query("COMMIT");
  } catch (err) {
    await client.query("ROLLBACK").catch(() => {});
    refuse(`could not hand database ${db}'s master-owned objects to ${owner} (${err.code ?? ""} ${err.message}); its transaction was rolled back, nothing changed`);
  } finally {
    client.removeListener("notice", onNotice);
  }
  if (!moved) refuse(`the re-own of database ${db} reported nothing; its transaction committed, run helm again to check it`);
  return moved;
}
