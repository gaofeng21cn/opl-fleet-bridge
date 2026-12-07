#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
identity="${OPL_CODESIGN_IDENTITY:-Developer ID Application: FENG GAO (SVVC4TA784)}"
version="$(/usr/bin/plutil -extract version raw product-version.json)"
# Leave room for rebuilds of the same marketing version.
build="$(awk -F. '{ print $1 * 1000000 + $2 * 10000 + $3 * 100 }' <<< "$version")"
if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 ]]; then
    : "${OPL_NOTARY_PROFILE:?Set OPL_NOTARY_PROFILE for a formal release}"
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

/usr/bin/swift build --build-system native -c release
products="$(/usr/bin/swift build --build-system native -c release --show-bin-path)"
sparkle="$(find "$root/.build/artifacts" -path '*/macos-arm64_x86_64/Sparkle.framework' -print -quit)"
test -d "$sparkle"
sparkle_tools="$root/.build/artifacts/sparkle/Sparkle/bin"
sparkle_signer="${OPL_SPARKLE_SIGN_UPDATE:-$sparkle_tools/sign_update}"
sparkle_account="${OPL_BRIDGE_SPARKLE_ACCOUNT:-opl-fleet-bridge}"

npm ci --prefix "$link"
npm run build --prefix "$link"
npm prune --omit=dev --prefix "$link"

app="$staging/OPL Fleet Bridge.app"
contents="$app/Contents"
resources="$contents/Resources"
helpers="$contents/Helpers"
gateway="$helpers/OPL Gateway Companion.app"
sign() { /usr/bin/codesign --force --timestamp --options runtime --sign "$identity" "$@"; }
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$helpers" "$resources/link-host" "$resources/companion" \
    "$gateway/Contents/MacOS" "$gateway/Contents/Resources"
install -m 755 "$products/OPLFleetBridge" "$contents/MacOS/OPLFleetBridge"
for product in OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin; do
    install -m 755 "$products/$product" "$helpers/$product"
done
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
install -m 755 "$products/CodexModelManager" "$gateway/Contents/MacOS/CodexModelManager"
install -m 755 "$products/CodexModelSync" "$gateway/Contents/MacOS/CodexModelSync"
cp -R modules/gateway/Resources/. "$gateway/Contents/Resources/"
/usr/bin/install_name_tool -add_rpath '@executable_path/../../../../Frameworks' "$gateway/Contents/MacOS/CodexModelManager"
cp macos/Resources/GatewayInfo.plist "$gateway/Contents/Info.plist"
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
    for product in OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin; do sign "$bundle_helpers/$product"; done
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
    xcrun notarytool submit "$submission" --keychain-profile "$OPL_NOTARY_PROFILE" --wait --output-format json |
        node -e 'const result = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
          console.log(JSON.stringify(result));
          if (result.status !== "Accepted") process.exit(1);'
    xcrun stapler staple "$staple_target"
    xcrun stapler validate "$staple_target"
}

if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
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
if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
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
/usr/bin/codesign --force --timestamp --sign "$identity" "$staging/OPL-Fleet-Bridge.dmg"
/usr/bin/codesign --verify --strict "$staging/OPL-Fleet-Bridge.dmg"
if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
    notarize "$staging/OPL-Fleet-Bridge.dmg" "$staging/OPL-Fleet-Bridge.dmg"
    /usr/sbin/spctl -a -vvv --type open --context context:primary-signature "$staging/OPL-Fleet-Bridge.dmg"
fi
zip="OPL-Fleet-Bridge-v$version.zip"
mv "$staging/bridge.zip" "$staging/$zip"
if "$sparkle_signer" --account "$sparkle_account" -p "$staging/$zip" > "$staging/$zip.signature"; then
    mv "$staging/$zip.signature" "$staging/zip.signature"
fi

if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 ]]; then
    expected_key="$(/usr/bin/plutil -extract SUPublicEDKey raw "$contents/Info.plist")"
    actual_key="$("$sparkle_tools/generate_keys" --account "$sparkle_account" -p)"
    if [[ "$actual_key" != "$expected_key" ]]; then
        echo "Sparkle Keychain account $sparkle_account does not match SUPublicEDKey." >&2
        exit 1
    fi
    feed_dir="$staging/feed"
    mkdir "$feed_dir"
    ln "$staging/OPL-Fleet-Bridge.dmg" "$feed_dir/OPL-Fleet-Bridge.dmg"
    releases="https://github.com/gaofeng21cn/opl-fleet-bridge/releases"
    "$sparkle_tools/generate_appcast" --account "$sparkle_account" --maximum-deltas 0 \
        --download-url-prefix "$releases/download/v$version/" \
        --full-release-notes-url "$releases/tag/v$version" "$feed_dir"
    "$sparkle_signer" --account "$sparkle_account" "$feed_dir/appcast.xml"
    "$sparkle_signer" --account "$sparkle_account" --verify "$feed_dir/appcast.xml"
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
    printf '%s\n' "$dist/appcast.xml"
fi
printf '%s\n' "$dist/OPL Fleet Bridge.app"
