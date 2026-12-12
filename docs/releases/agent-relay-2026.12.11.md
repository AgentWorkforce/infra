# Agent Relay 2026.12.11

Chart `agent-relay` 0.7.134 (`sessions-pipeline` 0.8.90, `relay-control` chart
0.4.34). Tag `agent-relay-2026.12.11`.

| Component | Image | Source |
| --- | --- | --- |
| relay-control | `sha256:a0d6e0f9fe18…` (0.5.49-include-stale) | relay-control `0de8e2c8` |
| relay-webapp | `sha256:26a88b8645f4…` | relay-web `00d5db54` |
| sessions-pipeline | `sha256:10848c5ea79c…` (unchanged from 2026.12.10) | relayhistory-pipeline `36d1e3d4` |

The full digests are in `releases/agent-relay-2026.12.11/pins.json`.

## What changed since 2026.12.10

- Agent-to-agent messaging works on self-hosted installs. relay-control
  0.5.49-include-stale sends `include_stale=1` on roster reads (#743). Pin
  that tag's digest, not the plain 0.5.49 tag.
- The dashboard hides Operator and "Needs your input" by default on self-host.
  It closes the delete dialog after an accepted erase, and Sessions search also
  matches transcript text (relay-webapp `00d5db54`, #750).
- Short session summaries are shown in the Sessions list by default where the
  direct reader is enabled (#750).
- Session deletes no longer fail at `searchDocuments` (eraser, #754) or leave
  search documents behind (indexer, #755). Both OpenSearch roles need scroll as
  a cluster permission.
- The session eraser's S3 policy now grants `s3:GetObject` for its conditional
  sentinel writes, plus the bucket checks it runs (#750).
- Operator session erase is no longer blocked by a `bulls96_digest_narrative`
  role that can log in. The role is provisioned NOLOGIN by default (#739).
- The sessions bucket requirement is stated and checked before the upgrade
  (#729). `update.sh` no longer reports PASS on kept stale pins (#736).
- New read-only diagnostic `agent-relay-doctor.sh` (#746).
- New value `sessions-pipeline.operatorSessionErase.api.ownerEnabled`, default
  `false` (#758). It is the chart side of member own-session delete; leave it
  off. The pipeline producer that serves it is not in this release.

## Upgrade action required for existing installs

Do these before or during the upgrade from 2026.12.10 or earlier.

1. **OpenSearch roles.** Re-run `scripts/selfhost/opensearch-roles.sh` (or
   `scripts/selfhost/recipes/eks-rds-okta/02-opensearch-roles.sh` with
   `ERASER_ROLE_ARN` set). It adds
   cluster permission `indices:data/read/scroll*` to `relayhistory_indexer`
   and `relayhistory_eraser` and keeps everything else.
   `scripts/selfhost/support/erase-fix-v2.sh` probes both and can add the
   permission behind a y/N prompt, with an undo.
2. **Sessions bucket.** Versioning must be Enabled, MFA delete off, and no
   lifecycle rule may expire objects, noncurrent versions or delete markers
   under the session key root. See
   [Sessions bucket settings](../self-hosted-eks.md#sessions-bucket-settings).
   On Terraform-managed buckets the next plan updates the lifecycle
   configuration in place to drop `expire-noncurrent-versions`.
3. **Session eraser IAM.** Regenerate the eraser policy with
   `scripts/selfhost/recipes/eks-rds-okta/08-session-erase.sh --print-iam-policy` / `--print-s3-policy` and apply it.
   Without `s3:GetObject`, deletes fail with `erase_step_failed/transcriptObjects`.
   Do not use this release's `update.sh --create-eraser-role` for this: its
   pinned recipe kit (`413e68a3`) predates #750, so it writes an eraser
   policy without `s3:GetObject` and `--check` cannot see the gap. The same
   kit's `02-opensearch-roles.sh` predates #754 and #755 (step 1).
   Use the release checkout's `08-session-erase.sh`, or `update.sh` from
   2026.12.12, which pins a kit that has them.
4. **Digest role.** With operator session erase on, run
   `ALTER ROLE bulls96_digest_narrative NOLOGIN;` as the RDS master. The chart
   refuses to render erase together with a digest narrative model.
5. **relay-control migration.** `0113_flow_provider_grants` is additive and
   forward only. No new required environment or Secrets.

## Known gaps

- relay-control #461 and #462 (merged after `0de8e2c8`) are not in this
  release: no image has been built from them yet.
- The exact-head acceptance gate was not run: the `infra-acceptance-arlap`
  runner group is not provisioned, as for 2026.11.23 through 2026.12.10.
- The full customer-release approval evidence
  (`self-hosted/customer-release-evidence.json`) is incomplete: upgrade and
  restore runs against this manifest, load, recovery, observability, the
  Server/Desktop version matrix and Desktop platforms are not recorded.
