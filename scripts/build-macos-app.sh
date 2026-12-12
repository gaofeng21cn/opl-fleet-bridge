#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
identity="${OPL_CODESIGN_IDENTITY:-Developer ID Application: FENG GAO (SVVC4TA784)}"
version="$(/usr/bin/plutil -extract version raw product-version.json)"
# Leave room for rebuilds of the same marketing version.
build="$(awk -F. '{ print $1 * 1000000 + $2 * 10000 + $3 * 100 }' <<< "$version")"
codesign_keychain_args=()
if [[ -n "${OPL_CODESIGN_KEYCHAIN:-}" ]]; then
    codesign_keychain_args=(--keychain "$OPL_CODESIGN_KEYCHAIN")
fi
notary_args=()
if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
    notary_args=(--keychain-profile "$OPL_NOTARY_PROFILE")
    if [[ -n "${OPL_NOTARY_KEYCHAIN:-}" ]]; then
        notary_args+=(--keychain "$OPL_NOTARY_KEYCHAIN")
    fi
elif [[ -n "${OPL_NOTARY_KEY:-}" && -n "${OPL_NOTARY_KEY_ID:-}" && -n "${OPL_NOTARY_ISSUER:-}" ]]; then
    notary_args=(--key "$OPL_NOTARY_KEY" --key-id "$OPL_NOTARY_KEY_ID" --issuer "$OPL_NOTARY_ISSUER")
fi
if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 && ( ${#notary_args[@]} -eq 0 || "$identity" == "-" ) ]]; then
    echo "Set a valid Developer ID OPL_CODESIGN_IDENTITY and OPL_NOTARY_PROFILE (or OPL_NOTARY_KEY/*) for a formal release" >&2
    exit 1
fi
codesign_timestamp_arg="--timestamp"
if [[ "$identity" == "-" ]]; then
    codesign_timestamp_arg="--timestamp=none"
fi
read -r -a build_archs <<< "${OPL_BRIDGE_MACOS_ARCHS:-arm64 x86_64}"
if [[ ${#build_archs[@]} -eq 0 ]]; then
    echo "OPL_BRIDGE_MACOS_ARCHS must name at least one macOS architecture" >&2
    exit 1
fi
for build_arch in "${build_archs[@]}"; do
    case "$build_arch" in
        arm64|x86_64) ;;
        *)
            echo "Unsupported macOS architecture in OPL_BRIDGE_MACOS_ARCHS: $build_arch" >&2
            exit 1
            ;;
    esac
done
node_version="${OPL_BRIDGE_NODE_VERSION:-26.13.1}"
runtime_cache="${OPL_BRIDGE_RUNTIME_CACHE_DIR:-$root/.cache/opl-bridge-runtime}"
mkdir -p "$runtime_cache"
link="$root/modules/fleet-link/host"
dist="${OPL_BRIDGE_DIST_DIR:-$root/dist}"
mkdir -p "$dist"
staging="$(mktemp -d "$dist/.staging.XXXXXX")"

bg_pids=()
cleanup_staging() {
    local pid
    if [[ ${#bg_pids[@]} -gt 0 ]]; then
        for pid in "${bg_pids[@]}"; do
            if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
            fi
        done
    fi
    python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$staging"
}
trap cleanup_staging EXIT

# Overlap LLM release-notes generation with Swift compilation and Apple notarization.
release_notes_pid=""
release_notes_log="$staging/release-notes.build.log"
if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 ]]; then
    (
        bash "$root/scripts/generate-release-notes.sh" \
            "v$version" \
            "$staging/release-notes.md" \
            "$staging/sparkle-release-notes.md" \
            "$staging/release-notes-receipt.json"
    ) >"$release_notes_log" 2>&1 &
    release_notes_pid="$!"
    bg_pids+=("$release_notes_pid")
fi

swift_build_args=(-c release)
if /usr/bin/swift build --help 2>&1 | grep -q -- '--build-system'; then
    swift_build_args=(--build-system native -c release)
fi
arch_bin_dirs=()
for build_arch in "${build_archs[@]}"; do
    /usr/bin/swift build "${swift_build_args[@]}" --arch "$build_arch"
    arch_bin_dirs+=("$(/usr/bin/swift build "${swift_build_args[@]}" --arch "$build_arch" --show-bin-path)")
done
universal_products="$staging/universal-products"
mkdir -p "$universal_products"
verify_arches() {
    local binary="$1"
    shift
    local req_arch
    for req_arch in "$@"; do
        /usr/bin/lipo "$binary" -verify_arch "$req_arch"
    done
}
stage_swift_binary() {
    local binary_name="$1"
    local inputs=()
    local bin_dir
    for bin_dir in "${arch_bin_dirs[@]}"; do
        test -x "$bin_dir/$binary_name"
        inputs+=("$bin_dir/$binary_name")
    done
    local output="$universal_products/$binary_name"
    if [[ ${#inputs[@]} -eq 1 ]]; then
        install -m 755 "${inputs[0]}" "$output"
    else
        /usr/bin/lipo -create "${inputs[@]}" -output "$output"
        chmod 755 "$output"
    fi
    verify_arches "$output" "${build_archs[@]}"
}
for product_name in OPLFleetBridge OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin CodexModelManager CodexModelSync; do
    stage_swift_binary "$product_name"
done
products="$universal_products"
sparkle="$(find "$root/.build/artifacts" -path '*/macos-arm64_x86_64/Sparkle.framework' -print -quit)"
test -d "$sparkle"
sparkle_tools="$root/.build/artifacts/sparkle/Sparkle/bin"
sparkle_signer="${OPL_SPARKLE_SIGN_UPDATE:-$sparkle_tools/sign_update}"
chmod +x "$sparkle_signer" "$sparkle_tools/generate_appcast" "$sparkle_tools/generate_keys" 2>/dev/null || true
sparkle_account="${OPL_BRIDGE_SPARKLE_ACCOUNT:-opl-fleet-bridge}"
sparkle_key_file=""
if [[ -n "${OPL_SPARKLE_KEY_FILE:-}" ]]; then
    test -f "$OPL_SPARKLE_KEY_FILE"
    sparkle_key_file="$OPL_SPARKLE_KEY_FILE"
elif [[ -n "${SPARKLE_ED25519_PRIVATE_KEY:-}" ]]; then
    sparkle_key_file="$staging/sparkle.ed25519"
    (umask 077 && printf '%s\n' "$SPARKLE_ED25519_PRIVATE_KEY" > "$sparkle_key_file")
fi
if [[ -n "$sparkle_key_file" ]]; then
    sparkle_auth_args=(--ed-key-file "$sparkle_key_file")
else
    sparkle_auth_args=(--account "$sparkle_account")
fi

npm ci --no-audit --no-fund --prefix "$link"
npm run build --prefix "$link"
npm prune --omit=dev --prefix "$link"

app="$staging/OPL Fleet Bridge.app"
contents="$app/Contents"
resources="$contents/Resources"
helpers="$contents/Helpers"
gateway="$helpers/OPL Gateway Companion.app"
sign() { /usr/bin/codesign --force "$codesign_timestamp_arg" --options runtime ${codesign_keychain_args[@]+"${codesign_keychain_args[@]}"} --sign "$identity" "$@"; }
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$helpers" "$resources/link-host" "$resources/companion" \
    "$gateway/Contents/MacOS" "$gateway/Contents/Resources"
install_icon() {
    local source="$1" destination="$2" slug="$3" size
    if [[ "$source" == *.icns ]]; then
        /bin/cp "$source" "$destination"
        return
    fi
    local iconset="$staging/icons/${slug}.iconset"
    /bin/rm -rf "$iconset"
    /bin/mkdir -p "$iconset"
    for size in 16 32 128 256 512; do
        /usr/bin/sips -z "$size" "$size" "$source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
        /usr/bin/sips -z "$((size * 2))" "$((size * 2))" "$source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    /usr/bin/iconutil -c icns "$iconset" -o "$destination"
}

install -m 755 "$products/OPLFleetBridge" "$contents/MacOS/OPLFleetBridge"
for helper_binary in OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin; do
    install -m 755 "$products/$helper_binary" "$helpers/$helper_binary"
done
/usr/bin/ditto "$sparkle" "$contents/Frameworks/Sparkle.framework"
cp macos/Resources/Info.plist "$contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "$build" "$contents/Info.plist"
cp macos/Resources/AppIcon.icns "$resources/AppIcon.icns"
install -m 755 scripts/install-from-opl-app.sh "$resources/install-from-opl-app.sh"
cp -R modules/fleet-host/{src,bin,profiles,package.json} "$resources/companion/"
cp -R modules/pulse-fuel/plugins "$resources/"

fetch_file() {
    local url="$1" dest="$2"
    /usr/bin/curl -fLSs --proto '=https' --retry 3 --retry-delay 2 --retry-all-errors "$url" -o "$dest"
}
cache_store_atomic() {
    local src="$1" dest="$2" tmp_dest
    tmp_dest="${dest}.tmp.$$"
    /bin/cp "$src" "$tmp_dest"
    /bin/mv -f "$tmp_dest" "$dest"
}
verify_sri_file() {
    local file_path="$1" expected_sri="$2"
    node -e '
        const crypto = require("node:crypto");
        const fs = require("node:fs");
        const [filePath, expected] = process.argv.slice(1);
        const [algo, digest] = expected.split("-", 2);
        if (!algo || !digest) throw new Error(`Unsupported integrity format: ${expected}`);
        const actual = crypto.createHash(algo).update(fs.readFileSync(filePath)).digest("base64");
        if (actual !== digest) {
            console.error(`Integrity mismatch for ${filePath}: expected ${expected} got ${algo}-${actual}`);
            process.exit(1);
        }
    ' "$file_path" "$expected_sri"
}

cp -R "$link"/{dist,vendor,node_modules,package.json,package-lock.json} "$resources/link-host/"
node -e 'console.log(JSON.stringify({appVersion:process.argv[1],appBuild:process.argv[2]}))' "$version" "$build" > "$resources/link-host/build-info.json"

# Ensure native @roamhq/wrtc-darwin-* prebuilds match every bundled architecture (with verified cache reuse).
stage_wrtc_arch() {
    local mac_arch="$1" npm_arch="$1" pkg_dir url integrity cache_slug cached_tgz tgz_path
    [[ "$mac_arch" != x86_64 ]] || npm_arch=x64
    pkg_dir="$resources/link-host/node_modules/@roamhq/wrtc-darwin-$npm_arch"
    if [[ ! -f "$pkg_dir/wrtc.node" ]]; then
        read -r url integrity <<< "$(node -e '
            const fs = require("node:fs");
            const lock = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
            const entry = lock?.packages?.[`node_modules/@roamhq/wrtc-darwin-${process.argv[2]}`] || {};
            if (!entry.resolved || !entry.integrity) {
                console.error(`Missing package-lock entry for @roamhq/wrtc-darwin-${process.argv[2]}`);
                process.exit(1);
            }
            console.log(`${entry.resolved} ${entry.integrity}`);
        ' "$link/package-lock.json" "$npm_arch")"
        cache_slug="$(printf '%s' "$integrity" | tr -cd 'A-Za-z0-9' | head -c 32)"
        cached_tgz="$runtime_cache/wrtc-darwin-${npm_arch}-${cache_slug}.tgz"
        tgz_path="$staging/wrtc-darwin-${npm_arch}.tgz"
        if [[ -f "$cached_tgz" ]] && verify_sri_file "$cached_tgz" "$integrity" 2>/dev/null; then
            tgz_path="$cached_tgz"
        else
            fetch_file "$url" "$tgz_path"
            verify_sri_file "$tgz_path" "$integrity"
            cache_store_atomic "$tgz_path" "$cached_tgz"
        fi
        mkdir -p "$pkg_dir"
        tar -xzf "$tgz_path" -C "$pkg_dir" --strip-components=1 package/
    fi
    test -f "$pkg_dir/wrtc.node"
    /usr/bin/lipo "$pkg_dir/wrtc.node" -verify_arch "$mac_arch"
}
for build_arch in "${build_archs[@]}"; do
    stage_wrtc_arch "$build_arch"
done

# Prune non-runtime test/doc/sourcemap/type files once before signing so both standalone and embedded stay lean.
link_modules="$resources/link-host/node_modules"
find "$link_modules" -type d \
    \( -name test -o -name tests -o -name docs \) -prune -exec /bin/rm -r {} +
find "$link_modules" -type f \( -name '*.map' -o -name '*.d.ts' \) -delete

if [[ -n "${OPL_BRIDGE_NODE_BINARY:-}" ]]; then
    test -x "$OPL_BRIDGE_NODE_BINARY"
    /usr/bin/codesign --verify --strict "$OPL_BRIDGE_NODE_BINARY"
    verify_arches "$OPL_BRIDGE_NODE_BINARY" "${build_archs[@]}"
    install -m 755 "$OPL_BRIDGE_NODE_BINARY" "$helpers/node"
else
    base="https://nodejs.org/dist/v$node_version"
    cached_shasums="$runtime_cache/node-v${node_version}-SHASUMS256.txt"
    shasums_file="$staging/SHASUMS256.txt"
    if [[ -s "$cached_shasums" ]]; then
        /bin/cp "$cached_shasums" "$shasums_file"
    else
        fetch_file "$base/SHASUMS256.txt" "$shasums_file"
        cache_store_atomic "$shasums_file" "$cached_shasums"
    fi
    node_inputs=()
    for build_arch in "${build_archs[@]}"; do
        node_arch="$build_arch"
        [[ "$build_arch" != x86_64 ]] || node_arch=x64
        archive="node-v$node_version-darwin-$node_arch.tar.gz"
        expected_node_sha="$(awk -v name="$archive" '$2 == name { print $1; exit }' "$shasums_file")"
        if [[ -z "$expected_node_sha" ]]; then
            fetch_file "$base/SHASUMS256.txt" "$shasums_file"
            cache_store_atomic "$shasums_file" "$cached_shasums"
            expected_node_sha="$(awk -v name="$archive" '$2 == name { print $1; exit }' "$shasums_file")"
        fi
        test -n "$expected_node_sha"
        cached_node_archive="$runtime_cache/$archive"
        node_archive_path="$staging/$archive"
        if [[ -f "$cached_node_archive" ]] && [[ "$(shasum -a 256 "$cached_node_archive" | awk '{print $1}')" == "$expected_node_sha" ]]; then
            node_archive_path="$cached_node_archive"
        else
            fetch_file "$base/$archive" "$node_archive_path"
            actual_node_sha="$(shasum -a 256 "$node_archive_path" | awk '{print $1}')"
            if [[ "$actual_node_sha" != "$expected_node_sha" ]]; then
                echo "SHA-256 mismatch for $archive: expected $expected_node_sha got $actual_node_sha" >&2
                exit 1
            fi
            cache_store_atomic "$node_archive_path" "$cached_node_archive"
        fi
        tar -xzf "$node_archive_path" -C "$staging" "${archive%.tar.gz}/bin/node"
        node_inputs+=("$staging/${archive%.tar.gz}/bin/node")
    done
    if [[ ${#node_inputs[@]} -eq 1 ]]; then
        install -m 755 "${node_inputs[0]}" "$helpers/node"
    else
        /usr/bin/lipo -create "${node_inputs[@]}" -output "$helpers/node"
        chmod 755 "$helpers/node"
    fi
    verify_arches "$helpers/node" "${build_archs[@]}"
fi

crossdesk_manifest="$root/scripts/crossdesk-host-manifest.json"
if [[ "${OPL_BRIDGE_SKIP_CROSSDESK_HOST:-0}" != 1 ]]; then
    if [[ -n "${OPL_BRIDGE_CROSSDESK_HOST_BINARY:-}" ]]; then
        test -x "$OPL_BRIDGE_CROSSDESK_HOST_BINARY"
        verify_arches "$OPL_BRIDGE_CROSSDESK_HOST_BINARY" "${build_archs[@]}"
        install -m 755 "$OPL_BRIDGE_CROSSDESK_HOST_BINARY" "$helpers/opl-crossdesk-host"
    elif [[ -f "$crossdesk_manifest" ]]; then
        cd_inputs=()
        missing_cd_arch=0
        for build_arch in "${build_archs[@]}"; do
            cd_arch="$build_arch"
            [[ "$build_arch" != x86_64 ]] || cd_arch=x64
            crossdesk_arch_key="macos-$cd_arch"
            read -r cd_url cd_sha256 cd_entry <<< "$(node -e '
                const fs = require("node:fs");
                const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
                const item = data?.platforms?.[process.argv[2]] || {};
                console.log([item.url || "", item.sha256 || "", item.binary || "opl-crossdesk-host"].join(" "));
            ' "$crossdesk_manifest" "$crossdesk_arch_key")"
            if [[ -n "$cd_url" && -n "$cd_sha256" ]]; then
                cached_cd_archive="$runtime_cache/opl-crossdesk-host-${crossdesk_arch_key}-${cd_sha256:0:16}.tar.gz"
                cd_archive="$staging/opl-crossdesk-host-$crossdesk_arch_key.tar.gz"
                if [[ -f "$cached_cd_archive" ]] && [[ "$(shasum -a 256 "$cached_cd_archive" | awk '{print $1}')" == "$cd_sha256" ]]; then
                    cd_archive="$cached_cd_archive"
                else
                    fetch_file "$cd_url" "$cd_archive"
                    actual_sha256="$(shasum -a 256 "$cd_archive" | awk '{print $1}')"
                    if [[ "$actual_sha256" != "$cd_sha256" ]]; then
                        echo "SHA-256 mismatch for $cd_archive: expected $cd_sha256 got $actual_sha256" >&2
                        exit 1
                    fi
                    cache_store_atomic "$cd_archive" "$cached_cd_archive"
                fi
                cd_extract="$staging/crossdesk-host-$crossdesk_arch_key"
                mkdir -p "$cd_extract"
                tar -xzf "$cd_archive" -C "$cd_extract"
                cd_bin="$(find "$cd_extract" -type f -name "$cd_entry" -print -quit)"
                test -n "$cd_bin"
                /usr/bin/lipo "$cd_bin" -verify_arch "$build_arch"
                cd_inputs+=("$cd_bin")
            else
                echo "Note: $crossdesk_manifest has no URL/SHA256 for $crossdesk_arch_key; skipping bundled opl-crossdesk-host" >&2
                missing_cd_arch=1
            fi
        done
        if [[ "$missing_cd_arch" -eq 0 && ${#cd_inputs[@]} -eq ${#build_archs[@]} ]]; then
            if [[ ${#cd_inputs[@]} -eq 1 ]]; then
                install -m 755 "${cd_inputs[0]}" "$helpers/opl-crossdesk-host"
            else
                /usr/bin/lipo -create "${cd_inputs[@]}" -output "$helpers/opl-crossdesk-host"
                chmod 755 "$helpers/opl-crossdesk-host"
            fi
            verify_arches "$helpers/opl-crossdesk-host" "${build_archs[@]}"
        fi
    fi
fi
install -m 755 "$products/CodexModelManager" "$gateway/Contents/MacOS/CodexModelManager"
install -m 755 "$products/CodexModelSync" "$gateway/Contents/MacOS/CodexModelSync"
cp -R modules/gateway/Resources/. "$gateway/Contents/Resources/"
install_icon "$root/modules/gateway/Resources/AppIcon.png" "$gateway/Contents/Resources/AppIcon.icns" "OPLGatewayCompanion"
/bin/rm -f "$gateway/Contents/Resources/AppIcon.png"
/usr/bin/install_name_tool -add_rpath '@executable_path/../../../../Frameworks' "$gateway/Contents/MacOS/CodexModelManager"
cp macos/Resources/GatewayInfo.plist "$gateway/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleIconFile -string AppIcon "$gateway/Contents/Info.plist"
/usr/bin/plutil -replace LSUIElement -bool YES "$gateway/Contents/Info.plist"
/usr/bin/plutil -replace NSHighResolutionCapable -bool YES "$gateway/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$gateway/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "$build" "$gateway/Contents/Info.plist"

# Sign nested code from the inside out so each app has its own resource seal.
sign_app() {
    local bundle="$1" bundle_contents="$1/Contents"
    local framework="$bundle_contents/Frameworks/Sparkle.framework"
    local bundle_helpers="$bundle_contents/Helpers"
    local bundle_gateway="$bundle_helpers/OPL Gateway Companion.app"
    local item product
    sign "$framework/Versions/B/Autoupdate"
    sign "$framework/Versions/B/Updater.app"
    while IFS= read -r -d '' item; do sign "$item"; done < <(find "$framework" -name '*.xpc' -type d -print0)
    sign "$framework"
    while IFS= read -r -d '' item; do sign "$item"; done < <(find "$bundle_contents/Resources/link-host" -name '*.node' -type f -print0)
    if [[ -f "$bundle_helpers/node" ]]; then
        sign --entitlements macos/Resources/node-entitlements.plist "$bundle_helpers/node"
    fi
    if [[ -f "$bundle_helpers/opl-crossdesk-host" ]]; then
        sign "$bundle_helpers/opl-crossdesk-host"
    fi
    for product in OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin; do sign "$bundle_helpers/$product"; done
    sign "$bundle_gateway/Contents/MacOS/CodexModelSync"
    sign "$bundle_gateway"
    sign "$bundle"
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$bundle"
}

verify_app_bundle() {
    local bundle="$1" variant="$2"
    local check_bin req_arch wrtc_arch
    test "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$bundle/Contents/Info.plist")" = "$version"
    test "$(/usr/bin/plutil -extract CFBundleVersion raw "$bundle/Contents/Info.plist")" = "$build"
    python3 - "$bundle/Contents/Info.plist" <<'PY'
import plistlib
from pathlib import Path
import sys

info = plistlib.loads(Path(sys.argv[1]).read_bytes())
assert info.get("CFBundleAllowMixedLocalizations") is True
assert str(info.get("CFBundleDevelopmentRegion") or "").strip()
assert str(info.get("NSScreenCaptureUsageDescription") or "").strip()
locs = info.get("CFBundleLocalizations") or []
assert {"zh-Hans", "zh_CN", "en"}.issubset(locs), locs
PY
    /usr/bin/codesign --verify --deep --strict "$bundle"
    for check_bin in \
        "$bundle/Contents/MacOS/OPLFleetBridge" \
        "$bundle/Contents/Helpers/OPLPulseFuelPlugin" \
        "$bundle/Contents/Helpers/OPLFleetLinkPlugin" \
        "$bundle/Contents/Helpers/OPLFleetHostPlugin" \
        "$bundle/Contents/Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelManager" \
        "$bundle/Contents/Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelSync"; do
        verify_arches "$check_bin" "${build_archs[@]}"
    done
    if [[ -f "$bundle/Contents/Helpers/opl-crossdesk-host" ]]; then
        verify_arches "$bundle/Contents/Helpers/opl-crossdesk-host" "${build_archs[@]}"
        "$bundle/Contents/Helpers/opl-crossdesk-host" --version | grep -q 'v'
    fi
    if [[ "$variant" == "standalone" ]]; then
        test -x "$bundle/Contents/Helpers/node"
        verify_arches "$bundle/Contents/Helpers/node" "${build_archs[@]}"
    else
        test ! -e "$bundle/Contents/Helpers/node"
    fi
    for req_arch in "${build_archs[@]}"; do
        wrtc_arch="$req_arch"
        [[ "$req_arch" != x86_64 ]] || wrtc_arch=x64
        verify_arches "$bundle/Contents/Resources/link-host/node_modules/@roamhq/wrtc-darwin-$wrtc_arch/wrtc.node" "$req_arch"
    done
}

sign_app "$app"
verify_app_bundle "$app" standalone

embedded_dir="$staging/embedded"
embedded_app="$embedded_dir/OPL Fleet Bridge.app"
embedded_archive="OPL-Fleet-Bridge-Embedded.tar.zst"
embedded_manifest="OPL-Fleet-Bridge-Embedded.manifest.json"
mkdir "$embedded_dir"
/usr/bin/ditto "$app" "$embedded_app"
unlink "$embedded_app/Contents/Helpers/node"
# Nested frameworks, addons, and helpers inside $embedded_app retain their valid Developer ID signatures;
# resealing the outer bundle avoids ~18 redundant remote RFC-3161 timestamp round-trips.
sign "$embedded_app"
verify_app_bundle "$embedded_app" embedded

# Build and sign the DMG from the immutable signed $app so notarizing the DMG also notarizes $app's exact CDHash.
stage_dmg="$staging/dmg"
mkdir "$stage_dmg"
/usr/bin/ditto "$app" "$stage_dmg/OPL Fleet Bridge.app"
ln -s /Applications "$stage_dmg/Applications"
hdiutil create -quiet -format UDZO -volname "OPL Fleet Bridge" -srcfolder "$stage_dmg" "$staging/OPL-Fleet-Bridge.dmg"
/usr/bin/codesign --force "$codesign_timestamp_arg" ${codesign_keychain_args[@]+"${codesign_keychain_args[@]}"} --sign "$identity" "$staging/OPL-Fleet-Bridge.dmg"
/usr/bin/codesign --verify --strict "$staging/OPL-Fleet-Bridge.dmg"

submit_notary() {
    local submission="$1"
    xcrun notarytool submit "$submission" ${notary_args[@]+"${notary_args[@]}"} --wait --output-format json |
        node -e 'const result = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
          console.log(JSON.stringify(result));
          if (result.status !== "Accepted") process.exit(1);'
}
staple_with_retry() {
    local target="$1" attempt
    for attempt in 1 2 3 4; do
        if xcrun stapler staple "$target"; then
            xcrun stapler validate "$target"
            return 0
        fi
        sleep $((attempt * 2))
    done
    return 1
}
pack_embedded_archive() {
    tar -cf - -C "$embedded_dir" "OPL Fleet Bridge.app" | zstd -q -T0 -19 -o "$staging/$embedded_archive"
    node --input-type=module - "$staging/$embedded_archive" "$embedded_archive" "$version" "$build" > "$staging/$embedded_manifest" <<'JS'
import { createHash } from "node:crypto";
import { createReadStream, statSync } from "node:fs";

const [archivePath, archiveName, version, build] = process.argv.slice(2);
const hash = createHash("sha256");
for await (const chunk of createReadStream(archivePath)) hash.update(chunk);
console.log(JSON.stringify({
  schema: "opl_fleet_bridge_embedded_bundle.v1",
  version,
  build,
  archive_name: archiveName,
  sha256: hash.digest("hex"),
  size_bytes: statSync(archivePath).size,
}, null, 2));
JS
}

if [[ ${#notary_args[@]} -gt 0 ]]; then
    notary_embedded_log="$staging/notary-embedded.log"
    notary_dmg_log="$staging/notary-dmg.log"

    (
        /usr/bin/ditto -c -k --keepParent "$embedded_app" "$staging/embedded.zip"
        submit_notary "$staging/embedded.zip"
        staple_with_retry "$embedded_app"
        /usr/sbin/spctl -a -vvv --type execute "$embedded_app"
        pack_embedded_archive
    ) >"$notary_embedded_log" 2>&1 &
    notary_embedded_pid="$!"
    bg_pids+=("$notary_embedded_pid")

    (
        submit_notary "$staging/OPL-Fleet-Bridge.dmg"
        staple_with_retry "$staging/OPL-Fleet-Bridge.dmg"
        /usr/sbin/spctl -a -vvv --type open --context context:primary-signature "$staging/OPL-Fleet-Bridge.dmg"
        # Reuse the notarization ticket published for $app's identical CDHash inside OPL-Fleet-Bridge.dmg,
        # falling back to an explicit zip submission only if CloudKit ticket propagation misses.
        if ! staple_with_retry "$app"; then
            echo "Note: CDHash ticket reuse for standalone app did not propagate in time; falling back to zip submission." >&2
            /usr/bin/ditto -c -k --keepParent "$app" "$staging/bridge-fallback.zip"
            submit_notary "$staging/bridge-fallback.zip"
            staple_with_retry "$app"
        fi
        /usr/sbin/spctl -a -vvv --type execute "$app"
    ) >"$notary_dmg_log" 2>&1 &
    notary_dmg_pid="$!"
    bg_pids+=("$notary_dmg_pid")

    notary_failed=0
    if ! wait "$notary_embedded_pid"; then
        notary_failed=1
    fi
    cat "$notary_embedded_log"
    if ! wait "$notary_dmg_pid"; then
        notary_failed=1
    fi
    cat "$notary_dmg_log"
    if [[ "$notary_failed" -ne 0 ]]; then
        exit 1
    fi
else
    pack_embedded_archive
fi

zip="OPL-Fleet-Bridge-v$version.zip"
/usr/bin/ditto -c -k --keepParent "$app" "$staging/$zip"
if [[ "$identity" != "-" || -n "$sparkle_key_file" ]] && "$sparkle_signer" "${sparkle_auth_args[@]}" -p "$staging/$zip" > "$staging/$zip.signature"; then
    mv "$staging/$zip.signature" "$staging/zip.signature"
fi

if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 ]]; then
    expected_key="$(/usr/bin/plutil -extract SUPublicEDKey raw "$contents/Info.plist")"
    if [[ -n "$sparkle_key_file" ]]; then
        probe_file="$staging/sparkle-probe.bin"
        printf 'opl-fleet-bridge-sparkle-probe' > "$probe_file"
        probe_sig="$("$sparkle_signer" "${sparkle_auth_args[@]}" -p "$probe_file")"
        node -e '
            const crypto = require("node:crypto");
            const fs = require("node:fs");
            const [probePath, expectedB64, sigB64] = process.argv.slice(1);
            const rawPub = Buffer.from(expectedB64.trim(), "base64");
            if (rawPub.length !== 32) {
                console.error("Invalid SUPublicEDKey byte length:", rawPub.length);
                process.exit(1);
            }
            const spki = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), rawPub]);
            if (!crypto.verify(null, fs.readFileSync(probePath), { key: spki, format: "der", type: "spki" }, Buffer.from(sigB64.trim(), "base64"))) {
                console.error("Sparkle private key file does not match SUPublicEDKey.");
                process.exit(1);
            }
        ' "$probe_file" "$expected_key" "$probe_sig"
    else
        actual_key="$("$sparkle_tools/generate_keys" --account "$sparkle_account" -p)"
        if [[ "$actual_key" != "$expected_key" ]]; then
            echo "Sparkle Keychain account $sparkle_account does not match SUPublicEDKey." >&2
            exit 1
        fi
    fi
    if [[ -n "$release_notes_pid" ]]; then
        if ! wait "$release_notes_pid"; then
            cat "$release_notes_log" >&2 || true
            exit 1
        fi
        cat "$release_notes_log"
    fi
    feed_dir="$staging/feed"
    mkdir "$feed_dir"
    ln "$staging/OPL-Fleet-Bridge.dmg" "$feed_dir/OPL-Fleet-Bridge.dmg"
    cp "$staging/sparkle-release-notes.md" "$feed_dir/OPL-Fleet-Bridge.md"
    releases="https://github.com/gaofeng21cn/opl-fleet-bridge/releases"
    "$sparkle_tools/generate_appcast" "${sparkle_auth_args[@]}" --maximum-deltas 0 \
        --download-url-prefix "$releases/download/v$version/" \
        --full-release-notes-url "$releases/tag/v$version" "$feed_dir"
    "$sparkle_signer" "${sparkle_auth_args[@]}" "$feed_dir/appcast.xml"
    "$sparkle_signer" "${sparkle_auth_args[@]}" --verify "$feed_dir/appcast.xml"
    mv "$feed_dir/appcast.xml" "$staging/appcast.xml"
    (cd "$staging" && for asset in OPL-Fleet-Bridge.dmg "$zip" "$embedded_archive" "$embedded_manifest"; do
        shasum -a 256 "$asset" > "$asset.sha256"
    done)
fi

if [[ -d "$dist/OPL Fleet Bridge.app" ]]; then
    mv "$dist/OPL Fleet Bridge.app" "$staging/previous.app"
fi
mv "$app" "$dist/OPL Fleet Bridge.app"
for asset in OPL-Fleet-Bridge.dmg "$zip" "$embedded_archive" "$embedded_manifest"; do
    mv -f "$staging/$asset" "$dist/$asset"
    if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 ]]; then
        mv -f "$staging/$asset.sha256" "$dist/$asset.sha256"
    fi
    printf '%s\n' "$dist/$asset"
done
if [[ -f "$staging/zip.signature" ]]; then
    mv -f "$staging/zip.signature" "$dist/$zip.signature"
fi
if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 ]]; then
    mv -f "$staging/appcast.xml" "$dist/appcast.xml"
    mv -f "$staging/release-notes.md" "$dist/release-notes.md"
    mv -f "$staging/release-notes-receipt.json" "$dist/release-notes-receipt.json"
    printf '%s\n' "$dist/appcast.xml"
    printf '%s\n' "$dist/release-notes.md"
fi
printf '%s\n' "$dist/OPL Fleet Bridge.app"
