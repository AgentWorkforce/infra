# Operator session erase upgrade

Operator session erase is a 2026.11.2 opt-in hard-delete path. The chart support
is inert by default and does not select a Sessions image. Use only an approved
2026.11.2 image that implements the runtime contract documented at
relayhistory-pipeline commit `3b3fddd4`.

The feature has three independent controls:

- `global.operatorSessionErase.fenceEnforced` puts the permanent erase fence on
  every ingest, active consumer, and read-API replica.
- `sessions-pipeline.operatorSessionErase.bytes.enabled` lets the ingest edge
  remove the canonical Locker bytes and search projection.
- `sessions-pipeline.operatorSessionErase.api.enabled` and
  `relay-control.sessionErasureApi.enabled` expose the operator endpoint and
  Control handoff. The umbrella requires these two switches, URL, and Secret
  references to agree.

On top of the API, `sessions-pipeline.operatorSessionErase.api.ownerEnabled`
(`SESSION_ERASE_OWNER_API_ENABLED` on the ingest edge) adds the owner-only
erase: a member may delete a session they own (Control reports
`capabilities.session_delete_own`). It requires `api.enabled` and a Sessions
image with the owner erase and its migration `20261211001000`. With the chart's
migrate Job enabled (`worker.migrations.enabled`, the default), deploying such an
image applies that migration, even with the flag off. Installs that disable the
Job (native-consumer installs, which run migrations with their own driver) must
apply it through that driver before turning the flag on; the capability stays
false until it exists. `--stage api-off` clears it together with the API.

All controls default to `false`. A default render is unchanged.

Two rollout paths exist. Without fenced workers, every legacy worker is at zero
(Roll out, step 2A). With fenced workers, a fence-aware `bob-costas`,
`referee` and/or native `session-brief` keeps running beside the erase (step
2B). That needs four more
default-off settings, enabled together with the fence in step 3:
`global.operatorSessionErase.workerTransition.enabled`,
`global.operatorSessionErase.unverifiedOutcome.enabled` (the `erased_unverified`
receipt outcome), `global.operatorSessionErase.compatibleReceiptReaders` and
each worker's `eraseFence.enforced`.

## Prepare

1. Back up PostgreSQL and confirm the Locker bucket settings
   ([Sessions bucket settings](self-hosted-eks.md#sessions-bucket-settings);
   on EKS, `01-preflight.sh` checks all of them):
   - versioning Enabled
     (`aws s3api put-bucket-versioning --bucket <bucket> --versioning-configuration Status=Enabled`);
   - MFA delete off;
   - no lifecycle rule in force that expires objects, noncurrent versions or
     delete markers under the key root;
   - with the fence-aware workers, default encryption none or SSE-S3, not
     `aws:kms`. A bucket from the Terraform examples is SSE-KMS unless
     `sessions_bucket_encryption = "AES256"`. Switching an existing bucket
     changes new objects only: sessions whose objects are already SSE-KMS
     stay refused by the fence-aware erase until rewritten. If a
     customer-managed `kms_key_arn` encrypted them, keep it set and its key
     enabled, not scheduled for deletion, while any SSE-KMS object remains
     (with `null` they use `aws/s3`; nothing to keep)
     ([Sessions bucket settings](self-hosted-eks.md#sessions-bucket-settings),
     [infra#730](https://github.com/AgentWorkforce/infra/issues/730)).

   Record the current image digests and Helm revision.
2. Create a dedicated API secret of at least 32 random characters. Store it in
   a Kubernetes Secret under the key selected by
   `operatorSessionErase.api.secretKey`; never put the value in values or a
   command argument. During rotation, add the old value under
   `previousSecretKey`, deploy the new current value, then remove the previous
   key after all callers have moved.
3. Create dedicated S3 eraser credentials in another Secret. Scope them to the
   same versioned bucket and key root used by ingest. Do not reuse the ingest
   writer credentials. The chart derives bucket, region, endpoint, and key root
   from `ingestEdge`; they cannot be configured a second time.

   On EKS Pod Identity you can instead give the eraser a dedicated IAM role
   (role mode). Set `operatorSessionErase.bytes.aws.roleArn` and
   `operatorSessionErase.bytes.s3Credentials.mode: role`, and leave
   `s3Credentials.existingSecret` empty. The chart then requires
   `ingestEdge.locker.credentials.mode: podIdentity` and an empty
   `ingestEdge.locker.endpoint`. The eraser uses the ingest pod's ambient
   credentials only for STS `GetCallerIdentity` and `AssumeRole` of that role
   (session `96bulls-session-erase`, 900 s), refuses a role equal to the pod's
   own, and never falls back to the writer identity. The role needs:

   ```json
   {"Version": "2012-10-17", "Statement": [
     {"Effect": "Allow", "Action": "s3:ListBucketVersions",
      "Resource": "arn:aws:s3:::<bucket>",
      "Condition": {"StringLike": {"s3:prefix": ["<keyRoot>/*"]}}},
     {"Effect": "Allow", "Action": "s3:DeleteObjectVersion",
      "Resource": "arn:aws:s3:::<bucket>/<keyRoot>/*"},
     {"Effect": "Allow", "Action": "es:ESHttpPost",
      "Resource": "arn:aws:es:<region>:<account>:domain/<domain>/<prefix>-*/_delete_by_query"}
   ]}
   ```

   (the `es:` resource is the delete-by-query endpoint only, so without FGAC
   the role still cannot index or update documents; omit the `s3:` statements
   when only OpenSearch uses the role, and the `es:` statement when only S3
   does or search is PostgreSQL), a trust policy allowing
   `sts:AssumeRole` and `sts:TagSession` from the ingest Pod Identity role, and
   the ingest role needs `sts:AssumeRole` on the eraser role. The recipe's
   `08-session-erase.sh --print-iam-policy` prints all three for an install.
   IRSA is not supported.

   Every delete (with or without the fence-aware workers) writes the summary
   sentinels with a conditional PutObject, so the eraser (role or static key)
   also needs `s3:PutObject` and `s3:GetObject` on
   `arn:aws:s3:::<bucket>/<keyRoot>/*/summary/*.json.enc` and
   `s3:GetBucketVersioning`, `s3:GetLifecycleConfiguration` and
   `s3:GetEncryptionConfiguration` on the bucket. If the bucket's default
   encryption is SSE-KMS with a customer managed key, the sentinel PutObject
   needs `kms:GenerateDataKey` and reads of encrypted objects need
   `kms:Decrypt` on that key (listing and deleting versions need no KMS).
   `kms:ViaService` uses the `.amazonaws.com` suffix in every partition,
   China included:

   ```json
   {"Sid": "UseSessionBucketKmsKey", "Effect": "Allow",
    "Action": ["kms:GenerateDataKey", "kms:Decrypt"],
    "Resource": "arn:aws:kms:<region>:<account>:key/<key id>",
    "Condition": {"StringEquals": {"kms:ViaService": "s3.<region>.amazonaws.com"}}}
   ```

   `--print-iam-policy` and `--print-s3-policy` read the bucket's default
   encryption (`s3api get-bucket-encryption`, read-only) and add this
   statement for a customer managed key, resolving an alias to its key ARN
   with `kms describe-key`. They add nothing for SSE-S3, no default
   encryption, or the AWS managed `aws/s3` key. When the encryption or the
   key can't be read with this login, the policy prints without the
   statement and a note on stderr shows it to add by hand; `update.sh`
   keeps stdout (the policy file) and those notes apart, and
   `update.sh --create-eraser-role` stops before any IAM write rather than
   replace a role's policy while the key is undecided. The key's key
   policy must also allow the eraser those two actions, unless it delegates
   to IAM (the default key policy statement allowing `kms:*` to the account
   root). `08 --check` reports the key and the grant it needs but does not
   read the live IAM policy; `update.sh --check` compares the eraser role
   with the printed policy, so it reports a role without the KMS statement.
   The grant is what erase needs on an SSE-KMS bucket **without** the
   fence-aware workers. With them, `--stage fence` and `--stage bytes` still
   refuse an `aws:kms` bucket (the worker transition's sentinel relies on an
   MD5 ETag, which SSE-KMS objects do not have), and no IAM grant changes
   that ([infra#730](https://github.com/AgentWorkforce/infra/issues/730)).
   `scripts/selfhost/support/erase-fix-v2.sh` diagnoses an installed eraser
   role the same way and offers the same statement.
4. For PostgreSQL search, provision the dedicated
   `bulls96_session_erase_search` login with the supported RDS setup flow:

   ```sh
   PROVISION_ERASE_SEARCH_LOGIN=1 scripts/selfhost/rds-setup.sh post
   ```

   Supply credentials through the script's documented environment/stdin path,
   never argv. Put the resulting URL in a dedicated Secret and reference it via
   `operatorSessionErase.bytes.postgresSearch`. For OpenSearch, instead create
   a dedicated basic-auth user and Secret for
   `operatorSessionErase.bytes.opensearch`; the existing index URL and prefix
   remain the target. That requires fine-grained access control with the
   internal user database enabled. On an IAM (SigV4) domain, use role mode
   above with `operatorSessionErase.bytes.opensearch.auth: sigv4` and an empty
   `opensearch.existingSecret`; the region comes from
   `searchIndexer.search.opensearch.region`. With FGAC on, map the eraser role
   to a role that allows only delete-by-query on the prefix (delete-by-query
   runs its own scrolled search, so search and scroll are needed too).
   OpenSearch checks scroll as a cluster permission, so
   `indices:data/read/scroll*` must also be in `cluster_permissions`. Without it
   a delete that matches nothing passes, but every delete of an indexed session
   fails with `erase_step_failed` at `searchDocuments` (a 403 on
   `indices:data/read/scroll`):

   ```json
   {"cluster_permissions": ["indices:data/write/bulk", "indices:data/read/scroll*"],
    "index_permissions": [{"index_patterns": ["<prefix>-*"],
      "allowed_actions": ["indices:data/write/delete/byquery",
        "indices:data/write/bulk*", "indices:data/write/delete",
        "indices:data/read/search*", "indices:data/read/scroll*",
        "indices:admin/refresh*"]}]}
   ```

   with `backend_roles: ["<eraser role ARN>"]` in its role mapping.
5. Complete the image's migrations before rolling runtime replicas. Ensure
   `ingestEdge.postgres.poolMax` is at least 2.
6. Clear the database conditions under which the erase runtime refuses every
   delete with 503 `unsupported_storage` (RH013 from
   `sessions.ingest_operator_runtime_begin`). On EKS,
   `08-session-erase.sh --stage api` checks them read-only and refuses the API
   stage while any holds, each with its fix:
   - `bulls96_digest_narrative` can log in. It is the optional digest narrative
     writer's login, and that writer has no erase drain protocol yet, so the
     two cannot run together (the chart refuses the erase API with a
     `sessions-pipeline.sessionReadApi.digest.narrative.model` or
     `databaseGuard.repair.digestNarrativeLogin=true`). Current provisioning
     creates it NOLOGIN; an install set up before that has it LOGIN. Fix, as the
     RDS master: `ALTER ROLE bulls96_digest_narrative NOLOGIN;`
   - a live session brief document writer
     (`sessions.session_brief_document_control`). Fix, as the HoopDb migration
     owner: `SELECT sessions.set_session_brief_documents_live(false);`
   - cached narratives in `sessions.daily_digest_narratives` (any row blocks
     its workspace). With the narrative writer off, as the HoopDb migration
     owner: `DELETE FROM sessions.daily_digest_narratives;`
   - a session id used by more than one harness in a workspace: only those
     sessions are refused, until the pipeline ships scoped analysis support.
     `ERASE_ACCEPT_SOURCE_COLLISIONS=yes` lets 08 enable the API for the rest.

## Before activation

Do these checks on the day of the change, before step 3 of Roll out, and keep
the output with the change record. `08-session-erase.sh` does not do them for
you. If one fails or stays unknown, do not go on.

1. **Reconcile Helm values with the live state.** `08` reads these settings from
   the release's Helm values only, so a live edit or an unfinished rollout can
   differ from what it reports: `sessionReadApi.search.clickhouse`,
   `worker.sessionAnalysis`, the search consumer count,
   `ingestEdge.admission.mode`, `ingestEdge.uploadDirect.mode`,
   `relay-control.historyUpload.mode`, `ingestEdge.postgres.poolMax` and
   `ingestEdge.networkPolicy`. Compare the deployed manifest with the cluster:

   ```sh
   helm -n <namespace> get manifest <release> | kubectl -n <namespace> diff -f -
   kubectl -n <namespace> get deploy,statefulset,job,cronjob,networkpolicy
   ```

   `kubectl diff` exits 0 with no output when they match. Explain or revert each
   difference with a reviewed Helm upgrade, then compare again. `kubectl diff`
   does not show objects that exist only in the cluster: account for every
   object in the second list that the manifest does not have.
2. **Confirm that nothing else writes to this database.** `08` sees only the
   objects that carry this release's `app.kubernetes.io/instance` label, in this
   namespace. It can't see another release, namespace or cluster, a pod without
   the label, or a script or person with a database login.
   - List every release, namespace and cluster that can reach the database, and
     compare the database host and name each one uses.
   - As the database admin, list the sessions connected now, and match each one
     to a known pod of this release or a known admin:

     ```sql
     SELECT usename, application_name, client_addr, backend_start, state
     FROM pg_stat_activity WHERE datname = current_database();
     ```

     This shows current connections only. Also account for every login role that
     can write, and for scheduled jobs that are idle now.

   **An unknown writer, or one shared with another release, blocks activation.**
   Stop it or move it to its own database first. Scaling this release's workers
   to zero does not cover it.
3. **OpenSearch role mapping, before the bytes stage (step 4).** This applies
   when the search backend is OpenSearch with fine-grained access control and the
   eraser uses the AWS role (`opensearch.auth: sigv4`). The record that
   `02-opensearch-roles.sh` leaves on the operator's machine and
   `ERASE_OPENSEARCH_ROLE_MAPPED=yes` only state that the mapping was right
   once. Get current evidence from the domain:
   - run `ERASER_ROLE_ARN=<eraser role ARN> bash 02-opensearch-roles.sh --check`,
     which verifies the mapping again without changing OpenSearch; or
   - if the mapping was made another way, have the OpenSearch admin read
     `GET _plugins/_security/api/rolesmapping/<role>` and
     `GET _plugins/_security/api/roles/<role>`. The mapping must name exactly the
     eraser role, and the role must match the one in Prepare, step 4.

   Set `ERASE_OPENSEARCH_ROLE_MAPPED=yes` only with that evidence.
4. **Worker transition (path B).** `08-session-erase.sh --check` never reads the
   database, so it reports the one-time worker transition as `UNKNOWN`. A record
   on the operator's machine is not proof either: a database restore undoes the
   selection and leaves the record. `--stage bytes` and `--stage api` read it from
   the database in a read-only Job and refuse without it. To prove it at any
   time, run `--stage fence` again: with the fence on, it does the same read,
   runs no Helm upgrade if the transition is selected, and asks before it selects
   one. After any database restore, run it before bytes or the API.

5. **Jobs that carry the fence.** Before each forward stage, `08` refuses if a
   Job of this release sets `SESSION_ERASE_FENCE_ENFORCED` on a container or init
   container (`valueFrom` included), or uses `envFrom`, which could set it. It
   can't see these cases, so check them yourself:
   - a command, script or image that sets the variable itself;
   - a `CronJob`, whose next Job does not exist yet
     (`kubectl -n <namespace> get cronjob -o yaml`);
   - a Job without the `app.kubernetes.io/instance` label, or in another
     namespace.

   Any of them with the variable blocks activation until it is removed.

## Roll out

1. Drain any asynchronous ingest admission work and revoke/drain outstanding
   direct-upload grants. Set `ingestEdge.admission.mode=sync`,
   `ingestEdge.uploadDirect.mode=off`, and
   `relay-control.historyUpload.mode=off`. The chart refuses erase fencing
   while either the scanner or Control's grant issuer is enabled because those
   paths have no erase writer-drain protocol.
2. Disable `sessionReadApi.search.clickhouse` and scale every legacy
   `alleyoop` ingest Deployment to zero. The initial eraser supports only the
   managed ingest edge, one managed consumer, and PostgreSQL or OpenSearch
   projections; it cannot erase ClickHouse projections. Set
   `worker.sessionAnalysis.enabled: false` (the chart refuses it while enabled,
   even at zero replicas). `hoopdb-indexer` and every legacy worker other than a
   fenced `bob-costas`, `referee` or `session-brief` must be at zero on both paths. Then choose one
   path:

   A. **Without fenced workers.** Scale every `worker.components.*`
      Deployment to zero. This path is for installs that run no fenced
      worker.

   B. **With fenced workers.** A fence-aware `bob-costas` (extractive:
      `BOB_COSTAS_MODEL` unset, empty, `off` or `extractive`, on an S3 Locker)
      and/or `referee` may stay active. All of these must hold:
      - The ingest edge (`ingestEdge.image`) and every fenced worker run the
        same services image, `<repository>@sha256:<digest>`. The worker image
        is matched as the chart renders it, including the registry and any
        repository override. Both images go through the same resolver, so
        `global.imageRegistry` prefixing never makes the same image differ.
      - `global.operatorSessionErase.fenceCapableWorkerDigests` lists that
        image, and only it. The list is empty until a services image is
        qualified.
      - Neither the worker's `env` nor `worker.extraEnv` sets `SERVICE` or
        `OTEL_SERVICE_NAME`. `LOCKER_PROVIDER` and `PIPELINE_RAW_PROVIDER`
        are absent or the literal `s3` (never `valueFrom`).
      - Deploy relay-control and relay-web versions that accept the
        `erased_unverified` receipt state first. An older relay-control
        answers such a receipt with 502, and an older relay-web rejects it.

      The native model-brief worker (`session-brief`) may also stay active,
      under the same rules and these:
      - `worker.nativeBrief.image` is the ingest edge's image, and
        `global.operatorSessionErase.fenceCapableBriefDigests` lists it. This
        list is separate and empty: an image in `fenceCapableWorkerDigests`
        can predate the brief fence, ignore the setting and write briefs for
        erased sessions.
      - `worker.components.session-brief.eraseFence.enforced: true`, with
        `worker.nativeBrief.push.enabled` and
        `worker.nativeBrief.firstSummary.enabled` false. The canonical-input
        sweep (`worker.nativeBrief.sweepSeconds`) finds new and changed
        sessions. The search consumer never gets `SESSION_BRIEF_ENABLED`: its
        database role cannot write brief wakeups.
      - `worker.nativeBrief.keyPrefix` matches `ingestEdge.keyRoot`, and the
        `worker.locker` bucket, endpoint and region match
        `ingestEdge.locker`.
      - The model key stays in the Secret that
        `worker.nativeBrief.openaiSecret` names.
      - The migrations have given the worker's database role EXECUTE on the
        fence-reader function. Do not grant it SELECT on the fence table.

      On EKS with RDS, `08-session-erase.sh` (`--check` and every stage)
      checks these conditions on the running `session-brief` and ingest edge
      Deployments, and that the worker is ready. It names anything missing
      and otherwise asks for zero replicas. Zero counts only once the
      scale-down is observed and no worker pod is left, terminating ones
      included. The same rule covers the read API, consumer, ingest edge and
      relay-control: only pods of the current revision of a running Deployment
      count. The script needs list access to Deployments, ReplicaSets and pods.

   Note: Helm cannot see S3 bucket versioning, so the chart does not assert
   it; the operator preflight checks Locker bucket versioning at runtime.
3. Finish [Before activation](#before-activation). Then enable the fence. Keep
   both API and byte deletion off.
   - Path A: enable only `global.operatorSessionErase.fenceEnforced`.
   - Path B: in the same upgrade, enable all of these together:
     `global.operatorSessionErase.fenceEnforced`,
     `global.operatorSessionErase.workerTransition.enabled`,
     `global.operatorSessionErase.unverifiedOutcome.enabled`,
     `global.operatorSessionErase.compatibleReceiptReaders: true` (your
     statement that the receipt readers from step 2B are deployed) and
     `worker.components.<name>.eraseFence.enforced=true` for each fenced
     worker. The chart refuses an active fenced worker without each of them.
     The ingest edge then also renders `SESSION_ERASE_WORKER_TRANSITION=1`
     and `SESSION_ERASE_UNVERIFIED_OUTCOME=1`.

   Roll and verify the read API first, then the active consumer, then ingest,
   then the fenced workers (path B). A fenced `session-brief` keeps `/readyz` at
   503 until it has verified that it can read the fence. The `/readyz` of
   `bob-costas` and `referee` covers HoopDb and the migration ledger only, so
   for those two a ready pod does not prove a fence-capable image. Every runtime Deployment must contain
   `SESSION_ERASE_FENCE_ENFORCED=1`; bootstrap and migration Jobs must not.
4. With current evidence of the OpenSearch role mapping where it applies
   (Before activation, item 3), enable
   `operatorSessionErase.bytes.enabled` with each store's eraser identity: the dedicated S3 Secret, or `s3Credentials.mode: role`; the
   PostgreSQL search Secret, the OpenSearch basic-auth Secret, or
   `opensearch.auth: sigv4`; plus `aws.roleArn` when either store uses the
   role. In role mode, confirm the ingest logs
   `{"event":"session_erase_aws_role","outcome":"assumed"}` after the rollout.
   To move a store from its Secret to the role on a running install, disable
   the API and handoff, then byte deletion (Roll back), and enable byte
   deletion again with the new mode. Verify a controlled erase removes the expected Locker
   object versions and search rows while retaining an auditable receipt.
5. Enable the ingest API and Control handoff together. In the umbrella chart,
   set Control's URL to the exact in-cluster ingest Service origin (for example
   `http://<release>-ingest-edge.<namespace>.svc.cluster.local`) and make its
   Secret name/key identical to the ingest API reference. If
   `ingestEdge.networkPolicy.enabled=true`, include an `ingressFrom` peer that
   admits the Control pods; the API Service remains private.
6. Confirm the API refuses unauthenticated calls, a completed erase cannot be
   read through any replica, and no erase credentials appear in rendered
   values, pod arguments, logs, or non-runtime Jobs.
7. Path A only, optional: the `erased_unverified` receipt outcome. Path B
   already enabled it in step 3. First deploy relay-control and relay-web
   versions that accept the `erased_unverified` receipt state. An older
   relay-control answers such a receipt with 502, and an older relay-web
   rejects it. Then set
   `global.operatorSessionErase.compatibleReceiptReaders: true` to state
   that they are deployed, and set
   `global.operatorSessionErase.unverifiedOutcome.enabled: true`. This renders
   `SESSION_ERASE_UNVERIFIED_OUTCOME=1` on the ingest edge. The chart refuses
   `unverifiedOutcome.enabled` without that setting.

## Roll back

Disable the Control handoff and ingest erase API first, then byte deletion.
Keep the fence enforced. Once erase jobs exist, removing fences can resurrect
stale bytes or projections and is not a supported rollback. Before any erase
job exists, a failed upgrade may restore the recorded Helm revision and
database snapshot. After the first erase job or receipt exists, preserve the
erase records and recover only with fence-capable images and values; never
restore a pre-erase snapshot or reuse partially completed work with an older
image.

To roll back the fenced `session-brief` (its image, its fence-reader migration,
or a worker that cannot verify the fence), keep the erase on and:

1. Set `sessions-pipeline.worker.components.session-brief.replicas: 0`, for
   every release and namespace that writes to this database, and wait until no
   brief worker pod is left.
2. Only then change the image or run the fence-reader rollback.
3. Keep the workers at zero until a fence-capable image and the fence-reader
   function are back. Then start one and wait for `/readyz` to pass.

Never set `eraseFence.enforced: false` on a running worker, and never turn the
erase off, to get briefs working again: an unfenced worker writes briefs for
erased sessions. Existing titles and summaries stay while the worker is at zero.
