#!/bin/bash
set -eo pipefail
version=node-v20.20.2-linux-arm64
curl --retry 3 -fsSL "https://nodejs.org/dist/v20.20.2/$version.tar.xz" -o "$HOME/node.tar.xz"
echo "73093db209e4e9e09dd7d15a47aeaab1b74833830df03efa5f942a1122c5fa71  $HOME/node.tar.xz" | sha256sum -c -
tar -xJf "$HOME/node.tar.xz" -C "$HOME"
export PATH="$HOME/$version/bin:$PATH" CI=true
node -v
npm ci --no-audit --no-fund
npm run -w @cloud/core build
test -d packages/platform/dist && test -d packages/core/dist
echo 'Cloud core/platform build passed'
