import assert from "node:assert/strict";
import test from "node:test";
import { parseScutilProxy } from "../dist/shellenv.js";

test("parseScutilProxy maps HTTP HTTPS SOCKS and local exceptions", () => {
  const env = parseScutilProxy([
    "HTTPEnable : 1", "HTTPProxy : proxy.example", "HTTPPort : 8080",
    "HTTPSEnable : 1", "HTTPSProxy : secure.example", "HTTPSPort : 8443",
    "SOCKSEnable : 1", "SOCKSProxy : socks.example", "SOCKSPort : 1080",
    "ExceptionsList : (", '  "*.local",', '  "intranet.example",', ")",
  ].join("\n"));
  assert.equal(env.HTTP_PROXY, "http://proxy.example:8080");
  assert.equal(env.HTTPS_PROXY, "http://secure.example:8443");
  assert.equal(env.ALL_PROXY, "socks5://socks.example:1080");
  assert.match(env.NO_PROXY, /\.local/);
  assert.match(env.NO_PROXY, /127\.0\.0\.1/);
  assert.match(env.no_proxy, /localhost/);
});

