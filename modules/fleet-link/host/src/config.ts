import { join } from "node:path";
import { LINK_SERVICE_ORIGIN, relayOrigin } from "./internet.js";
import { errorCode, privateDirectory, readPrivateJson, writePrivateJson } from "./runtime.js";
import { fields } from "./types.js";

const SCHEMA = "opl_link_host_config.v1";
const FILE = "config.json";
export const DEFAULT_DESK_ORIGIN = "https://desk.medopl.com";
export const HOST_HARNESS_IDS = ["codex", "antigravity-cli", "antigravity-desktop", "dsh"] as const;
export const OPTIONAL_HARNESS_IDS = ["claude", "opencode", "cursor", "copilot", "kimi", "qwen", "gemini"] as const;
export const SUPPORTED_HARNESS_IDS = [...HOST_HARNESS_IDS, ...OPTIONAL_HARNESS_IDS] as const;

export interface HostConfig {
  schema: typeof SCHEMA;
  remoteEnabled: boolean;
  enabledHarnesses: string[];
  relayOrigin: string;
  deskOrigin: string;
  desktopAutoConfigure: boolean;
  singleIconCooperation: boolean;
  approvalMode: "auto" | "manual";
  accountEmail?: string;
}

export const DEFAULT_HOST_CONFIG = Object.freeze({
  schema: SCHEMA,
  remoteEnabled: true,
  enabledHarnesses: Object.freeze([...HOST_HARNESS_IDS]),
  relayOrigin: LINK_SERVICE_ORIGIN,
  deskOrigin: DEFAULT_DESK_ORIGIN,
  desktopAutoConfigure: true,
  singleIconCooperation: true,
  approvalMode: "auto" as const,
});

function maskedEmail(value: unknown) {
  if (typeof value !== "string" || value.length > 254) return;
  const match = /^([^@\s\u0000-\u001f\u007f]+)@([a-z0-9.-]+)$/iu.exec(value.trim());
  if (match) return Array.from(match[1])[0] + "***@" + match[2];
}

export function normalizeHostConfig(raw: unknown): HostConfig {
  const input = fields(raw);
  const value = input.schema === undefined || input.schema === SCHEMA ? input : {};
  let origin = DEFAULT_HOST_CONFIG.relayOrigin as string;
  if (typeof value.relayOrigin === "string") {
    try { origin = relayOrigin(value.relayOrigin); } catch { /* Use the default origin. */ }
  }
  let deskOriginValue = DEFAULT_HOST_CONFIG.deskOrigin as string;
  if (typeof value.deskOrigin === "string") {
    try { deskOriginValue = relayOrigin(value.deskOrigin); } catch { /* Use the default desk origin. */ }
  }
  const accountEmail = maskedEmail(value.accountEmail);
  const approvalMode = value.approvalMode === "manual" || value.approvalMode === "auto" ? value.approvalMode : DEFAULT_HOST_CONFIG.approvalMode;
  const configuredIds = value.enabledHarnesses;
  const enabledHarnesses = Array.isArray(configuredIds)
    ? [...new Set(configuredIds.filter(id => (SUPPORTED_HARNESS_IDS as readonly unknown[]).includes(id)))] as string[]
    : [...DEFAULT_HOST_CONFIG.enabledHarnesses];
  return {
    schema: SCHEMA, relayOrigin: origin, deskOrigin: deskOriginValue, enabledHarnesses,
    desktopAutoConfigure: typeof value.desktopAutoConfigure === "boolean" ? value.desktopAutoConfigure : DEFAULT_HOST_CONFIG.desktopAutoConfigure,
    remoteEnabled: typeof value.remoteEnabled === "boolean" ? value.remoteEnabled : DEFAULT_HOST_CONFIG.remoteEnabled,
    singleIconCooperation: typeof value.singleIconCooperation === "boolean" ? value.singleIconCooperation : DEFAULT_HOST_CONFIG.singleIconCooperation,
    approvalMode,
    ...(accountEmail ? { accountEmail } : {})
  };
}

async function readConfigFile(dataDir: string) {
  return readPrivateJson(join(dataDir, FILE), 16 * 1024).catch(error => {
    if (errorCode(error) === "ENOENT") return undefined;
    throw error;
  });
}

export async function loadHostConfig(dataDir: string, overrides?: Partial<Omit<HostConfig, "schema">>): Promise<HostConfig> {
  const saved = normalizeHostConfig(await readConfigFile(dataDir));
  return overrides ? normalizeHostConfig({ ...saved, ...overrides }) : saved;
}

export async function saveHostConfig(dataDir: string, config: HostConfig): Promise<HostConfig> {
  await privateDirectory(dataDir);
  await readConfigFile(dataDir);
  const normalized = normalizeHostConfig(config);
  await writePrivateJson(join(dataDir, FILE), normalized);
  return normalized;
}
