# Disposable runners on SF and Dogpatch

Use these slots only for trusted code. Each slot serves one repository.
The GitHub App stays in the broker. The controller host holds a dedicated key
for each slot and sends a single-use registration over SSH after guest
readiness. SSH agent forwarding is disabled. The runner receives its
registration on standard input. Nothing on a GitHub Actions command line
contains the key or registration.

| Mac | Job | Guest | Resources |
| --- | --- | --- | --- |
| sf-mini | relay-app arm64 core | Sequoia, Xcode 16.4 | 4 CPUs, 8 GiB |
| dogpatch-mini | cloud promotion core/platform | Ubuntu 24.04 ARM64 | 4 CPUs, 6 GiB |

The controller slot sf-mini connects through the SSH alias sf-mac-mini.
Use that SSH alias for manual checks and sf-mini for controller commands.

The worker fixes the SF key to slot a, label sf-mini-relay, and relay-app.
Dogpatch is fixed to slot cloud, label dogpatch-mini-cloud, and cloud.
Keep restricted fork approval on the public repository. These labels
do not themselves restrict who can submit jobs.

## Storage and cleanup

Tart, pinned runner archives, base disks, and clones live under
/Volumes/T7/RelayWork/$USER/ci-vm on each host. A missing drive or less
than 100 GiB free prevents startup. A process lock prevents overlapping
jobs. The only mount into the guest is a read-only input directory with
the verified runner archive. For local build tests it also contains a
git archive of tracked files. There is no checkout, home, or credential
mount. Clipboard, audio and USB passthrough are disabled. The VM launcher requires the
pinned Softnet helper and refuses to fall back to shared NAT. Host gateway,
private IPv4, link-local and tailnet destinations are blocked. Verify
network policy on each host before enabling automatic routes.
Do not enable untrusted pull requests, signing or releases.

Each VM handles one job. Normal exit, errors and catchable termination
signals stop and delete the clone and remove its staged inputs. On power
loss or a forced kill, the next invocation repeats cleanup before boot.
Failure to delete a previous clone blocks registration. The clean
base, tool image and pinned downloads are deliberately retained. No
previous workspace or dependency tree is copied to the next VM.

## Provisioning and checks

1. On macOS 26+ download Softnet 0.26.0 from the upstream release into
   isolation/ beside install-isolation.sh. Verify the tarball SHA-256
   `8469759f9cdfaaba52a150b629877985129308461702bc074c3ad7727837db82`
   before extracting. With local administrator approval run install-isolation.sh
   as the operator. It checks the executable hash, creates the relayci_net
   group and installs a root-owned mode 4750 helper restricted to that group.
   Softnet can adjust the host DHCP lease time. Reconnect after installation.
   Run setup-vm.sh on each mini as its operator with Homebrew Python 3.11+
   and a mounted external drive. It verifies the pinned Tart and runner
   downloads. Keep vm-job.py and test-vm-cleanup.sh together under
   ~/.local/share/relay-ci-1215. Only Dogpatch needs the template step.
   Run /opt/homebrew/bin/python3 vm-job.py template once there. This
   installs the compiler and unzip on a clean Ubuntu clone before any
   source or credentials have entered it.
2. Run test-vm-cleanup.sh on an idle slot. It terminates a marked test VM,
   verifies removal, boots a fresh VM and checks that the marker is gone.
   From the matching clean checkout the local proof is
   `git archive --format=tar.gz HEAD | ssh HOST '/opt/homebrew/bin/python3 ~/.local/share/relay-ci-1215/vm-job.py build'`.
3. With owner approval, first rotate only SF_RELAY_SHA256 and
   DOGPATCH_CLOUD_SHA256 in the broker, retaining MACHINE_KEYS. Stop
   routing new jobs to the legacy labels and wait for all queued and
   running jobs to finish. Remove the old idle registrations in GitHub
   and confirm the old listeners have exited before running
   retire-host-slot.sh on each machine. Store
   each matching operator key in ~/.local/share/relay-ci/HOST.auth
   with mode 0400. Never run the old enrollment scripts for a VM slot.
4. Run the Linux controller below. The launchd installers are an
   alternative for a Mac controller. Never run both for the same slot.
5. Disable CI_MINI_ROUTE_ENABLED before draining Cloud. To drain SF,
   stop the reporter timer and wait at least 120 seconds after its last
   successful publication. Verify that the corresponding GitHub runner
   has no assigned or queued work. Stop that controller before moving it.
   If the SSH connection disappeared, check the remote job lock before
   running vm-job.py clean. Leave a busy lock alone.

## Linux controller

Use a dedicated operator account with Python 3.11+, systemd 254+ user
services, GitHub CLI and noninteractive SSH to both minis. Verify the
host keys before starting. The SSH client must work without agent forwarding
or a desktop login. Confirm that loginctl shows Linger=yes for the account.
GitHub CLI runs under the same user for SF capacity and offline cleanup.

From this directory, after provisioning the two slot files above and
draining any previous controller, install the code and units:

```sh
state="$HOME/.local/share/relay-ci"
units="$HOME/.config/systemd/user"
install -d -m 700 "$state"
mkdir -p "$units"
install -m 700 vm-controller.py report-idle.sh sf-ready.py clean-offline.py "$state/"
install -m 644 systemd/relay-ci-* "$units/"
systemctl --user daemon-reload
systemctl --user enable --now relay-ci-vm@dogpatch-mini.service
systemctl --user enable --now relay-ci-vm@sf-mini.service
systemctl --user enable --now relay-ci-idle.timer
```

For SF, run `./report-idle.sh` without arguments first. This only reads
status. The reporter requires exactly one online SF registration, idle
and matching the controller's minted name and active lock. It uses the
controller's existing SSH path to check the host lock, disposable clone,
runner-only input directory, normal memory pressure, at least 3 GiB
reclaimable while warm, 100 GiB free on T7, and a five-minute load no
higher than 1.5 times the CPU count. These warm checks do not replace the
launcher's cold-start checks. Missing information withholds capacity.
If the reporter itself stops, allow 120 seconds for its last signal to
expire. Keep the app's mini routing disabled during controller handoff.

Verify the name in each HOST.state file against the online GitHub runner.
Check the timer with `systemctl --user list-timers relay-ci-idle.timer`.
Use `systemctl --user disable --now relay-ci-vm@HOST.service` for a drained
slot. A normal job exit also restarts its controller, creating a clean
VM and a new registration. A controller outage can interrupt an active job.
Already assigned jobs do not move automatically. Verify a real job and a
new registration on each label before widening routing.

An interrupted idle VM can leave an offline registration. The operator
reporter uses --publish --prune to remove older IDs only when the controller's
current runner is the sole online match for its prefix and label. It checks
the old ID again and skips busy or online registrations. Run clean-offline.py
without arguments to preview candidates.


## Cloud status

Only SF uses the operator heartbeat variable. Cloud asks the broker for
GET /idle/cloud using a dedicated read capability. Provision its SHA-256
digest as CLOUD_IDLE_READ_SHA256 and the matching Cloud Actions secret as
DOGPATCH_IDLE_READ. Rotate them together with routing disabled. This key
cannot mint runners. The broker restricts the temporary installation token
to Cloud with administration read and returns only idle or unavailable.
The operator still uses gh to prune offline runner registrations.
