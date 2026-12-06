#!/bin/sh
set -eu

SCRIPT_PATH="$0"
while [ -L "$SCRIPT_PATH" ]; do
  LINK_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
  LINK_TARGET="$(readlink "$SCRIPT_PATH")"
  case "$LINK_TARGET" in
    /*) SCRIPT_PATH="$LINK_TARGET" ;;
    *) SCRIPT_PATH="$LINK_DIR/$LINK_TARGET" ;;
  esac
done
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
REPO_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
USER_HOME="${OPL_USER_HOME:-${HOME:-}}"
export PATH="${USER_HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

PREFERRED="${OPL_DESKTOP_BACKEND:-auto}"
ANNOTATE="${OPL_DESKTOP_ANNOTATE_NON_DESTRUCTIVE:-1}"
DAEMON_MODE="${OPL_DAEMON_MODE:-auto}"

. "$SCRIPT_DIR/lib-node.sh"

find_cua_driver() {
  for p in \
    "${CUA_DRIVER_BIN:-}" \
    "${USER_HOME}/.local/bin/cua-driver" \
    "/Applications/CuaDriver.app/Contents/MacOS/cua-driver" \
    "/opt/homebrew/bin/cua-driver" \
    "/usr/local/bin/cua-driver"
  do
    if [ -n "$p" ] && [ -x "$p" ]; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  return 1
}

find_dsh() {
  for p in \
    "${DSH_BIN:-}" \
    "${USER_HOME}/.local/bin/dsh" \
    "/opt/homebrew/bin/dsh" \
    "/usr/local/bin/dsh"
  do
    if [ -n "$p" ] && [ -x "$p" ]; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  return 1
}

launch_mcp() {
  if [ "$ANNOTATE" != "0" ]; then
    if opl_resolve_node; then
      if [ -n "$OPL_NODE_TS_FLAGS" ]; then
        exec "$OPL_NODE_BIN" "$OPL_NODE_TS_FLAGS" "$REPO_DIR/src/desktop-mcp-proxy.ts" "$@"
      fi
      exec "$OPL_NODE_BIN" "$REPO_DIR/src/desktop-mcp-proxy.ts" "$@"
    fi
    echo "[opl-desktop-mcp] Warning: Node.js >= 22.6 not found; bypassing annotation proxy." >&2
  fi
  exec "$@"
}

launch_daemon_auto() {
  if opl_resolve_node; then
    if [ -n "$OPL_NODE_TS_FLAGS" ]; then
      exec "$OPL_NODE_BIN" "$OPL_NODE_TS_FLAGS" "$REPO_DIR/src/desktop-mcp-proxy.ts" --daemon-auto "$@"
    fi
    exec "$OPL_NODE_BIN" "$REPO_DIR/src/desktop-mcp-proxy.ts" --daemon-auto "$@"
  fi
  return 1
}

if [ "$PREFERRED" = "custom" ] || { [ "$PREFERRED" = "auto" ] && [ -n "${OPL_DESKTOP_MCP_BIN:-}" ]; }; then
  CUSTOM_BIN="${OPL_DESKTOP_MCP_BIN:-}"
  RESOLVED_CUSTOM=""
  if [ -n "$CUSTOM_BIN" ]; then
    RESOLVED_CUSTOM="$(command -v "$CUSTOM_BIN" 2>/dev/null || true)"
  fi
  if [ -z "$RESOLVED_CUSTOM" ] || [ ! -x "$RESOLVED_CUSTOM" ]; then
    echo "[opl-desktop-mcp] Error: OPL_DESKTOP_MCP_BIN is not set or not executable (${CUSTOM_BIN:-empty})." >&2
    exit 127
  fi
  if [ -n "${OPL_DESKTOP_MCP_ARGS:-}" ]; then
    set -f
    # shellcheck disable=SC2086
    set -- $OPL_DESKTOP_MCP_ARGS
    set +f
    launch_mcp "$RESOLVED_CUSTOM" "$@"
  else
    launch_mcp "$RESOLVED_CUSTOM"
  fi
fi

CUA_BIN=""
DSH_BIN_FOUND=""
if [ "$PREFERRED" = "cua" ] || [ "$PREFERRED" = "auto" ]; then
  CUA_BIN="$(find_cua_driver || true)"
fi
if [ -z "$CUA_BIN" ] && { [ "$PREFERRED" = "dsh" ] || [ "$PREFERRED" = "auto" ]; }; then
  DSH_BIN_FOUND="$(find_dsh || true)"
fi

if [ "$DAEMON_MODE" != "off" ] && opl_resolve_node; then
  if [ -n "$CUA_BIN" ]; then
    if [ "${OPL_CUA_DIRECT:-0}" = "1" ]; then
      if [ "${OPL_CUA_GRANT_EXISTING_PROFILE:-0}" = "1" ] || [ "${OPL_CUA_FORCE_GRANT:-0}" = "1" ]; then
        launch_daemon_auto -- "$CUA_BIN" mcp --direct --grant existing-profile
      else
        launch_daemon_auto -- "$CUA_BIN" mcp --direct
      fi
    else
      launch_daemon_auto -- "$CUA_BIN" mcp
    fi
  elif [ -n "$DSH_BIN_FOUND" ]; then
    launch_daemon_auto -- "$DSH_BIN_FOUND" --profile "${OPL_DSH_CUA_PROFILE:-cua-mcp}"
  else
    # Even if sandbox hides local binaries, host daemon bridge can still serve Desktop Control.
    launch_daemon_auto
  fi
fi

if [ -n "$CUA_BIN" ]; then
  if [ "${OPL_CUA_DIRECT:-0}" = "1" ]; then
    if [ "${OPL_CUA_GRANT_EXISTING_PROFILE:-0}" = "1" ] || [ "${OPL_CUA_FORCE_GRANT:-0}" = "1" ]; then
      launch_mcp "$CUA_BIN" mcp --direct --grant existing-profile
    else
      launch_mcp "$CUA_BIN" mcp --direct
    fi
  else
    launch_mcp "$CUA_BIN" mcp
  fi
fi

if [ "$PREFERRED" = "cua" ]; then
  echo "[opl-desktop-mcp] Error: cua-driver not found. Install Cua Spaces or standalone Cua Driver (see README)." >&2
  exit 127
fi

if [ -n "$DSH_BIN_FOUND" ]; then
  launch_mcp "$DSH_BIN_FOUND" --profile "${OPL_DSH_CUA_PROFILE:-cua-mcp}"
fi

echo "[opl-desktop-mcp] Error: No desktop MCP driver found. Install cua-driver (recommended) or set OPL_DESKTOP_MCP_BIN to a custom stdio MCP server. Run 'npm run doctor' for setup steps." >&2
exit 127
