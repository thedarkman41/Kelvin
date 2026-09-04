#!/bin/zsh
# Build Kelvin.app into build/. Ad-hoc signed with a stable identifier.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
[[ -f "$REPO/Sources/KelvinApp.swift" ]] || { echo "not the Kelvin repo: $REPO" >&2; exit 1; }

APP="$REPO/build/Kelvin.app"
BIN="$APP/Contents/MacOS"

# Version: the marketing version comes from VERSION (bump it by hand); the
# build number is the git commit count and the short hash is stamped alongside
# so a log line or crash report names the exact build. Outside a git checkout
# both fall back harmlessly.
VERSION="$(tr -d '[:space:]' < "$REPO/VERSION" 2>/dev/null || echo 0.0)"
BUILD_NUM="$(git -C "$REPO" rev-list --count HEAD 2>/dev/null || echo 0)"
COMMIT="$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo none)"
if [[ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ]]; then COMMIT="$COMMIT-dirty"; fi

rm -rf "$APP"
mkdir -p "$BIN" "$APP/Contents/Resources"

swiftc -O -parse-as-library \
  -framework IOKit \
  -o "$BIN/Kelvin" \
  "$REPO/Sources/"*.swift

# Optional artwork: drop fan.png (or any image) in Resources/ and it is used
# in place of the drawn fan badge.
if [[ -d "$REPO/Resources" ]]; then
  cp -R "$REPO/Resources/." "$APP/Contents/Resources/"
fi

# The fan-control helper ships inside the bundle. Kelvin copies it to
# /usr/local/libexec after one administrator prompt; see Sources/Helper.
mkdir -p "$APP/Contents/Helpers"
swiftc -O -framework IOKit \
  -o "$APP/Contents/Helpers/kelvin-smc-helper" \
  "$REPO/Sources/SMC.swift" "$REPO/Sources/Helper/main.swift"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Kelvin</string>
    <key>CFBundleIdentifier</key><string>com.darkstar.Kelvin</string>
    <key>CFBundleName</key><string>Kelvin</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUM</string>
    <key>KelvinGitCommit</key><string>$COMMIT</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

# The file-provider volume stamps com.apple.FinderInfo xattrs that break
# codesign; strip before AND after signing. Use /usr/bin/xattr explicitly —
# conda's Python xattr shadows it on PATH and lacks -r.
# The volume re-stamps FinderInfo between the clear and the sign, so retry.
sign() {   # nested binaries must be signed before the bundle that contains them
  local target="$1" ident="$2" attempt
  for attempt in 1 2 3 4 5; do
    /usr/bin/xattr -cr "$target"
    if codesign --force --sign - --identifier "$ident" "$target" 2>/dev/null; then return 0; fi
  done
  echo "codesign kept failing on $target" >&2
  codesign --force --sign - --identifier "$ident" "$target"   # show the real error
  exit 1
}

sign "$APP/Contents/Helpers/kelvin-smc-helper" kelvin-smc-helper
sign "$APP" Kelvin
/usr/bin/xattr -cr "$APP" 2>/dev/null || true

echo "Built: $APP (Kelvin $VERSION build $BUILD_NUM, $COMMIT)"
