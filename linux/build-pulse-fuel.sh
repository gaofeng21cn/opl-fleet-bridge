#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
core="$root/modules/pulse-fuel/Sources/OPLFleetAgentCore"
mkdir -p "$root/.build/linux"
sources=(CodexLogModels TokenEventParser AntigravityTokenEventParser UsageSource UsageMetrics SessionScanner AntigravitySessionScanner MultiSourceSessionScanner)
for i in "${!sources[@]}"; do sources[$i]="$core/${sources[$i]}.swift"; done
swiftc -swift-version 6 -O "$root/linux/PulseFuelMain.swift" "${sources[@]}" -o "$root/.build/linux/opl-pulse-fuel"
