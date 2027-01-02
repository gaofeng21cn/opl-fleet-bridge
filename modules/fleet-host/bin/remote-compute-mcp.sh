#!/bin/sh
set -eu
SCRIPT_PATH="$0"
while [ -L "$SCRIPT_PATH" ]; do
  LINK_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
  LINK_TARGET="$(readlink "$SCRIPT_PATH")"
  case "$LINK_TARGET" in /*) SCRIPT_PATH="$LINK_TARGET" ;; *) SCRIPT_PATH="$LINK_DIR/$LINK_TARGET" ;; esac
done
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
REPO_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
USER_HOME="${OPL_USER_HOME:-${HOME:-}}"
export PATH="${USER_HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

STATE_DIR="${OPL_BRIDGE_STATE_DIR:-/tmp/opl-gemini-companion}"
if [ "${OPL_DISABLE_NATIVE_MCP_STDIO:-0}" != "1" ] && [ "${OPL_DAEMON_MODE:-auto}" != "off" ] && [ -f "$STATE_DIR/daemon.token" ]; then
  for BIN in "${OPL_HOST_EXEC_BIN:-}" "$SCRIPT_DIR/../../../Helpers/opl-host-exec" "$REPO_DIR/../../native/fleet-core/target/release/opl-host-exec"; do
    if [ -n "$BIN" ] && [ -x "$BIN" ] && [ "$(head -c 2 "$BIN" 2>/dev/null || true)" != "#!" ]; then
      exec "$BIN" --mcp-stdio remote
    fi
  done
fi
. "$SCRIPT_DIR/lib-node.sh"
opl_resolve_node || { echo "[opl-remote-compute] Error: Node.js >= 22.18 not found." >&2; exit 127; }
if [ -n "$OPL_NODE_TS_FLAGS" ]; then exec "$OPL_NODE_BIN" "$OPL_NODE_TS_FLAGS" "$REPO_DIR/src/remote-compute-mcp.ts"; fi
exec "$OPL_NODE_BIN" "$REPO_DIR/src/remote-compute-mcp.ts"
