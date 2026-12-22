import base64
import hashlib
import importlib.util
import json
import pathlib
import sys
import tempfile
import unittest
from unittest import mock


ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location(
    "release_candidate", ROOT / "scripts/release/update-release-candidate.py"
)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

VERIFY_SPEC = importlib.util.spec_from_file_location(
    "sessions_sigstore",
    ROOT / "scripts/release/verify-sessions-pipeline-sigstore.py",
)
assert VERIFY_SPEC and VERIFY_SPEC.loader
VERIFY = importlib.util.module_from_spec(VERIFY_SPEC)
VERIFY_SPEC.loader.exec_module(VERIFY)
MANIFEST_SPEC = importlib.util.spec_from_file_location(
    "build_agent_relay_release_manifest_rc", ROOT / "scripts/release/build-agent-relay-release-manifest.py"
)
MANIFEST = importlib.util.module_from_spec(MANIFEST_SPEC)
MANIFEST_SPEC.loader.exec_module(MANIFEST)


DIGEST_A = "sha256:" + "1" * 64
DIGEST_B = "sha256:" + "2" * 64
SHA_A = "a" * 40
SHA_B = "b" * 40
RUN_ID = 11111111111
BLOCKED = ROOT / "scripts/release/blocked-image-digests.json"


class ReleaseCandidateTest(unittest.TestCase):
    def test_update_creates_provenance_ledger_and_every_sessions_surface(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            output = MODULE.update(
                root, "2026.11.1", "sessions-pipeline", DIGEST_A, SHA_A, RUN_ID
            )
            data = json.loads((output / "pins.json").read_text())
            self.assertEqual(data["version"], "2026.11.1")
            self.assertEqual(
                data["pins"]["sessions-pipeline"]["sourceRepository"],
                "AgentWorkforce/relayhistory-pipeline",
            )
            self.assertEqual(
                data["pins"]["sessions-pipeline"]["publishRunId"], RUN_ID
            )
            values = (output / "values.yaml").read_text()
            self.assertEqual(values.count("ghcr.io/agentworkforce/sessions-pipeline"), 10)
            self.assertEqual(values.count(DIGEST_A), 10)
            for key in (
                "worker:",
                "alleyoop:",
                "sessionReadApi:",
                "searchIndexer:",
                "ingestEdge:",
                "nativeConsumer:",
            ):
                self.assertIn(key, values)

    def test_second_component_is_preserved_and_output_is_idempotent(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            MODULE.update(root, "2026.11.1", "relay-control", DIGEST_A, SHA_A)
            output = MODULE.update(
                root, "2026.11.1", "relay-webapp", DIGEST_B, SHA_B
            )
            before = (output / "values.yaml").read_bytes()
            MODULE.update(root, "2026.11.1", "relay-webapp", DIGEST_B, SHA_B)
            self.assertEqual((output / "values.yaml").read_bytes(), before)
            data = json.loads((output / "pins.json").read_text())
            self.assertEqual(list(data["pins"]), ["relay-control", "relay-webapp"])

    def test_dispatch_fields_fail_closed(self):
        cases = (
            ("unknown", DIGEST_A, SHA_A, "unsupported component"),
            ("relay-control", "sha256:bad", SHA_A, "digest"),
            ("relay-control", DIGEST_A, "A" * 40, "source_sha"),
        )
        for component, digest, source, message in cases:
            with self.subTest(component=component, digest=digest, source=source):
                with self.assertRaisesRegex(ValueError, message):
                    MODULE.validate_pin(component, digest, source)
        for version in ("v1.2.3", "01.2.3", "1.2.3-rc.1", "2026.11"):
            with self.subTest(version=version):
                with self.assertRaisesRegex(ValueError, "stable SemVer"):
                    MODULE.validate_version(version)

    def test_sessions_publish_run_id_is_required_and_component_scoped(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for run_id in (None, 0, -1, True):
                with self.subTest(run_id=run_id):
                    with self.assertRaisesRegex(ValueError, "positive publish_run_id"):
                        MODULE.update(
                            root,
                            "2026.11.1",
                            "sessions-pipeline",
                            DIGEST_A,
                            SHA_A,
                            run_id,
                        )
            with self.assertRaisesRegex(ValueError, "only to sessions-pipeline"):
                MODULE.update(
                    root,
                    "2026.11.1",
                    "relay-control",
                    DIGEST_A,
                    SHA_A,
                    RUN_ID,
                )

    def test_sessions_update_migrates_an_open_legacy_candidate_but_validation_rejects_it(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            candidate = root / "releases/agent-relay-2026.11.1"
            candidate.mkdir(parents=True)
            legacy = {
                "schema": 1,
                "version": "2026.11.1",
                "pins": {
                    "sessions-pipeline": {
                        "repository": "ghcr.io/agentworkforce/sessions-pipeline",
                        "digest": DIGEST_A,
                        "sourceRepository": "AgentWorkforce/relayhistory-pipeline",
                        "sourceRevision": SHA_A,
                    }
                },
            }
            path = candidate / "pins.json"
            path.write_text(json.dumps(legacy))
            with self.assertRaisesRegex(ValueError, "malformed pin"):
                MODULE.load_pins(path, "2026.11.1")
            output = MODULE.update(
                root,
                "2026.11.1",
                "sessions-pipeline",
                DIGEST_A,
                SHA_A,
                RUN_ID,
            )
            data = MODULE.load_pins(output / "pins.json", "2026.11.1")
            self.assertEqual(
                data["pins"]["sessions-pipeline"]["publishRunId"], RUN_ID
            )

    def test_frozen_candidate_requires_explicit_allow_and_preserves_marker(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            output = MODULE.update(
                root, "2026.11.1", "relay-control", DIGEST_A, SHA_A
            )
            marker = output / "FROZEN"
            marker.write_text(MODULE.FROZEN_MARKER)
            with self.assertRaisesRegex(ValueError, "FROZEN as a qualified candidate"):
                MODULE.update(
                    root, "2026.11.1", "relay-control", DIGEST_B, SHA_B
                )
            MODULE.update(
                root,
                "2026.11.1",
                "relay-control",
                DIGEST_B,
                SHA_B,
                allow_frozen=True,
            )
            self.assertEqual(marker.read_text(), MODULE.FROZEN_MARKER)

    def test_frozen_override_and_marker_shape_fail_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            with self.assertRaisesRegex(ValueError, "requires an existing"):
                MODULE.update(
                    root,
                    "2026.11.1",
                    "relay-control",
                    DIGEST_A,
                    SHA_A,
                    allow_frozen=True,
                )
            output = MODULE.update(
                root, "2026.11.1", "relay-control", DIGEST_A, SHA_A
            )
            marker = output / "FROZEN"
            marker.write_text("qualified-candidate/v2\n")
            with self.assertRaisesRegex(ValueError, "malformed FROZEN"):
                MODULE.update(
                    root, "2026.11.1", "relay-control", DIGEST_B, SHA_B
                )
            for line_ending in (
                b"qualified-candidate/v1\r\n",
                b"qualified-candidate/v1\r",
            ):
                marker.write_bytes(line_ending)
                with self.assertRaisesRegex(ValueError, "malformed FROZEN"):
                    MODULE.update(
                        root, "2026.11.1", "relay-control", DIGEST_B, SHA_B
                    )
            marker.unlink()
            marker.symlink_to(output / "pins.json")
            with self.assertRaisesRegex(ValueError, "regular file"):
                MODULE.update(
                    root, "2026.11.1", "relay-control", DIGEST_B, SHA_B
                )

    def test_existing_ledger_cannot_redirect_repository(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            output = MODULE.update(
                root, "2026.11.1", "relay-control", DIGEST_A, SHA_A
            )
            path = output / "pins.json"
            data = json.loads(path.read_text())
            data["pins"]["relay-control"]["repository"] = "evil.example/image"
            path.write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, "repository drift"):
                MODULE.update(
                    root, "2026.11.1", "relay-control", DIGEST_B, SHA_B
                )

    def test_values_overlay_must_be_the_exact_ledger_render(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            output = MODULE.update(
                root, "2026.11.1", "relay-control", DIGEST_A, SHA_A
            )
            MODULE.validate_candidate(
                output / "pins.json", output / "values.yaml", "2026.11.1"
            )
            (output / "values.yaml").write_text(
                (output / "values.yaml").read_text() + "relay-control: {}\n"
            )
            with self.assertRaisesRegex(ValueError, "does not match"):
                MODULE.validate_candidate(
                    output / "pins.json", output / "values.yaml", "2026.11.1"
                )
            (output / "values.yaml").write_bytes(
                MODULE.render_values(
                    MODULE.load_pins(output / "pins.json", "2026.11.1")
                ).replace("\n", "\r\n").encode("utf-8")
            )
            with self.assertRaisesRegex(ValueError, "does not match"):
                MODULE.validate_candidate(
                    output / "pins.json", output / "values.yaml", "2026.11.1"
                )

    def write_scrub_pin(self, root, version, crate_version=None):
        path = root / "scrub-bindgen-pin.json"
        path.write_text(
            json.dumps(
                {
                    "package_version": version,
                    "manifest": {"crateVersion": crate_version or version},
                }
            )
        )
        return path

    def test_withdrawn_sessions_digests_are_blocked(self):
        policy = json.loads(BLOCKED.read_text())
        self.assertEqual(len(policy["blocked"]["sessions-pipeline"]), 2)
        with tempfile.TemporaryDirectory() as directory:
            scrub_pin = self.write_scrub_pin(
                pathlib.Path(directory), "0.5.0-alpha.8"
            )
            for digest in policy["blocked"]["sessions-pipeline"]:
                with self.subTest(digest=digest):
                    with self.assertRaisesRegex(ValueError, "blocked image digest"):
                        MODULE.check_policy(
                            BLOCKED,
                            "sessions-pipeline",
                            digest,
                            SHA_A,
                            scrub_pin,
                        )

    def test_sessions_scrubber_allows_alpha5_and_alpha8_plus_only(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for version in ("0.5.0-alpha.5", "0.5.0-alpha.8", "0.5.0-alpha.19"):
                with self.subTest(version=version):
                    MODULE.check_policy(
                        BLOCKED,
                        "sessions-pipeline",
                        DIGEST_A,
                        SHA_A,
                        self.write_scrub_pin(root, version),
                    )
            for version in (
                "0.5.0-alpha.4",
                "0.5.0-alpha.6",
                "0.5.0-alpha.7",
                "0.5.0-beta.1",
            ):
                with self.subTest(version=version):
                    with self.assertRaisesRegex(ValueError, "disallowed relayscrubber"):
                        MODULE.check_policy(
                            BLOCKED,
                            "sessions-pipeline",
                            DIGEST_A,
                            SHA_A,
                            self.write_scrub_pin(root, version),
                        )

    def test_sessions_scrubber_manifest_version_must_match(self):
        with tempfile.TemporaryDirectory() as directory:
            pin = self.write_scrub_pin(
                pathlib.Path(directory), "0.5.0-alpha.8", "0.5.0-alpha.7"
            )
            with self.assertRaisesRegex(ValueError, "crateVersion differ"):
                MODULE.check_policy(
                    BLOCKED, "sessions-pipeline", DIGEST_A, SHA_A, pin
                )

    def test_pr_body_table_updates_in_place(self):
        with tempfile.TemporaryDirectory() as directory:
            output = MODULE.update(
                pathlib.Path(directory),
                "2026.11.1",
                "relay-control",
                DIGEST_A,
                SHA_A,
            )
            data = MODULE.load_pins(output / "pins.json", "2026.11.1")
            first = MODULE.render_body("Release tracking.\n", data)
            self.assertEqual(first.count(MODULE.MARKER_START), 1)
            self.assertIn("AgentWorkforce/relay-control@" + SHA_A, first)
            data["pins"]["relay-control"]["digest"] = DIGEST_B
            second = MODULE.render_body(first, data)
            self.assertEqual(second.count(MODULE.MARKER_START), 1)
            self.assertIn(DIGEST_B, second)
            self.assertNotIn(DIGEST_A, second)

    @mock.patch.dict(MODULE.RELEASE_BRANCH_SOURCES, {SHA_A: "refs/heads/release/schema-cut1-" + SHA_A[:8]})
    def test_sessions_release_branch_ref_is_recorded_and_validated(self):
        ref = "refs/heads/release/schema-cut1-" + SHA_A[:8]
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            output = MODULE.update(
                root, "2026.11.1", "sessions-pipeline", DIGEST_A, SHA_A, RUN_ID,
                source_ref=ref,
            )
            data = json.loads((output / "pins.json").read_text())
            self.assertEqual(data["pins"]["sessions-pipeline"]["sourceRef"], ref)
            MODULE.validate_candidate(output / "pins.json", output / "values.yaml", "2026.11.1")
            self.assertIn(f"from `{ref}`", MODULE.pins_table(data))
            # A main publish records no sourceRef, exactly as before.
            output = MODULE.update(
                root, "2026.11.1", "sessions-pipeline", DIGEST_A, SHA_A, RUN_ID
            )
            data = json.loads((output / "pins.json").read_text())
            self.assertNotIn("sourceRef", data["pins"]["sessions-pipeline"])
            for bad in ("refs/heads/main", "refs/heads/feature/x", 7):
                data["pins"]["sessions-pipeline"]["sourceRef"] = bad
                (output / "pins.json").write_text(json.dumps(data))
                with self.subTest(bad=bad):
                    with self.assertRaisesRegex(ValueError, "(?i)source.?ref"):
                        MODULE.load_pins(output / "pins.json", "2026.11.1")

    def test_other_components_refuse_a_non_main_source_ref(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for component in ("relay-control", "relay-webapp"):
                with self.subTest(component=component):
                    with self.assertRaisesRegex(ValueError, "refs/heads/main"):
                        MODULE.update(
                            root, "2026.11.1", component, DIGEST_A, SHA_A,
                            source_ref="refs/heads/release/schema-cut1-" + SHA_A[:8],
                        )
            output = MODULE.update(root, "2026.11.1", "relay-control", DIGEST_A, SHA_A)
            data = json.loads((output / "pins.json").read_text())
            data["pins"]["relay-control"]["sourceRef"] = "refs/heads/release/schema-cut1-" + SHA_A[:8]
            (output / "pins.json").write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, "malformed pin"):
                MODULE.load_pins(output / "pins.json", "2026.11.1")

    def test_workflows_pass_source_ref_only_to_the_sessions_verifier(self):
        candidate = (ROOT / ".github/workflows/release-candidate.yml").read_text()
        self.assertIn("source_ref:", candidate)
        self.assertIn(
            "SOURCE_REF: ${{ github.event.inputs.source_ref || github.event.client_payload.source_ref || 'refs/heads/main' }}",
            candidate,
        )
        self.assertEqual(candidate.count('--source-ref "$SOURCE_REF"'), 2)
        self.assertIn('--publish-run-id "$PUBLISH_RUN_ID" \\\n              --source-ref "$SOURCE_REF"', candidate)
        self.assertIn('update_args+=(--publish-run-id "$PUBLISH_RUN_ID" --source-ref "$SOURCE_REF")', candidate)
        self.assertIn('images must come from refs/heads/main.', candidate)
        # The non-sessions path still pins main for gh attestation verify.
        self.assertIn("--source-ref refs/heads/main \\", candidate)
        tag = (ROOT / ".github/workflows/release-agent-relay.yml").read_text()
        self.assertIn("source_ref=\"$(jq -r '.sourceRef // \"refs/heads/main\"' <<<\"$pin\")\"", tag)
        self.assertIn('--publish-run-id "$publish_run_id" \\\n                --source-ref "$source_ref"', tag)
        self.assertIn("--source-ref refs/heads/main \\", tag)

    def test_tag_publish_reverifies_candidate_provenance(self):
        workflow = (ROOT / ".github/workflows/release-agent-relay.yml").read_text()
        self.assertIn("Reverify candidate policy and build provenance", workflow)
        self.assertIn("update-release-candidate.py validate", workflow)
        self.assertIn('--values "$candidate_values"', workflow)
        self.assertIn("update-release-candidate.py check-policy", workflow)
        self.assertIn('gh attestation verify "oci://${repository}@${digest}"', workflow)
        self.assertIn('--source-digest "$source_sha"', workflow)
        self.assertIn("--source-ref refs/heads/main", workflow)
        self.assertIn("--signer-workflow", workflow)
        self.assertIn("verify-sessions-pipeline-sigstore.py", workflow)
        self.assertIn('publish_run_id="$(jq -er \'.publishRunId\'', workflow)
        self.assertIn("gh run download", workflow)
        self.assertIn(
            '.id == "relaycast-eks-collector" or .id == "relaycast-postgres" or .id == "relayauth"',
            workflow,
        )
        for receipt_file in VERIFY.FILES:
            self.assertIn(f".release/{receipt_file}", workflow)

    def test_candidate_workflow_routes_only_sessions_through_sigstore_receipt(self):
        workflow = (ROOT / ".github/workflows/release-candidate.yml").read_text()
        self.assertIn("publish_run_id:", workflow)
        self.assertIn('if [[ "$COMPONENT" == "sessions-pipeline" ]]', workflow)
        self.assertIn("verify-sessions-pipeline-sigstore.py", workflow)
        self.assertIn("gh run download \"$PUBLISH_RUN_ID\"", workflow)
        self.assertIn('gh attestation verify "oci://${IMAGE_REPOSITORY}@${DIGEST}"', workflow)

    def test_candidate_workflow_protects_frozen_qualified_candidates(self):
        workflow = (ROOT / ".github/workflows/release-candidate.yml").read_text()
        self.assertIn("override_frozen:", workflow)
        self.assertIn("override_reason:", workflow)
        self.assertIn("repository_dispatch cannot overwrite it", workflow)
        self.assertIn("collaborators/$GITHUB_ACTOR/permission", workflow)
        self.assertIn("--jq '.permission // \"none\"'", workflow)
        self.assertIn("admin|write)", workflow)
        self.assertIn("FROZEN override requires an approver", workflow)
        self.assertIn("update_args+=(--allow-frozen)", workflow)
        marker = ROOT / "releases/agent-relay-2026.11.1/FROZEN"
        self.assertEqual(marker.read_text(), MODULE.FROZEN_MARKER)


class SessionsSigstoreReceiptTest(unittest.TestCase):
    def mutate_bundle(self, root: pathlib.Path, name: str, mutate) -> None:
        path = root / name
        bundle = json.loads(path.read_text())
        statement = json.loads(base64.b64decode(bundle["dsseEnvelope"]["payload"]))
        mutate(statement)
        bundle["dsseEnvelope"]["payload"] = base64.b64encode(
            json.dumps(statement).encode()
        ).decode()
        path.write_text(json.dumps(bundle))

    def write_receipt(
        self, root: pathlib.Path, source_ref: str = VERIFY.SOURCE_REF
    ) -> tuple[str, str]:
        source_sha = "c" * 40
        workflow_sha = "d" * 40
        index = b'{"schemaVersion":2}\n'
        digest_hex = hashlib.sha256(index).hexdigest()
        digest = "sha256:" + digest_hex
        images = [f"{repository}@{digest}" for repository in VERIFY.IMAGE_REPOSITORIES]
        (root / "services-index.json").write_bytes(index)
        (root / "release-receipt.json").write_text(
            json.dumps(
                {
                    "repository": VERIFY.REPOSITORY,
                    "image": images[0],
                    "images": images,
                    "source_sha": source_sha,
                    "workflow_sha": workflow_sha,
                    "source_ref": source_ref,
                    "attestation_backend": "sigstore",
                    "ci_run_id": "22222222222",
                    "publish_run_id": str(RUN_ID),
                    "publish_run_attempt": "1",
                }
            )
        )
        subject = [
            {"name": "services-index.json", "digest": {"sha256": digest_hex}}
        ]
        build = {
            "_type": "https://in-toto.io/Statement/v0.1",
            "subject": subject,
            "predicateType": VERIFY.BUILD_TYPE,
            "predicate": {
                "buildDefinition": {
                    "buildType": "https://agentrelay.com/builders/services-image/v1",
                    "externalParameters": {
                        "image": VERIFY.IMAGE_REPOSITORIES[0],
                        "images": list(VERIFY.IMAGE_REPOSITORIES),
                        "repository": VERIFY.REPOSITORY,
                        "source_ref": source_ref,
                        "source_sha": source_sha,
                    },
                    "resolvedDependencies": [
                        {
                            "digest": {"gitCommit": source_sha},
                            "uri": "git+" + VERIFY.REPOSITORY,
                        }
                    ],
                },
                "runDetails": {
                    "builder": {
                        "id": (
                            f"{VERIFY.REPOSITORY}/{VERIFY.WORKFLOW}@{workflow_sha}"
                        )
                    },
                    "metadata": {
                        "invocationId": (
                            f"{VERIFY.REPOSITORY}/actions/runs/{RUN_ID}/attempts/1"
                        )
                    },
                },
            },
        }
        reviewed = {
            "_type": "https://in-toto.io/Statement/v0.1",
            "subject": subject,
            "predicateType": VERIFY.SOURCE_TYPE,
            "predicate": {
                "ci_run_id": "22222222222",
                "image": images[0],
                "images": images,
                "repository": VERIFY.REPOSITORY,
                "source_ref": source_ref,
                "source_sha": source_sha,
                "workflow_sha": workflow_sha,
            },
        }
        for name, value in (
            ("build-provenance.sigstore.json", build),
            ("reviewed-source.sigstore.json", reviewed),
        ):
            payload = base64.b64encode(json.dumps(value).encode()).decode()
            (root / name).write_text(json.dumps({"dsseEnvelope": {"payload": payload}}))
        return digest, source_sha

    @mock.patch.dict(VERIFY.RELEASE_BRANCH_SOURCES, {"c" * 40: "refs/heads/release/schema-cut1-" + "c" * 8})
    def test_release_branch_source_ref_passes_when_all_three_claims_carry_it(self):
        ref = "refs/heads/release/schema-cut1-" + "c" * 8
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            digest, source_sha = self.write_receipt(root, ref)
            with mock.patch.object(VERIFY.subprocess, "run") as run:
                VERIFY.verify(root, digest, source_sha, str(RUN_ID), ref)
            # The signer identity is unchanged: publish-image.yml on main.
            for call in run.call_args_list:
                command = call.args[0]
                self.assertEqual(
                    command[command.index("--certificate-identity-regexp") + 1],
                    VERIFY.IDENTITY_REGEXP,
                )
            self.assertTrue(VERIFY.IDENTITY_REGEXP.endswith("publish-image\\.yml@refs/heads/main$"))
            # The same receipt is refused when the caller expects main.
            with mock.patch.object(VERIFY.subprocess, "run"):
                with self.assertRaisesRegex(ValueError, "source_ref"):
                    VERIFY.verify(root, digest, source_sha, str(RUN_ID))

    @mock.patch.dict(VERIFY.RELEASE_BRANCH_SOURCES, {"c" * 40: "refs/heads/release/schema-cut1-" + "c" * 8})
    def test_release_branch_source_ref_must_match_in_every_claim(self):
        ref = "refs/heads/release/schema-cut1-" + "c" * 8
        mutations = {
            "release-receipt.json": None,
            "build-provenance.sigstore.json": lambda st: st["predicate"]["buildDefinition"][
                "externalParameters"
            ].__setitem__("source_ref", "refs/heads/main"),
            "reviewed-source.sigstore.json": lambda st: st["predicate"].__setitem__(
                "source_ref", "refs/heads/main"
            ),
        }
        for name, mutate in mutations.items():
            with self.subTest(claim=name), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                digest, source_sha = self.write_receipt(root, ref)
                if mutate is None:
                    receipt = json.loads((root / name).read_text())
                    receipt["source_ref"] = "refs/heads/main"
                    (root / name).write_text(json.dumps(receipt))
                else:
                    self.mutate_bundle(root, name, mutate)
                with mock.patch.object(VERIFY.subprocess, "run"):
                    with self.assertRaises(ValueError):
                        VERIFY.verify(root, digest, source_sha, str(RUN_ID), ref)

    def test_release_branch_sources_hold_only_the_selected_36d1e3d4_pair(self):
        selected_sha = "36d1e3d43c3be41a3074b5738122fc7cebcd72b9"
        selected_ref = "refs/heads/release/schema-cut1-36d1e3d4"
        expected = {selected_sha: selected_ref}
        self.assertEqual(VERIFY.RELEASE_BRANCH_SOURCES, expected)
        self.assertEqual(MODULE.RELEASE_BRANCH_SOURCES, expected)
        VERIFY.validate_source_ref(selected_ref, selected_sha)
        MODULE.validate_source_ref("sessions-pipeline", selected_ref, selected_sha)
        c96 = "c96fd08f8d08eb3dd2e6680373657218c0c934e2"
        refused = (
            ("refs/heads/release/schema-cut1-c96fd08f", c96),  # the failed candidate
            ("refs/heads/release/schema-cut1-" + c96, c96),
            (selected_ref, "36d1e3d4" + "0" * 32),  # same prefix, different commit
            ("refs/heads/release/schema-cut1-" + selected_sha, selected_sha),  # other ref, same commit
            (selected_ref, c96),
        )
        for ref, sha in refused:
            with self.subTest(ref=ref, sha=sha):
                with self.assertRaises(ValueError):
                    VERIFY.validate_source_ref(ref, sha)
                with self.assertRaises(ValueError):
                    MODULE.validate_source_ref("sessions-pipeline", ref, sha)
        VERIFY.validate_source_ref("refs/heads/main", c96)

    def test_the_three_release_branch_allowlists_are_identical(self):
        root = pathlib.Path(__file__).resolve().parents[2] / "scripts" / "release"
        lines = []
        for name in (
            "verify-sessions-pipeline-sigstore.py",
            "update-release-candidate.py",
            "build-agent-relay-release-manifest.py",
        ):
            text = (root / name).read_text()
            start = text.index("RELEASE_BRANCH_SOURCES: dict[str, str] = ")
            end = text.index("}", start) + 1
            lines.append(text[start:end])
        self.assertEqual(len(set(lines)), 1, lines)

    def test_only_main_or_the_exact_owner_selected_pair_is_accepted(self):
        sha = "36d1e3d4" + "a" * 32
        other = "b" * 40
        selected = "refs/heads/release/schema-cut1-36d1e3d4"
        with mock.patch.dict(VERIFY.RELEASE_BRANCH_SOURCES, {sha: selected}), \
             mock.patch.dict(MODULE.RELEASE_BRANCH_SOURCES, {sha: selected}):
            for ref, source_sha in (("refs/heads/main", sha), (selected, sha)):
                with self.subTest(ref=ref):
                    VERIFY.validate_source_ref(ref, source_sha)
                    MODULE.validate_source_ref("sessions-pipeline", ref, source_sha)
            for ref, source_sha in (
                (selected, other),  # the selected ref claimed for another commit
                ("refs/heads/release/schema-cut1-" + sha, sha),  # a different ref for the selected commit
                ("refs/heads/release/schema-cut1-c96fd08f", sha),
                ("", sha),
                ("refs/heads/feature/x", sha),
                ("refs/heads/release/schema-cut1-36d1e3d", sha),
                ("refs/heads/release/schema-cut1-36D1E3D4", sha),
                ("refs/heads/review/schema-cut1-36d1e3d4", sha),
                ("refs/tags/release/schema-cut1-36d1e3d4", sha),
                (selected + "\n", sha),
            ):
                with self.subTest(ref=ref, source_sha=source_sha):
                    with self.assertRaises(ValueError):
                        VERIFY.validate_source_ref(ref, source_sha)
                    with self.assertRaises(ValueError):
                        MODULE.validate_source_ref("sessions-pipeline", ref, source_sha)
        self.assertEqual(VERIFY.ANCHOR_SOURCE_REF.pattern, MODULE.ANCHOR_SOURCE_REF.pattern)

    def test_allowlisted_ref_must_name_a_prefix_of_its_commit(self):
        # Even an allowlisted pair is refused when the branch suffix is not a
        # prefix of the source commit (the binding the workflows also enforce).
        sha = "36d1e3d4" + "a" * 32
        wrong = "refs/heads/release/schema-cut1-deadbeef"
        with mock.patch.dict(VERIFY.RELEASE_BRANCH_SOURCES, {sha: wrong}), \
             mock.patch.dict(MODULE.RELEASE_BRANCH_SOURCES, {sha: wrong}), \
             mock.patch.dict(MANIFEST.RELEASE_BRANCH_SOURCES, {sha: wrong}):
            with self.assertRaisesRegex(ValueError, "prefix of source_sha"):
                VERIFY.validate_source_ref(wrong, sha)
            with self.assertRaisesRegex(ValueError, "prefix of source_sha"):
                MODULE.validate_source_ref("sessions-pipeline", wrong, sha)

    def test_anchor_pattern_is_identical_in_every_validator_and_the_workflow(self):
        patterns = {VERIFY.ANCHOR_SOURCE_REF.pattern, MODULE.ANCHOR_SOURCE_REF.pattern,
                    MANIFEST.ANCHOR_SOURCE_REF.pattern}
        self.assertEqual(len(patterns), 1, patterns)
        workflow = (ROOT / ".github/workflows/release-candidate.yml").read_text()
        self.assertIn("anchor_re='" + patterns.pop() + "'", workflow)
        # the workflow binds the suffix to SOURCE_SHA as a prefix
        self.assertIn('anchor_sha="${BASH_REMATCH[1]}"', workflow)
        self.assertIn('"$SOURCE_SHA" != "$anchor_sha"*', workflow)

    def test_exact_receipt_claims_and_both_cosign_bundles_are_required(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            digest, source_sha = self.write_receipt(root)
            with mock.patch.object(VERIFY.subprocess, "run") as run:
                VERIFY.verify(root, digest, source_sha, str(RUN_ID))
            self.assertEqual(run.call_count, 2)
            commands = [call.args[0] for call in run.call_args_list]
            self.assertTrue(all("--new-bundle-format" in command for command in commands))
            self.assertEqual(
                [command[command.index("--type") + 1] for command in commands],
                ["slsaprovenance1", VERIFY.SOURCE_TYPE],
            )

    def test_receipt_mismatch_fails_before_cosign(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            digest, source_sha = self.write_receipt(root)
            receipt_path = root / "release-receipt.json"
            receipt = json.loads(receipt_path.read_text())
            receipt["publish_run_id"] = "999"
            receipt_path.write_text(json.dumps(receipt))
            with mock.patch.object(VERIFY.subprocess, "run") as run:
                with self.assertRaisesRegex(ValueError, "publish_run_id"):
                    VERIFY.verify(root, digest, source_sha, str(RUN_ID))
            run.assert_not_called()

    def test_signed_claim_mismatches_fail_closed(self):
        cases = (
            (
                "build-provenance.sigstore.json",
                lambda value: value["predicate"]["buildDefinition"][
                    "externalParameters"
                ].__setitem__("source_sha", "e" * 40),
                "external parameters",
            ),
            (
                "reviewed-source.sigstore.json",
                lambda value: value["predicate"].__setitem__(
                    "image", "ghcr.io/agentworkforce/sessions-pipeline@sha256:" + "f" * 64
                ),
                "reviewed source",
            ),
            (
                "build-provenance.sigstore.json",
                lambda value: value["subject"][0]["digest"].__setitem__(
                    "sha256", "f" * 64
                ),
                "subject",
            ),
            (
                "build-provenance.sigstore.json",
                lambda value: value["predicate"]["runDetails"]["builder"].__setitem__(
                    "id", "https://github.com/example/other/workflow.yml@deadbeef"
                ),
                "builder identity",
            ),
            (
                "build-provenance.sigstore.json",
                lambda value: value["predicate"]["runDetails"]["metadata"].__setitem__(
                    "invocationId", "https://github.com/example/actions/runs/1/attempts/1"
                ),
                "invocation",
            ),
        )
        for bundle, mutate, message in cases:
            with self.subTest(bundle=bundle, message=message):
                with tempfile.TemporaryDirectory() as directory:
                    root = pathlib.Path(directory)
                    digest, source_sha = self.write_receipt(root)
                    self.mutate_bundle(root, bundle, mutate)
                    with mock.patch.object(VERIFY.subprocess, "run"):
                        with self.assertRaisesRegex(ValueError, message):
                            VERIFY.verify(root, digest, source_sha, str(RUN_ID))

    def test_cosign_verification_failure_is_fatal(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            digest, source_sha = self.write_receipt(root)
            error = VERIFY.subprocess.CalledProcessError(1, ["cosign"])
            with mock.patch.object(VERIFY.subprocess, "run", side_effect=error):
                with self.assertRaises(VERIFY.subprocess.CalledProcessError):
                    VERIFY.verify(root, digest, source_sha, str(RUN_ID))


class ChartPushTest(unittest.TestCase):
    """No registry access: simulate Helm and compare actual downloaded fixture bytes."""

    def setUp(self):
        spec = importlib.util.spec_from_file_location("push_chart", ROOT / "scripts/ci/push-chart.py")
        self.push = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.push)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.package = pathlib.Path(self.temp.name) / "relay-control-0.4.43.tgz"
        self.package.write_bytes(b"package")
        self.registry = "oci://ghcr.io/agentworkforce/charts"
        self.missing = 'Error: failed to perform "FetchReference" on source: ghcr.io/agentworkforce/charts/relay-control:0.4.43: not found'
        self.tag = 'Error: failed to perform "Tag" on destination: sha256:' + "a" * 64 + ": not found"
        self.writes = []

    def publish(self, pulls, pushes):
        def helm(*args):
            if args[0] == "push":
                self.assertEqual(args, ("push", str(self.package), self.registry))
                self.writes.append(self.package.read_bytes())
                error = pushes.pop(0)
            else:
                self.assertEqual(args[:4], ("pull", self.registry + "/relay-control", "--version", "0.4.43"))
                error = pulls.pop(0)
                if isinstance(error, bytes):
                    path = pathlib.Path(args[args.index("--destination") + 1]) / self.package.name
                    self.assertFalse(path.exists())
                    path.write_bytes(error)
                    error = ""
            return mock.Mock(returncode=int(bool(error)), stdout=error)

        with mock.patch.object(self.push, "helm", helm), mock.patch.object(self.push.time, "sleep"), \
                mock.patch("builtins.print") as output:
            self.output = output
            self.push.publish(self.registry, "relay-control", "0.4.43", directory=self.package.parent)

    def test_retry_only_missing_destination_tag_and_verify_bytes(self):
        self.publish([self.missing, self.missing, b"package"], [self.tag, ""])
        self.assertEqual(self.writes, [b"package", b"package"])

    def test_ambiguous_push_accepted_only_with_exact_tagged_package(self):
        self.publish([self.missing, b"package"], [self.tag])
        self.assertEqual(len(self.writes), 1)
        with self.assertRaisesRegex(SystemExit, "mismatch"):
            self.publish([self.missing, b"different"], [self.tag])
        self.assertEqual(len(self.writes), 2)

    def test_success_only_retries_reads_and_requires_exact_bytes(self):
        self.publish([self.missing, self.missing, b"package"], [""])
        self.assertEqual(len(self.writes), 1)
        with self.assertRaisesRegex(SystemExit, "mismatch"):
            self.publish([self.missing, b"different"], [""])
        self.assertEqual(len(self.writes), 2)
        with self.assertRaisesRegex(SystemExit, "unavailable"):
            self.publish([self.missing] * 5, [""])
        self.assertEqual(len(self.writes), 3)

    def test_never_retry_changed_archive_or_ambiguous_read(self):
        with self.assertRaisesRegex(SystemExit, "cannot verify"):
            self.publish([self.missing, "temporary registry error"], [self.tag])
        self.assertEqual(len(self.writes), 1)
        original = self.push.digest
        with mock.patch.object(self.push, "digest", side_effect=[original(self.package), original(self.package), b"changed"]):
            with self.assertRaisesRegex(SystemExit, "local package changed"):
                self.publish([self.missing, self.missing], [self.tag])
        self.assertEqual(len(self.writes), 2)

    def test_no_blind_overwrite_or_retry_on_other_errors(self):
        self.publish([b"package"], [])
        for result in ["denied", self.missing.replace("0.4.43", "0.4.42"), b"different"]:
            with self.subTest(result=result), self.assertRaises(SystemExit):
                self.publish([result], [])
        self.assertFalse(self.writes)
        for result in ["denied", self.tag.replace("Tag", "Put"), self.tag + "\nnetwork error"]:
            with self.subTest(result=result), self.assertRaisesRegex(SystemExit, "push failed"):
                self.publish([self.missing], [result])
        self.assertEqual(len(self.writes), 3)

    def test_pull_and_push_diagnostics_use_only_safe_categories(self):
        marker = "https://registry.invalid/?token=private-marker\n::warning::untrusted"
        for message, cause in (("403 Forbidden", "access denied"), ("dial tcp", "connection error"),
                               ("429", "rate limited"), ("x509", "TLS error"), ("i/o timeout", "timeout"),
                               ("503", "registry unavailable"), ("404", "not found"), ("opaque", "unclassified Helm error")):
            error = message + " " + marker
            for operation, pulls, pushes in (("pull", [error], []), ("push", [self.missing], [error])):
                with self.subTest(operation=operation, cause=cause):
                    with self.assertRaises(SystemExit) as exc:
                        self.publish(pulls, pushes)
                    self.assertIn("Helm " + operation + " failed", str(exc.exception))
                    self.assertIn(cause, str(exc.exception))
                    self.assertNotRegex(str(exc.exception) + str(self.output.mock_calls), r"private-marker|::warning::|registry\.invalid")

    def test_bound_and_excluded_charts(self):
        with self.assertRaisesRegex(SystemExit, "unavailable"):
            self.publish([self.missing] * 5, [self.tag] * 4)
        self.assertEqual(len(self.writes), 4)
        for name in ("agent-relay", "durable-actors"):
            with self.assertRaisesRegex(SystemExit, "Invalid leaf"):
                self.push.publish(self.registry, name, "0.4.43")


try:
    import yaml  # noqa: F401  (render-fast-path.py needs PyYAML)
except ImportError:  # release-candidate.yml runs this file without PyYAML
    yaml = None


@unittest.skipIf(yaml is None, "PyYAML is not installed")
class FastPathWorkflowTest(unittest.TestCase):
    """fast-path.yml is rendered from the release workflows, never hand-edited."""

    def load_renderer(self):
        spec = importlib.util.spec_from_file_location(
            "render_fast_path", ROOT / "scripts/ci/render-fast-path.py"
        )
        assert spec and spec.loader
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_fast_path_matches_a_fresh_render(self):
        rendered = self.load_renderer().render()
        current = (ROOT / ".github/workflows/fast-path.yml").read_text()
        self.assertEqual(
            current,
            rendered,
            "fast-path.yml is stale: run python3 scripts/ci/render-fast-path.py",
        )

    @staticmethod
    def assert_operator_dependency_order(steps):
        """An interpreter switch invalidates setup; every offline call needs it."""
        installed = False
        calls = 0
        for step in steps:
            if str(step.get("uses", "")).startswith("actions/setup-python@"):
                installed = False
            for command in step.get("run", "").splitlines():
                if command.strip() == "python3 -m pip install --quiet --break-system-packages -r scripts/selfhost/tests/requirements.txt":
                    installed = True
                if "scripts/selfhost/tests/run-tests.sh" in command:
                    if not installed:
                        raise AssertionError("offline operator tests precede pinned dependency setup")
                    calls += 1
        return calls

    def test_all_operator_test_workflow_callers_prepare_pinned_dependencies_first(self):
        callers = set()
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            workflow = yaml.safe_load(path.read_text())
            for job_name, job in workflow.get("jobs", {}).items():
                if self.assert_operator_dependency_order(job.get("steps", [])):
                    callers.add((path.name, job_name))
        self.assertEqual(callers, {("lint.yml", "static-operator"), ("fast-path.yml", "lint-static-operator")})

    def test_required_static_gate_covers_all_parallel_checks(self):
        import subprocess
        renderer = self.load_renderer()
        lint = renderer.load("lint.yml")["jobs"]
        fast = yaml.safe_load(renderer.render())["jobs"]
        shards = {"static-core", "static-operator", "static-okta"}
        self.assertEqual({key for key in lint if key.startswith("static-")}, shards)
        self.assertEqual(set(lint["static"]["needs"]), shards)
        self.assertEqual(lint["static"]["if"], "always()")
        self.assertEqual(fast["lint-static"]["if"],
                         "always() && inputs.stage == 'charts' && needs.gate.result == 'success'")
        self.assertEqual(set(fast["lint-static"]["needs"]), {"gate", *("lint-" + s for s in shards)})
        self.assertTrue({"lint-static", *("lint-" + s for s in shards)} <= set(fast["charts"]["needs"]))
        for name in shards:
            self.assertEqual(lint[name]["runs-on"], lint["static"]["runs-on"])
            self.assertNotIn("needs", lint[name])
            self.assertNotIn("secrets.", str(lint[name]))
        gate, = lint["static"]["steps"]
        self.assertEqual(gate["env"]["RESULTS"], "${{ join(needs.*.result, ',') }}")
        for status in ("success", "failure", "cancelled", "skipped"):
            with self.subTest(status=status):
                check = subprocess.run(["bash", "-ec", gate["run"]], capture_output=True,
                                       env={"RESULTS": f"success,{status},success"})
                self.assertEqual(check.returncode == 0, status == "success")

    def test_static_shards_prepare_required_charts_and_history(self):
        renderer = self.load_renderer()
        for jobs, prefix in [(renderer.load("lint.yml")["jobs"], ""),
                             (yaml.safe_load(renderer.render())["jobs"], "lint-")]:
            operator = jobs[prefix + "static-operator"]["steps"]
            commands = "\n".join(step.get("run", "") for step in operator)
            self.assertLess(commands.index("helm repo add minio https://charts.min.io/"),
                            commands.index("helm dependency build charts/sessions-pipeline"))
            self.assertLess(commands.index("helm dependency build charts/sessions-pipeline"),
                            commands.index("helm dependency build charts/agent-relay"))
            self.assertLess(commands.index("helm dependency build charts/agent-relay"),
                            commands.index("scripts/selfhost/tests/run-tests.sh"))
            okta = jobs[prefix + "static-okta"]["steps"]
            checkout, = [step for step in okta if step.get("uses", "").startswith("actions/checkout@")]
            self.assertEqual(checkout["with"]["fetch-depth"], 0)
            commands = "\n".join(step.get("run", "") for step in okta)
            self.assertLess(commands.index('git cat-file -e "$commit^{commit}"'),
                            commands.index("bash scripts/selfhost/recipes/eks-rds-okta/tests/offline.sh"))

    def test_operator_dependency_order_rejects_missing_late_or_reset_setup(self):
        install = {"run": "python3 -m pip install --quiet --break-system-packages -r scripts/selfhost/tests/requirements.txt"}
        run = {"run": "scripts/selfhost/tests/run-tests.sh"}
        self.assertEqual(self.assert_operator_dependency_order([install, run]), 1)
        for steps in ([run], [run, install], [install, {"uses": "actions/setup-python@v5"}, run]):
            with self.subTest(steps=steps), self.assertRaisesRegex(AssertionError, "precede pinned"):
                self.assert_operator_dependency_order(steps)

    def test_fast_path_keeps_the_source_guards_and_gate(self):
        renderer = self.load_renderer()
        workflow = yaml.safe_load(renderer.render())
        jobs = workflow["jobs"]
        self.assertEqual(jobs["gate"]["environment"], "fast-path")
        for name, job in jobs.items():
            if name != "gate":
                self.assertIn("gate", job["needs"], name)
                self.assertNotIn("environment", job, name)
        sources = {
            "candidate": renderer.load("release-candidate.yml")["jobs"]["update"],
            "tag": renderer.load("release-candidate-tag.yml")["jobs"]["tag"],
            "charts": renderer.load("release.yml")["jobs"]["release"],
        }
        for name, job in renderer.load("lint.yml")["jobs"].items():
            sources[f"lint-{name}"] = job
        sources["slack-relay-test"] = renderer.load("slack-relay.yml")["jobs"]["test"]
        for name, source in sources.items():
            scripts = [step["run"] for step in jobs[name]["steps"] if "run" in step]
            for step in source["steps"]:
                if "run" in step:
                    self.assertIn(step["run"], scripts, f"{name}: {step.get('name')}")
        # Only a manual dispatch starts it, with read-only defaults, and no
        # workflow-level concurrency group that a run awaiting approval holds.
        self.assertEqual(list(workflow["on"]), ["workflow_dispatch"])
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        self.assertNotIn("concurrency", workflow)
        # Nothing saves a cache that normal CI or a release restores.
        self.assertNotRegex(renderer.render(), r"actions/cache|rust-cache|cache:")
        # The umbrella publish keeps its GitHub-hosted signer identity.
        self.assertNotIn("attest-build-provenance", renderer.render())

    def test_fast_path_slack_relay_image_never_moves_main(self):
        renderer = self.load_renderer()
        workflow = yaml.safe_load(renderer.render())
        stage = workflow["on"]["workflow_dispatch"]["inputs"]["stage"]
        self.assertIn("slack-relay-image", stage["options"])
        image = workflow["jobs"]["slack-relay-image"]
        self.assertEqual(image["needs"], ["gate", "slack-relay-test"])
        self.assertEqual(workflow["jobs"]["slack-relay-test"]["needs"], ["gate"])
        steps = {step.get("name"): step for step in image["steps"]}
        tags = steps["Tags"]["run"]
        self.assertIn(":fast-$SHA,", tags)
        self.assertIn(":sha-${SHA:0:7}", tags)
        tag_line = next(line for line in tags.splitlines() if "tags=" in line)
        self.assertNotRegex(tag_line, r":(main|latest)\b")
        build = steps["Build and push"]["with"]
        self.assertIs(build["push"], True)
        source = renderer.load("slack-relay.yml")["jobs"]["image"]
        source_build = next(s for s in source["steps"] if "build-push-action" in s.get("uses", ""))
        for key in ("context", "platforms", "provenance", "sbom"):
            self.assertEqual(build[key], source_build["with"][key], key)
        self.assertIn("$GITHUB_STEP_SUMMARY", steps["Digest"]["run"])
        for step in image["steps"]:
            if str(step.get("uses", "")).startswith("actions/checkout@"):
                self.assertEqual(step["with"]["ref"], "${{ needs.gate.outputs.sha }}")


if __name__ == "__main__":
    unittest.main()
