#!/usr/bin/env node
/** Open a GCP envelope to a 0600 access-token file. Public keys are made by
 * client.ts keygen. Token identity is checked with Google's tokeninfo API.
 */
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { parseArgs } from "node:util";
import { open } from "./envelope.ts";
import { verifyGcpTokenIdentity, type GcpReply } from "./gcp.ts";

const { values } = parseArgs({ options: { name: { type: "string" }, "service-account": { type: "string" }, project: { type: "string" }, "max-minutes": { type: "string" }, dir: { type: "string" } } });
try {
  if (!values.name || !/^[a-z0-9][a-z0-9-]{1,62}$/.test(values.name) || !values["service-account"] || !values.project) throw new Error();
  const maxMinutes = Number(values["max-minutes"]);
  if (!Number.isInteger(maxMinutes) || maxMinutes < 15 || maxMinutes > 60) throw new Error();
  const root = values.dir ?? join(homedir(), ".aws-broker");
  const reply = JSON.parse(readFileSync(0, "utf8")) as GcpReply;
  if (reply.outcome !== "issued" || !/^gcb-[0-9a-f]{12}$/.test(reply.requestId) || !reply.delivery?.envelope) throw new Error();
  const keyPath = join(root, "keys", `${values.name}.key`);
  const creds = JSON.parse(open(reply.delivery.envelope, readFileSync(keyPath, "utf8").trim(), reply.requestId)) as { provider: string; project: string; serviceAccount: string; accessToken: string; expiration: string };
  const remaining = Date.parse(creds.expiration) - Date.now();
  if (creds.provider !== "gcp" || creds.project !== values.project || creds.serviceAccount !== values["service-account"] || !creds.accessToken || !Number.isFinite(remaining) || remaining <= 0 || remaining > maxMinutes * 60_000) throw new Error();
  // Token in POST body only, never argv, URL, stdout or stderr.
  const response = await fetch("https://oauth2.googleapis.com/tokeninfo", { method: "POST", body: new URLSearchParams({ access_token: creds.accessToken }), signal: AbortSignal.timeout(10_000), redirect: "error" });
  if (!response.ok) throw new Error();
  const identity = await response.json() as { email?: string; expires_in?: number | string; exp?: number | string };
  verifyGcpTokenIdentity(identity, values["service-account"], creds.expiration, maxMinutes);
  const dir = join(root, "gcp-creds");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const path = join(dir, `${reply.requestId}.token`);
  writeFileSync(path, creds.accessToken + "\n", { mode: 0o600, flag: "wx" });
  rmSync(keyPath);
  process.stdout.write(JSON.stringify({ tokenFile: path, expiration: creds.expiration, usage: `gcloud --access-token-file=${path} --project=${creds.project} ...` }) + "\n");
} catch {
  process.stderr.write("GCP reply could not be verified or stored; no token printed. Check arguments, key, target identity and expiry.\n");
  process.exitCode = 1;
}
