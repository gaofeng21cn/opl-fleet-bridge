#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"
dist="${OPL_MIGRATOR_OUTPUT:-$root/dist/legacy-migrators}"
identity="${OPL_CODESIGN_IDENTITY:-Developer ID Application: FENG GAO (SVVC4TA784)}"
mkdir -p "$dist"
staging="$(mktemp -d "$dist/.build.XXXXXX")"
trap '/bin/rm -rf "$staging"' EXIT

for arch in arm64 x86_64; do
    /usr/bin/swiftc -target "$arch-apple-macos12.0" -parse-as-library -O \
        "$script_dir/MigratorMain.swift" -o "$staging/migrator-$arch"
done
/usr/bin/lipo -create "$staging/migrator-arm64" "$staging/migrator-x86_64" -output "$staging/OPLFleetBridgeMigrator"

install_icon() {
    local source="$1" destination="$2" size
    if [[ "$source" == *.icns ]]; then
        /bin/cp "$source" "$destination"
        return
    fi
    local iconset="$staging/AppIcon.iconset"
    /bin/mkdir -p "$iconset"
    for size in 16 32 128 256 512; do
        /usr/bin/sips -z "$size" "$size" "$source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
        /usr/bin/sips -z "$((size * 2))" "$((size * 2))" "$source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    /usr/bin/iconutil -c icns "$iconset" -o "$destination"
}

build_one() {
    local slug="$1" name="$2" original="$3" icon="$4" fallback_version="$5" fallback_build="$6"
    local bundle="$staging/$slug/$name.app" asset="${name// /-}" plist version build appcast
    plist="$bundle/Contents/Info.plist"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
    /usr/bin/install -m 755 "$staging/OPLFleetBridgeMigrator" "$bundle/Contents/MacOS/OPLFleetBridgeMigrator"
    cp "$original" "$plist"
    /usr/bin/plutil -replace CFBundleExecutable -string OPLFleetBridgeMigrator "$plist"
    version="${OPL_MIGRATOR_VERSION:-$fallback_version}"
    build="${OPL_MIGRATOR_BUILD:-$fallback_build}"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$plist"
    /usr/bin/plutil -replace CFBundleVersion -string "$build" "$plist"
    /usr/bin/plutil -replace LSMinimumSystemVersion -string 14.0 "$plist"
    /usr/bin/plutil -replace LSUIElement -bool YES "$plist"
    /usr/bin/plutil -replace CFBundleIconFile -string AppIcon "$plist"
    install_icon "$icon" "$bundle/Contents/Resources/AppIcon.icns"
    /usr/bin/plutil -extract SUPublicEDKey raw "$plist" >/dev/null
    cp "$root/scripts/install-from-opl-app.sh" "$bundle/Contents/Resources/"
    /usr/bin/codesign --force --timestamp --options runtime --sign "$identity" "$bundle"
    /usr/bin/codesign --verify --deep --strict "$bundle"
    if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
        /usr/bin/ditto -c -k --keepParent "$bundle" "$staging/$slug/notary.zip"
        /usr/bin/xcrun notarytool submit "$staging/$slug/notary.zip" --keychain-profile "$OPL_NOTARY_PROFILE" --wait
        /usr/bin/xcrun stapler staple "$bundle"
        /bin/rm "$staging/$slug/notary.zip"
    fi
    /usr/bin/ditto -c -k --keepParent "$bundle" "$staging/$slug/$asset.zip"
    local dmg_root="$staging/$slug/dmg-root"
    /bin/mkdir "$dmg_root"
    /usr/bin/ditto "$bundle" "$dmg_root/$name.app"
    /usr/bin/hdiutil create -quiet -format UDZO -volname "$name" -srcfolder "$dmg_root" "$staging/$slug/$asset.dmg"
    /bin/rm -rf "$dmg_root"
    /usr/bin/codesign --force --timestamp --sign "$identity" "$staging/$slug/$asset.dmg"
    /usr/bin/codesign --verify --strict "$staging/$slug/$asset.dmg"
    if [[ -n "${OPL_NOTARY_PROFILE:-}" ]]; then
        /usr/bin/xcrun notarytool submit "$staging/$slug/$asset.dmg" --keychain-profile "$OPL_NOTARY_PROFILE" --wait
        /usr/bin/xcrun stapler staple "$staging/$slug/$asset.dmg"
    fi

    # The existing release lanes own the original private keys and appcasts.
    if [[ -n "${OPL_LEGACY_SPARKLE_SIGNER:-}" ]]; then
        appcast="$staging/$slug/$slug-migrator.signature"
        "$OPL_LEGACY_SPARKLE_SIGNER" "$slug" "$plist" "$staging/$slug/$asset.dmg" > "$appcast"
    fi
    /bin/mkdir -p "$dist/$slug"
    /usr/bin/ditto "$staging/$slug" "$dist/$slug"
    printf '%s\n' "$dist/$slug/$name.app"
}

for slug in "${@:-opl-fleet-host opl-fleet-agent opl-fleet-link opl-gateway-companion}"; do
    for item in $slug; do
        case "$item" in
            opl-fleet-host)
                build_one "$item" "OPL Fleet Host" "$root/modules/fleet-host/Resources/Info.plist" "$root/modules/fleet-host/Resources/AppIcon.icns" 0.3.8 308 ;;
            opl-fleet-agent)
                build_one "$item" "OPL Fleet Agent" "$root/modules/pulse-fuel/Resources/Info.plist" "$root/modules/pulse-fuel/Resources/AppIcon.png" 0.2.69 10069 ;;
            opl-fleet-link)
                build_one "$item" "OPL Fleet Link" "$root/modules/fleet-link/Resources/OPLFleetLinkMenuBar/Info.plist" "$root/modules/fleet-link/Resources/OPLFleetLinkMenuBar/AppIcon.png" 0.3.6 306 ;;
            opl-gateway-companion)
                build_one "$item" "OPL Gateway Companion" "$script_dir/GatewayLegacyInfo.plist" "$root/modules/gateway/Resources/AppIcon.png" 0.5.9 509 ;;
            *) printf 'Unknown legacy application: %s\n' "$item" >&2; exit 2 ;;
        esac
    done
done
