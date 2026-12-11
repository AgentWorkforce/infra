// Search preflight: the OpenSearch checks the search indexer (and the read API)
// would otherwise fail at runtime, run as the workload's own ServiceAccount so
// EKS Pod Identity injects the same credentials. One line per check:
//   PASS|FAIL|WARN|SKIP <role> <check>: <cause> | fix: <fix>
// then "RESULT <role>: PASS|FAIL". Exit 1 on any FAIL (0 with PREFLIGHT_WARN_ONLY).
//
// Self-contained (node: builtins only), so it runs under the services image's
// Bun and under Node. Nothing is created in OpenSearch: _mget and _search are
// reads, and the bulk probe (sent only when the index exists) is an update
// without upsert of an id that does not exist, which writes nothing. Before the
// bootstrap has created the index, OpenSearch lets _mget/_bulk on it through
// unchecked, so the preflight says so (WARN) and `helm test` checks it later.
//
// The messages and the relayhistory_indexer / relayhistory_reader role bodies
// match scripts/support/diagnose-install.py (--only search, --only pod-identity)
// and terraform/modules/aws/search/README.md; ci/sessions-pipeline-search-preflight
// keeps them equal.
import { createHash, createHmac, randomBytes } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import net from "node:net";
import tls from "node:tls";
import https from "node:https";
import { pathToFileURL } from "node:url";

export const TIMEOUT_MS = 8000;

// ---- configuration ----------------------------------------------------------
export function config(env = process.env) {
  const role = env.PREFLIGHT_ROLE === "reader" ? "reader" : "indexer";
  const url = normalizeUrl(env.PREFLIGHT_OPENSEARCH_URL || "");
  const prefix = env.PREFLIGHT_INDEX_PREFIX || "relayhistory";
  return {
    role,
    url,
    host: url ? new URL(url).hostname : "",
    port: url ? Number(new URL(url).port || 443) : 443,
    region: env.PREFLIGHT_OPENSEARCH_REGION || "",
    prefix,
    index: `${prefix}-transcript-events`,
    pattern: `${prefix}-*`,
    namespace: env.PREFLIGHT_NAMESPACE || "<namespace>",
    serviceAccount: env.PREFLIGHT_SERVICE_ACCOUNT || "<service account>",
    cluster: env.PREFLIGHT_EKS_CLUSTER || "<cluster>",
    eksRegion: env.PREFLIGHT_EKS_REGION || "",
    urlRaw: String(env.PREFLIGHT_OPENSEARCH_URL || "").trim(),
    roleArn: env.PREFLIGHT_ROLE_ARN || "",
    workload: env.PREFLIGHT_WORKLOAD || (role === "reader" ? "the read API" : "the search indexer"),
    urlValue: env.PREFLIGHT_URL_VALUE || "site.opensearchUrl or searchIndexer.search.opensearch.url",
    warnOnly: env.PREFLIGHT_WARN_ONLY === "true",
    release: env.PREFLIGHT_RELEASE || "<release>",
  };
}

/** The chart's rule: a bare host becomes https://<host>; anything else must already be a base https origin. */
export function normalizeUrl(raw) {
  const v = String(raw || "").trim();
  const port = (p) => !p || (Number(p.slice(1)) >= 1 && Number(p.slice(1)) <= 65535);
  const bare = /^([A-Za-z0-9.-]+)(:[0-9]{1,5})?\/?$/.exec(v);
  if (bare) return port(bare[2]) ? `https://${bare[1].toLowerCase()}${bare[2] || ""}` : "";
  // The read API accepts a mixed-case host; DNS does not care, so check it too.
  const https = /^https:\/\/([A-Za-z0-9.-]+)(:[0-9]{1,5})?$/.exec(v);
  return https && port(https[2]) ? `https://${https[1].toLowerCase()}${https[2] || ""}` : "";
}

// ---- the role bodies (terraform/modules/aws/search/README.md) ----------------
export function indexerRoleBody(prefix) {
  return {
    cluster_permissions: ["cluster_monitor", "indices:data/write/bulk", "indices:data/read/mget", "indices:data/read/scroll*"],
    index_permissions: [{
      index_patterns: [`${prefix}-*`],
      allowed_actions: ["write", "create_index", "indices:data/write/bulk*", "indices:monitor/settings/get",
        "indices:admin/mapping/put", "indices:data/read/search*", "indices:data/read/scroll*", "indices:data/read/mget*",
        "indices:data/write/delete/byquery", "indices:admin/refresh*", "indices:admin/get", "indices:admin/analyze"],
    }],
  };
}
export function readerRoleBody(prefix) {
  return { index_permissions: [{ index_patterns: [`${prefix}-*`], allowed_actions: ["read"] }] };
}

/** The IAM role ARN with and without its path (FGAC matches the backend role exactly). */
export function roleForms(roleArn = "", assumed = "") {
  const forms = [];
  const r = /^arn:(aws[a-z-]*):iam::(\d{12}):role\/(.+)$/.exec(roleArn || "");
  if (r) {
    forms.push(roleArn);
    forms.push(`arn:${r[1]}:iam::${r[2]}:role/${r[3].split("/").pop()}`);
  }
  const a = /^arn:(aws[a-z-]*):(?:sts|iam)::(\d{12}):assumed-role\/([A-Za-z0-9+=,.@_-]{1,64})\/[^/]+$/.exec(assumed || "");
  if (a) forms.push(`arn:${a[1]}:iam::${a[2]}:role/${a[3]}`);
  const i = /^arn:(aws[a-z-]*):iam::(\d{12}):role\/(.+)$/.exec(assumed || "");
  if (i && !r) forms.push(assumed, `arn:${i[1]}:iam::${i[2]}:role/${i[3].split("/").pop()}`);
  return [...new Set(forms)];
}

export function createAssociationLine(c) {
  const arn = c.roleArn || (c.role === "reader" ? "<reader role ARN (terraform output reader_role_arn)>" : "<indexer role ARN (terraform output indexer_role_arn)>");
  // Associations live in the EKS cluster's region; without searchPreflight.eksRegion
  // the OpenSearch region stands in (the usual single-region install), and the line says so.
  const region = c.eksRegion || c.region;
  // A shell comment, so the line still runs when pasted.
  const note = !c.eksRegion && c.region ? `  # --region must be the EKS cluster's region (${c.region} is OpenSearch's; set searchPreflight.eksRegion if they differ)` : "";
  return `aws eks create-pod-identity-association --cluster-name ${c.cluster}${region ? ` --region ${region}` : ""} --namespace ${c.namespace} --service-account ${c.serviceAccount} --role-arn ${arn}${note}`;
}

export function fgacFix(c, who = {}) {
  const forms = roleForms(c.roleArn, who.arn || who.user || "");
  const name = c.role === "reader" ? "relayhistory_reader" : "relayhistory_indexer";
  const body = c.role === "reader" ? readerRoleBody(c.prefix) : indexerRoleBody(c.prefix);
  const roles = JSON.stringify(forms.length ? forms : [`<the ${c.role} role ARN>`]);
  return `As the OpenSearch admin, run scripts/selfhost/opensearch-roles.sh (infra repo; docs/self-hosted-eks.md#opensearch-roles: `
    + `it adds both roles and both ARN forms, keeps every existing mapping entry, then verifies), or run: `
    + `PUT _plugins/_security/api/roles/${name} ${JSON.stringify(body)}  and  `
    + `PUT _plugins/_security/api/rolesmapping/${name} {"backend_roles":${roles}}`
    + `  (both forms: with and without the role's IAM path; a mapping PUT replaces the mapping, so include any backend_roles, and_backend_roles, users and hosts it already has).`;
}

// ---- classification (pure; ci/sessions-pipeline-search-preflight tests these) --
const r = (status, check, cause, fix = "") => ({ status, check, cause, fix });

/** (a) Credentials the workload would get: EKS Pod Identity only (the services image ignores IRSA). */
export function classifyCredentialEnv(c, env) {
  if (env.AWS_CONTAINER_CREDENTIALS_FULL_URI) return null;
  const restart = `  # then rerun (helm upgrade, or helm test) and restart ${c.workload}`;
  if (env.AWS_WEB_IDENTITY_TOKEN_FILE || env.AWS_ROLE_ARN)
    return r("FAIL", "credentials", `ServiceAccount ${c.serviceAccount} has IRSA (eks.amazonaws.com/role-arn) but no EKS Pod Identity association; ${c.workload} signs OpenSearch requests only with Pod Identity credentials.`,
      createAssociationLine(c) + restart);
  return r("FAIL", "credentials", `No EKS Pod Identity association for ServiceAccount ${c.serviceAccount} in ${c.namespace}: ${c.workload}'s pods get no AWS credentials, so every OpenSearch request fails.`,
    createAssociationLine(c) + restart);
}

const TRUSTED = new Set(["169.254.170.23", "[fd00:ec2::23]", "169.254.170.2", "127.0.0.1", "localhost", "[::1]"]);
export function trustedCredentialsUri(uri) {
  try {
    const u = new URL(uri);
    return u.protocol === "https:" || (u.protocol === "http:" && TRUSTED.has(u.hostname));
  } catch { return false; }
}

export function classifyCredentialFetch(c, res) {
  if (res.kind === "untrusted")
    return r("FAIL", "credentials", "AWS_CONTAINER_CREDENTIALS_FULL_URI is not the EKS Pod Identity agent; the credentials token is not sent to it.", "Remove the AWS_CONTAINER_CREDENTIALS_FULL_URI override from the pod.");
  if (res.kind === "network")
    return r("FAIL", "credentials", `The EKS Pod Identity agent did not answer (${res.detail}).`,
      "Install the eks-pod-identity-agent add-on and check its DaemonSet runs on this node: kubectl -n kube-system get ds eks-pod-identity-agent");
  if (res.kind === "http")
    return r("FAIL", "credentials", `The EKS Pod Identity agent refused credentials (http ${res.status}${res.detail ? `: ${res.detail}` : ""}).`,
      "The association's role must trust pods.eks.amazonaws.com with sts:AssumeRole and sts:TagSession; fix its trust policy (or recreate the association with the right role).");
  if (res.kind === "invalid")
    return r("FAIL", "credentials", "The EKS Pod Identity agent answered without credentials.", "Check the eks-pod-identity-agent add-on version and logs.");
  return r("PASS", "credentials", `EKS Pod Identity credentials for ServiceAccount ${c.serviceAccount}.`);
}

/** (b) sts:GetCallerIdentity. Unreachable STS is a warning: the workloads never call STS. */
export function classifySts(c, res) {
  if (res.kind === "ok") return r("PASS", "identity", `Signed in as ${res.arn}.`);
  if (res.kind === "network")
    return r("WARN", "identity", `STS (${res.endpoint}) is unreachable from the cluster (${res.detail}); the role was not confirmed. ${c.workload} does not need STS.`,
      "Optional: allow egress to STS or add an STS VPC endpoint to see the role here.");
  if (res.status === 403 && /InvalidClientTokenId|SignatureDoesNotMatch|ExpiredToken/.test(res.body || ""))
    return r("FAIL", "identity", `STS rejected the Pod Identity credentials (${(/<Code>([^<]+)</.exec(res.body || "") || [])[1] || "403"}).`,
      "Recreate the Pod Identity association, restart the eks-pod-identity-agent DaemonSet, then rerun.");
  return r("WARN", "identity", `sts:GetCallerIdentity answered http ${res.status}; the role was not confirmed.`, "");
}

/** (c) TCP and TLS. */
export function classifyTcp(c, res) {
  const where = `${c.host}:${c.port}`;
  if (res.kind === "ok") return r("PASS", "network", `TCP to OpenSearch ${where} connected.`);
  const code = res.code || "error";
  if (code === "ETIMEDOUT" || code === "timeout")
    return r("FAIL", "network", `TCP to OpenSearch ${where} timed out: a security group (or NetworkPolicy) drops it.`,
      `Allow inbound TCP ${c.port} on the OpenSearch domain's security group from the cluster's pods (the EKS cluster security group or the node security group), and egress to it from the nodes.`);
  if (code === "ENOTFOUND" || code === "EAI_AGAIN")
    return r("FAIL", "network", `OpenSearch ${c.host} does not resolve from the cluster (${code}).`,
      `Check the OpenSearch URL (${c.urlValue}): copy the domain endpoint from the console; a VPC endpoint resolves only inside its VPC.`);
  if (code === "ECONNREFUSED")
    return r("FAIL", "network", `OpenSearch ${where} refused the connection.`,
      `Check the OpenSearch URL (${c.urlValue}): it must be the domain endpoint on 443.`);
  return r("FAIL", "network", `TCP to OpenSearch ${where} failed (${code}).`,
    `Check the OpenSearch URL (${c.urlValue}), DNS from the cluster, and that the domain's security group allows TCP ${c.port} from the cluster nodes.`);
}

export function classifyTls(c, res) {
  if (res.kind === "ok") return r("PASS", "tls", `TLS to ${c.host} verified (${res.protocol}).`);
  if (res.code === "timeout")
    return r("FAIL", "tls", `TLS to ${c.host} timed out after TCP connected.`, "Check that the URL is the HTTPS domain endpoint and nothing intercepts TLS on the path.");
  if (/ALTNAME|HOSTNAME|CERT_COMMON_NAME/i.test(res.code || ""))
    return r("FAIL", "tls", `The certificate of ${c.host} does not name that host (${res.code}).`,
      `Use the domain endpoint the certificate covers (a custom endpoint needs its own certificate) in ${c.urlValue}.`);
  return r("FAIL", "tls", `TLS to ${c.host} failed (${res.code || "error"}).`,
    "The endpoint must present a publicly trusted certificate (the AWS domain endpoint does); check for a TLS-intercepting proxy.");
}

function missingPermission(body) {
  const m = /no permissions for \[(.+?)\](?= and User|"|$)/.exec(body || "");
  return m ? m[1] : "";
}

/** The index does not exist yet: _mget and _bulk cannot be proven without creating it. */
/** The _bulk probe body, or null: sent only after _mget proved the index exists. Then an
 * update without upsert of a missing id writes nothing (item 404 document_missing). Without
 * that proof any write probe could auto-create the index or leave a deleted-document marker,
 * so none is sent (the _mget failure already prints the full role, bulk included). */
export function bulkProbe(c, mgetResult, id) {
  return mgetResult.status === "PASS"
    ? `{"update":{"_index":"${c.index}","_id":"agent-relay-preflight-${id}"}}\n{"doc":{}}\n`
    : null;
}

/** The reader: no index matches the pattern yet, so a 200 search proves no read permission. */
export function readerIndexMissing(c) {
  return r("WARN", "index", `No index matches ${c.pattern} yet (the search bootstrap Job creates ${c.index}), so the read API's read permission is not proven yet.`,
    `After the install, run: helm test ${c.release} (its ${c.release}-search-preflight-reader-test Pod repeats this check against the created index); every helm upgrade runs it again.`);
}

export function indexMissing(c) {
  return r("WARN", "index", `${c.index} does not exist yet (the search bootstrap Job creates it), and OpenSearch lets _mget and _bulk on a missing index through, so the indexer's _mget (#572) and bulk write permissions are not proven yet.`,
    `After the install, run: helm test ${c.release} (its ${c.release}-search-preflight-indexer-test Pod repeats these checks against the created index); every helm upgrade runs them again.`);
}

/** (d)/(e) One signed request. op: health | bulk | mget | search. */
export function classifyOpenSearch(c, op, res, who = {}) {
  const host = c.host;
  const label = { health: "cluster health", bulk: "bulk write", mget: "_mget", search: "search" }[op];
  if (res.kind === "network")
    return r("FAIL", op, `The signed ${label} request to OpenSearch ${host} failed (${res.detail}).`,
      `Check the OpenSearch URL (${c.urlValue}), DNS from the cluster, and that the domain's security group allows TCP 443 from the cluster nodes.`);
  const { status } = res;
  const body = String(res.body || "");
  if (status === 403 && /security_exception|no permissions for/.test(body)) {
    const perm = missingPermission(body);
    const mapped = (who.roles || []).includes(c.role === "reader" ? "relayhistory_reader" : "relayhistory_indexer");
    const as = who.user ? ` (it arrived as ${who.user})` : "";
    const why = mapped
      ? `its role is mapped but lacks ${perm || "a permission"}`
      : (perm ? `its role is not mapped or lacks ${perm}` : "its role is not mapped");
    const extra = op === "mget" ? " The indexer sends _mget after a _bulk version conflict (#572); without it erased sessions fail to reconcile." : "";
    return r("FAIL", op, `OpenSearch ${host} refused ${c.workload}'s ${label} (403 from fine-grained access control): ${why}${as}.${extra}`, fgacFix(c, who));
  }
  if ((status === 403 || status === 401) && /signature|Credential should be scoped|security token included in the request is invalid|ExpiredToken/i.test(body))
    return r("FAIL", op, `OpenSearch ${host} rejected the SigV4 signature (${status}: ${body.replace(/\s+/g, " ").slice(0, 120)}).`,
      `Set the OpenSearch region (site.region, or searchIndexer.search.opensearch.region / sessionReadApi.search.opensearch.region) to the domain's region (currently ${c.region}).`);
  if (status === 403)
    return r("FAIL", op, `OpenSearch ${host} refused ${c.workload}'s ${label} (403 from the domain access policy${body ? `: ${body.replace(/\s+/g, " ").slice(0, 160)}` : ""}).`,
      `Allow es:ESHttp* on the domain for the ${c.role} role in the domain's access policy (or leave the policy open to the account and rely on fine-grained access control).`);
  if (status === 401)
    return r("FAIL", op, `OpenSearch ${host} rejected the signature (401).`,
      "Check searchIndexer.search.opensearch.region (site.region) matches the domain's region.");
  if (status >= 200 && status < 300) {
    // A 2xx proves nothing unless it is the OpenSearch answer to this request: a
    // sign-in or proxy page on a wrong origin must never count as a permission.
    let j = null;
    try { j = JSON.parse(body); } catch { /* not JSON */ }
    const notOpenSearch = (what) => r("FAIL", op, `OpenSearch ${host} answered HTTP ${status} to the signed ${label} request with ${what}, not an OpenSearch ${label} response${body ? ` (${body.replace(/\s+/g, " ").slice(0, 100)})` : ""}.`,
      `Check the OpenSearch URL (${c.urlValue}) is the domain endpoint itself, not a proxy, load balancer or dashboards URL.`);
    if (!j || typeof j !== "object" || Array.isArray(j)) return notOpenSearch(j === null ? "a body that is not JSON" : "unexpected JSON");
    const itemError = (e) => (e && typeof e === "object" ? e : {});
    if (op === "health") {
      if (!["green", "yellow", "red"].includes(j.status)) return notOpenSearch("JSON without a cluster status");
      if (j.status === "red") return r("FAIL", op, `OpenSearch ${host} cluster health is red.`, "Check the domain's health in the AWS console (red: a primary shard is unassigned).");
      return r("PASS", op, `Signed cluster health as ${who.user || c.serviceAccount}: ${j.status}.`);
    }
    if (op === "search") {
      if (!j.hits || typeof j.hits !== "object" || Array.isArray(j.hits) || !Array.isArray(j.hits.hits)) return notOpenSearch("JSON without hits.hits");
      // allow_no_indices answers 200 over zero shards when nothing matches: nothing was checked.
      if (j._shards && j._shards.total === 0) return readerIndexMissing(c);
      // Partial results are on by default: a 200 can still carry failed shards or a timeout.
      const failures = (j._shards && Array.isArray(j._shards.failures)) ? j._shards.failures : [];
      // The security failure decides the fix even when another shard failed first.
      const denied = failures.find((f) => /security_exception|no permissions for/.test(JSON.stringify(f)));
      if (denied) return classifyOpenSearch(c, op, { kind: "http", status: 403, body: JSON.stringify(denied.reason || denied) }, who);
      if ((j._shards && j._shards.failed > 0) || j.timed_out === true) {
        const why = failures.length ? `${failures[0].reason?.type || "error"}: ${String(failures[0].reason?.reason || "").slice(0, 120)}` : (j.timed_out ? "timed out" : "failed shards");
        return r("FAIL", op, `The signed read of ${c.pattern} on OpenSearch ${host} was incomplete (${j._shards?.failed || 0} of ${j._shards?.total || "?"} shards failed${j.timed_out ? ", timed out" : ""}; ${why}).`,
          "Check the domain's health (red or relocating shards) in the AWS console, then rerun.");
      }
      return r("PASS", op, `Signed read of ${c.pattern} accepted.`);
    }
    if (op === "mget") {
      const doc = Array.isArray(j.docs) && j.docs.length === 1 ? j.docs[0] : null;
      if (!doc || typeof doc !== "object" || typeof doc._id !== "string") return notOpenSearch("JSON without docs[]");
      const err = itemError(doc.error);
      if (/security_exception|no permissions for/.test(JSON.stringify(err)))
        return classifyOpenSearch(c, op, { kind: "http", status: 403, body: JSON.stringify(err) }, who);
      if (err.type === "index_not_found_exception") return indexMissing(c);
      if (doc.error) return r("FAIL", op, `OpenSearch ${host} refused the _mget probe item (${err.type || "error"}: ${String(err.reason || "").slice(0, 120)}).`, "Check the index and the indexer role's index permissions.");
      if (typeof doc.found !== "boolean") return notOpenSearch("a docs[] item without found");
      return r("PASS", op, `_mget on ${c.index} allowed (indices:data/read/mget).`);
    }
    if (op === "bulk") {
      const entry = Array.isArray(j.items) && j.items.length === 1 && j.items[0] && typeof j.items[0] === "object" ? j.items[0] : null;
      const item = entry ? (entry.update || entry.delete || entry.index || entry.create) : null;
      if (!item || typeof item !== "object" || typeof item.status !== "number") return notOpenSearch("JSON without items[] results");
      const ie = itemError(item.error);
      if (item.status === 403 || /security_exception|no permissions for/.test(JSON.stringify(ie)))
        return classifyOpenSearch(c, op, { kind: "http", status: 403, body: JSON.stringify(ie) }, who);
      if (ie.type === "index_not_found_exception") return indexMissing(c);
      // The probe's own outcome: the id does not exist, so nothing was written.
      if (ie.type === "document_missing_exception" || item.result === "not_found" || (item.status >= 200 && item.status < 300))
        return r("PASS", op, `_bulk write on ${c.index} allowed (probe touched no document).`);
      return r("FAIL", op, `OpenSearch ${host} refused the _bulk probe item (${item.status} ${ie.type || ""}: ${String(ie.reason || "").slice(0, 120)}).`, "Check the index and the indexer role's write permission on it.");
    }
  }
  return r("FAIL", op, `OpenSearch ${host} answered HTTP ${status} to a signed ${label} request.`, "Check the domain's health in the AWS console.");
}

// ---- SigV4 ---------------------------------------------------------------------
const sha256 = (s) => createHash("sha256").update(s).digest("hex");
const hmac = (k, s) => createHmac("sha256", k).update(s).digest();
const enc = (s) => encodeURIComponent(s).replace(/[!'()*]/g, (ch) => "%" + ch.charCodeAt(0).toString(16).toUpperCase());

/** Signs in place; returns the headers. Canonical form as in the AWS SigV4 test suite (non-S3: the raw path is URI-encoded once more, as botocore does). */
export function sign({ method, url, headers = {}, body = "", region, service, credentials, date = new Date() }) {
  const u = new URL(url);
  const amzDate = date.toISOString().replace(/[:-]|\.\d{3}/g, "");
  const day = amzDate.slice(0, 8);
  const h = { ...headers, host: u.host, "x-amz-date": amzDate };
  if (credentials.sessionToken) h["x-amz-security-token"] = credentials.sessionToken;
  const payload = sha256(body);
  if (service === "es") h["x-amz-content-sha256"] = payload;
  const lower = Object.fromEntries(Object.entries(h).map(([k, v]) => [k.toLowerCase(), String(v).trim().replace(/\s+/g, " ")]));
  const names = Object.keys(lower).sort();
  const path = u.pathname.split("/").map((seg) => enc(seg)).join("/") || "/";
  const query = [...u.searchParams.entries()].map(([k, v]) => [enc(k), enc(v)]).sort((a, b) => (a[0] === b[0] ? (a[1] < b[1] ? -1 : 1) : a[0] < b[0] ? -1 : 1)).map(([k, v]) => `${k}=${v}`).join("&");
  const canonical = [method, path, query, names.map((n) => `${n}:${lower[n]}`).join("\n") + "\n", names.join(";"), payload].join("\n");
  const scope = `${day}/${region}/${service}/aws4_request`;
  const toSign = ["AWS4-HMAC-SHA256", amzDate, scope, sha256(canonical)].join("\n");
  const key = hmac(hmac(hmac(hmac(`AWS4${credentials.secretAccessKey}`, day), region), service), "aws4_request");
  const signature = createHmac("sha256", key).update(toSign).digest("hex");
  h.authorization = `AWS4-HMAC-SHA256 Credential=${credentials.accessKeyId}/${scope}, SignedHeaders=${names.join(";")}, Signature=${signature}`;
  return h;
}

// ---- I/O -------------------------------------------------------------------------
function request(url, { method = "GET", headers = {}, body = "" } = {}) {
  // An explicit length: Node would otherwise send the body chunked.
  if (body) headers = { ...headers, "content-length": Buffer.byteLength(body) };
  return new Promise((resolve) => {
    const u = new URL(url);
    const req = https.request({ method, hostname: u.hostname, port: u.port || 443, path: u.pathname + u.search, headers, servername: u.hostname, timeout: TIMEOUT_MS }, (res) => {
      let data = "";
      res.setEncoding("utf8");
      res.on("data", (d) => { if (data.length < 8192) data += d; });
      res.on("end", () => resolve({ kind: "http", status: res.statusCode, body: data.slice(0, 4000) }));
    });
    req.on("timeout", () => req.destroy(Object.assign(new Error("timeout"), { code: "timeout" })));
    req.on("error", (e) => resolve({ kind: "network", detail: String(e.code || e.message || e).slice(0, 80) }));
    if (body) req.write(body);
    req.end();
  });
}

async function fetchCredentials(env) {
  const uri = env.AWS_CONTAINER_CREDENTIALS_FULL_URI;
  if (!trustedCredentialsUri(uri)) return { kind: "untrusted" };
  let token = env.AWS_CONTAINER_AUTHORIZATION_TOKEN || "";
  try { if (env.AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE) token = readFileSync(env.AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE, "utf8").trim(); }
  catch (e) { return { kind: "network", detail: `token file: ${e.code || e.message}` }; }
  try {
    const res = await fetch(uri, { headers: token ? { authorization: token } : {}, signal: AbortSignal.timeout(TIMEOUT_MS) });
    const text = await res.text();
    if (!res.ok) return { kind: "http", status: res.status, detail: text.replace(/\s+/g, " ").slice(0, 200) };
    const j = JSON.parse(text);
    if (!j.AccessKeyId || !j.SecretAccessKey) return { kind: "invalid" };
    return { kind: "ok", credentials: { accessKeyId: j.AccessKeyId, secretAccessKey: j.SecretAccessKey, sessionToken: j.Token } };
  } catch (e) {
    return { kind: "network", detail: String((e && (e.cause?.code || e.code || e.name)) || e).slice(0, 80) };
  }
}

async function callerIdentity(c, credentials, env) {
  const endpoint = (env.AWS_ENDPOINT_URL_STS || `https://sts.${c.region}.amazonaws.com`).replace(/\/$/, "") + "/";
  const body = "Action=GetCallerIdentity&Version=2011-06-15";
  const headers = sign({ method: "POST", url: endpoint, headers: { "content-type": "application/x-www-form-urlencoded; charset=utf-8" }, body, region: c.region, service: "sts", credentials });
  const res = await request(endpoint, { method: "POST", headers, body });
  if (res.kind === "network") return { ...res, endpoint: new URL(endpoint).host };
  const arn = (/<Arn>([^<]+)<\/Arn>/.exec(res.body) || [])[1];
  return res.status === 200 && arn ? { kind: "ok", arn } : { ...res, endpoint: new URL(endpoint).host };
}

function tcpCheck(c) {
  return new Promise((resolve) => {
    const s = net.connect({ host: c.host, port: c.port });
    const t = setTimeout(() => { s.destroy(); resolve({ kind: "error", code: "timeout" }); }, TIMEOUT_MS);
    s.on("connect", () => { clearTimeout(t); s.end(); resolve({ kind: "ok" }); });
    s.on("error", (e) => { clearTimeout(t); resolve({ kind: "error", code: e.code || e.message }); });
  });
}

function tlsCheck(c) {
  return new Promise((resolve) => {
    const s = tls.connect({ host: c.host, port: c.port, servername: c.host, rejectUnauthorized: true });
    const t = setTimeout(() => { s.destroy(); resolve({ kind: "error", code: "timeout" }); }, TIMEOUT_MS);
    s.on("secureConnect", () => { clearTimeout(t); const p = s.getProtocol?.() || "TLS"; s.end(); resolve({ kind: "ok", protocol: p }); });
    s.on("error", (e) => { clearTimeout(t); resolve({ kind: "error", code: e.code || e.message }); });
  });
}

async function signed(c, credentials, method, path, body = "", contentType = "application/json") {
  const url = c.url + path;
  const headers = sign({ method, url, headers: { accept: "application/json", ...(body ? { "content-type": contentType } : {}) }, body, region: c.region, service: "es", credentials });
  return request(url, { method, headers, body });
}

// ---- main ----------------------------------------------------------------------
export async function run(env = process.env, print = console.log) {
  const c = config(env);
  const results = [];
  const emit = (x) => { results.push(x); print(`${x.status} ${c.role} ${x.check}: ${x.cause}${x.fix ? ` | fix: ${x.fix}` : ""}`); };
  if (c.urlRaw && !c.url) {
    emit(r("FAIL", "config", `The OpenSearch URL ${JSON.stringify(c.urlRaw)} is not a base https origin (or a bare host) with a port from 1 to 65535.`,
      `Set ${c.urlValue} to https://<the OpenSearch domain endpoint>.`));
    return finish(c, results, print);
  }
  if (!c.url || !c.region) {
    emit(r("SKIP", "opensearch", "No OpenSearch URL and region for this workload; nothing to check."));
    return finish(c, results, print);
  }
  print(`search preflight: ${c.workload} (ServiceAccount ${c.namespace}/${c.serviceAccount}) -> ${c.url} (${c.region}), index ${c.index}`);

  // (a) credentials, (b) identity
  let credentials = null;
  let who = {};
  const envProblem = classifyCredentialEnv(c, env);
  if (envProblem) emit(envProblem);
  else {
    const fetched = await fetchCredentials(env);
    emit(classifyCredentialFetch(c, fetched));
    if (fetched.kind === "ok") {
      credentials = fetched.credentials;
      const id = await callerIdentity(c, credentials, env);
      emit(classifySts(c, id));
      if (id.kind === "ok") who.arn = id.arn;
    }
  }
  // (c) network: runs without credentials too, so one run shows every problem.
  const tcp = await tcpCheck(c);
  emit(classifyTcp(c, tcp));
  if (tcp.kind === "ok") emit(classifyTls(c, await tlsCheck(c)));
  const reachable = results.every((x) => !(x.check === "network" || x.check === "tls") || x.status === "PASS");

  // (d)/(e) signed requests
  if (credentials && reachable) {
    const a = await signed(c, credentials, "GET", "/_plugins/_security/authinfo");
    if (a.kind === "http" && a.status === 200) {
      try { const j = JSON.parse(a.body); who = { ...who, user: j.user_name, roles: j.roles || [], backend_roles: j.backend_roles || [] }; } catch { /* FGAC off */ }
    }
    const id = randomBytes(6).toString("hex");
    if (c.role === "indexer") {
      emit(classifyOpenSearch(c, "health", await signed(c, credentials, "GET", "/_cluster/health"), who));
      const mget = await signed(c, credentials, "POST", `/${c.index}/_mget?realtime=true&_source=false`, JSON.stringify({ ids: [`agent-relay-preflight-${id}`] }));
      let missing = false;
      try { missing = mget.status === 200 && ((JSON.parse(mget.body).docs || [])[0] || {}).error?.type === "index_not_found_exception"; } catch { /* unknown */ }
      if (missing) {
        // Fine-grained access control lets _mget and _bulk on a missing index through, so
        // neither proves a permission until the bootstrap Job has created the index.
        emit(indexMissing(c));
      } else {
        const m = classifyOpenSearch(c, "mget", mget, who);
        emit(m);
        const action = bulkProbe(c, m, id);
        if (action) emit(classifyOpenSearch(c, "bulk", await signed(c, credentials, "POST", "/_bulk", action, "application/x-ndjson"), who));
        else emit(r("SKIP", "bulk", "Bulk write probe not sent: _mget did not answer for the index, so a write probe could change it. The role printed for _mget includes bulk."));
      }
    } else {
      emit(classifyOpenSearch(c, "search", await signed(c, credentials, "POST", `/${c.pattern}/_search?ignore_unavailable=true&allow_no_indices=true`, JSON.stringify({ size: 0, query: { match_none: {} } })), who));
    }
  } else if (!reachable || !credentials) {
    emit(r("SKIP", "opensearch", `Signed requests not sent: ${!credentials ? "no AWS credentials" : "OpenSearch unreachable"} (see above).`));
  }
  return finish(c, results, print);
}

function finish(c, results, print) {
  const failed = results.filter((x) => x.status === "FAIL");
  print(`RESULT ${c.role}: ${failed.length ? `FAIL (${failed.map((x) => x.check).join(", ")})` : "PASS"}${failed.length && c.warnOnly ? " (warnOnly: not blocking)" : ""}`);
  if (failed.length) {
    // The first cause stays in the Pod status after the log is gone.
    try { writeFileSync("/dev/termination-log", failed.map((x) => `${x.check}: ${x.cause}`).join("\n").slice(0, 3800)); } catch { /* not in a pod */ }
  }
  return { results, code: failed.length && !c.warnOnly ? 1 : 0 };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  run().then(({ code }) => process.exit(code), (e) => { console.log(`FAIL preflight error: ${String(e && e.stack || e).slice(0, 300)}`); process.exit(1); });
}
