#!/usr/bin/env python3
"""Resolve render.yaml envVars into per-service env files, the way Render would.

Used by ci/render-blueprint/smoke.sh so the Docker Compose rehearsal runs each
service with exactly the environment the Blueprint declares:

  value             -> the value
  generateValue     -> base64 of 32 random bytes (Render's 256-bit value)
  sync: false       -> SMOKE_<KEY> from this process's environment
  fromDatabase      -> the compose `db` service (owner password: SMOKE_DB_OWNER_PASSWORD)
  fromService       -> hostport: <compose service>:<its PORT>; slug: <name>-smoke;
                       envVarKey: that service's resolved value
  (web services)    -> RENDER_EXTERNAL_URL=https://<name>-smoke.onrender.com

Usage: blueprint_env.py <render.yaml> <output dir>
Writes <output dir>/<service name>.env (mode 0600). Values are never printed.
"""
import base64
import os
import secrets
import sys
from pathlib import Path

import yaml

# Blueprint service name -> service name in ci/render-blueprint/compose.yaml.
COMPOSE_SERVICE = {
    "agent-relay": "edge",
    "relaycast": "relaycast",
    "relay-control": "control",
    "relay-webapp": "webapp",
}


def fail(message):
    sys.exit(f"blueprint_env: {message}")


def slug(name):
    return f"{name}-smoke"


def main(blueprint_path, out_dir):
    blueprint = yaml.safe_load(Path(blueprint_path).read_text())
    services = {s["name"]: s for s in blueprint["services"]}
    databases = {d["name"]: d for d in blueprint.get("databases", [])}
    unknown = set(services) - set(COMPOSE_SERVICE)
    if unknown:
        fail(f"services without a compose mapping: {sorted(unknown)}")

    def declared_port(name):
        for entry in services[name].get("envVars", []):
            if entry["key"] == "PORT" and "value" in entry:
                return str(entry["value"])
        fail(f"{name} must set PORT explicitly so its hostport is deterministic")

    def database_property(name, prop):
        if name not in databases:
            fail(f"fromDatabase names an undeclared database {name}")
        db = databases[name]
        props = {
            "host": "db",
            "port": "5432",
            "database": db.get("databaseName") or fail(f"{name}: set databaseName"),
            "user": db.get("user") or fail(f"{name}: set user"),
            "password": os.environ.get("SMOKE_DB_OWNER_PASSWORD") or fail("SMOKE_DB_OWNER_PASSWORD is not set"),
        }
        if prop not in props:
            fail(f"unsupported fromDatabase property {prop}")
        return props[prop]

    resolved = {name: {} for name in services}
    # Pass 1: literal, generated and prompted values.
    for name, svc in services.items():
        env = resolved[name]
        if svc["type"] == "web":
            env["RENDER_EXTERNAL_URL"] = f"https://{slug(name)}.onrender.com"
        for entry in svc.get("envVars", []):
            key = entry["key"]
            if key in env:
                fail(f"{name}.{key} is declared twice")
            if "value" in entry:
                env[key] = str(entry["value"])
            elif entry.get("generateValue"):
                env[key] = base64.b64encode(secrets.token_bytes(32)).decode()
            elif entry.get("sync") is False:
                value = os.environ.get(f"SMOKE_{key}")
                if not value:
                    fail(f"{name}.{key} is sync: false; set SMOKE_{key}")
                env[key] = value
    # Pass 2: references, which may point at pass-1 values.
    for name, svc in services.items():
        env = resolved[name]
        for entry in svc.get("envVars", []):
            key = entry["key"]
            if "fromDatabase" in entry:
                ref = entry["fromDatabase"]
                env[key] = database_property(ref["name"], ref["property"])
            elif "fromService" in entry:
                ref = entry["fromService"]
                target = services.get(ref["name"]) or fail(f"{name}.{key} names an undeclared service {ref['name']}")
                if target["type"] != ref["type"]:
                    fail(f"{name}.{key}: {ref['name']} is {target['type']}, not {ref['type']}")
                if "envVarKey" in ref:
                    if ref["envVarKey"] not in resolved[ref["name"]]:
                        fail(f"{name}.{key}: {ref['name']} declares no {ref['envVarKey']}")
                    env[key] = resolved[ref["name"]][ref["envVarKey"]]
                elif ref.get("property") == "hostport":
                    env[key] = f"{COMPOSE_SERVICE[ref['name']]}:{declared_port(ref['name'])}"
                elif ref.get("property") == "slug":
                    if target["type"] != "web":
                        fail(f"{name}.{key}: only web services have an onrender.com slug")
                    env[key] = slug(ref["name"])
                else:
                    fail(f"{name}.{key}: unsupported fromService reference {ref}")

    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    for name, env in resolved.items():
        path = out / f"{name}.env"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as handle:
            for key, value in env.items():
                if "\n" in value:
                    fail(f"{name}.{key} contains a newline")
                handle.write(f"{key}={value}\n")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        fail("usage: blueprint_env.py <render.yaml> <output dir>")
    main(sys.argv[1], sys.argv[2])
