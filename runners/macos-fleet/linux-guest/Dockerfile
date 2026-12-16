FROM rust@sha256:82150a52ec202c1b14d7817e14516c392bb7f5cfebd88f1ed531cb37ebd39922 AS guest
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends linux-image-cloud-amd64 initramfs-tools iproute2 libicu72 liblttng-ust1 libkrb5-3 libssl3 zstd && rm -rf /var/lib/apt/lists/* && update-initramfs -u -k all
RUN mkdir /runner && curl -fsSL --retry 3 https://github.com/actions/runner/releases/download/v2.339.1/actions-runner-linux-x64-2.339.1.tar.gz -o /tmp/runner.tgz && echo '54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f  /tmp/runner.tgz' | sha256sum -c - && tar -xzf /tmp/runner.tgz -C /runner && rm /tmp/runner.tgz && useradd -m -u 10001 build && chown -R build:build /runner
FROM debian:bookworm-slim AS host
RUN apt-get update -qq && apt-get install -y --no-install-recommends qemu-system-x86 qemu-utils e2fsprogs python3 ca-certificates && rm -rf /var/lib/apt/lists/*
FROM host AS fs
COPY --from=guest / /guest/
COPY init.sh /guest/fleet-init
RUN chmod 755 /guest/fleet-init && cp /guest/boot/vmlinuz-* /kernel && cp /guest/boot/initrd.img-* /initrd && truncate -s 24G /root.raw && mkfs.ext4 -q -F -d /guest /root.raw && qemu-img convert -f raw -O qcow2 /root.raw /root.qcow2
FROM host
COPY --from=fs /kernel /initrd /root.qcow2 /
COPY relay-proxy /usr/local/bin/relay-proxy
RUN chmod 755 /usr/local/bin/relay-proxy
USER 10001
