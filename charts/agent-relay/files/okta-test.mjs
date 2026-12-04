import { readFileSync } from "node:fs";

function secureUrl(value) {
  const url = new URL(value);
  if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) {
    throw new Error();
  }
  return url;
}

const {
  SELFHOST_OIDC_ISSUER: ISSUER,
  SELFHOST_OIDC_CLIENT_ID: CLIENT_ID,
  SELFHOST_OIDC_REDIRECT_URL: REDIRECT_URL,
  SELFHOST_DASHBOARD_URL: DASHBOARD_URL,
  SELFHOST_OIDC_CLIENT_SECRET_FILE: secretFile
} = process.env;
let failure = "invalid issuer or dashboard URL";
try {
  const issuer = secureUrl(ISSUER);
  const callback = secureUrl(DASHBOARD_URL).origin + "/login/oidc/callback";
  failure = "configured redirect does not match the dashboard callback";
  if (REDIRECT_URL !== callback) throw new Error();

  const options = { redirect: "error", signal: AbortSignal.timeout(15000) };
  failure = "issuer discovery unavailable";
  const discovery = await fetch(ISSUER.replace(/\/$/, "") + "/.well-known/openid-configuration", options);
  if (!discovery.ok) throw new Error();
  const metadata = await discovery.json();
  failure = "discovery issuer mismatch";
  if (metadata.issuer !== ISSUER) throw new Error();
  failure = "token endpoint must use the issuer HTTPS origin";
  const endpoint = secureUrl(metadata.token_endpoint);
  if (endpoint.origin !== issuer.origin) throw new Error();

  failure = "client credentials unavailable";
  const secret = readFileSync(secretFile, "utf8").replace(/\n$/, "");
  if (!secret || !CLIENT_ID) throw new Error();
  const credentials = Buffer.from(encodeURIComponent(CLIENT_ID) + ":" + encodeURIComponent(secret));
  failure = "token endpoint unavailable or unexpected response";
  const response = await fetch(endpoint, {
    ...options,
    method: "POST",
    headers: { authorization: "Basic " + credentials.toString("base64") },
    body: new URLSearchParams({
      grant_type: "authorization_code", code: "kit-probe-not-a-real-code", redirect_uri: callback
    })
  });
  const { error } = await response.json();
  if (error === "invalid_client") failure = "client authentication rejected (invalid_client)";
  if (response.status !== 400 || error !== "invalid_grant") throw new Error();
  console.log("Okta authenticated the client and rejected the probe code (invalid_grant)");
} catch {
  console.error("Okta probe failed: " + failure);
  process.exitCode = 1;
}
