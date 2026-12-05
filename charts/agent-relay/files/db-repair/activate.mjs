// databaseGuard.repair, activation (templates/db-repair.yaml, Job
// <release>-db-activate-r<revision>): what scripts/selfhost/rds-setup.sh post
// does on the dedicated hoopdb_owner layout, in-cluster.
//
//   1. waits for exactly this revision's HoopDb migrate Job (its name from
//      Helm's release record) to succeed, as rds-setup.sh post requires
//      MIGRATION_JOB; a previous revision's completed Job never counts;
//   2. as hoopdb_owner: the read API grants (session_read_api_role.sql without
//      its ALTER ROLE lines), the ingest role check (session_ingest_role.sql
//      likewise), CONNECT, and each verify file from the services image;
//   3. checks that the read API, ingest and search logins log in;
//   4. restarts the release's Deployments that read the read API or ingest
//      Secret and are not ready (they crash-loop until these grants exist).
// An ordinary release Job, so helm upgrade --wait never waits on it; it is
// idempotent and reruns on every upgrade. Never prints a URL or a password.
import { targets, parse, connect, connectProblem, pgTooOldMessage, MIN_SERVER_VERSION_NUM } from "./lib.mjs";
import { gunzipSync } from "node:zlib";
import { config, run, log, kube, nsPath, restartReaders } from "./common.mjs";
import { refuse, filterRoleSql, loadSql, RepairError, migrateJobName, decodeHelmRelease } from "./shape.mjs";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** This revision's HoopDb migrate Job name, from Helm's own release record
 * (Secret sh.helm.release.v1.<release>.v<revision>, written before Helm creates
 * the release's objects); null when the release renders none. */
async function expectedMigrateJob() {
  const name = `sh.helm.release.v1.${config.release}.v${config.revision}`;
  const s = await kube("GET", `${nsPath()}/secrets/${encodeURIComponent(name)}`);
  if (!s?.data?.release) refuse(`Helm release record ${name} has no release data`);
  return migrateJobName(decodeHelmRelease(s.data.release, gunzipSync).manifest ?? "");
}

/** Complete | Failed | running for Job `name`, or null while it does not exist. */
async function jobState(name) {
  let j;
  try {
    j = await kube("GET", `/apis/batch/v1/namespaces/${encodeURIComponent(config.namespace)}/jobs/${encodeURIComponent(name)}`);
  } catch (err) {
    if (err.status === 404) return null;
    throw err;
  }
  if (j.metadata.labels?.["app.kubernetes.io/instance"] !== config.release) refuse(`Job ${name} does not belong to release ${config.release}`);
  const cond = Object.fromEntries((j.status?.conditions ?? []).filter((c) => c.status === "True").map((c) => [c.type, true]));
  return cond.Complete || (j.status?.succeeded ?? 0) >= 1 ? "Complete" : cond.Failed ? "Failed" : "running";
}

function loginUrl(name, field) {
  const raw = (process.env[name] ?? "").trim();
  if (!raw) return null;
  if (!field) return raw;
  try {
    return JSON.parse(raw)[field] ?? null;
  } catch {
    return null;
  }
}

async function main() {
  log(`Agent Relay database login activation (databaseGuard.repair, release ${config.release}, revision ${config.revision})`);
  const deadline = Date.now() + config.migrateWaitSeconds * 1000;
  let job = null;
  for (;;) {
    try {
      job = await expectedMigrateJob();
      break;
    } catch (err) {
      if (err instanceof RepairError) throw err;
      if (Date.now() > deadline) refuse(`could not read this revision's Helm release record (${err.message})`);
      await sleep(5000);
    }
  }
  if (!job) refuse("this release renders no HoopDb migrate Job (sessions-pipeline.worker.migrations.enabled=false?); run rds-setup.sh post after migrating HoopDb, or set databaseGuard.repair.activate.enabled=false");
  let announced = false;
  for (;;) {
    const state = await jobState(job);
    if (state === "Complete") break;
    if (state === "Failed") refuse(`the HoopDb migrate Job ${job} failed; read why with kubectl -n ${config.namespace} logs job/${job}, fix it, delete the Job and run helm upgrade again`);
    if (!announced) {
      log(`  waiting for this revision's HoopDb migrate Job ${job} (${state ?? "not created yet"})`);
      announced = true;
    }
    if (Date.now() > deadline) refuse(`timed out after ${config.migrateWaitSeconds}s waiting for the HoopDb migrate Job ${job}`);
    await sleep(5000);
  }
  log(`  HoopDb migrate Job ${job}: complete`);

  const ownerT = targets.find((t) => t.role === "HoopDb owner" && t.format === "url");
  const c = parse((process.env.HOOPDB_OWNER_URL ?? "").trim());
  if (!ownerT || !c) refuse("the HoopDb owner URL (HOOPDB_MIGRATION_URL) is missing or not a postgres:// URL");
  let owner;
  try {
    owner = await connect(ownerT, c, "agent-relay-db-activate");
  } catch (err) {
    refuse(`the HoopDb owner cannot log in: ${connectProblem(err, c, ownerT)}`);
  }
  try {
    const row = (await owner.query(`SELECT current_setting('server_version_num')::int AS v, current_user AS me,
      (SELECT pg_catalog.pg_get_userbyid(datdba) FROM pg_catalog.pg_database WHERE datname = current_database()) AS owner`)).rows[0];
    if (row.v < MIN_SERVER_VERSION_NUM) refuse(pgTooOldMessage(row.v));
    if (row.me !== "hoopdb_owner" || row.owner !== "hoopdb_owner") {
      refuse(`HoopDb is not on the dedicated hoopdb_owner layout (database owner "${row.owner}", owner URL logs in as "${row.me}"); the activation runs only there`);
    }
    const db = owner.escapeIdentifier(c.database);
    const dir = config.sqlDir;
    await owner.query(filterRoleSql(loadSql(dir, "session_read_api_role.sql"), "bulls96_read_api"));
    await owner.query(`GRANT CONNECT ON DATABASE ${db} TO bulls96_read_api`);
    await owner.query(loadSql(dir, "session_read_api_role_verify.sql"));
    log("  read API role: ok");
    await owner.query(filterRoleSql(loadSql(dir, "session_ingest_role.sql"), "bulls96_session_ingest"));
    await owner.query(`GRANT CONNECT ON DATABASE ${db} TO bulls96_session_ingest`);
    await owner.query(loadSql(dir, "session_ingest_role_verify.sql"));
    await owner.query(loadSql(dir, "session_ingest_verify.sql"));
    log("  ingest role: ok");
    const search = (await owner.query("SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'search_consumer_runtime'")).rowCount;
    if (!search) refuse("search_consumer_runtime does not exist: the migrations have not created it");
    log("  search consumer role: ok");
  } catch (err) {
    if (err instanceof RepairError) throw err;
    refuse(`activation SQL failed (${err?.code ?? ""} ${String(err?.message ?? err).replace(/postgres(ql)?:\/\/\S+/giu, "<url>").slice(0, 300)})`);
  } finally {
    await owner.end().catch(() => {});
  }

  for (const [env, field, role] of [["READ_API_LOGIN", "supabase_url", "read API"], ["INGEST_LOGIN", null, "ingest edge"], ["SEARCH_LOGIN", "hoopdb_url", "search indexer runtime"]]) {
    const t = targets.find((x) => x.role === role);
    const url = loginUrl(env, field);
    if (!t) continue;
    if (!url) refuse(`the ${role} URL (${t.secret}: ${t.key}) is missing or not in the shape the service reads; its login was not verified`);
    const lc = parse(url);
    if (!lc) refuse(`the ${role} URL (${t.secret}: ${t.key}) is not a postgres:// URL`);
    try {
      const cl = await connect(t, lc, "agent-relay-db-activate");
      await cl.end().catch(() => {});
      log(`  login ${lc.user}: ok`);
    } catch (err) {
      refuse(`the ${role} login cannot log in: ${connectProblem(err, lc, t)}`);
    }
  }

  const { restarted, manual } = await restartReaders(config.activateRestartSecrets ?? [], {
    onlyUnready: true, reason: `db-activate revision ${config.revision}`, allow: config.activateDeployments ?? [],
  });
  if (restarted.length) log(`  restarted ${restarted.join(", ")} (not ready before the grants)`);
  for (const cmd of manual) log(`  not restarted (not the read API or ingest edge); if it stays unready: ${cmd}`);
  log("ok: read API, ingest and search logins activated");
}

if (process.argv[1]?.endsWith("activate.mjs")) await run(main, "AR_DB_ACTIVATE");
