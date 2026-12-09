import assert from "node:assert/strict";
import { chmod, readFile, stat, symlink, unlink } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { DEFAULT_HOST_CONFIG, loadHostConfig, normalizeHostConfig, saveHostConfig } from "../dist/config.js";
import { temporary } from "./helpers.ts";

test("Host config normalizes fields and accepts explicit overrides", async t => {
  const directory = await temporary(t);
  assert.deepEqual(await loadHostConfig(directory), DEFAULT_HOST_CONFIG);
  assert.equal(DEFAULT_HOST_CONFIG.approvalMode, "auto");
  assert.equal(normalizeHostConfig({ approvalMode: "manual" }).approvalMode, "manual");
  assert.equal(normalizeHostConfig({ desktopAutoConfigure: false, deskOrigin: "https://desk.example.test/" }).desktopAutoConfigure, false);
  assert.equal(normalizeHostConfig({ deskOrigin: "https://desk.example.test/" }).deskOrigin, "https://desk.example.test");
  assert.equal(normalizeHostConfig({ deskOrigin: "http://insecure.test" }).deskOrigin, DEFAULT_HOST_CONFIG.deskOrigin);
  assert.deepEqual(normalizeHostConfig({ schema: "future", remoteEnabled: false }), DEFAULT_HOST_CONFIG);
  const config = normalizeHostConfig({ remoteEnabled: "no", singleIconCooperation: false, relayOrigin: "http://example.test",
    enabledHarnesses: ["dsh", "unknown", "codex", "dsh", 1], accountEmail: "alice@example.test", password: "secret", token: "secret" });
  assert.deepEqual(config, { ...DEFAULT_HOST_CONFIG, enabledHarnesses: ["dsh", "codex"],
    singleIconCooperation: false, accountEmail: "a***@example.test" });
  await saveHostConfig(directory, config);
  assert.deepEqual(await loadHostConfig(directory), config);
  assert.deepEqual(await loadHostConfig(directory, { remoteEnabled: false, enabledHarnesses: [], relayOrigin: "https://example.test/" }),
    { ...config, remoteEnabled: false, enabledHarnesses: [], relayOrigin: "https://example.test" });
});

test("Host config uses a private file and rejects loose permissions and symlinks", async t => {
  const directory = await temporary(t);
  const file = join(directory, "config.json");
  await saveHostConfig(directory, { ...DEFAULT_HOST_CONFIG, enabledHarnesses: [], accountEmail: "alice@example.test" });
  assert.equal((await stat(file)).mode & 0o777, 0o600);
  assert.equal(JSON.parse(await readFile(file, "utf8")).accountEmail, "a***@example.test");
  await chmod(file, 0o640);
  await assert.rejects(loadHostConfig(directory), { code: "link_private_file_required" });
  await assert.rejects(saveHostConfig(directory, normalizeHostConfig({})), { code: "link_private_file_required" });
  await unlink(file);
  const otherDir = await temporary(t);
  await saveHostConfig(otherDir, normalizeHostConfig({}));
  await symlink(join(otherDir, "config.json"), file);
  await assert.rejects(loadHostConfig(directory), { code: "ELOOP" });
  await assert.rejects(saveHostConfig(directory, normalizeHostConfig({})), { code: "ELOOP" });
});
