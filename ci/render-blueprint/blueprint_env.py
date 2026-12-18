#!/usr/bin/env python3
"""Resolve render.yaml envVars into per-service env files, the way Render would.

Used by ci/render-blueprint/smoke.sh so the Docker Compose rehearsal runs each
service with exactly the environment the Blueprint declares:

  value             -> the value
  generateValue     -> base64 of 32 random bytes (Render's 256-bit value)
  sync: false       -> SMOKE_<KEY> from this process's environment
  fromDatabase      -> the compose `db` service (owner password: SMOKE_DB_OWNER_PASSWORD)
  fromService       -> hostport: <compose service>:<its PORT>; envVarKey: that
                       service's resolved value, including Render's defaults and
                       self-references; `slug` is refused (workflow services only)
  (web services)    -> Render's defaults RENDER_EXTERNAL_HOSTNAME=<name>-smoke.onrender.com
                       and RENDER_EXTERNAL_URL=https://<that hostname>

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


def external_hostname(name):
    return f"{name}-smoke.onrender.com"


# Render-provided variables a Blueprint can reference with envVarKey.
def render_defaults(service):
    if service["type"] != "web":
        return {}
    host = external_hostname(service["name"])
    return {"RENDER_EXTERNAL_HOSTNAME": host, "RENDER_EXTERNAL_URL": f"https://{host}"}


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
        env.update(render_defaults(svc))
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
    # Pass 2: references, repeated so a reference may point at another one
    # (a self-reference to a Render default, read by a second service).
    pending = [
        (name, entry)
        for name, svc in services.items()
        for entry in svc.get("envVars", [])
        if "fromDatabase" in entry or "fromService" in entry
    ]
    while pending:
        unresolved = []
        for name, entry in pending:
            key, env = entry["key"], resolved[name]
            if "fromDatabase" in entry:
                ref = entry["fromDatabase"]
                env[key] = database_property(ref["name"], ref["property"])
                continue
            ref = entry["fromService"]
            target = services.get(ref["name"]) or fail(f"{name}.{key} names an undeclared service {ref['name']}")
            if target["type"] != ref["type"]:
                fail(f"{name}.{key}: {ref['name']} is {target['type']}, not {ref['type']}")
            if "envVarKey" in ref:
                source = resolved[ref["name"]]
                if ref["envVarKey"] in source:
                    env[key] = source[ref["envVarKey"]]
                elif any(e["key"] == ref["envVarKey"] for e in target.get("envVars", [])):
                    unresolved.append((name, entry))
                else:
                    fail(f"{name}.{key}: {ref['name']} declares no {ref['envVarKey']}")
            elif ref.get("property") == "hostport":
                env[key] = f"{COMPOSE_SERVICE[ref['name']]}:{declared_port(ref['name'])}"
            elif ref.get("property") == "slug":
                fail(f"{name}.{key}: Render resolves `slug` for workflow services only")
            else:
                fail(f"{name}.{key}: unsupported fromService reference {ref}")
        if len(unresolved) == len(pending):
            fail(f"circular references: {[f'{n}.{e['key']}' for n, e in unresolved]}")
        pending = unresolved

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
