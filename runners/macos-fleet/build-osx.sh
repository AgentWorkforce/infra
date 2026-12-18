#!/bin/bash
set -eo pipefail
export CI=true CARGO_BUILD_JOBS=3
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
if ! command -v rustup >/dev/null; then
  curl -fsSL --retry 3 https://static.rust-lang.org/rustup/dist/aarch64-apple-darwin/rustup-init -o "$HOME/rustup-init"
  echo "63752a1919a3a4793173ec70f8f212621a7ce38ba6a246095984482f4de20f9f  $HOME/rustup-init" | shasum -a 256 -c -
  chmod 700 "$HOME/rustup-init"
  "$HOME/rustup-init" --default-toolchain none -y
fi
rustup toolchain install stable --profile minimal
rustup default stable
cargo build --manifest-path desktop-core/Cargo.toml --locked --lib
echo 'Relay desktop core build passed'
