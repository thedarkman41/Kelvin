#!/bin/zsh
# Install (or remove) the per-user launch agent that starts Kelvin at login
# with Caffeinator already on.
#
#   ./Scripts/install-agent.sh              install and start it now
#   ./Scripts/install-agent.sh --uninstall  remove it
#
# No sudo: this is a gui/$UID agent in your own LaunchAgents folder. If you also
# ticked "Start Kelvin at Login" in the ⋯ menu, untick it — the agent covers the
# same job, and Kelvin's own guard would quit the second copy anyway.
#
# Quitting Kelvin from the popover does not end the process: it goes dormant,
# leaving a dimmed cup in the menu bar to bring it back. So there is no stub app
# and no KeepAlive here.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
[[ -f "$REPO/Sources/KelvinApp.swift" ]] || { echo "not the Kelvin repo: $REPO" >&2; exit 1; }

LABEL=com.darkstar.Kelvin
LAUNCHER_LABEL=com.darkstar.KelvinLauncher   # retired; removed if present
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LAUNCHER_PLIST="$HOME/Library/LaunchAgents/$LAUNCHER_LABEL.plist"
DOMAIN="gui/$(id -u)"

if [[ "${1:-}" == "--uninstall" ]]; then
  for label in "$LABEL" "$LAUNCHER_LABEL"; do
    launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
  done
  rm -f "$PLIST" "$LAUNCHER_PLIST"
  echo "Removed $PLIST"
  echo "Removed $LAUNCHER_PLIST"
  exit 0
fi

# Prefer an installed copy; fall back to the one in build/.
if [[ -x "/Applications/Kelvin.app/Contents/MacOS/Kelvin" ]]; then
  APP="/Applications/Kelvin.app"
else
  APP="$REPO/build/Kelvin.app"
fi
BIN="$APP/Contents/MacOS/Kelvin"
[[ -x "$BIN" ]] || { echo "no built app — run ./Scripts/build-app.sh first" >&2; exit 1; }

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN</string>
        <string>--caffeinate</string>
    </array>
    <key>RunAtLoad</key><true/>
    <!-- No KeepAlive: quitting Kelvin from the popover should keep it quit
         until the next login. -->
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>StandardOutPath</key><string>/tmp/kelvin-agent.log</string>
    <key>StandardErrorPath</key><string>/tmp/kelvin-agent.log</string>
</dict>
</plist>
EOF

for label in "$LABEL" "$LAUNCHER_LABEL"; do
  launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
done
rm -f "$LAUNCHER_PLIST"
launchctl bootstrap "$DOMAIN" "$PLIST"
launchctl kickstart -k "$DOMAIN/$LABEL"

echo "Installed $PLIST"
echo "  app:   $BIN"
echo "  flags: --caffeinate (Caffeinator on at login)"
launchctl print "$DOMAIN/$LABEL" | awk '/state = |program = /{print "  " $0}'
