import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { updateFleetNodeIdentity } from '../src/remote-compute.ts';

test('updateFleetNodeIdentity atomically updates display_name and renames node_id across Fleet SSOT files', async () => {
  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-node-identity-'));
  const instanceDir = path.join(tmpHome, 'opl-instance');
  const fleetDir = path.join(instanceDir, 'fleet');
  const flowFleetConfigDir = path.join(tmpHome, '.config', 'opl-flow', 'fleet');
  const companionConfigDir = path.join(tmpHome, '.config', 'opl-gemini-companion');
  const fleetStateDir = path.join(tmpHome, '.local', 'state', 'opl-flow', 'fleet');

  fs.mkdirSync(fleetDir, { recursive: true });
  fs.mkdirSync(flowFleetConfigDir, { recursive: true });
  fs.mkdirSync(companionConfigDir, { recursive: true });
  fs.mkdirSync(fleetStateDir, { recursive: true });

  const pointerPath = path.join(tmpHome, '.config', 'opl-flow', 'instance.json');
  fs.writeFileSync(pointerPath, JSON.stringify({ schema: 'opl_flow_instance_pointer.v1', path: instanceDir }, null, 2));

  const nodesPath = path.join(fleetDir, 'nodes.json');
  fs.writeFileSync(
    nodesPath,
    JSON.stringify(
      {
        schema: 'codex_fleet_nodes.v1',
        nodes: {
          'gaofeng-mini-m5pro': {
            approved: true,
            display_name: 'M5 Pro Mac mini',
            labels: ['controller', 'macos'],
            scheduling: { site: 'home', priority: 400 },
          },
          'gaofeng-imac': {
            approved: true,
            display_name: 'Intel iMac',
            labels: ['macos', 'intel'],
            scheduling: { site: 'lab', priority: 200 },
          },
        },
        runner_roles: {
          'opl-vmware-intel-host': ['gaofeng-imac'],
        },
        runner_bindings: {
          'opl-vmware-intel-host': {
            node_id: 'gaofeng-imac',
            runner_name: 'gaofeng-imac-opl-vmware-host',
          },
        },
        desired_unregistered: ['gaofeng-imac'],
        flagship_node_id: 'gaofeng-mini-m5pro',
      },
      null,
      2,
    ),
  );

  const fleetJsonPath = path.join(fleetDir, 'fleet.json');
  fs.writeFileSync(
    fleetJsonPath,
    JSON.stringify({ workflow_projection: { flagship_node_id: 'gaofeng-imac' } }, null, 2),
  );

  const devEnvPath = path.join(fleetDir, 'development-environment.json');
  fs.writeFileSync(
    devEnvPath,
    JSON.stringify(
      {
        macos: {
          homebrew_profiles: {
            profiles: {
              'intel-runner': { node_ids: ['gaofeng-imac', 'gaofeng-mbp-i9'] },
            },
          },
        },
      },
      null,
      2,
    ),
  );

  const wsProfilesPath = path.join(fleetDir, 'workspace-profiles.json');
  fs.writeFileSync(
    wsProfilesPath,
    JSON.stringify(
      {
        profiles: {
          'imac-profile': { node_ids: ['gaofeng-imac'] },
        },
      },
      null,
      2,
    ),
  );

  const routesPath = path.join(flowFleetConfigDir, 'routes.json');
  fs.writeFileSync(
    routesPath,
    JSON.stringify(
      {
        routes: {
          'gaofeng-mini-m5pro': { local: true },
          'gaofeng-imac': { ssh: 'imac-ssh' },
        },
      },
      null,
      2,
    ),
  );

  const companionConfigPath = path.join(companionConfigDir, 'config.json');
  fs.writeFileSync(
    companionConfigPath,
    JSON.stringify(
      {
        remote_hosts: {
          'gaofeng-imac': { display_name: 'Old Override', ssh: 'imac-ssh' },
        },
      },
      null,
      2,
    ),
  );

  const inventoryPath = path.join(fleetStateDir, 'inventory.json');
  fs.writeFileSync(inventoryPath, JSON.stringify({ node_id: 'gaofeng-imac' }, null, 2));

  const prevEnv = {
    OPL_USER_HOME: process.env.OPL_USER_HOME,
    OPL_FLEET_INSTANCE_POINTER: process.env.OPL_FLEET_INSTANCE_POINTER,
    OPL_FLEET_ROUTES_PATH: process.env.OPL_FLEET_ROUTES_PATH,
    OPL_FLEET_STATE_ROOT: process.env.OPL_FLEET_STATE_ROOT,
    OPL_COMPANION_CONFIG_PATH: process.env.OPL_COMPANION_CONFIG_PATH,
    OPL_SKIP_BRIDGE_PROBE_ON_IDENTITY_UPDATE: process.env.OPL_SKIP_BRIDGE_PROBE_ON_IDENTITY_UPDATE,
  };

  process.env.OPL_USER_HOME = tmpHome;
  process.env.OPL_FLEET_INSTANCE_POINTER = pointerPath;
  process.env.OPL_FLEET_ROUTES_PATH = routesPath;
  process.env.OPL_FLEET_STATE_ROOT = fleetStateDir;
  process.env.OPL_COMPANION_CONFIG_PATH = companionConfigPath;
  process.env.OPL_SKIP_BRIDGE_PROBE_ON_IDENTITY_UPDATE = '1';

  try {
    // 1. Display-name-only update preserves key order & node_id
    const res1 = await updateFleetNodeIdentity({
      node_id: 'gaofeng-imac',
      display_name: 'Intel i9 iMac',
    });
    assert.equal(res1.renamed_id, false);
    assert.equal(res1.display_name, 'Intel i9 iMac');
    const nodesAfter1 = JSON.parse(fs.readFileSync(nodesPath, 'utf8'));
    assert.deepEqual(Object.keys(nodesAfter1.nodes), ['gaofeng-mini-m5pro', 'gaofeng-imac']);
    assert.equal(nodesAfter1.nodes['gaofeng-imac'].display_name, 'Intel i9 iMac');
    const cfgAfter1 = JSON.parse(fs.readFileSync(companionConfigPath, 'utf8'));
    assert.equal(cfgAfter1.remote_hosts['gaofeng-imac'].display_name, 'Intel i9 iMac');

    // 2. Collision protection
    await assert.rejects(
      () =>
        updateFleetNodeIdentity({
          node_id: 'gaofeng-imac',
          new_node_id: 'gaofeng-mini-m5pro',
          display_name: 'Intel i9 iMac',
        }),
      /已存在/,
    );

    // 3. Full node_id rename + display_name update across all Fleet SSOT & route files
    const res2 = await updateFleetNodeIdentity({
      node_id: 'gaofeng-imac',
      new_node_id: 'gaofeng-imac-i9',
      display_name: 'Intel i9 iMac Lab',
    });
    assert.equal(res2.renamed_id, true);
    assert.equal(res2.node_id, 'gaofeng-imac-i9');
    assert.equal(res2.display_name, 'Intel i9 iMac Lab');

    const nodesAfter2 = JSON.parse(fs.readFileSync(nodesPath, 'utf8'));
    assert.deepEqual(Object.keys(nodesAfter2.nodes), ['gaofeng-mini-m5pro', 'gaofeng-imac-i9']);
    assert.equal(nodesAfter2.nodes['gaofeng-imac-i9'].display_name, 'Intel i9 iMac Lab');
    assert.deepEqual(nodesAfter2.runner_roles['opl-vmware-intel-host'], ['gaofeng-imac-i9']);
    assert.equal(nodesAfter2.runner_bindings['opl-vmware-intel-host'].node_id, 'gaofeng-imac-i9');
    assert.deepEqual(nodesAfter2.desired_unregistered, ['gaofeng-imac-i9']);

    const fleetAfter2 = JSON.parse(fs.readFileSync(fleetJsonPath, 'utf8'));
    assert.equal(fleetAfter2.workflow_projection.flagship_node_id, 'gaofeng-imac-i9');

    const devAfter2 = JSON.parse(fs.readFileSync(devEnvPath, 'utf8'));
    assert.deepEqual(devAfter2.macos.homebrew_profiles.profiles['intel-runner'].node_ids, [
      'gaofeng-imac-i9',
      'gaofeng-mbp-i9',
    ]);

    const wsAfter2 = JSON.parse(fs.readFileSync(wsProfilesPath, 'utf8'));
    assert.deepEqual(wsAfter2.profiles['imac-profile'].node_ids, ['gaofeng-imac-i9']);

    const routesAfter2 = JSON.parse(fs.readFileSync(routesPath, 'utf8'));
    assert.deepEqual(Object.keys(routesAfter2.routes), ['gaofeng-mini-m5pro', 'gaofeng-imac-i9']);

    const invAfter2 = JSON.parse(fs.readFileSync(inventoryPath, 'utf8'));
    assert.equal(invAfter2.node_id, 'gaofeng-imac-i9');
  } finally {
    for (const [k, v] of Object.entries(prevEnv)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});
