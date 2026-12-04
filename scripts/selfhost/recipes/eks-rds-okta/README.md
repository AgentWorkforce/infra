# Recipe: Agent Relay on an existing EKS cluster with RDS, OpenSearch and Okta

Install, or repair in place, Agent Relay release **2026.11.24** (chart 0.7.91)
on an EKS cluster you already run, with:

- RDS PostgreSQL 16 or later, using a dedicated owner and runtime login per
  service (this recipe creates them, as the RDS master user)
- Amazon OpenSearch, with or without fine-grained access control (FGAC)
- EKS Pod Identity
- an internal or internet-facing ALB with an ACM certificate
- Okta (OIDC) sign-in

The numbered scripts wrap the release's own `configure-rds.sh`,
`eks-alb-ingress.sh` and `diagnose-install.py`. They are fetched from the
`agent-relay-2026.11.24` tag on first use and checksum-verified against
`vendor/SHA256SUMS` before anything runs, so the recipe runs the same files
whatever branch you have checked out. Every script writes what it saw to
`evidence/` with credentials redacted on a best-effort basis (`redact.py`);
treat `evidence/` as confidential (it holds hostnames).

## Check Pod Identity first (read-only, AWS CLI only)

Before install day, the AWS admin can run this without the rest of the recipe:

```sh
bash pod-identity-check.sh <eks-cluster-name> [region] [namespace] [release]
```

It shows whether the Pod Identity agent is available and, for each of the four
ServiceAccounts that need AWS access (`<release>-worker`,
`<release>-session-ingest-api`, `<release>-search-indexer`,
`<release>-session-read`), the IAM role linked to it or MISSING, with the
command to create each missing link. Exit 0 = all linked, 1 = something
missing, 2 = could not list associations. It does not check the roles' S3 and
OpenSearch permissions; `03-install.sh` proves those from inside the cluster.

## People and access

| Who | Why |
|---|---|
| Kubernetes operator (on the cluster's network/VPN) | runs the scripts |
| AWS admin | Pod Identity associations, ACM certificate, maybe a new RDS instance |
| OpenSearch FGAC admin (master role or user) | `02-opensearch-roles.sh` |
| Okta admin | creates the app and assigns the group |
| DNS admin for the app domain | four records to the ALB |

Laptop: `aws` v2, `kubectl`, `helm` 3, `jq`, `openssl`, `curl`, `python3`
3.10+, and outbound access to `ghcr.io` and `raw.githubusercontent.com`
(`01-preflight` checks all of it). Run every script as `bash <script>.sh`
(macOS `/bin/bash` 3.2 works; `sh` and `zsh` don't).

You do not create Postgres roles yourself. `03` asks for the RDS master
password at a hidden prompt, stores it in Secrets Manager
(`agent-relay/rds-admin`), and creates every login.

## Steps

1. **Settings.** `bash autoenv.sh <app domain>` writes `env.sh` from the
   cluster and AWS (asks only the first admin's email); review what it prints.
   Or `cp env.example.sh env.sh` and fill it in. `VALUES` is your filled-in
   values file. No passwords go in `env.sh`.
2. **Look first (read-only).**
   `bash 00-collect.sh`, `bash 01-preflight.sh`, and if the search indexer is
   failing, `bash 04-indexer-triage.sh`.
3. **OpenSearch roles** (only if FGAC is on): `bash 02-opensearch-roles.sh`
   with the OpenSearch admin (`OS_AUTH=basic` for an internal master user).
4. **Install or repair:** `bash 03-install.sh` (about 15 minutes). It backs up
   every install Secret first, creates the database logins, writes the
   Secrets, upgrades the chart and waits for migrations. Rerun after a failure
   with `RDS_ADMIN_SECRET_ARN=<arn> bash 03-install.sh`.
5. **Ingress:** `bash 05-ingress.sh`. Give the four DNS records it prints to
   the DNS admin.
6. **Verify:** `bash 07-verify.sh` until green.
7. **First admin.** Read the one-time setup key, then open
   `https://<DOMAIN>/login`, choose **First-time setup: enter setup key**, and
   set a password (12+ characters). Do this before anyone opens the desktop
   app as that admin.
   ```sh
   kubectl --context "$KUBE_CONTEXT" -n agent-relay get secret agent-relay-secrets \
     -o jsonpath='{.data.selfhost-setup-key}' | base64 -d; echo
   ```
8. **Okta.** The Okta admin creates an OIDC **Web Application** (Authorization
   Code; sign-in redirect `https://<DOMAIN>/login/oidc/callback`; assigned to
   `OKTA_GROUP`). Then `OKTA_MODE=console bash 06-okta.sh` and paste the
   client ID and secret. Then `bash 07-verify.sh --final` and
   `bash 01-preflight.sh --final`.
9. **Okta acceptance (people, in a browser):** "Continue with Okta" appears; a
   group member signs in; someone outside the group is refused.
10. **Users.** With Okta, add people to `OKTA_GROUP`; anyone with an
    `ALLOWED_DOMAIN` email joins as a member. Without Okta, the owner runs
    [`docs/gcp-install/add-user.sh`](../../../../docs/gcp-install/add-user.sh)
    `<DOMAIN> member`, which prints a temporary password.
11. **Desktop.** Install the customer-profile build, click **Continue in
    browser**, sign in. Google/Microsoft buttons instead mean the app can't
    reach the site (VPN, DNS); fix that and reopen it.
12. **Prove it.** Send a message in a desktop session; it shows on the
    dashboard's Sessions page; search finds it within about a minute.
13. **Back up.** Move `$STATE_DIR/backups/<time>-after-03/secrets.json` into
    your secret store and delete the laptop copy. Back up keys from the
    cluster, never from `~/.agent-relay-install`.

Every script exits non-zero when a required check fails. Don't read a green
summary line over a red exit code.

## Decision points (01 prints each)

- **Master-owned tables.** If an older release migrated as the master user,
  01 prints one of: `in-place OK` (carry on), `reset needed` (only after
  confirming nobody has signed in or stored anything:
  `bash 03-install.sh --reset-databases`), or `data present: STOP` (new
  PostgreSQL 16+ instance; never reset over data).
- **PostgreSQL 15:** stop. Create RDS PostgreSQL 17 in the same VPC and subnet
  group, allow 5432 from the cluster, set `RDS_HOST`, run 03.
- **Pod Identity MISSING:** agree the role with the AWS admin, set
  `POD_IDENTITY_ROLES="sa=roleArn,..."`, and 03 creates the associations.
- **FGAC off:** the domain access policy must allow both roles `es:ESHttp*`.
- **Saved passwords missing** (`dedicated-owner HoopDb exists but STATE_DIR
  lacked saved passwords`): an earlier `configure-rds.sh` ran on another
  machine. Run 03 there, copy its `~/.agent-relay-install/passwords/`, or run
  `bash 03b-rekey-logins.sh` and then 03.

## Known failures

| Symptom | Fix |
|---|---|
| indexer `pipeline consumer secret is not JSON` / `malformed-url-or-json` | 03 rewrites the Secret; never re-apply hand-written Secret YAMLs |
| indexer `security_exception` / 403 | 02, then `kubectl rollout restart` the indexer |
| indexer `Unable to locate credentials` / `AccessDenied` | Pod Identity: `POD_IDENTITY_ROLES`, rerun 03 |
| indexer `ETIMEDOUT` to OpenSearch | domain security group must allow 443 from the cluster |
| helm `search.opensearch.url must be a base https origin` | add `https://` to the URL in `VALUES` |
| helm `origin must be a public HTTPS origin` | a leftover `example.com` in `VALUES` |
| relaycast stuck in `Init`, `_engine_migrations does not exist` | `kubectl delete job relaycast-migrate-<hash>`, rerun 03 |
| reset refused: `NOT_OWNER` | rerun 03 without `--reset-databases` |
| dashboard loads, but the desktop app can't reach the server, uploads stay on "Waiting to retry" and web sign-in says "That request failed" | the certificate misses `api.`/`cast.`/`history.`: a parent-zone wildcard (`*.example.com`) does not cover `api.ar.example.com`. Request `DOMAIN` + `*.DOMAIN`, set `CERT_ARN`, rerun 05 (it refuses an uncovered certificate) |
| Okta `no_matching_policy` | leave `OKTA_ISSUER` empty (org issuer) |
| Okta `User is not assigned` | add the person to the group |
| Okta callback error or spinner | relay-control can't reach `*.okta.com` (06 checks this first) |

## Never

- `kubectl apply` of old hand-filled Secret YAMLs.
- The RDS master password in chat, email or `env.sh`; 03 asks for it.
- `--reset-databases` without the data owner's explicit OK.
- Rebuilding `agent-relay-secrets` from `~/.agent-relay-install` to add the
  Okta secret: that folder may not hold the encryption key. 06 patches one key.

## Okta acceptance, secret rotation and turning Okta off

Rerun 06 with the new secret (it stores it and restarts relay-control), have a
real person sign in, then deactivate, test and delete the old secret in the
Okta console. `bash 06-okta.sh --off` removes the whole OIDC block and proves
login-config has no OIDC.

## Tests

`bash tests/offline.sh` runs every script against stub `kubectl`, `aws`,
`helm` and Okta (no cluster, no cloud). CI runs it in `lint.yml`. Run it after
any edit.
