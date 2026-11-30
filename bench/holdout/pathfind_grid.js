// Holdout benchmark: A* and Dijkstra grid pathfinding with Int32Array, binary heap, Map, and Set.
// Exercises typed arrays, binary min-heap operations, Map portal lookups, and Set membership.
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

class MinHeap {
  constructor(capacity) {
    this.nodes = new Int32Array(capacity);
    this.keys = new Int32Array(capacity);
    this.size = 0;
  }

  clear() {
    this.size = 0;
  }

  push(node, key) {
    let i = this.size++;
    const nodes = this.nodes;
    const keys = this.keys;
    while (i > 0) {
      const p = (i - 1) >> 1;
      if (keys[p] <= key) break;
      nodes[i] = nodes[p];
      keys[i] = keys[p];
      i = p;
    }
    nodes[i] = node;
    keys[i] = key;
  }

  pop() {
    const nodes = this.nodes;
    const keys = this.keys;
    const top = nodes[0];
    const n = --this.size;
    if (n > 0) {
      const lastNode = nodes[n];
      const lastKey = keys[n];
      let i = 0;
      const half = n >> 1;
      while (i < half) {
        let c = (i << 1) + 1;
        const r = c + 1;
        if (r < n && keys[r] < keys[c]) c = r;
        if (lastKey <= keys[c]) break;
        nodes[i] = nodes[c];
        keys[i] = keys[c];
        i = c;
      }
      nodes[i] = lastNode;
      keys[i] = lastKey;
    }
    return top;
  }
}

const W = 48;
const H = 48;
const CELLS = W * H;
const INF = 0x3fffffff;

const rng = makeRng(0x31415926);
const terrain = new Int32Array(CELLS);
const openCells = [];

for (let y = 0; y < H; y++) {
  for (let x = 0; x < W; x++) {
    const idx = y * W + x;
    const r = rng();
    // ~24% impassable walls, otherwise movement cost 1..7
    if ((r & 1023) < 245) {
      terrain[idx] = 0;
    } else {
      terrain[idx] = 1 + ((r >>> 10) % 7);
      openCells.push(idx);
    }
  }
}

// Sparse one-way portal edges stored in a Map
const portals = new Map();
for (let i = 0; i < 48; i++) {
  const from = openCells[rng() % openCells.length];
  const to = openCells[rng() % openCells.length];
  if (from !== to && !portals.has(from)) {
    portals.set(from, { to, cost: 2 + (rng() & 3) });
  }
}

const gScore = new Int32Array(CELLS);
const parent = new Int32Array(CELLS);
const heap = new MinHeap(CELLS * 4);
const closed = new Set();

const DX = new Int32Array([1, -1, 0, 0]);
const DY = new Int32Array([0, 0, 1, -1]);

function search(start, goal, useHeuristic) {
  gScore.fill(INF);
  parent.fill(-1);
  heap.clear();
  closed.clear();

  const gx = goal % W;
  const gy = (goal / W) | 0;

  gScore[start] = 0;
  heap.push(start, 0);

  let expanded = 0;
  while (heap.size > 0) {
    const cur = heap.pop();
    if (closed.has(cur)) continue;
    closed.add(cur);
    expanded++;

    if (cur === goal) break;

    const curG = gScore[cur];
    const cx = cur % W;
    const cy = (cur / W) | 0;

    for (let d = 0; d < 4; d++) {
      const nx = cx + DX[d];
      const ny = cy + DY[d];
      if (nx < 0 || nx >= W || ny < 0 || ny >= H) continue;
      const next = ny * W + nx;
      const stepCost = terrain[next];
      if (stepCost === 0 || closed.has(next)) continue;
      const ng = curG + stepCost;
      if (ng < gScore[next]) {
        gScore[next] = ng;
        parent[next] = cur;
        const h = useHeuristic ? Math.abs(nx - gx) + Math.abs(ny - gy) : 0;
        heap.push(next, ng + h);
      }
    }

    const portal = portals.get(cur);
    if (portal !== undefined && !closed.has(portal.to)) {
      const ng = curG + portal.cost;
      if (ng < gScore[portal.to]) {
        gScore[portal.to] = ng;
        parent[portal.to] = cur;
        const px = portal.to % W;
        const py = (portal.to / W) | 0;
        const h = useHeuristic ? Math.abs(px - gx) + Math.abs(py - gy) : 0;
        heap.push(portal.to, ng + h);
      }
    }
  }

  let acc = expanded;
  if (gScore[goal] < INF) {
    acc = Math.imul(acc ^ gScore[goal], 0x01000193) >>> 0;
    let node = goal;
    let hops = 0;
    while (node !== -1 && hops <= CELLS) {
      acc = Math.imul(acc ^ node, 0x01000193) >>> 0;
      node = parent[node];
      hops++;
    }
  }
  return acc >>> 0;
}

const QUERIES = 90;
let checksum = 0x811c9dc5;

for (let q = 0; q < QUERIES; q++) {
  const start = openCells[rng() % openCells.length];
  const goal = openCells[rng() % openCells.length];
  const useHeuristic = (q & 1) === 0;
  const res = search(start, goal, useHeuristic);
  checksum = Math.imul(checksum ^ res, 0x01000193) >>> 0;
}

_print("RESULT " + checksum);
