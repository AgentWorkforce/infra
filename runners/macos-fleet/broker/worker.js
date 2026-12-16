// fleet-runner-jit: POST /mint and GET /idle/cloud. A Mac authenticates with its
// own key (Authorization: Bearer <key>); the sha256 of that key selects the
// repo, installation and runner name it may mint for. The Worker then signs
// a GitHub App JWT, takes a short installation token scoped to that one repo
// with administration:write, and asks GitHub for a JIT runner config. The
// config is returned once, as text/plain, with the runner name in the
// x-fleet-runner-name header. Nothing secret is logged: the audit line has
// the key id (first 12 hex of the sha256), repo, runner name and outcome.

const LABELS = ["fleet-macos-arm64"];
const RUNNER_GROUP_ID = 1; // "Default" (Free plan: the only group)
const API = "https://api.github.com";
const UA = "fleet-runner-jit (AgentWorkforce/infra)";

const text = (status, body, headers = {}) =>
  new Response(body, { status, headers: { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store", ...headers } });

const b64url = (buf) =>
  btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

async function sha256Hex(s) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function pemToPkcs8(pem) {
  const body = pem.replace(/-----[A-Z ]+-----/g, "").replace(/\s+/g, "");
  if (/BEGIN RSA PRIVATE KEY/.test(pem)) {
    throw new Error("GITHUB_APP_PRIVATE_KEY is PKCS#1; convert with: openssl pkcs8 -topk8 -nocrypt -in app.pem");
  }
  return Uint8Array.from(atob(body), (c) => c.charCodeAt(0)).buffer;
}

async function appJwt(env) {
  const key = await crypto.subtle.importKey("pkcs8", pemToPkcs8(env.GITHUB_APP_PRIVATE_KEY),
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const now = Math.floor(Date.now() / 1000);
  const enc = (o) => b64url(new TextEncoder().encode(JSON.stringify(o)));
  const unsigned = `${enc({ alg: "RS256", typ: "JWT" })}.${enc({ iat: now - 60, exp: now + 540, iss: String(env.GITHUB_APP_ID) })}`;
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(unsigned));
  return `${unsigned}.${b64url(sig)}`;
}

async function gh(path, token, body) {
  const r = await fetch(`${API}${path}`, {
    method: body ? "POST" : "GET",
    headers: { authorization: `Bearer ${token}`, accept: "application/vnd.github+json",
      "x-github-api-version": "2022-11-28", "user-agent": UA, ...(body ? { "content-type": "application/json" } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(`github ${path} -> ${r.status} ${j.message || ""}`.trim());
  return j;
}

async function mint(env, machine, slot) {
  const [owner, repo] = machine.repo.split("/");
  const jwt = await appJwt(env);
  const id = machine.installation_id ?? (await gh(`/repos/${owner}/${repo}/installation`, jwt)).id;
  if (!/^[1-9][0-9]*$/.test(String(id))) throw new Error("Invalid installation");
  const inst = await gh(`/app/installations/${id}/access_tokens`, jwt,
    { repositories: [repo], permissions: { administration: "write" } });
  const name = `${machine.name}-${slot}-${Date.now().toString(36)}`;
  const jit = await gh(`/repos/${owner}/${repo}/actions/runners/generate-jitconfig`, inst.token,
    { name, runner_group_id: RUNNER_GROUP_ID, labels: machine.label ? [machine.label] : LABELS, work_folder: "_work" });
  return { name, config: jit.encoded_jit_config };
}

// The Cloud workflow has a separate read capability. Never accept a
// caller-supplied repository, runner name or GitHub permission here.
async function cloudIdle(env) {
  const jwt = await appJwt(env);
  const repo = "/repos/AgentWorkforce/cloud";
  const { id } = await gh(repo + "/installation", jwt);
  if (!Number.isSafeInteger(id) || id <= 0) throw new Error("Invalid installation");
  const { token } = await gh(`/app/installations/${id}/access_tokens`, jwt,
    { repositories: ["cloud"], permissions: { administration: "read" } });
  const runners = [];
  const ids = new Set();
  let total;
  // Bound GitHub calls and fail closed on incomplete or shifting pages.
  for (let page = 1; page <= 10; page++) {
    const data = await gh(repo + "/actions/runners?per_page=100&page=" + page, token);
    total ??= data.total_count;
    if (!Number.isSafeInteger(total) || total < 1 || total > 1000 ||
        total !== data.total_count || !Array.isArray(data.runners) || !data.runners.length) return false;
    for (const runner of data.runners) {
      if (!Number.isSafeInteger(runner.id) || ids.has(runner.id)) return false;
      ids.add(runner.id);
      runners.push(runner);
    }
    if (runners.length >= total) break;
  }
  if (runners.length !== total) return false;
  const live = runners.filter(r => r.status === "online" &&
    r.labels.some(label => label.name === "dogpatch-mini-cloud"));
  return live.length === 1 && live[0].busy === false &&
    /^dogpatch-mini-cloud-[a-z0-9]+$/.test(live[0].name);
}

// The snapshot dispatcher receives only the two eligible labels. This reader
// cannot mint a runner, enumerate other repos or change Actions variables.
async function relayIdle(env) {
  const jwt = await appJwt(env);
  const repo = "/repos/AgentWorkforce/relay-app";
  const { id } = await gh(repo + "/installation", jwt);
  if (!Number.isSafeInteger(id) || id <= 0) throw new Error("Invalid installation");
  const { token } = await gh(`/app/installations/${id}/access_tokens`, jwt,
    { repositories: ["relay-app"], permissions: { administration: "read" } });
  if (!token) throw new Error("Missing installation token");
  const { runners, total_count } = await gh(repo + "/actions/runners?per_page=100", token);
  if (!Array.isArray(runners) || runners.length !== total_count || total_count > 100 ||
      runners.some(r => !Number.isSafeInteger(r.id) || r.id <= 0 || !Array.isArray(r.labels)) ||
      new Set(runners.map(r => r.id)).size !== total_count) throw new Error("Incomplete inventory");
  const available = (label, expected) => {
    const matches = runners.filter(r => r.labels.some(l => l.name === label));
    return matches.length === 1 && matches[0].status === "online" && matches[0].busy === false &&
      expected.test(matches[0].name) ? label : "";
  };
  return { linux: available("linuyc-relay", /^linuyc-linux-[a-z0-9]+$/),
    mac: available("sf-mini-relay", /^sf-mini-a-[a-z0-9]+$/) };
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/healthz") return text(200, "ok\n");
    const check = url.pathname === "/access/linuyc" && request.method === "GET";
    const idle = url.pathname === "/idle/cloud" && request.method === "GET";
    const relay = url.pathname === "/idle/relay-app" && request.method === "GET";
    if (!relay && !check && !idle && (url.pathname !== "/mint" || request.method !== "POST")) return text(404, "not found\n");

    const auth = request.headers.get("authorization") || "";
    const m = /^Bearer\s+(\S+)$/i.exec(auth);
    if (!m) return text(401, "unauthorized\n");
    const keyId = await sha256Hex(m[1]);
    if (relay) {
      if (keyId !== env.RELAY_IDLE_READ_SHA256) return text(403, "forbidden");
      try { return text(200, JSON.stringify(await relayIdle(env)), { "content-type": "application/json" }); }
      catch { return text(503, "unavailable"); }
    }
    if (keyId === env.RELAY_IDLE_READ_SHA256) return text(403, "forbidden");
    if (check) {
      if (keyId !== env.LINUYC_RELAY_SHA256) return text(403, "forbidden");
      const result = {};
      try {
        const jwt = await appJwt(env);
        for (const repo of ["relay", "infra"]) {
          try {
            const install = await gh("/repos/AgentWorkforce/" + repo + "/installation", jwt);
            result[repo] = Number.isSafeInteger(install.id) && install.permissions?.administration === "write";
          } catch (e) {
            if (!String(e.message).includes(" -> 404 ")) throw e;
            result[repo] = false;
          }
        }
      } catch { return text(503, "unavailable"); }
      return text(200, JSON.stringify(result));
    }
    if (idle) {
      if (keyId !== env.CLOUD_IDLE_READ_SHA256) return text(403, "forbidden");
      try { return text(200, await cloudIdle(env) ? "idle" : "unavailable"); }
      catch { return text(503, "unavailable"); }
    }
    if (keyId === env.CLOUD_IDLE_READ_SHA256) return text(403, "forbidden");
    let machines = {};
    try { machines = JSON.parse(env.MACHINE_KEYS || "{}"); } catch { return text(500, "MACHINE_KEYS is not JSON\n"); }
    // Keep the original fleet mapping independent. Each new binding can
    // be revoked separately, and neither the host nor the request picks a repo.
    let machine = machines[keyId];
    if (keyId === env.SF_RELAY_SHA256) {
      machine = { name: "sf-mini", slot: "a", label: "sf-mini-relay", repo: "AgentWorkforce/relay-app" };
    } else if (keyId === env.LINUYC_RELAY_SHA256) {
      machine = { name: "linuyc", slot: "linux", label: "linuyc-relay", repo: "AgentWorkforce/relay-app" };
    } else if (keyId === env.LINUYC_CORE_SHA256) {
      machine = { name: "linuyc-core", slot: "core", label: "linuyc-relay-core", repo: "AgentWorkforce/relay" };
    } else if (keyId === env.LINUYC_INFRA_SHA256) {
      machine = { name: "linuyc-infra", slot: "infra", label: "linuyc-infra", repo: "AgentWorkforce/infra" };
    } else if (keyId === env.FINN_RELAY_SHA256) {
      machine = { name: "finn-mini", slot: "mac", label: "finn-mini-relay", repo: "AgentWorkforce/relay-app" };
    } else if (keyId === env.DOGPATCH_CLOUD_SHA256) {
      machine = { name: "dogpatch-mini", slot: "cloud", label: "dogpatch-mini-cloud", repo: "AgentWorkforce/cloud" };
    }
    const audit = { t: new Date().toISOString(), key: keyId.slice(0, 12), ip: request.headers.get("cf-connecting-ip") };
    if (!machine) { console.log(JSON.stringify({ ...audit, ok: false, why: "unknown key" })); return text(403, "forbidden\n"); }

    let slot = "a";
    try { const b = await request.json(); if (typeof b.slot === "string" && /^[a-z0-9]{1,8}$/.test(b.slot)) slot = b.slot; } catch { /* body optional */ }
    if (machine.slot && machine.slot !== slot) return text(403, "forbidden\n");
    try {
      const { name, config } = await mint(env, machine, slot);
      console.log(JSON.stringify({ ...audit, ok: true, repo: machine.repo, runner: name }));
      return text(200, config, { "x-fleet-runner-name": name });
    } catch (e) {
      console.log(JSON.stringify({ ...audit, ok: false, repo: machine.repo, why: String(e.message || e) }));
      return text(502, "mint failed\n");
    }
  },
};
