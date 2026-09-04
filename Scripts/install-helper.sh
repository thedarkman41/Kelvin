#!/bin/zsh
# Install Kelvin's fan-control helper. Run it once, with sudo:
#
#   sudo ./Scripts/install-helper.sh
#
# Kelvin itself keeps running as you. Only this small tool is privileged, and
# the only thing it knows how to do is switch fan mode.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
[[ -f "$REPO/Sources/Helper/main.swift" ]] || { echo "not the Kelvin repo: $REPO" >&2; exit 1; }
[[ $EUID == 0 ]] || { echo "run this with sudo" >&2; exit 1; }

DEST=/usr/local/libexec/kelvin-smc-helper
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

# Build on the root volume: the helper has to live somewhere mounted with suid
# honoured, which /Volumes/Faraday is not.
swiftc -O -framework IOKit -o "$BUILD/kelvin-smc-helper" \
  "$REPO/Sources/SMC.swift" "$REPO/Sources/Helper/main.swift"

/usr/bin/xattr -c "$BUILD/kelvin-smc-helper" 2>/dev/null || true
codesign --force --sign - --identifier kelvin-smc-helper "$BUILD/kelvin-smc-helper"

install -d -o root -g wheel -m 755 /usr/local/libexec
install -o root -g wheel -m 4755 "$BUILD/kelvin-smc-helper" "$DEST"
echo "Installed $DEST"

if "$DEST" check; then
  echo "SMC writes work — Max and Auto Max are live in Kelvin."
else
  echo "Helper installed, but the SMC still refused the write." >&2
  exit 1
fi
