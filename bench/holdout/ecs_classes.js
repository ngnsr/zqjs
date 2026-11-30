// Holdout benchmark: ES6 class hierarchy with extends/super, #private fields/methods, and get/set accessors.
// Exercises class inheritance, super calls, private field slots, and accessor property dispatch.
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

class Entity {
  #id;
  #x;
  #y;
  #energy;
  #maxEnergy;

  constructor(id, x, y, maxEnergy) {
    this.#id = id | 0;
    this.#x = x | 0;
    this.#y = y | 0;
    this.#maxEnergy = maxEnergy | 0;
    this.#energy = maxEnergy | 0;
  }

  get id() {
    return this.#id;
  }

  get x() {
    return this.#x;
  }
  set x(v) {
    const n = v | 0;
    this.#x = n < 0 ? 0 : n > 1024 ? 1024 : n;
  }

  get y() {
    return this.#y;
  }
  set y(v) {
    const n = v | 0;
    this.#y = n < 0 ? 0 : n > 1024 ? 1024 : n;
  }

  get energy() {
    return this.#energy;
  }
  set energy(v) {
    const n = v | 0;
    this.#energy = n < 0 ? 0 : n > this.#maxEnergy ? this.#maxEnergy : n;
  }

  #regen(amount) {
    this.energy = this.#energy + amount;
  }

  spend(cost) {
    if (this.#energy < cost) return false;
    this.#energy -= cost;
    return true;
  }

  step(dt) {
    this.#regen(dt);
  }

  digest() {
    let h = this.#id;
    h = Math.imul(h ^ this.#x, 0x01000193) >>> 0;
    h = Math.imul(h ^ this.#y, 0x01000193) >>> 0;
    h = Math.imul(h ^ this.#energy, 0x01000193) >>> 0;
    return h;
  }
}

class Mover extends Entity {
  #vx;
  #vy;
  #drag;

  constructor(id, x, y, vx, vy, maxEnergy) {
    super(id, x, y, maxEnergy);
    this.#vx = vx | 0;
    this.#vy = vy | 0;
    this.#drag = 1;
  }

  get vx() {
    return this.#vx;
  }
  set vx(v) {
    const n = v | 0;
    this.#vx = n < -16 ? -16 : n > 16 ? 16 : n;
  }

  get vy() {
    return this.#vy;
  }
  set vy(v) {
    const n = v | 0;
    this.#vy = n < -16 ? -16 : n > 16 ? 16 : n;
  }

  step(dt) {
    super.step(dt);
    const nx = this.x + this.#vx * dt;
    const ny = this.y + this.#vy * dt;
    if (nx < 0 || nx > 1024) this.vx = -this.#vx;
    if (ny < 0 || ny > 1024) this.vy = -this.#vy;
    this.x = nx;
    this.y = ny;
    if ((this.id & 3) === 0 && this.#drag > 0 && this.energy > 50) {
      this.spend(1);
    }
  }

  digest() {
    let h = super.digest();
    h = Math.imul(h ^ (this.#vx & 0xff), 0x01000193) >>> 0;
    h = Math.imul(h ^ (this.#vy & 0xff), 0x01000193) >>> 0;
    return h;
  }
}

class Agent extends Mover {
  #shield;
  #score;
  #cooldown;

  constructor(id, x, y, vx, vy) {
    super(id, x, y, vx, vy, 120);
    this.#shield = 40;
    this.#score = 0;
    this.#cooldown = 0;
  }

  get shield() {
    return this.#shield;
  }
  set shield(v) {
    const n = v | 0;
    this.#shield = n < 0 ? 0 : n > 100 ? 100 : n;
  }

  get power() {
    return this.energy + this.#shield * 2 + this.#score;
  }

  #bumpScore(delta) {
    this.#score = (this.#score + delta) | 0;
  }

  step(dt) {
    super.step(dt);
    if (this.#cooldown > 0) this.#cooldown--;
    if (this.#shield < 80 && this.spend(3)) {
      this.shield = this.#shield + 2;
    }
  }

  interact(other) {
    if (this.#cooldown > 0) return;
    const dx = this.x - other.x;
    const dy = this.y - other.y;
    if (dx * dx + dy * dy <= 4096) {
      if (this.spend(5)) {
        other.shield = other.shield - 4;
        this.#bumpScore(3);
        this.#cooldown = 2;
      }
    }
  }

  digest() {
    let h = super.digest();
    h = Math.imul(h ^ this.#shield, 0x01000193) >>> 0;
    h = Math.imul(h ^ this.#score, 0x01000193) >>> 0;
    h = Math.imul(h ^ this.power, 0x01000193) >>> 0;
    return h;
  }
}

class Turret extends Entity {
  #ammo;
  #hits;

  constructor(id, x, y) {
    super(id, x, y, 80);
    this.#ammo = 30;
    this.#hits = 0;
  }

  get ammo() {
    return this.#ammo;
  }

  step(dt) {
    super.step(dt);
    if (this.#ammo < 30 && this.spend(4)) {
      this.#ammo += 2;
    }
  }

  fire(agent) {
    if (this.#ammo <= 0) return;
    const dx = this.x - agent.x;
    const dy = this.y - agent.y;
    if (dx * dx + dy * dy <= 16384) {
      this.#ammo--;
      agent.shield = agent.shield - 3;
      this.#hits++;
    }
  }

  digest() {
    let h = super.digest();
    h = Math.imul(h ^ this.#ammo, 0x01000193) >>> 0;
    h = Math.imul(h ^ this.#hits, 0x01000193) >>> 0;
    return h;
  }
}

const rng = makeRng(0xfeedface);
const AGENTS = 64;
const TURRETS = 16;
const agents = new Array(AGENTS);
const turrets = new Array(TURRETS);

for (let i = 0; i < AGENTS; i++) {
  const r1 = rng();
  const r2 = rng();
  const vx = ((r1 >>> 16) % 13) - 6;
  const vy = ((r2 >>> 16) % 13) - 6;
  agents[i] = new Agent(i + 1, r1 & 1023, r2 & 1023, vx === 0 ? 2 : vx, vy === 0 ? -2 : vy);
}

for (let i = 0; i < TURRETS; i++) {
  turrets[i] = new Turret(1000 + i, rng() & 1023, rng() & 1023);
}

const TICKS = 600;
for (let t = 0; t < TICKS; t++) {
  for (let i = 0; i < AGENTS; i++) {
    agents[i].step(1);
  }
  for (let i = 0; i < TURRETS; i++) {
    turrets[i].step(1);
  }
  for (let i = 0; i < AGENTS; i++) {
    const a = agents[i];
    const b = agents[(i + (t & 7) + 1) % AGENTS];
    a.interact(b);
  }
  for (let i = 0; i < TURRETS; i++) {
    turrets[i].fire(agents[(t + i * 3) % AGENTS]);
  }
}

let checksum = 0x811c9dc5;
for (let i = 0; i < AGENTS; i++) {
  checksum = Math.imul(checksum ^ agents[i].digest(), 0x01000193) >>> 0;
}
for (let i = 0; i < TURRETS; i++) {
  checksum = Math.imul(checksum ^ turrets[i].digest(), 0x01000193) >>> 0;
}

_print("RESULT " + checksum);
