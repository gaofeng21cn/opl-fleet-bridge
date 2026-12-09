#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

function fail(message) {
  console.error(`VALIDATION FAILED: ${message}`);
  process.exit(1);
}

// 1. Strict multi-surface version anti-drift check
const syncRes = spawnSync(process.execPath, [path.join(root, "scripts/sync-version.mjs"), "--check"], {
  cwd: root,
  stdio: "inherit",
});
if (syncRes.status !== 0) {
  process.exit(syncRes.status ?? 1);
}

// 2. Sparkle auto-update contract on macos/Resources/Info.plist
const mainPlist = fs.readFileSync(path.join(root, "macos/Resources/Info.plist"), "utf8");
const expectedFeed = ["https:", "", "github.com/gaofeng21cn/opl-fleet-bridge/releases/latest/download/appcast.xml"].join("/");
const feedMatch = /<key>SUFeedURL<\/key>\s*<string>([^<]+)<\/string>/.exec(mainPlist);
if (!feedMatch || feedMatch[1].trim() !== expectedFeed) {
  fail(`macos/Resources/Info.plist SUFeedURL must equal ${expectedFeed}`);
}
if (!/<key>SUEnableAutomaticChecks<\/key>\s*<true\/>/.test(mainPlist)) {
  fail("macos/Resources/Info.plist must set SUEnableAutomaticChecks = true");
}
const keyMatch = /<key>SUPublicEDKey<\/key>\s*<string>([^<]+)<\/string>/.exec(mainPlist);
if (!keyMatch) {
  fail("macos/Resources/Info.plist is missing SUPublicEDKey");
}
const keyBytes = Buffer.from(keyMatch[1].trim(), "base64");
if (keyBytes.length !== 32) {
  fail(`SUPublicEDKey must decode to 32 bytes, got ${keyBytes.length}`);
}

// 3. Ensure retired gaofeng21cn/opl-fleet-agent release URLs do not reappear in Windows updater surfaces
const retiredRepoRef = ["github.com", "gaofeng21cn", "opl-fleet-agent"].join("/");
const windowsCheckFiles = [
  "windows/pulse-fuel/src/OPLFleetAgent.Windows/WindowsProductIdentity.cs",
  "windows/pulse-fuel/tests/OPLFleetAgent.Windows.Tests/WindowsUpdateManagerTests.cs",
  "windows/pulse-fuel/installer/OPLFleetAgent.iss",
  "windows/pulse-fuel/scripts/generate-windows-appcast.ps1",
  "windows/pulse-fuel/README.md",
  "modules/pulse-fuel/Tests/windows-winsparkle-contract.test.sh",
];
for (const relPath of windowsCheckFiles) {
  const text = fs.readFileSync(path.join(root, relPath), "utf8");
  if (text.includes(retiredRepoRef) || text.includes('"gaofeng21cn/opl-fleet-agent"')) {
    fail(`${relPath} still references retired repository gaofeng21cn/opl-fleet-agent`);
  }
}

// 4. Ensure Package.swift pins opl-menubar-kit >= 0.10.1 and wires OPLPaths in AppConfiguration & FleetBridgeStore
const packageSwift = fs.readFileSync(path.join(root, "Package.swift"), "utf8");
const kitPinMatch = /opl-menubar-kit",\s*exact:\s*"(\d+)\.(\d+)\.(\d+)"/.exec(packageSwift);
if (!kitPinMatch) {
  fail("Package.swift must pin gaofeng21cn/opl-menubar-kit with exact version");
}
const [, kmaj, kmin, kpat] = kitPinMatch.map(Number);
if (kmaj === 0 && (kmin < 10 || (kmin === 10 && kpat < 1))) {
  fail(`Package.swift opl-menubar-kit pin (${kitPinMatch[0]}) must be >= 0.10.1`);
}

for (const relPath of [
  "modules/gateway/Sources/CodexModelCore/AppConfiguration.swift",
  "macos/OPLFleetBridgeKit/FleetBridgeStore.swift",
  "macos/OPLFleetBridgeApp/main.swift",
]) {
  const text = fs.readFileSync(path.join(root, relPath), "utf8");
  if (!text.includes("OPLPaths")) {
    fail(`${relPath} must use OPLPaths storage contract`);
  }
}

console.log("All OPL Fleet Bridge version, Sparkle, and OPLPaths contract checks passed.");
