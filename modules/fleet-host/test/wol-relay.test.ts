import assert from 'node:assert/strict';
import dgram from 'node:dgram';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { buildMagicPacket, loadWolTargets, startWolRelay } from '../src/wol-relay.ts';

test('startWolRelay returns null silently when disabled or unconfigured', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-wol-disabled-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

  const prevDisable = process.env.OPL_DISABLE_WOL_RELAY;
  const prevEnabled = process.env.OPL_WOL_RELAY_ENABLED;
  delete process.env.OPL_DISABLE_WOL_RELAY;
  delete process.env.OPL_WOL_RELAY_ENABLED;
  t.after(() => {
    if (prevDisable === undefined) delete process.env.OPL_DISABLE_WOL_RELAY;
    else process.env.OPL_DISABLE_WOL_RELAY = prevDisable;
    if (prevEnabled === undefined) delete process.env.OPL_WOL_RELAY_ENABLED;
    else process.env.OPL_WOL_RELAY_ENABLED = prevEnabled;
  });

  const relay = await startWolRelay({ homeDir: dir });
  assert.equal(relay, null);
});

test('wol-relay serves /healthz, enforces Bearer auth, probes TCP /status, and sends 102-byte magic packets on /wake', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-wol-live-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

  const configDir = path.join(dir, '.config', 'opl-desk');
  fs.mkdirSync(configDir, { recursive: true });
  const tokenPath = path.join(configDir, 'wol-relay.token');
  const targetsPath = path.join(configDir, 'wol-targets.json');
  const relayCfgPath = path.join(configDir, 'wol-relay.json');
  const secretToken = 'wol-test-bearer-token-987654321';
  fs.writeFileSync(tokenPath, secretToken + '\n', { mode: 0o600 });

  const tcpServer = net.createServer((socket) => socket.end());
  await new Promise<void>((resolve) => tcpServer.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise<void>((resolve) => tcpServer.close(() => resolve())));
  const tcpAddr = tcpServer.address() as net.AddressInfo;

  const udpServer = dgram.createSocket('udp4');
  const receivedPackets: Buffer[] = [];
  udpServer.on('message', (msg) => receivedPackets.push(Buffer.from(msg)));
  await new Promise<void>((resolve) => udpServer.bind(0, '127.0.0.1', resolve));
  t.after(() => {
    try {
      udpServer.close();
    } catch {
      // ignore
    }
  });
  const udpAddr = udpServer.address() as net.AddressInfo;

  fs.writeFileSync(
    targetsPath,
    JSON.stringify({
      targets: {
        'gaofeng-workstation': {
          mac: 'AA:BB:CC:DD:EE:FF',
          broadcast: '127.0.0.1',
          port: udpAddr.port,
          probe_host: '127.0.0.1',
          probe_port: tcpAddr.port,
        },
        'offline-node': {
          mac: '11-22-33-44-55-66',
          broadcast: '127.0.0.1',
          port: udpAddr.port,
          probe_host: '127.0.0.1',
          probe_port: 1,
        },
      },
    }),
  );

  fs.writeFileSync(
    relayCfgPath,
    JSON.stringify({
      enabled: true,
      site: 'home',
      bind_host: '127.0.0.1',
      port: 0,
      targets_file: targetsPath,
      token_file: tokenPath,
      probe_timeout_ms: 400,
    }),
  );

  const loaded = loadWolTargets(targetsPath);
  assert.deepEqual(Object.keys(loaded).sort(), ['gaofeng-workstation', 'offline-node']);

  const relay = await startWolRelay({ homeDir: dir });
  assert.ok(relay, 'Expected relay to bind cleanly');
  t.after(() => relay.stop());

  const base = `http://127.0.0.1:${relay.port}`;

  const healthRes = await fetch(base + '/healthz');
  assert.equal(healthRes.status, 200);
  const health = (await healthRes.json()) as { ok: boolean; relay: string; site: string; targets: string[] };
  assert.equal(health.ok, true);
  assert.equal(health.relay, 'opl-fleet-bridge');
  assert.equal(health.site, 'home');
  assert.deepEqual(health.targets.sort(), ['gaofeng-workstation', 'offline-node']);

  assert.equal((await fetch(base + '/status/gaofeng-workstation')).status, 401);
  assert.equal(
    (await fetch(base + '/wake/gaofeng-workstation', { method: 'POST', headers: { Authorization: 'Bearer wrong' } })).status,
    401,
  );
  assert.equal(
    (await fetch(base + '/status/missing-host', { headers: { Authorization: `Bearer ${secretToken}` } })).status,
    404,
  );

  const statusRes = await fetch(base + '/status/gaofeng-workstation', {
    headers: { Authorization: `Bearer ${secretToken}` },
  });
  assert.equal(statusRes.status, 200);
  const statusBody = (await statusRes.json()) as { reachable: boolean; site: string; probe_port: number };
  assert.equal(statusBody.reachable, true);
  assert.equal(statusBody.site, 'home');
  assert.equal(statusBody.probe_port, tcpAddr.port);

  const wakeRes = await fetch(base + '/wake/gaofeng-workstation', {
    method: 'POST',
    headers: { Authorization: `Bearer ${secretToken}` },
  });
  assert.equal(wakeRes.status, 200);
  const wakeBody = (await wakeRes.json()) as { ok: boolean; relay: string; site: string; target: string };
  assert.equal(wakeBody.ok, true);
  assert.equal(wakeBody.relay, 'opl-fleet-bridge');
  assert.equal(wakeBody.target, 'gaofeng-workstation');

  // Allow UDP loopback packet delivery
  for (let i = 0; i < 20 && receivedPackets.length === 0; i += 1) {
    await new Promise((r) => setTimeout(r, 15));
  }
  assert.equal(receivedPackets.length, 1);
  assert.deepEqual(receivedPackets[0], buildMagicPacket('AA:BB:CC:DD:EE:FF'));
});
