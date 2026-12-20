#!/bin/sh
# POSIX shell helper to resolve a Node.js binary capable of executing TypeScript.
# Sets OPL_NODE_BIN and OPL_NODE_TS_FLAGS (empty for Node >= 22.18,
# "--experimental-strip-types" for Node 22.6..22.17).

OPL_NODE_BIN=""
OPL_NODE_TS_FLAGS=""

_opl_check_node_cand() {
  cand="$1"
  [ -n "$cand" ] && [ -x "$cand" ] || return 1
  ver="$("$cand" -p 'process.versions.node' 2>/dev/null || true)"
  [ -n "$ver" ] || return 1
  major="${ver%%.*}"
  rest="${ver#*.}"
  minor="${rest%%.*}"
  case "$major" in
    ''|*[!0-9]*) return 1 ;;
  esac
  case "$minor" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if [ "$major" -gt 22 ] || { [ "$major" -eq 22 ] && [ "$minor" -ge 18 ]; }; then
    return 0
  fi
  if [ "$major" -eq 22 ] && [ "$minor" -ge 6 ]; then
    return 2
  fi
  return 1
}

opl_resolve_node() {
  OPL_NODE_BIN=""
  OPL_NODE_TS_FLAGS=""
  fallback_bin=""
  _home="${OPL_USER_HOME:-${HOME:-}}"
  case "$_home" in
    /Users/*/.gemini/*|/Users/*/.gemini|/home/*/.gemini/*|/home/*/.gemini)
      _home="${_home%%/.gemini*}"
      if [ -z "${OPL_USER_HOME:-}" ]; then
        OPL_USER_HOME="$_home"
        export OPL_USER_HOME
      fi
      ;;
  esac
  _cmd_node="$(command -v node 2>/dev/null || true)"

  _managed_toolchain=""
  if [ -n "$_home" ]; then
    for _managed_candidate in "$_home"/.opl/toolchain/node-v*/bin/node; do
      [ -x "$_managed_candidate" ] || continue
      _managed_toolchain="${_managed_toolchain}${_managed_candidate}
"
    done
  fi

  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    rc=0
    _opl_check_node_cand "$cand" || rc=$?
    if [ "$rc" -eq 0 ]; then
      OPL_NODE_BIN="$cand"
      OPL_NODE_TS_FLAGS=""
      return 0
    elif [ "$rc" -eq 2 ] && [ -z "$fallback_bin" ]; then
      fallback_bin="$cand"
    fi
  done <<EOF
${REPO_DIR:+$REPO_DIR/../../Helpers/node}
${OPL_FLEET_BRIDGE_NODE_BIN:-}
${_home:+$_home/Library/Application Support/OPL/runtime/current/node/bin/node}
${_home:+$_home/Library/Application Support/opl-studio/runtime/current/node/bin/node}
$(printf '%s' "$_managed_toolchain" | sort -Vr)
${NODE_BIN:-}
/opt/homebrew/bin/node
/usr/local/bin/node
$_cmd_node
${_home:+$_home/.volta/bin/node}
EOF

  if [ -n "$_home" ] && [ -d "$_home/.nvm/versions/node" ]; then
    for cand in $(ls -d "$_home/.nvm/versions/node"/*/bin/node 2>/dev/null | sort -r || true); do
      [ -n "$cand" ] || continue
      rc=0
      _opl_check_node_cand "$cand" || rc=$?
      if [ "$rc" -eq 0 ]; then
        OPL_NODE_BIN="$cand"
        OPL_NODE_TS_FLAGS=""
        return 0
      elif [ "$rc" -eq 2 ] && [ -z "$fallback_bin" ]; then
        fallback_bin="$cand"
      fi
    done
  fi

  if [ -n "$fallback_bin" ]; then
    OPL_NODE_BIN="$fallback_bin"
    OPL_NODE_TS_FLAGS="--experimental-strip-types"
    return 0
  fi

  for _bootstrap in \
    "${REPO_DIR:+$REPO_DIR/../../Helpers/opl-runtime-bootstrap}" \
    "${_home:+$_home/.local/bin/opl-runtime-bootstrap}"; do
    if [ -n "$_bootstrap" ] && [ -x "$_bootstrap" ]; then
      _hydrated="$("$_bootstrap" ensure-node --min-major 22 --min-minor 6 2>/dev/null || true)"
      if [ -n "$_hydrated" ] && _opl_check_node_cand "$_hydrated"; then
        OPL_NODE_BIN="$_hydrated"
        OPL_NODE_TS_FLAGS=""
        return 0
      fi
    fi
  done

  return 1
}
