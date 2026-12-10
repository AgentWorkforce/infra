// Pure helpers of the databaseGuard.repair hooks: Secret value shapes, URLs,
// the SQL file loader, the fresh HoopDb role SQL and the digest narrative role
// finding. No dependencies beyond node:fs, so
// ci/agent-relay/db-repair/shape.test.mjs runs them without a cluster.
import { readFileSync, existsSync } from "node:fs";

/** Stops a repair hook with one line. */
export class RepairError extends Error {}
export function refuse(message) {
  throw new RepairError(message);
}

/** {raw, url, obj, shapeOk} from a Secret value for target t ({format, field}). */
export function readValue(t, raw) {
  if (raw === undefined || raw === null) return { raw: null, url: null, obj: null, shapeOk: false };
  const s = raw.trim();
  if (t.format === "json") {
    if (/^postgres(ql)?:\/\//iu.test(s)) return { raw, url: s, obj: null, shapeOk: false };
    try {
      const obj = JSON.parse(s);
      if (obj && typeof obj === "object" && !Array.isArray(obj)) {
        const v = obj[t.field];
        return { raw, url: typeof v === "string" ? v.trim() : null, obj, shapeOk: typeof v === "string" };
      }
    } catch {}
    return { raw, url: null, obj: null, shapeOk: false };
  }
  if (s.startsWith("{")) {
    try {
      const v = Object.values(JSON.parse(s)).find((x) => typeof x === "string" && /^postgres(ql)?:\/\//iu.test(x));
      return { raw, url: v ?? null, obj: null, shapeOk: false };
    } catch {}
    return { raw, url: null, obj: null, shapeOk: false };
  }
  return { raw, url: s, obj: null, shapeOk: true };
}

/** scheme and query of a postgres URL, or null. */
export function urlParts(url) {
  try {
    const u = new URL(url);
    if (!/^postgres(ql)?:$/u.test(u.protocol)) return null;
    return { scheme: u.protocol.slice(0, -1), search: u.search };
  } catch {
    return null;
  }
}

/** A service URL; the query of the URL it replaces is kept, with
 * sslmode=verify-full added when it names no sslmode. */
export function buildUrl({ scheme, login, password, host, port, database, search }) {
  const h = host.includes(":") ? `[${host}]` : host;
  let q = search || "";
  if (!/[?&]sslmode=/u.test(q)) q = q && q !== "?" ? `${q}&sslmode=verify-full` : "?sslmode=verify-full";
  return `${scheme}://${encodeURIComponent(login)}:${encodeURIComponent(password)}@${h}:${port}/${encodeURIComponent(database)}${q}`;
}

/**
 * The new Secret value for target t that holds url, or null when it already
 * does. JSON values keep every other field; a bare URL in a JSON key (or JSON
 * in a URL key) is rewritten in the shape the service reads.
 */
export function newValue(t, cur, url) {
  if (cur.shapeOk && cur.url === url) return null;
  if (t.format === "json") {
    const obj = cur.obj ? { ...cur.obj } : {};
    obj[t.field] = url;
    return JSON.stringify(obj);
  }
  return url;
}

/**
 * One supabase/bootstrap SQL file as text for the pg client: drops
 * `\set ON_ERROR_STOP 1` (one simple-query call stops at the first error and
 * rolls back), inlines `\ir <file>`, refuses any other psql meta-command.
 */
export function loadSql(dir, file, depth = 0) {
  if (depth > 4) refuse(`SQL include depth exceeded at ${file}`);
  const path = `${dir}/${file}`;
  if (!existsSync(path)) refuse(`the services image has no ${file} under supabase/bootstrap (databaseGuard.repair.sqlImage must be the release's sessions-pipeline image)`);
  const out = [];
  for (const line of readFileSync(path, "utf8").split("\n")) {
    if (/^\\set\s+ON_ERROR_STOP\s+(1|on)\s*$/iu.test(line)) continue;
    const inc = /^\\ir\s+(\S+)\s*$/u.exec(line);
    if (inc) {
      out.push(loadSql(dir, inc[1], depth + 1));
      continue;
    }
    if (/^\\/u.test(line)) refuse(`${file} uses a psql meta-command the repair does not run (${line.slice(0, 40)})`);
    out.push(line);
  }
  return out.join("\n");
}

/** rds-setup.sh post on the dedicated layout: drop the file's ALTER ROLE <role>
 * lines (hoopdb_owner may not alter roles) and refuse any other role DDL. */
export function filterRoleSql(text, role) {
  const out = text.split("\n").filter((l) => !l.startsWith(`ALTER ROLE ${role} `)).join("\n");
  // Any other top-level role DDL (ROLE or its alias USER, any case) is refused.
  if (/^[ \t]*(ALTER|CREATE)[ \t\r\n]+(ROLE|USER)([ \t\r\n]|$)/imu.test(out.replace(/\$([A-Za-z_]*)\$[\s\S]*?\$\1\$/gu, "")))
    refuse(`filtered SQL for ${role} still contains ALTER/CREATE ROLE or USER`);
  return out;
}

/**
 * The HoopDb migrate Job a rendered release manifest creates (the Job labelled
 * app.kubernetes.io/component: hoopdb-migrate), or null. The activation waits
 * for exactly this Job, never for whichever migrate Job happens to be newest:
 * during an upgrade the previous revision's completed Job can still exist
 * before the new one is created.
 */
export function migrateJobName(manifest) {
  for (const doc of manifest.split(/^---[ \t]*$/mu)) {
    if (!/^kind:[ \t]*Job[ \t]*$/mu.test(doc)) continue;
    if (!/^[ \t]+app\.kubernetes\.io\/component:[ \t]*["']?hoopdb-migrate["']?[ \t]*$/mu.test(doc)) continue;
    const m = /^metadata:[ \t]*\n(?:[ \t]+.*\n)*?[ \t]{2}name:[ \t]*["']?([a-z0-9][-a-z0-9.]*)["']?[ \t]*$/mu.exec(doc);
    if (m) return m[1];
  }
  return null;
}

/** The release JSON from a Helm 3 release Secret's data.release value. */
export function decodeHelmRelease(secretDataRelease, gunzip) {
  const inner = Buffer.from(Buffer.from(secretDataRelease, "base64").toString("utf8"), "base64");
  const raw = inner[0] === 0x1f && inner[1] === 0x8b ? gunzip(inner) : inner;
  return JSON.parse(raw.toString("utf8"));
}

export const DIGEST_NARRATIVE_ROLE = "bulls96_digest_narrative";
/** What the repair says about bulls96_digest_narrative: state is "login",
 * "nologin" or "absent"; enabled is databaseGuard.repair.digestNarrativeLogin
 * (or a configured narrative model). Returns [level, message]. */
export function digestNarrativeFinding(state, enabled) {
  const role = DIGEST_NARRATIVE_ROLE;
  if (state === "login" && !enabled) {
    return ["warning", `${role} can log in, but the digest narrative writer is not enabled (databaseGuard.repair.digestNarrativeLogin=false, no sessions-pipeline.sessionReadApi.digest.narrative.model): operator session erase refuses every delete (503 unsupported_storage) while it can. Fix, as the RDS master: ALTER ROLE ${role} NOLOGIN;`];
  }
  if (state === "nologin" && enabled) {
    return ["warning", `${role} is NOLOGIN, but the digest narrative writer is enabled (databaseGuard.repair.digestNarrativeLogin or sessions-pipeline.sessionReadApi.digest.narrative.model): the writer cannot sign in. Fix, as the RDS master: ALTER ROLE ${role} LOGIN; (operator session erase must stay off while it can)`];
  }
  if (state === "absent" && enabled) {
    return ["warning", `${role} does not exist, but the digest narrative writer is enabled (databaseGuard.repair.digestNarrativeLogin or sessions-pipeline.sessionReadApi.digest.narrative.model): the writer cannot sign in. Create it as the RDS master the way scripts/selfhost/rds-setup.sh pre does (PROVISION_DIGEST_NARRATIVE_LOGIN=1), or turn the writer off`];
  }
  if (state === "absent") return ["ok", `${role}: not created yet`];
  return ["ok", `${role}: ${state === "login" ? "LOGIN (digest narrative writer enabled)" : "NOLOGIN (operator session erase is not blocked by it)"}`];
}

/** rds-setup.sh pre's PostgreSQL 16+ fresh HoopDb transaction: a disposable
 * role creator makes every role, hands the database to hoopdb_owner, and is
 * dropped. bulls96_digest_narrative is NOLOGIN (password set) unless
 * digestNarrativeLogin: operator session erase refuses deletes while it can log in. */
export function hoopDbSql(lit, hdb, pw, { digestNarrativeLogin = false } = {}) {
  const login = (r) => `CREATE ROLE ${r} LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD ${lit(pw[r])};`;
  const passwordOnly = (r) => `CREATE ROLE ${r} NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD ${lit(pw[r])};`;
  const nologin = (r) => `CREATE ROLE ${r} NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;`;
  const timeouts = (r, idle, lock, stmt) => `ALTER ROLE ${r} SET idle_in_transaction_session_timeout = '${idle}';
ALTER ROLE ${r} SET lock_timeout = '${lock}';
ALTER ROLE ${r} SET statement_timeout = '${stmt}';`;
  return `BEGIN;
CREATE ROLE agent_relay_hoopdb_role_creator NOLOGIN NOINHERIT CREATEROLE NOSUPERUSER NOCREATEDB NOREPLICATION NOBYPASSRLS;
GRANT agent_relay_hoopdb_role_creator TO CURRENT_USER WITH INHERIT FALSE, SET TRUE;
SET LOCAL ROLE agent_relay_hoopdb_role_creator;
${nologin("anon")}
${nologin("authenticated")}
${nologin("service_role")}
${nologin("session_directory_search_worker")}
ALTER ROLE session_directory_search_worker SET statement_timeout = '2s';
${nologin("session_token_verifier")}
${nologin("bulls96_session_ingest_seeder")}
${nologin("bulls96_canonical_feature_producer")}
${nologin("bulls96_babysitter_retention")}
${timeouts("bulls96_babysitter_retention", "10s", "2s", "5s")}
${nologin("bulls96_session_erase_search")}
${timeouts("bulls96_session_erase_search", "10s", "2s", "5s")}
${login("hoopdb_owner")}
${login("sessions_pipeline_runtime")}
${login("search_consumer_runtime")}
ALTER ROLE search_consumer_runtime SET statement_timeout = '60s';
${login("bulls96_read_api")}
ALTER ROLE bulls96_read_api SET default_transaction_read_only = 'on';
ALTER ROLE bulls96_read_api SET statement_timeout = '2s';
${login("bulls96_session_ingest")}
${timeouts("bulls96_session_ingest", "10s", "2s", "5s")}
${login("buffered_search_feed_runtime")}
${timeouts("buffered_search_feed_runtime", "10s", "2s", "5s")}
${login("bulls96_acquisition_installer")}
${timeouts("bulls96_acquisition_installer", "10s", "2s", "5s")}
${login("bulls96_analysis_admit")}
ALTER ROLE bulls96_analysis_admit SET default_transaction_read_only = 'off';
ALTER ROLE bulls96_analysis_admit SET statement_timeout = '2s';
${(digestNarrativeLogin ? login : passwordOnly)("bulls96_digest_narrative")}
${timeouts("bulls96_digest_narrative", "10s", "2s", "5s")}
${login("bulls96_legacy_export_privacy")}
${timeouts("bulls96_legacy_export_privacy", "30s", "5s", "20s")}
${login("bulls96_privacy_eraser")}
${timeouts("bulls96_privacy_eraser", "10s", "2s", "5s")}
${login("bulls96_project_events")}
${timeouts("bulls96_project_events", "10s", "2s", "5s")}
GRANT hoopdb_owner TO agent_relay_hoopdb_role_creator WITH INHERIT FALSE, SET TRUE;
RESET ROLE;
ALTER DATABASE ${hdb} OWNER TO hoopdb_owner;
SET LOCAL ROLE hoopdb_owner;
REVOKE CREATE, TEMPORARY ON DATABASE ${hdb} FROM PUBLIC;
GRANT CONNECT ON DATABASE ${hdb} TO sessions_pipeline_runtime,
  bulls96_read_api, bulls96_session_ingest, buffered_search_feed_runtime,
  bulls96_acquisition_installer, bulls96_analysis_admit, bulls96_digest_narrative,
  bulls96_legacy_export_privacy, bulls96_privacy_eraser, bulls96_project_events;
CREATE SCHEMA sessions;
CREATE SCHEMA search_index;
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
RESET ROLE;
DROP ROLE agent_relay_hoopdb_role_creator;
COMMIT;`;
}
