#!/bin/sh
set -eu

LABEL="com.opl.agent-daemon"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
DAEMON_SCRIPT="$REPO_DIR/bin/agent-daemon.sh"
STATE_DIR="${OPL_BRIDGE_STATE_DIR:-/tmp/opl-gemini-companion}"
PLIST_DIR="${HOME}/Library/LaunchAgents"
PLIST_PATH="${PLIST_DIR}/${LABEL}.plist"
UID_NUM="$(id -u)"
CMD="${1:-install}"

install_agent() {
  mkdir -p "$PLIST_DIR" "$STATE_DIR"
  ALLOWED_XML=""
  if [ -n "${OPL_DAEMON_ALLOWED_ROOTS:-}" ]; then
    ALLOWED_XML="    <key>OPL_DAEMON_ALLOWED_ROOTS</key>
    <string>${OPL_DAEMON_ALLOWED_ROOTS}</string>"
  fi

  cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string>
    <string>${DAEMON_SCRIPT}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>${HOME}</string>
    <key>OPL_USER_HOME</key>
    <string>${HOME}</string>
    <key>OPL_BRIDGE_STATE_DIR</key>
    <string>${STATE_DIR}</string>
    <key>PATH</key>
    <string>${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
${ALLOWED_XML}
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${STATE_DIR}/daemon.out.log</string>
  <key>StandardErrorPath</key>
  <string>${STATE_DIR}/daemon.err.log</string>
</dict>
</plist>
EOF

  launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
  launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH"
  launchctl kickstart -k "gui/${UID_NUM}/${LABEL}"
  echo "[opl-agent-daemon] Installed and started LaunchAgent: ${PLIST_PATH}"
  echo "[opl-agent-daemon] Logs: ${STATE_DIR}/daemon.err.log"
}

uninstall_agent() {
  launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  echo "[opl-agent-daemon] Uninstalled LaunchAgent: ${LABEL}"
}

status_agent() {
  if launchctl print "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1; then
    echo "[opl-agent-daemon] LaunchAgent ${LABEL}: LOADED"
  else
    echo "[opl-agent-daemon] LaunchAgent ${LABEL}: NOT LOADED"
  fi
  if [ -f "${STATE_DIR}/daemon.json" ]; then
    echo "[opl-agent-daemon] Active metadata (${STATE_DIR}/daemon.json):"
    cat "${STATE_DIR}/daemon.json"
    echo ""
  else
    echo "[opl-agent-daemon] No active daemon.json in ${STATE_DIR}"
  fi
}

case "$CMD" in
  install|restart)
    install_agent
    ;;
  uninstall)
    uninstall_agent
    ;;
  status)
    status_agent
    ;;
  *)
    echo "Usage: $0 [install|restart|status|uninstall]" >&2
    exit 1
    ;;
esac
