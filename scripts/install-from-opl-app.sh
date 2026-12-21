#!/bin/bash
set -euo pipefail

# Called with the full path of the signed app embedded in the OPL installer.
source_app="${1:?usage: install-from-opl-app.sh /path/to/OPL\ Fleet\ Bridge.app}"
target="/Applications/OPL Fleet Bridge.app"
requirement='anchor apple generic and identifier "io.github.gaofeng21cn.opl-fleet-bridge" and certificate leaf[subject.OU] = "SVVC4TA784" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'

verify() { /usr/bin/codesign --verify --deep --strict -R "=$requirement" "$1"; }
app_build() { /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$1/Contents/Info.plist"; }

legacy="/Applications/OPL Fleet Host.app/Contents/Resources/companion"
companion="$target/Contents/Resources/companion"

switch_mcp_links() {
    local role link old new temporary
    for role in agent-runner desktop fleet remote-compute; do
        link="$HOME/.local/bin/opl-$role-mcp"
        [[ -L "$link" ]] || continue
        old="$(/usr/bin/readlink "$link")"
        [[ "$old" == "$legacy/bin/"* ]] || continue
        new="$companion/bin/$role-mcp.sh"
        [[ -x "$new" ]] || return 1
        temporary="$(mktemp -d "$HOME/.local/bin/.opl-fleet-bridge.XXXXXX")"
        if ! /bin/ln -s "$new" "$temporary/link" || ! /bin/mv -fh "$temporary/link" "$link"; then
            /bin/rm -f "$temporary/link"
            /bin/rmdir "$temporary"
            return 1
        fi
        /bin/rmdir "$temporary"
    done
}

switch_launch_agent() (
    local plist staged key value index changed=0
    plist="$HOME/Library/LaunchAgents/com.opl.agent-daemon.plist"
    [[ -f "$plist" ]] || exit 0
    staged="$(mktemp "$plist.XXXXXX")"
    trap '/bin/rm -f "$staged"' EXIT
    /bin/cp -p "$plist" "$staged"

    rewrite_path() {
        local key="$1" value
        value="$(/usr/bin/plutil -extract "$key" raw "$staged" 2>/dev/null)" || return 0
        case "$value" in
            "$legacy"|"$legacy/"*)
                /usr/bin/plutil -replace "$key" -string "$companion${value#"$legacy"}" "$staged" || return 1
                changed=1 ;;
        esac
    }

    for key in Program WorkingDirectory EnvironmentVariables.OPL_BRIDGE_REPO_DIR; do
        rewrite_path "$key" || exit 1
    done
    index=0
    while /usr/bin/plutil -extract "ProgramArguments.$index" raw "$staged" >/dev/null 2>&1; do
        rewrite_path "ProgramArguments.$index" || exit 1
        index=$((index + 1))
    done
    if (( changed )); then
        /usr/bin/plutil -lint "$staged"
        /bin/mv -f "$staged" "$plist"
    fi
)

quit_bridge_and_wait() {
    local pids=() pid elapsed=0
    if [[ -x "$source_app/Contents/MacOS/OPLFleetBridge" ]]; then
        ( "$source_app/Contents/MacOS/OPLFleetBridge" --mark-updating 90 >/dev/null 2>&1 & local mpid=$!; /bin/sleep 1; kill -KILL "$mpid" 2>/dev/null || true ) || true
    fi
    while IFS= read -r pid; do
        [[ -n "$pid" ]] && pids+=("$pid")
    done < <(/usr/bin/pgrep -f '^/Applications/OPL Fleet Bridge\.app/Contents/MacOS/OPLFleetBridge$' 2>/dev/null || true)
    (( ${#pids[@]} > 0 )) || return 0

    /usr/bin/osascript -e 'if application id "io.github.gaofeng21cn.opl-fleet-bridge" is running then tell application id "io.github.gaofeng21cn.opl-fleet-bridge" to quit' >/dev/null 2>&1 || true

    local any_alive=0
    while (( elapsed < 40 )); do
        any_alive=0
        for pid in "${pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then
                any_alive=1
                break
            fi
        done
        (( any_alive == 0 )) && return 0
        /bin/sleep 0.2
        elapsed=$((elapsed + 1))
    done

    for pid in "${pids[@]}"; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    elapsed=0
    while (( elapsed < 10 )); do
        any_alive=0
        for pid in "${pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then
                any_alive=1
                break
            fi
        done
        (( any_alive == 0 )) && return 0
        /bin/sleep 0.2
        elapsed=$((elapsed + 1))
    done

    for pid in "${pids[@]}"; do
        kill -KILL "$pid" 2>/dev/null || true
    done
    /bin/sleep 0.3
}

launch_bridge_and_verify() {
    local bridge_pattern='^/Applications/OPL Fleet Bridge\.app/Contents/MacOS/OPLFleetBridge$'
    local elapsed=0
    /usr/bin/open -g "$target" || return 1
    while (( elapsed < 16 )); do
        if /usr/bin/pgrep -f "$bridge_pattern" >/dev/null 2>&1; then
            return 0
        fi
        /bin/sleep 0.25
        elapsed=$((elapsed + 1))
    done

    /usr/bin/open -n -g "$target" || return 1
    elapsed=0
    while (( elapsed < 16 )); do
        if /usr/bin/pgrep -f "$bridge_pattern" >/dev/null 2>&1; then
            return 0
        fi
        /bin/sleep 0.25
        elapsed=$((elapsed + 1))
    done
    return 1
}

retire_legacy_bundles() {
    local app
    if /usr/bin/pgrep -f '^/Applications/OPL Fleet Host\.app/Contents/' >/dev/null 2>&1; then
        return 0
    fi
    if /usr/bin/pgrep -f '/Applications/OPL Fleet Host\.app/Contents/Resources/companion/' >/dev/null 2>&1; then
        return 0
    fi
    for app in "/Applications/OPL Fleet Host.app" "/Applications/OPL Fleet Agent.app" "/Applications/OPL Fleet Link.app" "/Applications/OPL Gateway Companion.app"; do
        [[ -d "$app" ]] || continue
        /bin/rm -rf "$app" 2>/dev/null || true
    done
}

finish_install() {
    switch_mcp_links
    switch_launch_agent
    launch_bridge_and_verify
    retire_legacy_bundles
}

verify "$source_app"
incoming="$(app_build "$source_app")"
[[ "$incoming" =~ ^[0-9]+$ ]] || exit 1
if [[ -e "$target" ]]; then
    verify "$target"
    current="$(app_build "$target")"
    [[ "$current" =~ ^[0-9]+$ ]] || exit 1
    if (( 10#$current >= 10#$incoming )); then
        finish_install
        exit
    fi
fi

stage="$(mktemp -d /Applications/.opl-fleet-bridge.XXXXXX)"
backup="$stage/previous.app"
cleanup() {
    if [[ -e "$backup" && ! -e "$target" ]]; then
        /bin/mv "$backup" "$target"
    fi
    /bin/rm -rf "$stage"
}
trap cleanup EXIT
/usr/bin/ditto "$source_app" "$stage/bridge.app"
verify "$stage/bridge.app"
if [[ -e "$target" ]]; then
    # Ask only the Bridge to quit and wait for it to exit so `open -g` cannot route to the dying instance.
    quit_bridge_and_wait
    /bin/mv "$target" "$backup"
fi
/bin/mv "$stage/bridge.app" "$target"
if ! launch_bridge_and_verify; then
    /bin/mv "$target" "$stage/bridge.app"
    exit 1
fi
switch_mcp_links
switch_launch_agent
retire_legacy_bundles
