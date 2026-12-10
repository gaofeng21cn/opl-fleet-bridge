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
if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 && ${#notary_args[@]} -eq 0 ]]; then
    echo "Set OPL_NOTARY_PROFILE or OPL_NOTARY_KEY/OPL_NOTARY_KEY_ID/OPL_NOTARY_ISSUER for a formal release" >&2
    exit 1
fi
arch="$(uname -m)"
node_arch="$arch"
[[ "$arch" != arm64 ]] || node_arch=arm64
[[ "$arch" != x86_64 ]] || node_arch=x64
node_version="${OPL_BRIDGE_NODE_VERSION:-26.13.1}"
link="$root/modules/fleet-link/host"
dist="${OPL_BRIDGE_DIST_DIR:-$root/dist}"
mkdir -p "$dist"
staging="$(mktemp -d "$dist/.staging.XXXXXX")"
trap 'python3 -c '\''import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)'\'' "$staging"' EXIT

swift_build_args=(-c release)
if /usr/bin/swift build --help 2>&1 | grep -q -- '--build-system'; then
    swift_build_args=(--build-system native -c release)
fi
/usr/bin/swift build "${swift_build_args[@]}"
products="$(/usr/bin/swift build "${swift_build_args[@]}" --show-bin-path)"
sparkle="$(find "$root/.build/artifacts" -path '*/macos-arm64_x86_64/Sparkle.framework' -print -quit)"
test -d "$sparkle"
sparkle_tools="$root/.build/artifacts/sparkle/Sparkle/bin"
sparkle_signer="${OPL_SPARKLE_SIGN_UPDATE:-$sparkle_tools/sign_update}"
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

npm ci --prefix "$link"
npm run build --prefix "$link"
npm prune --omit=dev --prefix "$link"

app="$staging/OPL Fleet Bridge.app"
contents="$app/Contents"
resources="$contents/Resources"
helpers="$contents/Helpers"
gateway="$helpers/OPL Gateway Companion.app"
sign() { /usr/bin/codesign --force --timestamp --options runtime ${codesign_keychain_args[@]+"${codesign_keychain_args[@]}"} --sign "$identity" "$@"; }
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

build_helper_bundle() {
    local display_name="$1" binary_name="$2" icon_source="$3" plist_template="$4"
    local helper_app="$helpers/${display_name}.app"
    local helper_contents="$helper_app/Contents"
    local helper_plist="$helper_contents/Info.plist"
    mkdir -p "$helper_contents/MacOS" "$helper_contents/Resources"
    install -m 755 "$products/$binary_name" "$helper_contents/MacOS/$binary_name"
    /usr/bin/install_name_tool -add_rpath '@executable_path/../../../../Frameworks' "$helper_contents/MacOS/$binary_name"
    install_icon "$icon_source" "$helper_contents/Resources/AppIcon.icns" "$binary_name"
    cp "$plist_template" "$helper_plist"
    /usr/bin/plutil -replace CFBundleIconFile -string AppIcon "$helper_plist"
    /usr/bin/plutil -replace LSUIElement -bool YES "$helper_plist"
    /usr/bin/plutil -replace NSHighResolutionCapable -bool YES "$helper_plist"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$helper_plist"
    /usr/bin/plutil -replace CFBundleVersion -string "$build" "$helper_plist"
}

install -m 755 "$products/OPLFleetBridge" "$contents/MacOS/OPLFleetBridge"
build_helper_bundle "OPL Pulse Fuel" "OPLPulseFuelPlugin" "$root/modules/pulse-fuel/Resources/AppIcon.png" "$root/macos/Resources/PulseFuelHelperInfo.plist"
build_helper_bundle "OPL Fleet Link" "OPLFleetLinkPlugin" "$root/modules/fleet-link/Resources/OPLFleetLinkMenuBar/AppIcon.png" "$root/macos/Resources/FleetLinkHelperInfo.plist"
build_helper_bundle "OPL Fleet Host" "OPLFleetHostPlugin" "$root/modules/fleet-host/Resources/AppIcon.icns" "$root/macos/Resources/HostHelperInfo.plist"
/usr/bin/ditto "$sparkle" "$contents/Frameworks/Sparkle.framework"
cp macos/Resources/Info.plist "$contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "$build" "$contents/Info.plist"
cp macos/Resources/AppIcon.icns "$resources/AppIcon.icns"
install -m 755 scripts/install-from-opl-app.sh "$resources/install-from-opl-app.sh"
cp -R modules/fleet-host/{src,bin,profiles,package.json} "$resources/companion/"
cp -R modules/pulse-fuel/plugins "$resources/"
cp -R "$link"/{dist,vendor,node_modules,package.json,package-lock.json} "$resources/link-host/"
node -e 'console.log(JSON.stringify({appVersion:process.argv[1],appBuild:process.argv[2]}))' "$version" "$build" > "$resources/link-host/build-info.json"

if [[ -n "${OPL_BRIDGE_NODE_BINARY:-}" ]]; then
    test -x "$OPL_BRIDGE_NODE_BINARY"
    /usr/bin/codesign --verify --strict "$OPL_BRIDGE_NODE_BINARY"
    /usr/bin/lipo -verify_arch "$arch" "$OPL_BRIDGE_NODE_BINARY"
    install -m 755 "$OPL_BRIDGE_NODE_BINARY" "$helpers/node"
else
    archive="node-v$node_version-darwin-$node_arch.tar.gz"
    base="https://nodejs.org/dist/v$node_version"
    /usr/bin/curl -fLSs --proto '=https' "$base/SHASUMS256.txt" -o "$staging/SHASUMS256.txt"
    /usr/bin/curl -fLSs --proto '=https' "$base/$archive" -o "$staging/$archive"
    (cd "$staging" && awk -v name="$archive" '$2 == name' SHASUMS256.txt | shasum -a 256 -c -)
    tar -xzf "$staging/$archive" -C "$staging" "${archive%.tar.gz}/bin/node"
    install -m 755 "$staging/${archive%.tar.gz}/bin/node" "$helpers/node"
fi

crossdesk_manifest="$root/scripts/crossdesk-host-manifest.json"
crossdesk_arch_key="macos-$node_arch"
if [[ "${OPL_BRIDGE_SKIP_CROSSDESK_HOST:-0}" != 1 ]]; then
    if [[ -n "${OPL_BRIDGE_CROSSDESK_HOST_BINARY:-}" ]]; then
        test -x "$OPL_BRIDGE_CROSSDESK_HOST_BINARY"
        /usr/bin/lipo -verify_arch "$arch" "$OPL_BRIDGE_CROSSDESK_HOST_BINARY"
        install -m 755 "$OPL_BRIDGE_CROSSDESK_HOST_BINARY" "$helpers/opl-crossdesk-host"
    elif [[ -f "$crossdesk_manifest" ]]; then
        read -r cd_url cd_sha256 cd_entry <<< "$(node -e '
            const fs = require("node:fs");
            const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
            const item = data?.platforms?.[process.argv[2]] || {};
            console.log([item.url || "", item.sha256 || "", item.binary || "opl-crossdesk-host"].join(" "));
        ' "$crossdesk_manifest" "$crossdesk_arch_key")"
        if [[ -n "$cd_url" && -n "$cd_sha256" ]]; then
            cd_archive="$staging/opl-crossdesk-host-$crossdesk_arch_key.tar.gz"
            /usr/bin/curl -fLSs --proto '=https' "$cd_url" -o "$cd_archive"
            actual_sha256="$(shasum -a 256 "$cd_archive" | awk '{print $1}')"
            if [[ "$actual_sha256" != "$cd_sha256" ]]; then
                echo "SHA-256 mismatch for $cd_archive: expected $cd_sha256 got $actual_sha256" >&2
                exit 1
            fi
            mkdir -p "$staging/crossdesk-host"
            tar -xzf "$cd_archive" -C "$staging/crossdesk-host"
            cd_bin="$(find "$staging/crossdesk-host" -type f -name "$cd_entry" -print -quit)"
            test -n "$cd_bin"
            /usr/bin/lipo -verify_arch "$arch" "$cd_bin"
            install -m 755 "$cd_bin" "$helpers/opl-crossdesk-host"
        else
            echo "Note: $crossdesk_manifest has no URL/SHA256 for $crossdesk_arch_key; skipping bundled opl-crossdesk-host" >&2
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
    for product in "OPL Pulse Fuel.app" "OPL Fleet Link.app" "OPL Fleet Host.app"; do sign "$bundle_helpers/$product"; done
    sign "$bundle_gateway/Contents/MacOS/CodexModelSync"
    sign "$bundle_gateway"
    sign "$bundle"
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$bundle"
}

sign_app "$app"

embedded_dir="$staging/embedded"
embedded_app="$embedded_dir/OPL Fleet Bridge.app"
embedded_archive="OPL-Fleet-Bridge-Embedded.tar.zst"
embedded_manifest="OPL-Fleet-Bridge-Embedded.manifest.json"
mkdir "$embedded_dir"
/usr/bin/ditto "$app" "$embedded_app"
unlink "$embedded_app/Contents/Helpers/node"
embedded_modules="$embedded_app/Contents/Resources/link-host/node_modules"
find "$embedded_modules" -type d \
    \( -name test -o -name tests -o -name docs \) -prune -exec /bin/rm -r {} +
find "$embedded_modules" -type f \( -name '*.map' -o -name '*.d.ts' \) -delete
sign_app "$embedded_app"
notarize() {
    local submission="$1" staple_target="$2"
    xcrun notarytool submit "$submission" "${notary_args[@]}" --wait --output-format json |
        node -e 'const result = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
          console.log(JSON.stringify(result));
          if (result.status !== "Accepted") process.exit(1);'
    xcrun stapler staple "$staple_target"
    xcrun stapler validate "$staple_target"
}

if [[ ${#notary_args[@]} -gt 0 ]]; then
    /usr/bin/ditto -c -k --keepParent "$embedded_app" "$staging/embedded.zip"
    notarize "$staging/embedded.zip" "$embedded_app"
    /usr/sbin/spctl -a -vvv --type execute "$embedded_app"
fi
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

/usr/bin/ditto -c -k --keepParent "$app" "$staging/bridge.zip"
if [[ ${#notary_args[@]} -gt 0 ]]; then
    notarize "$staging/bridge.zip" "$app"
    /usr/sbin/spctl -a -vvv --type execute "$app"
    python3 -c 'from pathlib import Path; Path(__import__("sys").argv[1]).unlink(missing_ok=True)' "$staging/bridge.zip"
    /usr/bin/ditto -c -k --keepParent "$app" "$staging/bridge.zip"
fi

stage_dmg="$staging/dmg"
mkdir "$stage_dmg"
/usr/bin/ditto "$app" "$stage_dmg/OPL Fleet Bridge.app"
ln -s /Applications "$stage_dmg/Applications"
hdiutil create -quiet -format UDZO -volname "OPL Fleet Bridge" -srcfolder "$stage_dmg" "$staging/OPL-Fleet-Bridge.dmg"
/usr/bin/codesign --force --timestamp ${codesign_keychain_args[@]+"${codesign_keychain_args[@]}"} --sign "$identity" "$staging/OPL-Fleet-Bridge.dmg"
/usr/bin/codesign --verify --strict "$staging/OPL-Fleet-Bridge.dmg"
if [[ ${#notary_args[@]} -gt 0 ]]; then
    notarize "$staging/OPL-Fleet-Bridge.dmg" "$staging/OPL-Fleet-Bridge.dmg"
    /usr/sbin/spctl -a -vvv --type open --context context:primary-signature "$staging/OPL-Fleet-Bridge.dmg"
fi
zip="OPL-Fleet-Bridge-v$version.zip"
mv "$staging/bridge.zip" "$staging/$zip"
if "$sparkle_signer" "${sparkle_auth_args[@]}" -p "$staging/$zip" > "$staging/$zip.signature"; then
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
    bash "$root/scripts/generate-release-notes.sh" "v$version" "$staging/release-notes.md" "$staging/sparkle-release-notes.md" "$staging/release-notes-receipt.json"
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
