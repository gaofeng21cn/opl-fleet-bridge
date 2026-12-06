import assert from "node:assert/strict";
import test from "node:test";
import { readFile } from "node:fs/promises";
import { createPushHPKEVector, openPushPayload, sealPushPayload } from "../dist/push-crypto.js";

const fixtureURL = new URL("../../fixtures/push-hpke-vector.json", import.meta.url);
const vector = JSON.parse(await readFile(fixtureURL, "utf8")) as ReturnType<typeof createPushHPKEVector>;

test("opens the shared RFC 9180 Node and SwiftCrypto vector", () => {
  assert.equal(vector.version, 1);
  assert.equal(vector.suite, "X25519_SHA256_AES_GCM_256");
  assert.equal(vector.infoUtf8, "opl-link-push-v1");
  assert.equal(openPushPayload(vector.encapsulatedKeyB64, vector.ciphertextB64, vector.recipientPrivateKeyB64).toString("utf8"), vector.plaintextUtf8);
  assert.equal(JSON.stringify(createPushHPKEVector()), JSON.stringify(vector));
  console.log(`HPKE_VECTOR_VERIFIED suite=${vector.suite} plaintext_bytes=${Buffer.byteLength(vector.plaintextUtf8)}`);
});

test("seals and opens payloads and rejects authenticated-data tampering", () => {
  const sealed = sealPushPayload(vector.plaintextUtf8, vector.recipientPublicKeyB64);
  assert.equal(openPushPayload(sealed.enc, sealed.ct, vector.recipientPrivateKeyB64).toString("utf8"), vector.plaintextUtf8);
  const ciphertext = Buffer.from(sealed.ciphertext);
  ciphertext[ciphertext.length - 1] ^= 1;
  assert.throws(() => openPushPayload(sealed.encapsulatedKey, ciphertext, vector.recipientPrivateKeyB64));
});
