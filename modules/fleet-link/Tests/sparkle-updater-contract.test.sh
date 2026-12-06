#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"
INFO_PLIST="Resources/OPLFleetLinkMenuBar/Info.plist"
FEED_URL="https://github.com/gaofeng21cn/opl-fleet-link/releases/latest/download/appcast.xml"

plutil -lint "$INFO_PLIST" >/dev/null
python3 - "$INFO_PLIST" "$FEED_URL" <<'PY'
import base64
import plistlib
import sys

with open(sys.argv[1], "rb") as f:
    info = plistlib.load(f)
assert info["SUFeedURL"] == sys.argv[2]
assert len(base64.b64decode(info["SUPublicEDKey"], validate=True)) == 32
assert info["SUEnableAutomaticChecks"] is True
assert info["SUAutomaticallyUpdate"] is False
assert info["SUScheduledCheckInterval"] == 21600
PY

grep -Fq 'https://github.com/sparkle-project/Sparkle", from: "2.10.1"' Package.swift
grep -Fq '@executable_path/../Frameworks' Package.swift
swift package dump-package | python3 -c '
import json
import sys

targets = json.load(sys.stdin)["targets"]
sparkle_targets = [
    target["name"] for target in targets
    if any(dependency.get("product", [None])[0] == "Sparkle" for dependency in target["dependencies"])
]
assert sparkle_targets == ["OPLFleetLinkMenuBar"], sparkle_targets
'

grep -Fq 'opl-menubar-kit' Package.swift
grep -Fq 'OPLAppUpdater' Sources/OPLFleetLinkMenuBar/AppUpdater.swift
grep -Fq 'OPLMenuBarFooter' Sources/OPLFleetLinkMenuBar/MenuBarPanelView.swift
grep -Fq '@ObservedObject var updater: AppUpdater' Sources/OPLFleetLinkMenuBar/MenuBarPanelView.swift
grep -Fq 'MenuBarPanelView(store: store, updater: updater)' Sources/OPLFleetLinkMenuBar/OPLFleetLinkMenuBarApp.swift
for component in Sparkle.framework Installer.xpc Downloader.xpc Autoupdate Updater.app; do
  grep -Fq "$component" scripts/build-macos-app.sh
done
grep -Fq 'reusable-macos-sparkle-release.yml' .github/workflows/release.yml
grep -Fq 'release-assets/appcast.xml' .github/workflows/release.yml

ARTIFACTS="${OPL_LINK_SWIFT_SCRATCH:-$ROOT/.build}/artifacts"
if [[ ! -d "$ARTIFACTS" ]]; then
  swift package resolve ${OPL_LINK_SWIFT_SCRATCH:+--scratch-path "$OPL_LINK_SWIFT_SCRATCH"}
fi
GENERATE_APPCAST="$(find "$ARTIFACTS" -path '*/Sparkle/bin/generate_appcast' -type f -print -quit)"
if [[ ! -x "$GENERATE_APPCAST" ]]; then
  echo "Sparkle release tools missing under $ARTIFACTS. Run swift test with the same scratch path." >&2
  exit 1
fi
SIGN_UPDATE="$(dirname "$GENERATE_APPCAST")/sign_update"

TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/opl-fleet-link-sparkle-contract.XXXXXX")"
trap 'rm -rf "${TEMP_ROOT:?}"' EXIT
umask 077
swift -e '
import CryptoKit
import Foundation

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedString().write(
    to: directory.appendingPathComponent("test-key"), atomically: true, encoding: .utf8
)
try Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString().write(
    to: directory.appendingPathComponent("wrong-key"), atomically: true, encoding: .utf8
)
print(key.publicKey.rawRepresentation.base64EncodedString())
' "$TEMP_ROOT" > "$TEMP_ROOT/test-public-key"

STAGING="$TEMP_ROOT/staging"
FAKE_APP="$STAGING/OPL Fleet Link.app"
mkdir -p "$FAKE_APP/Contents/MacOS" "$TEMP_ROOT/feed"
cp "$INFO_PLIST" "$FAKE_APP/Contents/Info.plist"
plutil -replace SUPublicEDKey -string "$(cat "$TEMP_ROOT/test-public-key")" "$FAKE_APP/Contents/Info.plist"
cp /usr/bin/true "$FAKE_APP/Contents/MacOS/OPLFleetLinkMenuBar"
codesign --force --sign - "$FAKE_APP" >/dev/null 2>&1

DMG="$TEMP_ROOT/feed/OPL-Fleet-Link.dmg"
hdiutil create -volname "OPL Fleet Link" -srcfolder "$STAGING" -format UDZO "$DMG" >/dev/null
VERSION="$(plutil -extract CFBundleShortVersionString raw "$INFO_PLIST")"
BUILD="$(plutil -extract CFBundleVersion raw "$INFO_PLIST")"
PREFIX="https://github.com/gaofeng21cn/opl-fleet-link/releases/download/v$VERSION/"
"$GENERATE_APPCAST" --download-url-prefix "$PREFIX" --ed-key-file "$TEMP_ROOT/test-key" "$TEMP_ROOT/feed"

SIGNATURE="$(python3 - "$TEMP_ROOT/feed/appcast.xml" "$DMG" "$PREFIX" "$VERSION" "$BUILD" <<'PY'
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

appcast, dmg, prefix, version, build = sys.argv[1:]
ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
item, = ET.parse(appcast).findall("./channel/item")
assert item.findtext("sparkle:shortVersionString", namespaces=ns) == version
assert item.findtext("sparkle:version", namespaces=ns) == build
enclosure = item.find("enclosure")
assert enclosure.attrib["url"] == prefix + Path(dmg).name
assert enclosure.attrib["length"] == str(Path(dmg).stat().st_size)
print(enclosure.attrib[f"{{{ns['sparkle']}}}edSignature"])
PY
)"
"$SIGN_UPDATE" --ed-key-file "$TEMP_ROOT/test-key" --verify "$DMG" "$SIGNATURE"
if "$SIGN_UPDATE" --ed-key-file "$TEMP_ROOT/wrong-key" --verify "$DMG" "$SIGNATURE" >/dev/null 2>&1; then
  echo "Sparkle signature verification unexpectedly accepted a mismatched Ed25519 key." >&2
  exit 1
fi
echo "Verified the macOS Sparkle updater contract and signed appcast for v$VERSION ($BUILD)."
