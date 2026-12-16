# Single-use Linux CI on linuyc

One KVM guest serves an unsigned check at a time. The build machine runs the controller under the operator's user systemd instance. It uses a separate broker key per repository, held outside the guest. No GitHub App credentials, host checkout, Docker socket or home directory enter the VM. The guest receives a single-use runner registration over its serial input after readiness. QEMU uses a read-only base and a temporary overlay, with its temporary files on tmpfs. The host container is removed after each run. The guest has restricted networking through an HTTPS proxy. It cannot be used as a general purpose build host.

## Requesting a check

Re-run the exact Actions run with GitHub's Re-run all jobs button. The timer checks these public runs every five minutes without GitHub credentials. The run ID, workflow path, trigger, repository, branch, workflow commit and single job label must match pickup.py. A branch deletion or replacement requires a new reviewed mapping. The runner label alone cannot enforce who GitHub assigns to a job. Keep external contribution approvals enabled. Use hosted CI for pull requests, signing, deployment, private dependencies, release gates and publishing.

| Repository | Label | Source and check | Run |
| --- | --- | --- | --- |
| relay | linuyc-relay-core | Current public main, locked relay-node build | 49832286954 |
| infra | linuyc-infra | Current public main, shell syntax, launchd template and broker syntax | 49832396247 |
| relay-app | linuyc-relay | Pinned 53df3bd, unsigned Linux desktop probe | 49831023170 |

This is supplementary CI. Existing hosted jobs do not migrate. The Linux slot has 8 virtual CPUs and 12 GiB of guest memory. Docker limits the VM plus temporary disk and process overhead to 30 GiB. Startup requires 32 GiB of available memory, 200 GiB of free space and 64 GiB of unallocated Btrfs space.

## Installation and verification

Use a Linux x86-64 host with Docker, KVM, systemd, Btrfs and Python 3. Install the parent vm-controller.py in ~/.local/share/relay-ci and the files in this directory under its linux-guest subdirectory. Install fleet-storage under ~/.local/bin. Install the user units in ~/.config/systemd/user. Keep the directory private.

Provision the operator files linuyc.auth, linuyc-core.auth and linuyc-infra.auth in ~/.local/share/relay-ci with mode 0600. Use distinct random keys and place only their SHA-256 digests in the worker bindings LINUYC_RELAY_SHA256, LINUYC_CORE_SHA256 and LINUYC_INFRA_SHA256 under explicit operator approval. No trailing newline in the key or digest. Run prepare on the host, then proof on an idle slot. It boots twice and checks that guest state does not persist. Enable relay-ci-pickup.timer after the test. Check the journal of relay-ci-linux@REPO.service and the matching .state file. The timer only wakes a guest when a known check is queued. Do not enable the individual VM units at startup.

## Relay App snapshots

The relay-app service uses the separate Ubuntu 22.04 GTK 4.6 image.
The relay and infra services still run the original Debian guest. Build
both with prepare. The Ubuntu image inherits the pinned runner, Rust
toolchain, kernel and modules from the first guest. No package manager
access is needed during the job. The guest checks GTK and the display
tools on boot. Loopback traffic stays inside the VM.

A trusted snapshot dispatcher can request the same single-use service
with systemctl --user start relay-ci-linux@relay-app.service. The slot
lock and resource gates still apply. Keep automatic routing off until
the Relay App workflow review and clean-boot checks pass. Inventory
lookups run on the dispatcher. No additional broker credentials are
required. Never use this guest for forks, releases or publishing.
