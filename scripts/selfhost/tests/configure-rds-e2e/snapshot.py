#!/usr/bin/env python3
"""One Secret (kubectl get secret -o json on stdin) as lines that hold no value:
every key name; for each database-URL key the login it uses and its shape;
for every other key a sha256; and one sha256 over every value (equal only if
nothing changed, database URLs and their passwords included)."""
import base64
import hashlib
import json
import os
import re
import sys

data = json.load(sys.stdin).get("data", {}) or {}
db_keys = set(os.environ.get("DB_KEYS", "").split())
for key in sorted(data):
    raw = base64.b64decode(data[key])
    value = raw.decode("utf-8", errors="replace")
    if key in db_keys or key.startswith("hoopdb-login-url-"):
        m = re.search(r"postgres(?:ql)?://([^:@/]+)", value)
        shape = "json" if value.strip().startswith("{") else "url"
        print(f"{key} db-url login={m.group(1) if m else None} shape={shape}")
    elif key == "db-repair-plan":
        print(f"{key} plan")
    else:
        print(f"{key} sha256={hashlib.sha256(raw).hexdigest()}")
print("ALL-VALUES sha256=" + hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest())
