import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import {
  inspectGatewayConfig,
  resolveBackendGatewayOverrides,
} from '../src/gateway-env.ts';

const ENV_KEYS = [
  'OPL_COMPANION_CONFIG_PATH',
  'OPL_GATEWAY_CONFIG_PATH',
  'OPL_GATEWAY_BASE_URL',
  'OPL_GATEWAY_CLAUDE_API_KEY',
  'OPL_GATEWAY_CLAUDE_BASE_URL',
  'OPL_GATEWAY_GEMINI_API_KEY',
  'OPL_GATEWAY_GEMINI_BASE_URL',
  'OPL_GATEWAY_OPENAI_API_KEY',
  'OPL_GATEWAY_OPENAI_BASE_URL',
  'OPL_CLAUDE_REQUIRE_GATEWAY',
  'OPL_CLAUDE_ALLOW_NON_GATEWAY',
  'ANTHROPIC_API_KEY',
  'ANTHROPIC_BASE_URL',
] as const;

function withCleanGatewayEnv(fn: (tmpDir: string) => void): void {
  const tmpDir = `/tmp/opl-gw-test-${process.pid}-${Math.random().toString(16).slice(2, 8)}`;
  fs.mkdirSync(tmpDir, { recursive: true });
  const saved: Record<string, string | undefined> = {};
  for (const key of ENV_KEYS) {
    saved[key] = process.env[key];
    delete process.env[key];
  }
  try {
    fn(tmpDir);
  } finally {
    for (const key of ENV_KEYS) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

test('all built-in backends inherit native auth by default when no gateway config is provided', () => {
  withCleanGatewayEnv((tmpDir) => {
    const missingCfg = path.join(tmpDir, 'config.json');
    process.env.OPL_COMPANION_CONFIG_PATH = missingCfg;

    assert.deepEqual(resolveBackendGatewayOverrides('claude'), { env: {}, extraArgs: [] });
    assert.deepEqual(resolveBackendGatewayOverrides('codex'), { env: {}, extraArgs: [] });
    assert.deepEqual(resolveBackendGatewayOverrides('agy'), { env: {}, extraArgs: [] });
    assert.deepEqual(resolveBackendGatewayOverrides('dsh'), { env: {}, extraArgs: [] });

    const info = inspectGatewayConfig();
    assert.equal(info.config_path, missingCfg);
    assert.equal(info.config_exists, false);
    assert.equal(info.default_base_url, null);
    assert.equal(info.claude_require_gateway, false);
    assert.equal(info.claude_gateway_override, false);
  });
});

test('claude fails closed only when gateway enforcement is explicitly enabled', () => {
  withCleanGatewayEnv((tmpDir) => {
    const cfgPath = path.join(tmpDir, 'config.json');
    process.env.OPL_COMPANION_CONFIG_PATH = cfgPath;

    // 1) Opt-in via OPL_CLAUDE_REQUIRE_GATEWAY=1
    process.env.OPL_CLAUDE_REQUIRE_GATEWAY = '1';
    assert.throws(
      () => resolveBackendGatewayOverrides('claude'),
      /require_gateway enabled/i,
    );
    delete process.env.OPL_CLAUDE_REQUIRE_GATEWAY;

    // 2) Legacy opt-in via OPL_CLAUDE_ALLOW_NON_GATEWAY=0
    process.env.OPL_CLAUDE_ALLOW_NON_GATEWAY = '0';
    assert.throws(
      () => resolveBackendGatewayOverrides('claude'),
      /require_gateway enabled/i,
    );
    delete process.env.OPL_CLAUDE_ALLOW_NON_GATEWAY;

    // 3) Opt-in via config file require_claude_gateway: true
    fs.writeFileSync(
      cfgPath,
      JSON.stringify({
        gateway: {
          require_claude_gateway: true,
        },
      }),
      { mode: 0o600 },
    );
    assert.throws(
      () => resolveBackendGatewayOverrides('claude'),
      /require_gateway enabled/i,
    );
  });
});

test('supports nested config.json, legacy flat gateway.json, key-only overrides, and custom backend env/extra_args', () => {
  withCleanGatewayEnv((tmpDir) => {
    // 1) Key-only claude override without base_url injects key without ANTHROPIC_BASE_URL
    const keyOnlyPath = path.join(tmpDir, 'key-only.json');
    process.env.OPL_COMPANION_CONFIG_PATH = keyOnlyPath;
    fs.writeFileSync(
      keyOnlyPath,
      JSON.stringify({
        gateway: {
          claude_api_key: 'sk-direct-claude',
        },
      }),
      { mode: 0o600 },
    );
    const keyOnlyClaude = resolveBackendGatewayOverrides('claude');
    assert.equal(keyOnlyClaude.env.ANTHROPIC_API_KEY, 'sk-direct-claude');
    assert.equal(keyOnlyClaude.env.ANTHROPIC_BASE_URL, undefined);

    // 2) Legacy flat gateway.json compatibility
    const legacyPath = path.join(tmpDir, 'gateway.json');
    delete process.env.OPL_COMPANION_CONFIG_PATH;
    process.env.OPL_GATEWAY_CONFIG_PATH = legacyPath;
    fs.writeFileSync(
      legacyPath,
      JSON.stringify({
        base_url: 'https://gateway.example.com/v1',
        claude_api_key: 'sk-example-claude',
        gemini_api_key: 'sk-example-gemini',
        openai_api_key: 'sk-example-openai',
      }),
      { mode: 0o600 },
    );

    const claudeOv = resolveBackendGatewayOverrides('claude');
    assert.equal(claudeOv.env.ANTHROPIC_API_KEY, 'sk-example-claude');
    assert.equal(claudeOv.env.ANTHROPIC_BASE_URL, 'https://gateway.example.com');
    assert.equal(claudeOv.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC, '1');

    const agyOv = resolveBackendGatewayOverrides('agy');
    assert.equal(agyOv.env.GEMINI_API_KEY, 'sk-example-gemini');
    assert.equal(agyOv.env.GOOGLE_GEMINI_BASE_URL, 'https://gateway.example.com');
    assert.deepEqual(agyOv.extraArgs, ['--settings', '{"modelProvider":"gemini"}']);

    const codexOv = resolveBackendGatewayOverrides('codex');
    assert.equal(codexOv.env.OPENAI_API_KEY, 'sk-example-openai');
    assert.equal(codexOv.env.OPENAI_BASE_URL, 'https://gateway.example.com/v1');

    // 3) Nested config.json with custom backend env and extra_args
    const nestedPath = path.join(tmpDir, 'nested-config.json');
    process.env.OPL_COMPANION_CONFIG_PATH = nestedPath;
    fs.writeFileSync(
      nestedPath,
      JSON.stringify({
        gateway: {
          base_url: 'https://proxy.example.com/v1',
          claude_api_key: 'sk-nested-claude',
        },
        backends: {
          claude: {
            extra_args: ['--max-turns', '8'],
            env: { CUSTOM_CLAUDE_FLAG: 'yes' },
          },
          'my-cli': {
            binary: '/usr/local/bin/my-cli',
            extra_args: ['--quiet'],
            env: { MY_CLI_TOKEN: 'secret' },
          },
        },
      }),
      { mode: 0o600 },
    );

    const nestedClaude = resolveBackendGatewayOverrides('claude');
    assert.equal(nestedClaude.env.ANTHROPIC_API_KEY, 'sk-nested-claude');
    assert.equal(nestedClaude.env.ANTHROPIC_BASE_URL, 'https://proxy.example.com');
    assert.equal(nestedClaude.env.CUSTOM_CLAUDE_FLAG, 'yes');
    assert.deepEqual(nestedClaude.extraArgs, ['--max-turns', '8']);

    const customCli = resolveBackendGatewayOverrides('my-cli');
    assert.equal(customCli.env.MY_CLI_TOKEN, 'secret');
    assert.deepEqual(customCli.extraArgs, ['--quiet']);

    const inspected = inspectGatewayConfig();
    assert.deepEqual(inspected.custom_backends, ['my-cli']);
    assert.equal(inspected.default_base_url, 'https://proxy.example.com/v1');
  });
});
