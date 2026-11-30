// SPDX-License-Identifier: Apache-2.0
// Classic benchmark: Pure-JS SHA-256 (FIPS 180-4) over deterministic buffers (clean-room).
// Exercises Uint32Array/Uint8Array indexing and heavy 32-bit bitwise shifts,
// rotations, XORs, and modular additions.
const _print = typeof print === "function" ? print : console.log;

function makeRng(seed) {
  let s = seed | 0;
  return function next() {
    s = (s + 0x6d2b79f5) | 0;
    let t = Math.imul(s ^ (s >>> 15), 1 | s);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
}

// First 32 bits of the fractional parts of the cube roots of the first 64 primes.
const K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

const W = new Uint32Array(64);
const H = new Uint32Array(8);

function sha256(bytes, len) {
  H[0] = 0x6a09e667;
  H[1] = 0xbb67ae85;
  H[2] = 0x3c6ef372;
  H[3] = 0xa54ff53a;
  H[4] = 0x510e527f;
  H[5] = 0x9b05688c;
  H[6] = 0x1f83d9ab;
  H[7] = 0x5be0cd19;

  // Compute padded length (multiple of 64 bytes with 0x80 + 8-byte bit length).
  const totalLen = ((len + 9 + 63) & ~63);
  const blocks = totalLen >>> 6;

  for (let b = 0; b < blocks; b++) {
    const base = b << 6;
    for (let i = 0; i < 16; i++) {
      const idx = base + (i << 2);
      let b0 = 0, b1 = 0, b2 = 0, b3 = 0;
      if (idx < len) b0 = bytes[idx]; else if (idx === len) b0 = 0x80;
      if (idx + 1 < len) b1 = bytes[idx + 1]; else if (idx + 1 === len) b1 = 0x80;
      if (idx + 2 < len) b2 = bytes[idx + 2]; else if (idx + 2 === len) b2 = 0x80;
      if (idx + 3 < len) b3 = bytes[idx + 3]; else if (idx + 3 === len) b3 = 0x80;
      W[i] = ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3) >>> 0;
    }
    if (b === blocks - 1) {
      const bitLenHi = Math.floor(len / 0x20000000) >>> 0;
      const bitLenLo = (len << 3) >>> 0;
      W[14] = bitLenHi;
      W[15] = bitLenLo;
    }

    for (let i = 16; i < 64; i++) {
      const w15 = W[i - 15];
      const w2 = W[i - 2];
      const s0 = ((w15 >>> 7) | (w15 << 25)) ^ ((w15 >>> 18) | (w15 << 14)) ^ (w15 >>> 3);
      const s1 = ((w2 >>> 17) | (w2 << 15)) ^ ((w2 >>> 19) | (w2 << 13)) ^ (w2 >>> 10);
      W[i] = (W[i - 16] + s0 + W[i - 7] + s1) >>> 0;
    }

    let a = H[0];
    let b0 = H[1];
    let c = H[2];
    let d = H[3];
    let e = H[4];
    let f = H[5];
    let g = H[6];
    let h = H[7];

    for (let i = 0; i < 64; i++) {
      const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
      const ch = (e & f) ^ (~e & g);
      const temp1 = (h + S1 + ch + K[i] + W[i]) | 0;
      const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
      const maj = (a & b0) ^ (a & c) ^ (b0 & c);
      const temp2 = (S0 + maj) | 0;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) | 0;
      d = c;
      c = b0;
      b0 = a;
      a = (temp1 + temp2) | 0;
    }

    H[0] = (H[0] + a) >>> 0;
    H[1] = (H[1] + b0) >>> 0;
    H[2] = (H[2] + c) >>> 0;
    H[3] = (H[3] + d) >>> 0;
    H[4] = (H[4] + e) >>> 0;
    H[5] = (H[5] + f) >>> 0;
    H[6] = (H[6] + g) >>> 0;
    H[7] = (H[7] + h) >>> 0;
  }

  return H;
}

// Self-check against FIPS 180-4 test vector: SHA-256("abc")
const abc = new Uint8Array([0x61, 0x62, 0x63]);
const abcDigest = sha256(abc, 3);
if (
  abcDigest[0] !== 0xba7816bf ||
  abcDigest[1] !== 0x8f01cfea ||
  abcDigest[2] !== 0x414140de ||
  abcDigest[3] !== 0x5dae2223 ||
  abcDigest[4] !== 0xb00361a3 ||
  abcDigest[5] !== 0x96177a9c ||
  abcDigest[6] !== 0xb410ff61 ||
  abcDigest[7] !== 0xf20015ad
) {
  throw new Error("SHA-256 self-check failed");
}

const rng = makeRng(0x256c0de1);
const SIZES = [64, 257, 1024, 4096, 8192];
const MAX_SIZE = 8192;
const buf = new Uint8Array(MAX_SIZE);
for (let i = 0; i < MAX_SIZE; i++) {
  buf[i] = rng() & 0xff;
}

const ROUNDS = 16;
let checksum = 0x811c9dc5;

for (let r = 0; r < ROUNDS; r++) {
  for (let s = 0; s < SIZES.length; s++) {
    const len = SIZES[s];
    const digest = sha256(buf, len);
    // Feed digest words back into the start of buf and into checksum.
    for (let i = 0; i < 8; i++) {
      const w = digest[i];
      checksum = Math.imul(checksum ^ w, 0x01000193) >>> 0;
      const off = i << 2;
      buf[off] = (w >>> 24) & 0xff;
      buf[off + 1] = (w >>> 16) & 0xff;
      buf[off + 2] = (w >>> 8) & 0xff;
      buf[off + 3] = w & 0xff;
    }
  }
}

_print("RESULT " + checksum);
