#!/bin/bash
set -euo pipefail
umask 022

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
https_scheme="https"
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
# Embedded archive shipped inside Apple Silicon OPL App / OPL Studio defaults to arm64-only (~6-7 MB).
embedded_arch="${OPL_BRIDGE_EMBEDDED_ARCH:-arm64}"
if [[ " ${build_archs[*]} " != *" $embedded_arch "* ]]; then
    embedded_arch="${build_archs[0]}"
fi

node_version="${OPL_BRIDGE_NODE_VERSION:-26.13.1}"
bundle_fat_node="${OPL_BRIDGE_BUNDLE_NODE:-0}"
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

# Overlap LLM release-notes generation with Swift/Rust compilation and Apple notarization.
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
    /usr/bin/strip -x "$output"
    verify_arches "$output" "${build_archs[@]}"
}
for product_name in OPLFleetBridge OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin CodexModelManager CodexModelSync; do
    stage_swift_binary "$product_name"
done

# Build universal2 native Rust Fleet Core helpers (opl-host-exec, opl-remote-worker, opl-runtime-bootstrap).
rust_target_dirs=()
for build_arch in "${build_archs[@]}"; do
    case "$build_arch" in
        arm64) rust_target="aarch64-apple-darwin" ;;
        x86_64) rust_target="x86_64-apple-darwin" ;;
    esac
    if command -v rustup >/dev/null 2>&1; then
        rustup target list --installed | grep -qx "$rust_target" || rustup target add "$rust_target"
    fi
    cargo build --release --manifest-path "$root/native/fleet-core/Cargo.toml" --target "$rust_target"
    rust_target_dirs+=("$root/native/fleet-core/target/$rust_target/release")
done
rust_helper_names=(opl-host-exec opl-remote-worker opl-runtime-bootstrap)
stage_rust_binary() {
    local binary_name="$1"
    local inputs=()
    local tdir
    for tdir in "${rust_target_dirs[@]}"; do
        test -x "$tdir/$binary_name"
        inputs+=("$tdir/$binary_name")
    done
    local output="$universal_products/$binary_name"
    if [[ ${#inputs[@]} -eq 1 ]]; then
        install -m 755 "${inputs[0]}" "$output"
    else
        /usr/bin/lipo -create "${inputs[@]}" -output "$output"
        chmod 755 "$output"
    fi
    /usr/bin/strip -x "$output" 2>/dev/null || true
    verify_arches "$output" "${build_archs[@]}"
}
for rust_name in "${rust_helper_names[@]}"; do
    stage_rust_binary "$rust_name"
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

# Build self-contained production JS bundle (pure-JS werift WebRTC, zero node_modules, zero wrtc native addons).
if [[ ! -x "$link/node_modules/.bin/tsc" || "${OPL_BRIDGE_RELEASE:-0}" == 1 ]]; then
    npm ci --no-audit --no-fund --prefix "$link"
fi
npm run build:bundle --prefix "$link"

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
for helper_binary in OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin "${rust_helper_names[@]}"; do
    install -m 755 "$products/$helper_binary" "$helpers/$helper_binary"
done
/usr/bin/ditto "$sparkle" "$contents/Frameworks/Sparkle.framework"
cp macos/Resources/Info.plist "$contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "$build" "$contents/Info.plist"
cp macos/Resources/AppIcon.icns "$resources/AppIcon.icns"
install -m 755 scripts/install-from-opl-app.sh "$resources/install-from-opl-app.sh"
cp -R modules/fleet-host/{src,bin,profiles,plugins,package.json} "$resources/companion/"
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

cp -R "$link/bundle"/{dist,vendor,package.json} "$resources/link-host/"
node -e 'console.log(JSON.stringify({appVersion:process.argv[1],appBuild:process.argv[2]}))' "$version" "$build" > "$resources/link-host/build-info.json"

try_strip_prebuilt() {
    local target="$1" work_copy="${1}.work.$$" tmp_out="${1}.stripped.$$"
    /bin/cp "$target" "$work_copy"
    /usr/bin/codesign --remove-signature "$work_copy" 2>/dev/null || true
    if /usr/bin/strip -x "$work_copy" -o "$tmp_out" 2>/dev/null && [[ -s "$tmp_out" ]]; then
        chmod 755 "$tmp_out"
        /bin/mv -f "$tmp_out" "$target"
    fi
    /bin/rm -f "$tmp_out" "$work_copy"
}

# Embed SHA-256-pinned single-arch Node runtime manifest (eliminating the 283.71 MB universal2 fat Node binary
# from Contents/Helpers/node; opl-runtime-bootstrap resolves system/OPL Node or hydrates verified single-arch Node on demand).
base="${https_scheme}://nodejs.org/dist/v$node_version"
cached_shasums="$runtime_cache/node-v${node_version}-SHASUMS256.txt"
shasums_file="$staging/SHASUMS256.txt"
if [[ -s "$cached_shasums" ]]; then
    /bin/cp "$cached_shasums" "$shasums_file"
else
    fetch_file "$base/SHASUMS256.txt" "$shasums_file"
    cache_store_atomic "$shasums_file" "$cached_shasums"
fi
node - "$node_version" "$shasums_file" > "$resources/node-runtime-manifest.json" <<'JS'
const fs = require("node:fs");
const [version, shasumsPath] = process.argv.slice(2);
const lines = fs.readFileSync(shasumsPath, "utf8").split(/\r?\n/);
const digests = new Map();
for (const line of lines) {
  const m = /^([0-9a-fA-F]{64})\s+\*?(\S+)$/.exec(line.trim());
  if (m) digests.set(m[2], m[1].toLowerCase());
}
const mirrorBase = ["https:", "", "dl.medopl.com", "toolchain", "node", `v${version}`].join("/");
const officialBase = ["https:", "", "nodejs.org", "dist", `v${version}`].join("/");
const targets = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"];
const platforms = {};
for (const key of targets) {
  const archive = `node-v${version}-${key}.tar.gz`;
  const sha256 = digests.get(archive);
  if (!sha256) {
    console.error(`Missing SHA-256 entry for ${archive} in SHASUMS256.txt`);
    process.exit(1);
  }
  platforms[key] = {
    archive,
    sha256,
    urls: [`${mirrorBase}/${archive}`, `${officialBase}/${archive}`],
  };
}
console.log(JSON.stringify({
  schema: "opl_node_runtime_manifest.v1",
  version,
  platforms,
}, null, 2));
JS

if [[ -n "${OPL_BRIDGE_NODE_BINARY:-}" ]]; then
    test -x "$OPL_BRIDGE_NODE_BINARY"
    verify_arches "$OPL_BRIDGE_NODE_BINARY" "${build_archs[@]}"
    install -m 755 "$OPL_BRIDGE_NODE_BINARY" "$helpers/node"
    try_strip_prebuilt "$helpers/node"
    verify_arches "$helpers/node" "${build_archs[@]}"
elif [[ "$bundle_fat_node" == "1" ]]; then
    node_inputs=()
    for build_arch in "${build_archs[@]}"; do
        node_arch="$build_arch"
        [[ "$build_arch" != x86_64 ]] || node_arch=x64
        archive="node-v$node_version-darwin-$node_arch.tar.gz"
        expected_node_sha="$(awk -v name="$archive" '$2 == name || $2 == ("*" name) { print $1; exit }' "$shasums_file")"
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
        try_strip_prebuilt "$staging/${archive%.tar.gz}/bin/node"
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

# Build standalone signed on-demand opl-crossdesk-host-darwin-{arm64,x64}.tar.zst archives
# and embed their SHA-256-pinned manifest into Resources/link-host/crossdesk-runtime-manifest.json
# (removing the 29.8 MB binary from inside OPL Fleet Bridge.app).
crossdesk_manifest="$root/scripts/crossdesk-host-manifest.json"
crossdesk_runtime_manifest="opl-crossdesk-host.manifest.json"
crossdesk_assets=()
crossdesk_notary_dir="$staging/crossdesk-notary"
mkdir -p "$crossdesk_notary_dir"
if [[ "${OPL_BRIDGE_SKIP_CROSSDESK_HOST:-0}" != 1 && -f "$crossdesk_manifest" ]]; then
    host_uname_arch="$(uname -m)"
    for build_arch in "${build_archs[@]}"; do
        cd_arch="$build_arch"
        [[ "$build_arch" != x86_64 ]] || cd_arch=x64
        crossdesk_arch_key="macos-$cd_arch"
        darwin_platform_key="darwin-$cd_arch"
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
            cd_extract="$staging/crossdesk-extract-$darwin_platform_key"
            cd_pack_dir="$staging/crossdesk-pack-$darwin_platform_key"
            mkdir -p "$cd_extract" "$cd_pack_dir"
            tar -xzf "$cd_archive" -C "$cd_extract"
            cd_bin="$(find "$cd_extract" -type f -name "$cd_entry" -print -quit)"
            test -n "$cd_bin"
            /usr/bin/lipo "$cd_bin" -verify_arch "$build_arch"
            install -m 755 "$cd_bin" "$cd_pack_dir/opl-crossdesk-host"
            try_strip_prebuilt "$cd_pack_dir/opl-crossdesk-host"
            sign "$cd_pack_dir/opl-crossdesk-host"
            /usr/bin/codesign --verify --strict "$cd_pack_dir/opl-crossdesk-host"
            if [[ "$build_arch" == "$host_uname_arch" ]]; then
                "$cd_pack_dir/opl-crossdesk-host" --version | grep -q 'v'
            fi
            mkdir -p "$crossdesk_notary_dir/$darwin_platform_key"
            /bin/cp "$cd_pack_dir/opl-crossdesk-host" "$crossdesk_notary_dir/$darwin_platform_key/opl-crossdesk-host"
            cd_out_asset="opl-crossdesk-host-${darwin_platform_key}.tar.zst"
            COPYFILE_DISABLE=1 tar -cf - -C "$cd_pack_dir" opl-crossdesk-host | zstd -q -T0 --ultra -22 -o "$staging/$cd_out_asset"
            crossdesk_assets+=("$cd_out_asset")
        fi
    done

    if [[ ${#crossdesk_assets[@]} -gt 0 ]]; then
        node - "$version" "$staging" "$crossdesk_manifest" "${crossdesk_assets[@]}" > "$staging/$crossdesk_runtime_manifest" <<'JS'
const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");

const [version, stagingDir, upstreamManifestPath, ...assets] = process.argv.slice(2);
const mirrorBase = ["https:", "", "dl.medopl.com"].join("/");
const githubOrg = ["https:", "", "github.com", "gaofeng21cn"].join("/");
const platforms = {};

for (const asset of assets) {
  const m = /^opl-crossdesk-host-(darwin-(?:arm64|x64))\.tar\.zst$/.exec(asset);
  if (!m) continue;
  const key = m[1];
  const fullPath = path.join(stagingDir, asset);
  const bytes = fs.readFileSync(fullPath);
  const sha256 = crypto.createHash("sha256").update(bytes).digest("hex");
  platforms[key] = {
    version: `v${version}`,
    asset,
    format: "tar.zst",
    binary: "opl-crossdesk-host",
    sha256,
    sizeBytes: bytes.length,
    urls: [
      `${mirrorBase}/fleet-bridge-releases/v${version}/${asset}`,
      `${mirrorBase}/fleet-bridge-releases/download/v${version}/${asset}`,
      `${githubOrg}/opl-fleet-bridge/releases/download/v${version}/${asset}`,
    ],
  };
}

try {
  const upstream = JSON.parse(fs.readFileSync(upstreamManifestPath, "utf8"));
  const win = upstream?.platforms?.["windows-x64"];
  if (win?.sha256) {
    const winTag = upstream.tag || "v0.2.0";
    const winAsset = win.asset || "opl-crossdesk-host-windows-x64.zip";
    platforms["win32-x64"] = {
      version: winTag,
      asset: "opl-crossdesk-host-win32-x64.zip",
      format: "zip",
      binary: win.binary || "opl-crossdesk-host.exe",
      sha256: String(win.sha256).toLowerCase(),
      urls: [
        `${mirrorBase}/fleet-bridge-releases/v${version}/opl-crossdesk-host-win32-x64.zip`,
        `${mirrorBase}/fleet-bridge-releases/download/v${version}/opl-crossdesk-host-win32-x64.zip`,
        `${githubOrg}/opl-fleet-bridge/releases/download/v${version}/opl-crossdesk-host-win32-x64.zip`,
        `${mirrorBase}/crossdesk-host-releases/${winTag}/${winAsset}`,
        win.url || `${githubOrg}/opl-crossdesk-host/releases/download/${winTag}/${winAsset}`,
      ],
    };
  }
} catch {}

console.log(JSON.stringify({
  schema: "opl_crossdesk_runtime_manifest.v1",
  version,
  platforms,
}, null, 2));
JS
        /bin/cp "$staging/$crossdesk_runtime_manifest" "$resources/link-host/crossdesk-runtime-manifest.json"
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
    for product in OPLPulseFuelPlugin OPLFleetLinkPlugin OPLFleetHostPlugin "${rust_helper_names[@]}"; do
        sign "$bundle_helpers/$product"
    done
    sign "$bundle_gateway/Contents/MacOS/CodexModelSync"
    sign "$bundle_gateway"
    sign "$bundle"
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$bundle"
}

verify_app_bundle() {
    local bundle="$1" variant="$2"
    local check_bin expected_archs=()
    if [[ "$variant" == "embedded" ]]; then
        expected_archs=("$embedded_arch")
    else
        expected_archs=("${build_archs[@]}")
    fi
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
        "$bundle/Contents/Helpers/opl-host-exec" \
        "$bundle/Contents/Helpers/opl-remote-worker" \
        "$bundle/Contents/Helpers/opl-runtime-bootstrap" \
        "$bundle/Contents/Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelManager" \
        "$bundle/Contents/Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelSync"; do
        verify_arches "$check_bin" "${expected_archs[@]}"
    done
    test ! -e "$bundle/Contents/Helpers/opl-crossdesk-host"
    test ! -d "$bundle/Contents/Resources/link-host/node_modules"
    test -f "$bundle/Contents/Resources/link-host/dist/cli.js"
    test -f "$bundle/Contents/Resources/link-host/vendor/dsh-remote/rtc.mjs"
    test -f "$bundle/Contents/Resources/node-runtime-manifest.json"
    if [[ "$variant" == "standalone" && ( -n "${OPL_BRIDGE_NODE_BINARY:-}" || "$bundle_fat_node" == "1" ) ]]; then
        test -x "$bundle/Contents/Helpers/node"
        verify_arches "$bundle/Contents/Helpers/node" "${build_archs[@]}"
    else
        test ! -e "$bundle/Contents/Helpers/node"
        if [[ "$variant" == "embedded" && ${#build_archs[@]} -gt 1 && "$embedded_arch" == "arm64" ]]; then
            ! /usr/bin/lipo "$bundle/Contents/MacOS/OPLFleetBridge" -verify_arch x86_64 2>/dev/null
        fi
    fi
}

thin_bundle_to_arch() {
    local bundle="$1" target_arch="$2"
    local macho_file archs mode
    while IFS= read -r -d '' macho_file; do
        archs="$(/usr/bin/lipo -archs "$macho_file" 2>/dev/null || true)"
        if [[ -z "$archs" ]]; then
            continue
        fi
        if [[ " $archs " == *" $target_arch "* && "$archs" != "$target_arch" ]]; then
            mode="$(stat -f '%Lp' "$macho_file")"
            /usr/bin/lipo "$macho_file" -thin "$target_arch" -output "${macho_file}.thin"
            chmod "$mode" "${macho_file}.thin"
            /bin/mv -f "${macho_file}.thin" "$macho_file"
        fi
    done < <(find "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Frameworks" -type f -print0)
}

sign_app "$app"
verify_app_bundle "$app" standalone

embedded_dir="$staging/embedded"
embedded_app="$embedded_dir/OPL Fleet Bridge.app"
embedded_archive="OPL-Fleet-Bridge-Embedded.tar.zst"
embedded_manifest="OPL-Fleet-Bridge-Embedded.manifest.json"
mkdir "$embedded_dir"
/usr/bin/ditto "$app" "$embedded_app"
/bin/rm -f "$embedded_app/Contents/Helpers/node"
if [[ ${#build_archs[@]} -gt 1 ]]; then
    thin_bundle_to_arch "$embedded_app" "$embedded_arch"
    sign_app "$embedded_app"
else
    sign "$embedded_app"
fi
verify_app_bundle "$embedded_app" embedded

# Build and sign the DMG using ULMO (LZMA, macOS 11+; app targets macOS 14+) from the immutable signed $app
# so notarizing the DMG also notarizes $app's exact CDHash while cutting DMG download size significantly.
create_dmg_with_retry() {
    local src_dir="$1" out_dmg="$2" vol_name="$3" attempt
    for attempt in 1 2 3; do
        /bin/rm -f "$out_dmg"
        if hdiutil create -quiet -format ULMO -volname "$vol_name" -srcfolder "$src_dir" "$out_dmg"; then
            return 0
        fi
        echo "hdiutil create failed on attempt $attempt/3; cleaning residual state and retrying..." >&2
        /bin/rm -f "$out_dmg"
        hdiutil detach -force "/Volumes/$vol_name" >/dev/null 2>&1 || true
        sleep $((attempt * 2))
    done
    echo "ERROR: hdiutil create failed after 3 attempts for $out_dmg" >&2
    return 1
}

stage_dmg="$staging/dmg"
mkdir "$stage_dmg"
/usr/bin/ditto "$app" "$stage_dmg/OPL Fleet Bridge.app"
ln -s /Applications "$stage_dmg/Applications"
create_dmg_with_retry "$stage_dmg" "$staging/OPL-Fleet-Bridge.dmg" "OPL Fleet Bridge"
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
    COPYFILE_DISABLE=1 tar -cf - -C "$embedded_dir" "OPL Fleet Bridge.app" | zstd -q -T0 --ultra -22 -o "$staging/$embedded_archive"
    node --input-type=module - "$staging/$embedded_archive" "$embedded_archive" "$version" "$build" "$embedded_arch" > "$staging/$embedded_manifest" <<'JS'
import { createHash } from "node:crypto";
import { createReadStream, statSync } from "node:fs";

const [archivePath, archiveName, version, build, arch] = process.argv.slice(2);
const hash = createHash("sha256");
for await (const chunk of createReadStream(archivePath)) hash.update(chunk);
console.log(JSON.stringify({
  schema: "opl_fleet_bridge_embedded_bundle.v1",
  platform: "darwin",
  arch,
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
    notary_crossdesk_log="$staging/notary-crossdesk.log"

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

    notary_crossdesk_pid=""
    if [[ ${#crossdesk_assets[@]} -gt 0 ]]; then
        (
            /usr/bin/ditto -c -k --keepParent "$crossdesk_notary_dir" "$staging/crossdesk-notary.zip"
            submit_notary "$staging/crossdesk-notary.zip"
        ) >"$notary_crossdesk_log" 2>&1 &
        notary_crossdesk_pid="$!"
        bg_pids+=("$notary_crossdesk_pid")
    fi

    notary_failed=0
    if ! wait "$notary_embedded_pid"; then
        notary_failed=1
    fi
    cat "$notary_embedded_log"
    if ! wait "$notary_dmg_pid"; then
        notary_failed=1
    fi
    cat "$notary_dmg_log"
    if [[ -n "$notary_crossdesk_pid" ]]; then
        if ! wait "$notary_crossdesk_pid"; then
            notary_failed=1
        fi
        cat "$notary_crossdesk_log"
    fi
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

delta_assets=()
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

    # Fail-open hydrate up to 5 prior release DMGs so Sparkle generates tiny binary .delta packages.
    if command -v gh >/dev/null 2>&1 && [[ "${OPL_BRIDGE_SKIP_DELTAS:-0}" != 1 ]]; then
        repo_slug="${GITHUB_REPOSITORY:-gaofeng21cn/opl-fleet-bridge}"
        prev_tags="$(gh release list --repo "$repo_slug" --limit 10 --exclude-drafts --exclude-pre-releases --json tagName --jq '.[].tagName' 2>/dev/null || true)"
        hydrated_count=0
        while IFS= read -r prev_tag; do
            [[ -n "$prev_tag" && "$prev_tag" != "v$version" ]] || continue
            prev_dmg="$feed_dir/OPL-Fleet-Bridge-prev-${prev_tag}.dmg"
            if gh release download "$prev_tag" --repo "$repo_slug" --pattern "OPL-Fleet-Bridge.dmg" --output "$prev_dmg" 2>/dev/null && [[ -s "$prev_dmg" ]]; then
                hydrated_count=$((hydrated_count + 1))
                if [[ "$hydrated_count" -ge 5 ]]; then
                    break
                fi
            else
                /bin/rm -f "$prev_dmg"
            fi
        done <<< "$prev_tags"
        echo "Hydrated $hydrated_count prior release DMG(s) for Sparkle binary delta generation."
    fi

    ln "$staging/OPL-Fleet-Bridge.dmg" "$feed_dir/OPL-Fleet-Bridge.dmg"
    cp "$staging/sparkle-release-notes.md" "$feed_dir/OPL-Fleet-Bridge.md"
    releases="${https_scheme}://github.com/${GITHUB_REPOSITORY:-gaofeng21cn/opl-fleet-bridge}/releases"
    "$sparkle_tools/generate_appcast" "${sparkle_auth_args[@]}" \
        --maximum-versions 6 \
        --maximum-deltas 5 \
        --embed-release-notes \
        --download-url-prefix "$releases/download/v$version/" \
        --full-release-notes-url "$releases/tag/v$version" "$feed_dir"

    # Normalize space-containing *.delta filenames (GitHub Releases turns spaces into dots) and
    # retain only the newly published $build <item> (with its <sparkle:deltas> children intact) before signing appcast.xml.
    while IFS= read -r -d '' raw_delta; do
        raw_base="$(basename "$raw_delta")"
        safe_base="$(printf '%s' "$raw_base" | tr ' ' '-')"
        if [[ "$safe_base" != "$raw_base" ]]; then
            mv -f "$raw_delta" "$feed_dir/$safe_base"
        fi
        mv -f "$feed_dir/$safe_base" "$staging/$safe_base"
        delta_assets+=("$safe_base")
    done < <(find "$feed_dir" -maxdepth 1 -type f -name '*.delta' -print0)

    python3 - "$feed_dir/appcast.xml" "$build" "$releases/download/v$version/" <<'PY'
import sys
import urllib.parse
import xml.etree.ElementTree as ET

appcast_path, target_build, url_prefix = sys.argv[1:]
ns_uri = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", ns_uri)
tree = ET.parse(appcast_path)
root_el = tree.getroot()
channel = root_el.find("./channel")
if channel is not None:
    for item in list(channel.findall("item")):
        item_build = (item.findtext(f"{{{ns_uri}}}version") or "").strip()
        if item_build != target_build:
            channel.remove(item)
            continue
        deltas = item.find(f"{{{ns_uri}}}deltas")
        if deltas is not None:
            for enc in deltas.findall("enclosure"):
                raw_url = enc.get("url") or ""
                tail = urllib.parse.unquote(raw_url.rsplit("/", 1)[-1]).replace(" ", "-")
                enc.set("url", url_prefix + tail)
tree.write(appcast_path, encoding="utf-8", xml_declaration=True)
PY

    "$sparkle_signer" "${sparkle_auth_args[@]}" "$feed_dir/appcast.xml"
    "$sparkle_signer" "${sparkle_auth_args[@]}" --verify "$feed_dir/appcast.xml"
    mv "$feed_dir/appcast.xml" "$staging/appcast.xml"
    all_release_checksum_assets=(OPL-Fleet-Bridge.dmg "$zip" "$embedded_archive" "$embedded_manifest")
    if [[ ${#crossdesk_assets[@]} -gt 0 ]]; then
        all_release_checksum_assets+=("${crossdesk_assets[@]}" "$crossdesk_runtime_manifest")
    fi
    if [[ ${#delta_assets[@]} -gt 0 ]]; then
        all_release_checksum_assets+=("${delta_assets[@]}")
    fi
    (cd "$staging" && for asset in "${all_release_checksum_assets[@]}"; do
        shasum -a 256 "$asset" > "$asset.sha256"
    done)
fi

if [[ -d "$dist/OPL Fleet Bridge.app" ]]; then
    mv "$dist/OPL Fleet Bridge.app" "$staging/previous.app"
fi
mv "$app" "$dist/OPL Fleet Bridge.app"
output_assets=(OPL-Fleet-Bridge.dmg "$zip" "$embedded_archive" "$embedded_manifest")
if [[ ${#crossdesk_assets[@]} -gt 0 ]]; then
    output_assets+=("${crossdesk_assets[@]}" "$crossdesk_runtime_manifest")
fi
if [[ ${#delta_assets[@]} -gt 0 ]]; then
    output_assets+=("${delta_assets[@]}")
fi
for asset in "${output_assets[@]}"; do
    mv -f "$staging/$asset" "$dist/$asset"
    if [[ "${OPL_BRIDGE_RELEASE:-0}" == 1 && -f "$staging/$asset.sha256" ]]; then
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
