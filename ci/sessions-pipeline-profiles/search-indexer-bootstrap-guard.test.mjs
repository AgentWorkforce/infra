import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createHash } from "node:crypto";
import {
  executeBootstrapGuard,
  isRetryableCatalogRace,
  isRetryableConcurrency,
  isRetryableDeadlock,
  migrationReadiness,
  packagedMigrationExpectation,
  waitForRuntimeRoleActivation,
} from "../../charts/sessions-pipeline/files/search-indexer-bootstrap-guard.mjs";

describe("search indexer bootstrap catalog retry", () => {
  test("accepts only the two observed XX000 catalog race signatures", () => {
    assert.equal(isRetryableCatalogRace('error: tuple concurrently updated\n code: "XX000"'), true);
    assert.equal(isRetryableCatalogRace("XX000: heapam simple_heap_update: concurrent catalog update"), true);
  });

  test("does not retry generic internal or non-catalog failures", () => {
    assert.equal(isRetryableCatalogRace("XX000: unrelated internal error"), false);
    assert.equal(isRetryableCatalogRace("tuple concurrently updated"), false);
    assert.equal(isRetryableCatalogRace("42501: permission denied"), false);
  });
});

describe("search indexer bootstrap deadlock retry", () => {
  test("a PostgreSQL deadlock victim (40P01) is retryable", () => {
    // The exact cause the staging upgrade recorded in the Pod termination message.
    assert.equal(isRetryableDeadlock('search bootstrap failed: code: "40P01"'), true);
    assert.equal(isRetryableDeadlock("error: deadlock detected"), true);
    assert.equal(isRetryableConcurrency('code: "40P01"'), true);
    assert.equal(isRetryableConcurrency('error: tuple concurrently updated\n code: "XX000"'), true);
  });

  test("other SQLSTATEs are not", () => {
    assert.equal(isRetryableDeadlock('code: "40001"'), false);
    assert.equal(isRetryableDeadlock("42501: permission denied"), false);
    assert.equal(isRetryableConcurrency("XX000: unrelated internal error"), false);
  });
});

describe("bootstrap guard orchestration", () => {
  test("retries a deadlock against the running release, holding the lock, then succeeds", async () => {
    const logs = [];
    const queries = [];
    let runs = 0;
    let locked = false;
    const client = {
      connect: async () => {},
      end: async () => {},
      query: async sql => {
        queries.push(sql);
        if (sql.includes("pg_try_advisory_lock")) locked = true;
        if (sql.includes("pg_advisory_unlock")) locked = false;
        return { rows: [{ locked: true, ready: true }] };
      },
    };
    const code = await executeBootstrapGuard(client, {
      waitForRuntimeRole: false, roleWaitSeconds: 60, rolePollSeconds: 1, maxAttempts: 3, delaySeconds: 1,
      migrationReady: async () => true, sleep: async () => {}, now: () => 0, log: m => logs.push(m),
      runBootstrap: async () => (assert.equal(locked, true), ++runs === 1 ? { code: 1, output: 'error: deadlock detected\n code: "40P01"' } : { code: 0, output: "" }),
    });
    assert.equal(code, 0);
    assert.equal(runs, 2);
    assert.ok(logs.some(m => /retrying PostgreSQL deadlock/u.test(m)), logs.join("\n"));
    assert.equal(queries.filter(q => /pg_advisory_unlock/u.test(q)).length, 1);
    assert.equal(locked, false);
  });


  test("a bootstrap that ran before rds-setup post says what to do", async () => {
    const logs = [];
    const client = { connect: async () => {}, query: async () => ({ rows: [{ locked: true }] }), end: async () => {} };
    const code = await executeBootstrapGuard(client, {
      migrationReady: async () => true,
      waitForRuntimeRole: false, roleWaitSeconds: 10, rolePollSeconds: 1, maxAttempts: 3, delaySeconds: 1,
      runBootstrap: async () => ({ code: 1, output: "error: permission denied for schema sessions" }),
      sleep: async () => {}, now: () => 0, log: message => logs.push(message),
    });
    assert.equal(code, 1);
    assert.ok(logs.some(m => /rds-setup\.sh post/u.test(m) && /delete this search-indexer-bootstrap Job/u.test(m)), logs.join("\n"));
  });

  test("an unreachable OpenSearch is named, not blamed on the database", async () => {
    const logs = [];
    const causes = [];
    const client = { connect: async () => {}, query: async () => ({ rows: [{ locked: true }] }), end: async () => {} };
    await executeBootstrapGuard(client, {
      migrationReady: async () => true,
      waitForRuntimeRole: false, roleWaitSeconds: 10, rolePollSeconds: 1, maxAttempts: 1, delaySeconds: 1,
      runBootstrap: async () => ({ code: 1, output: "SearchIndexError: search index: unavailable (network)\n    at ensureSchema (opensearch.ts:516)" }),
      sleep: async () => {}, now: () => 0, log: message => logs.push(message),
      opensearchUrl: "https://vpc-search.us-east-1.es.amazonaws.com", recordCause: c => causes.push(c),
    });
    assert.match(causes[0], /OpenSearch vpc-search\.us-east-1\.es\.amazonaws\.com unreachable \(network\): check searchIndexer\.search\.opensearch\.url/u);
    assert.ok(!/rds-setup\.sh post/u.test(causes[0]));
  });

  test("missing AWS credentials and the Bun banner", async () => {
    const { failureCause } = await import("../../charts/sessions-pipeline/files/search-indexer-bootstrap-guard.mjs");
    const out = 'SearchIndexError: search index: unavailable (credentials)\n retryable: true,\n      at request (opensearch.ts:498:15)\n\nBun v1.4.2 (Linux arm64)';
    assert.match(failureCause(out, "https://vpc-x.es.amazonaws.com"), /no AWS credentials to sign OpenSearch vpc-x\.es\.amazonaws\.com requests.*Pod Identity association/u);
    assert.equal(failureCause("boom: something broke\n    at x\nBun v1.4.2 (Linux arm64)"), "search bootstrap failed: boom: something broke");
    assert.match(failureCause("SearchIndexError: search index: http_401 (unauthorized)\n"), /rejected the request signature .*region/u);
    assert.doesNotMatch(failureCause("SearchIndexError: search index: http_401 (unauthorized)\n"), /access policy|opensearch-roles/u);
    assert.match(failureCause("SearchIndexError: search index: http_403 (security_exception)\n"), /domain access policy.*opensearch-roles\.sh/u);
  });

  test("an unrelated failure gets no activation hint", async () => {
    const logs = [];
    const client = { connect: async () => {}, query: async () => ({ rows: [{ locked: true }] }), end: async () => {} };
    await executeBootstrapGuard(client, {
      migrationReady: async () => true,
      waitForRuntimeRole: false, roleWaitSeconds: 10, rolePollSeconds: 1, maxAttempts: 1, delaySeconds: 1,
      runBootstrap: async () => ({ code: 2, output: "opensearch: 403 Forbidden" }),
      sleep: async () => {}, now: () => 0, log: message => logs.push(message),
    });
    assert.ok(!logs.some(m => /rds-setup\.sh post/u.test(m)));
  });

  test("holds the migrator lock across an exact retry and always releases it", async () => {
    const calls = [];
    let locked = false;
    let ended = false;
    let attempts = 0;
    const client = {
      connect: async () => { calls.push("connect"); },
      query: async sql => {
        calls.push(sql);
        if (sql.includes("pg_try_advisory_lock")) locked = true;
        if (sql.includes("pg_advisory_unlock")) locked = false;
        return { rows: [{ locked: true }] };
      },
      end: async () => { ended = true; calls.push("end"); },
    };
    const sleeps = [];
    const code = await executeBootstrapGuard(client, {
      migrationReady: async () => true,
      waitForRuntimeRole: false,
      roleWaitSeconds: 10,
      rolePollSeconds: 1,
      maxAttempts: 3,
      delaySeconds: 2,
      runBootstrap: async () => {
        assert.equal(locked, true);
        attempts += 1;
        return attempts === 1
          ? { code: 1, output: 'XX000: tuple concurrently updated' }
          : { code: 0, output: "" };
      },
      sleep: async milliseconds => { sleeps.push(milliseconds); },
      now: () => 0,
      log: message => calls.push(message),
    });
    assert.equal(code, 0);
    assert.equal(attempts, 2);
    assert.deepEqual(sleeps, [2000]);
    assert.equal(locked, false);
    assert.equal(ended, true);
    assert.ok(calls.some(call => String(call).includes("pg_advisory_unlock")));
  });

  test("closes the owner connection when the post wait expires before locking", async () => {
    let ended = false;
    const client = {
      connect: async () => {},
      query: async sql => {
        assert.doesNotMatch(sql, /pg_advisory_lock/u);
        return { rows: [{ ready: false }] };
      },
      end: async () => { ended = true; },
    };
    let clock = 0;
    await assert.rejects(executeBootstrapGuard(client, {
      migrationReady: async () => true,
      waitForRuntimeRole: true,
      roleWaitSeconds: 1,
      rolePollSeconds: 1,
      maxAttempts: 1,
      delaySeconds: 1,
      runBootstrap: async () => ({ code: 0, output: "" }),
      sleep: async milliseconds => { clock += milliseconds; },
      now: () => clock,
      log: () => {},
    }), /did not become LOGIN before the deadline/u);
    assert.equal(ended, true);
  });
});

describe("managed-RDS post ordering", () => {
  test("equal wait/poll settings still allow activation after query latency", async () => {
    let clock = 0, probes = 0;
    await waitForRuntimeRoleActivation({ query: async () => {
      probes++;clock += 5;return { rows: [{ ready: clock >= 5000 }] };
    } }, 30, 30, async ms => { clock += ms; }, () => clock);
    assert.equal(probes, 2);assert.ok(clock >= 5000 && clock < 30000);
  });

  test("activation observed after the deadline is not accepted", async () => {
    let clock = 0;
    await assert.rejects(waitForRuntimeRoleActivation({ query: async () => {
      clock += 31000;return { rows: [{ ready: true }] };
    } }, 30, 30, async ms => { clock += ms; }, () => clock), /timed out after 30s/);
  });

  test("waits until rds-setup post activates the runtime login", async () => {
    const states = [false, false, true];
    const queries = [];
    const sleeps = [];
    await waitForRuntimeRoleActivation(
      { query: async (sql) => {
        queries.push(sql);
        return { rows: [{ ready: states.shift() ?? false }] };
      } },
      10,
      2,
      async milliseconds => { sleeps.push(milliseconds); },
      () => 0,
    );
    assert.equal(queries.length, 3);
    assert.match(queries[0], /rolname='search_consumer_runtime'/u);
    assert.deepEqual(sleeps, [2000, 2000]);
  });

  test("fails boundedly instead of holding a Job forever", async () => {
    let clock = 0;
    await assert.rejects(waitForRuntimeRoleActivation(
      { query: async () => ({ rows: [{ ready: false }] }) },
      3,
      2,
      async milliseconds => { clock += milliseconds; },
      () => clock,
    ), /timed out after \d+s waiting for search_consumer_runtime to become a LOGIN role.*did not become LOGIN before the deadline.*run rds-setup\.sh post.*helm upgrade again/u);
  });
});

const expected = { names: ["upstream:first.sql"], shas: { "upstream:first.sql": "a".repeat(64) }, generation: "b".repeat(64) };
const ledgerGuards = { resolveRenamedLedger: physical => ({ effective: physical, adopted: [], refusals: [] }), migrationChecksumMatches: (_name, actual, wanted) => actual === wanted };
function probeClient({ tables = true, ledger = [{ name: "upstream:first.sql", sha256: "a".repeat(64) }], marker = [{ status: "pass", generation: "b".repeat(64) }], fail = false } = {}) {
  const queries = [];
  return { queries, query: async (sql, params) => {
    queries.push([sql, params]);
    if (sql.includes("to_regclass")) return { rows: [{ ledger: tables, marker: tables }] };
    if (sql.startsWith("SELECT name, sha256")) { if (fail) throw new Error("probe failed");return { rows: ledger }; }
    if (sql.startsWith("SELECT generation, status")) return { rows: marker };
    return { rows: [] };
  } };
}

describe("packaged migration prerequisite", () => {
  test("checks exact ledger hashes and PASS generation in a read-only transaction", async () => {
    const client = probeClient();assert.equal(await migrationReadiness(client, expected, ledgerGuards), true);
    assert.equal(client.queries[0][0], "BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY");assert.equal(client.queries.at(-1)[0], "ROLLBACK");
    assert.deepEqual(client.queries.find(([q]) => q.startsWith("SELECT generation"))[1], ["session_directory_search_worker"]);
    assert.ok(client.queries.every(([q]) => /^(?:BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY|ROLLBACK|SET LOCAL statement_timeout|SELECT )/u.test(q)));
  });
  test("missing table/ledger/hash/marker and foreign generation never qualify", async () => {
    for (const options of [{ tables: false }, { ledger: [] }, { ledger: [{ name: "upstream:first.sql", sha256: "c".repeat(64) }] }, { marker: [] }, { marker: [{ status: "pending", generation: expected.generation }] }, { marker: [{ status: "pass", generation: "c".repeat(64) }] }]) {
      const client = probeClient(options);assert.equal(await migrationReadiness(client, expected, ledgerGuards), false);assert.equal(client.queries.at(-1)[0], "ROLLBACK");
    }
  });
  test("uses packaged migration rename/checksum rules", async () => {
    const client = probeClient({ ledger: [{ name: "historical:first.sql", sha256: "c".repeat(64) }] });let resolved = false, checked = false;
    assert.equal(await migrationReadiness(client, expected, {
      resolveRenamedLedger: (physical, shaFor) => { resolved = true;assert.equal(physical.get("historical:first.sql"), "c".repeat(64));assert.equal(shaFor("upstream:first.sql"), "a".repeat(64));return { effective: new Map([["upstream:first.sql", "a".repeat(64)]]), adopted: [], refusals: [] }; },
      migrationChecksumMatches: (name, actual, wanted) => { checked = true;return ledgerGuards.migrationChecksumMatches(name, actual, wanted); },
    }), true);assert.equal(resolved && checked, true);
  });
  test("a resolver refusal prevents readiness even with matching hashes and a PASS marker", async () => {
    const client = probeClient();let checksumChecks = 0;
    assert.equal(await migrationReadiness(client, expected, {
      resolveRenamedLedger: physical => ({ effective: physical, adopted: [], refusals: [{ code: "ledger_unknown_step", message: "unrecognized historical migration" }] }),
      migrationChecksumMatches: () => { checksumChecks++;return true; },
    }), false);
    assert.equal(checksumChecks, 0);
    assert.equal(client.queries.some(([sql]) => sql.startsWith("SELECT generation")), false);
    assert.equal(client.queries.at(-1)[0], "ROLLBACK");
  });
  test("a present resolver must supply its array of refusals", async () => {
    for (const refusals of [undefined, null, false, "", {}]) {
      const client = probeClient();
      assert.equal(await migrationReadiness(client, expected, {
        ...ledgerGuards, resolveRenamedLedger: physical => ({ effective: physical, refusals }),
      }), false);
      assert.equal(client.queries.at(-1)[0], "ROLLBACK");
    }
  });
  test("a refused resolver never starts bootstrap and releases the lock between bounded probes", async () => {
    const client = probeClient();let clock = 0, held = false, children = 0, probes = 0, ended = false;
    const query = client.query;
    client.connect = async () => {};
    client.end = async () => { ended = true; };
    client.query = async (sql, params) => {
      if (sql.includes("pg_try_advisory_lock")) { assert.equal(held, false);held = true;return { rows: [{ locked: true }] }; }
      if (sql.includes("pg_advisory_unlock")) { assert.equal(held, true);held = false;return { rows: [] }; }
      return query(sql, params);
    };
    await assert.rejects(executeBootstrapGuard(client, {
      waitForRuntimeRole: false, roleWaitSeconds: 1, rolePollSeconds: 1, maxAttempts: 1, delaySeconds: 1,
      now: () => clock, log: () => {}, sleep: async ms => { assert.equal(held, false);clock += ms; },
      migrationReady: async connection => { probes++;return migrationReadiness(connection, expected, {
        ...ledgerGuards, resolveRenamedLedger: physical => ({ effective: physical, refusals: [{ code: "ledger_alias_collision" }] }),
      }); },
      runBootstrap: async () => { children++;return { code: 0, output: "" }; },
    }), /timed out waiting for the packaged migration generation.*not started/);
    assert.ok(probes > 1);assert.equal(children, 0);assert.equal(held, false);assert.equal(ended, true);
    assert.equal(client.queries.filter(([sql]) => sql === "ROLLBACK").length, probes);
  });
  test("invalid packaged expectations refuse before SQL and probe exceptions roll back", async () => {
    for (const bad of [{ ...expected, names: [] }, { ...expected, names: [...expected.names, ...expected.names] }, { ...expected, shas: {} }, { ...expected, generation: "unknown" }]) {
      const client = probeClient();await assert.rejects(migrationReadiness(client, bad, ledgerGuards), /invalid packaged/);assert.equal(client.queries.length, 0);
    }
    const client = probeClient({ fail: true });await assert.rejects(migrationReadiness(client, expected, ledgerGuards), /probe failed/);assert.equal(client.queries.at(-1)[0], "ROLLBACK");
  });
});

describe("ordinary Job migration ordering", () => {
  test("equal wait/poll settings retry a busy lock within the full deadline", async () => {
    let clock = 0, locks = 0, children = 0, held = false;
    const sleeps = [];
    const client = { connect: async () => {}, end: async () => {}, query: async sql => {
      clock += 5;
      if (sql.includes("pg_try_advisory_lock")) {
        locks++;held = clock >= 5000;return { rows: [{ locked: held }] };
      }
      assert.equal(held, true);held = false;return { rows: [] };
    } };
    assert.equal(await executeBootstrapGuard(client, {
      waitForRuntimeRole: false, roleWaitSeconds: 30, rolePollSeconds: 30,
      maxAttempts: 1, delaySeconds: 1, now: () => clock, log: () => {},
      sleep: async ms => { assert.equal(held, false);sleeps.push(ms);clock += ms; },
      migrationReady: async () => true,
      runBootstrap: async () => { children++;assert.ok(clock < 30000);return { code: 0, output: "" }; },
    }), 0);
    assert.equal(locks, 2);assert.equal(children, 1);assert.equal(held, false);
    assert.ok(sleeps[0] > 0 && sleeps[0] < 30000);
  });

  function setup() {
    let held = false, ended = false, clock = 0;const events = [];
    const client = { connect: async () => {}, end: async () => { ended = true; }, query: async sql => {
      if (sql.includes("pg_try_advisory_lock")) { assert.equal(held, false);held = true;events.push("lock");return { rows: [{ locked: true }] }; }
      if (sql.includes("pg_advisory_unlock")) { assert.equal(held, true);held = false;events.push("unlock");return { rows: [{ unlocked: true }] }; }
      throw new Error("Unexpected SQL");
    } };
    const config = { waitForRuntimeRole: false, roleWaitSeconds: 3, rolePollSeconds: 1, maxAttempts: 3, delaySeconds: 1, now: () => clock, log: () => {}, sleep: async ms => { assert.equal(held, false);clock += ms;events.push("sleep"); } };
    return { client, config, events, held: () => held, ended: () => ended, advance: ms => { clock += ms; } };
  }
  test("bootstrap winning first releases the lock so a concurrent migrator can finish", async () => {
    const s = setup();let migrated = false, child = 0, probes = 0;
    const sleep = s.config.sleep;s.config.sleep = async ms => { await sleep(ms);assert.equal(s.held(), false);s.events.push("migrator-completes");migrated = true; };
    const code = await executeBootstrapGuard(s.client, { ...s.config, migrationReady: async () => { probes++;assert.equal(s.held(), true);return migrated; }, runBootstrap: async () => { child++;assert.equal(migrated && s.held(), true);return { code: 0, output: "" }; } });
    assert.equal(code, 0);assert.equal(probes, 2);assert.equal(child, 1);assert.deepEqual(s.events, ["lock", "unlock", "sleep", "migrator-completes", "lock", "unlock"]);assert.equal(s.ended(), true);
  });
  test("readiness timeout never starts a child and leaves no held lock", async () => {
    const s = setup();let child = 0;
    await assert.rejects(executeBootstrapGuard(s.client, { ...s.config, migrationReady: async () => false, runBootstrap: async () => { child++; } }), /timed out waiting for the packaged migration generation.*not started/);
    assert.equal(child, 0);assert.equal(s.held(), false);assert.equal(s.ended(), true);
  });
  test("a busy migrator is polled boundedly without unlocking a foreign lock", async () => {
    const s = setup();let child = 0, probes = 0;s.client.query = async sql => { assert.match(sql, /pg_try_advisory_lock/);return { rows: [{ locked: false }] }; };
    await assert.rejects(executeBootstrapGuard(s.client, { ...s.config, migrationReady: async () => { probes++;return true; }, runBootstrap: async () => { child++; } }), /timed out waiting/);
    assert.equal(child, 0);assert.equal(probes, 0);assert.equal(s.ended(), true);
  });
  test("a probe failure unlocks and fails before bootstrap; no mutation retry", async () => {
    const s = setup();let child = 0;
    await assert.rejects(executeBootstrapGuard(s.client, { ...s.config, migrationReady: async () => { throw new Error("probe failed"); }, runBootstrap: async () => { child++; } }), /probe failed/);
    assert.equal(child, 0);assert.equal(s.held(), false);assert.equal(s.ended(), true);
  });
  test("readiness that arrives after the deadline cannot start bootstrap", async () => {
    const s = setup();let child = 0;
    await assert.rejects(executeBootstrapGuard(s.client, { ...s.config, migrationReady: async () => { s.advance(4000);return true; }, runBootstrap: async () => { child++; } }), /timed out waiting/);
    assert.equal(child, 0);assert.equal(s.held(), false);assert.equal(s.ended(), true);
  });
  test("unknown child failure is never retried or sent back through readiness polling", async () => {
    const s = setup();let child = 0, probes = 0;
    await assert.rejects(executeBootstrapGuard(s.client, { ...s.config, migrationReady: async () => { probes++;return true; }, runBootstrap: async () => { child++;throw new Error("unknown child outcome"); } }), /unknown child outcome/);
    assert.equal(child, 1);assert.equal(probes, 1);assert.equal(s.held(), false);assert.equal(s.ended(), true);
  });
});

describe("supported older services image plan compatibility", () => {
  test("current image shas are used without a second plan", async () => {
    const value = await packagedMigrationExpectation({ expectedSchema: async () => expected, plan: async () => { throw new Error("unexpected second plan"); } });
    assert.deepEqual(value, expected);assert.notEqual(value.names, expected.names);
  });
  test("older expectedSchema derives exact digests from its own read-only packaged plan", async () => {
    const dir = mkdtempSync(join(tmpdir(), "bootstrap-schema-"));
    try {
      const file = join(dir, "first.sql");writeFileSync(file, "SELECT 1;\n");
      const value = await packagedMigrationExpectation({ expectedSchema: async () => ({ names: expected.names, generation: expected.generation }), plan: async profile => { assert.deepEqual(profile, { shim: false, bootstrap: false, verify: false });return [{ name: expected.names[0], path: file }]; } });
      assert.equal(value.shas[expected.names[0]], createHash("sha256").update("SELECT 1;\n").digest("hex"));
    } finally { rmSync(dir, { recursive: true }); }
  });
  test("older source with no rename API still enforces its checksum-alias verdict", async () => {
    let checked = false;const client = probeClient({ ledger: [{ name: expected.names[0], sha256: "c".repeat(64) }] });
    assert.equal(await migrationReadiness(client, expected, { migrationChecksumMatches: (name, actual, wanted) => { checked = true;assert.equal(name, expected.names[0]);return actual === "c".repeat(64) && wanted === "a".repeat(64); } }), true);assert.equal(checked, true);
    assert.equal(await migrationReadiness(probeClient({ ledger: [] }), expected, { migrationChecksumMatches: () => true }), false);
  });
  test("changed plan order/membership and malformed rename API fail closed", async () => {
    await assert.rejects(packagedMigrationExpectation({ expectedSchema: async () => ({ names: expected.names, generation: expected.generation }), plan: async () => [] }), /packaged schema plan differs/);
    await assert.rejects(migrationReadiness(probeClient(), expected, { ...ledgerGuards, resolveRenamedLedger: false }), /invalid packaged migration rename verifier/);
  });
});
