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
SCRIPT_PATH="$SCRIPT_DIR/$(basename -- "$SCRIPT_PATH")"
REPO_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

if [ "${OPL_DISABLE_NATIVE_HOST_EXEC:-0}" != "1" ]; then
  _home="${OPL_USER_HOME:-${HOME:-}}"
  case "$_home" in
    /Users/*/.gemini/*|/Users/*/.gemini|/home/*/.gemini/*|/home/*/.gemini)
      _home="${_home%%/.gemini*}"
      ;;
  esac
  for _native_bin in \
    "$REPO_DIR/../../Helpers/opl-host-exec" \
    "$REPO_DIR/../../native/fleet-core/target/release/opl-host-exec" \
    "${_home:+$_home/.local/bin/opl-host-exec}"; do
    if [ -n "$_native_bin" ] && [ -f "$_native_bin" ] && [ -x "$_native_bin" ]; then
      _native_real="$_native_bin"
      while [ -L "$_native_real" ]; do
        _n_dir="$(CDPATH= cd -- "$(dirname -- "$_native_real")" && pwd)"
        _n_tgt="$(readlink "$_native_real")"
        case "$_n_tgt" in
          /*) _native_real="$_n_tgt" ;;
          *) _native_real="$_n_dir/$_n_tgt" ;;
        esac
      done
      _native_real="$(CDPATH= cd -- "$(dirname -- "$_native_real")" && pwd)/$(basename -- "$_native_real")"
      if [ "$_native_real" = "$SCRIPT_PATH" ]; then
        continue
      fi
      _magic="$(LC_ALL=C dd if="$_native_real" bs=2 count=1 2>/dev/null || true)"
      if [ "$_magic" = "#!" ]; then
        continue
      fi
      exec "$_native_real" "$@"
    fi
  done
fi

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

echo "[opl-host-exec] Error: Neither native opl-host-exec, Node.js >= 22.6, nor Python 3 was found." >&2
exit 127
