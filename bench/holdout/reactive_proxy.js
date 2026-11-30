// Holdout benchmark: Vue/MobX-style reactive dependency graph.
// Exercises Proxy traps, Reflect.get/set, WeakMap, Map, Set, and dynamic dependency re-collection.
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

const targetMap = new WeakMap();
const proxyCache = new WeakMap();
const effectStack = [];
let activeEffect = null;

function track(target, key) {
  if (activeEffect === null) return;
  let depsMap = targetMap.get(target);
  if (depsMap === undefined) {
    depsMap = new Map();
    targetMap.set(target, depsMap);
  }
  let dep = depsMap.get(key);
  if (dep === undefined) {
    dep = new Set();
    depsMap.set(key, dep);
  }
  if (!dep.has(activeEffect)) {
    dep.add(activeEffect);
    activeEffect.deps.push(dep);
  }
}

function trigger(target, key) {
  const depsMap = targetMap.get(target);
  if (depsMap === undefined) return;
  const dep = depsMap.get(key);
  if (dep === undefined) return;
  const toRun = [];
  dep.forEach((eff) => {
    if (eff !== activeEffect) toRun.push(eff);
  });
  for (let i = 0; i < toRun.length; i++) {
    toRun[i].run();
  }
}

function cleanupEffect(eff) {
  const deps = eff.deps;
  for (let i = 0; i < deps.length; i++) {
    deps[i].delete(eff);
  }
  deps.length = 0;
}

function createEffect(fn) {
  const eff = {
    deps: [],
    run() {
      cleanupEffect(eff);
      effectStack.push(eff);
      activeEffect = eff;
      try {
        return fn();
      } finally {
        effectStack.pop();
        activeEffect = effectStack.length > 0 ? effectStack[effectStack.length - 1] : null;
      }
    },
  };
  eff.run();
  return eff;
}

const handler = {
  get(target, key, receiver) {
    track(target, key);
    const val = Reflect.get(target, key, receiver);
    if (val !== null && typeof val === "object") {
      return reactive(val);
    }
    return val;
  },
  set(target, key, value, receiver) {
    const oldVal = Reflect.get(target, key, receiver);
    const ok = Reflect.set(target, key, value, receiver);
    if (ok && oldVal !== value) {
      trigger(target, key);
    }
    return ok;
  },
};

function reactive(obj) {
  const existing = proxyCache.get(obj);
  if (existing !== undefined) return existing;
  const p = new Proxy(obj, handler);
  proxyCache.set(obj, p);
  return p;
}

const rng = makeRng(0xcafebabe);
const NODES = 32;
const nodes = new Array(NODES);
for (let i = 0; i < NODES; i++) {
  nodes[i] = reactive({
    id: i,
    enabled: (i & 1) === 0,
    stats: {
      a: (rng() & 0xff) | 0,
      b: (rng() & 0xff) | 0,
      weight: 1 + (rng() & 7),
    },
    bias: (rng() & 0x3f) | 0,
  });
}

let effectRuns = 0;
let checksum = 0x811c9dc5;

// Wire 48 reactive effects with conditional branches that dynamically switch tracked dependencies
const EFFECTS = 48;
for (let i = 0; i < EFFECTS; i++) {
  const n1 = nodes[i % NODES];
  const n2 = nodes[(i * 7 + 3) % NODES];
  const n3 = nodes[(i * 13 + 5) % NODES];
  createEffect(() => {
    let val = n1.bias;
    if (n1.enabled) {
      val += n1.stats.a * n1.stats.weight + n2.stats.b;
    } else {
      val += n2.stats.a + n3.stats.b * n3.stats.weight;
    }
    effectRuns++;
    checksum = Math.imul(checksum ^ (val + i), 0x01000193) >>> 0;
  });
}

const STEPS = 9000;
for (let s = 0; s < STEPS; s++) {
  const r = rng();
  const node = nodes[r % NODES];
  const op = (r >>> 8) & 7;
  if (op === 0) {
    node.enabled = !node.enabled;
  } else if (op < 3) {
    node.stats.a = (node.stats.a + ((r >>> 12) & 15) + 1) & 0x3ff;
  } else if (op < 5) {
    node.stats.b = (node.stats.b + ((r >>> 16) & 15) + 1) & 0x3ff;
  } else if (op === 5) {
    node.stats.weight = 1 + ((r >>> 20) & 7);
  } else {
    node.bias = (node.bias + ((r >>> 24) & 31) + 1) & 0x1ff;
  }
}

checksum = Math.imul(checksum ^ effectRuns, 0x01000193) >>> 0;
_print("RESULT " + checksum);
