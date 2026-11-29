#!/usr/bin/env node
/** Open a broker capability to a local 0600 file, never to stdout. Use the
 * existing client.ts keygen command to make the one-time recipient key.
 */
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { parseArgs } from "node:util";
import { open } from "./envelope.ts";
import type { NeonCapabilityReply } from "./request-neon.ts";

try {
  const { values } = parseArgs({ options: { name: { type: "string" }, project: { type: "string" }, profile: { type: "string" }, dir: { type: "string" } } });
  if (!values.name || !/^[a-z0-9][a-z0-9-]{1,62}$/.test(values.name) || !values.project || !/^[A-Za-z0-9][A-Za-z0-9-]{2,79}$/.test(values.project) || !values.profile || !/^[a-z][a-z0-9-]{2,63}$/.test(values.profile)) throw new Error();
  const root = values.dir ?? join(homedir(), ".aws-broker");
  const reply = JSON.parse(readFileSync(0, "utf8")) as NeonCapabilityReply;
  if (reply.outcome !== "issued" || reply.provider !== "neon-gateway" || !/^ncb-[a-f0-9]{12}$/.test(reply.requestId) || reply.delivery?.kind !== "encrypted") throw new Error();
  const keyPath = join(root, "keys", `${values.name}.key`);
  const doc = JSON.parse(open(reply.delivery.envelope, readFileSync(keyPath, "utf8").trim(), reply.requestId)) as { provider: string; project: string; profile: string; capabilityToken: string; expiration: string };
  const remaining = Date.parse(doc.expiration) - Date.now();
  if (doc.provider !== "neon-gateway" || doc.project !== values.project || doc.profile !== values.profile || !/^neon-cap-v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}$/.test(doc.capabilityToken) || !Number.isFinite(remaining) || remaining <= 0 || remaining > 3600_000) throw new Error();
  const dir = join(root, "neon-creds");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const path = join(dir, `${reply.requestId}.json`);
  writeFileSync(path, JSON.stringify(doc) + "\n", { mode: 0o600, flag: "wx" });
  rmSync(keyPath);
  process.stdout.write(JSON.stringify({ capabilityFile: path, project: doc.project, expiration: doc.expiration, usage: `node agent/broker/src/neon-read.ts --capability-file=${path} --project=${doc.project} --resource=branches` }) + "\n");
} catch {
  process.stderr.write("Neon capability could not be opened; check key, expected project/profile and expiry. No token printed.\n");
  process.exitCode = 1;
}
