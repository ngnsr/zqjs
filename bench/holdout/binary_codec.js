// Holdout benchmark: Binary wire-protocol packet encode/decode.
// Exercises ArrayBuffer, DataView, Uint8Array, Float32Array, TextEncoder, and TextDecoder.
const _print = typeof print === "function" ? print : console.log;

function makeRng(seed) {
  let s = seed | 0;
  return function next() {
    s = (s + 0x6d2b79f5) | 0;
    let t = Math.imul(s ^ (s >>> 15), 1 | s);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0);
  };
}

const MAGIC = 0x5a514a53; // "ZQJS"
const TAG_PREFIXES = [
  "sensor-alpha-",
  "telemetry-β-",
  "frame-Ω-",
  "node-delta-",
  "stream-λ-",
  "metric-✓-",
];

const encoder = new TextEncoder();
const decoder = new TextDecoder();

function fnv1aBytes(bytes, len) {
  let h = 0x811c9dc5;
  for (let i = 0; i < len; i++) {
    h = Math.imul(h ^ bytes[i], 0x01000193) >>> 0;
  }
  return h;
}

function encodePacket(seq, flags, tag, vec, scratchBuf) {
  const tagBytes = encoder.encode(tag);
  const tagLen = tagBytes.length;
  const vecLen = vec.length;
  // Header (16) + tagBytes + padding to 4-byte boundary + vec (vecLen*4) + trailer (4)
  const paddedTagLen = (tagLen + 3) & ~3;
  const payloadOffset = 16 + paddedTagLen;
  const bodyLen = payloadOffset + vecLen * 4;
  const totalLen = bodyLen + 4;

  const buf = (seq & 3) === 0 ? new ArrayBuffer(totalLen) : scratchBuf;
  const view = new DataView(buf, 0, totalLen);
  const bytes = new Uint8Array(buf, 0, totalLen);

  view.setUint32(0, MAGIC, false);
  view.setUint32(4, seq >>> 0, true);
  view.setUint16(8, flags & 0xffff, false);
  view.setUint16(10, tagLen, true);
  view.setUint16(12, vecLen, true);
  view.setUint16(14, paddedTagLen - tagLen, true);

  bytes.set(tagBytes, 16);
  for (let i = tagLen; i < paddedTagLen; i++) {
    bytes[16 + i] = 0;
  }

  for (let i = 0; i < vecLen; i++) {
    view.setFloat32(payloadOffset + i * 4, vec[i], true);
  }

  const crc = fnv1aBytes(bytes, bodyLen);
  view.setUint32(bodyLen, crc, true);
  return { buf, totalLen };
}

function decodePacket(buf, totalLen) {
  const view = new DataView(buf, 0, totalLen);
  const bytes = new Uint8Array(buf, 0, totalLen);

  if (view.getUint32(0, false) !== MAGIC) return 0;
  const seq = view.getUint32(4, true);
  const flags = view.getUint16(8, false);
  const tagLen = view.getUint16(10, true);
  const vecLen = view.getUint16(12, true);
  const padLen = view.getUint16(14, true);

  const payloadOffset = 16 + tagLen + padLen;
  const bodyLen = payloadOffset + vecLen * 4;
  if (bodyLen + 4 !== totalLen) return 0;

  const expectedCrc = view.getUint32(bodyLen, true);
  const actualCrc = fnv1aBytes(bytes, bodyLen);
  if (expectedCrc !== actualCrc) return 0;

  const tag = decoder.decode(bytes.subarray(16, 16 + tagLen));

  // Copy aligned float32 payload into a Float32Array via DataView for endian-independent bits
  const f32 = new Float32Array(vecLen);
  let vecBits = 0;
  for (let i = 0; i < vecLen; i++) {
    const val = view.getFloat32(payloadOffset + i * 4, true);
    f32[i] = val;
    vecBits = Math.imul(vecBits ^ view.getUint32(payloadOffset + i * 4, true), 0x01000193) >>> 0;
  }

  let acc = (seq ^ (flags << 16) ^ (tag.length << 8) ^ f32.length) >>> 0;
  for (let i = 0; i < tag.length; i++) {
    acc = Math.imul(acc ^ tag.charCodeAt(i), 0x01000193) >>> 0;
  }
  acc = Math.imul(acc ^ vecBits ^ actualCrc, 0x01000193) >>> 0;
  return acc;
}

const rng = makeRng(0x13579bdf);
const scratchBuf = new ArrayBuffer(256);
const vecScratch = new Float32Array(12);

const FRAMES = 6000;
let checksum = 0x9e3779b9;

for (let i = 0; i < FRAMES; i++) {
  const r1 = rng();
  const r2 = rng();
  const flags = (r1 ^ (r2 >>> 16)) & 0xffff;
  const prefix = TAG_PREFIXES[r1 % TAG_PREFIXES.length];
  const tag = prefix + (r2 & 0xfff);
  const vecLen = 4 + (r1 & 7);
  const vec = vecScratch.subarray(0, vecLen);
  for (let j = 0; j < vecLen; j++) {
    // Exact dyadic rationals representable identically in float32
    const q = ((rng() & 0x3ff) - 512) * 0.125;
    vec[j] = q;
  }

  const pkt = encodePacket(i + 1, flags, tag, vec, scratchBuf);
  const digest = decodePacket(pkt.buf, pkt.totalLen);
  checksum = Math.imul(checksum ^ digest, 0x01000193) >>> 0;
}

_print("RESULT " + checksum);
