import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdir, readdir, readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { deflateRawSync, zstdCompressSync } from "node:zlib";
import {
  CrossDeskInstaller,
  readVerifiedCrossDeskInstallReceipt,
  resolveCrossDeskInstallReceiptPath,
  resolveCrossDeskRuntimeRoot,
  type CrossDeskRuntimeManifest,
} from "../dist/crossdesk-installer.js";
import { CrossDeskSidecarManager } from "../dist/crossdesk-sidecar.js";
import { readCrossDeskStatus } from "../dist/desktop.js";
import { LinkError } from "../dist/types.js";
import { temporary } from "./helpers.ts";

const MIRROR_ORIGIN = ["https:", "", "dl.medopl.com"].join("/");
const GITHUB_ORIGIN = ["https:", "", "github.com", "gaofeng21cn"].join("/");

function buildTarArchive(entries: Array<{ name: string; data: Buffer; mode?: number }>): Buffer {
  const blocks: Buffer[] = [];
  for (const entry of entries) {
    const header = Buffer.alloc(512, 0);
    header.write(entry.name, 0, Math.min(100, Buffer.byteLength(entry.name)), "utf8");
    header.write(((entry.mode ?? 0o755).toString(8)).padStart(7, "0") + "\0", 100, 8, "ascii");
    header.write("0000000\0", 108, 8, "ascii");
    header.write("0000000\0", 116, 8, "ascii");
    header.write(entry.data.length.toString(8).padStart(11, "0") + "\0", 124, 12, "ascii");
    header.write(Math.floor(Date.now() / 1000).toString(8).padStart(11, "0") + "\0", 136, 12, "ascii");
    header.fill(0x20, 148, 156);
    header[156] = "0".charCodeAt(0);
    header.write("ustar\0", 257, 6, "ascii");
    header.write("00", 263, 2, "ascii");
    let checksum = 0;
    for (let i = 0; i < 512; i += 1) checksum += header[i]!;
    header.write(checksum.toString(8).padStart(6, "0") + "\0 ", 148, 8, "ascii");
    blocks.push(header);
    blocks.push(entry.data);
    const pad = (512 - (entry.data.length % 512)) % 512;
    if (pad > 0) blocks.push(Buffer.alloc(pad, 0));
  }
  blocks.push(Buffer.alloc(1024, 0));
  return Buffer.concat(blocks);
}

function buildZipArchive(entries: Array<{ name: string; data: Buffer; deflate?: boolean }>): Buffer {
  const localParts: Buffer[] = [];
  const cdParts: Buffer[] = [];
  let offset = 0;

  for (const entry of entries) {
    const nameBuf = Buffer.from(entry.name, "utf8");
    const method = entry.deflate === false ? 0 : 8;
    const compData = method === 8 ? deflateRawSync(entry.data) : entry.data;

    const local = Buffer.alloc(30 + nameBuf.length);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0, 6);
    local.writeUInt16LE(method, 8);
    local.writeUInt16LE(0, 10);
    local.writeUInt16LE(0, 12);
    local.writeUInt32LE(0, 14);
    local.writeUInt32LE(compData.length, 18);
    local.writeUInt32LE(entry.data.length, 22);
    local.writeUInt16LE(nameBuf.length, 26);
    local.writeUInt16LE(0, 28);
    nameBuf.copy(local, 30);

    const cd = Buffer.alloc(46 + nameBuf.length);
    cd.writeUInt32LE(0x02014b50, 0);
    cd.writeUInt16LE(20, 4);
    cd.writeUInt16LE(20, 6);
    cd.writeUInt16LE(0, 8);
    cd.writeUInt16LE(method, 10);
    cd.writeUInt16LE(0, 12);
    cd.writeUInt16LE(0, 14);
    cd.writeUInt32LE(0, 16);
    cd.writeUInt32LE(compData.length, 20);
    cd.writeUInt32LE(entry.data.length, 24);
    cd.writeUInt16LE(nameBuf.length, 28);
    cd.writeUInt16LE(0, 30);
    cd.writeUInt16LE(0, 32);
    cd.writeUInt16LE(0, 34);
    cd.writeUInt16LE(0, 36);
    cd.writeUInt32LE(0, 38);
    cd.writeUInt32LE(offset, 42);
    nameBuf.copy(cd, 46);

    localParts.push(local, compData);
    cdParts.push(cd);
    offset += local.length + compData.length;
  }

  const cdBuf = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, cdBuf, eocd]);
}

function sha256Hex(buf: Buffer): string {
  return createHash("sha256").update(buf).digest("hex");
}

function makeFakeCrossDeskScript(deviceId = "667788990"): Buffer {
  return Buffer.from(`#!${process.execPath}
const fs = require("node:fs");
const args = process.argv.slice(2);
if (args.includes("--version")) {
  process.stdout.write("v0.1.0\\n");
  process.exit(0);
}
let statusFile = "";
for (let i = 0; i < args.length; i += 1) {
  if (args[i] === "--status-file" && args[i + 1]) statusFile = args[i + 1];
}
let pwd = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", c => { pwd += c; });
process.stdin.on("end", () => {
  if (statusFile) {
    fs.writeFileSync(statusFile, JSON.stringify({
      ok: true,
      running: true,
      connected: true,
      deviceId: ${JSON.stringify(deviceId)},
      serverHost: "desk.medopl.com",
      serverPort: 443,
      selfHosted: true,
      hasPassword: pwd.trim().length === 6,
      passwordApplied: true,
      pid: process.pid,
      updatedAt: new Date().toISOString()
    }));
  }
});
const timer = setInterval(() => {}, 5000);
process.on("SIGTERM", () => { clearInterval(timer); process.exit(0); });
`, "utf8");
}

test("CrossDeskInstaller downloads verified .tar.zst from dl.medopl.com, commits receipt after probe, and reaps old slots", async t => {
  const dir = await temporary(t);
  const sidecarDir = join(dir, "crossdesk-host");
  const oldSlotDir = join(resolveCrossDeskRuntimeRoot(sidecarDir), "0000111122223333");
  await mkdir(oldSlotDir, { recursive: true, mode: 0o700 });
  await writeFile(join(oldSlotDir, "stale.txt"), "old", "utf8");

  const scriptBuf = makeFakeCrossDeskScript();
  const tarZst = zstdCompressSync(buildTarArchive([{ name: "opl-crossdesk-host", data: scriptBuf, mode: 0o755 }]));
  const digest = sha256Hex(tarZst);
  const primaryUrl = `${MIRROR_ORIGIN}/fleet-bridge-releases/v1.2.2/opl-crossdesk-host-darwin-arm64.tar.zst`;

  const manifest: CrossDeskRuntimeManifest = {
    schema: "opl_crossdesk_runtime_manifest.v1",
    version: "1.2.2",
    platforms: {
      "darwin-arm64": {
        asset: "opl-crossdesk-host-darwin-arm64.tar.zst",
        format: "tar.zst",
        binary: "opl-crossdesk-host",
        sha256: digest,
        sizeBytes: tarZst.length,
      },
    },
  };

  const fetchedUrls: string[] = [];
  const statesSeen: string[] = [];
  const installer = new CrossDeskInstaller({
    sidecarDir,
    platform: "darwin",
    arch: "arm64",
    appVersion: "1.2.2",
    manifest,
    mirrorBaseUrl: MIRROR_ORIGIN,
    includeUpstreamFallback: false,
    onStateChange: snap => { statesSeen.push(snap.state); },
    fetchImplementation: async input => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      fetchedUrls.push(url);
      assert.equal(url, primaryUrl);
      return new Response(tarZst, {
        status: 200,
        headers: { "content-length": String(tarZst.length) },
      });
    },
  });

  const binaryPath = await installer.ensureInstalled();
  assert.deepEqual(fetchedUrls, [primaryUrl]);
  assert.ok(statesSeen.includes("downloading"));
  assert.ok(statesSeen.includes("verifying"));
  assert.equal(installer.snapshot().state, "installed");
  assert.equal(installer.snapshot().version, "v0.1.0");

  const readback = await readVerifiedCrossDeskInstallReceipt(sidecarDir, { platformKey: "darwin-arm64" });
  assert.ok(readback);
  assert.equal(readback.binaryPath, binaryPath);
  assert.equal(readback.receipt.sha256, digest);

  // Obsolete runtime slot must be reaped only after receipt readback succeeds (SM-R3)
  const slots = await readdir(resolveCrossDeskRuntimeRoot(sidecarDir));
  assert.deepEqual(slots, [digest.slice(0, 16)]);

  // Subsequent ensureInstalled() must be a zero-network hit
  const secondPath = await installer.ensureInstalled();
  assert.equal(secondPath, binaryPath);
  assert.equal(fetchedUrls.length, 1);
});

test("CrossDeskInstaller fails over from 503 mirror to fallback ZIP and rejects tampered SHA-256", async t => {
  const dir = await temporary(t);
  const sidecarDir = join(dir, "win-sidecar");
  const zipBytes = buildZipArchive([
    { name: "crossdesk-host/opl-crossdesk-host.exe", data: Buffer.from("MZ-FAKE-EXE", "utf8") },
    { name: "crossdesk-host/api.dll", data: Buffer.from("DLL-DATA", "utf8") },
  ]);
  const digest = sha256Hex(zipBytes);
  const primaryUrl = `${MIRROR_ORIGIN}/fleet-bridge-releases/v1.2.2/opl-crossdesk-host-win32-x64.zip`;
  const githubUrl = `${GITHUB_ORIGIN}/opl-fleet-bridge/releases/download/v1.2.2/opl-crossdesk-host-win32-x64.zip`;

  const manifest: CrossDeskRuntimeManifest = {
    version: "1.2.2",
    platforms: {
      "win32-x64": {
        asset: "opl-crossdesk-host-win32-x64.zip",
        format: "zip",
        binary: "opl-crossdesk-host.exe",
        sha256: digest,
        urls: [primaryUrl, githubUrl],
      },
    },
  };

  const calls: string[] = [];
  const installer = new CrossDeskInstaller({
    sidecarDir,
    platform: "win32",
    arch: "x64",
    manifest,
    includeUpstreamFallback: false,
    baseBackoffMs: 10,
    maxAttemptsPerUrl: 2,
    verifyBinaryExecution: false,
    fetchImplementation: async input => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      calls.push(url);
      if (url === primaryUrl) {
        return new Response("edge unavailable", { status: 503, headers: { "retry-after": "0" } });
      }
      return new Response(zipBytes, { status: 200 });
    },
  });

  const installedExe = await installer.ensureInstalled();
  assert.equal(calls.filter(u => u === primaryUrl).length, 2);
  assert.equal(calls.at(-1), githubUrl);
  assert.equal(await readFile(installedExe, "utf8"), "MZ-FAKE-EXE");

  // Verify tampered payload is rejected with crossdesk_download_failed / SHA-256 mismatch and zero receipt
  const badDir = join(dir, "tampered-sidecar");
  const tamperedInstaller = new CrossDeskInstaller({
    sidecarDir: badDir,
    platform: "win32",
    arch: "x64",
    manifest,
    includeUpstreamFallback: false,
    maxAttemptsPerUrl: 1,
    verifyBinaryExecution: false,
    fetchImplementation: async () => new Response(Buffer.from("tampered-bytes"), { status: 200 }),
  });
  await assert.rejects(() => tamperedInstaller.ensureInstalled(), (err: unknown) => {
    assert.ok(err instanceof LinkError);
    assert.match(err.message, /SHA-256 mismatch/);
    return true;
  });
  assert.equal(tamperedInstaller.snapshot().state, "failed");
  await assert.rejects(() => stat(resolveCrossDeskInstallReceiptPath(badDir)));
});

test("SM-R4(a): concurrent exclusive lock contention rejects competing writer with 409 while coalescing in-process callers", async t => {
  const dir = await temporary(t);
  const sidecarDir = join(dir, "lock-contention");
  const scriptBuf = makeFakeCrossDeskScript();
  const tarZst = zstdCompressSync(buildTarArchive([{ name: "opl-crossdesk-host", data: scriptBuf }]));
  const digest = sha256Hex(tarZst);
  const manifest: CrossDeskRuntimeManifest = {
    version: "1.2.2",
    platforms: {
      "darwin-arm64": {
        asset: "opl-crossdesk-host-darwin-arm64.tar.zst",
        format: "tar.zst",
        binary: "opl-crossdesk-host",
        sha256: digest,
      },
    },
  };

  let releaseDownload!: () => void;
  let downloadStarted!: () => void;
  const startedGate = new Promise<void>(resolve => { downloadStarted = resolve; });
  const holdGate = new Promise<void>(resolve => { releaseDownload = resolve; });

  const writerA = new CrossDeskInstaller({
    sidecarDir,
    platform: "darwin",
    arch: "arm64",
    manifest,
    includeUpstreamFallback: false,
    lockLeaseMs: 30_000,
    fetchImplementation: async () => {
      downloadStarted();
      await holdGate;
      return new Response(tarZst, { status: 200 });
    },
  });

  // In-process concurrent calls must share the exact same single-flight promise
  const pA1 = writerA.ensureInstalled();
  const pA2 = writerA.ensureInstalled();
  await startedGate;

  // Competing cross-process writer must reject immediately with crossdesk_install_busy (409)
  const writerB = new CrossDeskInstaller({
    sidecarDir,
    platform: "darwin",
    arch: "arm64",
    manifest,
    includeUpstreamFallback: false,
    lockLeaseMs: 30_000,
    fetchImplementation: async () => new Response(tarZst, { status: 200 }),
  });

  await assert.rejects(() => writerB.ensureInstalled(), (err: unknown) => {
    assert.ok(err instanceof LinkError);
    assert.equal(err.code, "crossdesk_install_busy");
    assert.equal(err.httpStatus, 409);
    return true;
  });

  releaseDownload();
  const [res1, res2] = await Promise.all([pA1, pA2]);
  assert.equal(res1, res2);
});

test("SM-R4(b): crashed holder / expired lease preemption, lease renewal, and stale staging cleanup resume idempotently", async t => {
  const dir = await temporary(t);
  const sidecarDir = join(dir, "crash-recovery");
  await mkdir(join(sidecarDir, "staging-crashed-001"), { recursive: true, mode: 0o700 });
  await writeFile(join(sidecarDir, "staging-crashed-001", "partial.bin"), "leftover", "utf8");

  // Simulate an expired lock left behind by a hung or crashed holder
  await writeFile(
    join(sidecarDir, "install.lock"),
    JSON.stringify({
      pid: process.pid,
      lockId: "stale-lock-0001",
      acquiredAtMs: 1_000,
      leaseExpiresAtMs: 2_000,
    }),
    { mode: 0o600 },
  );

  const scriptBuf = makeFakeCrossDeskScript();
  const tarZst = zstdCompressSync(buildTarArchive([{ name: "opl-crossdesk-host", data: scriptBuf }]));
  const digest = sha256Hex(tarZst);
  const manifest: CrossDeskRuntimeManifest = {
    version: "1.2.2",
    platforms: {
      "darwin-arm64": {
        asset: "opl-crossdesk-host-darwin-arm64.tar.zst",
        format: "tar.zst",
        binary: "opl-crossdesk-host",
        sha256: digest,
      },
    },
  };

  let clockMs = 10_000;
  let renewedLeaseObserved = false;
  const installer = new CrossDeskInstaller({
    sidecarDir,
    platform: "darwin",
    arch: "arm64",
    manifest,
    includeUpstreamFallback: false,
    checkLockPid: false,
    lockLeaseMs: 80,
    lockRenewMs: 20,
    now: () => clockMs,
    fetchImplementation: async () => {
      await new Promise(resolve => setTimeout(resolve, 65));
      clockMs += 100;
      const renewDeadlineMs = Date.now() + 500;
      while (Date.now() < renewDeadlineMs) {
        await new Promise(resolve => setTimeout(resolve, 15));
        const liveLock = JSON.parse(await readFile(join(sidecarDir, "install.lock"), "utf8")) as {
          lockId: string;
          leaseExpiresAtMs: number;
        };
        assert.notEqual(liveLock.lockId, "stale-lock-0001");
        if (liveLock.leaseExpiresAtMs > 10_080) {
          renewedLeaseObserved = true;
          break;
        }
      }
      return new Response(tarZst, { status: 200 });
    },
  });

  const installedBin = await installer.ensureInstalled();
  assert.equal(renewedLeaseObserved, true, "Active holder must renew lock lease across long downloads");
  assert.ok((await stat(installedBin)).isFile());
  await assert.rejects(() => stat(join(sidecarDir, "staging-crashed-001")), "Crashed staging dir must be swept");
  await assert.rejects(() => stat(join(sidecarDir, "install.lock")), "Lock must be released on completion");
});

test("SM-R4(c): mid-flight cancel seals epoch against late callbacks, and fresh boot does zero auto-download until explicit enable", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "host-data");
  await mkdir(dataDir, { mode: 0o700 });

  const scriptBuf = makeFakeCrossDeskScript("554433221");
  const tarZst = zstdCompressSync(buildTarArchive([{ name: "opl-crossdesk-host", data: scriptBuf }]));
  const digest = sha256Hex(tarZst);
  const manifest: CrossDeskRuntimeManifest = {
    version: "1.2.2",
    platforms: {
      "darwin-arm64": {
        asset: "opl-crossdesk-host-darwin-arm64.tar.zst",
        format: "tar.zst",
        binary: "opl-crossdesk-host",
        sha256: digest,
      },
    },
  };

  let fetchCount = 0;
  let probeStarted!: () => void;
  let releaseLateProbe!: () => void;
  const probeGate = new Promise<void>(resolve => { probeStarted = resolve; });
  const lateProbeFinish = new Promise<void>(resolve => { releaseLateProbe = resolve; });

  const env: NodeJS.ProcessEnv = {
    ...process.env,
    HOME: dir,
    XDG_CACHE_HOME: join(dir, ".xdg"),
    OPL_CROSSDESK_HOST_BIN: "",
    PATH: "",
  };
  const manager = new CrossDeskSidecarManager({
    dataDir,
    mode: "embedded",
    platform: "darwin",
    arch: "arm64",
    home: dir,
    hostDir: dir,
    env,
    legacyBinaryOverride: null,
    allowOnDemandDownload: false,
    installerOptions: {
      manifest,
      includeUpstreamFallback: false,
      fetchImplementation: async () => {
        fetchCount += 1;
        return new Response(tarZst, { status: 200 });
      },
      probeBinary: async () => {
        probeStarted();
        await lateProbeFinish;
        return "v0.1.0";
      },
    },
  });
  t.after(async () => { await manager.stop(); });

  // 1. Fresh boot check: hasLocalRuntimeAvailable() is false and start({ downloadIfMissing: false }) must NOT hit network
  assert.equal(await manager.hasLocalRuntimeAvailable(), false);
  const bootStatus = await manager.start({ downloadIfMissing: false });
  assert.equal(fetchCount, 0);
  assert.equal(bootStatus.running, false);
  assert.equal(bootStatus.installState, "not_installed");

  const initialCrossDesk = await readCrossDeskStatus({
    dataDir,
    platform: "darwin",
    home: dir,
    env,
    sidecarStatus: bootStatus,
    binaryOverride: null,
    sidecarBinaryOverride: null,
  });
  assert.equal(initialCrossDesk.installed, false);
  assert.equal(initialCrossDesk.installState, "not_installed");

  // 2. Explicit enable begins download/verify, then stop()/cancel() arrives before probe finishes
  const enablePromise = manager.start({ downloadIfMissing: true });
  await probeGate;
  assert.equal(fetchCount, 1);

  const cancelPromise = manager.stop();
  releaseLateProbe();
  await Promise.all([enablePromise, cancelPromise]);

  // Late probe completion after cancel() must NOT commit install-receipt.json or leave state as installed
  assert.equal(manager.installer.snapshot().state, "not_installed");
  await assert.rejects(() => stat(resolveCrossDeskInstallReceiptPath(manager.sidecarDir)));
});
