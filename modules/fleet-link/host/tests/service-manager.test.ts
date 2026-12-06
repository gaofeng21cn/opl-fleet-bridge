import assert from "node:assert/strict";
import test from "node:test";
import { execFile } from "node:child_process";
import { readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { isLaunchAgentRunning, launchAgentPlist, manageService, normalizeServicePath, stableNodeExecutable, systemdServiceUnit } from "../dist/service-manager.js";
import { temporary } from "./helpers.ts";

const run = promisify(execFile);
const options = { node: process.execPath, cli: "/Applications/Link & Host/dist/cli.js",
  dataDir: "/Users/test/Link <data>", args: ["--local-only", "--harnesses", "codex,dsh"], path: "/usr/bin:/usr/local/bin", cwd: "/Users/test" };

test("launchd plist has correctly escaped arguments and can be parsed by plutil", async t => {
  const target = join(await temporary(t), "test.plist");
  const plist = launchAgentPlist(options);
  assert.match(plist, /com\.onepersonlab\.link-host/);
  assert.match(plist, /\/Applications\/Link &amp; Host\/dist\/cli.js/);
  assert.match(plist, /&lt;data&gt;/);
  assert.match(plist, /ProgramArguments/);
  assert.match(plist, /WorkingDirectory/);
  assert.match(plist, /<key>StandardOutPath<\/key><string>\/Users\/test\/Link &lt;data&gt;\/host.log<\/string>/);
  assert.match(plist, /<key>StandardErrorPath<\/key><string>\/Users\/test\/Link &lt;data&gt;\/host.log<\/string>/);
  await writeFile(target, plist);
  if (process.platform === "darwin") {
    const { stdout } = await run("/usr/bin/plutil", ["-convert", "json", "-o", "-", target]);
    const parsed = JSON.parse(stdout);
    assert.deepEqual(parsed.ProgramArguments, [options.node, options.cli, "start", "--data-dir", options.dataDir, ...options.args]);
    assert.equal(parsed.StandardOutPath, join(options.dataDir, "host.log"));
    assert.equal(parsed.StandardErrorPath, parsed.StandardOutPath);
  }
});

test("systemd user unit quotes arguments and escapes expansion syntax", () => {
  const service = systemdServiceUnit({ ...options, dataDir: '/home/user/%n $TEST "host"' });
  assert.ok(service.includes('"/home/user/%%n $$TEST \\"host\\""'));
  assert.match(service, /^ExecStart=.* "--local-only" "--harnesses" "codex,dsh"$/m);
  assert.match(service, /^WorkingDirectory=\/Users\/test$/m);
  assert.match(service, /^Environment="PATH=\/usr\/bin:\/usr\/local\/bin"$/m);
  assert.match(service, /^WantedBy=default\.target$/m);
  assert.match(service, /^UMask=0077$/m);
});

test("normalizeServicePath preserves existing PATH and appends local cli and OPL runtime directories without duplicates", () => {
  const normalized = normalizeServicePath("/usr/bin:/opt/homebrew/bin:/usr/bin", "/Users/example", "darwin");
  assert.ok(normalized);
  const parts = normalized.split(":");
  assert.equal(parts[0], "/usr/bin");
  assert.equal(parts[1], "/opt/homebrew/bin");
  assert.ok(parts.includes("/Users/example/.opl/bin"));
  assert.ok(parts.includes("/Users/example/.opl/one-person-lab/bin"));
  assert.ok(parts.includes("/Users/example/Library/Application Support/OPL/runtime/current/bin"));
  assert.ok(parts.includes("/Users/example/Library/Application Support/opl-studio/runtime/current/bin"));
  assert.ok(parts.includes("/Users/example/.local/bin"));
  assert.ok(parts.includes("/usr/local/bin"));
  assert.equal(parts.filter(p => p === "/usr/bin").length, 1);
  assert.equal(parts.filter(p => p === "/opt/homebrew/bin").length, 1);
});

test("manageService install with deferStart writes darwin launchd plist without invoking launchctl", async t => {
  const home = await temporary(t);
  const dataDir = join(home, ".opl-link-host");
  const result = await manageService("install", { ...options, dataDir }, "darwin", home, { deferStart: true });
  assert.equal(result.installed, true);
  assert.equal("handoff" in result ? result.handoff : false, true);
  const written = await readFile(result.file, "utf8");
  assert.match(written, /com\.onepersonlab\.link-host/);
  assert.match(written, /ProgramArguments/);
});

test("stableNodeExecutable rewrites ephemeral Homebrew Cellar paths when stable opt symlink exists", () => {
  assert.equal(
    stableNodeExecutable("/opt/homebrew/Cellar/node@24/24.22.3_2/bin/node", p => p === "/opt/homebrew/opt/node@24/bin/node"),
    "/opt/homebrew/opt/node@24/bin/node"
  );
  assert.equal(
    stableNodeExecutable("/usr/local/Cellar/node/24.1.0/bin/node", p => p === "/usr/local/opt/node/bin/node"),
    "/usr/local/opt/node/bin/node"
  );
  assert.equal(
    stableNodeExecutable("/opt/homebrew/Cellar/node@24/24.22.3_2/bin/node", () => false),
    "/opt/homebrew/Cellar/node@24/24.22.3_2/bin/node"
  );
  assert.equal(
    stableNodeExecutable("/Applications/OPL Fleet Link.app/Contents/Resources/runtime/node", () => true),
    "/Applications/OPL Fleet Link.app/Contents/Resources/runtime/node"
  );
});

test("isLaunchAgentRunning distinguishes running launchd services from crash loops", () => {
  const runningPrint = [
    "gui/501/com.onepersonlab.link-host = {",
    "\tactive count = 1",
    "\tstate = running",
    "\truns = 1",
    "}",
  ].join("\n");
  const crashLoopPrint = [
    "gui/501/com.onepersonlab.link-host = {",
    "\tactive count = 0",
    "\tstate = spawn scheduled",
    "\truns = 304",
    "\tlast exit code = 1",
    "}",
  ].join("\n");
  assert.equal(isLaunchAgentRunning(runningPrint), true);
  assert.equal(isLaunchAgentRunning(crashLoopPrint), false);
  assert.equal(isLaunchAgentRunning(""), false);
});
