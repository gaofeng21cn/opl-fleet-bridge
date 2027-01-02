#!/usr/bin/env node
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export function resolveGatewayConfigPath() {
  const explicit = (process.env.OPL_BRIDGE_GATEWAY_CONFIG || "").trim();
  if (explicit) return explicit;
  const home = homedir();
  const candidates = [];
  const oplConfigHome = (process.env.OPL_CONFIG_HOME || "").trim();
  if (oplConfigHome) {
    candidates.push(join(oplConfigHome, "opl-fleet-bridge", "config.json"));
  }
  if (process.platform === "darwin") {
    const oplHome = (process.env.OPL_HOME || join(home, "Library", "Application Support", "OPL")).trim();
    candidates.push(
      join(oplHome, "config", "opl-fleet-bridge", "config.json"),
      join(home, "Library", "Application Support", "CodexModelManager", "config.json"),
    );
  }
  const defaultConfigDir = process.env.LOCALAPPDATA || join(home, ".config");
  candidates.push(
    join(defaultConfigDir, "OPL", "config", "opl-fleet-bridge", "config.json"),
    join(defaultConfigDir, "opl", "opl-fleet-bridge", "config.json"),
    join(defaultConfigDir, "CodexModelManager", "config.json"),
  );
  return candidates.find(candidate => existsSync(candidate)) || candidates[0];
}

function readJsonObject(filePath) {
  const parsed = JSON.parse(readFileSync(filePath, "utf8"));
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error(`Expected JSON object in ${filePath}`);
  }
  return parsed;
}

function atomicWriteJson(filePath, value) {
  mkdirSync(dirname(filePath), { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
  renameSync(tmp, filePath);
}

function mergeCatalogModels(officialModels, customModels) {
  const merged = new Map();
  for (const item of Array.isArray(officialModels) ? officialModels : []) {
    const id = String(item?.slug ?? item?.id ?? "").trim();
    if (id) merged.set(id, { ...item });
  }
  for (const item of Array.isArray(customModels) ? customModels : []) {
    const id = String(item?.slug ?? item?.id ?? "").trim();
    if (!id) continue;
    const base = merged.get(id) || {};
    merged.set(id, { ...base, ...item });
  }
  return Array.from(merged.values());
}

/**
 * In-process model catalog merge (replaces legacy Python codex_model_manager sync subprocess).
 * Preserves unknown top-level and per-model fields and writes with 0600 permissions.
 */
export function syncGatewayCatalog(configPath = resolveGatewayConfigPath()) {
  if (!configPath || !existsSync(configPath)) {
    return { configured: false, synced: false, error: null };
  }
  try {
    const config = readJsonObject(configPath);
    const officialPath = typeof config.officialCatalogPath === "string"
      ? config.officialCatalogPath
      : (typeof config.official_catalog_path === "string" ? config.official_catalog_path : "");
    const customPath = typeof config.customSourcePath === "string"
      ? config.customSourcePath
      : (typeof config.custom_source_path === "string" ? config.custom_source_path : "");
    const outputPath = typeof config.mergedCatalogPath === "string"
      ? config.mergedCatalogPath
      : (typeof config.outputCatalogPath === "string" ? config.outputCatalogPath : "");

    if (!outputPath || (!officialPath && !customPath)) {
      return { configured: true, synced: false, error: null };
    }
    const officialDoc = officialPath && existsSync(officialPath) ? readJsonObject(officialPath) : {};
    const customDoc = customPath && existsSync(customPath) ? readJsonObject(customPath) : {};
    const models = mergeCatalogModels(officialDoc.models, customDoc.models);
    const mergedDoc = { ...officialDoc, models };
    atomicWriteJson(outputPath, mergedDoc);
    return { configured: true, synced: true, modelCount: models.length, error: null };
  } catch (error) {
    return { configured: true, synced: false, error: error instanceof Error ? error.message : String(error) };
  }
}

function writeGatewaySlot(stateDir, statusPayload) {
  const slotsDir = join(stateDir, "slots");
  atomicWriteJson(join(slotsDir, "gateway.json"), {
    schema: "opl.fleet.bridge.slot.v1",
    slotId: "gateway",
    pid: process.pid,
    priority: 40,
    canLead: false,
    appName: "OPL Fleet Bridge",
    updatedAt: new Date().toISOString(),
    gateway: statusPayload,
  });
}

const isDirectEntry = fileURLToPath(import.meta.url) === process.argv[1];
if (isDirectEntry) {
  const stateDir = process.env.OPL_FLEET_BRIDGE_STATE_DIR || join(homedir(), ".local", "state", "opl-fleet", "bridge");
  const runOnce = () => {
    const configPath = resolveGatewayConfigPath();
    const res = syncGatewayCatalog(configPath);
    writeGatewaySlot(stateDir, {
      status: res.configured && !res.error ? "ready" : "waiting",
      lastError: res.error,
      lastSyncedAt: new Date().toISOString(),
    });
    return res;
  };
  if (process.argv.includes("--watch")) {
    runOnce();
    const timer = setInterval(runOnce, 15_000);
    const stop = () => {
      clearInterval(timer);
      process.exit(0);
    };
    process.on("SIGTERM", stop);
    process.on("SIGINT", stop);
  } else {
    const res = runOnce();
    if (res.error) {
      console.error(res.error);
      process.exit(1);
    }
  }
}
