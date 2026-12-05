"""Render a public plan failure summary from private Terraform diagnostics."""

import json
from pathlib import Path
import re
import sys


AUTH = re.compile(
    r"access\s*denied|unauthorized|not authorized|permission denied|invalidclienttokenid|"
    r"expiredtoken|no valid credential|status\s*code:\s*(401|403)",
    re.IGNORECASE,
)
AUTH_CONTEXTS = (
    ("backend lock auth", r"error (?:acquiring|releasing) (?:the )?state lock\b|error unlocking state\b"),
    ("backend state auth", r"error (?:loading|refreshing) state\b|(?:failed|unable) to load state\b"),
    ("provider auth", r"(?:error )?configuring terraform aws provider\b"),
)
CATEGORIES = (
    ("state lock", r"state lock|lock info|conditionalcheckfailedexception"),
    ("import", r"\bimport(?:s|ed|ing)?\b"),
    ("drift", r"resource_drift|changed outside|\bdrift\b"),
    ("provider", r"\bprovider\b|\bplugin\b|operation error"),
)
INSTANCE = re.compile(r'\[(?:[0-9]+|"(?:[^"\\]|\\.)*")\]')
LABEL = r"[A-Za-z_][A-Za-z0-9_-]*"
ADDRESS = re.compile(rf"(?:module\.{LABEL}\.)*(?:data\.)?{LABEL}\.{LABEL}")
BLOCK = re.compile(rf'(resource|data) "({LABEL})" "({LABEL})"')
AWS_RESOURCE = re.compile(rf"(?:module\.{LABEL}\.)*(?:data\.)?aws_{LABEL}\.")
STDERR_HEADING = re.compile(r"^[ \t]*(?:│[ \t]*)?(Error|Warning):[ \t]*([^\r\n]*)", re.MULTILINE)


def category(summary, detail="", address="unavailable"):
    heading = summary.strip() if isinstance(summary, str) else ""
    message = f"{heading}\n{detail}"
    if AUTH.search(message):
        # A Terraform error heading or a verified AWS resource address identifies
        # the layer. SDK service names alone do not distinguish backend from provider.
        for name, pattern in AUTH_CONTEXTS:
            if re.match(pattern, heading, re.IGNORECASE):
                return name
        return "provider auth" if AWS_RESOURCE.match(address) else "auth"
    return next((name for name, pattern in CATEGORIES if re.search(pattern, message, re.IGNORECASE)), "other")


def stderr_categories(stderr):
    headings = list(STDERR_HEADING.finditer(stderr))
    if not headings:
        return {category(stderr)}

    # Keep each authorization error with its own heading. A warning or an
    # unrelated diagnostic cannot lend its layer to another error.
    ends = [heading.start() for heading in headings[1:]] + [len(stderr)]
    return {
        category(heading[2], stderr[heading.end():end])
        for heading, end in zip(headings, ends)
        if heading[1] == "Error"
    } or {"other"}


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
        rows = set()
        for diagnostic in errors(stream):
            address = resource(diagnostic)
            rows.add((category(diagnostic.get("summary", ""), diagnostic.get("detail", ""), address), address))
    if not rows:
        stderr = Path(sys.argv[2]).read_text(encoding="utf-8", errors="replace")
        rows = {(name, "unavailable") for name in stderr_categories(stderr)}

    print("## Hosted session-pipeline plan failed\n")
    print("| Category | Resource address or block |")
    print("| --- | --- |")
    for name, address in sorted(rows):
        print(f"| {name} | `{address}` |")


if __name__ == "__main__":
    main()
