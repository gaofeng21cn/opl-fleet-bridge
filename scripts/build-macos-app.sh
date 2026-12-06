#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
identity="${OPL_CODESIGN_IDENTITY:-Developer ID Application: FENG GAO (SVVC4TA784)}"
version="$(/usr/bin/plutil -extract version raw product-version.json)"
# Leave room for rebuilds of the same marketing version.
build="$(awk -F. '{ print $1 * 1000000 + $2 * 10000 + $3 * 100 }' <<< "$version")"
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
sparkle_signer="${OPL_SPARKLE_SIGN_UPDATE:-$root/.build/artifacts/sparkle/Sparkle/bin/sign_update}"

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

framework="$contents/Frameworks/Sparkle.framework"
sign "$framework/Versions/B/Autoupdate"
sign "$framework/Versions/B/Updater.app"
while IFS= read -r -d '' item; do sign "$item"; done < <(find "$framework" -name '*.xpc' -type d -print0)
sign "$framework"
while IFS= read -r -d '' item; do sign "$item"; done < <(find "$resources/link-host" -name '*.node' -type f -print0)
sign --entitlements macos/Resources/node-entitlements.plist "$helpers/node"
for product in OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin; do sign "$helpers/$product"; done
sign "$gateway/Contents/MacOS/CodexModelSync"
sign "$gateway"
sign "$app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"

/usr/bin/ditto -c -k --keepParent "$app" "$staging/bridge.zip"
if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$staging/bridge.zip" --keychain-profile "$OPL_NOTARY_PROFILE" --wait
    xcrun stapler staple "$app"
    python3 -c 'from pathlib import Path; Path(__import__("sys").argv[1]).unlink(missing_ok=True)' "$staging/bridge.zip"
    /usr/bin/ditto -c -k --keepParent "$app" "$staging/bridge.zip"
fi

if "$sparkle_signer" -p "$staging/bridge.zip" > "$staging/bridge.zip.signature" 2> "$staging/sparkle-signing.log"; then
    :
else
    python3 -c 'from pathlib import Path; Path(__import__("sys").argv[1]).unlink(missing_ok=True)' \
        "$staging/bridge.zip.signature"
fi

stage_dmg="$staging/dmg"
mkdir "$stage_dmg"
/usr/bin/ditto "$app" "$stage_dmg/OPL Fleet Bridge.app"
ln -s /Applications "$stage_dmg/Applications"
hdiutil create -quiet -format UDZO -volname "OPL Fleet Bridge" -srcfolder "$stage_dmg" "$staging/OPL-Fleet-Bridge.dmg"
/usr/bin/codesign --force --timestamp --sign "$identity" "$staging/OPL-Fleet-Bridge.dmg"
/usr/bin/codesign --verify --strict "$staging/OPL-Fleet-Bridge.dmg"
if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$staging/OPL-Fleet-Bridge.dmg" --keychain-profile "$OPL_NOTARY_PROFILE" --wait
    xcrun stapler staple "$staging/OPL-Fleet-Bridge.dmg"
fi
if [[ -d "$dist/OPL Fleet Bridge.app" ]]; then
    mv "$dist/OPL Fleet Bridge.app" "$staging/previous.app"
fi
mv "$app" "$dist/OPL Fleet Bridge.app"
mv -f "$staging/OPL-Fleet-Bridge.dmg" "$dist/OPL-Fleet-Bridge.dmg"
mv -f "$staging/bridge.zip" "$dist/OPL-Fleet-Bridge-v$version.zip"
if [[ -f "$staging/bridge.zip.signature" ]]; then
    mv -f "$staging/bridge.zip.signature" "$dist/OPL-Fleet-Bridge-v$version.zip.signature"
fi
printf '%s\n' "$dist/OPL Fleet Bridge.app" "$dist/OPL-Fleet-Bridge.dmg" "$dist/OPL-Fleet-Bridge-v$version.zip"
