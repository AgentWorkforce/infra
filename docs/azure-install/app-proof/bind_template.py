"""Render the privately bound ARM template to stdout for Root."""
import hashlib
import json
import os
from pathlib import Path

from uuid import UUID
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from app_cleanup import BINDING, protected


def publisher_digest():
    path = BINDING.with_name("publisher-sha256")
    protected(path.parent, True)
    protected(path)
    return path.read_text().strip()


def bind(value):
    if str(UUID(value)) != value or hashlib.sha256(value.encode("ascii")).hexdigest() != publisher_digest():
        raise ValueError("unexpected publisher/operator object ID")
    template = json.loads(Path(__file__).with_name("cluster.json").read_text())
    template["parameters"]["publisherObjectId"]["allowedValues"] = [value]
    return template

if __name__ == "__main__":
    print(json.dumps(bind(os.environ["PUBLISHER_OBJECT_ID"]), indent=2))
