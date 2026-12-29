# Production Control migration 0182 checks

The [0181 checks](control-ledger-prod-0181.md) remain available with their
original runner and Job hashes. These two additional profiles compare the
173 checksums at Control `d232213763fcd558fecf32281b9eef3e9288f04d` (0.5.102)
with the inventory at `34a569fa9ef6442494b57c7de16c61c325a21335`. The only
addition is `0182_mcp_chat_callback_timing.sql`.

| Check | Required ledger state | Receipt kind |
| --- | --- | --- |
| Preflight | 173 baseline matches and only 0182 pending | `control-fixed-prod-ledger-0182-v1` |
| Applied | 173 baseline matches and 0182 already applied with the reviewed checksum | `control-fixed-prod-ledger-0182-applied-v1` |

Each check requires zero entries in every other category. A successful
build must have a matching `ledger-receipt.json` with the expected kind,
Job UID, `ok=true`, `probe_stage=complete` and `metadata_revalidated=true`.
The result covers one ledger snapshot only. Verify image identity, schema,
runtime access and application health separately.

## Private caller binding

Keep the caller and reusable workflow under `.github/workflows/`. Pin the
reusable workflow and `tools-ref` to the same reviewed Infra commit.
Keep the existing protected environment, deployment lock and deployment
resource binding. Use the corresponding descriptor under
`environments/<protected-environment>/diagnostics/control-ledger-0182/`.

| Private caller | Infra workflow | Descriptor | Controller entry point in scripts/selfhost |
| --- | --- | --- | --- |
| `prod-control-ledger-0182.yml` | `selfhost-ci-ledger-prod-0182.yml` | `preflight/diagnostic.json` | `ci_ledger_prod_0182.py` |
| `prod-control-ledger-0182-applied.yml` | `selfhost-ci-ledger-prod-0182-applied.yml` | `applied/diagnostic.json` | `ci_ledger_prod_0182_applied.py` |

Use the selected entry point's `pins` command for offline verification and
`descriptor` with the [same private resource flags](control-ledger-prod-0181.md#set-the-target)
to render the matching descriptor. Each fixed bundle has one diagnostic mode.
The shared controller uses the 0181 Job and probe templates with
`scripts/selfhost/ledger-prod-0182/ledger.sql`, a pinned reader image and the
pinned session pooler. It runs one ledger SELECT under a read-only repeatable
read transaction and rolls it back.

Each manual main dispatch requires separate owner authorization and stable
inputs. Confirm no conflicting operation before dispatch. For the applied
check, confirm the upgrade receipt first. An interrupted or failed run
requires inspection of the original build and receipt. Never replay the
Job or migration. Neither check authorizes retries, migrations or promotion.

## Offline validation

The existing 0181 suite covers all four profiles, including the caller guards,
mode and bundle isolation, controller and receipt checks. With PostgreSQL 17
binaries on PATH, exercise the SQL on an isolated disposable cluster too.

```sh
RUN_DISPOSABLE_LEDGER_PG=1 python3 -B scripts/selfhost/tests/test_ledger_prod_0181.py -v
```
