"""Exercise the rendered Helm hook against a loopback-only TLS issuer."""
import base64
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import ssl
import subprocess
import tempfile
import threading
import unittest
from urllib.parse import parse_qs

import yaml


class OktaTest(unittest.TestCase):
    @classmethod
    def render(cls, *options):
        args = ["helm", "template", "proof", "charts/agent-relay"]
        for path in ("charts/agent-relay/values-eks.yaml", "charts/agent-relay/values-eks-rds-native.yaml",
                     "ci/agent-relay/eks-rds-native-site-values.yaml"):
            args.extend(["-f", path])
        docs = yaml.safe_load_all(subprocess.check_output(args + list(options)))
        return next((d for d in docs if d and d["metadata"]["name"] == "proof-okta"), None)

    def test_disabled(self):
        self.assertIsNone(self.render())

    def test_probe(self):
        with tempfile.TemporaryDirectory() as directory:
            self.exercise(Path(directory))

    def exercise(self, tmp):
        cert, key, secret = (tmp / name for name in ("cert", "key", "secret"))
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
                        "-keyout", key, "-out", cert], check=True, stderr=subprocess.DEVNULL)
        requests = []
        callback = "https://dashboard.ci.company/login/oidc/callback"

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self, status, body):
                self.send_response(status)
                self.send_header("Location", issuer + "/forwarded")
                self.end_headers()
                self.wfile.write(json.dumps(body).encode())

            def do_GET(self):
                requests.append((self.path, self.headers.get("Authorization")))
                self.reply(503 if case == "unavailable" else 200, {
                    "issuer": issuer + ("/other" if case == "identity" else ""),
                    "token_endpoint": ("https://localhost:" + str(server.server_port)
                                       if case == "foreign" else issuer) + "/token"})

            def do_POST(self):
                form = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
                requests.append((self.path, self.headers.get("Authorization"), form))
                valid = self.headers.get("Authorization") == expected
                self.reply(307 if case == "forward" else 400 if valid else 401,
                           {"error": "invalid_grant" if valid else "invalid_client"})

        server = HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        issuer = f"https://127.0.0.1:{server.server_port}/oauth2/test"
        expected = "Basic " + base64.b64encode(b"fixture:local%3Asecret").decode()
        pod = self.render("--set", "oktaTest.enabled=true,relay-control.auth.oidc.issuer=" + issuer +
                          ",relay-control.auth.oidc.clientId=fixture,relay-control.auth.oidc.redirectUrl=" +
                          callback + ",relay-control.secretKeys.oidcClientSecret=fixture-key")
        spec = pod["spec"]
        self.assertFalse(spec["automountServiceAccountToken"])
        volume = spec["volumes"][0]["secret"]
        self.assertEqual(volume["secretName"], "agent-relay-secrets")
        self.assertEqual(volume["items"], [{"key": "fixture-key", "path": "client-secret"}])
        self.assertEqual(pod["metadata"]["annotations"]["helm.sh/hook"], "test")
        container = spec["containers"][0]
        base = {v["name"]: v["value"] for v in container["env"]}
        base.update(SELFHOST_OIDC_CLIENT_SECRET_FILE=str(secret), NODE_EXTRA_CA_CERTS=str(cert))
        for case, message, posts in [
                ("success", "invalid_grant", 1), ("invalid", "invalid_client", 1),
                ("unavailable", "discovery unavailable", 0), ("identity", "issuer mismatch", 0),
                ("foreign", "issuer HTTPS origin", 0), ("forward", "unexpected response", 1),
                ("callback", "dashboard callback", 0), ("http", "invalid issuer", 0)]:
            with self.subTest(case=case):
                requests.clear()
                secret.write_text("wrong-secret" if case == "invalid" else "local:secret\n")
                env = {**os.environ, **base}
                if case == "callback":
                    env["SELFHOST_OIDC_REDIRECT_URL"] = callback.replace("dashboard.", "other.")
                if case == "http":
                    env["SELFHOST_OIDC_ISSUER"] = issuer.replace("https:", "http:")
                run = subprocess.run(container["command"] + container["args"], env=env,
                                     capture_output=True, text=True, timeout=20)
                output = run.stdout + run.stderr
                self.assertEqual(run.returncode, 0 if case == "success" else 1, output)
                self.assertIn(message, output)
                for sensitive in ("local:secret", "wrong-secret", expected):
                    self.assertNotIn(sensitive, output)
                if case in ("http", "callback"):
                    self.assertEqual(requests, [])
                    continue
                self.assertEqual(requests[0], ("/oauth2/test/.well-known/openid-configuration", None))
                self.assertEqual(len(requests), posts + 1)
                if posts:
                    self.assertEqual(requests[1][0], "/oauth2/test/token")
                    self.assertEqual(requests[1][2], {"grant_type": ["authorization_code"],
                                     "code": ["kit-probe-not-a-real-code"], "redirect_uri": [callback]})


if __name__ == "__main__":
    unittest.main()
