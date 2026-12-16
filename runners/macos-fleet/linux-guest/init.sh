#!/bin/bash
set -euo pipefail
mount -t proc proc /proc || true
mount -t sysfs sys /sys || true
mount -t devtmpfs dev /dev || true
exec </dev/ttyS0 >/dev/ttyS0 2>&1
stty raw -echo
poweroff_now(){ sync; echo o >/proc/sysrq-trigger; sleep 5; }
trap poweroff_now EXIT
mount -t tmpfs tmpfs /run
mkdir -p /dev/pts /dev/shm
mount -t devpts devpts /dev/pts
mount -t tmpfs tmpfs /dev/shm
modprobe virtio_net || true
ip link set lo up
ip addr add 10.0.2.15/24 dev eth0
ip link set eth0 up
ip route add default via 10.0.2.2
export PATH=/usr/local/cargo/bin:/usr/local/bin:/usr/sbin:/usr/bin:/bin
export RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/home/build/.cargo HOME=/home/build USER=build LOGNAME=build LANG=C.UTF-8
export https_proxy=http://10.0.2.100:3128 http_proxy=http://10.0.2.100:3128
export HTTPS_PROXY=$https_proxy HTTP_PROXY=$http_proxy
printf '127.0.0.1 localhost\n::1 localhost\n' > /etc/hosts
export NO_PROXY=localhost,127.0.0.1,::1
export no_proxy=$NO_PROXY
if grep -qx 'ID=ubuntu' /etc/os-release; then
    pkg-config --modversion gtk4 | grep '^4\.6\.'
    command -v xvfb-run xauth dpkg-deb
fi
cd /runner
test ! -e .fleet-marker
touch .fleet-marker
runuser -u build -- rustc --version
runuser -u build -- ./bin/Runner.Listener --version
curl -fsSI --max-time 12 https://github.com/ >/dev/null
if curl -fsSI --max-time 3 https://example.com/ >/dev/null 2>&1; then exit 2; fi
echo FLEET_READY
IFS= read -r -t 90 job
if [[ $job = PROOF ]];then echo PROOF_CLEAN; exit;fi
[[ $job =~ ^[A-Za-z0-9+/=]+$ ]] || exit 3
runuser -u build -- ./bin/Runner.Listener run --jitconfig "$job" </dev/null >/home/build/runner.log 2>&1
echo FLEET_DONE
