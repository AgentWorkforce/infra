// Unit tests of charts/sessions-pipeline/files/search-preflight.mjs: URL rule,
// SigV4 signing (AWS test-suite vector) and the one-line cause/fix per failure.
// node --test ci/sessions-pipeline-search-preflight/preflight.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import * as p from "../../charts/sessions-pipeline/files/search-preflight.mjs";

const env = {
  PREFLIGHT_OPENSEARCH_URL: "vpc-relay-abc123.us-west-2.es.amazonaws.com",
  PREFLIGHT_OPENSEARCH_REGION: "us-west-2",
  PREFLIGHT_NAMESPACE: "agent-relay",
  PREFLIGHT_SERVICE_ACCOUNT: "agent-relay-search-indexer",
  PREFLIGHT_EKS_CLUSTER: "relay-eks",
};
const c = p.config(env);
const reader = p.config({ ...env, PREFLIGHT_ROLE: "reader", PREFLIGHT_SERVICE_ACCOUNT: "agent-relay-session-read" });

test("bare host becomes https; anything else stays refused", () => {
  assert.equal(p.normalizeUrl("vpc-x.us-east-1.es.amazonaws.com"), "https://vpc-x.us-east-1.es.amazonaws.com");
  assert.equal(p.normalizeUrl("vpc-x.us-east-1.es.amazonaws.com/"), "https://vpc-x.us-east-1.es.amazonaws.com");
  assert.equal(p.normalizeUrl("search.local:9200"), "https://search.local:9200");
  assert.equal(p.normalizeUrl("https://vpc-x.us-east-1.es.amazonaws.com"), "https://vpc-x.us-east-1.es.amazonaws.com");
  assert.equal(p.normalizeUrl("http://vpc-x.us-east-1.es.amazonaws.com"), "");
  assert.equal(p.normalizeUrl("https://vpc-x.us-east-1.es.amazonaws.com/_dashboards"), "");
  assert.equal(c.url, "https://vpc-relay-abc123.us-west-2.es.amazonaws.com");
  assert.equal(c.index, "relayhistory-transcript-events");
});

test("mixed-case hosts are checked, bad ports are a config failure", async () => {
  assert.equal(p.normalizeUrl("https://VPC-X.us-east-1.es.amazonaws.com"), "https://vpc-x.us-east-1.es.amazonaws.com");
  assert.equal(p.normalizeUrl("Search.Example.com:8443"), "https://search.example.com:8443");
  for (const bad of ["search.example.com:0", "search.example.com:65536", "https://search.example.com:99999"]) assert.equal(p.normalizeUrl(bad), "", bad);
  const lines = [];
  const out = await p.run({ ...env, PREFLIGHT_OPENSEARCH_URL: "https://search.example.com:65536" }, (l) => lines.push(l));
  assert.equal(out.code, 1);
  assert.match(lines.join("\n"), /^FAIL indexer config: The OpenSearch URL "https:\/\/search.example.com:65536" is not a base https origin/m);
});

test("a denied or unproven _mget sends no _bulk at all", () => {
  assert.match(p.bulkProbe(c, { status: "PASS" }, "x"), /^\{"update":\{"_index":"relayhistory-transcript-events","_id":"agent-relay-preflight-x"\}\}\n\{"doc":\{\}\}\n$/);
  for (const m of [{ status: "FAIL" }, { status: "WARN" }, { status: "SKIP" }]) assert.equal(p.bulkProbe(c, m, "x"), null);
});

test("SigV4 matches the AWS test suite (get-vanilla)", () => {
  const h = p.sign({
    method: "GET", url: "https://example.amazonaws.com/", region: "us-east-1", service: "service",
    credentials: { accessKeyId: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY" },
    date: new Date("2015-08-30T12:36:00Z"),
  });
  assert.equal(h.authorization, "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, SignedHeaders=host;x-amz-date, Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31");
});

test("es requests sign the payload hash and the session token", () => {
  const h = p.sign({ method: "POST", url: "https://h.example/relayhistory-*/_search?b=2&a=1", body: "{}", region: "us-west-2", service: "es",
    credentials: { accessKeyId: "A", secretAccessKey: "S", sessionToken: "T" }, date: new Date("2026-01-01T00:00:00Z") });
  // The whole header, as botocore 1.35.99 SigV4Auth computes it for these inputs
  // (wildcard path segment, unsorted query, payload hash, session token).
  assert.equal(h.authorization, "AWS4-HMAC-SHA256 Credential=A/20260101/us-west-2/es/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=f5e177924db1e3b0e3cbd9c754b46eef514f181054b1bb403c32dcd2e8396b48");
  assert.equal(h["x-amz-content-sha256"], "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a");
  assert.equal(h["x-amz-security-token"], "T");
});

test("(a) no Pod Identity association: the exact create line", () => {
  const x = p.classifyCredentialEnv(c, {});
  assert.equal(x.status, "FAIL");
  assert.match(x.cause, /No EKS Pod Identity association for ServiceAccount agent-relay-search-indexer in agent-relay/);
  assert.match(x.fix, /^aws eks create-pod-identity-association --cluster-name relay-eks --region us-west-2 --namespace agent-relay --service-account agent-relay-search-indexer --role-arn <indexer role ARN/);
  const withRole = p.classifyCredentialEnv({ ...c, roleArn: "arn:aws:iam::111122223333:role/relay/indexer" }, {});
  // The note is a shell comment: the line still runs when pasted.
  assert.match(withRole.fix, /--role-arn arn:aws:iam::111122223333:role\/relay\/indexer  # --region must be the EKS cluster's region \(us-west-2 is OpenSearch's/);
  // The EKS cluster's own region when OpenSearch is elsewhere.
  const cross = p.classifyCredentialEnv(p.config({ ...env, PREFLIGHT_EKS_REGION: "eu-west-1" }), {});
  assert.match(cross.fix, /--cluster-name relay-eks --region eu-west-1 --namespace/);
  assert.doesNotMatch(cross.fix, /us-west-2/);
  assert.equal(p.classifyCredentialEnv(c, { AWS_CONTAINER_CREDENTIALS_FULL_URI: "http://169.254.170.23/v1/credentials" }), null);
});

test("(a) IRSA only is named: the services sign only with Pod Identity", () => {
  const x = p.classifyCredentialEnv(c, { AWS_ROLE_ARN: "arn:aws:iam::1:role/x", AWS_WEB_IDENTITY_TOKEN_FILE: "/t" });
  assert.match(x.cause, /IRSA .* no EKS Pod Identity association/);
  assert.match(x.fix, /create-pod-identity-association/);
});

test("(a) agent failures", () => {
  assert.match(p.classifyCredentialFetch(c, { kind: "http", status: 400, detail: "AccessDenied" }).fix, /trust pods\.eks\.amazonaws\.com with sts:AssumeRole and sts:TagSession/);
  assert.match(p.classifyCredentialFetch(c, { kind: "network", detail: "ECONNREFUSED" }).fix, /eks-pod-identity-agent/);
  assert.equal(p.classifyCredentialFetch(c, { kind: "untrusted" }).status, "FAIL");
  assert.equal(p.trustedCredentialsUri("http://169.254.170.23/v1/credentials"), true);
  assert.equal(p.trustedCredentialsUri("http://10.0.0.1/creds"), false);
});

test("(b) STS: role printed; unreachable is only a warning", () => {
  const ok = p.classifySts(c, { kind: "ok", arn: "arn:aws:sts::111122223333:assumed-role/relay-indexer/eks-x" });
  assert.equal(ok.status, "PASS");
  assert.match(ok.cause, /assumed-role\/relay-indexer/);
  assert.equal(p.classifySts(c, { kind: "network", endpoint: "sts.us-west-2.amazonaws.com", detail: "timeout" }).status, "WARN");
  assert.equal(p.classifySts(c, { kind: "http", status: 403, body: "<Code>InvalidClientTokenId</Code>" }).status, "FAIL");
});

test("(c) a TCP timeout names the security group; DNS and TLS are told apart", () => {
  const t = p.classifyTcp(c, { kind: "error", code: "timeout" });
  assert.equal(t.status, "FAIL");
  assert.match(t.cause, /timed out: a security group/);
  assert.match(t.fix, /Allow inbound TCP 443 on the OpenSearch domain's security group/);
  assert.match(p.classifyTcp(c, { kind: "error", code: "ENOTFOUND" }).cause, /does not resolve/);
  assert.match(p.classifyTls(c, { kind: "error", code: "ERR_TLS_CERT_ALTNAME_INVALID" }).cause, /does not name that host/);
  assert.equal(p.classifyTls(c, { kind: "ok", protocol: "TLSv1.3" }).status, "PASS");
});

const fgac = (perm, user = "arn:aws:iam::111122223333:role/relay-indexer") => ({
  kind: "http", status: 403,
  body: JSON.stringify({ error: { type: "security_exception", reason: `no permissions for [${perm}] and User [name=${user}, backend_roles=[${user}], requestedTenant=null]` }, status: 403 }),
});

test("(d) _mget 403 (#572): the documented role and mapping, both ARN forms", () => {
  const cc = { ...c, roleArn: "arn:aws:iam::111122223333:role/relay/relay-indexer" };
  const x = p.classifyOpenSearch(cc, "mget", fgac("indices:data/read/mget"), { user: "arn:aws:iam::111122223333:role/relay-indexer", roles: ["relayhistory_indexer"] });
  assert.equal(x.status, "FAIL");
  assert.match(x.cause, /403 from fine-grained access control\): its role is mapped but lacks indices:data\/read\/mget/);
  assert.match(x.cause, /#572/);
  assert.ok(x.fix.includes(`PUT _plugins/_security/api/roles/relayhistory_indexer ${JSON.stringify(p.indexerRoleBody("relayhistory"))}`));
  assert.ok(x.fix.includes('PUT _plugins/_security/api/rolesmapping/relayhistory_indexer {"backend_roles":["arn:aws:iam::111122223333:role/relay/relay-indexer","arn:aws:iam::111122223333:role/relay-indexer"]}'));
  assert.ok(p.indexerRoleBody("relayhistory").cluster_permissions.includes("indices:data/read/mget"));
  // _delete_by_query scrolls once a document matches; OpenSearch checks scroll at cluster level.
  assert.ok(p.indexerRoleBody("relayhistory").cluster_permissions.includes("indices:data/read/scroll*"));
  assert.ok(p.indexerRoleBody("relayhistory").index_permissions[0].allowed_actions.includes("indices:admin/analyze"));
  // On an existing index OpenSearch names the shard action (seen in the local proof).
  const shard = p.classifyOpenSearch(cc, "mget", fgac("indices:data/read/mget[shard]"), { roles: ["relayhistory_indexer"] });
  assert.match(shard.cause, /lacks indices:data\/read\/mget\[shard\]\./);
});

test("(d) unmapped role, bulk item 403, missing index", () => {
  const x = p.classifyOpenSearch(c, "health", fgac("cluster:monitor/health"), { arn: "arn:aws:sts::111122223333:assumed-role/relay-indexer/s" });
  assert.match(x.cause, /its role is not mapped or lacks cluster:monitor\/health/);
  assert.ok(x.fix.includes('{"backend_roles":["arn:aws:iam::111122223333:role/relay-indexer"]}'));
  const item = p.classifyOpenSearch(c, "bulk", { kind: "http", status: 200, body: JSON.stringify({ errors: true, items: [{ update: { status: 403, error: { type: "security_exception", reason: "no permissions for [indices:data/write/update]" } } }] }) });
  assert.equal(item.status, "FAIL");
  assert.match(item.cause, /lacks indices:data\/write\/update/);
  const missing = p.classifyOpenSearch(c, "bulk", { kind: "http", status: 200, body: JSON.stringify({ errors: true, items: [{ delete: { status: 404, error: { type: "index_not_found_exception" } } }] }) });
  assert.equal(missing.status, "WARN");
  assert.match(missing.cause, /does not exist yet .* not proven yet/);
  assert.match(missing.fix, /helm test <release>/);
  const mgetMissing = p.classifyOpenSearch({ ...c, release: "ar" }, "mget", { kind: "http", status: 200, body: JSON.stringify({ docs: [{ _index: c.index, _id: "x", error: { type: "index_not_found_exception" } }] }) });
  assert.equal(mgetMissing.status, "WARN");
  assert.match(mgetMissing.fix, /helm test ar \(its ar-search-preflight-indexer-test Pod/);
  const mgetOk = p.classifyOpenSearch(c, "mget", { kind: "http", status: 200, body: JSON.stringify({ docs: [{ _index: c.index, _id: "x", found: false }] }) });
  assert.equal(mgetOk.status, "PASS");
});

test("(d) a 2xx that is not the OpenSearch answer never passes", () => {
  const ok200 = (body) => ({ kind: "http", status: 200, body });
  for (const op of ["health", "mget", "bulk", "search"]) {
    for (const body of ["<html>Sign in required</html>", "{}", "[]", "", '{"status":"ok"}', '{"docs":[]}', '{"items":[{}]}', '{"hits":null}']) {
      const x = p.classifyOpenSearch(op === "search" ? reader : c, op, ok200(body));
      assert.equal(x.status, "FAIL", `${op} ${body}`);
    }
  }
  assert.match(p.classifyOpenSearch(c, "health", ok200("<html>Sign in required</html>")).cause, /not JSON, not an OpenSearch cluster health response/);
  assert.match(p.classifyOpenSearch(c, "health", ok200("<html>x</html>")).fix, /domain endpoint itself, not a proxy/);
  assert.equal(p.classifyOpenSearch(c, "health", ok200('{"cluster_name":"x","status":"red"}')).status, "FAIL");
  assert.equal(p.classifyOpenSearch(c, "health", ok200('{"cluster_name":"x","status":"yellow"}')).status, "PASS");
  assert.equal(p.classifyOpenSearch(reader, "search", ok200('{"took":1,"_shards":{"total":1,"successful":1,"failed":0},"hits":{"total":{"value":0},"hits":[]}}')).status, "PASS");
  assert.equal(p.classifyOpenSearch(reader, "search", ok200('{"hits":{"total":{"value":0}}}')).status, "FAIL");
  // A 200 with failed shards or a timeout is not a pass.
  const partial = p.classifyOpenSearch(reader, "search", ok200('{"timed_out":false,"_shards":{"total":2,"successful":1,"failed":1,"failures":[{"shard":0,"reason":{"type":"node_disconnected_exception","reason":"node left"}}]},"hits":{"total":{"value":0},"hits":[]}}'));
  assert.equal(partial.status, "FAIL");
  assert.match(partial.cause, /incomplete \(1 of 2 shards failed; node_disconnected_exception: node left\)/);
  assert.equal(p.classifyOpenSearch(reader, "search", ok200('{"timed_out":true,"_shards":{"total":1,"successful":1,"failed":0},"hits":{"hits":[]}}')).status, "FAIL");
  const denied = p.classifyOpenSearch(reader, "search", ok200('{"_shards":{"total":1,"successful":0,"failed":1,"failures":[{"reason":{"type":"security_exception","reason":"no permissions for [indices:data/read/search] and User [name=r]"}}]},"hits":{"hits":[]}}'));
  assert.equal(denied.status, "FAIL");
  assert.match(denied.cause, /fine-grained access control/);
  // The security failure decides the fix even when another shard failed first.
  const mixed = p.classifyOpenSearch(reader, "search", ok200('{"_shards":{"total":2,"successful":0,"failed":2,"failures":[{"reason":{"type":"node_disconnected_exception","reason":"node left"}},{"reason":{"type":"security_exception","reason":"no permissions for [indices:data/read/search] and User [name=r]"}}]},"hits":{"hits":[]}}'));
  assert.match(mixed.cause, /lacks indices:data\/read\/search/);
  assert.match(mixed.fix, /relayhistory_reader/);
  // allow_no_indices over no matching index: 200 with zero shards proves nothing.
  const none = p.classifyOpenSearch({ ...reader, release: "ar" }, "search", ok200('{"took":0,"_shards":{"total":0,"successful":0,"failed":0},"hits":{"total":{"value":0},"hits":[]}}'));
  assert.equal(none.status, "WARN");
  assert.match(none.cause, /read permission is not proven yet/);
  assert.match(none.fix, /helm test ar \(its ar-search-preflight-reader-test Pod/);
});

test("(d) item-level results inside a 200 bulk/_mget", () => {
  const bulk = (item) => p.classifyOpenSearch(c, "bulk", { kind: "http", status: 200, body: JSON.stringify({ took: 1, errors: true, items: [{ update: item }] }) });
  assert.equal(bulk({ _index: c.index, _id: "x", status: 404, error: { type: "document_missing_exception", reason: "[x]: document missing" } }).status, "PASS");
  assert.equal(bulk({ _index: c.index, _id: "x", status: 404, result: "not_found" }).status, "PASS");
  const sec = bulk({ _index: c.index, _id: "x", status: 403, error: { type: "security_exception", reason: "no permissions for [indices:data/write/bulk[s]] and User [name=u]" } });
  assert.equal(sec.status, "FAIL");
  assert.match(sec.cause, /lacks indices:data\/write\/bulk\[s\]/);
  const other = bulk({ _index: c.index, _id: "x", status: 429, error: { type: "es_rejected_execution_exception", reason: "queue full" } });
  assert.equal(other.status, "FAIL");
  assert.match(other.cause, /es_rejected_execution_exception/);
  const mget = (doc) => p.classifyOpenSearch(c, "mget", { kind: "http", status: 200, body: JSON.stringify({ docs: [doc] }) });
  assert.equal(mget({ _index: c.index, _id: "x", error: { type: "security_exception", reason: "no permissions for [indices:data/read/mget[shard]] and User [name=u]" } }).status, "FAIL");
  assert.equal(mget({ _index: c.index, _id: "x", error: { type: "illegal_argument_exception", reason: "bad" } }).status, "FAIL");
  assert.equal(mget({ _index: c.index, _id: "x" }).status, "FAIL");
});

test("(d) signature and domain-policy 403s", () => {
  const sig = p.classifyOpenSearch(c, "health", { kind: "http", status: 403, body: '{"message":"Credential should be scoped to a valid region."}' });
  assert.match(sig.fix, /region/);
  const pol = p.classifyOpenSearch(c, "health", { kind: "http", status: 403, body: '{"Message":"User: arn:aws:sts::1:assumed-role/x/y is not authorized to perform: es:ESHttpGet because no resource-based policy allows the es:ESHttpGet action"}' });
  assert.match(pol.cause, /403 from the domain access policy/);
  assert.match(pol.fix, /es:ESHttp\*/);
});

test("(e) reader: read-only role body", () => {
  const x = p.classifyOpenSearch(reader, "search", fgac("indices:data/read/search", "arn:aws:iam::111122223333:role/relay-reader"), { user: "arn:aws:iam::111122223333:role/relay-reader" });
  assert.ok(x.fix.includes('PUT _plugins/_security/api/roles/relayhistory_reader {"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["read"]}]}'));
  assert.match(x.cause, /the read API's search/);
  assert.ok(x.fix.includes('PUT _plugins/_security/api/rolesmapping/relayhistory_reader {"backend_roles":["arn:aws:iam::111122223333:role/relay-reader"]}'));
});

// A local port this test bound and released: nothing listens on it.
async function closedPort() {
  const net = await import("node:net");
  const srv = net.createServer();
  await new Promise((ok) => srv.listen(0, "127.0.0.1", ok));
  const { port } = srv.address();
  await new Promise((ok) => srv.close(ok));
  return port;
}

test("run: nothing to check is a clean skip; warnOnly never blocks", async () => {
  const closed = `https://127.0.0.1:${await closedPort()}`;
  const lines = [];
  const skip = await p.run({}, (l) => lines.push(l));
  assert.equal(skip.code, 0);
  assert.match(lines.join("\n"), /SKIP indexer opensearch/);
  const warn = await p.run({ ...env, PREFLIGHT_OPENSEARCH_URL: closed, PREFLIGHT_WARN_ONLY: "true" }, () => {});
  assert.equal(warn.code, 0);
  assert.ok(warn.results.some((x) => x.status === "FAIL"));
  const block = await p.run({ ...env, PREFLIGHT_OPENSEARCH_URL: closed }, () => {});
  assert.equal(block.code, 1);
  assert.deepEqual(block.results.filter((x) => x.status === "FAIL").map((x) => x.check), ["credentials", "network"]);
});
