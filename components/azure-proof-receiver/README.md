# Azure proof lease receiver (review candidate)

Use Linux and Node 24 with the staged canonical envelope module. The receiver needs no Kubernetes client, kubeconfig, projected service-account token or cloud management identity. The deployment and the application's SAS socket provider are separate work. Pipeline/Builder owns shared env, Locker and S2c.

## Pod contract

Proposed deployment: one receiver process per proof pod, non-root, with a read-only root filesystem, capabilities dropped, no privilege escalation or service-account token. Set the Pod UID from the downward API. Supply nonsecret profile fields as fixed arguments. Use two separate memory-backed emptyDir mounts. At startup the control directory must belong to the receiver UID with mode 0700 and must be mounted only into the receiver. The lease directory must also belong to the receiver with mode 0750; assign a shared group (including the socket's group) to the receiver and the consuming workload and mount it read-only into that workload. Verify actual ownership and mount modes in the proof pod. Require disabled swap, core dumps, heap diagnostics and secret-bearing logs. The receiver requires Linux tmpfs for both directories. Only socket inodes are created; lease values and private keys live in process memory. Garbage collection does not guarantee immediate byte-level erasure.

    node receiver.mjs serve CONTROL_DIR LEASE_DIR POD_UID SUBSCRIPTION ACCOUNT CONTAINER PERMISSIONS MAX_MINUTES

Use a separate authenticated controller restricted to the intended proof cluster, namespace and receiver container. It must check pod UID, workload and image digest before each handoff. Pod exec access conveys delivery authority: limit and audit it. A public encryption key alone does not authenticate the issuer. The controller must verify the issuer response and exact profile, including that the signature was issued for the intended account/container. The receiver validates the encrypted scope metadata and SAS fields locally; only Azure can validate the SAS signature/resource binding.

## Handoff and renewal

Send each JSON control frame on stdin to `node receiver.mjs submit CONTROL_DIR` through authenticated exec without a TTY. The controller keeps envelope data in memory and disables request-body/stream recording. The helper emits only a public challenge or a boolean acknowledgment.

1. Send `{op:"prepare",uid}`. Bind the returned one-time public key to the verified pod UID. Only one challenge may be outstanding. It times out after five minutes.
2. Request an exact-container user-delegation SAS encrypted to that key. Supply the issuer-assigned request ID with `{op:"bind",uid,publicKey,requestId}`. Deliver `{op:"deliver",uid,publicKey,requestId,envelope}`. The envelope and plaintext shape match the reviewed broker's Azure implementation. A decryption or validation failure consumes this challenge. No failed request installs a lease.
3. The workload reads `GET /lease` on `LEASE_DIR/lease.sock`. Success yields `{sas,expiresAt}`; missing or expired leases are refused. Wire this to the object's renewable SAS provider and convert expiresAt to a Date. Never log the URL, token or response. Keep the original storage namespace fixed for the pod's lifetime.
4. The controller renews before the adapter's five-minute refresh window. Prepare/bind/deliver a new one-time envelope; a valid later expiration atomically replaces the lease. On refresh failure the previous lease remains usable only to its expiry. Gate new work against remaining lifetime. After receiver death, handle socket errors as unavailable. Re-establish the pod identity and obtain a new lease after restart. Do not add any account-key fallback or expose a download URL.

Qualify exact signed operations at Azure before enabling any consumer. Built-in issuer permission sets exclude deletion. No presigning, erase or history support is claimed. Retain current chart refusals.

## Offline check

Root supplies the unmodified file `src/broker/envelope.ts` from `AgentWorkforce/layered-agents@346b1fe834210004e299782577dba7e997889e83`. From this component directory, run `node stage.mjs /path/to/verified-input/envelope.ts /path/to/new-stage`, then `node --test /path/to/new-stage/receiver.test.mjs` on Node 24. Staging hashes the exact bytes it writes, rejects a missing or mismatched input, and requires a new output directory. The expected SHA-256 is `5464ef5920743b3c02b31152cbe7ed44e2f3963d9c3758f7db603fe0f1367d6f`. For the private image copy only the staged receiver.mjs and envelope.ts together under /app. This build step requires no registry login or network access. The integration test uses synthetic markers and /dev/shm, starts real receiver and helper processes, rotates leases, waits for expiry, kills and restarts the daemon, and checks replay refusal and cold recovery. It inspects the dedicated tmpfs directories and captured receiver/helper output. Kubernetes stream audit settings, node swap/core policy, registry/image provenance, container UID isolation, controller behavior and actual workload renewal remain cluster proof items.

## Reproducible OCI recipe

`Dockerfile` copies only the staged receiver and hash-pinned canonical envelope. Supply the new stage directory as the build context and this recipe with `docker build --platform linux/amd64 -f /reviewed/path/Dockerfile /private/new-stage`. No package install, cloud login, build secret or application dependency is needed. Do not build from a directory containing credentials. This recipe does not publish an image.

The public Node 24 bookworm-slim multi-platform index is pinned to `sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530`; its linux/amd64 child is `sha256:e0e989b967dacc279681ed81774b2ce9eeebbb0efb8e0c427573235bebf1eda1` (Docker Hub public metadata checked 2026-11-29). The image runs UID/GID 10001, copies source root-owned/read-only and contains no credential material. Runtime deployment must enforce the Pod contract above, tmpfs ownership, no swap/core/diagnostics, read-only root, dropped capabilities and no privilege escalation. Pin and review the resulting application image digest before deployment. Recipe review and offline tests do not establish registry provenance or a successful image build.

The adjacent [Root proof controller](../azure-proof-controller/README.md) implements direct Root user-delegation issuance and authenticated handoff. This is an operator proof path, separate from customer Relay broker activation.
