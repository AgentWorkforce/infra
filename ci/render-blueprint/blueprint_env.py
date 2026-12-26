#!/usr/bin/env python3
"""Resolve render.yaml envVars into per-service env files, the way Render would.

Used by ci/render-blueprint/smoke.sh so the Docker Compose rehearsal runs each
service with exactly the environment the Blueprint declares:

  value             -> the value
  generateValue     -> base64 of 32 random bytes (Render's 256-bit value)
  sync: false       -> SMOKE_<KEY> from this process's environment
  fromDatabase      -> the compose `db` service (owner password: SMOKE_DB_OWNER_PASSWORD)
  fromService       -> hostport: <compose service>:<its PORT>; envVarKey: that
                       service's value or one of Render's defaults; a reference
                       to another reference variable is refused (Render's
                       validator refuses it too), and so is `slug` (workflows only)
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
    # Pass 2: references. Like Render, an envVarKey may name a literal,
    # generated or prompted variable, or a Render default, but not another
    # reference variable ("cannot refer to reference env vars").
    for name, svc in services.items():
        env = resolved[name]
        for entry in svc.get("envVars", []):
            key = entry["key"]
            if "fromDatabase" in entry:
                ref = entry["fromDatabase"]
                env[key] = database_property(ref["name"], ref["property"])
                continue
            if "fromService" not in entry:
                continue
            ref = entry["fromService"]
            target = services.get(ref["name"]) or fail(f"{name}.{key} names an undeclared service {ref['name']}")
            if target["type"] != ref["type"]:
                fail(f"{name}.{key}: {ref['name']} is {target['type']}, not {ref['type']}")
            if "envVarKey" in ref:
                declared = {e["key"]: e for e in target.get("envVars", [])}
                target_entry = declared.get(ref["envVarKey"], {})
                if "fromService" in target_entry or "fromDatabase" in target_entry:
                    fail(f"{name}.{key}: Render cannot refer to reference env var {ref['name']}.{ref['envVarKey']}")
                source = {**render_defaults(target), **{k: v for k, v in resolved[ref["name"]].items() if k in declared}}
                if ref["envVarKey"] not in source:
                    fail(f"{name}.{key}: {ref['name']} declares no {ref['envVarKey']}")
                env[key] = source[ref["envVarKey"]]
            elif ref.get("property") == "hostport":
                env[key] = f"{COMPOSE_SERVICE[ref['name']]}:{declared_port(ref['name'])}"
            elif ref.get("property") == "slug":
                fail(f"{name}.{key}: Render resolves `slug` for workflow services only")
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
