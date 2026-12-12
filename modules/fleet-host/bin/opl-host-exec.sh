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

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

if [ -f "$SCRIPT_DIR/lib-node.sh" ]; then
  . "$SCRIPT_DIR/lib-node.sh"
  if opl_resolve_node && [ -f "$SCRIPT_DIR/opl-host-exec.mjs" ]; then
    exec "$OPL_NODE_BIN" "$SCRIPT_DIR/opl-host-exec.mjs" "$@"
  fi
fi

if [ -f "$SCRIPT_DIR/opl-host-exec.py" ]; then
  for _py in "$(command -v python3 2>/dev/null || true)" /usr/bin/python3 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
    if [ -n "$_py" ] && [ -x "$_py" ]; then
      exec "$_py" "$SCRIPT_DIR/opl-host-exec.py" "$@"
    fi
  done
fi

echo "[opl-host-exec] Error: Neither Node.js >= 22.6 nor Python 3 was found." >&2
exit 127
