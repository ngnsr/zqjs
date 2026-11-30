// Holdout benchmark: Generators, yield* delegation, and ES2025 Iterator.prototype helper chains.
// Exercises function*, yield*, Iterator.prototype.{map, filter, take, reduce}, and lazy pipelines.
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

function* lcgSegment(seed, count) {
  let x = seed | 0;
  for (let i = 0; i < count; i++) {
    x = (Math.imul(x, 1664525) + 1013904223) | 0;
    yield x >>> 0;
  }
}

function* interleavedStream(seed, segments, segLen) {
  let cur = seed >>> 0;
  for (let s = 0; s < segments; s++) {
    cur = Math.imul(cur ^ (s + 1), 0x01000193) >>> 0;
    yield* lcgSegment(cur, segLen);
    yield (cur ^ 0x5a5a5a5a) >>> 0;
  }
}

function buildTree(rng, depth) {
  const val = rng() & 0xffff;
  if (depth === 0) {
    return { val, left: null, right: null };
  }
  return {
    val,
    left: buildTree(rng, depth - 1),
    right: buildTree(rng, depth - 1),
  };
}

function* walkTree(node) {
  if (node === null) return;
  yield* walkTree(node.left);
  yield node.val;
  yield* walkTree(node.right);
}

const rng = makeRng(0x0badc0de);
const tree = buildTree(rng, 7); // 255 nodes

const ROUNDS = 220;
let checksum = 0x811c9dc5;

for (let r = 0; r < ROUNDS; r++) {
  const seed = rng();

  // Pipeline 1: segmented generator + yield* -> map -> filter -> map -> take -> reduce
  const sum1 = interleavedStream(seed, 12, 40)
    .map((v, idx) => ((v ^ (idx * 2654435761)) >>> 0) & 0xfffff)
    .filter((v) => (v & 3) !== 0)
    .map((v) => (v * 3 + 7) >>> 0)
    .take(240)
    .reduce((acc, v) => Math.imul(acc ^ v, 0x01000193) >>> 0, seed >>> 0);

  // Pipeline 2: recursive yield* tree traversal -> filter -> map -> take -> reduce
  const mask = (r & 7) + 1;
  const sum2 = walkTree(tree)
    .filter((v) => (v % mask) !== 0)
    .map((v, idx) => ((v + idx * 17) ^ seed) >>> 0)
    .take(120)
    .reduce((acc, v) => Math.imul(acc ^ v, 0x01000193) >>> 0, sum1);

  checksum = Math.imul(checksum ^ sum1 ^ sum2, 0x01000193) >>> 0;
}

_print("RESULT " + checksum);
