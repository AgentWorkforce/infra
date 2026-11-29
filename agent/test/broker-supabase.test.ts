import assert from "node:assert/strict";
import { test } from "node:test";
import { supabaseReadonlyIssuer, validateSupabaseReadonlyProfile, type SupabaseReadonlyProfile } from "../broker/src/supabase.ts";

const REF = "abcdefghijklmnopqrst";
const NOW = new Date("2026-11-29T00:00:00Z");
const ACCESS = "access-token-that-must-not-appear-in-errors";
const REFRESH = "refresh-token-that-must-not-appear-in-errors";
const SECRET = "client-secret-that-must-not-appear-in-errors";
const profile: SupabaseReadonlyProfile = { projectRef: REF, scopes: ["projects:read"], maxLifetimeSeconds: 3600 };
const good = { access_token: ACCESS, refresh_token: REFRESH, token_type: "Bearer", scope: "projects:read", project_refs: [REF], expires_in: 3600 };

function fixture(overrides: Record<string, unknown> = {}) {
  let calls = 0;
  const rotated: string[] = [];
  const issue = supabaseReadonlyIssuer({
    profile, now: () => NOW,
    store: {
      load: async () => ({ clientId: "client-id", clientSecret: SECRET, refreshToken: REFRESH }),
      rotate: async (refresh) => { rotated.push(refresh); },
    },
    fetchImpl: (async (url, options) => {
      calls++;
      assert.equal(url, "https://api.supabase.com/v1/oauth/token");
      assert.equal(options?.method, "POST");
      assert.equal(options?.redirect, "error");
      assert.equal(new URLSearchParams(options?.body as URLSearchParams).get("refresh_token"), REFRESH);
      assert.equal((options?.headers as Record<string, string>).Authorization, `Basic ${Buffer.from(`client-id:${SECRET}`).toString("base64")}`);
      return new Response(JSON.stringify({ ...good, ...overrides }), { status: 200 });
    }) as typeof fetch,
  });
  return { issue, calls: () => calls, rotated };
}

test("Supabase delivers only project-bound projects:read access; refresh credentials stay private", async () => {
  const s = fixture();
  const token = await s.issue();
  assert.equal(token.access, "read-only");
  assert.equal(token.projectRef, REF);
  assert.deepEqual(token.scopes, ["projects:read"]);
  assert.equal(token.accessToken, ACCESS);
  assert.equal(token.expiration, "2026-11-29T01:00:00.000Z");
  assert.equal(JSON.stringify(token).includes(REFRESH), false);
  assert.equal(JSON.stringify(token).includes(SECRET), false);
  assert.deepEqual(s.rotated, [REFRESH]);
});

test("read-write, secret-read, wildcard, missing and unrelated read scopes are refused", async () => {
  for (const scope of ["projects:read projects:write", "projects:write", "secrets:read", "projects:read secrets:read", "all", "*", undefined, "", "projects:read database:read"]) {
    const s = fixture({ scope });
    await assert.rejects(s.issue(), /read-only issuance unavailable/);
    assert.equal(s.calls(), 1);
  }
});

test("null, empty, expanded and mismatched project grants are refused", async () => {
  for (const project_refs of [null, [], undefined, [REF, "tsrqponmlkjihgfedcba"], ["tsrqponmlkjihgfedcba"], [REF, REF]]) {
    await assert.rejects(fixture({ project_refs }).issue(), /read-only issuance unavailable/);
  }
});

test("provider lifetime is enforced; a one-hour token cannot be labelled fifteen minutes", async () => {
  for (const expires_in of [0, -1, 3601, 3600.5, "3600", null]) {
    await assert.rejects(fixture({ expires_in }).issue(), /read-only issuance unavailable/);
  }
  await assert.rejects(fixture().issue(900), /read-only issuance unavailable/);
  const s = fixture({ expires_in: 900 });
  assert.equal((await s.issue(900)).expiration, "2026-11-29T00:15:00.000Z");
  for (const maximum of [0, 3601, 1.5]) await assert.rejects(s.issue(maximum), /read-only issuance unavailable/);
});

test("unsafe profile refuses before contacting Supabase", () => {
  for (const value of [{ ...profile, scopes: ["secrets:read"] }, { ...profile, scopes: ["projects:read", "projects:write"] }, { ...profile, projectRef: "*" }, { ...profile, maxLifetimeSeconds: 7200 }]) {
    assert.throws(() => validateSupabaseReadonlyProfile(value));
  }
});

test("refresh rotation must persist before access can be delivered", async () => {
  const issue = supabaseReadonlyIssuer({ profile, now: () => NOW,
    store: { load: async () => ({ clientId: "client-id", clientSecret: SECRET, refreshToken: REFRESH }), rotate: async () => { throw new Error(`private store error ${REFRESH}`); } },
    fetchImpl: (async () => new Response(JSON.stringify(good), { status: 200 })) as typeof fetch,
  });
  await assert.rejects(issue(), (error: Error) => {
    assert.equal(error.message.includes(REFRESH), false);
    assert.equal(error.message.includes(SECRET), false);
    assert.equal(error.message.includes(ACCESS), false);
    return /read-only issuance unavailable/.test(error.message);
  });
});

test("provider errors and non-Bearer or malformed token responses never leak credentials", async () => {
  for (const body of [{ token_type: "Other" }, { access_token: "short" }, { access_token: "bad token with whitespace" }, { refresh_token: "bad" }]) {
    await assert.rejects(fixture(body).issue(), /read-only issuance unavailable/);
  }
  const issue = supabaseReadonlyIssuer({ profile,
    store: { load: async () => ({ clientId: "client-id", clientSecret: SECRET, refreshToken: REFRESH }), rotate: async () => {} },
    fetchImpl: (async () => { throw new Error(`${SECRET} ${REFRESH} ${ACCESS}`); }) as typeof fetch,
  });
  await assert.rejects(issue(), (error: Error) => ![SECRET, REFRESH, ACCESS].some((value) => error.message.includes(value)));
});
