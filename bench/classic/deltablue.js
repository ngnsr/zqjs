// SPDX-License-Identifier: Apache-2.0
// Classic benchmark: DeltaBlue incremental constraint solver (clean-room).
// Exercises class hierarchies, polymorphic method dispatch, graph traversal,
// and incremental constraint planning (chain & projection tests).
const _print = typeof print === "function" ? print : console.log;

class Strength {
  constructor(value, name) {
    this.value = value;
    this.name = name;
  }

  static stronger(s1, s2) {
    return s1.value < s2.value;
  }

  static weaker(s1, s2) {
    return s1.value > s2.value;
  }

  static weakestOf(s1, s2) {
    return Strength.weaker(s1, s2) ? s1 : s2;
  }

  nextWeaker() {
    switch (this.value) {
      case 0: return Strength.STRONG_PREFERRED;
      case 1: return Strength.PREFERRED;
      case 2: return Strength.STRONG_DEFAULT;
      case 3: return Strength.NORMAL;
      case 4: return Strength.WEAK_DEFAULT;
      case 5: return Strength.WEAKEST;
      default: return Strength.WEAKEST;
    }
  }
}

Strength.REQUIRED = new Strength(0, "required");
Strength.STRONG_PREFERRED = new Strength(1, "strongPreferred");
Strength.PREFERRED = new Strength(2, "preferred");
Strength.STRONG_DEFAULT = new Strength(3, "strongDefault");
Strength.NORMAL = new Strength(4, "normal");
Strength.WEAK_DEFAULT = new Strength(5, "weakDefault");
Strength.WEAKEST = new Strength(6, "weakest");

const DIR_NONE = 0;
const DIR_FORWARD = 1;
const DIR_BACKWARD = -1;

class Variable {
  constructor(name, initialValue) {
    this.name = name;
    this.value = initialValue | 0;
    this.constraints = [];
    this.determinedBy = null;
    this.mark = 0;
    this.walkStrength = Strength.WEAKEST;
    this.stay = true;
  }

  addConstraint(c) {
    this.constraints.push(c);
  }

  removeConstraint(c) {
    const list = this.constraints;
    const idx = list.indexOf(c);
    if (idx !== -1) {
      list.splice(idx, 1);
    }
    if (this.determinedBy === c) {
      this.determinedBy = null;
    }
  }
}

class Constraint {
  constructor(strength) {
    this.strength = strength;
  }

  addConstraint(planner) {
    this.addToGraph();
    planner.incrementalAdd(this);
  }

  destroyConstraint(planner) {
    if (this.isSatisfied()) {
      planner.incrementalRemove(this);
    } else {
      this.removeFromGraph();
    }
  }

  satisfy(mark, planner) {
    this.chooseMethod(mark);
    if (!this.isSatisfied()) {
      if (this.strength === Strength.REQUIRED) {
        throw new Error("Could not satisfy required constraint");
      }
      return null;
    }
    this.markInputs(mark);
    const out = this.output();
    const overridden = out.determinedBy;
    if (overridden !== null) overridden.markUnsatisfied();
    out.determinedBy = this;
    if (!planner.addPropagate(this, mark)) {
      throw new Error("Cycle encountered in constraint graph");
    }
    out.mark = mark;
    return overridden;
  }

  isInput() {
    return false;
  }
}

class UnaryConstraint extends Constraint {
  constructor(v, strength, planner) {
    super(strength);
    this.myOutput = v;
    this.satisfied = false;
    this.addConstraint(planner);
  }

  addToGraph() {
    this.myOutput.addConstraint(this);
    this.satisfied = false;
  }

  removeFromGraph() {
    if (this.myOutput !== null) {
      this.myOutput.removeConstraint(this);
    }
    this.satisfied = false;
  }

  chooseMethod(mark) {
    this.satisfied =
      this.myOutput.mark !== mark &&
      Strength.stronger(this.strength, this.myOutput.walkStrength);
  }

  isSatisfied() {
    return this.satisfied;
  }

  markInputs() {}

  output() {
    return this.myOutput;
  }

  recalculate() {
    this.myOutput.walkStrength = this.strength;
    this.myOutput.stay = !this.isInput();
    if (this.myOutput.stay) this.execute();
  }

  markUnsatisfied() {
    this.satisfied = false;
  }

  inputsKnown() {
    return true;
  }

  execute() {}
}

class StayConstraint extends UnaryConstraint {
  constructor(v, strength, planner) {
    super(v, strength, planner);
  }
}

class EditConstraint extends UnaryConstraint {
  constructor(v, strength, planner) {
    super(v, strength, planner);
  }

  isInput() {
    return true;
  }
}

class BinaryConstraint extends Constraint {
  constructor(v1, v2, strength) {
    super(strength);
    this.v1 = v1;
    this.v2 = v2;
    this.direction = DIR_NONE;
  }

  chooseMethod(mark) {
    if (this.v1.mark === mark) {
      this.direction =
        this.v2.mark !== mark &&
        Strength.stronger(this.strength, this.v2.walkStrength)
          ? DIR_FORWARD
          : DIR_NONE;
    } else if (this.v2.mark === mark) {
      this.direction =
        this.v1.mark !== mark &&
        Strength.stronger(this.strength, this.v1.walkStrength)
          ? DIR_BACKWARD
          : DIR_NONE;
    } else if (Strength.weaker(this.v1.walkStrength, this.v2.walkStrength)) {
      this.direction = Strength.stronger(this.strength, this.v1.walkStrength)
        ? DIR_BACKWARD
        : DIR_NONE;
    } else {
      this.direction = Strength.stronger(this.strength, this.v2.walkStrength)
        ? DIR_FORWARD
        : DIR_NONE;
    }
  }

  addToGraph() {
    this.v1.addConstraint(this);
    this.v2.addConstraint(this);
    this.direction = DIR_NONE;
  }

  removeFromGraph() {
    if (this.v1 !== null) this.v1.removeConstraint(this);
    if (this.v2 !== null) this.v2.removeConstraint(this);
    this.direction = DIR_NONE;
  }

  isSatisfied() {
    return this.direction !== DIR_NONE;
  }

  markInputs(mark) {
    this.input().mark = mark;
  }

  input() {
    return this.direction === DIR_FORWARD ? this.v1 : this.v2;
  }

  output() {
    return this.direction === DIR_FORWARD ? this.v2 : this.v1;
  }

  recalculate() {
    const ihn = this.input();
    const out = this.output();
    out.walkStrength = Strength.weakestOf(this.strength, ihn.walkStrength);
    out.stay = ihn.stay;
    if (out.stay) this.execute();
  }

  markUnsatisfied() {
    this.direction = DIR_NONE;
  }

  inputsKnown(mark) {
    const i = this.input();
    return i.mark === mark || i.stay || i.determinedBy === null;
  }
}

class EqualityConstraint extends BinaryConstraint {
  constructor(v1, v2, strength, planner) {
    super(v1, v2, strength);
    this.addConstraint(planner);
  }

  execute() {
    this.output().value = this.input().value;
  }
}

class ScaleConstraint extends BinaryConstraint {
  constructor(src, scale, offset, dest, strength, planner) {
    super(src, dest, strength);
    this.scale = scale;
    this.offset = offset;
    this.addConstraint(planner);
  }

  addToGraph() {
    super.addToGraph();
    this.scale.addConstraint(this);
    this.offset.addConstraint(this);
  }

  removeFromGraph() {
    super.removeFromGraph();
    if (this.scale !== null) this.scale.removeConstraint(this);
    if (this.offset !== null) this.offset.removeConstraint(this);
  }

  markInputs(mark) {
    super.markInputs(mark);
    this.scale.mark = mark;
    this.offset.mark = mark;
  }

  execute() {
    if (this.direction === DIR_FORWARD) {
      this.v2.value = this.v1.value * this.scale.value + this.offset.value;
    } else {
      this.v1.value = ((this.v2.value - this.offset.value) / this.scale.value) | 0;
    }
  }

  recalculate() {
    const ihn = this.input();
    const out = this.output();
    out.walkStrength = Strength.weakestOf(this.strength, ihn.walkStrength);
    out.stay = ihn.stay && this.scale.stay && this.offset.stay;
    if (out.stay) this.execute();
  }
}

class Plan {
  constructor() {
    this.list = [];
  }

  addConstraint(c) {
    this.list.push(c);
  }

  execute() {
    const list = this.list;
    for (let i = 0; i < list.length; i++) {
      list[i].execute();
    }
  }
}

class Planner {
  constructor() {
    this.currentMark = 0;
  }

  newMark() {
    return ++this.currentMark;
  }

  incrementalAdd(c) {
    const mark = this.newMark();
    let overridden = c.satisfy(mark, this);
    while (overridden !== null) {
      overridden = overridden.satisfy(mark, this);
    }
  }

  incrementalRemove(c) {
    const out = c.output();
    c.markUnsatisfied();
    c.removeFromGraph();
    const unsatisfied = this.removePropagateFrom(out);
    let strength = Strength.REQUIRED;
    do {
      for (let i = 0; i < unsatisfied.length; i++) {
        const u = unsatisfied[i];
        if (u.strength === strength) {
          this.incrementalAdd(u);
        }
      }
      strength = strength.nextWeaker();
    } while (strength !== Strength.WEAKEST);
  }

  addPropagate(c, mark) {
    const todo = [c];
    while (todo.length > 0) {
      const d = todo.pop();
      if (d.output().mark === mark) {
        this.incrementalRemove(c);
        return false;
      }
      d.recalculate();
      this.addConstraintsConsumingTo(d.output(), todo);
    }
    return true;
  }

  removePropagateFrom(out) {
    out.determinedBy = null;
    out.walkStrength = Strength.WEAKEST;
    out.stay = true;
    const unsatisfied = [];
    const todo = [out];
    while (todo.length > 0) {
      const v = todo.pop();
      const cs = v.constraints;
      for (let i = 0; i < cs.length; i++) {
        const c = cs[i];
        if (!c.isSatisfied()) {
          unsatisfied.push(c);
        }
      }
      const determining = v.determinedBy;
      for (let i = 0; i < cs.length; i++) {
        const next = cs[i];
        if (next !== determining && next.isSatisfied()) {
          next.recalculate();
          todo.push(next.output());
        }
      }
    }
    return unsatisfied;
  }

  extractPlanFromConstraints(constraints) {
    const sources = [];
    for (let i = 0; i < constraints.length; i++) {
      const c = constraints[i];
      if (c.isInput() && c.isSatisfied()) {
        sources.push(c);
      }
    }
    return this.makePlan(sources);
  }

  makePlan(sources) {
    const mark = this.newMark();
    const plan = new Plan();
    const todo = sources;
    while (todo.length > 0) {
      const c = todo.pop();
      if (c.output().mark !== mark && c.inputsKnown(mark)) {
        plan.addConstraint(c);
        c.output().mark = mark;
        this.addConstraintsConsumingTo(c.output(), todo);
      }
    }
    return plan;
  }

  addConstraintsConsumingTo(v, coll) {
    const determining = v.determinedBy;
    const cs = v.constraints;
    for (let i = 0; i < cs.length; i++) {
      const c = cs[i];
      if (c !== determining && c.isSatisfied()) {
        coll.push(c);
      }
    }
  }
}

function change(planner, v, newValue) {
  const edit = new EditConstraint(v, Strength.PREFERRED, planner);
  const plan = planner.extractPlanFromConstraints([edit]);
  for (let i = 0; i < 10; i++) {
    v.value = newValue;
    plan.execute();
  }
  edit.destroyConstraint(planner);
}

function chainTest(n) {
  const planner = new Planner();
  let prev = null;
  let first = null;
  let last = null;

  for (let i = 0; i <= n; i++) {
    const v = new Variable("v" + i, 0);
    if (prev !== null) {
      new EqualityConstraint(prev, v, Strength.REQUIRED, planner);
    }
    if (i === 0) first = v;
    if (i === n) last = v;
    prev = v;
  }

  new StayConstraint(last, Strength.STRONG_DEFAULT, planner);
  const edit = new EditConstraint(first, Strength.PREFERRED, planner);
  const plan = planner.extractPlanFromConstraints([edit]);
  let acc = 0;
  for (let i = 0; i < 100; i++) {
    first.value = i;
    plan.execute();
    if (last.value !== i) {
      throw new Error("Chain test failed: " + last.value + " !== " + i);
    }
    acc = (acc + last.value) | 0;
  }
  edit.destroyConstraint(planner);
  return acc;
}

function projectionTest(n) {
  const planner = new Planner();
  const scale = new Variable("scale", 10);
  const offset = new Variable("offset", 1000);
  let src = null;
  let dst = null;
  const dests = [];

  for (let i = 0; i < n; i++) {
    src = new Variable("src" + i, i);
    dst = new Variable("dst" + i, i);
    dests.push(dst);
    new StayConstraint(src, Strength.NORMAL, planner);
    new ScaleConstraint(src, scale, offset, dst, Strength.REQUIRED, planner);
  }

  change(planner, src, 17);
  if (dst.value !== 1170) throw new Error("Projection test 1 failed");
  change(planner, dst, 1050);
  if (src.value !== 5) throw new Error("Projection test 2 failed");
  change(planner, scale, 5);
  for (let i = 0; i < n - 1; i++) {
    if (dests[i].value !== i * 5 + 1000) throw new Error("Projection test 3 failed");
  }
  change(planner, offset, 2000);
  for (let i = 0; i < n - 1; i++) {
    if (dests[i].value !== i * 5 + 2000) throw new Error("Projection test 4 failed");
  }

  let acc = 0;
  for (let i = 0; i < dests.length; i++) {
    acc = Math.imul(acc ^ dests[i].value, 0x01000193) >>> 0;
  }
  return acc;
}

const ITERATIONS = 30;
let checksum = 0x811c9dc5;
for (let i = 0; i < ITERATIONS; i++) {
  const c = chainTest(100);
  const p = projectionTest(100);
  checksum = Math.imul(checksum ^ c, 0x01000193) >>> 0;
  checksum = Math.imul(checksum ^ p, 0x01000193) >>> 0;
}

_print("RESULT " + checksum);
