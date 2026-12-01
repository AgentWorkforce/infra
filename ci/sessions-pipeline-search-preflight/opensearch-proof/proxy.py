#!/usr/bin/env python3
"""Stand-in for the AWS side of the search preflight proof (run.sh).

One TLS listener, routed by Host:
  creds.preflight.test  the EKS Pod Identity agent: GET /<role> with the token
                        file's value in Authorization returns container
                        credentials; a wrong token gets the agent's 400.
  sts.preflight.test    sts:GetCallerIdentity: verifies the SigV4 signature with
                        botocore (an implementation independent of the probe's)
                        and answers the assumed-role ARN.
  search.preflight.test OpenSearch Service: verifies the SigV4 signature with
                        botocore for service "es" in REGION, then forwards to a
                        real OpenSearch (security plugin on) as the internal user
                        whose backend role is the IAM role ARN, the way FGAC maps
                        an IAM principal. Signature errors answer as AWS does.
"""
import base64
import hashlib
import json
import os
import ssl
import sys
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest, HTTPHeaders
from botocore.credentials import Credentials

REGION = os.environ.get('REGION', 'us-west-2')
OPENSEARCH = os.environ.get('OPENSEARCH', 'https://opensearch:9200')
TOKEN = open('/certs/token').read().strip()
ACCOUNT = '111122223333'
KEYS = {  # access key -> (secret, session token, role, OpenSearch internal user)
    'AKIAPREFLIGHTINDEXER': ('indexer-secret-key', 'indexer-session-token', 'relay-indexer', 'indexer-user'),
    'AKIAPREFLIGHTREADER0': ('reader-secret-key', 'reader-session-token', 'relay-reader', 'reader-user'),
}
USER_PASSWORD = os.environ['USER_PASSWORD']
VERIFIED = {'ok': 0, 'bad': 0}


def verify(handler, body, service):
    """(access key, None) when botocore computes the same signature, else (None, AWS-like error body)."""
    auth = handler.headers.get('Authorization', '')
    if not auth.startswith('AWS4-HMAC-SHA256 '):
        return None, {'message': 'Missing Authentication Token'}
    try:
        parts = dict(p.strip().split('=', 1) for p in auth[len('AWS4-HMAC-SHA256 '):].split(','))
        key, day, region, svc, terminator = parts['Credential'].split('/')
        parts['SignedHeaders'], parts['Signature']
    except (KeyError, ValueError):
        return None, {'message': 'Authorization header requires Credential, SignedHeaders and Signature.'}
    if svc != service or terminator != 'aws4_request':
        return None, {'message': f'Credential should be scoped to correct service: {service!r}.'}
    if key not in KEYS:
        return None, {'message': 'The security token included in the request is invalid.'}
    if service == 'es' and region != REGION:
        return None, {'message': 'Credential should be scoped to a valid region. '}
    secret, token, _, _ = KEYS[key]
    signed = parts['SignedHeaders'].split(';')
    headers = {h: handler.headers[h] for h in signed if h in handler.headers}
    req = AWSRequest(method=handler.command, url='https://' + handler.headers['Host'] + handler.path, data=body, headers=headers)
    req.context['timestamp'] = handler.headers['X-Amz-Date']
    signer = SigV4Auth(Credentials(key, secret, token), svc, region)
    # Sign exactly the headers the client signed (botocore would add its own otherwise).
    def headers_to_sign(r):
        hh = HTTPHeaders()
        for h in signed:
            hh[h] = r.headers[h]
        return hh
    signer.headers_to_sign = headers_to_sign
    canonical = signer.canonical_request(req)
    want = signer.signature(signer.string_to_sign(req, canonical), req)
    if want != parts['Signature']:
        VERIFIED['bad'] += 1
        print(f'SIGNATURE MISMATCH {handler.command} {handler.path}\n{canonical}', file=sys.stderr, flush=True)
        return None, {'message': 'The request signature we calculated does not match the signature you provided.'}
    if handler.headers.get('X-Amz-Security-Token') != token:
        return None, {'message': 'The security token included in the request is invalid.'}
    VERIFIED['ok'] += 1
    return key, None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print('proxy:', self.headers.get('Host'), fmt % args, file=sys.stderr, flush=True)

    def reply(self, status, body, ctype='application/json'):
        data = body if isinstance(body, bytes) else (json.dumps(body) if not isinstance(body, str) else body).encode()
        self.send_response(status)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self):
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        host = (self.headers.get('Host') or '').split(':')[0]
        if host == 'creds.preflight.test':
            if self.headers.get('Authorization') != TOKEN:
                return self.reply(400, {'code': 'InvalidToken', 'message': 'Service account token cannot be empty or invalid'})
            key = {'/indexer': 'AKIAPREFLIGHTINDEXER', '/reader': 'AKIAPREFLIGHTREADER0'}.get(self.path)
            if not key:
                return self.reply(400, {'code': 'AccessDeniedException', 'message': 'not authorized to perform sts:TagSession'})
            secret, token, _, _ = KEYS[key]
            return self.reply(200, {'AccessKeyId': key, 'SecretAccessKey': secret, 'Token': token, 'Expiration': '2099-01-01T00:00:00Z'})
        if self.path == '/__stats' and self.server.server_port == 8080:
            return self.reply(200, VERIFIED)
        if host == 'sts.preflight.test':
            key, err = verify(self, body, 'sts')
            if err:
                return self.reply(403, f"<ErrorResponse><Error><Code>SignatureDoesNotMatch</Code><Message>{err['message']}</Message></Error></ErrorResponse>", 'text/xml')
            role = KEYS[key][2]
            return self.reply(200, f'<GetCallerIdentityResponse><GetCallerIdentityResult><Arn>arn:aws:sts::{ACCOUNT}:assumed-role/{role}/eks-proof-pod</Arn>'
                                   f'<UserId>AROA:x</UserId><Account>{ACCOUNT}</Account></GetCallerIdentityResult></GetCallerIdentityResponse>', 'text/xml')
        if host in ('search.preflight.test', 'bad-cert.preflight.test'):
            key, err = verify(self, body, 'es')
            if err:
                return self.reply(403, err)
            user = KEYS[key][3]
            req = urllib.request.Request(OPENSEARCH + self.path, data=body or None, method=self.command)
            req.add_header('Authorization', 'Basic ' + base64.b64encode(f'{user}:{USER_PASSWORD}'.encode()).decode())
            if self.headers.get('Content-Type'):
                req.add_header('Content-Type', self.headers['Content-Type'])
            ctx = ssl.create_default_context()
            ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE  # the demo certificate inside the network
            try:
                with urllib.request.urlopen(req, context=ctx, timeout=20) as r:
                    return self.reply(r.status, r.read())
            except urllib.error.HTTPError as e:
                return self.reply(e.code, e.read())
        return self.reply(404, {'message': 'unknown host ' + host})

    do_GET = do_POST = do_PUT = do_HEAD = do_DELETE = handle_any


if __name__ == '__main__':
    server = ThreadingHTTPServer(('0.0.0.0', 443), Handler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain('/certs/server.crt', '/certs/server.key')
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    plain = ThreadingHTTPServer(('0.0.0.0', 8080), Handler)  # stats only, inside the network
    import threading
    threading.Thread(target=plain.serve_forever, daemon=True).start()
    print('proxy ready', flush=True)
    server.serve_forever()
