import { join } from "node:path";
import { sealPushPayload } from "./push-crypto.js";
import { errorCode, readPrivateJson, writePrivateJson } from "./runtime.js";
import { LinkError, fields, isRecord, string, type Fields, type OwnerEvent } from "./types.js";

export const PUSH_STATE = "link-host-push.json";
const MAX_PLAINTEXT_BYTES = 2800;

interface PushRegistration {
  apnsToken: string;
  publicKey: string;
  sandbox?: boolean;
  bundleId?: string;
}

export type PushDelivery = { apnsToken: string; enc: string; ct: string; v: 1; sandbox?: boolean };

function invalidRegistration() {
  return new LinkError("invalid_link_push_registration", "Invalid push registration");
}

export function parsePushRegistration(value: Fields): PushRegistration {
  const { apnsToken, publicKey, sandbox, bundleId } = value;
  if (Object.keys(value).some(key => !["apnsToken", "publicKey", "sandbox", "bundleId"].includes(key)) ||
    typeof apnsToken !== "string" || !/^(?:[0-9a-fA-F]{2}){1,256}$/.test(apnsToken) ||
    typeof publicKey !== "string" || !/^[A-Za-z0-9+/_-]{43}=?$/.test(publicKey) ||
    (sandbox !== undefined && typeof sandbox !== "boolean") ||
    (bundleId !== undefined && (typeof bundleId !== "string" || !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(bundleId) || bundleId.length > 255))) {
    throw invalidRegistration();
  }
  const key = Buffer.from(publicKey, "base64");
  if (key.length !== 32 || (key.toString("base64") !== publicKey && key.toString("base64url") !== publicKey)) {
    throw invalidRegistration();
  }
  return { apnsToken: apnsToken.toLowerCase(), publicKey: key.toString("base64url"),
    ...(sandbox === undefined ? {} : { sandbox }), ...(bundleId === undefined ? {} : { bundleId }) };
}

export class PushRegistrations {
  private writes = Promise.resolve();

  private constructor(private readonly file: string, private registrations: Map<string, PushRegistration>) {}

  static async open(dataDir: string) {
    const file = join(dataDir, PUSH_STATE);
    const value = await readPrivateJson(file).catch(error => {
      if (errorCode(error) === "ENOENT") return { version: 1, devices: {} };
      throw error;
    });
    if (!isRecord(value) || value.version !== 1 || !isRecord(value.devices)) throw invalidRegistration();
    const entries = Object.entries(value.devices).map(([id, registration]) => {
      if (!isRecord(registration)) throw invalidRegistration();
      return [id, parsePushRegistration(registration)] as const;
    });
    return new PushRegistrations(file, new Map(entries));
  }

  entries() { return this.registrations.entries(); }

  update(deviceId: string, registration?: PushRegistration, verify?: () => void) {
    const write = this.writes.then(async () => {
      verify?.();
      if (!registration && !this.registrations.has(deviceId)) return;
      const next = new Map(this.registrations);
      if (registration) next.set(deviceId, registration);
      else next.delete(deviceId);
      await writePrivateJson(this.file, { version: 1, devices: Object.fromEntries(next) });
      this.registrations = next;
    });
    this.writes = write.catch(() => {});
    return write;
  }

  close() { return this.writes; }
}

export function pushPlaintext(event: OwnerEvent, hostId: string, threadId: string, turnId: string): Buffer | undefined {
  if (!threadId) return;
  let body: string;
  switch (event.method) {
    case "turn/completed":
      body = event.params.failure || string(fields(event.params.turn).status) === "failed" ? "任务执行失败" : "任务已完成";
      break;
    case "turn/stalled": body = "任务长时间无进展"; break;
    case "codex/server-request": body = "任务等待你的确认"; break;
    default: return;
  }
  const requestId = event.method === "codex/server-request" ? event.params.id : undefined;
  const plaintext = Buffer.from(JSON.stringify({
    v: 1, type: event.method, hostId, threadId, ...(turnId ? { turnId } : {}),
    ...(typeof requestId === "string" || typeof requestId === "number" ? { requestId } : {}),
    title: "OPL Link", body,
  }));
  // Base64 expansion and the APNs envelope must fit APNs' 4096-byte alert limit.
  return plaintext.length <= MAX_PLAINTEXT_BYTES ? plaintext : undefined;
}

export function sealPushDelivery(plaintext: Buffer, { apnsToken, publicKey, sandbox }: PushRegistration): PushDelivery {
  const { enc, ct } = sealPushPayload(plaintext, publicKey);
  return { apnsToken, enc, ct, v: 1, ...(sandbox === undefined ? {} : { sandbox }) };
}
