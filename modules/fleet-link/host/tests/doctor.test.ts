import assert from "node:assert/strict";
import { chmod } from "node:fs/promises";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { DEFAULT_HOST_CONFIG, saveHostConfig } from "../dist/config.js";
import { temporary } from "./helpers.ts";

const cli = fileURLToPath(new URL("../dist/cli.js", import.meta.url));

async function runDoctor(dataDir: string) {
  const child = spawn(process.execPath, [cli, "doctor", "--data-dir", dataDir, "--json"], { stdio: ["ignore", "pipe", "pipe"] });
  let stdout = "";
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", value => { stdout += value; });
  await once(child, "close");
  return { code: child.exitCode, value: JSON.parse(stdout) };
}

test("doctor reports a healthy local-only host", async t => {
  const dataDir = await temporary(t);
  await saveHostConfig(dataDir, { ...DEFAULT_HOST_CONFIG, remoteEnabled: false, enabledHarnesses: [] });
  const result = await runDoctor(dataDir);
  assert.equal(result.code, 0);
  assert.equal(result.value.healthy, true);
});

test("doctor exits 1 for an unsafe data directory", async t => {
  const dataDir = await temporary(t);
  await saveHostConfig(dataDir, { ...DEFAULT_HOST_CONFIG, remoteEnabled: false, enabledHarnesses: [] });
  await chmod(dataDir, 0o755);
  const result = await runDoctor(dataDir);
  assert.equal(result.code, 1);
  assert.equal(result.value.healthy, false);
  assert.match(result.value.issues.join("\n"), /0700/);
});

