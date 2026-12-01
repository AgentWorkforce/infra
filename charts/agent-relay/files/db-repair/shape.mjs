// Pure helpers of the databaseGuard.repair hooks: Secret value shapes, URLs
// and the SQL file loader. No dependencies beyond node:fs, so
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
