#!/usr/bin/env python3
"""Drive "Continue with Okta" on the local stack's /login with Playwright.

    python3 browser_signin.py <cases.json> <evidence-dir>

cases.json (0600, written by browser.sh) is
  {"site": "https://relay.kind.agentrelay.com", "edge": "127.0.0.1",
   "spki": "<base64 sha256 SPKI>,..."   (local edge keys whose TLS errors are ignored),
   "allowedDomain": "example.com"      (the stack's allowed email domain),
   "cases": [{"name": ..., "email": ..., "password": ..., "expect": "member" | "okta_refused" | "control_refused"}]}
Passwords are filled into the page and never printed. Prints one JSON result
per case and exits 1 if any case does not match its expectation. Screenshots of
each case's final page go to <evidence-dir>.
"""
import json
import re
import sys
from urllib.parse import urlsplit

# Set by main(); verdict() is pure so test_browser_signin.py can run it
# without Playwright or a browser.
SITE = HOST = EVIDENCE = None
config = {}


def okta_sign_in(page, email, password):
    """Okta Identity Engine (identifier first) or the classic widget."""
    page.wait_for_selector('input[name="identifier"], input[name="username"], #okta-signin-username', timeout=30000)
    if page.locator('input[name="identifier"]').count():
        page.fill('input[name="identifier"]', email)
        page.locator('input[type="submit"], button[type="submit"]').first.click()
        # A person not assigned to the app is refused right after the identifier.
        secret_box = page.locator('input[name="credentials.passcode"], input[type="password"]')
        refused = page.get_by_text(re.compile("not assigned to the client application|not allowed to access this app", re.I))
        secret_box.or_(refused).first.wait_for(timeout=30000)
        if not secret_box.count():
            return
        page.fill('input[name="credentials.passcode"], input[type="password"]', password)
    else:
        page.fill('input[name="username"], #okta-signin-username', email)
        page.fill('input[name="password"], #okta-signin-password', password)
    page.locator('input[type="submit"], button[type="submit"]').first.click()


def fetch_status(page, path):
    """GET from inside the page: the browser's host mapping and cookies apply
    (page.request would bypass the --host-resolver-rules mapping)."""
    if urlsplit(page.url).hostname != HOST:
        page.goto(SITE + "/login", wait_until="domcontentloaded")
    return page.evaluate("""async (path) => {
        const r = await fetch(path, {credentials: "include", headers: {accept: "application/json"}});
        let body = {}; try { body = await r.json(); } catch (e) {}
        return [r.status, body];
    }""", path)


def session(page):
    return fetch_status(page, "/cloud/api/auth/session")


def verdict(case, result, host, allowed_domain):
    """Does this case's observed result match its expectation?"""
    denied_at_okta = (result.get("finalHost") != host and bool(result.get("oktaMessage"))) or any(
        "error=access_denied" in c for c in result.get("callbacks", []))
    code_returned = any("code" in c for c in result.get("callbacks", []))
    e = case["expect"]
    if e == "member":
        ok = (result.get("sessionStatus") == 200 and (result.get("email") or "").lower() == case["email"].lower()
              and result.get("role") == "member" and result.get("usageStatus") == 403
              and result.get("finalHost") == host)
    elif e == "okta_refused":
        ok = result.get("sessionStatus") == 401 and "error" not in result and denied_at_okta and not code_returned
    elif e == "control_refused":
        # Okta authenticated the person (a code came back); Control refused the session.
        # Control's domain refusal, naming this person's domain and the allowed one.
        rejected = case["email"].rsplit("@", 1)[1]
        # Control lowercases domains; compare without case.
        want = ("Accounts from " + rejected + " can't sign in here. Use your " + allowed_domain + " account.").casefold()
        ok = (result.get("sessionStatus") == 401 and result.get("finalHost") == host
              and "error" not in result and code_returned and want in (result.get("siteMessage") or "").casefold())
    else:
        ok = False
    return ok


def run_case(browser, case):
    context = browser.new_context()  # TLS errors are ignored only for the pinned local keys
    page = context.new_page()
    result = {"case": case["name"], "expect": case["expect"]}
    shot = False
    callbacks = []  # query keys (never values) of each OIDC callback the browser reached
    page.on("framenavigated", lambda f: f == page.main_frame and urlsplit(f.url).path == "/login/oidc/callback"
            and callbacks.append(sorted(re.findall(r"(?:^|&)([^=&]+)=", urlsplit(f.url).query))
                                 + (["error=access_denied"] if "error=access_denied" in f.url else [])))
    try:
        button = page.get_by_role("button", name=re.compile("Continue with Okta")).or_(
            page.get_by_role("link", name=re.compile("Continue with Okta")))
        for attempt in range(6):  # the dashboard may still be settling after a reconcile
            page.goto(SITE + "/login", wait_until="networkidle")
            try:
                button.first.wait_for(timeout=20000)
                break
            except Exception as wait_error:  # Playwright's TimeoutError
                if type(wait_error).__name__ != "TimeoutError" or attempt == 5:
                    raise
        result["loginAttempts"] = attempt + 1
        button.first.click(timeout=30000)
        page.wait_for_url(re.compile(r"^https://[^/]*okta\.com/"), timeout=30000)
        result["oktaHost"] = urlsplit(page.url).hostname
        okta_sign_in(page, case["email"], case["password"])
        # Back on the site (signed in or refused by Control), or stopped at Okta.
        try:
            page.wait_for_url(lambda u: urlsplit(u).hostname == HOST, timeout=45000)
            page.wait_for_load_state("networkidle")
        except Exception as wait_error:  # Playwright's TimeoutError: stopped at Okta
            if type(wait_error).__name__ != "TimeoutError":
                raise
        final = urlsplit(page.url)
        result["finalHost"], result["finalPath"] = final.hostname, final.path
        # Evidence of where the person ended up, before any check navigates away.
        page.screenshot(path=EVIDENCE + "/" + case["name"] + ".png", full_page=True)
        shot = True
        text = page.inner_text("body")[:4000]
        if final.hostname != HOST:
            m = re.search(r"(not allowed to access this app|not assigned to the client application)", text, re.I)
            result["oktaMessage"] = m.group(0) if m else None
        else:
            # Control's domain refusal if shown anywhere on the page, else the first
            # refusal-like line (verdict() requires the exact domain message).
            m = (re.search(r"Accounts from \S+ can't sign in here\. Use your \S+ account\.", text, re.I)
                 or re.search(r"[^\n]{0,160}(can't sign in|cannot sign in|not allowed|not permitted)[^\n]{0,160}", text, re.I))
            result["siteMessage"] = m.group(0).strip() if m else None
        status, body = session(page)
        result["sessionStatus"] = status
        if status == 200:
            result["email"] = body.get("user", {}).get("email")
            result["role"] = body.get("currentOrganization", {}).get("role")
            result["organization"] = body.get("currentOrganization", {}).get("name")
            org = body.get("currentOrganization", {}).get("id")
            if org:
                result["usageStatus"] = fetch_status(page, "/cloud/api/v1/organizations/" + org + "/usage?days=7")[0]  # owner-only
    except Exception as error:  # noqa: BLE001 - report every case
        result["error"] = type(error).__name__ + ": " + str(error).splitlines()[0][:300]
    finally:
        if not shot:
            try:
                page.screenshot(path=EVIDENCE + "/" + case["name"] + ".png", full_page=True)
            except Exception:  # noqa: BLE001 - evidence must not replace the case result
                pass
        context.close()
    result["callbacks"] = callbacks
    result["pass"] = verdict(case, result, HOST, config["allowedDomain"])
    return result


def main():
    global SITE, HOST, EVIDENCE, config
    from playwright.sync_api import sync_playwright
    config = json.load(open(sys.argv[1]))
    EVIDENCE = sys.argv[2]
    SITE = config["site"].rstrip("/")
    HOST = urlsplit(SITE).hostname
    with sync_playwright() as p:
        browser = p.chromium.launch(args=["--host-resolver-rules=MAP " + HOST + " " + config.get("edge", "127.0.0.1"),
                                          "--ignore-certificate-errors-spki-list=" + config["spki"]])
        results = [run_case(browser, c) for c in config["cases"]]
        browser.close()
    for r in results:
        print(json.dumps(r, sort_keys=True))
    sys.exit(0 if all(r["pass"] for r in results) else 1)


if __name__ == "__main__":
    main()
