#!/usr/bin/env python3
"""A stateful stand-in for the parts of the Okta API that okta-setup.sh calls.

    python3 -I mock_okta.py <port-file> <request-log>

Binds 127.0.0.1 on a free port and writes the port to <port-file>. Every
request is appended to <request-log> as one JSON line (method, path, and
whether the SSWS token matched), so the test can assert exactly what reached
"Okta", including that nothing did when the script refuses early.

State: one group named by MOCK_GROUP (default "Agent Relay Users"); apps
created with POST /api/v1/apps are kept, so a second run sees the active
"Agent Relay" app. The client secret is MOCK_CLIENT_SECRET.
"""
import json
import os
import sys
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

PORT_FILE, LOG = sys.argv[1], sys.argv[2]
TOKEN = os.environ.get("MOCK_TOKEN", "mock-okta-token")
GROUP = {"id": "00gmockgroup", "profile": {"name": os.environ.get("MOCK_GROUP", "Agent Relay Users")}}
SECRET = os.environ.get("MOCK_CLIENT_SECRET", "mock-client-secret")
APPS = []
MALFORMED = object()  # body() result for an unparseable body (JSON null is a valid body)
ASSIGNED = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def record(self, body=None):
        url = urlsplit(self.path)
        entry = {"method": self.command, "path": url.path, "query": parse_qs(url.query),
                 "auth": self.headers.get("Authorization") == "SSWS " + TOKEN}
        if body is not None:
            entry["body"] = body
        with open(LOG, "a") as f:
            f.write(json.dumps(entry) + "\n")
        return url

    def authed(self):
        if self.headers.get("Authorization") != "SSWS " + TOKEN:
            self.reply(401, {"errorCode": "E0000011", "errorSummary": "Invalid token provided"})
            return False
        return True

    def do_GET(self):
        url = self.record()
        base = "http://" + self.headers.get("Host", "127.0.0.1")
        if url.path == "/.well-known/openid-configuration":
            return self.reply(200, {"issuer": base, "authorization_endpoint": base + "/oauth2/v1/authorize"})
        if not self.authed():
            return
        q = parse_qs(url.query)
        if url.path == "/api/v1/apps":
            term = q.get("q", [""])[0]
            return self.reply(200, [a for a in APPS if a["label"].startswith(term)])
        if url.path == "/api/v1/groups":
            term = q.get("q", [""])[0]
            return self.reply(200, [GROUP] if GROUP["profile"]["name"].startswith(term) else [])
        if url.path == "/state":
            return self.reply(200, {"apps": APPS, "assigned": ASSIGNED})
        self.reply(404, {"errorCode": "E0000007"})

    def body(self):
        """The JSON body, or MALFORMED after logging the raw body and replying 400."""
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        try:
            return json.loads(raw or b"{}")
        except ValueError:
            self.record(raw.decode("utf-8", "replace"))
            self.reply(400, {"errorCode": "E0000003", "errorSummary": "Malformed JSON"})
            return MALFORMED

    def do_POST(self):
        body = self.body()
        if body is MALFORMED:
            return
        if not isinstance(body, dict):  # recorded, then refused like Okta does
            self.record(body)
            return self.reply(400, {"errorCode": "E0000003", "errorSummary": "Expected a JSON object"})
        url = self.record(body)
        if not self.authed():
            return
        if url.path == "/api/v1/apps":
            app = dict(body, id="0oa" + uuid.uuid4().hex[:17], status="ACTIVE")
            app["credentials"] = {"oauthClient": dict(body.get("credentials", {}).get("oauthClient", {}),
                                                      client_id="0oaclient" + uuid.uuid4().hex[:11],
                                                      client_secret=SECRET)}
            APPS.append(app)
            return self.reply(200, app)
        self.reply(404, {"errorCode": "E0000007"})

    def do_PUT(self):
        body = self.body()
        if body is MALFORMED:
            return
        if not isinstance(body, dict):
            self.record(body)
            return self.reply(400, {"errorCode": "E0000003", "errorSummary": "Expected a JSON object"})
        url = self.record(body)
        if not self.authed():
            return
        parts = url.path.strip("/").split("/")
        if parts[:3] == ["api", "v1", "apps"] and len(parts) == 6 and parts[4] == "groups":
            ASSIGNED.append({"app": parts[3], "group": parts[5]})
            return self.reply(200, {"id": parts[5]})
        self.reply(404, {"errorCode": "E0000007"})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.replace(PORT_FILE + ".tmp", PORT_FILE)
server.serve_forever()
