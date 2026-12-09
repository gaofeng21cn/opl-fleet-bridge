import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { AntigravityCliAdapter } from "../dist/adapters/antigravity-cli.js";
import {
  isAgyGatewayFallbackModelAdmitted,
  parseCodexConfigMinimal,
  queryUpstreamCatalog,
  resolveAgyUpstreamAccess,
  resolveCodexUpstreamAccess,
} from "../dist/adapters/upstream-models.js";
import { mockBinary, temporary } from "./helpers.ts";

test("resolveAgyUpstreamAccess distinguishes native OAuth, official endpoint, OPL Gateway, and custom gateways", async t => {
  const home = await temporary(t);
  const officialOrigin = ["https:", "", "generativelanguage.googleapis.com", "v1beta"].join("/");
  const oplGwOrigin = ["https:", "", "gateway.medopl.com", "v1beta"].join("/");

  const nativeMode = resolveAgyUpstreamAccess({
    agyHome: home,
    env: { GOOGLE_GEMINI_BASE_URL: "", GEMINI_BASE_URL: "" },
  });
  assert.equal(nativeMode.active, false);

  const officialGoogle = resolveAgyUpstreamAccess({
    agyHome: home,
    env: {
      GOOGLE_GEMINI_BASE_URL: officialOrigin,
      GEMINI_API_KEY: "fixture-direct",
    },
  });
  assert.equal(officialGoogle.active, false);

  const oplGw = resolveAgyUpstreamAccess({
    agyHome: home,
    env: {
      GOOGLE_GEMINI_BASE_URL: oplGwOrigin,
      GEMINI_API_KEY: "fixture-opl-gw",
    },
  });
  assert.equal(oplGw.active, true);
  assert.equal(oplGw.isOplGateway, true);
  assert.equal(oplGw.discoveryBaseUrl, ["https:", "", "gateway.medopl.com"].join("/"));
  assert.equal(oplGw.unauthenticatedGateway, false);

  const oplGwNoKey = resolveAgyUpstreamAccess({
    agyHome: home,
    env: { GOOGLE_GEMINI_BASE_URL: ["https:", "", "gateway.medopl.com"].join("/") },
  });
  assert.equal(oplGwNoKey.active, true);
  assert.equal(oplGwNoKey.unauthenticatedGateway, true);

  await writeFile(
    join(home, "settings.json"),
    JSON.stringify({ baseUrl: "https://custom-agy.example.test/v1", apiKey: "settings-fixture" }),
  );
  const fromSettings = resolveAgyUpstreamAccess({
    agyHome: home,
    env: {},
  });
  assert.equal(fromSettings.active, true);
  assert.equal(fromSettings.isOplGateway, false);
  assert.equal(fromSettings.discoveryBaseUrl, "https://custom-agy.example.test");
  assert.equal(fromSettings.apiKey, "settings-fixture");
});

test("resolveCodexUpstreamAccess parses config.toml and env overrides while ignoring official OpenAI endpoints", async t => {
  const home = await temporary(t);
  const parsed = parseCodexConfigMinimal([
    'model_provider = "oplgateway"',
    "[model_providers.oplgateway]",
    'base_url = "https://gateway.medopl.com/v1" # inline comment',
    'env_key = "CUSTOM_KEY"',
  ].join("\n"));
  assert.equal(parsed.model_provider, "oplgateway");
  assert.equal(parsed.model_providers.oplgateway?.base_url, "https://gateway.medopl.com/v1");

  await writeFile(join(home, "config.toml"), [
    'model_provider = "official"',
    "[model_providers.official]",
    'base_url = "https://api.openai.com/v1"',
  ].join("\n"));
  const official = resolveCodexUpstreamAccess({
    codexHome: home,
    env: { OPENAI_API_KEY: "fixture-direct" },
  });
  assert.equal(official.active, false);

  const decision = await queryUpstreamCatalog({
    access: {
      active: true,
      isOplGateway: true,
      discoveryBaseUrl: ["https:", "", "gateway.medopl.com"].join("/"),
      apiKey: "fixture-gw",
      unauthenticatedGateway: false,
    },
    kind: "agy",
    fetchImpl: (async () => new Response(
      JSON.stringify({ models: [{ name: "models/gemini-4-neon", displayName: "Gemini 4 Neon" }] }),
      { status: 200, headers: { "content-type": "application/json" } },
    )) as typeof globalThis.fetch,
  });
  assert.equal(decision.mode, "intersect");
  assert.equal(decision.ids.has("gemini-4-neon"), true);
  assert.equal(isAgyGatewayFallbackModelAdmitted("gemini-4-neon"), true);
  assert.equal(isAgyGatewayFallbackModelAdmitted("gemini-3.7-flash"), false);
  assert.equal(isAgyGatewayFallbackModelAdmitted("gemini-pro-orchestrator-neon"), false);
});

test("AntigravityCliAdapter.readModels intersects CLI catalog with upstream /models on OPL Gateway and custom gateways", async t => {
  const home = await temporary(t);
  const gwBase = ["https:", "", "gateway.medopl.com"].join("/");
  const testPath = `${home}:${process.env.PATH ?? "/opt/homebrew/bin:/usr/bin:/bin"}`;
  const binary = await mockBinary(home, "agy", [
    'if (process.env.FAIL_MODELS === "1") process.exit(1);',
    'console.log("gemini-4-neon-low\\tGemini 4 Neon (Low)");',
    'console.log("gemini-4-neon-high\\tGemini 4 Neon (High)");',
    'console.log("gemini-4-neon-xhigh\\tGemini 4 Neon (XHigh)");',
    'console.log("gemini-4-carbon-high\\tGemini 4 Carbon (High)");',
    'console.log("gemini-pro-orchestrator-neon\\tOrchestrator (Neon)");',
    'console.log("claude-opus-5-5-high\\tClaude Opus 5.5 (High)");',
  ].join("\n"));

  // 1. OPL Gateway intersection keeps only upstream-enabled models
  const gwAdapter = new AntigravityCliAdapter({
    home,
    cwd: home,
    env: {
      PATH: testPath,
      OPL_AGY_BIN: binary,
      GOOGLE_GEMINI_BASE_URL: gwBase,
      GEMINI_API_KEY: "fixture-gw",
    },
    fetch: (async (url: string | URL | Request) => {
      assert.equal(String(url), `${gwBase}/v1beta/models`);
      return new Response(
        JSON.stringify({
          models: [
            { name: "models/gemini-4-neon", displayName: "Gemini 4 Neon" },
            { name: "models/gemini-3.7-flash", displayName: "Gemini 3.7 Flash" },
          ],
        }),
        { status: 200, headers: { "content-type": "application/json" } },
      );
    }) as typeof globalThis.fetch,
  });
  t.after(() => gwAdapter.stop());
  await gwAdapter.start();
  const intersected = await gwAdapter.readModels();
  assert.deepEqual(intersected.data.map(m => m.id), ["gemini-4-neon"]);
  assert.deepEqual(intersected.data[0].supportedReasoningEfforts.map(e => e.reasoningEffort), ["low", "high", "xhigh"]);

  // 2. OPL Gateway 403 unauthorized -> empty catalog
  const deniedAdapter = new AntigravityCliAdapter({
    home,
    cwd: home,
    env: {
      PATH: testPath,
      OPL_AGY_BIN: binary,
      GOOGLE_GEMINI_BASE_URL: gwBase,
      GEMINI_API_KEY: "fixture-denied",
    },
    fetch: (async () => new Response("{}", { status: 403 })) as typeof globalThis.fetch,
  });
  t.after(() => deniedAdapter.stop());
  await deniedAdapter.start();
  assert.deepEqual((await deniedAdapter.readModels()).data, []);

  // 3. Custom gateway fallback when `agy models` fails without local OAuth
  const fallbackAdapter = new AntigravityCliAdapter({
    home,
    cwd: home,
    env: {
      PATH: testPath,
      OPL_AGY_BIN: binary,
      FAIL_MODELS: "1",
      GOOGLE_GEMINI_BASE_URL: "https://custom-agy.example.test",
      GEMINI_API_KEY: "fixture-custom",
    },
    fetch: (async (url: string | URL | Request) => {
      if (String(url).endsWith("/v1beta/models")) return new Response("not found", { status: 404 });
      return new Response(
        JSON.stringify({ data: [{ id: "gemini-4-neon" }, { id: "gemini-3.7-flash" }] }),
        { status: 200, headers: { "content-type": "application/json" } },
      );
    }) as typeof globalThis.fetch,
  });
  t.after(() => fallbackAdapter.stop());
  await fallbackAdapter.start();
  assert.deepEqual((await fallbackAdapter.readModels()).data.map(m => m.id), ["gemini-4-neon"]);

  // 4. Upstream 503 fails open while still excluding orchestrator
  const failOpenAdapter = new AntigravityCliAdapter({
    home,
    cwd: home,
    env: {
      PATH: testPath,
      OPL_AGY_BIN: binary,
      GOOGLE_GEMINI_BASE_URL: gwBase,
      GEMINI_API_KEY: "fixture-gw",
    },
    fetch: (async () => new Response("unavailable", { status: 503 })) as typeof globalThis.fetch,
  });
  t.after(() => failOpenAdapter.stop());
  await failOpenAdapter.start();
  const failOpen = await failOpenAdapter.readModels();
  assert.ok(failOpen.data.some(m => m.id === "gemini-4-neon"));
  assert.equal(failOpen.data.some(m => /orchestrator/i.test(m.id)), false);
});
