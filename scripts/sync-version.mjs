#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const checkOnly = process.argv.includes("--check");

const productVersionFile = path.join(root, "product-version.json");
const productVersionDoc = JSON.parse(fs.readFileSync(productVersionFile, "utf8"));
const version = String(productVersionDoc.version ?? "").trim();
const semverMatch = /^(\d+)\.(\d+)\.(\d+)$/.exec(version);
if (!semverMatch) {
  console.error(`Invalid version "${version}" in product-version.json (expected X.Y.Z).`);
  process.exit(1);
}
const [major, minor, patch] = semverMatch.slice(1).map(Number);
const buildNumber = String(major * 1_000_000 + minor * 10_000 + patch * 100);

const mismatches = [];
const updated = [];

function applyUpdate(relPath, nextContent, currentContent) {
  if (nextContent === currentContent) return;
  if (checkOnly) {
    mismatches.push(relPath);
  } else {
    fs.writeFileSync(path.join(root, relPath), nextContent, "utf8");
    updated.push(relPath);
  }
}

function replacePlistKey(xml, key, expectedValue, relPath) {
  const re = new RegExp(`(<key>${key}</key>\\s*<string>)([^<]*)(</string>)`);
  if (!re.test(xml)) {
    throw new Error(`${relPath} is missing <key>${key}</key>`);
  }
  return xml.replace(re, `$1${expectedValue}$3`);
}

const plistTargets = [
  "macos/Resources/Info.plist",
  "macos/Resources/GatewayInfo.plist",
  "macos/Resources/PulseFuelHelperInfo.plist",
  "macos/Resources/HostHelperInfo.plist",
  "macos/Resources/FleetLinkHelperInfo.plist",
  "modules/fleet-host/Resources/Info.plist",
  "modules/fleet-link/Resources/OPLFleetLinkMenuBar/Info.plist",
  "modules/pulse-fuel/Resources/Info.plist",
];

for (const relPath of plistTargets) {
  const fullPath = path.join(root, relPath);
  const current = fs.readFileSync(fullPath, "utf8");
  let next = replacePlistKey(current, "CFBundleShortVersionString", version, relPath);
  next = replacePlistKey(next, "CFBundleVersion", buildNumber, relPath);
  applyUpdate(relPath, next, current);
}

const jsonTopVersionTargets = [
  "modules/fleet-host/package.json",
  "modules/fleet-host/plugins/gemini-supervisor/plugin.json",
  "modules/fleet-link/host/package.json",
  "modules/pulse-fuel/plugins/opl-fleet-agent/plugin.json",
];

for (const relPath of jsonTopVersionTargets) {
  const fullPath = path.join(root, relPath);
  const current = fs.readFileSync(fullPath, "utf8");
  const next = current.replace(/^(\s*"version"\s*:\s*")([^"]+)(")/m, `$1${version}$3`);
  if (!/^(\s*"version"\s*:\s*")([^"]+)(")/m.test(current)) {
    throw new Error(`${relPath} is missing top-level "version" field`);
  }
  applyUpdate(relPath, next, current);
}

const packageLockTargets = [
  "modules/fleet-host/package-lock.json",
  "modules/fleet-link/host/package-lock.json",
];

for (const relPath of packageLockTargets) {
  const fullPath = path.join(root, relPath);
  if (!fs.existsSync(fullPath)) continue;
  const current = fs.readFileSync(fullPath, "utf8");
  const parsed = JSON.parse(current);
  let mutated = false;
  if (parsed.version !== version) {
    parsed.version = version;
    mutated = true;
  }
  if (parsed.packages && parsed.packages[""] && parsed.packages[""].version !== version) {
    parsed.packages[""].version = version;
    mutated = true;
  }
  if (mutated) {
    const next = `${JSON.stringify(parsed, null, 2)}\n`;
    applyUpdate(relPath, next, current);
  }
}

const regexTargets = [
  {
    relPath: "modules/pulse-fuel/plugins/opl-fleet-agent/opl-package.json",
    re: /("identity"\s*:\s*\{[\s\S]*?"version"\s*:\s*")([^"]+)(")/,
    replacement: `$1${version}$3`,
  },
  {
    relPath: "modules/pulse-fuel/plugins/opl-fleet-agent/tests/fixtures/provider-telemetry.json",
    re: /("agent_version"\s*:\s*")([^"]+)(")/,
    replacement: `$1${version}$3`,
  },
  {
    relPath: "modules/pulse-fuel/Sources/OPLFleetAgentCore/FleetAgentProtocol.swift",
    re: /(public static let defaultAgentVersion\s*=\s*")([^"]+)(")/,
    replacement: `$1${version}$3`,
  },
  {
    relPath: "windows/pulse-fuel/src/OPLFleetAgent.Core/AmbientOps.cs",
    re: /(public const string DefaultAgentVersion\s*=\s*")([^"]+)(")/,
    replacement: `$1${version}$3`,
  },
  {
    relPath: "windows/pulse-fuel/src/OPLFleetAgent.Windows/OPLFleetAgent.Windows.csproj",
    re: /(<Version>)([^<]+)(<\/Version>)/,
    replacement: `$1${version}$3`,
  },
  {
    relPath: "windows/OPLFleetBridge.Tray/BridgeModels.cs",
    re: /(public string Version\s*\{\s*get;\s*init;\s*\}\s*=\s*")([^"]+)(")/,
    replacement: `$1${version}$3`,
  },
  {
    relPath: "windows/OPLFleetBridge.Tray/Program.cs",
    re: /(versionDoc\.RootElement\.GetProperty\("version"\)\.GetString\(\)\s*\?\?\s*")([^"]+)(")/,
    replacement: `$1${version}$3`,
  },
];

for (const target of regexTargets) {
  const fullPath = path.join(root, target.relPath);
  const current = fs.readFileSync(fullPath, "utf8");
  if (!target.re.test(current)) {
    throw new Error(`${target.relPath} did not match expected version pattern`);
  }
  const next = current.replace(target.re, target.replacement);
  applyUpdate(target.relPath, next, current);
}

if (checkOnly) {
  if (mismatches.length > 0) {
    console.error(
      `Version drift detected against product-version.json (${version} / build ${buildNumber}):\n` +
        mismatches.map((f) => `  - ${f}`).join("\n") +
        "\nRun `node scripts/sync-version.mjs` to synchronize.",
    );
    process.exit(1);
  }
  console.log(`Version check passed: all surfaces locked to ${version} (build ${buildNumber}).`);
} else {
  console.log(
    updated.length > 0
      ? `Synchronized ${updated.length} files to ${version} (build ${buildNumber}):\n` +
          updated.map((f) => `  - ${f}`).join("\n")
      : `All surfaces already synchronized to ${version} (build ${buildNumber}).`,
  );
}
