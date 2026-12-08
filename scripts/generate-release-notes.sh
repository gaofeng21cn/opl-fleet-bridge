#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tag="${1:-}"
if [[ -z "$tag" ]]; then
  version="$(/usr/bin/plutil -extract version raw "$root/product-version.json")"
  tag="v$version"
fi
output_notes="${2:-$root/dist/release-notes.md}"
sparkle_notes="${3:-$root/dist/sparkle-release-notes.md}"
receipt_out="${4:-$root/dist/release-notes-receipt.json}"
repo_slug="${GITHUB_REPOSITORY:-gaofeng21cn/opl-fleet-bridge}"

tmp_toolchain=""
cleanup() {
  if [[ -n "$tmp_toolchain" && -d "$tmp_toolchain" ]]; then
    rm -rf "$tmp_toolchain"
  fi
}
trap cleanup EXIT

writer_dir=""
for candidate in \
  "${OPL_RELEASE_TOOLCHAIN_DIR:-}/scripts/release-note-writer" \
  "$root/.opl-release-toolchain/scripts/release-note-writer" \
  "$root/../opl-release/scripts/release-note-writer"; do
  if [[ -n "$candidate" && -f "$candidate/generate-product-notes.mjs" ]]; then
    writer_dir="$candidate"
    break
  fi
done

if [[ -z "$writer_dir" ]]; then
  tmp_toolchain="$(mktemp -d)"
  git clone --depth 1 --branch v1 "https://github.com/${OPL_FAMILY_OWNER:-gaofeng21cn}/opl-release.git" "$tmp_toolchain" >/dev/null 2>&1
  writer_dir="$tmp_toolchain/scripts/release-note-writer"
fi

if [[ -z "${GITHUB_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
  GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"
  export GITHUB_TOKEN
fi

chmod +x "$root/scripts/generate-release-notes.sh" 2>/dev/null || true
node "$writer_dir/writer.mjs" --prepare >/dev/null 2>&1 || true
node "$writer_dir/generate-product-notes.mjs" \
  --repo-dir "$root" \
  --repo "$repo_slug" \
  --tag "$tag" \
  --product-name "OPL Fleet Bridge" \
  --distribution-profile "macos-sparkle" \
  --brew-cask "opl-fleet-bridge" \
  --dmg-name "OPL-Fleet-Bridge.dmg" \
  --output "$output_notes" \
  --sparkle-output "$sparkle_notes" \
  --receipt-output "$receipt_out"
