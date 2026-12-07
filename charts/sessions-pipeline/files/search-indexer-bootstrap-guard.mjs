import { readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
const CATALOG_RACE = /(?:tuple concurrently updated|concurrent catalog update)/u;

/** PostgreSQL reports concurrent role/catalog DDL as XX000. Match both the
 * stable SQLSTATE and its catalog-update text; unrelated bootstrap failures
 * must reach the Job immediately instead of being retried. */
export function isRetryableCatalogRace(output) {
  return /\bXX000\b/u.test(output) && CATALOG_RACE.test(output);
}

/** On an upgrade the bootstrap's DDL and grants run while the previous release's
 * indexer and consumers still hold locks on the same tables, so PostgreSQL can
 * pick the bootstrap as a deadlock victim (40P01, "deadlock detected"). It rolls
 * that transaction back, and the bootstrap is idempotent, so retry it. */
export function isRetryableDeadlock(output) {
  return /\b40P01\b/u.test(output) || /\bdeadlock detected\b/iu.test(output);
}

export function isRetryableConcurrency(output) {
  return isRetryableCatalogRace(output) || isRetryableDeadlock(output);
}

function positiveInteger(name, maximum) {
  const raw = process.env[name] ?? "";
  if (!/^[1-9][0-9]*$/u.test(raw)) throw new Error(`${name} must be a positive integer`);
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value > maximum) throw new Error(`${name} is out of range`);
  return value;
}

function boolean(name) {
  const raw = process.env[name];
  if (raw === "true") return true;
  if (raw === "false") return false;
  throw new Error(`${name} must be true or false`);
}

async function capture(stream, target) {
  const reader = stream.getReader();
  const decoder = new TextDecoder();
  let tail = "";
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    await Bun.write(target, value);
    tail = `${tail}${decoder.decode(value, { stream: true })}`.slice(-65_536);
  }
  return `${tail}${decoder.decode()}`.slice(-65_536);
}

async function runBootstrap() {
  const child = Bun.spawn(["/entrypoint.sh"], {
    env: process.env,
    stdin: "inherit",
    stdout: "pipe",
    stderr: "pipe",
  });
  const [code, stdout, stderr] = await Promise.all([
    child.exited,
    capture(child.stdout, Bun.stdout),
    capture(child.stderr, Bun.stderr),
  ]);
  return { code, output: `${stdout}\n${stderr}` };
}

// rds-setup.sh post activates and grants the search logins after the HoopDb
// migration; a bootstrap that ran first fails, and Helm reruns it only once the
// failed Job (same name) is gone.
export const ACTIVATION_FIX = "rds-setup.sh post activates and grants the search logins after the HoopDb migration. "
  + "Fix: run rds-setup.sh post (scripts/selfhost/configure-rds.sh does), then delete this search-indexer-bootstrap Job "
  + "(kubectl delete job <name>) and run helm upgrade again: the Job keeps its name, so helm alone does not rerun it.";
const ACTIVATION_FAILURE = /permission denied for (schema|table|relation)|is not permitted to log in|password authentication failed for user "search_consumer_runtime"|role "search_consumer_runtime" does not exist/iu;

// Leave time for another probe when a full interval no longer fits, including
// the supported poll==wait boundary. Millisecond rounding guarantees progress
// without extending the deadline or busy-looping on a fractional remainder.
function nextPollDelay(deadline, pollMilliseconds, now) {
  const remaining = deadline - now();
  return remaining > 0 ? Math.min(pollMilliseconds, Math.ceil(remaining / 2)) : 0;
}

/** One plain line naming why the bootstrap failed (no URLs with credentials). */
export function failureCause(output, opensearchUrl = "") {
  let host = "the OpenSearch endpoint";
  try { if (opensearchUrl) host = new URL(opensearchUrl).host; } catch {}
  const after = "Until this Job succeeds the search indexer reports \"permission denied for schema sessions\"; "
    + "after fixing, delete this Job and run helm upgrade again.";
  const se = /SearchIndexError: search index: (\w+)(?: \(([^)]+)\))?/u.exec(output);
  if (se) {
    const [, code, detail = ""] = se;
    if (detail === "network" || /timeout|ECONN|ENOTFOUND|EAI_AGAIN/u.test(detail))
      return `search bootstrap failed: OpenSearch ${host} unreachable (${detail}): check searchIndexer.search.opensearch.url, `
        + `the VPC/security group and Pod Identity. ${after}`;
    if (detail === "credentials")
      return `search bootstrap failed: no AWS credentials to sign OpenSearch ${host} requests (credentials): `
        + `create the EKS Pod Identity association (or IRSA role) for the search indexer's ServiceAccount. ${after}`;
    if (/401|unauthori[sz]ed/iu.test(`${code} ${detail}`))
      return `search bootstrap failed: OpenSearch ${host} rejected the request signature (${detail || code}): set `
        + `searchIndexer.search.opensearch.region (site.region) to the domain's region and check the Pod Identity credentials. ${after}`;
    if (/403|forbidden/iu.test(`${code} ${detail}`))
      return `search bootstrap failed: OpenSearch ${host} refused the request (${detail || code}): check the domain access policy allows `
        + `the search indexer's IAM role (es:ESHttp*); for a fine-grained access control 403 (security_exception), map the role in OpenSearch `
        + `(scripts/selfhost/opensearch-roles.sh in the infra repo); and check Pod Identity. ${after}`;
    return `search bootstrap failed: OpenSearch ${host}: ${code}${detail ? ` (${detail})` : ""}. ${after}`;
  }
  if (ACTIVATION_FAILURE.test(output)) return `search bootstrap failed before the search logins were activated. ${ACTIVATION_FIX}`;
  const last = output.trim().split("\n").map((l) => l.trim())
    .filter((l) => l && !/^at /u.test(l) && !/^\d+ \|/u.test(l) && !/^\^/u.test(l) && !/^Bun v\d/u.test(l) && !/postgres(ql)?:\/\//iu.test(l)).pop();
  return `search bootstrap failed${last ? `: ${last.slice(0, 300)}` : ""}`;
}

export async function waitForRuntimeRoleActivation(
  client,
  waitSeconds,
  pollSeconds,
  sleep = Bun.sleep,
  now = Date.now,
) {
  const deadline = now() + waitSeconds * 1000;
  for (;;) {
    const result = await client.query(
      "SELECT COALESCE((SELECT rolcanlogin FROM pg_catalog.pg_roles WHERE rolname='search_consumer_runtime'), false) AS ready",
    );
    if (result.rows[0]?.ready && now() <= deadline) return;
    const delay = nextPollDelay(deadline, pollSeconds * 1000, now);
    if (!delay) {
      throw new Error(
        `search-indexer bootstrap: timed out after ${waitSeconds}s waiting for search_consumer_runtime to become a LOGIN role `
        + `(it did not become LOGIN before the deadline). ${ACTIVATION_FIX}`,
      );
    }
    await sleep(delay);
  }
}

/** Older supported services images expose the same schema plan but not its
 * digests in expectedSchema(). Derive those digests from that image's local
 * SQL files; never discover or apply a migration against the database here. */
export async function packagedMigrationExpectation(migrations) {
  const value = await migrations.expectedSchema();
  const expected = { ...value, names: [...value.names] };
  if (expected.shas !== undefined) return expected;
  const steps = await migrations.plan({ shim: false, bootstrap: false, verify: false });
  if (JSON.stringify(steps.map(step => step.name)) !== JSON.stringify(expected.names))
    throw new Error("search-indexer bootstrap: packaged schema plan differs from its expectation");
  return { ...expected, shas: Object.fromEntries(steps.map(step => [step.name, createHash("sha256").update(readFileSync(step.path, "utf8")).digest("hex")])) };
}

/** A read-only prerequisite probe, using the services image's own migration
 * checksums/rename rules. The marker is evidence of the migrator's completed
 * verifiers, not a substitute for checking the ledger. No bootstrap DDL runs
 * until this returns true while the migrator lock is held. */
export async function migrationReadiness(client, expected, ledgerGuards) {
  const names = [...expected.names];
  const shas = { ...expected.shas };
  const generation = expected.generation;
  if (!names.length || new Set(names).size !== names.length
      || !/^[0-9a-f]{64}$/u.test(generation)
      || names.some(name => !/^(?:upstream|96bulls):[^/]+\.sql$/u.test(name) || !/^[0-9a-f]{64}$/u.test(shas[name])))
    throw new Error("search-indexer bootstrap: invalid packaged migration expectation");
  await client.query("BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY");
  try {
    await client.query("SET LOCAL statement_timeout = '5s'");
    const tables = await client.query("SELECT to_regclass('sessions.__96bulls_migrations') IS NOT NULL AS ledger, to_regclass('sessions.__96bulls_role_validation') IS NOT NULL AS marker");
    if (tables.rows[0]?.ledger !== true || tables.rows[0]?.marker !== true) return false;
    const rows = await client.query("SELECT name, sha256 FROM sessions.__96bulls_migrations");
    const physical = new Map(rows.rows.map(row => [row.name, row.sha256]));
    // Images predating migration renames have only physical names. Their
    // checksum-alias verifier is still used; newer images use their own
    // complete rename verdict, just like their worker readiness gate.
    if (ledgerGuards.resolveRenamedLedger !== undefined && typeof ledgerGuards.resolveRenamedLedger !== "function")
      throw new Error("search-indexer bootstrap: invalid packaged migration rename verifier");
    let effective = physical;
    if (ledgerGuards.resolveRenamedLedger !== undefined) {
      const resolved = ledgerGuards.resolveRenamedLedger(physical, name => shas[name]);
      // A matching expected ledger cannot override another refused historical
      // row. Images with the resolver must return its complete verdict.
      if (!Array.isArray(resolved?.refusals) || resolved.refusals.length > 0) return false;
      effective = resolved.effective;
    }
    if (names.some(name => !effective.has(name) || !ledgerGuards.migrationChecksumMatches(name, effective.get(name), shas[name]))) return false;
    const marker = await client.query("SELECT generation, status FROM sessions.__96bulls_role_validation WHERE name=$1", ["session_directory_search_worker"]);
    return marker.rows.length === 1 && marker.rows[0].status === "pass" && marker.rows[0].generation === generation;
  } finally {
    await client.query("ROLLBACK");
  }
}

export async function executeBootstrapGuard(client, config) {
  if (typeof config.migrationReady !== "function") throw new Error("search-indexer bootstrap: missing migration readiness probe");
  await client.connect();
  let locked = false;
  const now = config.now ?? (() => performance.now());
  const deadline = now() + config.roleWaitSeconds * 1000;
  try {
    if (config.waitForRuntimeRole) {
      config.log("search-indexer bootstrap: waiting for rds-setup post to activate search_consumer_runtime");
      await waitForRuntimeRoleActivation(
        { query: async sql => {
          const result = await client.query(sql);
          return { rows: result.rows };
        } },
        config.roleWaitSeconds,
        config.rolePollSeconds,
        config.sleep,
        config.now,
      );
    }
    // These are ordinary concurrent Jobs, not ordered Helm hooks. A bootstrap
    // can win the lock before the migrator has created its ledger. Never hold
    // it while waiting for migration readiness: the migrator needs it to make
    // progress. Once ready, retain it across the existing bootstrap/retry path.
    for (;;) {
      if (now() > deadline) throw new Error("search-indexer bootstrap: timed out waiting for the packaged migration generation to pass; bootstrap was not started");
      const result = await client.query("SELECT pg_try_advisory_lock(961996, 1) AS locked");
      locked = result.rows[0]?.locked === true;
      if (locked) {
        const ready = await config.migrationReady(client);
        if (ready && now() <= deadline) break;
        await client.query("SELECT pg_advisory_unlock(961996, 1)");
        locked = false;
      }
      const delay = nextPollDelay(deadline, config.rolePollSeconds * 1000, now);
      if (!delay)
        throw new Error("search-indexer bootstrap: timed out waiting for the packaged migration generation to pass; bootstrap was not started");
      await config.sleep(delay);
    }
    for (let attempt = 1; attempt <= config.maxAttempts; attempt += 1) {
      const result = await config.runBootstrap();
      if (result.code === 0) return 0;
      if (!isRetryableConcurrency(result.output) || attempt === config.maxAttempts) {
        const cause = failureCause(result.output ?? "", config.opensearchUrl);
        config.log(cause);
        config.recordCause?.(cause);
        return result.code || 1;
      }
      const kind = isRetryableDeadlock(result.output) ? "deadlock with the running release" : "catalog race";
      config.log(`search-indexer bootstrap: retrying PostgreSQL ${kind} (attempt ${attempt + 1}/${config.maxAttempts})`);
      await config.sleep(config.delaySeconds * 1000);
    }
    return 1;
  } finally {
    if (locked) await client.query("SELECT pg_advisory_unlock(961996, 1)").catch(() => {});
    await client.end().catch(() => {});
  }
}

async function main() {
  const maxAttempts = positiveInteger("SEARCH_BOOTSTRAP_CATALOG_RETRY_MAX_ATTEMPTS", 10);
  const delaySeconds = positiveInteger("SEARCH_BOOTSTRAP_CATALOG_RETRY_DELAY_SECONDS", 60);
  const waitForRuntimeRole = boolean("SEARCH_BOOTSTRAP_WAIT_FOR_RUNTIME_ROLE_LOGIN");
  const roleWaitSeconds = positiveInteger("SEARCH_BOOTSTRAP_RUNTIME_ROLE_WAIT_SECONDS", 840);
  const rolePollSeconds = positiveInteger("SEARCH_BOOTSTRAP_RUNTIME_ROLE_POLL_SECONDS", 60);
  if (rolePollSeconds > roleWaitSeconds) throw new Error("runtime role poll interval exceeds its wait deadline");
  const rawSecret = process.env.RELAYHISTORY_PIPELINE_CONSUMER_SECRET ?? "";
  let ownerUrl;
  try {
    const secret = JSON.parse(rawSecret);
    if (typeof secret.hoopdb_url !== "string" || !secret.hoopdb_url) throw new Error("missing URL");
    ownerUrl = secret.hoopdb_url;
  } catch {
    throw new Error("search-indexer bootstrap owner Secret is invalid");
  }

  const [{ default: pg }, tls, migrations, ledgerGuards] = await Promise.all([
    import("pg"),
    import("/app/src/shared/postgres-tls.ts"),
    import("/app/src/hoopdb/migrate.ts"),
    import("/app/src/hoopdb/migrate-guards.ts"),
  ]);
  const expected = await packagedMigrationExpectation(migrations);
  const lock = new pg.Client({
    connectionString: tls.postgresConnectionString(ownerUrl),
    ssl: tls.postgresTlsOptions(),
    application_name: "search-indexer-bootstrap-guard",
    connectionTimeoutMillis: 10_000,
    query_timeout: 10_000,
  });
  return executeBootstrapGuard(lock, {
    waitForRuntimeRole,
    roleWaitSeconds,
    rolePollSeconds,
    maxAttempts,
    delaySeconds,
    runBootstrap,
    migrationReady: client => migrationReadiness(client, expected, ledgerGuards),
    sleep: Bun.sleep,
    now: () => performance.now(),
    log: message => console.error(message),
    opensearchUrl: process.env.SEARCH_INDEX_OPENSEARCH_URL ?? "",
    // Kept in the Pod status (kubectl describe, helm test) after the log is gone.
    recordCause: cause => { try { writeFileSync("/dev/termination-log", cause.slice(0, 1000)); } catch {} },
  });
}

if (import.meta.main) process.exitCode = await main();
