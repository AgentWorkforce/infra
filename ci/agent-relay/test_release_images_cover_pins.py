#!/usr/bin/env python3
"""A first-party image pinned by digest in a chart must reach the release
manifest and the customer mirror list once approved, even when the profile
leaves its component off. An unapproved disabled optional gate is omitted;
explicitly enabling one must still fail closed in the manifest builder."""

import argparse
import importlib.util
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/release-agent-relay.yml"
INVENTORY = ROOT / "self-hosted/customer-images.yaml"
MIRROR_DOC = ROOT / "docs/gcp-install/images.md"

sys.dont_write_bytecode = True
_SPEC = importlib.util.spec_from_file_location(
    "release_manifest",
    ROOT / "scripts/release/build-agent-relay-release-manifest.py",
)
assert _SPEC and _SPEC.loader
_BUILDER = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_BUILDER)
APPROVED_IMAGE_STATUSES = _BUILDER.APPROVED_IMAGE_STATUSES

# image id -> chart values file whose image.repository/digest is the pin
OPTIONAL_PINNED = {"relaygate": ROOT / "charts/relaygate/values.yaml"}


def explicit_selector() -> str:
    text = WORKFLOW.read_text(encoding="utf-8")
    match = re.search(
        r"'(\.images\[\] \| select\(\.id == \"relaycast-eks-collector\"[^']*)'", text
    )
    if not match:
        raise AssertionError("explicit image selector not found in release workflow")
    return match.group(1)


def explicit_release_refs(images) -> set[str]:
    # Execute the actual workflow selector, including optional approval guards.
    result = subprocess.run(["yq", "-N", "-r", explicit_selector(), "-"],
                            input=yaml.safe_dump({"images": images}), text=True,
                            capture_output=True, check=True)
    return set(result.stdout.splitlines())


def inventory():
    return {image["id"]: image for image in yaml.safe_load(INVENTORY.read_text())["images"]}


def fixture():
    return [{"id": name, "active": name != "relaygate",
             "current": {"repository": "ghcr.io/test/" + name, "digest": "sha256:" + str(i) * 64},
             "approval": {"status": "approved", "blockingReasons": []}}
            for i, name in enumerate(("relaycast-eks-collector", "relaycast-postgres", "relayauth", "relaygate"), 1)]


def build_manifest(refs, images):
    with tempfile.TemporaryDirectory() as directory:
        root = pathlib.Path(directory)
        image_file = root / "images.txt"
        inventory_file = root / "inventory.tsv"
        image_file.write_text("\n".join(sorted(refs)))
        inventory_file.write_text("\n".join("\t".join((row["id"], row["current"]["repository"],
            row["current"]["digest"], row["approval"]["status"])) for row in images))
        return _BUILDER.build(argparse.Namespace(version="2026.12.0", infra_commit="a" * 40,
            chart_path="charts/agent-relay", chart_version="0.7.140", values_overlay_profile="eks",
            images=image_file, inventory=inventory_file, candidate_pins=None))


class ReleaseImagesCoverPins(unittest.TestCase):
    def test_optional_pinned_images_are_in_manifest_and_mirror_list(self):
        records = inventory()
        ids = set(re.findall(r'\.id == "([a-z0-9-]+)"', explicit_selector()))
        doc = MIRROR_DOC.read_text(encoding="utf-8")
        for name, values_file in OPTIONAL_PINNED.items():
            pin = yaml.safe_load(values_file.read_text(encoding="utf-8"))["image"]
            ref = f"{pin['repository']}@{pin['digest']}"
            with self.subTest(image=name):
                self.assertIn(name, ids, f"{name} is pinned in the chart but the release manifest never lists it")
                current = records[name]["current"]
                self.assertEqual(
                    f"{current['repository']}@{current['digest']}",
                    ref,
                    "self-hosted/customer-images.yaml differs from the chart pin",
                )
                self.assertIn(ref, doc, f"{name} pin missing from docs/gcp-install/images.md")

    def test_every_selected_image_is_approved(self):
        records = inventory()
        refs = explicit_release_refs(list(records.values()))
        for image in records.values():
            ref = "{repository}@{digest}".format(**image["current"])
            if ref in refs:
                self.assertIn(image["approval"]["status"], APPROVED_IMAGE_STATUSES, image["id"])
                self.assertEqual(image["approval"].get("blockingReasons"), [], image["id"])

    def test_unapproved_disabled_gate_does_not_block_default_release(self):
        for status in ("provenance-review-required", "blocked"):
            images = fixture()
            images[-1]["approval"]["status"] = status
            images[-1]["approval"]["blockingReasons"] = ["distribution-approval"]
            refs = explicit_release_refs(images)
            manifest = build_manifest(refs, images)
            self.assertEqual({row["name"] for row in manifest["images"]},
                             {"relaycast-eks-collector", "relaycast-postgres", "relayauth"})

    def test_approved_optional_gate_is_included_when_disabled(self):
        for status in ("approved", "customer-ready"):
            images = fixture()
            images[-1]["approval"]["status"] = status
            manifest = build_manifest(explicit_release_refs(images), images)
            self.assertIn("relaygate", {row["name"] for row in manifest["images"]})

    def test_gate_with_blocking_reasons_or_missing_approval_is_not_added(self):
        for approval in ({"status": "approved", "blockingReasons": ["pending"]},
                         {"status": "approved", "blockingReasons": ""},
                         {"status": "approved"}, {}):
            images = fixture()
            images[-1]["approval"] = approval
            refs = explicit_release_refs(images)
            self.assertFalse(any("/relaygate@" in ref for ref in refs))

    def test_unapproved_required_image_is_not_silently_omitted(self):
        images = fixture()
        images[0]["approval"]["status"] = "blocked"
        with self.assertRaisesRegex(ValueError, "not release-approved"):
            build_manifest(explicit_release_refs(images), images)

    def test_enabling_unapproved_gate_still_refuses_manifest(self):
        images = fixture()
        images[-1]["active"] = True
        images[-1]["approval"]["status"] = "provenance-review-required"
        images[-1]["approval"]["blockingReasons"] = ["distribution-approval"]
        refs = explicit_release_refs(images)
        # An enabled profile contributes this image through the Helm render.
        refs.add("{repository}@{digest}".format(**images[-1]["current"]))
        with self.assertRaisesRegex(ValueError, "not release-approved"):
            build_manifest(refs, images)


if __name__ == "__main__":
    unittest.main()
