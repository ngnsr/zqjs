// SPDX-License-Identifier: Apache-2.0
// Classic benchmark: Splay tree GC & write-barrier stress (clean-room).
// Builds a multi-thousand-node splay tree with nested payload objects and
// repeatedly inserts, removes, and splays nodes to stress generational GC
// and old-to-young write barriers.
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

class SplayNode {
  constructor(key, value) {
    this.key = key;
    this.value = value;
    this.left = null;
    this.right = null;
  }
}

class SplayTree {
  constructor() {
    this.root = null;
    this.size = 0;
  }

  isEmpty() {
    return this.root === null;
  }

  splay(key) {
    if (this.root === null) return;
    const dummy = new SplayNode(0, null);
    let left = dummy;
    let right = dummy;
    let current = this.root;

    while (true) {
      if (key < current.key) {
        if (current.left === null) break;
        if (key < current.left.key) {
          const tmp = current.left;
          current.left = tmp.right;
          tmp.right = current;
          current = tmp;
          if (current.left === null) break;
        }
        right.left = current;
        right = current;
        current = current.left;
      } else if (key > current.key) {
        if (current.right === null) break;
        if (key > current.right.key) {
          const tmp = current.right;
          current.right = tmp.left;
          tmp.left = current;
          current = tmp;
          if (current.right === null) break;
        }
        left.right = current;
        left = current;
        current = current.right;
      } else {
        break;
      }
    }

    left.right = current.left;
    right.left = current.right;
    current.left = dummy.right;
    current.right = dummy.left;
    this.root = current;
  }

  insert(key, value) {
    if (this.root === null) {
      this.root = new SplayNode(key, value);
      this.size++;
      return true;
    }
    this.splay(key);
    if (this.root.key === key) {
      this.root.value = value;
      return false;
    }
    const node = new SplayNode(key, value);
    if (key > this.root.key) {
      node.left = this.root;
      node.right = this.root.right;
      this.root.right = null;
    } else {
      node.right = this.root;
      node.left = this.root.left;
      this.root.left = null;
    }
    this.root = node;
    this.size++;
    return true;
  }

  remove(key) {
    if (this.root === null) return null;
    this.splay(key);
    if (this.root.key !== key) return null;
    const removed = this.root;
    if (this.root.left === null) {
      this.root = this.root.right;
    } else {
      const right = this.root.right;
      this.root = this.root.left;
      this.splay(key);
      this.root.right = right;
    }
    this.size--;
    return removed;
  }

  findGreatestLessThan(key) {
    if (this.root === null) return null;
    this.splay(key);
    if (this.root.key < key) return this.root;
    if (this.root.left !== null) {
      let current = this.root.left;
      while (current.right !== null) {
        current = current.right;
      }
      return current;
    }
    return null;
  }
}

function generatePayload(depth, tag) {
  if (depth === 0) {
    return {
      array: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9],
      tag: tag,
      label: "leaf-" + (tag & 0xff),
    };
  }
  return {
    left: generatePayload(depth - 1, tag ^ 0x5a5a),
    right: generatePayload(depth - 1, tag + 1),
  };
}

const TREE_SIZE = 4000;
const PAYLOAD_DEPTH = 3;
const MODIFICATIONS = 90;
const OPS_PER_MOD = 60;

const rng = makeRng(0x51a7beef);
const tree = new SplayTree();

for (let i = 0; i < TREE_SIZE; i++) {
  let key = rng();
  while (!tree.insert(key, generatePayload(PAYLOAD_DEPTH, key))) {
    key = rng();
  }
}

let removedSum = 0;
for (let m = 0; m < MODIFICATIONS; m++) {
  for (let i = 0; i < OPS_PER_MOD; i++) {
    let key = rng();
    while (!tree.insert(key, generatePayload(PAYLOAD_DEPTH, key))) {
      key = rng();
    }
    const target = tree.findGreatestLessThan(rng());
    if (target !== null) {
      const rem = tree.remove(target.key);
      if (rem !== null) {
        removedSum = Math.imul(removedSum ^ rem.key, 0x01000193) >>> 0;
      }
    }
  }
}

// Traverse remaining tree iteratively to fold keys and leaf payload tags into checksum.
let checksum = Math.imul(0x811c9dc5 ^ tree.size, 0x01000193) >>> 0;
checksum = Math.imul(checksum ^ removedSum, 0x01000193) >>> 0;
const stack = [];
let cur = tree.root;
while (cur !== null || stack.length > 0) {
  while (cur !== null) {
    stack.push(cur);
    cur = cur.left;
  }
  cur = stack.pop();
  checksum = Math.imul(checksum ^ cur.key, 0x01000193) >>> 0;
  let leaf = cur.value;
  while (leaf.left !== undefined) leaf = leaf.left;
  checksum = Math.imul(checksum ^ (leaf.tag | 0), 0x01000193) >>> 0;
  cur = cur.right;
}

_print("RESULT " + checksum);
