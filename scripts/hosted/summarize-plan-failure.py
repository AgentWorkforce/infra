"""Render a public plan failure summary from private Terraform diagnostics."""

import json
from pathlib import Path
import re
import sys


CATEGORIES = (
    ("state lock", r"state lock|lock info|conditionalcheckfailedexception"),
    ("auth", r"access\s*denied|unauthorized|not authorized|permission denied|invalidclienttokenid|expiredtoken|no valid credential|status\s*code:\s*(401|403)"),
    ("import", r"\bimport(?:s|ed|ing)?\b"),
    ("drift", r"resource_drift|changed outside|\bdrift\b"),
    ("provider", r"\bprovider\b|\bplugin\b|operation error"),
)
INSTANCE = re.compile(r'\[(?:[0-9]+|"(?:[^"\\]|\\.)*")\]')
LABEL = r"[A-Za-z_][A-Za-z0-9_-]*"
ADDRESS = re.compile(rf"(?:module\.{LABEL}\.)*(?:data\.)?{LABEL}\.{LABEL}")
BLOCK = re.compile(rf'(resource|data) "({LABEL})" "({LABEL})"')


def category(message):
    return next((name for name, pattern in CATEGORIES if re.search(pattern, message, re.IGNORECASE)), "other")


def resource(diagnostic):
    address = diagnostic.get("address")
    if isinstance(address, str):
        static_address = INSTANCE.sub("", address)
        if ADDRESS.fullmatch(static_address):
            return static_address
        return "unavailable"

    snippet = diagnostic.get("snippet")
    context = snippet.get("context") if isinstance(snippet, dict) else None
    block = BLOCK.fullmatch(context) if isinstance(context, str) else None
    if block:
        kind, resource_type, name = block.groups()
        return ("data." if kind == "data" else "") + f"{resource_type}.{name}"
    return "unavailable"


def errors(lines):
    for line in lines:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict) or event.get("type") != "diagnostic":
            continue
        diagnostic = event.get("diagnostic")
        if isinstance(diagnostic, dict) and diagnostic.get("severity") == "error":
            yield diagnostic


def main():
    with Path(sys.argv[1]).open(encoding="utf-8", errors="replace") as stream:
        rows = {
            (category(f"{diagnostic.get('summary', '')} {diagnostic.get('detail', '')}"), resource(diagnostic))
            for diagnostic in errors(stream)
        }
    if not rows:
        stderr = Path(sys.argv[2]).read_text(encoding="utf-8", errors="replace")
        rows = {(category(stderr), "unavailable")}

    print("## Hosted session-pipeline plan failed\n")
    print("| Category | Resource address or block |")
    print("| --- | --- |")
    for name, address in sorted(rows):
        print(f"| {name} | `{address}` |")


if __name__ == "__main__":
    main()
