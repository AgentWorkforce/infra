#!/usr/bin/env node
// Render Postgres helper for relay-control (render/control/control-entrypoint.sh).
//
// relay-control keeps the migration owner and the API's runtime login apart:
// the migrator grants a separate runtime role only the privileges the API
// needs, and refuses to run when both are the same role. Render Postgres
// provisions one login (the database owner), so this helper creates the
// runtime login from the owner, and builds the two connection URLs from the
// Blueprint's fromDatabase properties.
//
//   node render-db.mjs ensure-runtime-role   create or re-key the runtime login
//   node render-db.mjs url owner|runtime     print a connection URL on stdout
//
// Inputs (environment): RENDER_DB_HOST, RENDER_DB_PORT, RENDER_DB_NAME,
// RENDER_DB_USER, RENDER_DB_PASSWORD (all fromDatabase), CONTROL_RUNTIME_DB_ROLE
// and CONTROL_RUNTIME_DB_PASSWORD. Nothing secret is ever logged.
import { createHash, createHmac, pbkdf2Sync, randomBytes } from "node:crypto";
import { createRequire } from "node:module";

const require = createRequire("/app/node_modules/relay-control/package.json");

// The runtime password is sent only as a SCRAM-SHA-256 verifier, so a failed
// CREATE/ALTER ROLE that the server logs never contains the password itself.
// RFC 5802/7677 with PostgreSQL's 4096 iterations; Render's generated values
// are ASCII, so SASLprep leaves them unchanged.
function scramVerifier(password) {
  if (!/^[\x21-\x7e]+$/.test(password)) fail("CONTROL_RUNTIME_DB_PASSWORD must be printable ASCII without spaces");
  const iterations = 4096;
  const salt = randomBytes(16);
  const salted = pbkdf2Sync(password, salt, iterations, 32, "sha256");
  const clientKey = createHmac("sha256", salted).update("Client Key").digest();
  const storedKey = createHash("sha256").update(clientKey).digest();
  const serverKey = createHmac("sha256", salted).update("Server Key").digest();
  return `SCRAM-SHA-256$${iterations}:${salt.toString("base64")}$${storedKey.toString("base64")}:${serverKey.toString("base64")}`;
}

const ROLE_PATTERN = /^[a-z_][a-z0-9_]{0,62}$/;

function fail(message) {
  console.error(`render-db: ${message}`);
  process.exit(64);
}

function env(name) {
  const value = process.env[name]?.trim();
  if (!value) fail(`${name} is required`);
  return value;
}

function runtimeRole() {
  const role = env("CONTROL_RUNTIME_DB_ROLE");
  if (!ROLE_PATTERN.test(role)) {
    fail("CONTROL_RUNTIME_DB_ROLE must be a lower-case Postgres identifier (a-z, 0-9, _)");
  }
  if (role === env("RENDER_DB_USER")) {
    fail("CONTROL_RUNTIME_DB_ROLE must differ from the database owner (RENDER_DB_USER)");
  }
  return role;
}

function connectionUrl(user, password) {
  const host = env("RENDER_DB_HOST");
  const port = env("RENDER_DB_PORT");
  if (!/^\d{1,5}$/.test(port)) fail("RENDER_DB_PORT must be a port number");
  const database = env("RENDER_DB_NAME");
  const url = new URL("postgresql://placeholder");
  url.hostname = host;
  url.port = port;
  url.pathname = `/${encodeURIComponent(database)}`;
  url.username = encodeURIComponent(user);
  url.password = encodeURIComponent(password);
  return url.toString();
}

function ownerUrl() {
  return connectionUrl(env("RENDER_DB_USER"), env("RENDER_DB_PASSWORD"));
}

function runtimeUrl() {
  const password = env("CONTROL_RUNTIME_DB_PASSWORD");
  if (Buffer.byteLength(password) < 32) fail("CONTROL_RUNTIME_DB_PASSWORD must be at least 32 bytes");
  return connectionUrl(runtimeRole(), password);
}

// True when the runtime login already works with the configured password.
async function runtimeLoginWorks(pg) {
  const client = new pg.Client({ connectionString: runtimeUrl(), connectionTimeoutMillis: 10_000 });
  try {
    await client.connect();
    await client.query("SELECT 1");
    return true;
  } catch {
    return false;
  } finally {
    await client.end().catch(() => {});
  }
}

async function ensureRuntimeRole() {
  const role = runtimeRole();
  const password = env("CONTROL_RUNTIME_DB_PASSWORD");
  if (Buffer.byteLength(password) < 32) fail("CONTROL_RUNTIME_DB_PASSWORD must be at least 32 bytes");
  const pg = require("pg");
  const client = new pg.Client({ connectionString: ownerUrl(), connectionTimeoutMillis: 10_000 });
  await client.connect();
  try {
    const exists = await client.query("SELECT 1 FROM pg_roles WHERE rolname = $1", [role]);
    // A login that already works (every later deploy, or one an administrator
    // created by hand) needs no DDL, and none that needs CREATEROLE.
    if (exists.rowCount === 1 && (await runtimeLoginWorks(pg))) {
      console.error(`render-db: runtime login ${role} ready`);
      return;
    }
    // format() quotes the identifier and the verifier literal server-side.
    const verb = exists.rowCount === 0 ? "CREATE" : "ALTER";
    const options = verb === "CREATE" ? "LOGIN NOINHERIT" : "LOGIN";
    const statement = await client.query(
      `SELECT format('${verb} ROLE %I ${options} PASSWORD %L', $1::text, $2::text) AS sql`,
      [role, scramVerifier(password)],
    );
    await client.query(statement.rows[0].sql);
    const database = await client.query("SELECT format('GRANT CONNECT ON DATABASE %I TO %I', current_database(), $1::text) AS sql", [role]);
    await client.query(database.rows[0].sql);
    // PostgreSQL 15+ already withholds CREATE on schema public from PUBLIC;
    // the migrator refuses a runtime role that could create objects there.
    await client.query("REVOKE CREATE ON SCHEMA public FROM PUBLIC");
    console.error(`render-db: runtime login ${role} ${verb === "CREATE" ? "created" : "re-keyed"}`);
  } catch (error) {
    if (error?.code === "42501") {
      fail(
        "the database owner may not create roles (CREATEROLE). relay-control needs a separate runtime " +
          "login; create it as an administrator and rerun the deploy. See docs/render-install.md.",
      );
    }
    fail(`could not prepare the runtime login: ${error?.code ?? ""} ${error?.message ?? error}`);
  } finally {
    await client.end();
  }
}

const [command, which] = process.argv.slice(2);
if (command === "ensure-runtime-role") {
  await ensureRuntimeRole();
} else if (command === "url" && which === "owner") {
  process.stdout.write(ownerUrl());
} else if (command === "url" && which === "runtime") {
  process.stdout.write(runtimeUrl());
} else {
  fail("usage: render-db.mjs ensure-runtime-role | url owner|runtime");
}
