#!/bin/bash
# Non-root setup on the Mac. Only one managed base in this dedicated Tart home.
set -euo pipefail
cd "$(dirname "$0")"
export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
case "$(scutil --get LocalHostName)" in
  SF-Mac-Mini)
    image=macos-sequoia-xcode@sha256:d25b1ba480166790c90326c33f9add68c745f38bad443db0bf803ddb50931f72
    os=osx
    sha=663c02b9a236af59c56083952e19e0e8a92db6118f6dd6bb57f65bb40085d1a0 ;;
  dogpatch-mini)
    image=ubuntu@sha256:a7d48cd6b781947ca17d11c32e8477ef9bc1ac2ada166683b6542583177ebd47
    os=linux
    sha=e129f0ffb318df105d5bfe077981e1e064fda500be5e9f115574f490d0e21429 ;;
  *) exit 64 ;;
esac
[ "$(id -u)" != 0 ]
python3 -c 'import sys; assert sys.version_info >= (3,11)'
mount | grep -Fq ' on /Volumes/T7 ('
base="/Volumes/T7/RelayWork/$USER/ci-vm"
umask 077
mkdir -p "$base"
[ "$(cd "$base" && pwd -P)" = "$base" ]
export TART_HOME="$base/tart-home" TMPDIR="$base/tmp" TART_NO_AUTO_PRUNE=1
mkdir -p "$TART_HOME" "$TMPDIR" "$base/bin" "$HOME/.local/share/relay-ci-1215"
install -m 700 vm-job.py test-vm-cleanup.sh "$HOME/.local/share/relay-ci-1215/"
install -m 600 build-linux.sh build-osx.sh "$base/"
cd "$base"
download() {
  if ! [ -f "$1" ]; then
    curl -fsSL --retry 3 "$2" -o "$1.part"
    echo "$3  $1.part" | shasum -a 256 -c -
    mv "$1.part" "$1"
  fi
  echo "$3  $1" | shasum -a 256 -c -
}
download tart.tar.gz https://github.com/openai/tart/releases/download/2.43.0/tart.tar.gz \
  5816bc7d7c292bea1255a0f6a394d3765b07fe776ed899cf8e8de4459a2c1411
tar -xzf tart.tar.gz
codesign --verify --deep --strict tart.app
ln -sf ../tart.app/Contents/MacOS/tart bin/tart
file=actions-runner-$os-arm64-2.339.0.tar.gz
download "$file" "https://github.com/actions/runner/releases/download/v2.339.0/$file" "$sha"
if ! [ -d "$TART_HOME/vms/fleet-base" ]; then
  bin/tart clone "ghcr.io/cirruslabs/$image" fleet-base
fi
bin/tart list
