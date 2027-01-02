import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import {
  configureFuelQuotaDeps,
  parseCookiesWithNativeCore,
  resolveFuelCoreBinary,
  type FuelProcessResult,
} from '../src/fuel-quota.ts';

function makeExecutable(filePath: string): void {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  fs.chmodSync(filePath, 0o755);
}

test('resolveFuelCoreBinary resolves env override, macOS .app Helpers, and Linux .build paths', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-fuel-core-'));
  try {
    const fakeHome = path.join(tmp, 'home');
    const fakeCwd = path.join(tmp, 'cwd');

    // macOS bundle layout: Contents/Resources/companion/src -> Contents/Helpers/opl-fuel-core
    const macSrcDir = path.join(tmp, 'App.app/Contents/Resources/companion/src');
    const macHelper = path.join(tmp, 'App.app/Contents/Helpers/opl-fuel-core');
    makeExecutable(macHelper);
    assert.equal(
      resolveFuelCoreBinary({ env: {}, homeDir: fakeHome, cwd: fakeCwd, moduleDir: macSrcDir }),
      macHelper,
    );

    // Explicit env override takes precedence over bundle path
    const overrideBin = path.join(tmp, 'custom/opl-fuel-core');
    makeExecutable(overrideBin);
    assert.equal(
      resolveFuelCoreBinary({ env: { OPL_FUEL_CORE_BIN: overrideBin }, homeDir: fakeHome, cwd: fakeCwd, moduleDir: macSrcDir }),
      overrideBin,
    );

    // Linux checkout layout: modules/fleet-host/src -> .build/linux/opl-pulse-fuel
    const linuxSrcDir = path.join(tmp, 'repo/modules/fleet-host/src');
    const linuxBin = path.join(tmp, 'repo/.build/linux/opl-pulse-fuel');
    makeExecutable(linuxBin);
    assert.equal(
      resolveFuelCoreBinary({ env: {}, homeDir: fakeHome, cwd: fakeCwd, moduleDir: linuxSrcDir }),
      linuxBin,
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('parseCookiesWithNativeCore runs asynchronously via deps.run and handles non-zero/timeout', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-fuel-async-'));
  const prevEnv = process.env.OPL_FUEL_CORE_BIN;
  try {
    const fakeBin = path.join(tmp, 'opl-fuel-core');
    makeExecutable(fakeBin);
    process.env.OPL_FUEL_CORE_BIN = fakeBin;

    const calls: Array<{ bin: string; args: string[]; timeoutMs: number }> = [];
    let nextResult: FuelProcessResult = {
      code: 0,
      timedOut: false,
      stdout: Buffer.from('SID=abc; HSID=xyz\n'),
      stderr: Buffer.alloc(0),
      stdoutTruncated: false,
    };

    configureFuelQuotaDeps({
      home: () => tmp,
      object: (v) => (v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : {}),
      string: (v) => (typeof v === 'string' && v.length > 0 ? v : undefined),
      array: (v) => (Array.isArray(v) ? v : []),
      run: async (bin, args, timeoutMs) => {
        calls.push({ bin, args, timeoutMs });
        return nextResult;
      },
      commandEnv: () => ({}),
      hasLocalFullDiskAccess: () => false,
    });

    const ok = await parseCookiesWithNativeCore('/tmp/Cookies.binarycookies', ['google.com']);
    assert.equal(ok, 'SID=abc; HSID=xyz');
    assert.equal(calls.length, 1);
    assert.equal(calls[0].bin, fakeBin);
    assert.deepEqual(calls[0].args, ['parse-cookies', '/tmp/Cookies.binarycookies', 'google.com']);
    assert.equal(calls[0].timeoutMs, 3000);

    nextResult = { code: 1, timedOut: false, stdout: Buffer.from('bad'), stderr: Buffer.alloc(0), stdoutTruncated: false };
    assert.equal(await parseCookiesWithNativeCore('/tmp/Cookies.binarycookies', ['google.com']), null);

    nextResult = { code: 0, timedOut: true, stdout: Buffer.from('SID=late'), stderr: Buffer.alloc(0), stdoutTruncated: false };
    assert.equal(await parseCookiesWithNativeCore('/tmp/Cookies.binarycookies', ['google.com']), null);
  } finally {
    if (prevEnv === undefined) delete process.env.OPL_FUEL_CORE_BIN;
    else process.env.OPL_FUEL_CORE_BIN = prevEnv;
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
