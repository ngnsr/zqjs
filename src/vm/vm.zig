//! The stack VM: executes a verified Proto tree (bytecode/bytecode.zig).
//!
//! State (DESIGN_DECISIONS D12, D36), all addressed by index, never by pointer, so the
//! stacks can move when they grow:
//!   frames   one per active call (the script is frames[0]): its Proto and closure,
//!            the caller's pc to return to, where its locals and operands start
//!   locals   every frame's slots, contiguous; a slot holds a value (`null` = TDZ) or,
//!            for a captured binding, a Cell (`Slot`)
//!   stack    every frame's operands, contiguous; a callee's operands start above the
//!            caller's arguments
//!
//! Semantics live in runtime/ops.zig, shared with the tree-walker (D16). This file only
//! moves values between the stacks, the cells and those functions.
//!
//! `step()` contract (DESIGN_DECISIONS D35)
//!   * Executes exactly one instruction (a call or return included), charging one budget
//!     step *before* it.
//!   * `.running`: the instruction completed; `pc` is the next instruction (the callee's
//!     first after a call, the caller's next after a return).
//!   * `.halted`: `halt` executed. Further calls return `.halted` and do nothing.
//!   * An error is *precise*: `pc`, the frames, both stacks and every slot and cell are
//!     exactly as before the failing instruction. Details are on the Runtime. The VM is
//!     then faulted: further calls return the same error and execute nothing. (Side
//!     effects outside the VM, such as output a native already wrote, are not undone.)
//!
//! Calls (D36) are transactional: limits are checked and every stack's capacity is
//! reserved (growing may move a stack, which is fine: everything is an index) before
//! anything is committed, so a failed call leaves the caller exactly as it was: its
//! operands, including callee and arguments, untouched, and `pc` on the `call`.
//!
//! Defensive checks. The verifier rejects malformed bytecode; these checks catch bugs in
//! the VM, the compiler or the verifier themselves: pc and instruction bounds, opcode
//! validity, a frame's stack underflow/overflow, slot, constant, name, function and
//! capture indices, and the kind of a slot (value or cell). They are cheap compares,
//! kept in every build mode, and a failure is a bug: it returns `error.Internal` and
//! poisons the runtime (D49), rather than producing a JavaScript-visible result or
//! crashing an embedder's process.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const op_profile = @import("../runtime/op_profile.zig");
const Value = @import("../runtime/value.zig").Value;
const Native = @import("../runtime/value.zig").Native;
const heap = @import("../runtime/heap.zig");
const Cell = heap.Cell;
const Closure = heap.Closure;
const rt_mod = @import("../runtime/runtime.zig");
const Runtime = rt_mod.Runtime;
const Error = rt_mod.Error;
const ops = @import("../runtime/ops.zig");
const object = @import("../runtime/object.zig");
const bigint = @import("../runtime/bigint.zig");
const builtins = @import("../runtime/builtins.zig");
const array_builtins = @import("../runtime/builtins/array.zig");
const string_builtins = @import("../runtime/builtins/string.zig");
const proxy_reflect = @import("../runtime/builtins/proxy_reflect.zig");
const coroutine = @import("../runtime/coroutine.zig");
const module = @import("../runtime/module.zig");
const BinaryOp = @import("../frontend/ast.zig").BinaryOp;
const bc = @import("../bytecode/bytecode.zig");
const Op = bc.Op;
const Proto = bc.Proto;

/// An 8-byte NaN-boxed local slot: uninitialized (TDZ), a plain JS `Value`, or a
/// captured `*Cell` tagged with `Value.TAG_CELL` (M55, D85).
pub const Slot = packed struct(u64) {
    bits: u64,

    pub const uninit: Slot = .{ .bits = Value.UNINIT_BITS };

    pub inline fn fromValue(v: Value) Slot {
        return .{ .bits = v.bits };
    }

    pub inline fn fromCell(c: *Cell) Slot {
        const addr: u64 = @intFromPtr(c);
        std.debug.assert((addr & ~Value.PAYLOAD_MASK) == 0);
        return .{ .bits = Value.TAG_CELL | addr };
    }

    pub inline fn isUninit(s: Slot) bool {
        return s.bits == Value.UNINIT_BITS;
    }

    pub inline fn isCell(s: Slot) bool {
        return (s.bits & Value.TAG_MASK) == Value.TAG_CELL;
    }

    pub inline fn asValue(s: Slot) Value {
        std.debug.assert(!s.isUninit() and !s.isCell());
        return .{ .bits = s.bits };
    }

    pub inline fn asCell(s: Slot) *Cell {
        std.debug.assert(s.isCell());
        return @ptrFromInt(@as(usize, @truncate(s.bits & Value.PAYLOAD_MASK)));
    }
};

comptime {
    std.debug.assert(@sizeOf(Slot) == 8);
}

/// 8-byte optional `Value` packed with `Value.NO_THIS_BITS` so `Frame` stays 64 bytes
/// and `enterCall` passes/stores `this` in a single register without 16-byte stack spills.
pub const OptValue = packed struct(u64) {
    bits: u64,

    pub const none: OptValue = .{ .bits = Value.NO_THIS_BITS };

    pub inline fn some(v: Value) OptValue {
        std.debug.assert(v.bits != Value.NO_THIS_BITS);
        return .{ .bits = v.bits };
    }

    pub inline fn from(mv: ?Value) OptValue {
        return if (mv) |v| some(v) else none;
    }

    pub inline fn asOpt(self: OptValue) ?Value {
        return if (self.bits == Value.NO_THIS_BITS) null else .{ .bits = self.bits };
    }

    pub inline fn isNone(self: OptValue) bool {
        return self.bits == Value.NO_THIS_BITS;
    }
};

pub const Frame = struct {
    proto: *const Proto,
    /// The running closure (null for the script).
    closure: ?*const Closure,
    /// `this`: the method call's receiver, or `.none` for a call without one (D41).
    this_opt: OptValue,
    /// Pre-allocated instance for `new` / `super(...)` (traced by GC).
    construct_instance: ?*heap.Object = null,
    /// Where the caller continues (unused for the script).
    return_pc: u32,
    /// First of this frame's `slot_count` locals.
    locals_base: u32,
    /// First of this frame's operands.
    stack_base: u32,
    /// Where the result goes in the caller's operands (the callee's slot, or the receiver's
    /// for a method call): `return` cuts the stack back to it.
    result_index: u32,
    /// The end of the operand region reserved by this frame *or any frame below it*: a
    /// callee's region can end below its caller's, and the stack must keep both.
    stack_end: u32,
    /// Where this call's arguments start on `vm.stack`, and how many were passed.
    args_start: u32,
    argc: u32,
    /// True when entered via `new` (returns `this` unless body returns an object-like value).
    is_construct: bool = false,
    /// True when entered via `super(...)` from a derived class constructor.
    is_super_call: bool = false,

    pub inline fn thisVal(f: Frame) ?Value {
        return f.this_opt.asOpt();
    }
};

comptime {
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Frame) == 64);
}

pub const Vm = struct {
    pub const State = enum { running, halted, awaiting };

    rt: *Runtime,
    frames: std.ArrayList(Frame) = .empty,
    locals: []Slot = &.{},
    locals_len: u32 = 0,
    stack: []Value = &.{},
    sp: u32 = 0,
    /// Σ (slot_count + max_stack) over active frames (Limits.max_stack_slots).
    reserved: u64 = 0,
    /// The current frame's pc.
    pc: u32 = 0,
    halted: bool = false,
    fault: ?Error = null,
    /// A nested-call VM (M9.1, D51): the closure runs as frame 0 and `return` ends the
    /// call into `nested_result` — no caller frame exists. The `.return` "in the script"
    /// bug applies only to ordinary script frames.
    nested: bool = false,
    /// The nested call's result, set when its frame 0 returns. Null until then; a halt
    /// without one is an engine bug (a function's proto always ends in `return`).
    nested_result: ?Value = null,
    /// The value passed to `await` when this VM is suspended in `.awaiting` (D56), or the
    /// value a generator yielded (D67).
    awaited: Value = .undefined,
    /// Set by `yield`/`generator_start` (in `executeCold`) to stop the run loop; the
    /// suspension is then reported as `.yielded`, not `.awaiting` (D67).
    yielding: bool = false,
    /// The pending yield is `yield*`'s raw inner result.
    yield_raw: bool = false,
    /// The execution context this VM charges (M9.1, D51): set while a chain runs it —
    /// the embedding API's resume, or a nested call — so frames check the chain's shared
    /// `call_depth` instead of a per-VM limit. Null for a chain-less VM (the CLI's),
    /// which keeps its own per-VM check. Torn down in `deinit` (subtracting the frames
    /// still live), so a VM faulting mid-recursion unwinds its charge exactly.
    chain: ?*rt_mod.ExecContext = null,
    /// Number of chain depth slots owned by callers below this VM while running.
    base_chain_depth: u32 = 0,
    /// Maximum `frames.items.len` allowed for this VM (`max_call_depth -| base_chain_depth`).
    frame_limit: u32 = 0,
    /// Set once `frames[0].proto`'s immutable constants and atoms have been traced and
    /// promoted to the old generation, so subsequent minor GCs can skip walking it.
    proto_promoted: bool = false,

    const NestedScratch = struct {
        frames: std.ArrayList(Frame) = .empty,
        locals: []Slot = &.{},
        stack: []Value = &.{},

        fn deinitOpaque(gpa: std.mem.Allocator, ptr: *anyopaque) void {
            const self: *NestedScratch = @ptrCast(@alignCast(ptr));
            self.frames.deinit(gpa);
            if (self.locals.len > 0) gpa.free(self.locals);
            if (self.stack.len > 0) gpa.free(self.stack);
            gpa.destroy(self);
        }
    };

    fn getNestedScratch(rt: *Runtime) ?*NestedScratch {
        if (rt.vm_scratch) |p| return @ptrCast(@alignCast(p));
        return null;
    }

    fn ensureNestedScratch(rt: *Runtime) error{OutOfMemory}!*NestedScratch {
        if (rt.vm_scratch) |p| return @ptrCast(@alignCast(p));
        const s = try rt.gpa.create(NestedScratch);
        s.* = .{};
        rt.vm_scratch = s;
        rt.vm_scratch_deinit = NestedScratch.deinitOpaque;
        return s;
    }

    inline fn enterDepthScope(vm: *Vm) void {
        if (vm.chain) |cx| {
            const cur_frames: u32 = @intCast(vm.frames.items.len);
            const base = cx.call_depth -| cur_frames;
            vm.base_chain_depth = base;
            vm.frame_limit = vm.rt.limits.max_call_depth -| base;
        } else {
            vm.base_chain_depth = 0;
            vm.frame_limit = vm.rt.limits.max_call_depth;
        }
    }

    inline fn syncChainDepth(vm: *const Vm) void {
        if (vm.chain) |cx| {
            cx.call_depth = vm.base_chain_depth + @as(u32, @intCast(vm.frames.items.len));
        }
    }

    /// `script` must have passed `verify` and must outlive the VM (and every use of its
    /// closures). Allocates with `rt.gpa`; on failure nothing is left allocated.
    pub fn init(rt: *Runtime, script: *const Proto) Error!Vm {
        if (@as(u64, script.slot_count) + script.max_stack > rt.limits.max_stack_slots) return rt.limit(.stack_slots);
        const created_ic = rt.prop_ic == null;
        try rt.ensurePropIc();
        if (op_profile.enabled) op_profile.ensure(rt.gpa, &op_names);
        errdefer if (created_ic) {
            rt.gpa.destroy(rt.prop_ic.?);
            rt.prop_ic = null;
        };
        var vm: Vm = .{ .rt = rt, .frame_limit = rt.limits.max_call_depth };
        errdefer vm.deinit();
        try vm.reserve(script);
        try vm.frames.ensureTotalCapacity(rt.gpa, 1);
        vm.initLocals(script, &.{});
        vm.frames.appendAssumeCapacity(.{ .proto = script, .closure = null, .return_pc = 0, .locals_base = 0, .stack_base = 0, .result_index = 0, .this_opt = if (script.is_module) OptValue.some(.undefined) else .none, .stack_end = script.max_stack, .args_start = 0, .argc = 0 });
        vm.locals_len = script.slot_count;
        vm.reserved = script.slot_count + script.max_stack;
        return vm;
    }

    pub fn deinit(vm: *Vm) void {
        if (vm.chain) |cx| if (cx.active) {
            cx.call_depth -= @intCast(vm.frames.items.len); // the frames still live unwind their depth charge (D51)
        };
        if (vm.rt.engine_roots) |e| if (e.ctx == @as(*anyopaque, vm)) {
            vm.rt.engine_roots = null; // no collection may scan a VM that is gone
        };
        if (!vm.nested) vm.rt.template_cache.clearRetainingCapacity();
        const gpa = vm.rt.gpa;
        vm.frames.deinit(gpa);
        gpa.free(vm.locals);
        gpa.free(vm.stack);
        vm.* = undefined;
    }

    /// A VM for one nested call (M9.1, D51): the closure runs as frame 0 with `this` and
    /// `args` bound (missing parameters undefined, extra ones ignored, as a call binds
    /// them); its `return` ends the call into `nested_result`, so no caller frame exists.
    /// It shares the runtime's heap and realm. The caller sets `chain` (the shared
    /// budget and depth), registers `roots()` with the execution context before the
    /// first step, and tears the VM down with `deinit` — which unwinds exactly the
    /// frames a fault left live. Transactional: on failure nothing is left allocated.
    pub fn initCall(rt: *Runtime, c: *const Closure, this: ?Value, args: []const Value) Error!Vm {
        return initCallEx(rt, c, this, args, false, null, .undefined);
    }

    fn initCallEx(rt: *Runtime, c: *const Closure, this: ?Value, args: []const Value, is_construct: bool, construct_instance: ?*heap.Object, new_target: Value) Error!Vm {
        c.obj.checkLive();
        const v = switch (c.impl) {
            .vm => |v| v,
            .tree, .promise_cap, .native_closure, .bound => return rt.bug("a non-VM closure in a nested call"),
        };
        const callee: *const Proto = @ptrCast(@alignCast(v.proto));
        const effective_this: ?Value = if (callee.is_arrow) (if (c.meta) |m| m.lexical_this else null) else if (is_construct) this else try builtins.coerceThis(rt, this, callee.is_strict);
        const argc: u32 = @intCast(args.len);
        if (@as(u64, argc) + callee.slot_count + callee.max_stack > rt.limits.max_stack_slots) return rt.limit(.stack_slots);
        const created_ic = rt.prop_ic == null;
        try rt.ensurePropIc();
        if (op_profile.enabled) op_profile.ensure(rt.gpa, &op_names);
        errdefer if (created_ic) {
            rt.gpa.destroy(rt.prop_ic.?);
            rt.prop_ic = null;
        };
        var vm: Vm = .{ .rt = rt, .nested = true, .frame_limit = rt.limits.max_call_depth };
        if (!build_options.stack_stress) {
            if (getNestedScratch(rt)) |s| {
                if (s.frames.capacity > 0) {
                    vm.frames = s.frames;
                    vm.frames.clearRetainingCapacity();
                    s.frames = .empty;
                }
                if (s.locals.len > 0) {
                    vm.locals = s.locals;
                    s.locals = &.{};
                }
                if (s.stack.len > 0) {
                    vm.stack = s.stack;
                    s.stack = &.{};
                }
            }
        }
        errdefer vm.deinit();
        if (build_options.stack_stress or callee.slot_count > vm.locals.len or @as(usize, argc) + callee.max_stack > vm.stack.len) {
            try vm.reserveWithExtra(callee, argc);
        }
        if (vm.frames.capacity == 0) try vm.frames.ensureTotalCapacity(rt.gpa, 1);
        if (argc > 0) @memcpy(vm.stack[0..argc], args);
        vm.sp = argc;
        vm.initLocals(callee, args);
        if (callee.new_target_slot) |nts| vm.locals[nts] = Slot.fromValue(new_target);
        vm.frames.appendAssumeCapacity(.{
            .proto = callee,
            .closure = c,
            .return_pc = 0,
            .locals_base = 0,
            .stack_base = argc,
            .result_index = 0,
            .this_opt = OptValue.from(effective_this),
            .stack_end = argc + callee.max_stack,
            .args_start = 0,
            .argc = argc,
            .is_construct = is_construct,
            .construct_instance = construct_instance,
        });
        vm.locals_len = callee.slot_count;
        vm.reserved = callee.slot_count + callee.max_stack;
        return vm;
    }

    /// Invokes a VM closure from inside a built-in native via Model B nested VM execution (M16.1).
    /// Fast-paths trivial private-field getters (`get x() { return this.#x; }`) without entering `runLoop`.
    fn callFromBuiltin(ctx: *anyopaque, c: *const Closure, this: ?Value, args: []const Value) Error!Value {
        const vm: *Vm = @ptrCast(@alignCast(ctx));
        const rt = vm.rt;
        if (!op_profile.enabled and !rt.heap.collect_always and args.len == 0 and c.impl == .vm) {
            if (this) |t| {
                if (t.isObject()) {
                    const callee: *const Proto = @ptrCast(@alignCast(c.impl.vm.proto));
                    if (!callee.is_async and !callee.is_class_constructor and !callee.is_arrow and callee.code.len >= 16) {
                        const code = callee.code;
                        if (code[0] == @backingInt(Op.push_this) and
                            code[1] == @backingInt(Op.get_capture) and
                            code[10] == @backingInt(Op.get_private) and
                            code[15] == @backingInt(Op.@"return"))
                        {
                            const cap_idx = std.mem.readInt(u32, code[2..6], .little);
                            const name_idx = std.mem.readInt(u32, code[11..15], .little);
                            const cells = c.impl.vm.captures;
                            if (cap_idx < cells.len and name_idx < callee.name_atoms.len and rt.steps + 4 <= rt.max_steps) {
                                if (cells[cap_idx].value) |brand_val| {
                                    const atom = callee.name_atoms[name_idx];
                                    if (fastGetPrivate(rt, callee, 10, t, brand_val, atom).asOpt()) |val| {
                                        rt.steps += 4;
                                        return val;
                                    }
                                    if (brand_val.isClosure()) {
                                        if (rt.heap.objectPrivateProps(t.asObject())) |pp| {
                                            if (pp.getIndex(.{ .brand = @constCast(brand_val.asClosure()), .name = atom })) |idx| {
                                                const prop = pp.values()[idx];
                                                if (!prop.is_accessor) {
                                                    t.asObject().obj.checkLive();
                                                    heap.checkValue(prop.value);
                                                    if (idx <= std.math.maxInt(u16)) {
                                                        insertPropIc(rt, callee, 10, .{
                                                            .atom_addr = @intFromPtr(atom),
                                                            .slot = @intCast(idx),
                                                            .kind = 25,
                                                        });
                                                    }
                                                    rt.steps += 4;
                                                    return prop.value;
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        vm.syncChainDepth();
        return callNested(rt, vm, c, this, args, false, null, .undefined);
    }

    fn constructFromBuiltin(ctx: *anyopaque, c: *const Closure, args: []const Value, new_target: Value) Error!Value {
        const vm: *Vm = @ptrCast(@alignCast(ctx));
        vm.syncChainDepth();
        return constructNested(vm.rt, vm, c, args, new_target);
    }

    /// Invokes a VM closure from a top-level microtask checkpoint outside any outer VM (M18).
    pub fn callStandalone(ctx: *anyopaque, c: *const Closure, this: ?Value, args: []const Value) Error!Value {
        const rt: *Runtime = @ptrCast(@alignCast(ctx));
        return callNested(rt, null, c, this, args, false, null, .undefined);
    }

    pub fn constructStandalone(ctx: *anyopaque, c: *const Closure, args: []const Value, new_target: Value) Error!Value {
        const rt: *Runtime = @ptrCast(@alignCast(ctx));
        return constructNested(rt, null, c, args, new_target);
    }

    fn constructNested(rt: *Runtime, caller_vm: ?*Vm, c: *const Closure, args: []const Value, new_target: Value) Error!Value {
        c.obj.checkLive();
        const v = switch (c.impl) {
            .vm => |v| v,
            .tree, .promise_cap, .native_closure, .bound => return rt.bug("a non-VM closure in a nested construct"),
        };
        const callee: *const Proto = @ptrCast(@alignCast(v.proto));
        if (callee.is_generator or !builtins.hasAutoPrototype(c)) {
            return rt.throw(.TypeError, &.{.{ .ascii = "value is not a constructor" }});
        }
        var root_buf = [_]Value{ Value.fromClosure(c), new_target, .undefined };
        var val_roots: rt_mod.ValueRoots = .{ .values = &root_buf };
        try val_roots.register(rt);
        defer val_roots.unregister(rt);

        const proto_val = try object.get(rt, new_target, try builtins.prototypeKey(rt));
        const r = try builtins.realm(rt);
        const instance_proto = if (proto_val.isObject()) proto_val.asObject() else blk: {
            try builtins.checkFunctionRealm(rt, new_target);
            break :blk r.object_prototype;
        };
        const instance = try rt.heap.newObject(instance_proto);
        root_buf[2] = Value.fromObject(instance);
        const init_this: ?Value = if (callee.has_super_ctor) null else Value.fromObject(instance);
        return callNested(rt, caller_vm, c, init_this, args, true, instance, new_target);
    }

    fn callNested(rt: *Runtime, caller_vm: ?*Vm, c: *const Closure, this: ?Value, args: []const Value, is_construct: bool, construct_instance: ?*heap.Object, new_target: Value) Error!Value {
        c.obj.checkLive();
        const v = switch (c.impl) {
            .vm => |v| v,
            .tree, .promise_cap, .native_closure, .bound => return rt.bug("a non-VM closure in a nested call"),
        };
        const callee: *const Proto = @ptrCast(@alignCast(v.proto));
        if (!is_construct and callee.is_class_constructor) return rt.throw(.TypeError, &.{.{ .ascii = "Class constructor cannot be invoked without 'new'" }});
        if (callee.is_async) return startAsync(rt, caller_vm, c, this, args);

        const own_chain = !rt.exec_ctx.active;
        const saved_max_steps = rt.max_steps;
        if (own_chain) {
            if (caller_vm) |cv| {
                std.debug.assert(cv.chain == null);
                rt.beginChain(rt.steps, saved_max_steps);
                rt.exec_ctx.call_depth = @intCast(cv.frames.items.len);
                cv.chain = &rt.exec_ctx;
            } else {
                rt.beginChain(rt.steps, saved_max_steps);
            }
        }
        const depth_before = rt.exec_ctx.call_depth;
        defer {
            std.debug.assert(rt.exec_ctx.call_depth == depth_before);
            if (own_chain) {
                if (caller_vm) |cv| cv.chain = null;
                _ = rt.endChain();
                rt.max_steps = saved_max_steps;
            }
        }
        if (rt.exec_ctx.budget_fault != null) return rt.limit(.steps);
        if (rt.exec_ctx.call_depth >= rt.limits.max_call_depth) return rt.limit(.call_depth);

        const scratch: ?*NestedScratch = if (!build_options.stack_stress) try ensureNestedScratch(rt) else null;
        var nested = try Vm.initCallEx(rt, c, this, args, is_construct, construct_instance, new_target);
        defer {
            if (scratch) |s| {
                if (s.frames.capacity == 0 and nested.frames.capacity > 0) {
                    if (nested.chain) |cx| if (cx.active) {
                        cx.call_depth -= @intCast(nested.frames.items.len);
                    };
                    nested.chain = null;
                    nested.frames.clearRetainingCapacity();
                    s.frames = nested.frames;
                    nested.frames = .empty;
                }
                if (s.locals.len == 0 and nested.locals.len > 0) {
                    s.locals = nested.locals;
                    nested.locals = &.{};
                }
                if (s.stack.len == 0 and nested.stack.len > 0) {
                    s.stack = nested.stack;
                    nested.stack = &.{};
                }
            }
            nested.deinit();
        }
        nested.chain = &rt.exec_ctx;
        rt.exec_ctx.call_depth += 1;
        try rt.exec_ctx.vms.append(rt.gpa, nested.roots());
        defer rt.exec_ctx.removeVm(&nested);

        if (is_construct and !callee.has_super_ctor and construct_instance != null) {
            try builtins.runInstanceInits(rt, @constCast(c), Value.fromObject(construct_instance.?));
        }

        try nested.run();
        if (rt.exec_ctx.budget_fault != null) return rt.limit(.steps);
        return nested.nested_result orelse rt.bug("a nested call ended without a result");
    }

    const StartAsyncCtx = struct {
        rt: *Runtime,
        caller_vm: ?*Vm,
        c: *const Closure,
        this: ?Value,
        args: []const Value,
    };

    const CoroAction = union(enum) {
        start,
        @"resume": struct { val: Value, mode: coroutine.ResumeMode },
        delegate_done: Value,
        delegate_throw,
    };

    noinline fn startAsyncFromVm(vm: *Vm, c: *const Closure, this: ?Value, args: []const Value) Error!Value {
        @branchHint(.cold);
        vm.syncChainDepth();
        return startAsync(vm.rt, vm, c, this, args);
    }

    /// Starts a top-level REPL script compiled as an async body (D71).
    pub fn startTopLevelAsync(rt: *Runtime, p: *const Proto) Error!Value {
        const c = try rt.heap.newVmClosure(p, 0);
        var held = [_]Value{Value.fromClosure(c)};
        var val_roots: rt_mod.ValueRoots = .{ .values = &held };
        try val_roots.register(rt);
        defer val_roots.unregister(rt);
        return startAsync(rt, null, c, null, &.{});
    }

    /// Every `is_async` call lands here: async functions and generators (D67).
    noinline fn startAsync(rt: *Runtime, caller_vm: ?*Vm, c: *const Closure, this: ?Value, args: []const Value) Error!Value {
        @branchHint(.cold);
        const p: *const Proto = @ptrCast(@alignCast(c.impl.vm.proto));
        if (p.is_generator) {
            if (!p.is_async_generator and p.code.len > 0 and p.code[0] == @backingInt(Op.generator_start) and args.len <= heap.LazyGenStart.max_args) {
                return coroutine.startLazyGenerator(rt, @constCast(c), this, args, runLazyVmFirstStep);
            }
            const ctx: StartAsyncCtx = .{ .rt = rt, .caller_vm = caller_vm, .c = c, .this = this, .args = args };
            return coroutine.startGenerator(rt, &coro_vtable, Value.fromClosure(c), p.is_async_generator, ctx, createAndRunCoro);
        }
        const ctx: StartAsyncCtx = .{ .rt = rt, .caller_vm = caller_vm, .c = c, .this = this, .args = args };
        return coroutine.start(rt, &coro_vtable, ctx, createAndRunCoro);
    }

    fn runLazyVmFirstStep(rt: *Runtime, lazy: *const heap.LazyGenStart, out_co: *?*heap.Coroutine) Error!coroutine.Outcome {
        const scratch: ?*NestedScratch = if (!build_options.stack_stress) try ensureNestedScratch(rt) else null;
        var vm = try Vm.initCall(rt, lazy.closure, if (lazy.has_this) lazy.this_val else null, lazy.args[0..lazy.argc]);
        var moved_to_co = false;
        defer if (!moved_to_co) {
            if (scratch) |s| {
                if (s.frames.capacity == 0 and vm.frames.capacity > 0) {
                    if (vm.chain) |cx| if (cx.active) {
                        cx.call_depth -= @intCast(vm.frames.items.len);
                    };
                    vm.chain = null;
                    vm.frames.clearRetainingCapacity();
                    s.frames = vm.frames;
                    vm.frames = .empty;
                }
                if (s.locals.len == 0 and vm.locals.len > 0) {
                    s.locals = vm.locals;
                    vm.locals = &.{};
                }
                if (s.stack.len == 0 and vm.stack.len > 0) {
                    s.stack = vm.stack;
                    vm.stack = &.{};
                }
            }
            vm.deinit();
        };
        vm.pc = Op.generator_start.size();
        const outcome = try runCoroVm(&vm, null, .start);
        if (outcome == .yielded) {
            try rt.addRoots(vm.roots());
            const co = rt.heap.newCoroutine(null, &coro_vtable) catch |e| {
                rt.removeRoots(&vm);
                return e;
            };
            rt.removeRoots(&vm);
            const vm_ptr = rt.gpa.create(Vm) catch return rt.heap.failed(error.OutOfMemory);
            if (scratch != null and vm.frames.items.len == 1) {
                // Keep NestedScratch warm by copying only the exact live frame/locals/stack
                // into the suspended coroutine VM (avoids steal -> shrink-realloc -> re-malloc thrash).
                const gpa = rt.gpa;
                const f = vm.frames.items[0];
                const need_locals = f.proto.slot_count;
                const need_stack = @max(vm.sp, f.argc + f.proto.max_stack);
                var new_frames: std.ArrayList(Frame) = .empty;
                errdefer {
                    new_frames.deinit(gpa);
                    gpa.destroy(vm_ptr);
                }
                new_frames.ensureTotalCapacityPrecise(gpa, 1) catch return rt.heap.failed(error.OutOfMemory);
                new_frames.appendAssumeCapacity(f);
                const new_locals = gpa.alloc(Slot, need_locals) catch return rt.heap.failed(error.OutOfMemory);
                errdefer gpa.free(new_locals);
                const new_stack = gpa.alloc(Value, need_stack) catch return rt.heap.failed(error.OutOfMemory);
                @memcpy(new_locals[0..vm.locals_len], vm.locals[0..vm.locals_len]);
                @memcpy(new_stack[0..vm.sp], vm.stack[0..vm.sp]);
                vm_ptr.* = vm;
                vm_ptr.frames = new_frames;
                vm_ptr.locals = new_locals;
                vm_ptr.stack = new_stack;
                // `moved_to_co` stays false so `defer` returns vm's original buffers to `scratch`.
            } else {
                vm_ptr.* = vm;
                moved_to_co = true;
            }
            co.engine = vm_ptr;
            co.state = .running;
            out_co.* = co;
        }
        return outcome;
    }

    fn createAndRunCoro(ctx: StartAsyncCtx, co: *heap.Coroutine) Error!coroutine.Outcome {
        const rt = ctx.rt;
        const vm_ptr = try rt.gpa.create(Vm);
        vm_ptr.* = Vm.initCall(rt, ctx.c, ctx.this, ctx.args) catch |e| {
            rt.gpa.destroy(vm_ptr);
            return e;
        };
        co.engine = vm_ptr;
        co.state = .running;
        return runCoroVm(vm_ptr, ctx.caller_vm, .start);
    }

    fn runCoroVm(vm: *Vm, caller_vm: ?*Vm, action: CoroAction) Error!coroutine.Outcome {
        const rt = vm.rt;
        const own_chain = !rt.exec_ctx.active;
        const saved_max_steps = rt.max_steps;
        if (own_chain) {
            if (caller_vm) |cv| {
                std.debug.assert(cv.chain == null);
                rt.beginChain(rt.steps, saved_max_steps);
                rt.exec_ctx.call_depth = @intCast(cv.frames.items.len);
                cv.chain = &rt.exec_ctx;
            } else {
                rt.beginChain(rt.steps, saved_max_steps);
            }
        }
        const depth_before = rt.exec_ctx.call_depth;
        defer {
            std.debug.assert(rt.exec_ctx.call_depth == depth_before);
            if (own_chain) {
                if (caller_vm) |cv| cv.chain = null;
                _ = rt.endChain();
                rt.max_steps = saved_max_steps;
            }
        }
        if (rt.exec_ctx.budget_fault != null) return rt.limit(.steps);
        if (rt.exec_ctx.call_depth >= rt.limits.max_call_depth) return rt.limit(.call_depth);

        vm.chain = &rt.exec_ctx;
        rt.exec_ctx.call_depth += @intCast(vm.frames.items.len);
        defer {
            if (vm.chain) |cx| {
                if (cx.active) cx.call_depth -= @intCast(vm.frames.items.len);
                vm.chain = null;
            }
        }
        try rt.exec_ctx.vms.append(rt.gpa, vm.roots());
        defer rt.exec_ctx.removeVm(vm);

        switch (action) {
            .start => {},
            .@"resume" => |res| {
                vm.awaited = .undefined;
                const at = vm.frame().proto.code[vm.pc];
                if (at == @backingInt(Op.generator_start)) {
                    vm.pc += Op.generator_start.size(); // the first `next()`: its value is dropped
                } else if (at == @backingInt(Op.yield)) {
                    // [value, mode]: the code after `yield` dispatches on the mode (D67).
                    if (vm.sp + 2 > vm.stack.len) return vm.bug("stack overflow on generator resume");
                    vm.stack[vm.sp] = res.val;
                    vm.stack[vm.sp + 1] = Value.fromNumber(@floatFromInt(@backingInt(res.mode)));
                    vm.sp += 2;
                    vm.pc += Op.yield.size();
                } else if (res.mode == .throw) {
                    _ = rt.throwValue(res.val) catch {};
                    vm.unwind(vm.pc) catch |ue| {
                        if (ue == error.Thrown) return .threw;
                        return ue;
                    };
                } else {
                    if (vm.sp >= vm.stack.len) return vm.bug("stack overflow on await resume");
                    vm.stack[vm.sp] = res.val;
                    vm.sp += 1;
                    vm.pc += Op.await.size();
                }
            },
            .delegate_done => |val| {
                vm.awaited = .undefined;
                std.debug.assert(vm.frame().proto.code[vm.pc] == @backingInt(Op.yield));
                vm.pc += Op.yield.size();
                std.debug.assert(vm.frame().proto.code[vm.pc] == @backingInt(Op.jump));
                vm.pc += Op.jump.size();
                if (vm.sp >= vm.stack.len) return vm.bug("stack overflow on yield* delegate done");
                vm.stack[vm.sp] = val;
                vm.sp += 1;
            },
            .delegate_throw => {
                vm.awaited = .undefined;
                vm.unwind(vm.pc) catch |ue| {
                    if (ue == error.Thrown) return .threw;
                    return ue;
                };
            },
        }

        const state = vm.runLoop(false, 0) catch |e| {
            if (e != error.Internal and rt.exec_ctx.budget_fault != null) return rt.limit(.steps);
            if (e == error.Thrown) return .threw;
            return e;
        };
        if (rt.exec_ctx.budget_fault != null) return rt.limit(.steps);
        return switch (state) {
            .halted => .{ .returned = vm.nested_result orelse return rt.bug("a nested call ended without a result") },
            .awaiting => if (vm.yielding) blk: {
                vm.yielding = false;
                break :blk .{ .yielded = .{ .value = vm.awaited, .raw = vm.yield_raw } };
            } else .{ .awaiting = vm.awaited },
            .running => unreachable,
        };
    }

    fn coroResume(eng: *anyopaque, val: Value, mode: coroutine.ResumeMode) Error!coroutine.Outcome {
        const vm: *Vm = @ptrCast(@alignCast(eng));
        return runCoroVm(vm, null, .{ .@"resume" = .{ .val = val, .mode = mode } });
    }

    fn coroDelegateResume(eng: *anyopaque, val: Value, is_throw: bool) Error!coroutine.Outcome {
        const vm: *Vm = @ptrCast(@alignCast(eng));
        return runCoroVm(vm, null, if (is_throw) .delegate_throw else .{ .delegate_done = val });
    }

    fn coroTrace(eng: *anyopaque, visit_ctx: *anyopaque, visit: *const fn (*anyopaque, *heap.Obj) void) void {
        const vm: *const Vm = @ptrCast(@alignCast(eng));
        const Ctx = struct { ctx: *anyopaque, visit: *const fn (*anyopaque, *heap.Obj) void };
        const thunk = struct {
            fn call(c: Ctx, o: *heap.Obj) void {
                c.visit(c.ctx, o);
            }
        }.call;
        visitRoots(vm, Ctx{ .ctx = visit_ctx, .visit = visit }, thunk);
    }

    pub fn ownedBytes(vm: *const Vm) usize {
        return @sizeOf(Vm) +
            vm.frames.capacity * @sizeOf(Frame) +
            vm.locals.len * @sizeOf(Slot) +
            vm.stack.len * @sizeOf(Value);
    }

    fn coroOwnedBytes(eng: *anyopaque) usize {
        const vm: *const Vm = @ptrCast(@alignCast(eng));
        return vm.ownedBytes();
    }

    pub fn shrink(vm: *Vm) void {
        if (vm.frames.items.len != 1) return;
        const gpa = vm.rt.gpa;
        const f = vm.frames.items[0];
        if (vm.frames.capacity > 1) vm.frames.shrinkAndFree(gpa, 1);
        const need_locals = f.proto.slot_count;
        if (vm.locals.len > need_locals) {
            if (gpa.realloc(vm.locals, need_locals)) |new_locals| {
                vm.locals = new_locals;
            } else |_| {}
        }
        const need_stack = @max(vm.sp, f.argc + f.proto.max_stack);
        if (vm.stack.len > need_stack) {
            if (gpa.realloc(vm.stack, need_stack)) |new_stack| {
                vm.stack = new_stack;
            } else |_| {}
        }
    }

    fn coroShrink(eng: *anyopaque) void {
        const vm: *Vm = @ptrCast(@alignCast(eng));
        vm.shrink();
    }

    fn coroDestroy(eng: *anyopaque) void {
        const vm: *Vm = @ptrCast(@alignCast(eng));
        const gpa = vm.rt.gpa;
        vm.deinit();
        gpa.destroy(vm);
    }

    const coro_vtable: heap.CoroutineVTable = .{
        .trace = coroTrace,
        .ownedBytes = coroOwnedBytes,
        .shrink = coroShrink,
        .destroy = coroDestroy,
        .@"resume" = &coroResume,
        .delegate_resume = &coroDelegateResume,
    };

    /// Runs to `halt` or the first error (M10.2a: dedicated continuous loop preserving
    /// `Vm.step()` unchanged for sliced execution and debugging, with exact `rt.step()`
    /// accounting and per-instruction GC safepoints).
    pub fn run(vm: *Vm) Error!void {
        _ = try vm.runLoop(false, 0);
    }

    /// Runs up to `steps` instructions (or `std.math.maxInt(u64)` unbounded) using the
    /// same continuous loop and exact `execute` / GC safepoint semantics as `run()`.
    pub fn runSteps(vm: *Vm, steps: u64) Error!State {
        if (steps == std.math.maxInt(u64)) return vm.runLoop(false, 0);
        return vm.runLoop(true, steps);
    }

    /// Loop-local cache of the active frame's `proto`, `code_ptr`, `pc`, and frame-constant
    /// stack/local bounds (`locals_base` is stored as an index into `vm.locals`, never
    /// as a slice/pointer, so stack/local growth in `enter()` cannot dangle). `code_len` is
    /// cached too, saving a `Proto` load on every instruction: measured faster on 14 of 16
    /// benchmarks (`call_chain.js` -10%), although it once cost a register for `sp`.
    /// Invariants: `vm.sp` and `vm.pc` are synced via `syncSp` before any helper,
    /// error, host call, GC, or loop exit that can observe them; any opcode that pushes
    /// or pops a frame updates `cache` directly or via `FrameCache.fromVm`.
    const FrameCache = struct {
        p: *const Proto,
        code_ptr: [*]const u8,
        code_len: u32,
        pc: u32,
        sp: u32,
        stack_base: u32,
        stack_limit: u32,
        locals_base: u32,

        fn fromVm(vm: *const Vm, pc: u32) FrameCache {
            const f = vm.frame();
            const p = f.proto;
            const limit = @min(@as(usize, f.stack_base) + p.max_stack, vm.stack.len);
            return .{
                .p = p,
                .code_ptr = p.code.ptr,
                .code_len = @intCast(p.code.len),
                .pc = pc,
                .sp = vm.sp,
                .stack_base = f.stack_base,
                .stack_limit = @intCast(limit),
                .locals_base = f.locals_base,
            };
        }

        inline fn syncSp(self: FrameCache, vm: *Vm) void {
            vm.sp = self.sp;
            vm.pc = self.pc;
        }

        inline fn operand(self: FrameCache, i: usize) u32 {
            // Instruction length and bounds already verified at top of `execute`.
            return std.mem.readInt(u32, self.code_ptr[self.pc + 1 + 4 * i ..][0..4], .little);
        }

        inline fn target(self: FrameCache, vm: *const Vm) Error!u32 {
            const t = self.operand(0);
            if (t >= self.code_len) return vm.bug("jump target outside the code");
            return t;
        }

        inline fn slot(self: FrameCache, vm: *Vm, i: u32) Error!*Slot {
            if (i >= self.p.slot_count) return vm.bug("slot index out of range");
            return &vm.locals[self.locals_base + i];
        }

        inline fn valueSlot(self: FrameCache, vm: *Vm, i: u32) Error!?*Slot {
            const s = try self.slot(vm, i);
            if (s.bits < Value.TAG_BASE) return s;
            if (s.isUninit()) return null;
            if (s.isCell()) return vm.bug("value access to a cell slot");
            return s;
        }

        inline fn cellAt(self: FrameCache, vm: *Vm, i: u32) Error!*Cell {
            return vm.cellIn(try self.slot(vm, i));
        }

        inline fn ensurePush(self: FrameCache, vm: *const Vm) Error!void {
            if (self.sp >= self.stack_limit) return vm.bug("stack overflow");
        }

        inline fn ensurePush2(self: FrameCache, vm: *const Vm) Error!void {
            if (self.sp + 1 >= self.stack_limit) return vm.bug("stack overflow");
        }

        inline fn push(self: *FrameCache, vm: *Vm, v: Value) Error!void {
            try self.ensurePush(vm);
            const sp = self.sp;
            vm.stack[sp] = v;
            self.sp = sp + 1;
        }

        inline fn peek(self: FrameCache, vm: *const Vm, depth: u32) Error!Value {
            if (depth >= self.sp - self.stack_base) return vm.bug("stack underflow");
            return vm.stack[self.sp - 1 - depth];
        }

        inline fn top(self: FrameCache, vm: *Vm) Error!*Value {
            if (self.sp == self.stack_base) return vm.bug("stack underflow");
            return &vm.stack[self.sp - 1];
        }

        inline fn drop(self: *FrameCache, vm: *const Vm, n: u32) Error!void {
            if (n > self.sp - self.stack_base) return vm.bug("stack underflow");
            self.sp -= n;
        }
    };

    fn captureStack(ctx: *anyopaque, gpa: Allocator, out: *std.ArrayList(rt_mod.StackFrame), max_frames: usize) Allocator.Error!void {
        const vm: *const Vm = @ptrCast(@alignCast(ctx));
        const frames = vm.frames.items;
        var i = frames.len;
        while (i > 0 and out.items.len < max_frames) {
            i -= 1;
            const f = frames[i];
            const frame_pc: u32 = if (i + 1 == frames.len) vm.pc else frames[i + 1].return_pc -| 1;
            const loc = f.proto.lookupLocation(frame_pc);
            const fn_name = if (f.proto.name.len > 0) f.proto.name else f.proto.inferred_name;
            try out.append(gpa, .{
                .func_name = fn_name,
                .source_name = f.proto.source_name,
                .line = if (loc) |l| l.line else 0,
                .col = if (loc) |l| l.col else 0,
                .callee = if (f.closure) |cl| Value.fromClosure(@constCast(cl)) else null,
            });
        }
    }

    inline fn runLoop(vm: *Vm, comptime bounded: bool, steps: u64) Error!State {
        try vm.rt.pushStackWalker(.{ .ctx = vm, .capture = captureStack });
        defer vm.rt.popStackWalker(vm);
        if (vm.rt.heap.collect_always) {
            @branchHint(.cold);
            return vm.runLoopInner(bounded, true, steps);
        }
        return vm.runLoopInner(bounded, false, steps);
    }

    fn runLoopInner(vm: *Vm, comptime bounded: bool, comptime stress: bool, steps: u64) Error!State {
        @setEvalBranchQuota(10_000);
        if (vm.fault) |e| return e;
        if (vm.halted) return .halted;
        const rt = vm.rt;
        if (!vm.nested) rt.engine_roots = .{ .ctx = vm, .mark = markRoots };
        const prev_caller = rt.closure_caller;
        rt.closure_caller = .{ .ctx = vm, .call = callFromBuiltin, .construct = constructFromBuiltin };
        defer rt.closure_caller = prev_caller;
        vm.enterDepthScope();
        defer vm.syncChainDepth();
        var cache = FrameCache.fromVm(vm, vm.pc);
        var state: State = .running;
        var n: u64 = 0;
        while (!bounded or n < steps) {
            if (stress) {
                cache.syncSp(vm);
                rt.collect();
            }
            @call(.always_inline, execute, .{ vm, rt, &cache, &state, !stress }) catch |e| {
                cache.syncSp(vm);
                if (e == error.Thrown) {
                    if (vm.unwind(cache.pc)) |_| {
                        cache = FrameCache.fromVm(vm, vm.pc);
                        if (bounded) n += 1;
                        continue;
                    } else |ue| {
                        vm.fault = ue;
                        return ue;
                    }
                }
                vm.fault = e;
                return e;
            };
            if (state != .running) {
                cache.syncSp(vm);
                if (state == .halted) {
                    if (!vm.nested) {
                        vm.syncChainDepth();
                        rt.drainMicrotasks() catch |e| {
                            vm.fault = e;
                            return e;
                        };
                    }
                    return .halted;
                }
                return .awaiting;
            }
            if (bounded) n += 1;
        }
        cache.syncSp(vm);
        return if (vm.halted) .halted else .running;
    }

    /// The VM's roots (GC_DESIGN §4): the operand stack, the locals (values and cells), each
    /// frame's closure and `this`, and the script's Proto tree (its string constants; the
    /// Protos aren't heap objects, so the tree being run is what keeps them).
    /// This VM as a root set, for a host that keeps it across calls (the embedding API's
    /// suspended executions). `vm` must not move while registered.
    pub fn roots(vm: *Vm) rt_mod.EngineRoots {
        return .{ .ctx = vm, .mark = markRoots };
    }

    /// A compiled script's constants as a root set (the embedding API keeps programs that
    /// aren't running alive). `p` must not move while registered.
    pub fn protoRoots(p: *const Proto) rt_mod.EngineRoots {
        return .{ .ctx = @constCast(p), .mark = struct {
            fn mark(ctx: *anyopaque, h: *heap.Heap) void {
                markProto(h, @ptrCast(@alignCast(ctx)));
            }
        }.mark };
    }

    fn markRoots(ctx: *anyopaque, h: *heap.Heap) void {
        const vm: *Vm = @ptrCast(@alignCast(ctx));
        const mark_obj = struct {
            fn call(hh: *heap.Heap, o: *heap.Obj) void {
                hh.markObj(o);
            }
        }.call;
        visitRoots(vm, h, mark_obj);
        if (!h.in_minor or !vm.proto_promoted) {
            markProto(h, vm.frames.items[0].proto);
            vm.proto_promoted = true;
        }
    }

    /// The VM's own live state, shared by `markRoots` and a suspended coroutine's trace.
    /// The Proto's constants are not included: they belong to the program (or the script
    /// VM), and a coroutine trace must not read a Proto whose program may already be gone.
    fn visitRoots(vm: *const Vm, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *heap.Obj) void) void {
        for (vm.stack[0..vm.sp]) |v| heap.visitValue(v, ctx, visit);
        for (vm.locals[0..vm.locals_len]) |s| {
            if (s.isUninit()) continue;
            if (s.isCell()) visit(ctx, &s.asCell().obj) else heap.visitValue(s.asValue(), ctx, visit);
        }
        for (vm.frames.items) |f| {
            if (f.closure) |c| visit(ctx, @constCast(&c.obj));
            if (f.thisVal()) |t| heap.visitValue(t, ctx, visit);
            if (f.construct_instance) |ci| visit(ctx, &ci.obj);
        }
        heap.visitValue(vm.awaited, ctx, visit);
    }

    fn visitProto(p: *const Proto, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *heap.Obj) void) void {
        for (p.consts) |k| heap.visitValue(k, ctx, visit);
        for (p.name_atoms) |a| visit(ctx, &a.obj);
        for (p.functions) |*f| visitProto(f, ctx, visit); // nesting depth is bounded by the AST's
    }

    fn markProto(h: *heap.Heap, p: *const Proto) void {
        const mark_obj = struct {
            fn call(hh: *heap.Heap, o: *heap.Obj) void {
                hh.markObj(o);
            }
        }.call;
        visitProto(p, h, mark_obj);
    }

    /// The Proto this VM runs (the one `init` was given), for tests.
    pub fn scriptProto(vm: *const Vm) *const Proto {
        return vm.frames.items[0].proto;
    }

    /// The operand stack of all frames, bottom first (for traces and tests).
    pub fn operands(vm: *const Vm) []const Value {
        return vm.stack[0..vm.sp];
    }

    pub fn frame(vm: *const Vm) *const Frame {
        return &vm.frames.items[vm.frames.items.len - 1];
    }

    pub fn proto(vm: *const Vm) *const Proto {
        return vm.frame().proto;
    }

    pub fn closureCaller(vm: *Vm) rt_mod.ClosureCaller {
        return .{ .ctx = vm, .call = callFromBuiltin, .construct = constructFromBuiltin };
    }

    pub fn step(vm: *Vm) Error!State {
        if (vm.fault) |e| return e;
        if (vm.halted) return .halted;
        // The safepoint (D8): every live value is in the stacks and frames now, so a
        // collection can run. Before the budget charge, so collecting never costs a step.
        // Registered here rather than in init, which returns the VM by value (a pointer
        // taken there would point at a copy).
        const h = &vm.rt.heap;
        if (h.collect_requested or h.collect_always) {
            if (!vm.nested) vm.rt.engine_roots = .{ .ctx = vm, .mark = markRoots };
            vm.rt.collect();
        }
        vm.enterDepthScope();
        defer vm.syncChainDepth();
        try vm.rt.pushStackWalker(.{ .ctx = vm, .capture = captureStack });
        defer vm.rt.popStackWalker(vm);
        var cache = FrameCache.fromVm(vm, vm.pc);
        var state: State = .running;
        vm.execute(vm.rt, &cache, &state, false) catch |e| {
            cache.syncSp(vm);
            if (e == error.Thrown) {
                if (vm.unwind(cache.pc)) |_| {
                    return .running;
                } else |ue| {
                    vm.fault = ue;
                    return ue;
                }
            }
            vm.fault = e;
            return e;
        };
        cache.syncSp(vm);
        return state;
    }

    /// One instruction. Every path either fails before changing VM state, or commits
    /// its changes and then sets `pc` (see the contract above).
    /// When `inline_safepoints` is true (non-stress `runLoop`), `collect_requested` is
    /// checked at loop back-edges, calls, and allocations instead of every instruction.
    fn execute(vm: *Vm, rt: *Runtime, cache: *FrameCache, state_out: *State, comptime inline_safepoints: bool) Error!void {
        @setEvalBranchQuota(4000);
        const p = cache.p;
        const code_ptr = cache.code_ptr;
        const code_len = cache.code_len;
        const pc = cache.pc;
        if (pc >= code_len) return vm.bug("pc outside the code");
        const byte = code_ptr[pc];
        if (byte >= Op.count) return vm.bug("invalid opcode");
        const op: Op = @fromBackingInt(@intCast(byte));
        if (op_profile.enabled) if (op_profile.active) |pf| pf.op(byte);
        if (op.size() > code_len - pc) return vm.bug("instruction runs past the end of the code");
        try rt.step();
        var next: u32 = pc + op.size();

        switch (op) {
            .push_undefined => try cache.push(vm, .undefined),
            .push_hole => try cache.push(vm, .hole),
            .push_null => try cache.push(vm, .null),
            .push_true => try cache.push(vm, Value.fromBool(true)),
            .push_false => try cache.push(vm, Value.fromBool(false)),
            .push_const => {
                const k = cache.operand(0);
                if (k >= p.consts.len) return vm.bug("constant index out of range");
                try cache.push(vm, p.consts[k]);
            },

            .get_local => {
                const s = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.tdz(pc, cache.operand(1));
                try cache.push(vm, s.asValue());
            },
            .set_local => {
                const s = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.tdz(pc, cache.operand(1));
                s.* = Slot.fromValue(try cache.peek(vm, 0)); // the assignment's value stays on the stack
            },
            .set_local_pop => {
                const s = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.tdz(pc, cache.operand(1));
                s.* = Slot.fromValue(try cache.peek(vm, 0));
                try cache.drop(vm, 1);
            },
            .inc_local, .dec_local => {
                const s = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.tdz(pc, cache.operand(1));
                const v = s.asValue();
                if (v.isNumber()) {
                    s.* = Slot.fromValue(Value.fromNumber(v.asNumber() + @as(f64, if (op == .inc_local) 1 else -1)));
                } else {
                    cache.syncSp(vm);
                    const nv = try ops.toNumeric(rt, v);
                    s.* = Slot.fromValue(if (nv.isBigInt())
                        Value.fromBigInt(try bigint.addI64(rt, nv.asBigInt(), if (op == .inc_local) 1 else -1))
                    else
                        Value.fromNumber(nv.asNumber() + @as(f64, if (op == .inc_local) 1 else -1)));
                }
            },
            .init_local => {
                (try cache.slot(vm, cache.operand(0))).* = Slot.fromValue(try cache.peek(vm, 0));
                try cache.drop(vm, 1);
            },
            .clear_local => (try cache.slot(vm, cache.operand(0))).* = .uninit,
            .assign_const => {
                if ((try cache.valueSlot(vm, cache.operand(0))) == null) return vm.tdz(pc, cache.operand(1));
                return vm.constAssignment(pc);
            },
            .get_global => {
                try cache.ensurePush(vm);
                const name_idx = cache.operand(0);
                if (name_idx < p.name_atoms.len) {
                    const atom = p.name_atoms[name_idx];
                    if (fastGetGlobal(rt, p, pc, atom)) |v| {
                        try cache.push(vm, v);
                    } else {
                        cache.syncSp(vm);
                        const gname = try vm.name(name_idx);
                        const v = try builtins.global(rt, gname);
                        populateGetGlobalIc(rt, p, pc, atom);
                        try cache.push(vm, v);
                    }
                } else {
                    cache.syncSp(vm);
                    try cache.push(vm, try builtins.global(rt, try vm.name(name_idx)));
                }
            },
            .get_global_or_undefined => {
                try cache.ensurePush(vm);
                cache.syncSp(vm);
                try cache.push(vm, try builtins.tryGlobal(rt, try vm.name(cache.operand(0))));
            },
            .set_global => {
                cache.syncSp(vm);
                try builtins.setGlobal(rt, try vm.name(cache.operand(0)), try cache.peek(vm, 0), p.is_strict);
            },

            .new_cell => {
                (try cache.slot(vm, cache.operand(0))).* = Slot.fromCell(try rt.heap.newCell(null));
            },
            .box_local => {
                const s = try cache.slot(vm, cache.operand(0));
                if (s.isUninit()) return vm.bug("boxing a slot in the TDZ");
                if (s.isCell()) return vm.bug("boxing a cell");
                s.* = Slot.fromCell(try rt.heap.newCell(s.asValue()));
            },
            .fresh_cell => {
                const s = try cache.slot(vm, cache.operand(0));
                const old = try vm.cellIn(s);
                s.* = Slot.fromCell(try rt.heap.newCell(old.value));
            },
            .get_cell => {
                const v = (try cache.cellAt(vm, cache.operand(0))).value orelse return vm.tdz(pc, cache.operand(1));
                try cache.push(vm, v);
            },
            .set_cell => {
                const c = try cache.cellAt(vm, cache.operand(0));
                if (c.value == null) return vm.tdz(pc, cache.operand(1));
                rt.heap.storeCell(c, try cache.peek(vm, 0));
            },
            .init_cell => {
                rt.heap.storeCell(try cache.cellAt(vm, cache.operand(0)), try cache.peek(vm, 0));
                try cache.drop(vm, 1);
            },
            .assign_const_cell => {
                if ((try cache.cellAt(vm, cache.operand(0))).value == null) return vm.tdz(pc, cache.operand(1));
                return vm.constAssignment(pc);
            },
            .get_capture => {
                const v = (try vm.capture(cache.operand(0))).value orelse return vm.tdz(pc, cache.operand(1));
                try cache.push(vm, v);
            },
            .set_capture => {
                const c = try vm.capture(cache.operand(0));
                if (c.value == null) return vm.tdz(pc, cache.operand(1));
                rt.heap.storeCell(c, try cache.peek(vm, 0));
            },
            .assign_const_capture => {
                if ((try vm.capture(cache.operand(0))).value == null) return vm.tdz(pc, cache.operand(1));
                return vm.constAssignment(pc);
            },
            .get_repl => {
                const idx = cache.operand(0);
                if (idx >= p.repl_cells.len) return vm.bug("repl cell index out of range");
                const v = p.repl_cells[idx].value orelse return vm.tdz(pc, cache.operand(1));
                try cache.push(vm, v);
            },
            .set_repl => {
                const idx = cache.operand(0);
                if (idx >= p.repl_cells.len) return vm.bug("repl cell index out of range");
                const c = p.repl_cells[idx];
                if (c.value == null) return vm.tdz(pc, cache.operand(1));
                rt.heap.storeCell(c, try cache.peek(vm, 0));
            },
            .init_repl => {
                const idx = cache.operand(0);
                if (idx >= p.repl_cells.len) return vm.bug("repl cell index out of range");
                rt.heap.storeCell(p.repl_cells[idx], try cache.peek(vm, 0));
                try cache.drop(vm, 1);
            },
            .assign_const_repl => {
                const idx = cache.operand(0);
                if (idx >= p.repl_cells.len) return vm.bug("repl cell index out of range");
                if (p.repl_cells[idx].value == null) return vm.tdz(pc, cache.operand(1));
                return vm.constAssignment(pc);
            },
            .save_repl_result => {
                rt.repl_result = try cache.peek(vm, 0);
                try cache.drop(vm, 1);
            },

            .make_closure => {
                if (inline_safepoints and rt.heap.collect_requested) {
                    @branchHint(.unlikely);
                    cache.syncSp(vm);
                    rt.collect();
                }
                const f = cache.operand(0);
                if (f >= p.functions.len) return vm.bug("function index out of range");
                const child = &p.functions[f];
                try cache.ensurePush(vm);
                const c = try rt.heap.newVmClosure(child, child.captures.len);
                // Fills the captures. These accessors fail only on a bug (a real failure
                // would leave an incomplete closure on the heap, collected, never reachable).
                for (child.captures, c.impl.vm.captures) |desc, *dst| dst.* = switch (desc.from) {
                    .parent_slot => try cache.cellAt(vm, desc.index),
                    .parent_capture => try vm.capture(desc.index),
                };
                if (child.is_arrow) {
                    if (vm.frame().thisVal()) |t| try rt.heap.storeClosureLexicalThis(c, t);
                    if (vm.frame().closure) |parent_c| {
                        if (parent_c.meta) |pm| {
                            if (pm.home_object) |ho| try rt.heap.storeClosureHomeObject(c, ho);
                        }
                    }
                }
                if (vm.frame().closure) |parent_c| {
                    if (parent_c.meta) |pm| {
                        if (pm.brand) |br| try rt.heap.storeClosureBrand(c, br);
                    }
                }
                try cache.push(vm, Value.fromClosure(c));
            },
            .push_callee => {
                const c = vm.frame().closure orelse return vm.bug("push_callee in the script");
                try cache.push(vm, Value.fromClosure(c));
            },

            .pop => try cache.drop(vm, 1),
            .dup => try cache.push(vm, try cache.peek(vm, 0)),
            .dup2 => {
                const a = try cache.peek(vm, 1);
                const b = try cache.peek(vm, 0);
                try cache.ensurePush2(vm);
                try cache.push(vm, a);
                try cache.push(vm, b);
            },
            .rot3, .rot4 => {
                const n: u32 = if (op == .rot3) 3 else 4;
                const t = try cache.peek(vm, 0);
                _ = try cache.peek(vm, n - 1); // underflow check
                const at = cache.sp - n;
                std.mem.copyBackwards(Value, vm.stack[at + 1 .. cache.sp], vm.stack[at .. cache.sp - 1]);
                vm.stack[at] = t;
            },

            // ---- objects: compute first (any of these can fail), then commit
            .new_object => {
                if (inline_safepoints and rt.heap.collect_requested) {
                    @branchHint(.unlikely);
                    cache.syncSp(vm);
                    rt.collect();
                }
                try cache.ensurePush(vm);
                const r = builtins.realmIfInit(rt) orelse try builtins.realm(rt);
                const o = try rt.heap.newObject(r.object_prototype);
                try cache.push(vm, Value.fromObject(o));
            },
            .new_array => {
                if (inline_safepoints and rt.heap.collect_requested) {
                    @branchHint(.unlikely);
                    cache.syncSp(vm);
                    rt.collect();
                }
                const n = cache.operand(0);
                if (n > cache.sp - cache.stack_base) return vm.bug("stack underflow");
                const r = builtins.realmIfInit(rt) orelse try builtins.realm(rt);
                const arr = try rt.heap.newArray(r.array_prototype);
                if (n != 0) {
                    try rt.heap.appendElements(arr, vm.stack[cache.sp - n .. cache.sp]);
                    cache.sp -= n;
                }
                try cache.push(vm, Value.fromObject(arr));
            },
            .new_regexp,
            .get_template_obj,
            .setup_class,
            .define_method,
            .define_elem_method,
            .define_accessor,
            .define_elem_accessor,
            .define_private_method,
            .define_private_accessor,
            .define_public_field,
            .define_private_field,
            .set_fn_name,
            .prep_elem_ref,
            .to_property_key,
            .get_private,
            .set_private,
            .in_private,
            .store_field_key,
            .add_instance_init,
            .run_static_init,
            .set_brand,
            .super_call,
            .super_call_spread,
            .super_call_forward,
            .super_get_prop,
            .super_get_elem,
            .super_set_prop,
            .super_set_elem,
            .throw_delete_super,
            .delete_prop,
            .delete_elem,
            .rest_array,
            .make_arguments,
            .loose_eq,
            .loose_ne,
            .array_spread,
            .object_spread,
            .iter_rest,
            .require_obj,
            .object_rest,
            .new_call_spread,
            .call_spread,
            .call_method_spread,
            .iter_close,
            .iter_close_throw,
            .generator_start,
            .yield,
            .yield_star_step,
            .get_async_iter,
            .async_iter_next,
            .async_iter_result,
            .async_iter_close,
            .async_iter_close_throw,
            .async_iter_close_check,
            .async_yield_star_call,
            .async_yield_star_result,
            .get_import_meta,
            .dynamic_import,
            .define_global_var,
            => {
                cache.syncSp(vm);
                if (try vm.executeCold(op, pc, next)) {
                    if (vm.yielding) {
                        cache.sp = vm.sp;
                        state_out.* = .awaiting; // a generator suspends like `await` (D67)
                        return;
                    }
                    cache.* = FrameCache.fromVm(vm, 0);
                    return;
                }
                cache.sp = vm.sp;
            },
            .define_prop => {
                const o = try cache.peek(vm, 1);
                if (!o.isObject()) return vm.bug("define on a non-object");
                const v = try cache.peek(vm, 0);
                if (v.isClosure()) {
                    const c = v.asClosure();
                    if (c.impl == .vm) {
                        const fn_proto: *const bc.Proto = @ptrCast(@alignCast(c.impl.vm.proto));
                        if (fn_proto.has_home_object and (c.meta == null or c.meta.?.home_object == null)) {
                            try rt.heap.storeClosureHomeObject(@constCast(c), o);
                        }
                    }
                }
                const name_idx = cache.operand(0);
                if (name_idx >= p.name_atoms.len or !fastDefineProp(rt, o.asObject(), p.name_atoms[name_idx], v)) {
                    @branchHint(.cold);
                    cache.syncSp(vm);
                    try object.define(rt, o.asObject(), try vm.nameKey(name_idx), v);
                }
                try cache.drop(vm, 1);
            },
            .define_elem => {
                cache.syncSp(vm);
                const o = try cache.peek(vm, 2);
                if (!o.isObject()) return vm.bug("define on a non-object");
                const v = try cache.peek(vm, 0);
                if (v.isClosure()) {
                    const c = v.asClosure();
                    if (c.impl == .vm) {
                        const fn_proto: *const bc.Proto = @ptrCast(@alignCast(c.impl.vm.proto));
                        if (fn_proto.has_home_object and (c.meta == null or c.meta.?.home_object == null)) {
                            try rt.heap.storeClosureHomeObject(@constCast(c), o);
                        }
                    }
                }
                try object.define(rt, o.asObject(), try object.key(rt, try cache.peek(vm, 1)), v);
                try cache.drop(vm, 2);
            },
            .get_prop => {
                const base = try cache.peek(vm, 0);
                const name_idx = cache.operand(0);
                const r: Value = if (name_idx < p.name_atoms.len)
                    fastGetProp(rt, p, pc, base, p.name_atoms[name_idx]) orelse blk: {
                        if (op_profile.enabled) profileMiss(p, pc, p.name_atoms[name_idx], false);
                        cache.syncSp(vm);
                        const atom = p.name_atoms[name_idx];
                        const val = try object.get(rt, base, object.namedAtom(atom));
                        populateGetPropIc(rt, p, pc, base, atom);
                        break :blk val;
                    }
                else blk: {
                    cache.syncSp(vm);
                    break :blk try object.get(rt, base, try vm.nameKey(name_idx));
                };
                (try cache.top(vm)).* = r;
            },
            .get_this_prop => {
                const base = try vm.requireThis();
                const name_idx = cache.operand(0);
                try cache.ensurePush(vm);
                const r: Value = if (name_idx < p.name_atoms.len)
                    fastGetProp(rt, p, pc, base, p.name_atoms[name_idx]) orelse blk: {
                        if (op_profile.enabled) profileMiss(p, pc, p.name_atoms[name_idx], false);
                        cache.syncSp(vm);
                        const atom = p.name_atoms[name_idx];
                        const val = try object.get(rt, base, object.namedAtom(atom));
                        populateGetPropIc(rt, p, pc, base, atom);
                        break :blk val;
                    }
                else blk: {
                    cache.syncSp(vm);
                    break :blk try object.get(rt, base, try vm.nameKey(name_idx));
                };
                try cache.push(vm, r);
            },
            .get_this_method => {
                const base = try vm.requireThis();
                const name_idx = cache.operand(0);
                try cache.ensurePush(vm);
                try cache.push(vm, base);
                try cache.ensurePush(vm);
                const r: Value = if (name_idx < p.name_atoms.len)
                    fastGetProp(rt, p, pc, base, p.name_atoms[name_idx]) orelse blk: {
                        if (op_profile.enabled) profileMiss(p, pc, p.name_atoms[name_idx], false);
                        cache.syncSp(vm);
                        const atom = p.name_atoms[name_idx];
                        const val = try object.get(rt, base, object.namedAtom(atom));
                        populateGetPropIc(rt, p, pc, base, atom);
                        break :blk val;
                    }
                else blk: {
                    cache.syncSp(vm);
                    break :blk try object.get(rt, base, try vm.nameKey(name_idx));
                };
                try cache.push(vm, r);
            },
            .get_local_prop => {
                const base_slot = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.bug("uninit base in get_local_prop");
                const base = base_slot.asValue();
                const name_idx = cache.operand(1);
                try cache.ensurePush(vm);
                const r: Value = if (name_idx < p.name_atoms.len)
                    fastGetProp(rt, p, pc, base, p.name_atoms[name_idx]) orelse blk: {
                        if (op_profile.enabled) profileMiss(p, pc, p.name_atoms[name_idx], false);
                        cache.syncSp(vm);
                        const atom = p.name_atoms[name_idx];
                        const val = try object.get(rt, base, object.namedAtom(atom));
                        populateGetPropIc(rt, p, pc, base, atom);
                        break :blk val;
                    }
                else blk: {
                    cache.syncSp(vm);
                    break :blk try object.get(rt, base, try vm.nameKey(name_idx));
                };
                try cache.push(vm, r);
            },
            .get_elem => {
                const idx = try cache.peek(vm, 0);
                const base = try cache.peek(vm, 1);
                const r: Value = fastArrayGet(base, idx) orelse fastElemGetOther(base, idx) orelse blk: {
                    cache.syncSp(vm);
                    try object.requireObjectCoercible(rt, base, idx);
                    const k = try object.key(rt, idx);
                    break :blk try object.get(rt, base, k);
                };
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = r;
            },
            .get_elem_local => {
                const base_slot = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.bug("uninit base in get_elem_local");
                const idx_slot = (try cache.valueSlot(vm, cache.operand(1))) orelse return vm.bug("uninit key in get_elem_local");
                const base = base_slot.asValue();
                const idx = idx_slot.asValue();
                try cache.ensurePush(vm);
                const r: Value = fastArrayGet(base, idx) orelse fastElemGetOther(base, idx) orelse blk: {
                    cache.syncSp(vm);
                    try object.requireObjectCoercible(rt, base, idx);
                    const k = try object.key(rt, idx);
                    break :blk try object.get(rt, base, k);
                };
                try cache.push(vm, r);
            },
            .set_prop, .set_prop_pop => {
                const v = try cache.peek(vm, 0);
                const base = try cache.peek(vm, 1);
                const name_idx = cache.operand(0);
                if (name_idx < p.name_atoms.len) {
                    const atom = p.name_atoms[name_idx];
                    if (!fastSetProp(rt, p, pc, base, atom, v)) {
                        if (op_profile.enabled) profileMiss(p, pc, atom, true);
                        const old_sid: u32 = if (base.isObject()) base.asObject().props.shapeId() else heap.DICT_SHAPE_ID;
                        cache.syncSp(vm);
                        _ = try object.setWithReceiver(rt, base, object.namedAtom(atom), v, base, p.is_strict);
                        populateSetPropIc(rt, p, pc, base, atom, old_sid);
                    }
                } else {
                    cache.syncSp(vm);
                    _ = try object.setWithReceiver(rt, base, try vm.nameKey(name_idx), v, base, p.is_strict);
                }
                if (op == .set_prop_pop) {
                    try cache.drop(vm, 2);
                } else {
                    try cache.drop(vm, 1);
                    (try cache.top(vm)).* = v;
                }
            },
            .set_elem, .set_elem_pop => {
                const v = try cache.peek(vm, 0);
                const idx = try cache.peek(vm, 1);
                const base = try cache.peek(vm, 2);
                if (!fastArraySet(rt, base, idx, v) and !fastTypedArraySet(base, idx, v)) {
                    cache.syncSp(vm);
                    try object.requireObjectCoercible(rt, base, idx);
                    const k = try object.key(rt, idx); // after the value: JS's order for `=`
                    _ = try object.setWithReceiver(rt, base, k, v, base, p.is_strict);
                }
                if (op == .set_elem_pop) {
                    try cache.drop(vm, 3);
                } else {
                    try cache.drop(vm, 2);
                    (try cache.top(vm)).* = v;
                }
            },
            .push_this => {
                try cache.ensurePush(vm);
                try cache.push(vm, try vm.requireThis());
            },
            .get_arg => {
                const idx = cache.operand(0);
                const f = vm.frame();
                const val: Value = if (idx < f.argc) vm.stack[f.args_start + idx] else .undefined;
                try cache.push(vm, val);
            },
            .array_push => {
                const arr_v = try cache.peek(vm, 1);
                const val = try cache.peek(vm, 0);
                if (!arr_v.isObject() or arr_v.asObject().kind != .array) return vm.bug("array_push on non-array");
                try rt.heap.appendElement(arr_v.asObject(), val);
                try cache.drop(vm, 1);
            },

            .add_const, .sub_const, .mul_const, .mod_const => {
                const k = cache.operand(0);
                if (k >= p.consts.len) return vm.bug("constant index out of range");
                const lhs = try cache.peek(vm, 0);
                const rhs = p.consts[k];
                const r: Value = if (lhs.isNumber() and rhs.isNumber()) switch (op) {
                    .add_const => Value.fromNumber(lhs.asNumber() + rhs.asNumber()),
                    .sub_const => Value.fromNumber(lhs.asNumber() - rhs.asNumber()),
                    .mul_const => Value.fromNumber(lhs.asNumber() * rhs.asNumber()),
                    .mod_const => fastRemainderVal(lhs.asNumber(), rhs.asNumber()),
                    else => unreachable,
                } else blk: {
                    cache.syncSp(vm);
                    break :blk try slowBinary(rt, op, lhs, rhs);
                };
                vm.stack[cache.sp - 1] = r;
            },
            .add_local, .sub_local, .mul_local, .mod_local => {
                const lhs = try cache.peek(vm, 0);
                const rhs_slot = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.tdz(pc, cache.operand(1));
                const rhs = rhs_slot.asValue();
                const r: Value = if (lhs.isNumber() and rhs.isNumber()) switch (op) {
                    .add_local => Value.fromNumber(lhs.asNumber() + rhs.asNumber()),
                    .sub_local => Value.fromNumber(lhs.asNumber() - rhs.asNumber()),
                    .mul_local => Value.fromNumber(lhs.asNumber() * rhs.asNumber()),
                    .mod_local => fastRemainderVal(lhs.asNumber(), rhs.asNumber()),
                    else => unreachable,
                } else blk: {
                    cache.syncSp(vm);
                    break :blk try slowBinary(rt, op, lhs, rhs);
                };
                vm.stack[cache.sp - 1] = r;
            },
            .add_local_const, .sub_local_const, .mul_local_const, .mod_local_const => {
                const s = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.bug("uninit local in local_const");
                const k = cache.operand(1);
                if (k >= p.consts.len) return vm.bug("constant index out of range");
                const lhs = s.asValue();
                const rhs = p.consts[k];
                try cache.ensurePush(vm);
                const r: Value = if (lhs.isNumber() and rhs.isNumber()) switch (op) {
                    .add_local_const => Value.fromNumber(lhs.asNumber() + rhs.asNumber()),
                    .sub_local_const => Value.fromNumber(lhs.asNumber() - rhs.asNumber()),
                    .mul_local_const => Value.fromNumber(lhs.asNumber() * rhs.asNumber()),
                    .mod_local_const => fastRemainderVal(lhs.asNumber(), rhs.asNumber()),
                    else => unreachable,
                } else blk: {
                    cache.syncSp(vm);
                    break :blk try slowBinary(rt, op, lhs, rhs);
                };
                try cache.push(vm, r);
            },
            .add_local_local, .sub_local_local, .mul_local_local, .mod_local_local => {
                const ls = (try cache.valueSlot(vm, cache.operand(0))) orelse return vm.bug("uninit lhs in local_local");
                const rs = (try cache.valueSlot(vm, cache.operand(1))) orelse return vm.bug("uninit rhs in local_local");
                const lhs = ls.asValue();
                const rhs = rs.asValue();
                try cache.ensurePush(vm);
                const r: Value = if (lhs.isNumber() and rhs.isNumber()) switch (op) {
                    .add_local_local => Value.fromNumber(lhs.asNumber() + rhs.asNumber()),
                    .sub_local_local => Value.fromNumber(lhs.asNumber() - rhs.asNumber()),
                    .mul_local_local => Value.fromNumber(lhs.asNumber() * rhs.asNumber()),
                    .mod_local_local => fastRemainderVal(lhs.asNumber(), rhs.asNumber()),
                    else => unreachable,
                } else blk: {
                    cache.syncSp(vm);
                    break :blk try slowBinary(rt, op, lhs, rhs);
                };
                try cache.push(vm, r);
            },
            .strict_eq, .strict_ne => {
                const lhs = try cache.peek(vm, 1);
                const rhs = try cache.peek(vm, 0);
                const eq = fastStrictEq(lhs, rhs);
                cache.sp -= 1;
                vm.stack[cache.sp - 1] = Value.fromBool(if (op == .strict_eq) eq else !eq);
            },
            .add, .sub, .mul, .div, .mod, .pow, .shl, .shr, .ushr, .bit_and, .bit_xor, .bit_or, .lt, .le, .gt, .ge, .in, .instanceof => {
                // M10.2b/M10.2c: fast path when both operands are already `.number` (`f64`),
                // matching IEEE-754 / JS semantics for NaN, infinities, and -0. All mixed or
                // out-of-domain cases fall back to `ops.binary`.
                const lhs = try cache.peek(vm, 1);
                const rhs = try cache.peek(vm, 0);
                const r: Value = if (lhs.isNumber() and rhs.isNumber()) switch (op) {
                    .add => Value.fromNumber(lhs.asNumber() + rhs.asNumber()),
                    .sub => Value.fromNumber(lhs.asNumber() - rhs.asNumber()),
                    .mul => Value.fromNumber(lhs.asNumber() * rhs.asNumber()),
                    .div => Value.fromNumber(lhs.asNumber() / rhs.asNumber()),
                    .mod => fastRemainderVal(lhs.asNumber(), rhs.asNumber()),
                    .shl => Value.fromNumber(ops.bitShl(lhs.asNumber(), rhs.asNumber())),
                    .shr => Value.fromNumber(ops.bitShr(lhs.asNumber(), rhs.asNumber())),
                    .ushr => Value.fromNumber(ops.bitUshr(lhs.asNumber(), rhs.asNumber())),
                    .bit_and => Value.fromNumber(ops.bitAnd(lhs.asNumber(), rhs.asNumber())),
                    .bit_xor => Value.fromNumber(ops.bitXor(lhs.asNumber(), rhs.asNumber())),
                    .bit_or => Value.fromNumber(ops.bitOr(lhs.asNumber(), rhs.asNumber())),
                    .lt => Value.fromBool(lhs.asNumber() < rhs.asNumber()),
                    .le => Value.fromBool(lhs.asNumber() <= rhs.asNumber()),
                    .gt => Value.fromBool(lhs.asNumber() > rhs.asNumber()),
                    .ge => Value.fromBool(lhs.asNumber() >= rhs.asNumber()),
                    .pow, .in, .instanceof => blk: {
                        cache.syncSp(vm);
                        break :blk try slowBinary(rt, op, lhs, rhs);
                    },
                    else => unreachable,
                } else blk: {
                    cache.syncSp(vm);
                    break :blk try slowBinary(rt, op, lhs, rhs);
                };
                cache.sp -= 1;
                vm.stack[cache.sp - 1] = r;
            },
            .neg, .to_number, .to_numeric, .to_string, .not, .bit_not, .typeof => {
                const v = try cache.peek(vm, 0);
                if (v.isObjectLike() and (op == .neg or op == .to_number or op == .to_numeric or op == .to_string or op == .bit_not)) {
                    cache.syncSp(vm);
                }
                const r: Value = switch (op) {
                    .neg => blk: {
                        if (v.isNumber()) break :blk Value.fromNumber(-v.asNumber());
                        const nv = try ops.toNumeric(rt, v);
                        break :blk if (nv.isBigInt()) Value.fromBigInt(try bigint.neg(rt, nv.asBigInt())) else Value.fromNumber(-nv.asNumber());
                    },
                    .to_number => if (v.isNumber()) v else Value.fromNumber(try ops.toNumber(rt, v)),
                    .to_numeric => if (v.isNumber() or v.isBigInt()) v else try ops.toNumeric(rt, v),
                    .to_string => if (v.isString()) v else try ops.toStringValue(rt, v),
                    .not => Value.fromBool(!ops.toBoolean(v)),
                    .bit_not => blk: {
                        if (v.isNumber()) break :blk Value.fromNumber(ops.bitNot(v.asNumber()));
                        const nv = try ops.toNumeric(rt, v);
                        break :blk if (nv.isBigInt()) Value.fromBigInt(try bigint.bitNot(rt, nv.asBigInt())) else Value.fromNumber(ops.bitNot(nv.asNumber()));
                    },
                    .typeof => try ops.typeOf(rt, v),
                    else => unreachable,
                };
                (try cache.top(vm)).* = r;
            },
            .inc, .dec => {
                const t = try cache.top(vm);
                if (t.isNumber()) {
                    t.* = Value.fromNumber(t.asNumber() + @as(f64, if (op == .inc) 1 else -1));
                } else if (t.isBigInt()) {
                    t.* = Value.fromBigInt(try bigint.addI64(rt, t.asBigInt(), if (op == .inc) 1 else -1));
                } else {
                    return vm.bug("inc/dec on a non-numeric");
                }
            },

            .jump => {
                next = try cache.target(vm);
                if (inline_safepoints and next <= pc and rt.heap.collect_requested) {
                    @branchHint(.unlikely);
                    cache.syncSp(vm);
                    rt.collect();
                }
            },
            .jump_if_false, .jump_if_true => {
                const truthy = ops.toBoolean(try cache.peek(vm, 0));
                try cache.drop(vm, 1);
                if (truthy == (op == .jump_if_true)) next = try cache.target(vm);
            },
            .strict_eq_jump_if_false, .strict_ne_jump_if_false => {
                const lhs = try cache.peek(vm, 1);
                const rhs = try cache.peek(vm, 0);
                const eq = fastStrictEq(lhs, rhs);
                const cond = if (op == .strict_eq_jump_if_false) eq else !eq;
                cache.sp -= 2;
                if (!cond) next = try cache.target(vm);
            },
            .lt_jump_if_false, .le_jump_if_false, .gt_jump_if_false, .ge_jump_if_false => {
                const lhs = try cache.peek(vm, 1);
                const rhs = try cache.peek(vm, 0);
                const cond: bool = if (lhs.isNumber() and rhs.isNumber()) switch (op) {
                    .lt_jump_if_false => lhs.asNumber() < rhs.asNumber(),
                    .le_jump_if_false => lhs.asNumber() <= rhs.asNumber(),
                    .gt_jump_if_false => lhs.asNumber() > rhs.asNumber(),
                    .ge_jump_if_false => lhs.asNumber() >= rhs.asNumber(),
                    else => unreachable,
                } else blk: {
                    cache.syncSp(vm);
                    const bop: BinaryOp = switch (op) {
                        .lt_jump_if_false => .lt,
                        .le_jump_if_false => .le,
                        .gt_jump_if_false => .gt,
                        .ge_jump_if_false => .ge,
                        else => unreachable,
                    };
                    const bv = try ops.binary(rt, bop, lhs, rhs);
                    break :blk ops.toBoolean(bv);
                };
                cache.sp -= 2;
                if (!cond) next = try cache.target(vm);
            },
            .strict_eq_local_const_jif, .strict_ne_local_const_jif => {
                const s = (try cache.valueSlot(vm, cache.operand(1))) orelse return vm.bug("uninit local in local_const_jif");
                const k = cache.operand(2);
                if (k >= p.consts.len) return vm.bug("constant index out of range");
                const eq = fastStrictEq(s.asValue(), p.consts[k]);
                const cond = if (op == .strict_eq_local_const_jif) eq else !eq;
                if (!cond) next = try cache.target(vm);
            },
            .lt_local_const_jif, .le_local_const_jif => {
                const s = (try cache.valueSlot(vm, cache.operand(1))) orelse return vm.bug("uninit local in local_const_jif");
                const k = cache.operand(2);
                if (k >= p.consts.len) return vm.bug("constant index out of range");
                const lhs = s.asValue();
                const rhs = p.consts[k];
                const cond: bool = if (lhs.isNumber() and rhs.isNumber()) switch (op) {
                    .lt_local_const_jif => lhs.asNumber() < rhs.asNumber(),
                    .le_local_const_jif => lhs.asNumber() <= rhs.asNumber(),
                    else => unreachable,
                } else blk: {
                    cache.syncSp(vm);
                    const bop: BinaryOp = switch (op) {
                        .lt_local_const_jif => .lt,
                        .le_local_const_jif => .le,
                        else => unreachable,
                    };
                    const bv = try ops.binary(rt, bop, lhs, rhs);
                    break :blk ops.toBoolean(bv);
                };
                if (!cond) next = try cache.target(vm);
            },
            .get_iter => {
                const iterable = try cache.peek(vm, 0);
                cache.syncSp(vm);
                const iter = try builtins.getIterator(rt, iterable);
                vm.stack[cache.sp - 1] = Value.fromObject(iter);
            },
            .iter_next => {
                const iter_val = try cache.peek(vm, 0);
                if (!iter_val.isObject() or (iter_val.asObject().kind != .iterator and iter_val.asObject().kind != .generator)) return vm.bug("iter_next on non-iterator");
                cache.syncSp(vm);
                const next_v = try builtins.iteratorNextVal(rt, iter_val.asObject());
                vm.stack[cache.sp - 1] = next_v orelse .undefined;
                try cache.push(vm, Value.fromBool(next_v == null));
            },
            .for_in_init => {
                const obj = try cache.peek(vm, 0);
                cache.syncSp(vm);
                const iter = try builtins.forInInit(rt, obj);
                vm.stack[cache.sp - 1] = Value.fromObject(iter);
            },
            .for_in_next => {
                const iter_val = try cache.peek(vm, 0);
                if (!iter_val.isObject() or iter_val.asObject().kind != .iterator) return vm.bug("for_in_next on non-iterator");
                cache.syncSp(vm);
                const next_v = try builtins.forInNext(rt, iter_val.asObject());
                vm.stack[cache.sp - 1] = next_v orelse .undefined;
                try cache.push(vm, Value.fromBool(next_v == null));
            },
            .new_call => {
                if (inline_safepoints and rt.heap.collect_requested) {
                    @branchHint(.unlikely);
                    cache.syncSp(vm);
                    rt.collect();
                }
                const argc = cache.operand(0);
                const group = argc + 1;
                if (group > cache.sp - cache.stack_base) return vm.bug("stack underflow");
                const base = cache.sp - group;
                const args = cache.sp - argc;
                cache.syncSp(vm);
                const callee = vm.stack[base];
                if (try vm.callConstruct(base, callee, args, vm.stack[args..cache.sp], false, next)) {
                    cache.* = FrameCache.fromVm(vm, 0);
                    return;
                }
                cache.sp = base + 1;
            },
            .call, .call_method => {
                if (inline_safepoints and rt.heap.collect_requested) {
                    @branchHint(.unlikely);
                    cache.syncSp(vm);
                    rt.collect();
                }
                // Stack: [callee, args…] or [receiver, callee, args…], arguments in source
                // order. The result replaces the whole group, from `base`.
                const argc = cache.operand(0);
                const is_method = op == .call_method;
                const group = argc + @as(u32, if (is_method) 2 else 1);
                if (group > cache.sp - cache.stack_base) return vm.bug("stack underflow");
                const base = cache.sp - group;
                const args = cache.sp - argc;
                const callee_v = vm.stack[args - 1];
                if (callee_v.isClosure()) {
                    const c = callee_v.asClosure();
                    if (c.impl == .vm) {
                        const callee_proto: *const Proto = @ptrCast(@alignCast(c.impl.vm.proto));
                        const arity = callee_proto.fast_call_arity;
                        if (!build_options.stack_stress and !is_method and arity <= 2 and argc >= arity) {
                            const frames_len = vm.frames.items.len;
                            const locals_base = vm.locals_len;
                            const sp = cache.sp;
                            const max_stack = callee_proto.max_stack;
                            const new_reserved = vm.reserved + arity + max_stack;
                            const stack_end = @max(vm.frames.items[frames_len - 1].stack_end, sp + max_stack);
                            if (frames_len < vm.frame_limit and
                                frames_len < vm.frames.capacity and
                                new_reserved <= rt.limits.max_stack_slots and
                                @as(usize, locals_base) + arity <= vm.locals.len and
                                @as(usize, stack_end) <= vm.stack.len)
                            {
                                c.obj.checkLive();
                                if (arity >= 1) vm.locals[locals_base] = Slot.fromValue(vm.stack[args]);
                                if (arity == 2) vm.locals[locals_base + 1] = Slot.fromValue(vm.stack[args + 1]);
                                vm.frames.appendAssumeCapacity(.{
                                    .proto = callee_proto,
                                    .closure = c,
                                    .return_pc = next,
                                    .locals_base = locals_base,
                                    .stack_base = sp,
                                    .result_index = base,
                                    .this_opt = if (callee_proto.is_strict) OptValue.some(.undefined) else .none,
                                    .stack_end = stack_end,
                                    .args_start = args,
                                    .argc = argc,
                                    .is_construct = false,
                                    .is_super_call = false,
                                    .construct_instance = null,
                                });
                                vm.locals_len = locals_base + arity;
                                vm.reserved = new_reserved;
                                cache.* = .{
                                    .p = callee_proto,
                                    .code_ptr = callee_proto.code.ptr,
                                    .code_len = @intCast(callee_proto.code.len),
                                    .pc = 0,
                                    .sp = sp,
                                    .stack_base = sp,
                                    .stack_limit = sp + max_stack,
                                    .locals_base = locals_base,
                                };
                                return; // pc is the callee's 0
                            }
                        }
                        if (!callee_proto.is_async and !callee_proto.is_class_constructor) {
                            const locals_base = vm.locals_len;
                            vm.sp = cache.sp;
                            try vm.enterCall(c, callee_proto, base, argc, next, is_method);
                            cache.* = .{
                                .p = callee_proto,
                                .code_ptr = callee_proto.code.ptr,
                                .code_len = @intCast(callee_proto.code.len),
                                .pc = 0,
                                .sp = cache.sp,
                                .stack_base = cache.sp,
                                .stack_limit = cache.sp + callee_proto.max_stack,
                                .locals_base = locals_base,
                            };
                            return; // pc is the callee's 0
                        }
                    }
                    cache.syncSp(vm);
                    if (try vm.callClosureSlow(c, is_method, base, args, next)) {
                        cache.* = FrameCache.fromVm(vm, 0);
                        return;
                    }
                    cache.sp = base + 1;
                } else if (callee_v.isNative()) {
                    const n = callee_v.asNative();
                    if (op_profile.enabled) if (op_profile.active) |pf| pf.native(@intFromPtr(n), n.name);
                    if (is_method and argc == 1 and n == &array_builtins.array_push) {
                        if (try fastArrayPush1(rt, vm.stack[base], vm.stack[args])) |res| {
                            vm.stack[base] = res;
                            cache.sp = base + 1;
                        } else {
                            @branchHint(.cold);
                            cache.syncSp(vm);
                            try vm.callNativeSlow(n, is_method, base, args);
                            cache.sp = base + 1;
                        }
                    } else if (is_method and argc == 1 and n == &string_builtins.string_char_code_at) {
                        if (fastCharCodeAt(vm.stack[base], vm.stack[args])) |res| {
                            vm.stack[base] = res;
                            cache.sp = base + 1;
                        } else {
                            @branchHint(.cold);
                            cache.syncSp(vm);
                            try vm.callNativeSlow(n, is_method, base, args);
                            cache.sp = base + 1;
                        }
                    } else {
                        cache.syncSp(vm);
                        try vm.callNativeSlow(n, is_method, base, args);
                        cache.sp = base + 1;
                    }
                } else {
                    cache.syncSp(vm);
                    try vm.callOtherSlow(callee_v, is_method, base, args);
                    cache.sp = base + 1;
                }
            },
            .@"return" => {
                if (vm.frames.items.len < 2) {
                    // A nested call's body returned (D51): the value is the call's
                    // result, and the call ends here — no caller frame to unwind to.
                    if (vm.nested and vm.frames.items.len == 1) {
                        const ret_v = try cache.peek(vm, 0);
                        cache.syncSp(vm);
                        vm.returnNested(ret_v) catch |e| {
                            cache.pc = vm.pc;
                            return e;
                        };
                        state_out.* = .halted;
                        return;
                    }
                    return vm.bug("return in the script");
                }
                const ret_v = try cache.peek(vm, 0);
                const cur_f = vm.frame();
                if (!cur_f.is_construct) {
                    const return_pc = cur_f.return_pc;
                    const result_index = cur_f.result_index;
                    vm.frames.items.len -= 1;
                    vm.locals_len = cache.locals_base;
                    vm.reserved -= cache.p.slot_count + cache.p.max_stack;
                    vm.stack[result_index] = ret_v; // replaces the callee (and receiver); arguments and callee operands are gone
                    vm.sp = result_index + 1;
                    cache.* = FrameCache.fromVm(vm, return_pc);
                    return;
                }
                cache.syncSp(vm);
                vm.returnConstruct(ret_v) catch |e| {
                    cache.* = FrameCache.fromVm(vm, vm.pc);
                    return e;
                };
                cache.* = FrameCache.fromVm(vm, vm.pc);
                return;
            },
            .halt => {
                if (vm.frames.items.len != 1) return vm.bug("halt in a function");
                if (cache.sp != 0) return vm.bug("stack not empty at halt");
                vm.halted = true;
                state_out.* = .halted;
                return; // pc stays on `halt`
            },
            .await => {
                const v = try cache.peek(vm, 0);
                cache.sp -= 1;
                cache.syncSp(vm);
                vm.pc = pc;
                vm.awaited = v;
                state_out.* = .awaiting;
                return;
            },
            .throw => {
                const v = try cache.peek(vm, 0);
                return rt.throwValue(v);
            },
        }
        if (!inline_safepoints and next >= code_len) return vm.bug("pc outside the code");
        cache.pc = next;
    }

    // ---- cold opcodes & calls (outlined to keep `Vm.run` small and `FrameCache` in registers)

    /// Executes cold/rare opcodes out-of-line. Returns `true` if a new VM frame was entered.
    noinline fn executeCold(vm: *Vm, op: Op, pc: u32, next: u32) Error!bool {
        @branchHint(.cold);
        const rt = vm.rt;
        if (op == .get_private) {
            const f = vm.frame();
            const sp = vm.sp;
            if (sp - f.stack_base >= 2) {
                const p = f.proto;
                const name_idx = std.mem.readInt(u32, p.code[pc + 1 ..][0..4], .little);
                if (name_idx < p.name_atoms.len) {
                    if (fastGetPrivate(rt, p, pc, vm.stack[sp - 2], vm.stack[sp - 1], p.name_atoms[name_idx]).asOpt()) |r| {
                        vm.stack[sp - 2] = r;
                        vm.sp = sp - 1;
                        return false;
                    }
                }
            }
        } else if (op == .set_private) {
            const f = vm.frame();
            const sp = vm.sp;
            if (sp - f.stack_base >= 3) {
                const p = f.proto;
                const name_idx = std.mem.readInt(u32, p.code[pc + 1 ..][0..4], .little);
                if (name_idx < p.name_atoms.len) {
                    const v = vm.stack[sp - 2];
                    if (fastSetPrivate(rt, p, pc, vm.stack[sp - 3], vm.stack[sp - 1], p.name_atoms[name_idx], v)) {
                        vm.stack[sp - 3] = v;
                        vm.sp = sp - 2;
                        return false;
                    }
                }
            }
        }
        var cache = FrameCache.fromVm(vm, pc);
        const p = cache.p;
        switch (op) {
            .new_regexp => {
                const k_pat = cache.operand(0);
                const k_flags = cache.operand(1);
                if (k_pat >= p.consts.len or k_flags >= p.consts.len) return vm.bug("constant index out of range");
                const pat_val = p.consts[k_pat];
                const flags_val = p.consts[k_flags];
                if (!pat_val.isString() or !flags_val.isString()) return vm.bug("new_regexp operand is not a string");
                try cache.ensurePush(vm);
                const re = try builtins.newRegExpFromStrings(rt, pat_val.asString(), flags_val.asString());
                try cache.push(vm, re);
            },
            .get_template_obj => {
                const idx = cache.operand(0);
                if (idx >= p.templates.len) return vm.bug("template index out of range");
                const site = &p.templates[idx];
                try cache.ensurePush(vm);
                const obj = try builtins.getTemplateObjectFromConsts(rt, @intFromPtr(site), site.cooked, site.raw, p.consts);
                try freezeTemplateObject(rt, obj);
                try cache.push(vm, obj);
            },
            .get_import_meta => {
                cache.syncSp(vm);
                const mod_ptr = p.module_record orelse return vm.bug("get_import_meta outside a module");
                try cache.ensurePush(vm);
                const meta_obj = try module.getImportMeta(rt, @ptrCast(@alignCast(mod_ptr)));
                try cache.push(vm, Value.fromObject(meta_obj));
            },
            .dynamic_import => {
                cache.syncSp(vm);
                const spec_val = try cache.peek(vm, 0);
                const mod_ptr: ?*module.ModuleRecord = if (p.module_record) |mp| @ptrCast(@alignCast(mp)) else null;
                const promise_obj = try module.dynamicImport(rt, mod_ptr, spec_val, .vm);
                try cache.drop(vm, 1);
                try cache.push(vm, Value.fromObject(promise_obj));
            },
            .setup_class => {
                const has_super = cache.operand(0) != 0;
                const super_val = try cache.peek(vm, 0);
                const ctor_val = try cache.peek(vm, 1);
                const proto_obj = try builtins.setupClass(rt, ctor_val, has_super, super_val);
                try cache.drop(vm, 1);
                try cache.push(vm, Value.fromObject(proto_obj));
            },
            .define_method => {
                const method_val = try cache.peek(vm, 0);
                const target = try cache.peek(vm, 1);
                try builtins.defineClassMethod(rt, target, try vm.nameKey(cache.operand(0)), method_val);
                try cache.drop(vm, 1);
            },
            .define_elem_method => {
                cache.syncSp(vm);
                const method_val = try cache.peek(vm, 0);
                const key_val = try cache.peek(vm, 1);
                const target = try cache.peek(vm, 2);
                try builtins.defineClassMethod(rt, target, try object.key(rt, key_val), method_val);
                try cache.drop(vm, 2);
            },
            .define_accessor => {
                cache.syncSp(vm);
                const fn_val = try cache.peek(vm, 0);
                const target = try cache.peek(vm, 1);
                const flags = cache.operand(1);
                const is_setter = (flags & 1) != 0;
                const enumerable = (flags & 2) != 0;
                if (!fn_val.isClosure()) return vm.bug("define_accessor expects closure");
                if (enumerable) {
                    const k = try vm.nameKey(cache.operand(0));
                    try rt.heap.storeClosureHomeObject(@constCast(fn_val.asClosure()), target);
                    try setAccessorName(rt, fn_val, k, is_setter);
                    try object.defineAccessor(rt, target, k, fn_val, is_setter, true);
                } else {
                    try builtins.defineClassAccessor(rt, target, try vm.nameKey(cache.operand(0)), fn_val, is_setter);
                }
                try cache.drop(vm, 1);
            },
            .define_elem_accessor => {
                cache.syncSp(vm);
                const fn_val = try cache.peek(vm, 0);
                const key_val = try cache.peek(vm, 1);
                const target = try cache.peek(vm, 2);
                const flags = cache.operand(0);
                const is_setter = (flags & 1) != 0;
                const enumerable = (flags & 2) != 0;
                if (!fn_val.isClosure()) return vm.bug("define_elem_accessor expects closure");
                if (enumerable) {
                    const k = try object.key(rt, key_val);
                    try rt.heap.storeClosureHomeObject(@constCast(fn_val.asClosure()), target);
                    try setAccessorName(rt, fn_val, k, is_setter);
                    try object.defineAccessor(rt, target, k, fn_val, is_setter, true);
                } else {
                    try builtins.defineClassAccessor(rt, target, try object.key(rt, key_val), fn_val, is_setter);
                }
                try cache.drop(vm, 2);
            },
            .define_private_method => {
                const fn_val = try cache.peek(vm, 0);
                const target = try cache.peek(vm, 1);
                if (!fn_val.isClosure() or !target.isClosure()) return vm.bug("define_private_method expects closures");
                try rt.heap.storeClosureHomeObject(@constCast(fn_val.asClosure()), target);
                try rt.heap.storeClosureBrand(@constCast(fn_val.asClosure()), target);
                const name_str = (try vm.nameKey(cache.operand(0))).atom;
                try object.definePrivateMethod(rt, target, target.asClosure(), name_str, fn_val);
                try cache.drop(vm, 1);
            },
            .define_private_accessor => {
                const fn_val = try cache.peek(vm, 0);
                const target = try cache.peek(vm, 1);
                if (!fn_val.isClosure() or !target.isClosure()) return vm.bug("define_private_accessor expects closures");
                try rt.heap.storeClosureHomeObject(@constCast(fn_val.asClosure()), target);
                try rt.heap.storeClosureBrand(@constCast(fn_val.asClosure()), target);
                const name_str = (try vm.nameKey(cache.operand(0))).atom;
                const is_setter = (cache.operand(1) & 1) != 0;
                try object.definePrivateAccessor(rt, target, target.asClosure(), name_str, fn_val, is_setter);
                try cache.drop(vm, 1);
            },
            .define_public_field => {
                cache.syncSp(vm);
                const val = try cache.peek(vm, 0);
                const key_val = try cache.peek(vm, 1);
                const target = try cache.peek(vm, 2);
                const is_anon = (cache.operand(0) & 1) != 0;
                const k = try object.key(rt, key_val);
                if (is_anon) try builtins.setFunctionNameIfUnset(rt, val, k);
                try object.definePublicField(rt, target, k, val);
                try cache.drop(vm, 2);
            },
            .define_private_field => {
                const val = try cache.peek(vm, 0);
                const target = try cache.peek(vm, 1);
                const brand_val = if (target.isClosure()) target else (vm.frame().closure.?.meta.?.brand orelse return vm.bug("define_private_field without brand"));
                const name_str = (try vm.nameKey(cache.operand(0))).atom;
                try object.definePrivateField(rt, target, brand_val.asClosure(), name_str, val);
                try cache.drop(vm, 1);
            },
            .set_fn_name => {
                cache.syncSp(vm);
                const val = try cache.peek(vm, 0);
                const key_val = try cache.peek(vm, 1);
                const k = try object.key(rt, key_val);
                try builtins.setFunctionNameIfUnset(rt, val, k);
            },
            .prep_elem_ref => {
                const base = try cache.peek(vm, 1);
                if (base.isUndefined() or base.isNull()) {
                    cache.syncSp(vm);
                    try object.requireObjectCoercible(rt, base, null);
                }
                const k = try cache.peek(vm, 0);
                if (!k.isString() and !k.isSymbol()) {
                    cache.syncSp(vm);
                    (try cache.top(vm)).* = try object.toPropertyKeyValue(rt, k);
                }
            },
            .to_property_key => {
                cache.syncSp(vm);
                const pk_val = try object.toPropertyKeyValue(rt, try cache.peek(vm, 0));
                (try cache.top(vm)).* = pk_val;
            },
            .get_private => {
                cache.syncSp(vm);
                const brand_val = try cache.peek(vm, 0);
                const obj = try cache.peek(vm, 1);
                if (!brand_val.isClosure()) return vm.bug("get_private expects brand closure");
                const brand = @constCast(brand_val.asClosure());
                const atom = (try vm.nameKey(cache.operand(0))).atom;
                const r: Value = blk: {
                    if (obj.isObject()) {
                        const o = obj.asObject();
                        if (rt.heap.objectPrivateProps(o)) |pp| {
                            if (pp.getIndex(.{ .brand = brand, .name = atom })) |idx| {
                                const prop = pp.values()[idx];
                                if (!prop.is_accessor) {
                                    o.obj.checkLive();
                                    heap.checkValue(prop.value);
                                    if (idx <= std.math.maxInt(u16)) {
                                        insertPropIc(rt, p, pc, .{
                                            .atom_addr = @intFromPtr(atom),
                                            .slot = @intCast(idx),
                                            .kind = 25,
                                        });
                                    }
                                    break :blk prop.value;
                                }
                            }
                        }
                    }
                    break :blk try object.getPrivate(rt, obj, brand, atom);
                };
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = r;
            },
            .set_private => {
                cache.syncSp(vm);
                const brand_val = try cache.peek(vm, 0);
                const v = try cache.peek(vm, 1);
                const obj = try cache.peek(vm, 2);
                if (!brand_val.isClosure()) return vm.bug("set_private expects brand closure");
                const brand = @constCast(brand_val.asClosure());
                const atom = (try vm.nameKey(cache.operand(0))).atom;
                var done = false;
                if (obj.isObject()) {
                    const o = obj.asObject();
                    if (rt.heap.objectPrivateProps(o)) |pp| {
                        if (pp.getIndex(.{ .brand = brand, .name = atom })) |idx| {
                            const prop = &pp.values()[idx];
                            if (!prop.is_accessor and prop.writable) {
                                rt.heap.storePrivateSlot(o, pp, idx, v);
                                if (idx <= std.math.maxInt(u16)) {
                                    insertPropIc(rt, p, pc, .{
                                        .atom_addr = @intFromPtr(atom),
                                        .slot = @intCast(idx),
                                        .kind = 25,
                                    });
                                }
                                done = true;
                            }
                        }
                    }
                }
                if (!done) try object.setPrivate(rt, obj, brand, atom, v);
                try cache.drop(vm, 2);
                (try cache.top(vm)).* = v;
            },
            .in_private => {
                cache.syncSp(vm);
                const brand_val = try cache.peek(vm, 0);
                const rhs = try cache.peek(vm, 1);
                if (!brand_val.isClosure()) return vm.bug("in_private expects brand closure");
                const name_str = (try vm.nameKey(cache.operand(0))).atom;
                const b = try object.hasPrivate(rt, rhs, brand_val.asClosure(), name_str);
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = Value.fromBool(b);
            },
            .store_field_key => {
                const key_val = try cache.peek(vm, 0);
                const ctor_val = try cache.peek(vm, 1);
                if (!ctor_val.isClosure()) return vm.bug("store_field_key expects closure");
                try rt.heap.appendClosureFieldKey(@constCast(ctor_val.asClosure()), key_val);
                try cache.drop(vm, 1);
            },
            .add_instance_init => {
                const fn_val = try cache.peek(vm, 0);
                const ctor_val = try cache.peek(vm, 1);
                if (!ctor_val.isClosure()) return vm.bug("add_instance_init expects closure");
                const packed_op = cache.operand(1);
                const is_anon = ((packed_op >> 24) & 1) != 0;
                const kind: @FieldType(heap.InstanceInit, "kind") = @fromBackingInt(@intCast(@as(u8, @intCast((packed_op >> 16) & 0xff))));
                const key_idx: u32 = (packed_op & 0xffff) | (if (is_anon) @as(u32, 0x8000_0000) else 0);
                const name_str: ?*heap.String = if (kind == .public_field) null else (try vm.nameKey(cache.operand(0))).atom;
                if (fn_val.isClosure()) {
                    const proto_val = (ctor_val.asClosure().meta orelse return vm.bug("add_instance_init without meta")).prototype orelse return vm.bug("add_instance_init without prototype");
                    try rt.heap.storeClosureHomeObject(@constCast(fn_val.asClosure()), proto_val);
                    try rt.heap.storeClosureBrand(@constCast(fn_val.asClosure()), ctor_val);
                }
                try rt.heap.appendClosureInstanceInit(@constCast(ctor_val.asClosure()), .{
                    .kind = kind,
                    .name = name_str,
                    .key_idx = key_idx,
                    .func = fn_val,
                });
                try cache.drop(vm, 1);
            },
            .run_static_init => {
                const fn_val = try cache.peek(vm, 0);
                const ctor_val = try cache.peek(vm, 1);
                if (!fn_val.isClosure() or !ctor_val.isClosure()) return vm.bug("run_static_init expects closures");
                try rt.heap.storeClosureHomeObject(@constCast(fn_val.asClosure()), ctor_val);
                try rt.heap.storeClosureBrand(@constCast(fn_val.asClosure()), ctor_val);
                const r = try rt.callCallable(fn_val, ctor_val, &.{});
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = r;
            },
            .set_brand => {
                const fn_val = try cache.peek(vm, 0);
                const ctor_val = try cache.peek(vm, 1);
                if (!fn_val.isClosure() or !ctor_val.isClosure()) return vm.bug("set_brand expects closures");
                try rt.heap.storeClosureBrand(@constCast(fn_val.asClosure()), ctor_val);
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = fn_val;
            },
            .super_call => {
                const argc = cache.operand(0);
                const args_start = cache.sp - argc;
                const base = args_start;
                cache.syncSp(vm);
                if (try vm.callSuper(base, vm.stack[args_start..cache.sp], false, next)) return true;
                cache.sp = base + 1;
            },
            .super_call_spread, .super_call_forward => {
                const arr_val = try cache.peek(vm, 0);
                const base = cache.sp - 1;
                if (!arr_val.isObject() or arr_val.asObject().kind != .array) return vm.bug("super_call_spread expects array");
                cache.syncSp(vm);
                if (try vm.callSuper(base, arr_val.asObject().kind.array.items, true, next)) return true;
                cache.sp = base + 1;
            },
            .super_get_prop => {
                const this_val = try vm.requireThis();
                const home = vm.frame().closure.?.meta.?.home_object orelse return vm.bug("super_get_prop without home_object");
                try cache.ensurePush(vm);
                const name_idx = cache.operand(0);
                if (name_idx < p.name_atoms.len and home.isObject() and home.asObject().kind != .proxy) {
                    if (home.asObject().proto) |sb| {
                        const sb_val = Value.fromObject(sb);
                        const atom = p.name_atoms[name_idx];
                        if (fastGetProp(rt, p, pc, sb_val, atom)) |v| {
                            try cache.push(vm, v);
                            cache.syncSp(vm);
                            return false;
                        }
                        cache.syncSp(vm);
                        const r = try object.getWithReceiver(rt, sb_val, this_val, object.namedAtom(atom));
                        populateGetPropIc(rt, p, pc, sb_val, atom);
                        try cache.push(vm, r);
                        cache.syncSp(vm);
                        return false;
                    }
                }
                cache.syncSp(vm);
                const super_base = try object.getPrototypeOfValue(rt, home);
                try object.requireObjectCoercible(rt, super_base, null);
                try cache.push(vm, try object.getWithReceiver(rt, super_base, this_val, try vm.nameKey(name_idx)));
            },
            .super_get_elem => {
                cache.syncSp(vm);
                const this_val = try vm.requireThis();
                const home = vm.frame().closure.?.meta.?.home_object orelse return vm.bug("super_get_elem without home_object");
                const k = try object.key(rt, try cache.peek(vm, 0));
                const super_base = try object.getPrototypeOfValue(rt, home);
                try object.requireObjectCoercible(rt, super_base, null);
                (try cache.top(vm)).* = try object.getWithReceiver(rt, super_base, this_val, k);
            },
            .super_set_prop => {
                cache.syncSp(vm);
                const this_val = try vm.requireThis();
                const home = vm.frame().closure.?.meta.?.home_object orelse return vm.bug("super_set_prop without home_object");
                const val = try cache.peek(vm, 0);
                const super_base = try object.getPrototypeOfValue(rt, home);
                try object.requireObjectCoercible(rt, super_base, null);
                try object.setSuper(rt, home, this_val, try vm.nameKey(cache.operand(0)), val, p.is_strict);
            },
            .super_set_elem => {
                cache.syncSp(vm);
                const this_val = try vm.requireThis();
                const home = vm.frame().closure.?.meta.?.home_object orelse return vm.bug("super_set_elem without home_object");
                const val = try cache.peek(vm, 0);
                const key_val = try cache.peek(vm, 1);
                const k = try object.key(rt, key_val);
                const super_base = try object.getPrototypeOfValue(rt, home);
                try object.requireObjectCoercible(rt, super_base, null);
                try object.setSuper(rt, home, this_val, k, val, p.is_strict);
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = val;
            },
            .throw_delete_super => {
                vm.pc = pc;
                return rt.throw(.ReferenceError, &.{.{ .ascii = "Unsupported reference to 'super'" }});
            },
            .delete_prop => {
                cache.syncSp(vm);
                const r = try object.delete(rt, try cache.peek(vm, 0), try vm.nameKey(cache.operand(0)));
                if (!r and p.is_strict) return rt.throw(.TypeError, &.{.{ .ascii = "Cannot delete property" }});
                (try cache.top(vm)).* = Value.fromBool(r);
            },
            .delete_elem => {
                cache.syncSp(vm);
                const k = try object.key(rt, try cache.peek(vm, 0));
                const r = try object.delete(rt, try cache.peek(vm, 1), k);
                if (!r and p.is_strict) return rt.throw(.TypeError, &.{.{ .ascii = "Cannot delete property" }});
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = Value.fromBool(r);
            },
            .loose_eq => {
                cache.syncSp(vm);
                const r = try ops.abstractEquals(rt, try cache.peek(vm, 1), try cache.peek(vm, 0));
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = Value.fromBool(r);
            },
            .loose_ne => {
                cache.syncSp(vm);
                const r = !try ops.abstractEquals(rt, try cache.peek(vm, 1), try cache.peek(vm, 0));
                try cache.drop(vm, 1);
                (try cache.top(vm)).* = Value.fromBool(r);
            },
            .rest_array => {
                const start_idx = cache.operand(0);
                const f = vm.frame();
                const arr = try rt.heap.newArray((try builtins.realm(rt)).array_prototype);
                if (start_idx < f.argc) {
                    const args_start = f.args_start + start_idx;
                    const rest_len = f.argc - start_idx;
                    try rt.heap.appendElements(arr, vm.stack[args_start..][0..rest_len]);
                }
                try cache.push(vm, Value.fromObject(arr));
            },
            .make_arguments => {
                cache.syncSp(vm);
                const f = vm.frame();
                const arg_obj = if (p.has_mapped_arguments) blk: {
                    const map_len: usize = @min(f.argc, p.param_count);
                    var stack_cells: [16]?*Cell = undefined;
                    const cells: []?*Cell = if (map_len <= stack_cells.len)
                        stack_cells[0..map_len]
                    else
                        try rt.gpa.alloc(?*Cell, map_len);
                    defer if (map_len > stack_cells.len) rt.gpa.free(cells);
                    const locals = vm.locals[f.locals_base..];
                    for (0..map_len) |i| {
                        cells[i] = try vm.cellIn(&locals[p.param_slot + i]);
                    }
                    break :blk try builtins.newMappedArgumentsObject(
                        rt,
                        vm.stack[f.args_start..][0..f.argc],
                        Value.fromClosure(f.closure.?),
                        cells,
                    );
                } else try builtins.newArgumentsObject(rt, vm.stack[f.args_start..][0..f.argc]);
                try cache.push(vm, Value.fromObject(arg_obj));
            },
            .array_spread => {
                const arr_v = try cache.peek(vm, 1);
                const iterable = try cache.peek(vm, 0);
                if (!arr_v.isObject() or arr_v.asObject().kind != .array) return vm.bug("array_spread on non-array");
                const iter = try builtins.getIterator(rt, iterable);
                var root_buf = [_]Value{ arr_v, Value.fromObject(iter) };
                var val_roots: rt_mod.ValueRoots = .{ .values = &root_buf };
                try val_roots.register(rt);
                defer val_roots.unregister(rt);
                while (try builtins.iteratorNextVal(rt, iter)) |elem| {
                    try rt.heap.appendElement(arr_v.asObject(), elem);
                }
                try cache.drop(vm, 1);
            },
            .object_spread => {
                cache.syncSp(vm);
                const obj_v = try cache.peek(vm, 1);
                const src = try cache.peek(vm, 0);
                if (!obj_v.isObject()) return vm.bug("object_spread on non-object");
                try copyDataProperties(rt, obj_v.asObject(), src, &.{});
                try cache.drop(vm, 1);
            },
            .iter_rest => {
                const iter_val = try cache.peek(vm, 0);
                if (!iter_val.isObject() or (iter_val.asObject().kind != .iterator and iter_val.asObject().kind != .generator)) return vm.bug("iter_rest on non-iterator");
                const arr = try rt.heap.newArray((try builtins.realm(rt)).array_prototype);
                var root_buf = [_]Value{ iter_val, Value.fromObject(arr) };
                var val_roots: rt_mod.ValueRoots = .{ .values = &root_buf };
                try val_roots.register(rt);
                defer val_roots.unregister(rt);
                while (try builtins.iteratorNextVal(rt, iter_val.asObject())) |elem| {
                    try rt.heap.appendElement(arr, elem);
                }
                vm.stack[cache.sp - 1] = Value.fromObject(arr);
            },
            .require_obj => {
                const v = try cache.peek(vm, 0);
                if (v.isNullish()) {
                    vm.pc = pc;
                    return rt.throw(.TypeError, &.{ .{ .ascii = "Cannot destructure '" }, .{ .ascii = @tagName(v.tag()) }, .{ .ascii = "'" } });
                }
            },
            .object_rest => {
                cache.syncSp(vm);
                const n = cache.operand(0);
                const group = n + 1;
                if (group > cache.sp - cache.stack_base) return vm.bug("stack underflow");
                const base = cache.sp - group;
                const src = vm.stack[base];
                const excluded = try rt.gpa.alloc(object.Key, n);
                defer rt.gpa.free(excluded);
                for (vm.stack[base + 1 .. cache.sp], excluded, 0..) |kv, *dst, idx| {
                    const k = try object.key(rt, kv);
                    dst.* = k;
                    // Keep converted atom/symbol keys rooted on the VM stack across subsequent conversions.
                    vm.stack[base + 1 + idx] = switch (k) {
                        .atom => |a| Value.fromString(a),
                        .symbol => |s| Value.fromSymbol(s),
                        .index => .undefined,
                    };
                }
                const rest_obj = try rt.heap.newObject((try builtins.realm(rt)).object_prototype);
                try copyDataProperties(rt, rest_obj, src, excluded);
                vm.stack[base] = Value.fromObject(rest_obj);
                cache.sp = base + 1;
            },
            .new_call_spread => {
                cache.syncSp(vm);
                const callee = try cache.peek(vm, 1);
                const args_v = try cache.peek(vm, 0);
                if (!args_v.isObject() or args_v.asObject().kind != .array) return vm.bug("new_call_spread args not array");
                const base = cache.sp - 2;
                if (try vm.callConstruct(base, callee, 0, args_v.asObject().kind.array.items, true, next)) return true;
                cache.sp = base + 1;
            },
            .call_spread, .call_method_spread => {
                cache.syncSp(vm);
                const is_method = op == .call_method_spread;
                const group: u32 = if (is_method) 3 else 2;
                if (group > cache.sp - cache.stack_base) return vm.bug("stack underflow");
                const base = cache.sp - group;
                const receiver: ?Value = if (is_method) vm.stack[base] else null;
                const callee = vm.stack[cache.sp - 2];
                const args_v = vm.stack[cache.sp - 1];
                if (!args_v.isObject() or args_v.asObject().kind != .array) return vm.bug("call_spread args not array");
                const args_slice = args_v.asObject().kind.array.items;
                switch (callee.unpack()) {
                    .native => |n| {
                        const this_obj: ?Value = if (receiver) |r| (if (r.isObjectLike()) r else null) else null;
                        const result = (if (n.host) |h| blk: {
                            vm.syncChainDepth();
                            break :blk h.call(rt, h.ctx, this_obj, args_slice);
                        } else n.call(rt, receiver orelse .undefined, args_slice)) catch |e| {
                            if (e != error.Internal and rt.exec_ctx.active and rt.exec_ctx.budget_fault != null)
                                return rt.limit(.steps);
                            return e;
                        };
                        if (rt.exec_ctx.active and rt.exec_ctx.budget_fault != null)
                            return rt.limit(.steps);
                        vm.stack[base] = result;
                        cache.sp = base + 1;
                    },
                    .closure => |c| switch (c.impl) {
                        .promise_cap => |cap| {
                            vm.stack[base] = try builtins.callPromiseCapability(rt, cap.promise, cap.is_reject, args_slice);
                            cache.sp = base + 1;
                        },
                        .native_closure => |nc| {
                            const f: *const fn (*Runtime, *heap.Object, []const Value) Error!Value = @ptrCast(@alignCast(nc.func));
                            vm.stack[base] = try f(rt, nc.env, args_slice);
                            cache.sp = base + 1;
                        },
                        .bound => |b| {
                            if (try vm.callBound(b, base, args_slice, next)) return true;
                            cache.sp = base + 1;
                        },
                        .vm => |v_impl| {
                            const callee_proto: *const Proto = @ptrCast(@alignCast(v_impl.proto));
                            if (callee_proto.is_async) {
                                vm.stack[base] = try vm.startAsyncFromVm(c, receiver, args_slice);
                                cache.sp = base + 1;
                            } else {
                                try vm.enterSlice(c, base, args_slice, next, receiver, false, false, null, .undefined);
                                return true;
                            }
                        },
                        .tree => return vm.bug("a non-VM closure in the VM"),
                    },
                    .object => |o| {
                        if (o.builtin == .function_prototype) {
                            vm.stack[base] = .undefined;
                            cache.sp = base + 1;
                        } else if (o.kind == .proxy and o.kind.proxy.is_callable) {
                            vm.stack[base] = try builtins.callProxy(rt, o, receiver orelse .undefined, args_slice);
                            cache.sp = base + 1;
                        } else {
                            return rt.throw(.TypeError, &.{.{ .ascii = "value is not a function" }});
                        }
                    },
                    else => return rt.throw(.TypeError, &.{.{ .ascii = "value is not a function" }}),
                }
            },
            .generator_start, .yield => {
                // Suspends with `pc` on the instruction; the resume steps past it (D67).
                var v: Value = .undefined;
                if (op == .yield) {
                    v = try cache.peek(vm, 0);
                    try cache.drop(vm, 1);
                }
                cache.syncSp(vm);
                vm.pc = pc;
                vm.awaited = v;
                vm.yield_raw = op == .yield and cache.operand(0) != 0;
                vm.yielding = true;
                return true;
            },
            .yield_star_step => {
                const iter_val = try cache.peek(vm, 2);
                const mode_val = try cache.peek(vm, 0);
                if (!iter_val.isObject() or (iter_val.asObject().kind != .iterator and iter_val.asObject().kind != .generator) or !mode_val.isNumber()) return vm.bug("yield_star_step operands");
                const mode: coroutine.ResumeMode = switch (@as(u32, @intFromFloat(mode_val.asNumber()))) {
                    0 => .next,
                    1 => .throw,
                    else => .@"return",
                };
                const r = try builtins.yieldStarStep(rt, iter_val.asObject(), try cache.peek(vm, 1), mode);
                try cache.drop(vm, 3);
                try cache.push(vm, r.value);
                try cache.push(vm, Value.fromNumber(@floatFromInt(@backingInt(r.kind))));
            },
            .get_async_iter => {
                const rec = try builtins.getAsyncIterator(rt, try cache.peek(vm, 0));
                vm.stack[cache.sp - 1] = Value.fromObject(rec);
            },
            .async_iter_next => {
                const rec = try cache.peek(vm, 0);
                if (!rec.isObject() or rec.asObject().kind != .iterator) return vm.bug("async_iter_next on a non-iterator");
                vm.stack[cache.sp - 1] = try builtins.asyncIterNext(rt, rec.asObject());
            },
            .async_iter_result => {
                const v = try builtins.asyncIterValue(rt, try cache.peek(vm, 0));
                vm.stack[cache.sp - 1] = v orelse .undefined;
                try cache.push(vm, Value.fromBool(v == null));
            },
            .async_iter_close, .async_iter_close_throw => {
                const rec = try cache.peek(vm, 0);
                var res: ?Value = null;
                if (!rec.isUndefined()) {
                    if (!rec.isObject() or rec.asObject().kind != .iterator) return vm.bug("async_iter_close on a non-iterator");
                    res = try builtins.asyncIterCloseStart(rt, rec.asObject(), op == .async_iter_close_throw);
                }
                vm.stack[cache.sp - 1] = res orelse .undefined;
                try cache.push(vm, Value.fromBool(res != null));
            },
            .async_iter_close_check => {
                try builtins.asyncIterCloseCheck(rt, try cache.peek(vm, 0));
                try cache.drop(vm, 1);
            },
            .define_global_var => {
                try builtins.defineGlobalVar(rt, try vm.name(cache.operand(0)));
            },
            .async_yield_star_call => {
                const rec = try cache.peek(vm, 2);
                const mode_val = try cache.peek(vm, 0);
                if (!rec.isObject() or rec.asObject().kind != .iterator or !mode_val.isNumber()) return vm.bug("async_yield_star_call operands");
                const mode: coroutine.ResumeMode = switch (@as(u32, @intFromFloat(mode_val.asNumber()))) {
                    0 => .next,
                    1 => .throw,
                    else => .@"return",
                };
                const r = try builtins.asyncYieldStarCall(rt, rec.asObject(), try cache.peek(vm, 1), mode);
                try cache.drop(vm, 3);
                try cache.push(vm, Value.fromNumber(@floatFromInt(@backingInt(r.kind))));
                try cache.push(vm, r.value);
            },
            .async_yield_star_result => {
                const kind_val = try cache.peek(vm, 1);
                if (!kind_val.isNumber() or !(kind_val.asNumber() >= 0 and kind_val.asNumber() <= 3)) return vm.bug("async_yield_star_result operands");
                const kind: @FieldType(builtins.AsyncYieldStar, "kind") = @fromBackingInt(@intCast(@as(u8, @intFromFloat(kind_val.asNumber()))));
                const r = try builtins.asyncYieldStarResult(rt, kind, try cache.peek(vm, 0));
                vm.stack[cache.sp - 2] = r.value;
                vm.stack[cache.sp - 1] = Value.fromNumber(@floatFromInt(@backingInt(r.kind)));
            },
            .iter_close, .iter_close_throw => {
                const iter_val = try cache.peek(vm, 0);
                if (!iter_val.isUndefined()) {
                    if (!iter_val.isObject() or (iter_val.asObject().kind != .iterator and iter_val.asObject().kind != .generator)) return vm.bug("iter_close on non-iterator");
                    try builtins.iteratorClose(rt, iter_val.asObject(), op == .iter_close_throw);
                }
                try cache.drop(vm, 1);
            },
            else => unreachable,
        }
        cache.syncSp(vm);
        return false;
    }

    // Keep FrameCache out of non-inlined helpers so LLVM keeps `cache` in registers (e2b1fd2).
    noinline fn callClosureSlow(vm: *Vm, c: *const Closure, is_method: bool, base: u32, args: u32, next: u32) Error!bool {
        @branchHint(.cold);
        const rt = vm.rt;
        const receiver: ?Value = if (is_method) vm.stack[base] else null;
        switch (c.impl) {
            .promise_cap => |cap| {
                vm.stack[base] = try builtins.callPromiseCapability(rt, cap.promise, cap.is_reject, vm.stack[args..vm.sp]);
                return false;
            },
            .native_closure => |nc| {
                const f: *const fn (*Runtime, *heap.Object, []const Value) Error!Value = @ptrCast(@alignCast(nc.func));
                vm.stack[base] = try f(rt, nc.env, vm.stack[args..vm.sp]);
                return false;
            },
            .bound => |b| return vm.callBound(b, base, vm.stack[args..vm.sp], next),
            .vm => |v_impl| {
                const callee_proto: *const Proto = @ptrCast(@alignCast(v_impl.proto));
                if (callee_proto.is_async) {
                    vm.stack[base] = try vm.startAsyncFromVm(c, receiver, vm.stack[args..vm.sp]);
                    return false;
                }
                if (callee_proto.is_class_constructor) {
                    return rt.throw(.TypeError, &.{.{ .ascii = "Class constructor cannot be invoked without 'new'" }});
                }
                unreachable;
            },
            .tree => return vm.bug("a non-VM closure in the VM"),
        }
    }

    noinline fn callNativeSlow(vm: *Vm, n: *const Native, is_method: bool, base: u32, args: u32) Error!void {
        const rt = vm.rt;
        // A built-in native *borrows* the argument slice: valid only during the call; it
        // cannot call back into JS, so the stack cannot move under it. A host native
        // (D53) receives temporary handles owned by its native-call record. If either
        // fails, nothing has been popped: the stack is still a valid pre-call state (D35).
        const receiver: ?Value = if (is_method) vm.stack[base] else null;
        const this_obj: ?Value = if (receiver) |r| (if (r.isObjectLike()) r else null) else null;
        const result = (if (n.host) |h| blk: {
            vm.syncChainDepth();
            break :blk h.call(rt, h.ctx, this_obj, vm.stack[args..vm.sp]);
        } else n.call(rt, receiver orelse .undefined, vm.stack[args..vm.sp])) catch |e| {
            if (e != error.Internal and rt.exec_ctx.active and rt.exec_ctx.budget_fault != null)
                return rt.limit(.steps);
            return e;
        };
        if (rt.exec_ctx.active and rt.exec_ctx.budget_fault != null)
            return rt.limit(.steps);
        vm.stack[base] = result;
    }

    noinline fn callOtherSlow(vm: *Vm, callee_v: Value, is_method: bool, base: u32, args: u32) Error!void {
        @branchHint(.cold);
        const rt = vm.rt;
        if (callee_v.isObject()) {
            const o = callee_v.asObject();
            if (o.builtin == .function_prototype) {
                vm.stack[base] = .undefined;
                return;
            }
            if (o.kind == .proxy and o.kind.proxy.is_callable) {
                const receiver: Value = if (is_method) vm.stack[base] else .undefined;
                vm.stack[base] = try builtins.callProxy(rt, o, receiver, vm.stack[args..vm.sp]);
                return;
            }
        }
        return rt.throw(.TypeError, &.{.{ .ascii = "value is not a function" }});
    }

    noinline fn callBound(vm: *Vm, b: *const heap.BoundClosure, base: u32, call_args: []const Value, next: u32) Error!bool {
        const rt = vm.rt;
        const combined = try rt.gpa.alloc(Value, b.bound_args.len + call_args.len);
        defer rt.gpa.free(combined);
        @memcpy(combined[0..b.bound_args.len], b.bound_args);
        @memcpy(combined[b.bound_args.len..], call_args);

        switch (b.target.unpack()) {
            .native => |n| {
                const this_obj: ?Value = if (b.bound_this.isObjectLike()) b.bound_this else null;
                const result = (if (n.host) |h| blk: {
                    vm.syncChainDepth();
                    break :blk h.call(rt, h.ctx, this_obj, combined);
                } else n.call(rt, b.bound_this, combined)) catch |e| {
                    if (e != error.Internal and rt.exec_ctx.active and rt.exec_ctx.budget_fault != null)
                        return rt.limit(.steps);
                    return e;
                };
                if (rt.exec_ctx.active and rt.exec_ctx.budget_fault != null)
                    return rt.limit(.steps);
                vm.stack[base] = result;
                return false;
            },
            .closure => |tc| switch (tc.impl) {
                .promise_cap => |cap| {
                    vm.stack[base] = try builtins.callPromiseCapability(rt, cap.promise, cap.is_reject, combined);
                    return false;
                },
                .native_closure => |nc| {
                    const f: *const fn (*Runtime, *heap.Object, []const Value) Error!Value = @ptrCast(@alignCast(nc.func));
                    vm.stack[base] = try f(rt, nc.env, combined);
                    return false;
                },
                .vm => |v_impl| {
                    const callee_proto: *const Proto = @ptrCast(@alignCast(v_impl.proto));
                    if (callee_proto.is_async) {
                        vm.stack[base] = try vm.startAsyncFromVm(tc, b.bound_this, combined);
                        return false;
                    }
                    try vm.enterSlice(tc, base, combined, next, b.bound_this, false, false, null, .undefined);
                    return true;
                },
                .tree, .bound => return vm.bug("invalid bound target in the VM"),
            },
            .object => |o| {
                if (o.builtin == .function_prototype) {
                    vm.stack[base] = .undefined;
                    return false;
                }
                if (o.kind != .proxy or !o.kind.proxy.is_callable) return rt.throw(.TypeError, &.{.{ .ascii = "value is not a function" }});
                vm.stack[base] = try builtins.callProxy(rt, o, b.bound_this, combined);
                return false;
            },
            else => return rt.throw(.TypeError, &.{.{ .ascii = "value is not a function" }}),
        }
    }

    noinline fn callConstruct(vm: *Vm, base: u32, callee: Value, args_start: u32, args_slice: []const Value, is_spread: bool, next: u32) Error!bool {
        const rt = vm.rt;
        var target = callee;
        var new_target = callee;
        var combined: []Value = &.{};
        defer if (combined.len > 0) rt.gpa.free(combined);

        if (callee.isClosure() and callee.asClosure().impl == .bound) {
            const b = callee.asClosure().impl.bound;
            target = b.target;
            new_target = b.target;
            if (b.bound_args.len > 0) {
                combined = try rt.gpa.alloc(Value, b.bound_args.len + args_slice.len);
                @memcpy(combined[0..b.bound_args.len], b.bound_args);
                @memcpy(combined[b.bound_args.len..], args_slice);
            }
        }
        const effective_args = if (combined.len > 0) combined else args_slice;
        if (!builtins.isConstructor(target)) {
            return rt.throw(.TypeError, &.{.{ .ascii = "value is not a constructor" }});
        }
        if (target.isObject()) {
            vm.stack[base] = try builtins.callProxyConstruct(rt, target.asObject(), effective_args, new_target);
            return false;
        }
        if (target.isNative()) {
            const result = try builtins.construct(rt, target, effective_args);
            vm.stack[base] = result;
            return false;
        }
        const tc = target.asClosure();
        const tc_proto: *const Proto = switch (tc.impl) {
            .vm => |v| @ptrCast(@alignCast(v.proto)),
            else => return vm.bug("a non-VM closure in the VM"),
        };
        const instance_proto: *heap.Object = if (tc.meta) |m| blk: {
            if (m.props.count() == 0) {
                if (m.prototype) |pv| {
                    if (pv.isObject()) break :blk pv.asObject();
                }
            }
            const proto_val = try object.get(rt, target, try builtins.prototypeKey(rt));
            const r = try builtins.realm(rt);
            break :blk if (proto_val.isObject()) proto_val.asObject() else r.object_prototype;
        } else blk: {
            const proto_val = try object.get(rt, target, try builtins.prototypeKey(rt));
            const r = try builtins.realm(rt);
            break :blk if (proto_val.isObject()) proto_val.asObject() else r.object_prototype;
        };
        const instance = try rt.heap.newObject(instance_proto);
        const init_this: ?Value = if (tc_proto.has_super_ctor) null else Value.fromObject(instance);
        if (!is_spread and combined.len == 0) {
            try vm.enter(tc, base, args_start, @intCast(args_slice.len), next, init_this, true, false, instance, new_target);
        } else {
            try vm.enterSlice(tc, base, effective_args, next, init_this, true, false, instance, new_target);
        }
        return true;
    }

    inline fn requireThis(vm: *Vm) Error!Value {
        const f = vm.frame();
        if (f.thisVal()) |t| return t;
        return vm.requireThisSlow();
    }

    noinline fn requireThisSlow(vm: *Vm) Error!Value {
        const f = vm.frame();
        if (f.proto.lexical_this_capture) |lc| {
            return (try vm.capture(lc)).value orelse vm.rt.throw(.ReferenceError, &.{.{ .ascii = "Must call super constructor in derived class before accessing 'this' or returning from derived constructor" }});
        }
        if (f.proto.has_super_ctor) {
            return vm.rt.throw(.ReferenceError, &.{.{ .ascii = "Must call super constructor in derived class before accessing 'this' or returning from derived constructor" }});
        }
        return if (f.proto.is_module) .undefined else Value.fromObject((try builtins.realm(vm.rt)).global_object);
    }

    noinline fn callSuper(vm: *Vm, base: u32, args_slice: []const Value, is_spread: bool, next: u32) Error!bool {
        const rt = vm.rt;
        const f = vm.frame();
        const cur_closure = f.closure orelse return vm.bug("super() without closure");
        var target = try object.getPrototypeOfValue(rt, Value.fromClosure(cur_closure));
        var combined: []Value = &.{};
        defer if (combined.len > 0) rt.gpa.free(combined);

        if (target.isClosure() and target.asClosure().impl == .bound) {
            const b = target.asClosure().impl.bound;
            target = b.target;
            if (b.bound_args.len > 0) {
                combined = try rt.gpa.alloc(Value, b.bound_args.len + args_slice.len);
                @memcpy(combined[0..b.bound_args.len], b.bound_args);
                @memcpy(combined[b.bound_args.len..], args_slice);
            }
        }
        const effective_args = if (combined.len > 0) combined else args_slice;
        if (!builtins.isConstructor(target)) {
            return rt.throw(.TypeError, &.{.{ .ascii = "Super constructor is not a constructor" }});
        }
        const inst = f.construct_instance orelse return vm.bug("super() without construct_instance");
        const caller_f = vm.frame();
        const super_new_target: Value = if (caller_f.proto.new_target_slot) |nts| blk: {
            const slot = vm.locals[caller_f.locals_base + nts];
            break :blk if (slot.isCell())
                slot.asCell().value orelse return vm.bug("uninitialized new.target cell")
            else if (!slot.isUninit())
                slot.asValue()
            else
                return vm.bug("uninitialized new.target slot");
        } else Value.fromClosure(cur_closure);
        if (target.isObject()) {
            const res = try builtins.callProxyConstruct(rt, target.asObject(), effective_args, super_new_target);
            const caller = &vm.frames.items[vm.frames.items.len - 1];
            if (!caller.this_opt.isNone()) {
                return rt.throw(.ReferenceError, &.{.{ .ascii = "Super constructor may only be called once" }});
            }
            caller.this_opt = OptValue.some(res);
            if (caller.proto.this_slot) |ts| {
                rt.heap.storeCell(vm.locals[caller.locals_base + ts].asCell(), res);
            }
            vm.stack[base] = res;
            vm.sp = base + 1;
            try builtins.runInstanceInits(rt, @constCast(cur_closure), res);
            return false;
        }
        if (target.isNative()) {
            const is_default_proto = target.asNative() == &builtins.object_global or target.asNative() == &builtins.iterator_global;
            const res = if (is_default_proto)
                Value.fromObject(inst)
            else
                try builtins.construct(rt, target, effective_args);
            const caller = &vm.frames.items[vm.frames.items.len - 1];
            if (!caller.this_opt.isNone()) {
                return rt.throw(.ReferenceError, &.{.{ .ascii = "Super constructor may only be called once" }});
            }
            if (!is_default_proto and res.isObject()) {
                rt.heap.storeObjectProto(res.asObject(), inst.proto);
            }
            caller.this_opt = OptValue.some(res);
            if (caller.proto.this_slot) |ts| {
                rt.heap.storeCell(vm.locals[caller.locals_base + ts].asCell(), res);
            }
            vm.stack[base] = res;
            vm.sp = base + 1;
            try builtins.runInstanceInits(rt, @constCast(cur_closure), res);
            return false;
        }
        const tc = target.asClosure();
        const tc_proto: *const Proto = switch (tc.impl) {
            .vm => |v| @ptrCast(@alignCast(v.proto)),
            else => return vm.bug("a non-VM closure in the VM"),
        };
        const child_this: ?Value = if (tc_proto.has_super_ctor) null else Value.fromObject(inst);
        if (!is_spread and combined.len == 0) {
            try vm.enter(tc, base, base, @intCast(args_slice.len), next, child_this, true, true, inst, super_new_target);
        } else {
            try vm.enterSlice(tc, base, effective_args, next, child_this, true, true, inst, super_new_target);
        }
        return true;
    }

    /// Outlined return path for nested call frames (keeps `.@"return"` tiny in `runLoop`).
    noinline fn returnNested(vm: *Vm, ret_v: Value) Error!void {
        @branchHint(.cold);
        const rt = vm.rt;
        const f = vm.frame();
        if (f.is_construct and f.proto.has_super_ctor) {
            vm.pc = @intCast(f.proto.code.len);
            vm.nested_result = if (ret_v.isObjectLike())
                ret_v
            else if (ret_v.isUndefined())
                f.thisVal() orelse return rt.throw(.ReferenceError, &.{.{ .ascii = "Must call super constructor in derived class before accessing 'this' or returning from derived constructor" }})
            else
                return rt.throw(.TypeError, &.{.{ .ascii = "Derived constructors may only return object or undefined" }});
        } else {
            vm.nested_result = if (f.is_construct and !ret_v.isObjectLike()) f.thisVal().? else ret_v;
        }
        vm.halted = true;
    }

    /// Outlined return path for constructor / `super()` frames (keeps `.@"return"` tiny in `runLoop`,
    /// without taking `*FrameCache` so LLVM keeps `FrameCache` promoted to registers).
    noinline fn returnConstruct(vm: *Vm, ret_v: Value) Error!void {
        @branchHint(.cold);
        const rt = vm.rt;
        const f = vm.frames.pop().?;
        vm.locals_len = f.locals_base;
        vm.reserved -= f.proto.slot_count + f.proto.max_stack;
        vm.sp = f.result_index;
        vm.pc = f.return_pc - 1;
        const v: Value = if (f.proto.has_super_ctor) blk: {
            if (ret_v.isObjectLike()) break :blk ret_v;
            if (ret_v.isUndefined()) {
                break :blk f.thisVal() orelse return rt.throw(.ReferenceError, &.{.{ .ascii = "Must call super constructor in derived class before accessing 'this' or returning from derived constructor" }});
            }
            return rt.throw(.TypeError, &.{.{ .ascii = "Derived constructors may only return object or undefined" }});
        } else if (!ret_v.isObjectLike())
            Value.fromObject(f.construct_instance.?)
        else
            ret_v;
        if (f.is_super_call) {
            const caller = &vm.frames.items[vm.frames.items.len - 1];
            if (!caller.this_opt.isNone()) {
                return rt.throw(.ReferenceError, &.{.{ .ascii = "Super constructor may only be called once" }});
            }
            caller.this_opt = OptValue.some(v);
            if (caller.proto.this_slot) |ts| {
                rt.heap.storeCell(vm.locals[caller.locals_base + ts].asCell(), v);
            }
        }
        vm.stack[f.result_index] = v;
        vm.sp = f.result_index + 1;
        if (f.is_super_call) {
            if (vm.frames.items[vm.frames.items.len - 1].closure) |dc| {
                try builtins.runInstanceInits(rt, @constCast(dc), v);
            }
        }
        vm.pc = f.return_pc;
    }

    noinline fn coerceThisSlow(vm: *Vm, t: Value) Error!Value {
        @branchHint(.cold);
        return (try builtins.coerceThis(vm.rt, t, false)).?;
    }

    /// Fast-path frame entry for normal (non-construct, non-async) JS→JS calls (D86).
    /// Out-of-line with register args (no FrameCache pointer, no sret) so `runLoop` keeps `cache` in registers.
    noinline fn enterCall(vm: *Vm, c: *const Closure, callee: *const Proto, base: u32, argc: u32, return_pc: u32, is_method: bool) Error!void {
        c.obj.checkLive();
        const args = vm.sp - argc;
        const effective_this: OptValue = if (callee.is_arrow)
            (if (c.meta) |m| OptValue.from(m.lexical_this) else .none)
        else if (!is_method)
            (if (callee.is_strict) OptValue.some(.undefined) else .none)
        else blk: {
            const t = vm.stack[base];
            if (callee.is_strict or t.isObjectLike()) break :blk OptValue.some(t);
            if (t.isNullish()) break :blk .none;
            break :blk OptValue.some(try vm.coerceThisSlow(t));
        };
        if (vm.frames.items.len >= vm.frame_limit) return vm.rt.limit(.call_depth);
        const slot_count = callee.slot_count;
        const max_stack = callee.max_stack;
        if (vm.reserved + slot_count + max_stack > vm.rt.limits.max_stack_slots) return vm.rt.limit(.stack_slots);
        if (vm.frames.items.len == vm.frames.capacity) try vm.growFrames();
        const locals_base = vm.locals_len;
        const need_locals = @as(usize, locals_base) + slot_count;
        const stack_end = @max(vm.frame().stack_end, vm.sp + max_stack);
        if (build_options.stack_stress or need_locals > vm.locals.len or @as(usize, stack_end) > vm.stack.len) {
            try vm.reserve(callee);
        }
        const dst = vm.locals[locals_base..][0..slot_count];
        const pc_n = callee.param_count;
        if (callee.param_slot == 0 and argc >= pc_n) {
            for (dst[0..pc_n], vm.stack[args..][0..pc_n]) |*s, arg| s.* = Slot.fromValue(arg);
            if (pc_n < slot_count) {
                for (dst[pc_n..]) |*s| s.* = .uninit;
            }
        } else {
            vm.initLocalsSlow(locals_base, callee, vm.stack[args..][0..argc]);
        }
        if (callee.new_target_slot) |nts| dst[nts] = Slot.fromValue(.undefined);
        vm.frames.appendAssumeCapacity(.{
            .proto = callee,
            .closure = c,
            .return_pc = return_pc,
            .locals_base = locals_base,
            .stack_base = vm.sp,
            .result_index = base,
            .this_opt = effective_this,
            .stack_end = stack_end,
            .args_start = args,
            .argc = argc,
            .is_construct = false,
            .is_super_call = false,
            .construct_instance = null,
        });
        vm.locals_len = locals_base + slot_count;
        vm.reserved += slot_count + max_stack;
    }

    /// Enters closure `c`: its `argc` arguments start at `stack[args]`, and the result will
    /// replace everything from `stack[base]`. Transactional: everything that can fail
    /// happens before anything is committed.
    fn enter(vm: *Vm, c: *const Closure, base: u32, args: u32, argc: u32, return_pc: u32, this: ?Value, is_construct: bool, is_super_call: bool, construct_instance: ?*heap.Object, new_target: Value) Error!void {
        c.obj.checkLive();
        const v = switch (c.impl) {
            .vm => |v| v,
            .tree, .promise_cap, .native_closure, .bound => return vm.bug("a non-VM closure in the VM"),
        };
        const callee: *const Proto = @ptrCast(@alignCast(v.proto));
        if (!is_construct and callee.is_class_constructor) {
            return vm.rt.throw(.TypeError, &.{.{ .ascii = "Class constructor cannot be invoked without 'new'" }});
        }
        const effective_this: ?Value = if (callee.is_arrow) (if (c.meta) |m| m.lexical_this else null) else if (is_construct) this else try builtins.coerceThis(vm.rt, this, callee.is_strict);
        const limits = vm.rt.limits;
        // 1. limits — a chained VM checks the chain's shared depth (D51 #2: every VM's
        // frames plus every native record, one `max_call_depth` across the chain); a
        // chain-less VM (the CLI) checks its own frames.
        if (vm.frames.items.len >= vm.frame_limit) return vm.rt.limit(.call_depth);
        if (vm.reserved + callee.slot_count + callee.max_stack > limits.max_stack_slots) return vm.rt.limit(.stack_slots);
        // 2. capacity (may move the stacks: fine, everything is an index)
        if (vm.frames.items.len == vm.frames.capacity) try vm.growFrames();
        const need_locals = @as(usize, vm.locals_len) + callee.slot_count;
        const stack_end = vm.stackEnd(callee);
        if (build_options.stack_stress or need_locals > vm.locals.len or @as(usize, stack_end) > vm.stack.len) {
            try vm.reserve(callee);
        }
        // 3. the callee's locals, above locals_len (not live yet, so nothing visible changes)
        vm.initLocals(callee, vm.stack[args..][0..argc]);
        if (callee.new_target_slot) |nts| vm.locals[vm.locals_len + nts] = Slot.fromValue(new_target);
        // 4. commit
        vm.frames.appendAssumeCapacity(.{
            .proto = callee,
            .closure = c,
            .return_pc = return_pc,
            .locals_base = vm.locals_len,
            .stack_base = vm.sp,
            .result_index = base,
            .this_opt = OptValue.from(effective_this),
            .stack_end = stack_end,
            .args_start = args,
            .argc = argc,
            .is_construct = is_construct,
            .is_super_call = is_super_call,
            .construct_instance = construct_instance,
        });
        vm.locals_len += callee.slot_count;
        vm.reserved += callee.slot_count + callee.max_stack;
        vm.pc = 0;
        if (is_construct and !callee.has_super_ctor) {
            try builtins.runInstanceInits(vm.rt, @constCast(c), Value.fromObject(construct_instance.?));
        }
    }

    fn enterSlice(vm: *Vm, c: *const Closure, base: u32, args_slice: []const Value, return_pc: u32, this: ?Value, is_construct: bool, is_super_call: bool, construct_instance: ?*heap.Object, new_target: Value) Error!void {
        c.obj.checkLive();
        const v = switch (c.impl) {
            .vm => |v| v,
            .tree, .promise_cap, .native_closure, .bound => return vm.bug("a non-VM closure in the VM"),
        };
        const callee: *const Proto = @ptrCast(@alignCast(v.proto));
        if (!is_construct and callee.is_class_constructor) {
            return vm.rt.throw(.TypeError, &.{.{ .ascii = "Class constructor cannot be invoked without 'new'" }});
        }
        const effective_this: ?Value = if (callee.is_arrow) (if (c.meta) |m| m.lexical_this else null) else if (is_construct) this else try builtins.coerceThis(vm.rt, this, callee.is_strict);
        const limits = vm.rt.limits;
        if (vm.frames.items.len >= vm.frame_limit) return vm.rt.limit(.call_depth);
        const argc: u32 = @intCast(args_slice.len);
        if (vm.reserved + callee.slot_count + callee.max_stack > limits.max_stack_slots) return vm.rt.limit(.stack_slots);
        if (vm.frames.items.len == vm.frames.capacity) try vm.growFrames();
        const need_locals = @as(usize, vm.locals_len) + callee.slot_count;
        const need_stack: usize = vm.stackEndWithExtra(callee, argc);
        if (build_options.stack_stress or need_locals > vm.locals.len or need_stack > vm.stack.len) {
            try vm.reserveWithExtra(callee, argc);
        }
        const args_start = vm.sp;
        if (argc > 0) @memcpy(vm.stack[args_start..][0..argc], args_slice);
        vm.sp = args_start + argc;
        vm.initLocals(callee, vm.stack[args_start..][0..argc]);
        if (callee.new_target_slot) |nts| vm.locals[vm.locals_len + nts] = Slot.fromValue(new_target);
        vm.frames.appendAssumeCapacity(.{
            .proto = callee,
            .closure = c,
            .return_pc = return_pc,
            .locals_base = vm.locals_len,
            .stack_base = vm.sp,
            .result_index = base,
            .this_opt = OptValue.from(effective_this),
            .stack_end = vm.stackEnd(callee),
            .args_start = args_start,
            .argc = argc,
            .is_construct = is_construct,
            .is_super_call = is_super_call,
            .construct_instance = construct_instance,
        });
        vm.locals_len += callee.slot_count;
        vm.reserved += callee.slot_count + callee.max_stack;
        vm.pc = 0;
        if (is_construct and !callee.has_super_ctor) {
            try builtins.runInstanceInits(vm.rt, @constCast(c), Value.fromObject(construct_instance.?));
        }
    }

    noinline fn growFrames(vm: *Vm) Error!void {
        @branchHint(.cold);
        try vm.frames.ensureUnusedCapacity(vm.rt.gpa, 1);
    }

    /// Makes room for a frame of `p` above the current locals and operands. Grows
    /// geometrically; on failure the old stacks are untouched. With -Dstack-stress, moves
    /// both stacks to fresh allocations every time, so stale indices or slices would
    /// show up at once.
    noinline fn reserve(vm: *Vm, p: *const Proto) Error!void {
        return vm.reserveWithExtra(p, 0);
    }

    noinline fn reserveWithExtra(vm: *Vm, p: *const Proto, extra_stack: u32) Error!void {
        @branchHint(.cold);
        const gpa = vm.rt.gpa;
        const need_locals = @as(usize, vm.locals_len) + p.slot_count;
        const need_stack: usize = vm.stackEndWithExtra(p, extra_stack);
        if (build_options.stack_stress) {
            const locals = try gpa.alloc(Slot, need_locals);
            errdefer gpa.free(locals);
            const stack = try gpa.alloc(Value, need_stack);
            @memcpy(locals[0..vm.locals_len], vm.locals[0..vm.locals_len]);
            @memcpy(stack[0..vm.sp], vm.stack[0..vm.sp]);
            gpa.free(vm.locals);
            gpa.free(vm.stack);
            vm.locals = locals;
            vm.stack = stack;
            return;
        }
        if (need_locals > vm.locals.len) vm.locals = try gpa.realloc(vm.locals, @max(need_locals, vm.locals.len * 2));
        if (need_stack > vm.stack.len) vm.stack = try gpa.realloc(vm.stack, @max(need_stack, vm.stack.len * 2));
    }

    /// Operand stack size needed with a frame of `p` on top: its region, and the regions
    /// of every frame below it (found by the stress mode, whose exact-size copies would
    /// otherwise drop the caller's unused reservation).
    fn stackEnd(vm: *const Vm, p: *const Proto) u32 {
        return vm.stackEndWithExtra(p, 0);
    }

    fn stackEndWithExtra(vm: *const Vm, p: *const Proto, extra: u32) u32 {
        const below: u32 = if (vm.frames.items.len > 0) vm.frame().stack_end else 0;
        return @max(below, vm.sp + extra + p.max_stack);
    }

    /// Initialises the `p.slot_count` locals above locals_len: the parameters (slots
    /// param_slot…) from `args` (missing ones are undefined, extra ones ignored),
    /// everything else in the TDZ.
    fn initLocals(vm: *Vm, p: *const Proto, args: []const Value) void {
        std.debug.assert(@as(u64, p.param_slot) + p.param_count <= p.slot_count);
        const dst = vm.locals[vm.locals_len..][0..p.slot_count];
        const ps = p.param_slot;
        const pc = p.param_count;
        if (ps == 0 and args.len >= pc) {
            for (dst[0..pc], args[0..pc]) |*s, arg| s.* = Slot.fromValue(arg);
            if (pc < p.slot_count) @memset(dst[pc..], .uninit);
            return;
        }
        vm.initLocalsSlow(vm.locals_len, p, args);
    }

    noinline fn initLocalsSlow(vm: *Vm, locals_base: u32, p: *const Proto, args: []const Value) void {
        @branchHint(.cold);
        const dst = vm.locals[locals_base..][0..p.slot_count];
        const ps = p.param_slot;
        const pc = p.param_count;
        const pe = ps + pc;
        const copy_n = @min(pc, args.len);
        if (ps > 0) @memset(dst[0..ps], .uninit);
        for (dst[ps..][0..copy_n], args[0..copy_n]) |*s, arg| s.* = Slot.fromValue(arg);
        if (copy_n < pc) @memset(dst[ps + copy_n .. pe], Slot.fromValue(.undefined));
        if (pe < p.slot_count) @memset(dst[pe..], .uninit);
    }

    // ---- checked accessors (see "Defensive checks"). Every one either returns its
    // result or, on a failed check, poisons the runtime and returns `error.Internal`
    // before anything it guards was touched (D35, D49).

    fn cellIn(vm: *const Vm, s: *const Slot) Error!*Cell {
        if (!s.isCell()) return vm.bug("cell access to a value slot");
        const c = s.asCell();
        c.obj.checkLive(); // stress builds: a collected cell
        return c;
    }

    inline fn capture(vm: *const Vm, i: u32) Error!*Cell {
        const c = vm.frame().closure orelse return vm.bug("capture access in the script");
        const caps = c.impl.vm.captures;
        if (i >= caps.len) return vm.bug("capture index out of range");
        caps[i].obj.checkLive();
        return caps[i];
    }

    fn name(vm: *const Vm, i: u32) Error![]const u8 {
        if (i >= vm.proto().names.len) return vm.bug("name index out of range");
        return vm.proto().names[i];
    }

    fn nameKey(vm: *const Vm, i: u32) Error!object.Key {
        const p = vm.proto();
        if (i < p.name_atoms.len) return object.namedAtom(p.name_atoms[i]);
        return object.named(vm.rt, try vm.name(i));
    }

    fn tdz(vm: *Vm, fault_pc: u32, name_index: u32) Error {
        @branchHint(.cold);
        vm.pc = fault_pc;
        return vm.rt.throw(.ReferenceError, &.{ .{ .ascii = "Cannot access '" }, .{ .ascii = try vm.name(name_index) }, .{ .ascii = "' before initialization" } });
    }

    fn constAssignment(vm: *Vm, fault_pc: u32) Error {
        @branchHint(.cold);
        vm.pc = fault_pc;
        return vm.rt.throw(.TypeError, &.{.{ .ascii = "Assignment to constant variable." }});
    }

    /// Two-phase JS exception unwind: scans active frames for a matching `try` handler
    /// before mutating any frame/stack state, so uncaught exceptions preserve exact
    /// faulting PC, stack, and frames.
    noinline fn unwind(vm: *Vm, fault_pc: u32) Error!void {
        @branchHint(.cold);
        var match_frame: ?usize = null;
        var match_handler: Proto.ExceptionHandler = undefined;
        var fi: usize = vm.frames.items.len;
        while (fi > 0) {
            fi -= 1;
            const check_pc: u32 = if (fi == vm.frames.items.len - 1) fault_pc else vm.frames.items[fi + 1].return_pc - 1;
            for (vm.frames.items[fi].proto.handlers) |h| {
                if (h.try_start <= check_pc and check_pc < h.try_end) {
                    match_frame = fi;
                    match_handler = h;
                    break;
                }
            }
            if (match_frame != null) break;
        }
        const target_frame = match_frame orelse return error.Thrown;
        const caught: ?Value = if (match_handler.has_binding) try vm.rt.catchValue() else blk: {
            vm.rt.clearThrown();
            break :blk null;
        };
        while (vm.frames.items.len - 1 > target_frame) {
            const popped = vm.frames.pop().?;
            vm.locals_len = popped.locals_base;
            vm.reserved -= popped.proto.slot_count + popped.proto.max_stack;
        }
        vm.sp = vm.frame().stack_base + match_handler.stack_depth;
        if (caught) |v| {
            vm.stack[vm.sp] = v;
            vm.sp += 1;
        }
        vm.pc = match_handler.catch_pc;
    }

    /// A defensive check failed (D49): poison the runtime and return `error.Internal`.
    /// The compare that called this has run; nothing else has changed.
    noinline fn bug(vm: *const Vm, comptime what: []const u8) Error {
        @branchHint(.cold);
        return vm.rt.bug(what);
    }
};

fn keyEq(a: object.Key, b: object.Key) bool {
    return switch (a) {
        .index => |ia| b == .index and b.index == ia,
        .atom => |aa| b == .atom and b.atom == aa,
        .symbol => |sa| b == .symbol and b.symbol == sa,
    };
}

fn keyIn(k: object.Key, list: []const object.Key) bool {
    for (list) |ex| if (keyEq(k, ex)) return true;
    return false;
}

fn freezeTemplateObject(rt: *Runtime, obj_val: Value) Error!void {
    if (!obj_val.isObject()) return;
    const arr = obj_val.asObject();
    if (!arr.extensible) return;
    var root_buf = [_]Value{obj_val};
    var roots: rt_mod.ValueRoots = .{ .values = &root_buf };
    try roots.register(rt);
    defer roots.unregister(rt);

    const raw_atom = try rt.heap.internAscii("raw");
    const raw_pk = heap.PropKey.fromAtom(raw_atom);
    if (arr.props.get(raw_pk)) |raw_prop| {
        if (raw_prop.value.isObject()) {
            const raw_arr = raw_prop.value.asObject();
            raw_arr.extensible = false;
            raw_arr.array_elements_writable = false;
            raw_arr.array_elements_configurable = false;
            raw_arr.array_length_writable = false;
        }
        try rt.heap.defineProperty(arr, raw_atom, .{
            .value = raw_prop.value,
            .writable = false,
            .enumerable = false,
            .configurable = false,
        });
    }
    arr.extensible = false;
    arr.array_elements_writable = false;
    arr.array_elements_configurable = false;
    arr.array_length_writable = false;
}

fn setAccessorName(rt: *Runtime, fn_val: Value, k: object.Key, is_setter: bool) Error!void {
    if (!fn_val.isClosure()) return;
    const prefix: []const u8 = if (is_setter) "set " else "get ";
    const base_str: *const heap.String = switch (k) {
        .atom => |a| a,
        .index => |i| try object.atomOf(rt, .{ .index = i }),
        .symbol => |sym| if (sym.description) |d|
            try rt.heap.newString(&.{ .{ .ascii = "[" }, .{ .utf16 = d.units }, .{ .ascii = "]" } })
        else
            try rt.heap.ascii(""),
    };
    const full = try rt.heap.newString(&.{ .{ .ascii = prefix }, .{ .utf16 = base_str.units } });
    const name_pk = heap.PropKey.fromAtom(try rt.heap.internAscii("name"));
    try rt.heap.defineClosurePropKey(@constCast(fn_val.asClosure()), name_pk, .{
        .value = Value.fromString(full),
        .enumerable = false,
        .writable = false,
        .configurable = true,
    });
}

fn copyDataProperties(rt: *Runtime, dst: *heap.Object, src: Value, excluded: []const object.Key) Error!void {
    switch (src.unpack()) {
        .string => |s| {
            for (0..s.units.len) |i| {
                const k: object.Key = .{ .index = @intCast(i) };
                if (keyIn(k, excluded)) continue;
                const ch = try rt.heap.newString(&.{.{ .utf16 = s.units[i..][0..1] }});
                try object.define(rt, dst, k, Value.fromString(ch));
            }
        },
        .object, .closure => {
            var base_roots_buf = [_]Value{ Value.fromObject(dst), src, .undefined };
            var base_roots: rt_mod.ValueRoots = .{ .values = &base_roots_buf };
            try base_roots.register(rt);
            defer base_roots.unregister(rt);

            const is_proxy = src.isObject() and src.asObject().kind == .proxy;
            const keys = if (is_proxy)
                try proxy_reflect.ownKeysAllValue(rt, src)
            else if (src.isObject())
                try object.ownAllKeys(rt, src.asObject())
            else
                try object.ownAllKeysClosure(rt, src.asClosure());
            defer rt.gpa.free(keys);
            const root_vals = try rt.gpa.alloc(Value, keys.len);
            defer rt.gpa.free(root_vals);
            for (keys, root_vals) |k, *rv| rv.* = switch (k) {
                .atom => |a| Value.fromString(a),
                .symbol => |s| Value.fromSymbol(s),
                .index => .undefined,
            };
            var roots: rt_mod.ValueRoots = .{ .values = root_vals };
            try roots.register(rt);
            defer roots.unregister(rt);

            for (keys) |k| {
                if (keyIn(k, excluded)) continue;
                if (is_proxy) {
                    const desc = (try builtins.proxyGetOwnPropertyDescriptor(rt, src.asObject(), k)) orelse continue;
                    if (!desc.enumerable) continue;
                }
                const v = try object.get(rt, src, k);
                base_roots_buf[2] = v;
                try object.define(rt, dst, k, v);
                base_roots_buf[2] = .undefined;
            }
        },
        .undefined, .null, .boolean, .number, .bigint, .symbol, .native => {},
    }
}

fn fastArrayGet(base: Value, idx: Value) ?Value {
    if (!base.isObject() or !idx.isNumber()) return null;
    const o = base.asObject();
    if (o.kind != .array or o.has_index_overrides) return null;
    const n = idx.asNumber();
    const elems = o.kind.array.items;
    if (!(n >= 0 and n < @as(f64, @floatFromInt(elems.len)) and @floor(n) == n)) return null;
    o.obj.checkLive();
    const r = elems[@intFromFloat(n)];
    if (r.isHole()) return null;
    heap.checkValue(r);
    return r;
}

fn fastArraySet(rt: *Runtime, base: Value, idx: Value, val: Value) bool {
    if (!base.isObject() or !idx.isNumber()) return false;
    const o = base.asObject();
    if (o.kind != .array or !o.array_elements_writable or o.has_index_overrides) return false;
    const n = idx.asNumber();
    const elems = o.kind.array.items;
    if (!(n >= 0 and n < @as(f64, @floatFromInt(elems.len)) and @floor(n) == n)) return false;
    const i: usize = @intFromFloat(n);
    if (elems[i].isHole()) return false;
    o.obj.checkLive();
    rt.heap.storeElement(o, i, val);
    return true;
}

inline fn fastStrictEq(lhs: Value, rhs: Value) bool {
    if (lhs.isNumber() and rhs.isNumber()) return lhs.asNumber() == rhs.asNumber();
    if (lhs.bits == rhs.bits) return !lhs.isNumber();
    return fastStrictEqSlow(lhs, rhs);
}

noinline fn fastStrictEqSlow(lhs: Value, rhs: Value) bool {
    if (lhs.isString() and rhs.isString()) return std.mem.eql(u16, lhs.asString().units, rhs.asString().units);
    if (lhs.isBigInt() and rhs.isBigInt()) return bigint.cmp(lhs.asBigInt(), rhs.asBigInt()) == .eq;
    return false;
}

inline fn propIcBucket(rt: *Runtime, p: *const Proto, pc: u32) *[4]rt_mod.PropIc {
    const h = (@intFromPtr(p) >> 4) ^ (@as(usize, pc) *% 2654435761);
    const table = rt.prop_ic.?;
    return &table[(h ^ (h >> 11)) & (table.len - 1)];
}

inline fn insertPropIc(rt: *Runtime, p: *const Proto, pc: u32, entry: rt_mod.PropIc) void {
    const b = propIcBucket(rt, p, pc);
    inline for (0..4) |i| {
        if (b[i].atom_addr == entry.atom_addr and
            b[i].shape_id == entry.shape_id and
            b[i].kind == entry.kind and
            b[i].proto_shape_id == entry.proto_shape_id and
            b[i].grandproto_shape_id == entry.grandproto_shape_id and
            b[i].greatgrandproto_shape_id == entry.greatgrandproto_shape_id)
        {
            b[i] = entry;
            return;
        }
    }
    b[3] = b[2];
    b[2] = b[1];
    b[1] = b[0];
    b[0] = entry;
}

fn fastGetGlobal(rt: *Runtime, p: *const Proto, pc: u32, atom: *heap.String) ?Value {
    const r = builtins.realmIfInit(rt) orelse return null;
    const b = propIcBucket(rt, p, pc);
    const atom_addr = @intFromPtr(atom);
    inline for (0..4) |i| {
        const ic = b[i];
        if (ic.atom_addr == atom_addr) {
            switch (ic.kind) {
                13 => {
                    const go = r.global_object;
                    if (go.props == .shaped and go.props.shapeId() == ic.shape_id) {
                        go.obj.checkLive();
                        const v = go.props.getShapedSlot(ic.slot);
                        heap.checkValue(v);
                        return v;
                    }
                },
                14 => {
                    const go = r.global_object;
                    if (go.props == .dict and go.dict_version == ic.shape_id) {
                        go.obj.checkLive();
                        const v = go.props.dict.values()[ic.slot].value;
                        heap.checkValue(v);
                        return v;
                    }
                },
                else => {},
            }
        }
    }
    return null;
}

noinline fn populateGetGlobalIc(rt: *Runtime, p: *const Proto, pc: u32, atom: *heap.String) void {
    const r = builtins.realmIfInit(rt) orelse return;
    const go = r.global_object;
    const key = heap.PropKey.fromAtom(atom);
    if (go.props == .shaped) {
        if (go.props.shaped.shape) |leaf| {
            if (leaf.find(key)) |s| {
                insertPropIc(rt, p, pc, .{
                    .shape_id = leaf.id,
                    .proto_shape_id = 0,
                    .atom_addr = @intFromPtr(atom),
                    .slot = s.slot,
                    .kind = 13,
                });
                return;
            }
        }
    } else if (go.dict_version != 0) {
        if (go.props.dict.getIndex(key)) |idx| {
            const prop = go.props.dict.values()[idx];
            if (!prop.is_accessor and idx <= std.math.maxInt(u16)) {
                insertPropIc(rt, p, pc, .{
                    .shape_id = go.dict_version,
                    .proto_shape_id = 0,
                    .atom_addr = @intFromPtr(atom),
                    .slot = @intCast(idx),
                    .kind = 14,
                });
            }
            return;
        }
    }
}

inline fn isLengthAtom(atom: *const heap.String) bool {
    const u = atom.units;
    return u.len == 6 and u[0] == 'l' and u[1] == 'e' and u[2] == 'n' and u[3] == 'g' and u[4] == 't' and u[5] == 'h';
}

inline fn isLastIndexAtom(atom: *const heap.String) bool {
    const u = atom.units;
    return u.len == 9 and u[0] == 'l' and u[1] == 'a' and u[2] == 's' and u[3] == 't' and
        u[4] == 'I' and u[5] == 'n' and u[6] == 'd' and u[7] == 'e' and u[8] == 'x';
}

inline fn objVersion(o: *const heap.Object) u32 {
    return if (o.props == .shaped) o.props.shapeId() else (o.dict_version | 0x8000_0000);
}

inline fn matchGetPropIc(o: *const heap.Object, atom_addr: usize, sid: u32, ic: rt_mod.PropIc) ?Value {
    if (ic.atom_addr != atom_addr) return null;
    if (ic.kind == 6) {
        if (o.props != .dict or o.dict_version != ic.shape_id) return null;
        const v = o.props.dict.values()[ic.slot].value;
        heap.checkValue(v);
        return v;
    }
    if (sid != ic.shape_id) return null;
    switch (ic.kind) {
        1 => {
            const v = o.props.getShapedSlot(ic.slot);
            heap.checkValue(v);
            return v;
        },
        2 => {
            if (o.proto) |proto| {
                if (proto.kind == .ordinary) {
                    proto.obj.checkLive();
                    if (proto.props.shapeId() == ic.proto_shape_id) {
                        const v = proto.props.getShapedSlot(ic.slot);
                        heap.checkValue(v);
                        return v;
                    }
                }
            }
        },
        5 => {
            if (o.proto) |proto| {
                if (proto.kind == .ordinary and proto.props == .dict) {
                    proto.obj.checkLive();
                    if (proto.dict_version == ic.proto_shape_id) {
                        const v = proto.props.dict.values()[ic.slot].value;
                        heap.checkValue(v);
                        return v;
                    }
                }
            }
        },
        7, 8 => {
            if (o.proto) |proto| {
                if (proto.kind == .ordinary and objVersion(proto) == ic.proto_shape_id) {
                    proto.obj.checkLive();
                    if (proto.proto) |gp| {
                        if (gp.kind == .ordinary) {
                            gp.obj.checkLive();
                            if (ic.kind == 7) {
                                if (gp.props.shapeId() == ic.grandproto_shape_id) {
                                    const v = gp.props.getShapedSlot(ic.slot);
                                    heap.checkValue(v);
                                    return v;
                                }
                            } else if (gp.props == .dict and gp.dict_version == ic.grandproto_shape_id) {
                                const v = gp.props.dict.values()[ic.slot].value;
                                heap.checkValue(v);
                                return v;
                            }
                        }
                    }
                }
            }
        },
        15, 16 => {
            if (o.proto) |proto| {
                if (proto.kind == .ordinary and objVersion(proto) == ic.proto_shape_id) {
                    proto.obj.checkLive();
                    if (proto.proto) |gp| {
                        if (gp.kind == .ordinary and objVersion(gp) == ic.grandproto_shape_id) {
                            gp.obj.checkLive();
                            if (gp.proto) |ggp| {
                                if (ggp.kind == .ordinary) {
                                    ggp.obj.checkLive();
                                    if (ic.kind == 15) {
                                        if (ggp.props.shapeId() == ic.greatgrandproto_shape_id) {
                                            const v = ggp.props.getShapedSlot(ic.slot);
                                            heap.checkValue(v);
                                            return v;
                                        }
                                    } else if (ggp.props == .dict and ggp.dict_version == ic.greatgrandproto_shape_id) {
                                        const v = ggp.props.dict.values()[ic.slot].value;
                                        heap.checkValue(v);
                                        return v;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        },
        9 => {
            if (ic.proto_shape_id == 0) {
                if (o.proto == null) return .undefined;
            } else if (o.proto) |proto| {
                if (proto.kind == .ordinary and objVersion(proto) == ic.proto_shape_id) {
                    proto.obj.checkLive();
                    if (ic.grandproto_shape_id == 0) {
                        if (proto.proto == null) return .undefined;
                    } else if (proto.proto) |gp| {
                        if (gp.kind == .ordinary and objVersion(gp) == ic.grandproto_shape_id) {
                            gp.obj.checkLive();
                            if (ic.greatgrandproto_shape_id == 0) {
                                if (gp.proto == null) return .undefined;
                            } else if (gp.proto) |ggp| {
                                if (ggp.kind == .ordinary and objVersion(ggp) == ic.greatgrandproto_shape_id and ggp.proto == null) {
                                    ggp.obj.checkLive();
                                    return .undefined;
                                }
                            }
                        }
                    }
                }
            }
        },
        else => {},
    }
    return null;
}

inline fn fastGetPrivate(rt: *Runtime, p: *const Proto, pc: u32, obj: Value, brand_val: Value, atom: *heap.String) OptValue {
    if (obj.isObject() and brand_val.isClosure()) {
        const o = obj.asObject();
        if (rt.heap.objectPrivateProps(o)) |pp| {
            const brand = @constCast(brand_val.asClosure());
            const slot = propIcBucket(rt, p, pc)[0].slot;
            if (slot < pp.count()) {
                const k = pp.keys()[slot];
                if (k.brand == brand and k.name == atom) {
                    const prop = pp.values()[slot];
                    if (!prop.is_accessor) {
                        o.obj.checkLive();
                        heap.checkValue(prop.value);
                        return OptValue.some(prop.value);
                    }
                }
            }
        }
    }
    return .none;
}

inline fn fastSetPrivate(rt: *Runtime, p: *const Proto, pc: u32, obj: Value, brand_val: Value, atom: *heap.String, v: Value) bool {
    if (obj.isObject() and brand_val.isClosure()) {
        const o = obj.asObject();
        if (rt.heap.objectPrivateProps(o)) |pp| {
            const brand = @constCast(brand_val.asClosure());
            const slot = propIcBucket(rt, p, pc)[0].slot;
            if (slot < pp.count()) {
                const k = pp.keys()[slot];
                if (k.brand == brand and k.name == atom) {
                    const prop = &pp.values()[slot];
                    if (!prop.is_accessor and prop.writable) {
                        rt.heap.storePrivateSlot(o, pp, slot, v);
                        return true;
                    }
                }
            }
        }
    }
    return false;
}

noinline fn fastGetPropPoly(o: *const heap.Object, atom_addr: usize, sid: u32, b: *const [4]rt_mod.PropIc) ?Value {
    for (b[1..]) |ic| {
        if (matchGetPropIc(o, atom_addr, sid, ic)) |v| return v;
    }
    return null;
}

/// The common hits, kept small so they skip `fastGetPropFull`'s prologue and kind dispatch: a
/// plain shaped object's own data property, or one on its plain shaped prototype (a method),
/// found in the site's first cache entry.
fn fastGetProp(rt: *Runtime, p: *const Proto, pc: u32, base: Value, atom: *heap.String) ?Value {
    if (base.isObject()) {
        const o = base.asObject();
        if (o.kind == .ordinary and o.builtin == null and o.props == .shaped) {
            const ic = propIcBucket(rt, p, pc)[0];
            if (ic.atom_addr == @intFromPtr(atom) and ic.shape_id == o.props.shapeId()) {
                if (ic.kind == 1) {
                    o.obj.checkLive();
                    const v = o.props.getShapedSlot(ic.slot);
                    heap.checkValue(v);
                    return v;
                }
                if (ic.kind == 2) if (o.proto) |proto| {
                    if (proto.kind == .ordinary and proto.props.shapeId() == ic.proto_shape_id) {
                        proto.obj.checkLive();
                        const v = proto.props.getShapedSlot(ic.slot);
                        heap.checkValue(v);
                        return v;
                    }
                };
            }
        }
    }
    return fastGetPropFull(rt, p, pc, base, atom);
}

noinline fn fastGetPropFull(rt: *Runtime, p: *const Proto, pc: u32, base: Value, atom: *heap.String) ?Value {
    const atom_addr = @intFromPtr(atom);
    if (!base.isObject()) {
        if (base.isNative()) return fastGetNativeStatic(rt, p, pc, base, atom);
        if (base.isString()) {
            const s = base.asString();
            s.obj.checkLive();
            if (isLengthAtom(atom)) return Value.fromNumber(@floatFromInt(s.units.len));
            if (atom.atom.?.index != null) return null;
            const r = builtins.realmIfInit(rt) orelse return null;
            const sp = r.string_prototype;
            const b = propIcBucket(rt, p, pc);
            for (b) |ic| {
                if (ic.atom_addr == atom_addr) {
                    if (ic.kind == 10 and sp.props == .shaped and sp.props.shapeId() == ic.proto_shape_id) {
                        const v = sp.props.getShapedSlot(ic.slot);
                        heap.checkValue(v);
                        return v;
                    }
                    if (ic.kind == 11 and sp.props == .dict and sp.dict_version == ic.proto_shape_id) {
                        const v = sp.props.dict.values()[ic.slot].value;
                        heap.checkValue(v);
                        return v;
                    }
                }
            }
        }
        return null;
    }
    const o = base.asObject();
    if (o.kind == .array) {
        if (isLengthAtom(atom)) {
            o.obj.checkLive();
            return Value.fromNumber(@floatFromInt(o.kind.array.items.len));
        }
        if (atom.atom.?.index != null) return null;
    } else if (o.kind == .regexp) {
        if (isLastIndexAtom(atom)) return null;
    } else if (o.builtin != null) {
        // Built-in objects (Math, JSON, prototypes): only own hits are cached. A miss must
        // reach object.get, which reports names node has but ZQJS lacks as Unsupported (D39).
        if (o.kind != .ordinary) return null;
        o.obj.checkLive();
        const sid = objVersion(o);
        for (propIcBucket(rt, p, pc)) |ic| {
            if (ic.kind != 1 and ic.kind != 6) continue;
            if (matchGetPropIc(o, atom_addr, sid, ic)) |v| return v;
        }
        return null;
    } else if (!plainGetKind(o.kind)) {
        return null;
    }
    o.obj.checkLive();
    const sid = objVersion(o);
    const b = propIcBucket(rt, p, pc);
    if (matchGetPropIc(o, atom_addr, sid, b[0])) |v| return v;
    return fastGetPropPoly(o, atom_addr, sid, b);
}

/// Object kinds whose named properties live in plain storage (no virtual own properties),
/// so the property cache applies to them like to ordinary objects.
inline fn plainGetKind(k: std.meta.Tag(@FieldType(heap.Object, "kind"))) bool {
    return switch (k) {
        .ordinary, .map, .set, .weak_map, .weak_set, .date, .promise, .iterator, .generator, .array_buffer, .data_view => true,
        else => false,
    };
}

noinline fn populateGetPropIc(rt: *Runtime, p: *const Proto, pc: u32, base: Value, atom: *heap.String) void {
    const key = heap.PropKey.fromAtom(atom);
    if (!base.isObject()) {
        if (base.isNative()) {
            // A native's statics (Array.isArray) live on its namespace object: own hits only.
            if (isLengthAtom(atom) or isNameAtom(atom) or atom.atom.?.index != null) return;
            const ns = (builtins.namespaceObject(rt, base.asNative()) catch return) orelse return;
            _ = populateOwnHit(rt, p, pc, ns, key, atom);
            return;
        }
        if (base.isString() and !isLengthAtom(atom) and atom.atom.?.index == null) {
            const r = builtins.realmIfInit(rt) orelse return;
            const sp = r.string_prototype;
            if (sp.props == .shaped) {
                if (sp.props.shaped.shape) |sleaf| {
                    if (sleaf.find(key)) |ss| {
                        insertPropIc(rt, p, pc, .{
                            .shape_id = 0,
                            .proto_shape_id = sleaf.id,
                            .atom_addr = @intFromPtr(atom),
                            .slot = ss.slot,
                            .kind = 10,
                        });
                    }
                }
            } else if (sp.dict_version != 0) {
                if (sp.props.dict.getIndex(key)) |idx| {
                    const prop = sp.props.dict.values()[idx];
                    if (!prop.is_accessor and idx <= std.math.maxInt(u16)) {
                        insertPropIc(rt, p, pc, .{
                            .shape_id = 0,
                            .proto_shape_id = sp.dict_version,
                            .atom_addr = @intFromPtr(atom),
                            .slot = @intCast(idx),
                            .kind = 11,
                        });
                    }
                }
            }
        }
        return;
    }
    const o = base.asObject();
    if (o.kind == .array) {
        if (atom.atom.?.index != null or isLengthAtom(atom)) return;
    } else if (o.kind == .regexp) {
        if (isLastIndexAtom(atom)) return;
    } else if (o.builtin != null) {
        if (o.kind != .ordinary) return;
    } else if (!plainGetKind(o.kind)) {
        return;
    }
    const own_only = o.builtin != null; // see fastGetProp: built-ins cache own hits only
    if (populateOwnHit(rt, p, pc, o, key, atom)) return;
    if (own_only) return;
    const sid = objVersion(o);
    if (o.props == .dict and o.dict_version == 0) return;
    if (o.proto) |proto| {
        if (proto.kind != .ordinary) return;
        if (proto.props == .shaped) {
            if (proto.props.shaped.shape) |pleaf| {
                if (pleaf.find(key)) |ps| {
                    insertPropIc(rt, p, pc, .{
                        .shape_id = sid,
                        .proto_shape_id = pleaf.id,
                        .atom_addr = @intFromPtr(atom),
                        .slot = ps.slot,
                        .kind = 2,
                    });
                    return;
                }
            }
        } else {
            if (proto.dict_version == 0) return;
            if (proto.props.dict.getIndex(key)) |idx| {
                const prop = proto.props.dict.values()[idx];
                if (!prop.is_accessor and idx <= std.math.maxInt(u16)) {
                    insertPropIc(rt, p, pc, .{
                        .shape_id = sid,
                        .proto_shape_id = proto.dict_version,
                        .atom_addr = @intFromPtr(atom),
                        .slot = @intCast(idx),
                        .kind = 5,
                    });
                }
                return;
            }
        }
        // 2-hop prototype lookup (e.g. SubClass instance -> Sub.prototype -> Base.prototype)
        if (proto.proto) |gp| {
            if (gp.kind != .ordinary) return;
            const pver = objVersion(proto);
            if (gp.props == .shaped) {
                if (gp.props.shaped.shape) |gpleaf| {
                    if (gpleaf.find(key)) |gps| {
                        insertPropIc(rt, p, pc, .{
                            .shape_id = sid,
                            .proto_shape_id = pver,
                            .grandproto_shape_id = gpleaf.id,
                            .atom_addr = @intFromPtr(atom),
                            .slot = gps.slot,
                            .kind = 7,
                        });
                        return;
                    }
                }
            } else {
                if (gp.dict_version == 0) return;
                if (gp.props.dict.getIndex(key)) |idx| {
                    const prop = gp.props.dict.values()[idx];
                    if (!prop.is_accessor and idx <= std.math.maxInt(u16)) {
                        insertPropIc(rt, p, pc, .{
                            .shape_id = sid,
                            .proto_shape_id = pver,
                            .grandproto_shape_id = gp.dict_version,
                            .atom_addr = @intFromPtr(atom),
                            .slot = @intCast(idx),
                            .kind = 8,
                        });
                    }
                    return;
                }
            }
            const gpver = objVersion(gp);
            // 3-hop prototype lookup (e.g. Instance -> Sub.prototype -> Base.prototype -> Root.prototype)
            if (gp.proto) |ggp| {
                if (ggp.kind != .ordinary) return;
                if (ggp.props == .shaped) {
                    if (ggp.props.shaped.shape) |ggpleaf| {
                        if (ggpleaf.find(key)) |ggps| {
                            insertPropIc(rt, p, pc, .{
                                .shape_id = sid,
                                .proto_shape_id = pver,
                                .grandproto_shape_id = gpver,
                                .greatgrandproto_shape_id = ggpleaf.id,
                                .atom_addr = @intFromPtr(atom),
                                .slot = ggps.slot,
                                .kind = 15,
                            });
                            return;
                        }
                    }
                } else {
                    if (ggp.dict_version == 0) return;
                    if (ggp.props.dict.getIndex(key)) |idx| {
                        const prop = ggp.props.dict.values()[idx];
                        if (!prop.is_accessor and idx <= std.math.maxInt(u16)) {
                            insertPropIc(rt, p, pc, .{
                                .shape_id = sid,
                                .proto_shape_id = pver,
                                .grandproto_shape_id = gpver,
                                .greatgrandproto_shape_id = ggp.dict_version,
                                .atom_addr = @intFromPtr(atom),
                                .slot = @intCast(idx),
                                .kind = 16,
                            });
                        }
                        return;
                    }
                }
                if (ggp.proto == null) {
                    insertPropIc(rt, p, pc, .{
                        .shape_id = sid,
                        .proto_shape_id = pver,
                        .grandproto_shape_id = gpver,
                        .greatgrandproto_shape_id = objVersion(ggp),
                        .atom_addr = @intFromPtr(atom),
                        .slot = 0,
                        .kind = 9,
                    });
                }
            } else {
                insertPropIc(rt, p, pc, .{
                    .shape_id = sid,
                    .proto_shape_id = pver,
                    .grandproto_shape_id = gpver,
                    .greatgrandproto_shape_id = 0,
                    .atom_addr = @intFromPtr(atom),
                    .slot = 0,
                    .kind = 9,
                });
            }
        } else {
            insertPropIc(rt, p, pc, .{
                .shape_id = sid,
                .proto_shape_id = objVersion(proto),
                .grandproto_shape_id = 0,
                .greatgrandproto_shape_id = 0,
                .atom_addr = @intFromPtr(atom),
                .slot = 0,
                .kind = 9,
            });
        }
    } else {
        insertPropIc(rt, p, pc, .{
            .shape_id = sid,
            .proto_shape_id = 0,
            .grandproto_shape_id = 0,
            .greatgrandproto_shape_id = 0,
            .atom_addr = @intFromPtr(atom),
            .slot = 0,
            .kind = 9,
        });
    }
}

inline fn matchSetPropIc(rt: *Runtime, o: *heap.Object, atom: *heap.String, atom_addr: usize, sid: u32, val: Value, ic: rt_mod.PropIc) bool {
    if (ic.atom_addr != atom_addr or sid != ic.shape_id) return false;
    if (ic.kind == 3) {
        rt.heap.storeShapedSlot(o, ic.slot, val);
        return true;
    }
    if (ic.kind == 4 and o.extensible) {
        // Verify prototype chain up to 2 hops matches cached shapes (proving no Proxy / setter / non-writable prop).
        const p1_sid: u32 = if (o.proto) |pr1| blk: {
            if (pr1.kind != .ordinary) return false;
            break :blk pr1.props.shapeId();
        } else 0;
        if (p1_sid != ic.proto_shape_id) return false;
        if (o.proto) |pr1| {
            const p2_sid: u32 = if (pr1.proto) |pr2| blk: {
                if (pr2.kind != .ordinary or pr2.proto != null) return false;
                break :blk pr2.props.shapeId();
            } else 0;
            if (p2_sid != ic.grandproto_shape_id) return false;
        }
        const parent = o.props.shaped.shape orelse (rt.heap.root_shape orelse return false);
        const next_sh = parent.findTransition(heap.PropKey.fromAtom(atom), .default) orelse return false;
        if (next_sh.slot < heap.INLINE_SLOTS) {
            o.props.setShapedSlot(next_sh.slot, val);
            o.props.shaped.shape = next_sh;
            rt.heap.barrierObj(&o.obj, &atom.obj);
            rt.heap.barrier(&o.obj, null, val);
            return true;
        }
    }
    return false;
}

noinline fn fastSetPropPoly(rt: *Runtime, o: *heap.Object, atom: *heap.String, atom_addr: usize, sid: u32, val: Value, b: *const [4]rt_mod.PropIc) bool {
    for (b[1..]) |ic| {
        if (matchSetPropIc(rt, o, atom, atom_addr, sid, val, ic)) return true;
    }
    return false;
}

fn fastSetProp(rt: *Runtime, p: *const Proto, pc: u32, base: Value, atom: *heap.String, val: Value) bool {
    if (!base.isObject()) return false;
    const o = base.asObject();
    if (o.kind != .ordinary or o.builtin != null) return false;
    o.obj.checkLive();
    const atom_addr = @intFromPtr(atom);
    const sid = o.props.shapeId();
    const b = propIcBucket(rt, p, pc);
    if (matchSetPropIc(rt, o, atom, atom_addr, sid, val, b[0])) return true;
    return fastSetPropPoly(rt, o, atom, atom_addr, sid, val, b);
}

noinline fn populateSetPropIc(rt: *Runtime, p: *const Proto, pc: u32, base: Value, atom: *heap.String, old_sid: u32) void {
    if (!base.isObject()) return;
    const o = base.asObject();
    if (o.kind != .ordinary or o.builtin != null or o.props != .shaped) return;
    const leaf = o.props.shaped.shape orelse return;
    const key = heap.PropKey.fromAtom(atom);
    const s = leaf.find(key) orelse return;
    if (!s.attrs.writable) return;
    if (old_sid == leaf.id) {
        insertPropIc(rt, p, pc, .{
            .shape_id = leaf.id,
            .proto_shape_id = 0,
            .grandproto_shape_id = 0,
            .atom_addr = @intFromPtr(atom),
            .slot = s.slot,
            .kind = 3,
        });
        return;
    }
    // Property was just added via an inline default-attrs transition: cache the ADD transition
    // if the prototype chain is at most 2 shaped hops (e.g. instance -> proto -> Object.prototype -> null).
    if (old_sid != heap.DICT_SHAPE_ID and leaf.key.obj == key.obj and leaf.attrs.eql(.default) and leaf.slot < heap.INLINE_SLOTS) {
        const p1_sid: u32 = if (o.proto) |pr1| blk: {
            if (pr1.props != .shaped or pr1.kind != .ordinary) return;
            break :blk pr1.props.shapeId();
        } else 0;
        var p2_sid: u32 = 0;
        if (o.proto) |pr1| {
            if (pr1.proto) |pr2| {
                if (pr2.proto != null or pr2.props != .shaped or pr2.kind != .ordinary) return;
                p2_sid = pr2.props.shapeId();
            }
        }
        insertPropIc(rt, p, pc, .{
            .shape_id = old_sid,
            .proto_shape_id = p1_sid,
            .grandproto_shape_id = p2_sid,
            .atom_addr = @intFromPtr(atom),
            .slot = leaf.slot,
            .kind = 4,
        });
    }
}

noinline fn fastDefineProp(rt: *Runtime, o: *heap.Object, atom: *heap.String, val: Value) bool {
    if (o.kind != .ordinary or o.builtin != null or o.props != .shaped or !o.extensible) return false;
    o.obj.checkLive();
    const parent = o.props.shaped.shape orelse (rt.heap.root_shape orelse return false);
    const next_sh = parent.findTransition(heap.PropKey.fromAtom(atom), .default) orelse return false;
    if (next_sh.slot >= heap.INLINE_SLOTS) return false;
    o.props.setShapedSlot(next_sh.slot, val);
    o.props.shaped.shape = next_sh;
    rt.heap.barrierObj(&o.obj, &atom.obj);
    rt.heap.barrier(&o.obj, null, val);
    return true;
}

/// `str.charCodeAt(i)` on a string primitive with an in-range integer index; anything else
/// (NaN, fractions, negatives, out of range, non-strings) returns null for the spec path.
noinline fn fastCharCodeAt(receiver: Value, pos: Value) ?Value {
    if (!receiver.isString() or !pos.isNumber()) return null;
    const s = receiver.asString();
    s.obj.checkLive();
    const p = pos.asNumber();
    if (!(p >= 0 and p < @as(f64, @floatFromInt(s.units.len)))) return null;
    const i: usize = @intFromFloat(p);
    if (@as(f64, @floatFromInt(i)) != p) return null;
    return Value.fromNumber(@floatFromInt(s.units[i]));
}

noinline fn fastArrayPush1(rt: *Runtime, receiver: Value, val: Value) Error!?Value {
    if (!receiver.isObject()) return null;
    const a = receiver.asObject();
    if (a.kind != .array or !a.extensible or !a.array_length_writable or !a.array_elements_writable or a.has_index_overrides) return null;
    const cur = a.kind.array.items.len;
    if (cur >= heap.Heap.MAX_DENSE_ARRAY_LEN) return null;
    if (!array_builtins.hasCleanArrayProtoChainFast(rt, a)) return null;
    try rt.heap.appendElement(a, val);
    return Value.fromNumber(@floatFromInt(cur + 1));
}

noinline fn fastElemGetOther(base: Value, idx: Value) ?Value {
    if (!base.isObject()) return null;
    const o = base.asObject();
    if (idx.isString()) {
        if (o.kind != .ordinary or o.builtin != null or o.props != .shaped) return null;
        const leaf = o.props.shaped.shape orelse return null;
        const s = idx.asString();
        o.obj.checkLive();
        s.obj.checkLive();
        if (s.atom) |a| {
            if (a.index != null) return null;
            if (leaf.find(heap.PropKey.fromAtom(@constCast(s)))) |sh| {
                const v = o.props.getShapedSlot(sh.slot);
                heap.checkValue(v);
                return v;
            }
            return null;
        }
        // Uninterned string key (e.g. string literal constant in `p.consts`):
        // scan small shaped objects directly before falling back to atom interning.
        if (leaf.count <= 8) {
            const units = s.units;
            var cur: ?*const heap.Shape = leaf;
            while (cur) |sh| : (cur = sh.parent) {
                if (sh.count == 0) break;
                if (!sh.key.isSymbol()) {
                    const k = sh.key.asAtom();
                    if (k.units.len == units.len and std.mem.eql(u16, k.units, units)) {
                        if (k.atom.?.index != null) return null;
                        const v = o.props.getShapedSlot(sh.slot);
                        heap.checkValue(v);
                        return v;
                    }
                }
            }
        }
        return null;
    }
    if (o.kind != .typed_array or !idx.isNumber()) return null;
    const ta = o.kind.typed_array;
    if (ta.kind.isBigInt() or ta.buffer.kind.array_buffer.detached) return null;
    const n = idx.asNumber();
    if (!(n >= 0 and n < @as(f64, @floatFromInt(ta.length)) and @floor(n) == n)) return null;
    o.obj.checkLive();
    return object.readTypedArrayNumber(ta, @intFromFloat(n));
}

noinline fn fastTypedArraySet(base: Value, idx: Value, val: Value) bool {
    if (!base.isObject() or !idx.isNumber() or !val.isNumber()) return false;
    const o = base.asObject();
    if (o.kind != .typed_array) return false;
    const ta = o.kind.typed_array;
    if (ta.kind.isBigInt() or ta.buffer.kind.array_buffer.detached) return false;
    const n = idx.asNumber();
    if (!(n >= 0 and n < @as(f64, @floatFromInt(ta.length)) and @floor(n) == n)) return false;
    o.obj.checkLive();
    object.writeTypedArrayNumber(ta, @intFromFloat(n), val.asNumber());
    return true;
}

fn binaryOp(op: Op) BinaryOp {
    return switch (op) {
        .add, .add_const, .add_local, .add_local_const, .add_local_local => .add,
        .sub, .sub_const, .sub_local, .sub_local_const, .sub_local_local => .sub,
        .mul, .mul_const, .mul_local, .mul_local_const, .mul_local_local => .mul,
        .div => .div,
        .mod, .mod_const, .mod_local, .mod_local_const, .mod_local_local => .mod,
        .pow => .pow,
        .shl => .shl,
        .shr => .shr,
        .ushr => .ushr,
        .bit_and => .bit_and,
        .bit_xor => .bit_xor,
        .bit_or => .bit_or,
        .lt => .lt,
        .le => .le,
        .gt => .gt,
        .ge => .ge,
        .strict_eq => .strict_eq,
        .strict_ne => .strict_ne,
        .in => .in,
        .instanceof => .instanceof,
        else => unreachable,
    };
}

/// Out-of-line slow fallback for non-numeric or complex binary ops so `runLoopInner`
/// stays compact across fused arithmetic opcodes without taking `&cache` (which would
/// inhibit register promotion of `FrameCache`).
noinline fn slowBinary(rt: *Runtime, op: Op, lhs: Value, rhs: Value) Error!Value {
    @branchHint(.cold);
    return ops.binary(rt, binaryOp(op), lhs, rhs);
}

/// M10.2c: fast exact-integer `%` when both operands are finite, integral, and within
/// `[-Number.MAX_SAFE_INTEGER, Number.MAX_SAFE_INTEGER]` with non-zero divisor. Preserves
/// JS dividend-sign remainder and `-0` (`-4 % 2`, `-0 % 5`), falling back to `ops.remainder`
/// for everything else.
const pos_inf: f64 = std.math.inf(f64);

noinline fn slowRemainderVal(a: f64, b: f64) Value {
    @branchHint(.cold);
    const max_safe: f64 = 9007199254740991.0; // 2^53 - 1
    if (@abs(a) <= max_safe and @abs(b) <= max_safe and b != 0) {
        const ai: i64 = @intFromFloat(a);
        const bi: i64 = @intFromFloat(b);
        if (@as(f64, @floatFromInt(ai)) == a and @as(f64, @floatFromInt(bi)) == b) {
            const r = @rem(ai, bi);
            if (r == 0) return Value.fromNumber(if (std.math.signbit(a)) -0.0 else 0.0);
            return .{ .bits = @bitCast(@as(f64, @floatFromInt(r))) };
        }
    }
    return Value.fromNumber(ops.remainder(a, b));
}

inline fn fastRemainderVal(a: f64, b: f64) Value {
    if (a > 0 and a < b and b < pos_inf) return .{ .bits = @bitCast(a) };
    const max_u32: f64 = 4294967295.0;
    if (a > 0 and b > 0 and a <= max_u32 and b <= max_u32) {
        const au: u32 = @intFromFloat(a);
        const bu: u32 = @intFromFloat(b);
        if (@as(f64, @floatFromInt(au)) == a and @as(f64, @floatFromInt(bu)) == b) {
            const r: u32 = if ((bu & (bu - 1)) == 0) au & (bu - 1) else au % bu;
            return .{ .bits = @bitCast(@as(f64, @floatFromInt(r))) };
        }
    }
    return slowRemainderVal(a, b);
}

/// The own data property `key` of `o` (shaped: kind 1, dict: kind 6) goes into the cache.
/// True when `o` has `key` as an own property, cacheable or not: the caller stops there.
fn populateOwnHit(rt: *Runtime, p: *const Proto, pc: u32, o: *const heap.Object, key: heap.PropKey, atom: *heap.String) bool {
    if (o.props == .shaped) {
        const leaf = o.props.shaped.shape orelse return false;
        const s = leaf.find(key) orelse return false;
        insertPropIc(rt, p, pc, .{
            .shape_id = o.props.shapeId(),
            .proto_shape_id = 0,
            .atom_addr = @intFromPtr(atom),
            .slot = s.slot,
            .kind = 1,
        });
        return true;
    }
    const idx = o.props.dict.getIndex(key) orelse return false;
    const prop = o.props.dict.values()[idx];
    if (!prop.is_accessor and idx <= std.math.maxInt(u16) and o.dict_version != 0) {
        insertPropIc(rt, p, pc, .{
            .shape_id = o.dict_version,
            .proto_shape_id = 0,
            .atom_addr = @intFromPtr(atom),
            .slot = @intCast(idx),
            .kind = 6,
        });
    }
    return true;
}

/// `Array.isArray`, `Object.keys`, ...: a native's statics live on its namespace object.
/// Only own data hits are cached; `name`/`length` (virtual) and misses (Unsupported per
/// D39, then Function.prototype) take the slow path.
noinline fn fastGetNativeStatic(rt: *Runtime, p: *const Proto, pc: u32, base: Value, atom: *heap.String) ?Value {
    if (isLengthAtom(atom) or isNameAtom(atom)) return null;
    const ns = (builtins.namespaceObject(rt, base.asNative()) catch return null) orelse return null;
    ns.obj.checkLive();
    const atom_addr = @intFromPtr(atom);
    const sid = objVersion(ns);
    for (propIcBucket(rt, p, pc)) |ic| {
        if (ic.kind != 1 and ic.kind != 6) continue;
        if (matchGetPropIc(ns, atom_addr, sid, ic)) |v| return v;
    }
    return null;
}

inline fn isNameAtom(atom: *const heap.String) bool {
    const u = atom.units;
    return u.len == 4 and u[0] == 'n' and u[1] == 'a' and u[2] == 'm' and u[3] == 'e';
}

/// `-Dop-profile`: opcode names for the dump, and a property-cache miss at (function, pc).
const op_names: [Op.count][]const u8 = blk: {
    var names: [Op.count][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = @tagName(@as(Op, @fromBackingInt(@as(u8, @intCast(i)))));
    break :blk names;
};

fn profileMiss(p: *const Proto, pc: u32, atom: *heap.String, set: bool) void {
    const pf = op_profile.active orelse return;
    pf.miss(@intFromPtr(p), if (p.name.len > 0) p.name else p.inferred_name, pc, atom.units, set);
}
