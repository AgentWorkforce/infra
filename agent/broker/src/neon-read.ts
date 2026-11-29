#!/usr/bin/env node
/** Dedicated client: only named metadata reads on the local gateway/tunnel.
 * It does not accept arbitrary URLs, headers, request bodies or methods.
 */
import { readFileSync } from "node:fs";
import { parseArgs } from "node:util";
import { neonReadRoute } from "./neon-gateway.ts";

try {
  const { values } = parseArgs({ options: { "capability-file": { type: "string" }, project: { type: "string" }, resource: { type: "string" }, branch: { type: "string" }, port: { type: "string", default: "8981" } } });
  if (!values["capability-file"] || !values.project || !/^[A-Za-z0-9][A-Za-z0-9-]{2,79}$/.test(values.project) || !["project", "branches", "endpoints", "operations", "databases"].includes(values.resource ?? "") || !/^\d{1,5}$/.test(values.port!) || Number(values.port) < 1024 || Number(values.port) > 65535) throw new Error();
  const path = `/api/v2/projects/${values.project}` + (values.resource === "project" ? "" : values.resource === "databases" ? `/branches/${values.branch ?? ""}/databases` : `/${values.resource}`);
  neonReadRoute("GET", path, {});
  const doc = JSON.parse(readFileSync(values["capability-file"], "utf8")) as { provider: string; project: string; capabilityToken: string; expiration: string };
  if (doc.provider !== "neon-gateway" || doc.project !== values.project || !/^neon-cap-v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}$/.test(doc.capabilityToken) || !(Date.parse(doc.expiration) > Date.now())) throw new Error();
  const response = await fetch(`http://127.0.0.1:${values.port}${path}`, { headers: { Authorization: `Bearer ${doc.capabilityToken}`, Accept: "application/json" }, redirect: "error", signal: AbortSignal.timeout(15_000) });
  if (!response.ok || response.redirected) throw new Error();
  process.stdout.write(JSON.stringify(await response.json()) + "\n");
} catch {
  process.stderr.write("Neon metadata read failed; check local gateway/tunnel, capability scope and expiry. No credential printed.\n");
  process.exitCode = 1;
}
