import {
  createCipheriv,
  createDecipheriv,
  createHmac,
  createPrivateKey,
  createPublicKey,
  diffieHellman,
  generateKeyPairSync,
  hkdfSync,
  type KeyObject,
} from "node:crypto";

const KEM_ID = Buffer.from([0x00, 0x20]);
const KDF_ID = Buffer.from([0x00, 0x01]);
const AEAD_KEY_BYTES = 32;
const NONCE_BYTES = 12;
const INFO = Buffer.from("opl-link-push-v1", "utf8");
const KEM_SUITE = Buffer.concat([Buffer.from("KEM"), KEM_ID]);
const HPKE_SUITE = Buffer.concat([Buffer.from("HPKE"), KEM_ID, KDF_ID, Buffer.from([0x00, 0x02])]);
const X25519_PUBLIC_PREFIX = Buffer.from("302a300506032b656e032100", "hex");
const X25519_PRIVATE_PREFIX = Buffer.from("302e020100300506032b656e04220420", "hex");

function rawPublicKey(key: KeyObject): Buffer {
  const der = key.export({ type: "spki", format: "der" });
  if (!der.subarray(0, X25519_PUBLIC_PREFIX.length).equals(X25519_PUBLIC_PREFIX)) throw new Error("Invalid X25519 public key");
  return der.subarray(X25519_PUBLIC_PREFIX.length);
}

function rawPrivateKey(key: KeyObject): Buffer {
  const der = key.export({ type: "pkcs8", format: "der" });
  if (!der.subarray(0, X25519_PRIVATE_PREFIX.length).equals(X25519_PRIVATE_PREFIX)) throw new Error("Invalid X25519 private key");
  return der.subarray(X25519_PRIVATE_PREFIX.length);
}

function publicKey(raw: Buffer): KeyObject {
  if (raw.length !== 32) throw new Error("X25519 public key must be 32 bytes");
  return createPublicKey({ key: Buffer.concat([X25519_PUBLIC_PREFIX, raw]), type: "spki", format: "der" });
}

function privateKey(raw: Buffer): KeyObject {
  if (raw.length !== 32) throw new Error("X25519 private key must be 32 bytes");
  return createPrivateKey({ key: Buffer.concat([X25519_PRIVATE_PREFIX, raw]), type: "pkcs8", format: "der" });
}

function labeledExtract(salt: Buffer, suite: Buffer, label: string, ikm: Buffer): Buffer {
  return createHmac("sha256", salt.length ? salt : Buffer.alloc(32))
    .update(Buffer.concat([Buffer.from("HPKE-v1"), suite, Buffer.from(label), ikm])).digest();
}

function labeledExtractExpand(salt: Buffer, suite: Buffer, extractLabel: string, ikm: Buffer,
  expandLabel: string, context: Buffer, length: number): Buffer {
  const labeledIKM = Buffer.concat([Buffer.from("HPKE-v1"), suite, Buffer.from(extractLabel), ikm]);
  const size = Buffer.alloc(2);
  size.writeUInt16BE(length);
  const labeledInfo = Buffer.concat([size, Buffer.from("HPKE-v1"), suite, Buffer.from(expandLabel), context]);
  return Buffer.from(hkdfSync("sha256", labeledIKM, salt, labeledInfo, length));
}

function keySchedule(sharedSecret: Buffer, info: Buffer): { key: Buffer; nonce: Buffer } {
  const pskIDHash = labeledExtract(Buffer.alloc(0), HPKE_SUITE, "psk_id_hash", Buffer.alloc(0));
  const infoHash = labeledExtract(Buffer.alloc(0), HPKE_SUITE, "info_hash", info);
  const context = Buffer.concat([Buffer.from([0x00]), pskIDHash, infoHash]);
  return {
    key: labeledExtractExpand(sharedSecret, HPKE_SUITE, "secret", Buffer.alloc(0), "key", context, AEAD_KEY_BYTES),
    nonce: labeledExtractExpand(sharedSecret, HPKE_SUITE, "secret", Buffer.alloc(0), "base_nonce", context, NONCE_BYTES),
  };
}

function decode(value: string | Buffer): Buffer {
  if (Buffer.isBuffer(value)) return value;
  const bytes = Buffer.from(value, "base64");
  if (bytes.toString("base64") !== value && bytes.toString("base64url") !== value) throw new Error("Invalid base64");
  return bytes;
}

export interface PushKeyPair { privateKey: Buffer; publicKey: Buffer }
export interface SealedPushPayload { encapsulatedKey: Buffer; ciphertext: Buffer; enc: string; ct: string }

export function generatePushKeyPair(): PushKeyPair {
  const pair = generateKeyPairSync("x25519");
  return { privateKey: rawPrivateKey(pair.privateKey), publicKey: rawPublicKey(pair.publicKey) };
}

export function sealPushPayload(plaintext: string | Buffer, recipientPublicKey: string | Buffer, options: { encapsulatedPrivateKey?: Buffer; aad?: Buffer } = {}): SealedPushPayload {
  const recipient = decode(recipientPublicKey);
  const ephemeral = options.encapsulatedPrivateKey ? privateKey(options.encapsulatedPrivateKey) : generateKeyPairSync("x25519").privateKey;
  const enc = rawPublicKey(createPublicKey(ephemeral));
  const dh = diffieHellman({ privateKey: ephemeral, publicKey: publicKey(recipient) });
  const sharedSecret = labeledExtractExpand(Buffer.alloc(0), KEM_SUITE, "eae_prk", dh, "shared_secret", Buffer.concat([enc, recipient]), 32);
  const { key, nonce } = keySchedule(sharedSecret, INFO);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(options.aad ?? Buffer.alloc(0));
  const ciphertext = Buffer.concat([cipher.update(typeof plaintext === "string" ? Buffer.from(plaintext, "utf8") : plaintext), cipher.final(), cipher.getAuthTag()]);
  return { encapsulatedKey: enc, ciphertext, enc: enc.toString("base64url"), ct: ciphertext.toString("base64url") };
}

export function openPushPayload(encapsulatedKey: string | Buffer, ciphertext: string | Buffer, recipientPrivateKey: string | Buffer, options: { aad?: Buffer } = {}): Buffer {
  const enc = decode(encapsulatedKey), ct = decode(ciphertext), recipient = decode(recipientPrivateKey);
  if (enc.length !== 32 || recipient.length !== 32 || ct.length < 16) throw new Error("Invalid HPKE payload");
  const recipientKey = privateKey(recipient);
  const dh = diffieHellman({ privateKey: recipientKey, publicKey: publicKey(enc) });
  const recipientPublic = rawPublicKey(createPublicKey(recipientKey));
  const sharedSecret = labeledExtractExpand(Buffer.alloc(0), KEM_SUITE, "eae_prk", dh, "shared_secret", Buffer.concat([enc, recipientPublic]), 32);
  const { key, nonce } = keySchedule(sharedSecret, INFO);
  const decipher = createDecipheriv("aes-256-gcm", key, nonce);
  decipher.setAAD(options.aad ?? Buffer.alloc(0));
  decipher.setAuthTag(ct.subarray(-16));
  return Buffer.concat([decipher.update(ct.subarray(0, -16)), decipher.final()]);
}

export function createPushHPKEVector() {
  // Public fixture scalars. Production always lets Node generate the ephemeral key.
  const recipientPrivateKey = Buffer.from("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "hex");
  const encapsulatedPrivateKey = Buffer.from("202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f", "hex");
  const recipientPublicKey = rawPublicKey(createPublicKey(privateKey(recipientPrivateKey)));
  const plaintextUtf8 = '{"v":1,"type":"turn/completed","hostId":"host","threadId":"thread","title":"OPL Link","body":"任务已完成"}';
  const sealed = sealPushPayload(plaintextUtf8, recipientPublicKey, { encapsulatedPrivateKey });
  return {
    version: 1,
    suite: "X25519_SHA256_AES_GCM_256",
    infoUtf8: INFO.toString("utf8"),
    recipientPrivateKeyB64: recipientPrivateKey.toString("base64"),
    recipientPublicKeyB64: recipientPublicKey.toString("base64"),
    encapsulatedKeyB64: sealed.encapsulatedKey.toString("base64"),
    plaintextUtf8,
    ciphertextB64: sealed.ciphertext.toString("base64"),
  };
}
