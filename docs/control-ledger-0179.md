# Staging ledger check after Control 0.5.95

Use only after independent confirmation that the preceding 0.5.95 upgrade completed. The existing Claude Chat callers and tools stay pinned. This separate workflow checks the migration set at Control e0a8676e89118c3322ec019067191f58f318167d against 469e13d8f4d567315dab85c891cb01f089f9edff. Review any change to the candidate before use.

The [fixed observation contract](control-ledger-preflight.md) applies with a new descriptor kind and distinct Job names. The new preflight requires all 170 matching checksums and exactly 0179 pending. Reconciliation accepts either that condition or all 171 applied exactly. It never permits a retry or promotion. Use the same direct TLS and read-only limits, protected staging project and deployment lock. The 0.5.94 driver is unchanged and does not verify the candidate's migration connection.

A separate reviewed enterprise-onboarding caller must pin this workflow and tools to the same landed commit, with an exact descriptor under control-ledger-0179/preflight or control-ledger-0179/reconciliation. Only the authorized operator may dispatch a caller on main with its own exact single-use approval. No apply, database migration, secret change or credential grant is included.
