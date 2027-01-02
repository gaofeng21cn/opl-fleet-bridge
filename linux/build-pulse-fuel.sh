#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$root/.build/linux"
cargo build --release --manifest-path "$root/native/fleet-core/Cargo.toml" --bin opl-fuel-core
install -m 0755 "$root/native/fleet-core/target/release/opl-fuel-core" "$root/.build/linux/opl-pulse-fuel"
