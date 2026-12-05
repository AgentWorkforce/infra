#!/usr/bin/env python3
"""Stream redactor for this recipe: stdin -> stdout, line by line.

Best effort, not a guarantee: evidence still holds hostnames and must stay
with us. Removes:
  - userinfo in URLs (postgres://user:pw@, https://user:pw@)
  - the value of any key that names a credential (password, secret, token,
    api key, master key(s), encryption key, private key, credential,
    authorization, cookie, setup key, client secret, SUMMARY_MASTER_KEYS,
    AWS_SECRET_ACCESS_KEY, ...), in key: value, key=value, "key": "value"
  - Authorization schemes: Bearer / SSWS / Basic <value>
  - AWS access key ids, PEM private key blocks
  - the line after a "Setup key (single use ...)" label (configure-rds.sh
    prints the minted key on its own line)
  - long opaque strings (32+ hex/base64url chars) unless they are a sha256:
    digest or a 40-char git commit
"""
import os
import re
import sys

CRED = (r"(?:[A-Za-z0-9_.-]*?(?:pass(?:word|wd)?|secret|token|api[_-]?key|access[_-]?key|"
        r"master[_-]?keys?|encryption[_-]?key|private[_-]?key|credential|authorization|cookie|"
        r"setup[_-]?key|client[_-]?secret|session[_-]?key)[A-Za-z0-9_.-]*)")
KEY = r'(?i)(["\']?' + CRED + r'["\']?\s*'
# key: "a b c" / key='...' : the whole quoted value, spaces included
KV_QUOTED = re.compile(KEY + r'[:=]\s*)("(?:[^"\\]|\\.)*"|\'(?:[^\']|\'\')*\'(?!\'))')
# key: value (YAML/JSON-ish): the rest of the value, spaces included, up to , } ] or end
KV_COLON = re.compile(KEY + r':[ \t]*)(?![|>]\s*$)([^\s"\'#,}\]][^,}\]]*)')
# key=value (env/shell/CLI): up to whitespace
KV_EQ = re.compile(KEY + r'=\s*)([^\s"\'][^\s,}]*)')
# key: |  or key: >-   (YAML block scalar: the indented lines below are the value)
KV_BLOCK = re.compile(KEY + r':[ \t]*)[|>][-+0-9]*[ \t]*(#.*)?$')
# key: "first line ...   (a quoted value that continues on the next lines)
KV_OPEN_QUOTE = re.compile(KEY + r'[:=]\s*)(?:(")(?:[^"\\]|\\.)*|(\')(?:[^\']|\'\')*)$')
URL_USERINFO = re.compile(r'(?i)\b([a-z][a-z0-9+.-]*://[^:/@\s]+):[^@\s]+@')
SCHEME = re.compile(r'(?i)\b(Bearer|SSWS|Basic)\s+[A-Za-z0-9._~+/=-]{8,}')
AWSKEY = re.compile(r'\b(AKIA|ASIA)[A-Z0-9]{16}\b')
OPAQUE = re.compile(r'(?<![A-Za-z0-9_:/.-])([A-Za-z0-9_+/=-]{32,})(?![A-Za-z0-9_])')
SETUP_LABEL = re.compile(r'(?i)setup key \(single use')


def keep_opaque(tok, line, start):
    if re.fullmatch(r'[0-9a-f]{40}', tok):          # git commit
        return True
    before = line[max(0, start - 8):start].lower()
    if 'sha256:' in before.replace(' ', '') or before.rstrip().endswith('sha256'):
        return True
    if re.fullmatch(r'[0-9a-f]{64}', tok) and re.search(r'(?i)sha256', line):
        return True
    if '/' in tok and not re.search(r'[0-9]', tok):  # plain paths
        return True
    if re.fullmatch(r'[A-Za-z-]+', tok):            # long words
        return True
    if re.fullmatch(r'[a-z0-9]+(?:[-._][a-z0-9]+){2,}', tok):   # Kubernetes/DNS names (job-abc-123)
        return True
    return False


def closing_quote(line, q):
    # index of the closing quote (escaped quotes and '' in single quotes skipped), or -1
    i = 0
    while i < len(line):
        c = line[i]
        if q == '"' and c == '\\':
            i += 2; continue
        if c == q:
            if q == "'" and i + 1 < len(line) and line[i + 1] == "'":
                i += 2; continue
            return i
        i += 1
    return -1


def redact_line(line):
    line = URL_USERINFO.sub(r'\1:REDACTED@', line)
    line = SCHEME.sub(lambda m: m.group(1) + ' REDACTED', line)
    line = AWSKEY.sub('AWSKEY-REDACTED', line)
    line = KV_QUOTED.sub(lambda m: m.group(1) + m.group(2)[0] + 'REDACTED' + m.group(2)[0], line)
    line = KV_COLON.sub(lambda m: m.group(1) + 'REDACTED', line)
    line = KV_EQ.sub(lambda m: m.group(1) + 'REDACTED', line)
    out, pos = [], 0
    for m in OPAQUE.finditer(line):
        if keep_opaque(m.group(1), line, m.start(1)):
            continue
        out.append(line[pos:m.start(1)]); out.append('REDACTED'); pos = m.end(1)
    out.append(line[pos:])
    return ''.join(out)


def main():
    in_pem = False
    redact_next = False
    block_indent = None     # inside a credential's YAML block scalar
    quote_char = None       # inside a credential's multi-line quoted value
    for raw in sys.stdin:
        nl = '\n' if raw.endswith('\n') else ''
        line = raw[:-1] if nl else raw
        if block_indent is not None:
            ind = len(line) - len(line.lstrip())
            if not line.strip() or ind > block_indent:
                sys.stdout.write((line[:ind] + 'REDACTED' if line.strip() else line) + nl)
                continue
            block_indent = None
        if quote_char is not None:
            end = closing_quote(line, quote_char)
            if end < 0:
                sys.stdout.write('REDACTED' + nl)
                continue
            line = 'REDACTED' + line[end:]
            quote_char = None
            sys.stdout.write(redact_line(line) + nl)
            continue
        m = KV_OPEN_QUOTE.search(line)
        if m:
            g = 2 if m.group(2) else 3
            quote_char = m.group(g)
            sys.stdout.write(redact_line(line[:m.start(g)]) + quote_char + 'REDACTED' + nl)
            continue
        if KV_BLOCK.search(line):
            block_indent = len(line) - len(line.lstrip())
            sys.stdout.write(line + nl)
            continue
        if in_pem:
            if re.search(r'-----END [A-Z ]*PRIVATE KEY-----', line):
                in_pem = False
                sys.stdout.write('REDACTED-PEM-END' + nl)
            continue
        if re.search(r'-----BEGIN [A-Z ]*PRIVATE KEY-----', line):
            in_pem = True
            sys.stdout.write('REDACTED-PEM-BEGIN' + nl)
            continue
        if redact_next and line.strip():
            indent = line[:len(line) - len(line.lstrip())]
            sys.stdout.write(indent + 'REDACTED (setup key: read it from the terminal, never from evidence)' + nl)
            redact_next = False
            continue
        if SETUP_LABEL.search(line):
            redact_next = True
        sys.stdout.write(redact_line(line) + nl)
        sys.stdout.flush()


def run(drain_on_write_error):
    # Default: a failed write is an error (nonzero exit), so synchronous
    # callers (06's upgrade evidence, 07's helm-test transcript) still see it.
    #
    # --drain-on-write-error is for 03-install's tee branch only: there, if the
    # redactor dies, tee gets SIGPIPE and the installer it is logging dies with
    # it. A failed write (a synced or scanned folder timing out, a full disk)
    # must cost only the log, so stop writing and keep draining stdin until the
    # installer finishes. Nothing reads that log to make a decision.
    if not drain_on_write_error:
        main()
        return
    try:
        main()
    except OSError as e:
        try:
            sys.stderr.write(f'redact.py: evidence log write failed ({e}); the install continues, the log is incomplete\n')
            sys.stderr.flush()
        except OSError:
            pass
        try:
            for _ in sys.stdin.buffer:
                pass
        except OSError:
            pass
        # stdout still holds the unwritten buffer: interpreter shutdown would
        # retry the flush, fail again and exit 120. Leave without flushing.
        os._exit(0)


if __name__ == '__main__':
    run('--drain-on-write-error' in sys.argv[1:])
