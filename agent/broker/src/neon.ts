/** Neon management credentials are intentionally unavailable for vending.
 * A project-scoped API key is Editor, not read-only, and native management
 * API keys have no hard expiry. No request or environment variable can turn
 * these facts into a short-lived read-only credential.
 */
export const neonCredentialSupport = Object.freeze({
  provider: "neon" as const,
  status: "unsupported" as const,
  readOnlyRequired: true,
  nativeShortLivedIssuance: false,
  gateway: Object.freeze({ status: "prepared-not-activated", credentialType: "broker-capability", readOnly: true, maxMinutes: 60, documentation: "agent/broker/NEON.md" }),
  cli: Object.freeze({ package: "neonctl", version: "9.10.0", commands: Object.freeze(["neon", "neonctl"]) }),
  reasons: Object.freeze([
    "Neon management API keys remain valid until revoked; no native hard expiry is documented.",
    "Organization keys grant admin access and project-scoped keys grant Editor access, so neither is read-only.",
    "An organization Viewer can still create projects. Read-only project metadata requires a dedicated Collaborator identity with only explicit Viewer project grants and no higher access elsewhere.",
    "No native Neon management credential is issued until provider-enforced read-only access and a hard lifetime are available and verified. Broker gateway capabilities are separate.",
  ]),
});
