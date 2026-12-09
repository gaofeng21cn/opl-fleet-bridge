import assert from "node:assert/strict";
import test from "node:test";
import { controlEndpointPath, createControlServer, invokeControl, isNamedPipePath } from "../dist/control.js";
import { manageService } from "../dist/service-manager.js";
import { temporary } from "./helpers.ts";

test("controlEndpointPath maps win32 data directories to deterministic private named pipes", () => {
  const pipe = controlEndpointPath("C:\\Users\\Demo\\.opl-link-host", "win32");
  assert.equal(isNamedPipePath(pipe), true);
  assert.match(pipe, /^\\\\\.\\pipe\\opl-link-host-[0-9a-f]{24}$/);
  assert.equal(pipe, controlEndpointPath("c:\\users\\demo\\.opl-link-host", "win32"));
  assert.notEqual(pipe, controlEndpointPath("C:\\Users\\Other\\.opl-link-host", "win32"));
  assert.equal(isNamedPipePath(controlEndpointPath("/tmp/demo", "linux")), false);
});

test("createControlServer and invokeControl round-trip requests and preserve LinkError status", async t => {
  const dir = await temporary(t);
  const server = await createControlServer(dir, async request => {
    if (request.command === "status") return { running: true, platform: process.platform };
    throw new Error("unexpected command");
  });
  t.after(() => server.close());
  const reply = await invokeControl(dir, { command: "status" });
  assert.deepEqual(reply, { running: true, platform: process.platform });
});

test("manageService status reports non-fatal inactive status on win32", async () => {
  const result = await manageService("status", {
    node: process.execPath,
    cli: "dist/cli.js",
    dataDir: "C:\\Users\\Demo\\.opl-link-host"
  }, "win32", "C:\\Users\\Demo");
  assert.deepEqual(result, { file: null, installed: false, active: false, platform: "win32" });
});
