// databaseGuard.repair, the pre-install/pre-upgrade hook (templates/db-repair.yaml).
//
// Heals an install whose Secrets log in as the database master (a hand-built
// install): in-cluster, it does what scripts/selfhost/rds-setup.sh pre does,
// with the dedicated hoopdb_owner layout (#485) only, then rewrites the
// database URLs in the Secrets the release already reads.
//
//   1. reads every database-URL key of the release (targets.json, the same
//      list the db-guard check uses) from the existing Secrets;
//   2. finds the master login: databaseGuard.repair.masterSecret, else a URL
//      that logs in as one of databaseGuard.masterLogins (or as another login
//      with CREATEROLE and CREATEDB);
//   3. refuses PostgreSQL older than 16, a HoopDb already migrated by the
//      master (legacy layout), and a Control/Relaycast database whose tables
//      another login owns. With databaseGuard.repair.reownMasterObjects, tables
//      the master owns there are handed to the dedicated owner in place
//      (reown.mjs) instead; another login's are still refused. It never drops
//      anything;
//   4. creates the databases, one owner and one runtime login per service
//      (generated passwords; a login whose Secret already holds a working
//      password keeps it), and the dedicated HoopDb owner layout;
//   5. merge-patches only the database-URL keys that change, in the shape each
//      service reads (bare URL, or the URL field of a JSON object whose other
//      fields are kept); every other key is untouched;
//   6. restarts the release's Deployments that read a changed Secret.
// A re-run changes nothing: it finds working logins and leaves them alone.
// Never prints a URL, a password or a Secret value.
import { randomBytes } from "node:crypto";
import { targets, parse, connect, connectProblem, pgTooOldMessage, MIN_SERVER_VERSION_NUM } from "./lib.mjs";
import { config, run, log, kube, nsPath, restartReaders, deleteFailedJobs } from "./common.mjs";
import { refuse, readValue, urlParts, buildUrl, newValue, loadSql } from "./shape.mjs";
import { ownershipDecision, reownMasterObjects, RELAYCAST_RUNTIME_GRANTS } from "./reown.mjs";

const MASTERS = new Set(JSON.parse(process.env.DB_GUARD_MASTER_LOGINS || "[]").map((m) => String(m).toLowerCase()));

// The login and database each role gets (rds-setup.sh write_credential_files).
export const ROLES = {
  "relay-control runtime": { login: "control_api_runtime", group: "control" },
  "relay-control migrations owner": { login: "control_owner", group: "control" },
  "relaycast owner": { login: "relaycast_owner", group: "relaycast", scheme: "postgres" },
  "relaycast runtime": { login: "relaycast_runtime", group: "relaycast", scheme: "postgres" },
  "HoopDb runtime": { login: "sessions_pipeline_runtime", group: "hoopdb" },
  "HoopDb owner": { login: "hoopdb_owner", group: "hoopdb" },
  "read API": { login: "bulls96_read_api", group: "hoopdb" },
  "ingest edge": { login: "bulls96_session_ingest", group: "hoopdb" },
  "search indexer runtime": { login: "search_consumer_runtime", group: "hoopdb" },
};
export const DEFAULT_DB = { control: "relaycontrol", relaycast: "relaycast", hoopdb: "hoopdb" };
const RESERVED_DB = new Set(["postgres", "template0", "template1", "rdsadmin"]);
// Every HoopDb login rds-setup.sh pre creates with a password; the ones no
// Secret target reads are stored next to the owner URL (hoopdb-login-url-<role>).
const HOOPDB_LOGINS = ["hoopdb_owner", "sessions_pipeline_runtime", "search_consumer_runtime", "bulls96_read_api",
  "bulls96_session_ingest", "buffered_search_feed_runtime", "bulls96_acquisition_installer", "bulls96_analysis_admit",
  "bulls96_digest_narrative", "bulls96_legacy_export_privacy", "bulls96_privacy_eraser", "bulls96_project_events"];
const HOOPDB_ROLES = ["anon", "authenticated", "service_role", "session_directory_search_worker", "session_token_verifier",
  "bulls96_session_ingest_seeder", "bulls96_canonical_feature_producer", "bulls96_babysitter_retention",
  "bulls96_session_erase_search", "agent_relay_hoopdb_role_creator", ...HOOPDB_LOGINS];

export const newPassword = () => randomBytes(24).toString("hex");

async function getSecret(name) {
  try {
    return await kube("GET", `${nsPath()}/secrets/${encodeURIComponent(name)}`);
  } catch (err) {
    if (err.status === 404) return null;
    throw err;
  }
}
const decode = (s, key) => (s?.data?.[key] === undefined ? undefined : Buffer.from(s.data[key], "base64").toString("utf8"));

// Errors that are about the login itself: a wrong password, a role or
// database that does not exist, a login not permitted. Anything else (a
// timeout, a network or TLS error) says nothing about the password.
const LOGIN_ERRORS = new Set(["28P01", "28000", "3D000", "42704"]);
async function tryLogin(t, c) {
  try {
    const client = await connect(t, c, "agent-relay-db-repair");
    await client.end().catch(() => {});
    return { ok: true };
  } catch (err) {
    return { ok: false, err, loginError: LOGIN_ERRORS.has(err?.code) };
  }
}

// Secret key holding the passwords this repair chose, written before any role
// is created or changed and removed once every URL key holds them, so a run
// that stops in between (a failed or conflicting Secret patch, a killed Pod)
// is finished by the next one instead of losing passwords nobody can reset.
export const PLAN_KEY = "db-repair-plan";

/**
 * Merge-patches Secret `name` with build(fresh Secret) -> {key: value|null}
 * (null removes the key). On HTTP 409 (changed since read) it reads the Secret
 * again and rebuilds, so a concurrent edit is merged, never overwritten.
 * Returns the keys written, or [] when nothing changes.
 */
async function patchSecret(name, build, { annotate = true } = {}) {
  for (let attempt = 1; ; attempt++) {
    const s = await getSecret(name);
    if (!s) refuse(`Secret ${name} disappeared during the repair`);
    const data = build(s);
    const keys = Object.keys(data);
    if (keys.length === 0) return [];
    const body = {
      metadata: {
        resourceVersion: s.metadata.resourceVersion,
        ...(annotate ? { annotations: { "agentworkforce.dev/db-repair": `revision ${config.revision} ${new Date().toISOString()}` } } : {}),
      },
      data: Object.fromEntries(keys.map((k) => [k, data[k] === null ? null : Buffer.from(data[k], "utf8").toString("base64")])),
    };
    try {
      await kube("PATCH", `${nsPath()}/secrets/${encodeURIComponent(name)}`, body, "application/merge-patch+json");
      return keys;
    } catch (err) {
      if (err.status === 409 && attempt < 5) continue;
      refuse(`could not update Secret ${name} (${err.message}); nothing is lost: run helm again and the repair finishes from its saved plan`);
    }
  }
}

async function main() {
  const rev = config.revision;
  log(`Agent Relay database login repair (databaseGuard.repair, release ${config.release}, revision ${rev})`);

  // 1. Every target's current value, from the Secrets themselves.
  const secrets = new Map();
  for (const name of [...new Set(targets.map((t) => t.secret))].sort()) {
    const s = await getSecret(name);
    if (!s) refuse(`Secret ${name} does not exist in namespace ${config.namespace}; the repair only rewrites keys of existing Secrets: create it (kubectl -n ${config.namespace} create secret generic ${name}) and run helm again`);
    const managed = (s.metadata.ownerReferences ?? []).some((o) => o.kind === "ExternalSecret")
      || Object.keys(s.metadata.labels ?? {}).some((l) => l.startsWith("reconcile.external-secrets.io/"));
    if (managed) refuse(`Secret ${name} is managed by External Secrets, which would overwrite the repair; fix its URLs in the external store`);
    secrets.set(name, s);
  }
  const items = targets.map((t) => {
    const spec = ROLES[t.role];
    if (!spec) refuse(`no login is defined for the ${t.role} (${t.secret}: ${t.key})`);
    const cur = readValue(t, decode(secrets.get(t.secret), t.key));
    const c = cur.url ? parse(cur.url) : null;
    return { t, spec, cur, c, parts: cur.url ? urlParts(cur.url) : null };
  });
  const seen = new Map();
  for (const it of items) {
    const id = `${it.t.secret}/${it.t.key}`;
    if (seen.has(id) && seen.get(id) !== it.spec.login) refuse(`${id} is read as two different logins (${seen.get(id)}, ${it.spec.login}); point one of them at another Secret or key`);
    seen.set(id, it.spec.login);
  }
  // The plan lives in the HoopDb owner's Secret (else the first one).
  const ownerItem = items.find((it) => it.spec.login === "hoopdb_owner" && it.t.format === "url") ?? items.find((it) => it.spec.group === "hoopdb") ?? items[0];
  const planSecret = ownerItem.t.secret;
  const readPlan = (s) => {
    try {
      return JSON.parse(decode(s, PLAN_KEY) ?? "{}");
    } catch {
      refuse(`Secret ${planSecret} key ${PLAN_KEY} (the repair's saved plan) is not JSON; restore it, or delete the key if no repair is in progress`);
    }
  };
  const savedPlan = readPlan(secrets.get(planSecret));
  const saved = savedPlan.logins ?? {};
  const pendingSaved = Array.isArray(savedPlan.pendingRestarts) ? savedPlan.pendingRestarts.filter((n) => secrets.has(n)) : [];
  if (Object.keys(saved).length || pendingSaved.length) log(`  found the saved plan of an earlier run in ${planSecret}: finishing it`);

  // 2. One database server.
  const servers = new Map();
  for (const it of items) if (it.c) servers.set(`${it.c.host.toLowerCase()}:${it.c.port}`, it);
  if (servers.size === 0) refuse("no Secret holds a postgres:// URL with a host, so the database server is unknown; put the master URL in any one of them and run helm again");
  if (servers.size > 1) refuse(`the Secrets point at more than one database server (${[...servers.keys()].map((s) => s.split(":")[0]).join(", ")}); the repair works on one server: point every URL at the same instance`);
  const ref = [...servers.values()][0];
  const server = { host: ref.c.host, port: ref.c.port };
  const caT = ref.t;

  // Database per service group: the name the Secrets use, else the default.
  const dbs = {};
  for (const group of Object.keys(DEFAULT_DB)) {
    const names = new Set(items.filter((it) => it.spec.group === group && it.c && !RESERVED_DB.has(it.c.database.toLowerCase())).map((it) => it.c.database));
    if (names.size > 1) refuse(`the ${group} URLs name more than one database (${[...names].join(", ")}); they must share one`);
    const unread = items.find((it) => it.spec.group === group && it.cur.url && !it.c);
    if (names.size === 0 && unread) refuse(`${unread.t.secret}: ${unread.t.key} holds a URL whose database cannot be read (not postgres://user:password@host:port/database); write it in that form (the master login is fine) and run helm again`);
    dbs[group] = [...names][0] ?? DEFAULT_DB[group];
  }
  const groups = [...new Set(items.map((it) => it.spec.group))];
  if (new Set(groups.map((g) => dbs[g])).size !== groups.length) refuse(`two services share one database (${groups.map((g) => `${g}=${dbs[g]}`).join(", ")}); each needs its own`);

  // 3. Which logins already work: the saved plan first, then the Secrets.
  const logins = new Map(); // login -> {group, items, candidates, working}
  for (const it of items) {
    const L = logins.get(it.spec.login) ?? { login: it.spec.login, group: it.spec.group, items: [], candidates: [] };
    L.items.push(it);
    if (it.c && it.c.user === it.spec.login && it.c.password && !L.candidates.includes(it.c.password)) L.candidates.push(it.c.password);
    logins.set(it.spec.login, L);
  }
  for (const L of logins.values()) {
    // A login an earlier repair kept for later (hoopdb-login-url-<login>, e.g.
    // the read API before it was enabled) is tried with its saved password:
    // on the dedicated layout the master cannot reset it.
    const kept = decode(secrets.get(planSecret), `hoopdb-login-url-${L.login}`);
    const kc = kept ? parse(kept.trim()) : null;
    const keptPw = kc && kc.user === L.login && kc.password ? [kc.password] : [];
    for (const password of [...(saved[L.login] ? [saved[L.login]] : []), ...keptPw, ...L.candidates]) {
      const c = { ...server, user: L.login, password, database: dbs[L.group] };
      const r = await tryLogin(L.items[0].t, c);
      if (r.ok) {
        L.working = password;
        break;
      }
      // Never decide a password is wrong (and reset it) on a connection error.
      if (!r.loginError) refuse(`could not check login ${L.login}: ${connectProblem(r.err, c, L.items[0].t)}; nothing was changed, run helm again once the database answers`);
    }
  }
  const allWorking = [...logins.values()].every((L) => L.working);

  // 4. The master login.
  let master = null;
  let masterFrom = "";
  const ms = config.masterSecret ?? {};
  if (ms.name) {
    const s = await getSecret(ms.name);
    if (!s) refuse(`databaseGuard.repair.masterSecret.name: Secret ${ms.name} does not exist in namespace ${config.namespace}`);
    const user = decode(s, ms.usernameKey)?.trim();
    const password = decode(s, ms.passwordKey);
    if (!user || !password) refuse(`Secret ${ms.name} needs non-empty keys ${ms.usernameKey} and ${ms.passwordKey} (the master username and password)`);
    // The master password goes only to the server the operator named, never
    // to whatever host a service Secret's URL points at.
    const pinned = (decode(s, ms.hostKey ?? "host")?.trim() || config.host || "").toLowerCase();
    if (!pinned) refuse(`databaseGuard.repair.masterSecret needs the database host it belongs to: add a ${ms.hostKey ?? "host"} key to Secret ${ms.name}, or set databaseGuard.repair.host (the RDS endpoint), so the master password is sent only to that server`);
    if (pinned !== server.host.toLowerCase()) refuse(`the Secrets' URLs point at ${server.host}, but the master login in Secret ${ms.name} is for ${pinned}; refusing to send it elsewhere: point the URLs at ${pinned}, or fix the host`);
    const c = { ...server, user, password, database: "postgres" };
    const r = await tryLogin(caT, c);
    if (!r.ok) refuse(`the master login in Secret ${ms.name} was refused: ${connectProblem(r.err, c, caT)}`);
    master = c;
    masterFrom = `Secret ${ms.name}`;
  } else {
    const dedicated = new Set(Object.values(ROLES).map((r) => r.login));
    const cands = [];
    for (const it of items) {
      if (!it.c || dedicated.has(it.c.user)) continue;
      if (cands.some((c) => c.user === it.c.user && c.password === it.c.password)) continue;
      cands.push({ ...it.c, from: `${it.t.secret}: ${it.t.key}`, named: MASTERS.has(it.c.user.toLowerCase()) });
    }
    cands.sort((a, b) => Number(b.named) - Number(a.named));
    for (const cand of cands) {
      for (const database of ["postgres", cand.database]) {
        let client;
        try {
          client = await connect(caT, { ...server, user: cand.user, password: cand.password, database }, "agent-relay-db-repair");
        } catch {
          continue;
        }
        try {
          const row = (await client.query("SELECT rolcreaterole, rolcreatedb FROM pg_catalog.pg_roles WHERE rolname = current_user")).rows[0];
          if (cand.named || (row?.rolcreaterole && row?.rolcreatedb)) {
            master = { ...server, user: cand.user, password: cand.password, database };
            masterFrom = cand.from;
          }
        } finally {
          await client.end().catch(() => {});
        }
        break;
      }
      if (master) break;
    }
  }

  const plan = new Map(); // login -> {password, action, set}
  const extra = {}; // HoopDb logins no target reads: login -> password
  for (const [login, password] of Object.entries(saved)) if (!logins.has(login) && HOOPDB_LOGINS.includes(login)) extra[login] = password;

  if (!master) {
    if (!allWorking) {
      refuse("no master login to repair with: no Secret URL logs in as the database master (databaseGuard.masterLogins, or a login with CREATEROLE and CREATEDB), "
        + "and databaseGuard.repair.masterSecret is unset. Create a Secret with the master's username and password "
        + `(kubectl -n ${config.namespace} create secret generic rds-master --from-literal=username=postgres --from-literal=password=... --from-literal=host=RDS_ENDPOINT) `
        + "and set databaseGuard.repair.masterSecret.name=rds-master");
    }
    // Every login works (from its Secret or the saved plan): no database change.
    const first = [...logins.values()][0];
    await versionCheck(first.items[0].t, { ...server, user: first.login, password: first.working, database: dbs[first.group] });
    for (const L of logins.values()) plan.set(L.login, { password: L.working, action: "kept (its password works)" });
  } else {
    log(`  master login: "${master.user}" (from ${masterFrom}); used for setup only, never written to a service URL`);
    await setupDatabase({ master, server, caT, dbs, groups, logins, plan, extra, saved, planSecret });
  }

  // 9. Every planned login logs in before any URL key changes.
  for (const [login, p] of plan) {
    const L = logins.get(login);
    const r = await tryLogin(L.items[0].t, { ...server, user: login, password: p.password, database: dbs[L.group] });
    if (!r.ok) refuse(`login ${login} does not work after setup: ${connectProblem(r.err, { ...server, user: login, database: dbs[L.group] }, L.items[0].t)}`);
  }

  // 10. Merge-patch only the URL keys that change; the plan's own Secret last,
  // where the same patch removes the plan.
  const want = new Map(); // secret -> [{it, url}]
  for (const it of items) {
    const p = plan.get(it.spec.login);
    const scheme = it.parts?.scheme ?? it.spec.scheme ?? "postgresql";
    // A URL that already says the same thing (login, password, host, effective
    // port, database) stays byte for byte: no rewrite, no restart.
    const same = it.c && it.c.user === it.spec.login && it.c.password === p.password && it.c.port === server.port
      && it.c.host.toLowerCase() === server.host.toLowerCase() && it.c.database === dbs[it.spec.group];
    const url = same ? it.cur.url : buildUrl({ scheme, login: it.spec.login, password: p.password, ...server, database: dbs[it.spec.group], search: it.parts?.search });
    if (!want.has(it.t.secret)) want.set(it.t.secret, []);
    want.get(it.t.secret).push({ it, url });
  }
  if (!want.has(planSecret)) want.set(planSecret, []);
  const order = [...want.keys()].filter((n) => n !== planSecret).concat(planSecret);
  // Which Secrets change, recorded in the plan before the first URL key is
  // written: their readers must restart (running pods keep the credentials they
  // started with), and a run that stops after a URL patch, before or during
  // the restarts, leaves the next run that list. Removed only once every
  // restart was requested.
  const willChange = order.filter((name) => want.get(name).some(({ it, url }) => newValue(it.t, it.cur, url) !== null)
    || (name === planSecret && Object.keys(extra).some((l) => decode(secrets.get(name), `hoopdb-login-url-${l}`) === undefined)));
  const restartSet = [...new Set([...pendingSaved, ...willChange])].sort();
  if (willChange.length) {
    await patchSecret(planSecret, (s) => ({ [PLAN_KEY]: JSON.stringify({ ...readPlan(s), revision: config.revision, pendingRestarts: restartSet }) }), { annotate: false });
  }
  const updated = new Map();
  for (const name of order) {
    const keys = await patchSecret(name, (s) => {
      const data = {};
      for (const { it, url } of want.get(name)) {
        const fresh = decode(s, it.t.key);
        if ((fresh ?? null) !== (it.cur.raw ?? null) && fresh !== url && readValue(it.t, fresh).url !== url)
          refuse(`${it.t.secret}: ${it.t.key} changed while the repair ran, so it was left as it is; check which value is right before running helm again (the repair then rewrites this key with its dedicated login)`);
        const v = newValue(it.t, readValue(it.t, fresh), url);
        if (v !== null) data[it.t.key] = v;
      }
      if (name === planSecret) {
        for (const [login, password] of Object.entries(extra)) {
          const key = `hoopdb-login-url-${login}`;
          if (decode(s, key) === undefined) data[key] = buildUrl({ scheme: "postgresql", login, password, ...server, database: dbs.hoopdb, search: ownerItem.parts?.search });
        }
        // Every URL key now holds its password: the plan keeps only the
        // restarts still owed (no passwords), or goes when none are.
        if (restartSet.length) data[PLAN_KEY] = JSON.stringify({ revision: config.revision, pendingRestarts: restartSet });
        else if (decode(s, PLAN_KEY) !== undefined) data[PLAN_KEY] = null;
        if (Object.keys(data).length === 1 && data[PLAN_KEY] === decode(s, PLAN_KEY)) delete data[PLAN_KEY];
      }
      return data;
    });
    const shown = keys.filter((k) => k !== PLAN_KEY);
    if (shown.length) updated.set(name, shown);
  }

  // 11. Report, and restart what reads a changed Secret.
  log("  LOGIN                        ACTION");
  for (const [login, p] of plan) log(`  ${login.padEnd(28)} ${p.action}`);
  for (const login of Object.keys(extra)) log(`  ${login.padEnd(28)} kept for optional features (${planSecret}: hoopdb-login-url-${login})`);
  if (restartSet.length === 0) {
    log("ok: every database URL already logs in as its own working login; no Secret changed");
    return;
  }
  for (const [name, keys] of updated) log(`  updated ${name}: ${keys.sort().join(", ")} (other keys kept)`);
  if (pendingSaved.length) log(`  restarts left by an earlier run: readers of ${pendingSaved.join(", ")}`);
  let restarted, manual, deleted;
  try {
    ({ restarted, manual } = await restartReaders(restartSet, { reason: `db-repair revision ${rev}`, allow: config.repairDeployments ?? [] }));
    deleted = await deleteFailedJobs(restartSet, { allow: config.repairJobs ?? [] });
  } catch (err) {
    refuse(`the Secrets are repaired, but restarting the Deployments or deleting the failed Jobs that read them failed (${err.message}); the plan is kept: run helm again and the repair finishes from it`);
  }
  if (restarted.length) log(`  restarted ${restarted.join(", ")} (they read a changed Secret)`);
  for (const cmd of manual) log(`  WARNING: not this release's at render time, so not restarted here; restart it: ${cmd}`);
  if (deleted.length) log(`  deleted failed or unfinished Job(s) ${deleted.join(", ")}: helm creates them again in this upgrade, with the repaired Secrets`);
  await patchSecret(planSecret, (s) => (decode(s, PLAN_KEY) === undefined ? {} : { [PLAN_KEY]: null }), { annotate: false });
  log(`ok: ${updated.size} Secret(s) now hold dedicated logins; the db-guard check verifies them next`);
}

/** Steps 5-8, as the master: checks, the saved plan, then databases and logins. */
async function setupDatabase({ master, server, caT, dbs, groups, logins, plan, extra, saved, planSecret }) {
  const admin = await connect(caT, master, "agent-relay-db-repair");
  const lit = (s) => admin.escapeLiteral(s);
  const id = (s) => admin.escapeIdentifier(s);
  const onDb = async (database, fn) => {
    const c = await connect(caT, { ...master, database }, "agent-relay-db-repair");
    try {
      return await fn(c);
    } finally {
      await c.end().catch(() => {});
    }
  };
  try {
    // 5. PostgreSQL 16+.
    const num = Number((await admin.query("SELECT current_setting('server_version_num') AS v")).rows[0].v);
    if (num < MIN_SERVER_VERSION_NUM) refuse(pgTooOldMessage(num));
    log(`  server: PostgreSQL ${Math.floor(num / 10000)} (${num})`);

    // 6. What exists already.
    const dbRows = (await admin.query("SELECT datname, pg_catalog.pg_get_userbyid(datdba) AS owner FROM pg_catalog.pg_database WHERE datname = ANY($1)",
      [groups.map((g) => dbs[g])])).rows;
    const dbOwner = Object.fromEntries(dbRows.map((r) => [r.datname, r.owner]));
    const roleRows = (await admin.query("SELECT rolname FROM pg_catalog.pg_roles WHERE rolname = ANY($1)",
      [[...new Set([...HOOPDB_ROLES, "control_owner", "control_api_runtime", "relaycast_owner", "relaycast_runtime"])]])).rows;
    const roleExists = new Set(roleRows.map((r) => r.rolname));

    let hoopLayout = null;
    if (groups.includes("hoopdb")) {
      const hdb = dbs.hoopdb;
      if (!Object.hasOwn(dbOwner, hdb)) {
        if (roleExists.has("session_directory_search_worker")) refuse(`this database server already belongs to another HoopDb install (role session_directory_search_worker exists, database ${hdb} does not); use a separate instance`);
        hoopLayout = "fresh";
      } else if (dbOwner[hdb] === "hoopdb_owner") {
        hoopLayout = "dedicated";
      } else if (dbOwner[hdb] === master.user) {
        const pristine = await onDb(hdb, async (c) => (await c.query(`SELECT to_regnamespace('sessions') IS NULL AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles
            WHERE rolname IN ('hoopdb_owner','sessions_pipeline_runtime','search_consumer_runtime','session_directory_search_worker')) AS p`)).rows[0].p);
        if (!pristine) refuse(`database ${hdb} was already migrated by the master login "${master.user}" (the legacy administrator-owned HoopDb layout); the repair builds only the dedicated hoopdb_owner layout and never converts or drops a database. If ${hdb} holds no data you need, drop it (scripts/selfhost/configure-rds.sh --reset-databases does) and run helm again; otherwise use a new PostgreSQL 16+ instance`);
        hoopLayout = "fresh";
      } else {
        refuse(`database ${hdb} is owned by "${dbOwner[hdb]}", neither the master login nor hoopdb_owner; refusing to change it`);
      }
      if (hoopLayout === "fresh") {
        const clash = HOOPDB_ROLES.filter((r) => roleExists.has(r));
        if (clash.length) refuse(`database ${hdb} is new or empty, but HoopDb roles already exist on this server (${clash.join(", ")}), left by another install or a partial setup; use a separate instance, or drop those roles first`);
      }
    }
    // Control and Relaycast: tables another login created (an earlier run as the
    // master) would make the dedicated owner's migrations fail. Refused, or with
    // reownMasterObjects, the master's handed to the owner once it exists (below).
    const reown = new Map(); // group -> number of master-owned relations
    for (const [group, owner] of [["control", "control_owner"], ["relaycast", "relaycast_owner"]]) {
      if (!groups.includes(group) || !Object.hasOwn(dbOwner, dbs[group])) continue;
      const rows = await onDb(dbs[group], async (c) => (await c.query(`SELECT pg_catalog.pg_get_userbyid(c.relowner) AS owner, count(*)::int AS n
          FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_toast%'
            AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
            AND pg_catalog.pg_get_userbyid(c.relowner) <> $1
            AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
          GROUP BY 1 ORDER BY 2 DESC`, [owner])).rows);
      // Schemas, types and routines the master owns there move with the re-own
      // too: with no master-owned relation, they alone still need it.
      const other = await onDb(dbs[group], async (c) => Number((await c.query(`SELECT
          (SELECT count(*) FROM pg_catalog.pg_namespace n WHERE n.nspowner = r.oid AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%')
        + (SELECT count(*) FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace WHERE t.typowner = r.oid AND t.typtype IN ('e', 'd', 'r', 'm')
             AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_type'::regclass AND d.objid = t.oid AND d.deptype = 'e'))
        + (SELECT count(*) FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace WHERE p.proowner = r.oid
             AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')) AS n
        FROM pg_catalog.pg_roles r WHERE r.rolname = $1`, [master.user])).rows[0]?.n ?? 0));
      if (other > 0 && !rows.some((r) => r.owner === master.user)) rows.push({ owner: master.user, n: other, kind: "schema/type/routine object(s)" });
      const d = ownershipDecision({ db: dbs[group], owner, master: master.user, rows, reown: config.reownMasterObjects === true });
      if (d.action === "refuse") refuse(d.message);
      if (d.action === "reown") {
        // Control's owner login is this release's only when it runs relay-control's
        // migrations (its owner URL is a target); otherwise refuse, before any change.
        if (!logins.has(owner)) refuse(`database ${dbs[group]} holds objects the master login owns, but this release does not run its migrations (no ${owner} URL among the targets: relay-control.migrations.enabled=false?), so it would hand them to a login it does not manage. Hand them to the login your migrations use, or turn the release's migrations on, then run helm again`);
        reown.set(group, d.n);
        log(`  ${dbs[group]}: ${d.n} object(s) owned by the master login; handed to ${owner} once it exists (reownMasterObjects)`);
      }
    }

    // 7. Passwords: keep what works; else the saved plan's, else the Secret's
    // own (no Secret change) when it looks generated, else a new one.
    for (const L of logins.values()) {
      if (L.working) {
        plan.set(L.login, { password: L.working, action: "kept (its password works)" });
        continue;
      }
      const reuse = saved[L.login] ?? L.candidates.find((p) => /^[0-9A-Za-z]{16,}$/u.test(p));
      plan.set(L.login, { password: reuse ?? newPassword(), action: roleExists.has(L.login) ? "password reset" : "created", set: true });
    }
    if (hoopLayout === "fresh") {
      for (const r of HOOPDB_LOGINS) if (!plan.has(r)) extra[r] = saved[r] ?? newPassword();
    }
    // Save the plan before any role is created or changed.
    // A saved password stays in the plan, even once it logs in, until the run
    // that writes every URL key ends (its last patch drops the passwords): a
    // retry that stops again must still find it.
    const toSave = { ...saved, ...Object.fromEntries([...plan].filter(([, p]) => p.set).map(([l, p]) => [l, p.password])), ...extra };
    const prev = JSON.stringify(Object.fromEntries(Object.entries(saved).sort()));
    if (Object.keys(toSave).length && JSON.stringify(Object.fromEntries(Object.entries(toSave).sort())) !== prev) {
      await patchSecret(planSecret, (s) => {
        let cur = {};
        try { cur = JSON.parse(decode(s, PLAN_KEY) ?? "{}"); } catch {}
        return { [PLAN_KEY]: JSON.stringify({ ...cur, revision: config.revision, logins: toSave }) };
      }, { annotate: false });
      log(`  saved the plan in ${planSecret} (${PLAN_KEY}) before changing any login`);
    }

    // 8. Databases and logins (rds-setup.sh pre).
    for (const g of groups) {
      if (Object.hasOwn(dbOwner, dbs[g])) continue;
      await admin.query(`CREATE DATABASE ${id(dbs[g])}`);
      log(`  database ${dbs[g]}: created`);
    }
    const ensureLogin = async (c, login) => {
      const p = plan.get(login);
      if (!p?.set) return;
      if (roleExists.has(login)) await c.query(`ALTER ROLE ${id(login)} PASSWORD ${lit(p.password)}`);
      else await c.query(`CREATE ROLE ${id(login)} LOGIN PASSWORD ${lit(p.password)}`);
    };
    if (groups.includes("control")) {
      const db = id(dbs.control);
      await onDb(dbs.control, async (c) => {
        await ensureLogin(c, "control_owner");
        await ensureLogin(c, "control_api_runtime");
        if (plan.has("control_owner")) {
          await c.query("GRANT control_owner TO CURRENT_USER WITH SET TRUE");
          await c.query(`ALTER DATABASE ${db} OWNER TO control_owner`);
        }
        if (plan.has("control_api_runtime")) await c.query(`GRANT CONNECT ON DATABASE ${db} TO control_api_runtime`);
        if (reown.has("control")) log(`  ${dbs.control}: re-owned to control_owner: ${await reownMasterObjects(c, dbs.control, "control_owner")}`);
      });
      log(`  ${dbs.control}: ready`);
    }
    if (groups.includes("relaycast")) {
      const db = id(dbs.relaycast);
      if (!plan.has("relaycast_owner") || !plan.has("relaycast_runtime")) refuse("relaycast needs both its owner and runtime URLs");
      await onDb(dbs.relaycast, async (c) => {
        await ensureLogin(c, "relaycast_owner");
        await ensureLogin(c, "relaycast_runtime");
        await c.query(`GRANT relaycast_owner TO CURRENT_USER WITH SET TRUE;
ALTER SCHEMA public OWNER TO relaycast_owner;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO relaycast_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE relaycast_owner IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO relaycast_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE relaycast_owner IN SCHEMA public GRANT SELECT, USAGE, UPDATE ON SEQUENCES TO relaycast_runtime;
REVOKE TEMP, CREATE ON DATABASE ${db} FROM PUBLIC;
GRANT TEMP ON DATABASE ${db} TO relaycast_owner;
GRANT CONNECT ON DATABASE ${db} TO relaycast_owner, relaycast_runtime;`);
        if (reown.has("relaycast")) log(`  ${dbs.relaycast}: re-owned to relaycast_owner: ${await reownMasterObjects(c, dbs.relaycast, "relaycast_owner", { after: RELAYCAST_RUNTIME_GRANTS })}`);
      });
      log(`  ${dbs.relaycast}: ready`);
    }
    if (hoopLayout === "fresh") {
      const pw = {};
      for (const r of HOOPDB_LOGINS) pw[r] = plan.get(r)?.password ?? extra[r];
      const hdb = id(dbs.hoopdb);
      await onDb(dbs.hoopdb, async (c) => {
        await c.query("CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA public; CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public; CREATE EXTENSION IF NOT EXISTS btree_gin WITH SCHEMA public;");
        await c.query(loadSql(config.sqlDir, "rds_owner_function_default_revoke.sql"));
        await c.query("ALTER DEFAULT PRIVILEGES FOR ROLE rds_superuser REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
        await c.query(hoopDbSql(lit, hdb, pw));
        const edges = Number((await c.query(`WITH protected(name) AS (SELECT unnest($1::text[]))
          SELECT count(*) AS n FROM pg_catalog.pg_auth_members m
          JOIN pg_catalog.pg_roles granted ON granted.oid = m.roleid JOIN pg_catalog.pg_roles member ON member.oid = m.member
          WHERE granted.rolname IN (SELECT name FROM protected) OR member.rolname IN (SELECT name FROM protected)`,
        [HOOPDB_ROLES.filter((r) => r !== "agent_relay_hoopdb_role_creator")])).rows[0].n);
        if (edges !== 0) refuse("the HoopDb roles have role membership edges after setup; refusing");
      });
      log(`  ${dbs.hoopdb}: dedicated hoopdb_owner layout created`);
    } else if (hoopLayout === "dedicated") {
      // A dedicated HoopDb login whose password no Secret or plan holds: the
      // master can reset it only where it has ADMIN on the role.
      const lost = [...plan].filter(([l, p]) => p.set && logins.get(l).group === "hoopdb");
      if (lost.length) {
        await onDb(dbs.hoopdb, async (c) => {
          for (const [login, p] of lost) {
            try {
              await c.query(`ALTER ROLE ${id(login)} PASSWORD ${lit(p.password)}`);
            } catch (err) {
              refuse(`login ${login} exists in the dedicated HoopDb layout, but no Secret holds a password that works for it and the master may not reset it (${err.code ?? ""} ${err.message}). Restore its URL from the configure-rds.sh credential files (~/.agent-relay-install/secret-files) or a backup of the Secret`);
            }
          }
        });
      }
      log(`  ${dbs.hoopdb}: dedicated hoopdb_owner layout already in place${lost.length ? `; reset ${lost.map(([l]) => l).join(", ")}` : "; left unchanged"}`);
    }
  } finally {
    await admin.end().catch(() => {});
  }
}

async function versionCheck(t, c) {
  const client = await connect(t, c, "agent-relay-db-repair");
  try {
    const num = Number((await client.query("SELECT current_setting('server_version_num') AS v")).rows[0].v);
    if (num < MIN_SERVER_VERSION_NUM) refuse(pgTooOldMessage(num));
  } finally {
    await client.end().catch(() => {});
  }
}

/** rds-setup.sh pre's PostgreSQL 16+ fresh HoopDb transaction: a disposable
 * role creator makes every role, hands the database to hoopdb_owner, and is
 * dropped. */
export function hoopDbSql(lit, hdb, pw) {
  const login = (r) => `CREATE ROLE ${r} LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD ${lit(pw[r])};`;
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
${login("bulls96_digest_narrative")}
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

if (process.argv[1]?.endsWith("repair.mjs")) await run(main, "AR_DB_REPAIR");
