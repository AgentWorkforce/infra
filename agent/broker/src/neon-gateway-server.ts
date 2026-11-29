#!/usr/bin/env node
/** Separate, loopback-only gateway process. Activation installs protected
 * files; this executable never prompts for or creates an upstream API key.
 */
import { mkdirSync } from "node:fs";
import { createServer } from "node:http";
import { appendAudit } from "./audit.ts";
import { neonGatewayHandler, readNeonProtectedFile, readNeonSigningKey, validateNeonGatewayPolicy } from "./neon-gateway.ts";

try {
  const policy: unknown = JSON.parse(readNeonProtectedFile("/etc/neon-cred-broker/policy.json"));
  validateNeonGatewayPolicy(policy);
  const key = readNeonSigningKey("/run/agent-host/neon-broker-signing-key");
  const parentApiKey = readNeonProtectedFile("/run/agent-host/neon-broker-api-key");
  const state = "/var/lib/neon-cred-broker";
  mkdirSync(state, { recursive: true, mode: 0o700 });
  const server = createServer(neonGatewayHandler({ policy, signingKey: key, parentApiKey, audit(event) {
    appendAudit(`${state}/gateway-audit.jsonl`, { kind: event.kind === "read" ? "requested" : "denied", requestId: event.requestId, sessionName: event.requesterId, account: event.project, reasons: [`neon metadata ${event.resource}`] }, new Date(), [parentApiKey]);
  } }));
  server.requestTimeout = 15_000;
  server.headersTimeout = 10_000;
  server.maxHeadersCount = 30;
  server.on("error", () => { process.stderr.write("Neon gateway could not start\n"); process.exitCode = 1; });
  server.listen(8981, "127.0.0.1", () => process.stdout.write("Neon read-only metadata gateway listening on 127.0.0.1:8981\n"));
} catch {
  process.stderr.write("Neon gateway unavailable: protected policy, signing key and API key are required\n");
  process.exitCode = 1;
}
