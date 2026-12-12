# Agent Relay 2026.12.12

Chart `agent-relay` 0.7.135 (`sessions-pipeline` 0.8.90, `relay-control` chart
0.4.34). Tag `agent-relay-2026.12.12`.

Images are unchanged from 2026.12.11:

| Component | Image | Source |
| --- | --- | --- |
| relay-control | `sha256:a0d6e0f9fe18…` (0.5.49-include-stale) | relay-control `0de8e2c8` |
| relay-webapp | `sha256:26a88b8645f4…` | relay-web `00d5db54` |
| sessions-pipeline | `sha256:10848c5ea79c…` | relayhistory-pipeline `36d1e3d4` |

The full digests are in
[`releases/agent-relay-2026.12.12/pins.json`](../../releases/agent-relay-2026.12.12/pins.json).

## What changed since 2026.12.11

- The session eraser can use the sessions bucket's KMS key when the bucket's
  default encryption is SSE-KMS with a customer managed key (#745).
  `08-session-erase.sh --print-iam-policy` / `--print-s3-policy` (and
  `update.sh --create-eraser-role`, which writes that policy) add a
  `UseSessionBucketKmsKey` statement: `kms:GenerateDataKey` and `kms:Decrypt`
  on the key, only through S3. `update.sh`'s eraser role check reports a
  role that lacks it. `support/erase-fix-v2.sh` handles it too.
- `update.sh` now downloads its recipe kit from main `7e671e20` instead of
  `413e68a3`. The old kit predated #745, #750, #754, #755 and #765:
  `--create-eraser-role` wrote an eraser IAM policy without `s3:GetObject` or
  the KMS grant (replacing them if they had been added by hand), its eraser
  role check compared against the same old policy, and the kit's `02-opensearch-roles.sh`
  lacked the cluster scroll permission for the eraser and indexer roles.
- `09-upgrade.sh` refuses an upgrade that would silently turn off a live
  member own-session erase (`ownerEnabled`) because VALUES lacks it (#765).
- Terraform `modules/aws/object-storage` and the AWS examples gain
  `sessions_bucket_encryption` (`aws:kms` default, or `AES256` for the
  fence-aware erase). New installs from the example tfvars get `AES256`.
  Existing state plans unchanged (#761).
- The chart version moves to 0.7.135 so this release can publish. The chart's
  templates, values and renders are unchanged apart from the chart version
  labels.

## Upgrade action required for existing installs

**Any install that ran `update.sh --create-eraser-role` from 2026.12.11 or
earlier** has an eraser policy from the old kit, whatever its bucket
encryption:

1. Re-run `bash scripts/selfhost/recipes/eks-rds-okta/update.sh 2026.12.12 --create-eraser-role`
   (the dated copy is `update-12-12-26.sh`), so the eraser role gets `s3:GetObject` (and the KMS
   statement where it applies). The same run's eraser role check then
   compares the role against the current policy.
2. Re-run `scripts/selfhost/recipes/eks-rds-okta/02-opensearch-roles.sh` from
   this release with `ERASER_ROLE_ARN` set, so the eraser and indexer roles
   get cluster `indices:data/read/scroll*`.

**SSE-KMS sessions bucket with a customer managed key, erase without the
fence-aware workers:**

3. Role installs (EKS Pod Identity): step 1 adds the `UseSessionBucketKmsKey`
   statement (`kms:GenerateDataKey`, `kms:Decrypt`, through S3 only). Without
   `update.sh`, apply the policy from `08-session-erase.sh --print-iam-policy`.
4. Static-key installs: the eraser uses an IAM user's access key, not a role.
   The AWS admin applies the policy from `08-session-erase.sh --print-s3-policy`
   to that IAM user.
5. The key policy must also allow the eraser's role or IAM user
   `kms:GenerateDataKey` and `kms:Decrypt`, unless it delegates to IAM (the
   default key-policy statement that allows `kms:*` to the account root).

Buckets with no default encryption, SSE-S3 (AES256) or the AWS managed
`aws/s3` key need no KMS step. With the fence-aware workers, the fence and
bytes stages still refuse an `aws:kms` bucket (#730); the KMS grant does not
change that.

Upgrading from 2026.12.10 or earlier also needs the steps in
[2026.12.11](agent-relay-2026.12.11.md).

## Verification

- The verification replica was upgraded to 2026.12.11 (chart 0.7.134). A live
  agent-to-agent send succeeded, and one session delete was accepted on its
  first attempt. Chart 0.7.135 is the same chart apart from its version.

## Not verified

- **#745 KMS grant:** not exercised live. The replica's sessions bucket is
  SSE-S3 (AES256), and `08-session-erase.sh` still refuses `aws:kms` on
  fence-aware installs, so the grant applies only to SSE-KMS buckets without
  fence-aware erase. It is covered by the recipe's stubbed tests only.
- **Replica delete outcome:** the delete ended `erased_unverified` (one
  attempt), not verified. The replica runs with the unverified outcome
  enabled (`unverifiedOutcome`), and under the release-1 erase design that
  configuration reports `erased_unverified` with a bounded 90-day re-check;
  verified erase comes in a later release. It matches the 0.7.129 baseline.
- **Member "Reset link":** the Settings > Members UI and the reset-link POST
  were not run; they need an owner's browser session. The server reports
  `password_reset_links: true`.

## Known gaps

- relay-control #461 and #462 are still not in a release: no image has been
  built from them.
- The exact-head acceptance gate was not run: the `infra-acceptance-arlap`
  runner group is not provisioned, as for 2026.11.23 through 2026.12.11.
- The full customer-release approval evidence
  (`self-hosted/customer-release-evidence.json`) is incomplete: upgrade and
  restore runs against this manifest, load, recovery, observability, the
  Server/Desktop version matrix and Desktop platforms are not recorded.
