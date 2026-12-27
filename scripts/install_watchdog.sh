#!/bin/sh
# Install (or remove) the always-on cowcat.ai watchdog LaunchAgent.
#
#   scripts/install_watchdog.sh            install + start the agent
#   scripts/install_watchdog.sh --print    print the plist, change nothing
#   scripts/install_watchdog.sh --uninstall  stop + remove the agent
#
# The agent runs scripts/watchdog.py (copied to ~/Library/Logs/cowcat.ai/) with
# COWCAT_WATCH_HOURS=0 and KeepAlive. Note what that means: the watchdog
# restarts cowcat.ai whenever the app is not running, so an enabled agent
# keeps the app open and relaunches it after you quit it. Install it only if
# you want cowcat.ai to run permanently (e.g. as a LAN model host).
set -eu

REPO="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$REPO/scripts/watchdog.py"
LOG_DIR="$HOME/Library/Logs/cowcat.ai"
AGENT_DIR="$HOME/Library/LaunchAgents"
PLIST="$AGENT_DIR/ai.cowcat.watchdog.plist"
LABEL="ai.cowcat.watchdog"
PY="/usr/bin/python3"
[ -x "$PY" ] || PY="$(command -v python3)"

render_plist() {
    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$PY</string>
        <string>$LOG_DIR/watchdog.py</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>COWCAT_WATCH_HOURS</key>
        <string>0</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/watchdog-agent.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/watchdog-agent.log</string>
</dict>
</plist>
EOF
}

case "${1:-}" in
    --print)
        render_plist
        exit 0
        ;;
    --uninstall)
        launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
        rm -f "$PLIST"
        echo "removed $PLIST"
        exit 0
        ;;
    "")
        ;;
    *)
        echo "usage: $0 [--print|--uninstall]" >&2
        exit 2
        ;;
esac

mkdir -p "$LOG_DIR" "$AGENT_DIR"
cp "$SRC" "$LOG_DIR/watchdog.py"
chmod 755 "$LOG_DIR/watchdog.py"
render_plist > "$PLIST"
plutil -lint "$PLIST" >/dev/null
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $PLIST (label $LABEL)"
echo "note: this keeps cowcat.ai running; remove with: $0 --uninstall"
