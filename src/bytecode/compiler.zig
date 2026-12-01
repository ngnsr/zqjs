//! AST + Resolution → Proto tree (bytecode.zig). One pass per function.
//!
//! The code must do exactly what the tree-walker (interp/treewalk.zig, the oracle)
//! does, in the same order. Each case below names the order it reproduces.
//!
//! Stack depth is tracked while emitting (`depth`, `max_stack`). Structured control
//! flow means every jump lands where the depth equals the jump's, so one running
//! counter is exact; the verifier recomputes it independently over the control-flow
//! graph and must agree.
//!
//! No unreachable code is emitted. `stmt` returns whether control can reach the end
//! of the statement, and code that cannot be reached (after `break`, `continue` or
//! `return`, after an `if` whose branches all leave, after `for (;;)` with no `break`)
//! is skipped. Besides keeping the disassembly honest, this is what makes "verifier
//! max == compiler max" a checkable invariant: the verifier only sees reachable code.
//!
//! Captured bindings (M6, DESIGN_DECISIONS D36): a binding the resolver marked
//! `captured` lives in a cell in its slot. Its scope entry emits `new_cell` (fresh cells
//! on every execution of the scope), and every access uses the *_cell instructions; a
//! binding of an enclosing function is reached through the closure (*_capture).
//!
//! Recursion is bounded by the AST depth limit, as in the tree-walker.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../frontend/ast.zig");
const Resolution = @import("../frontend/resolver.zig").Resolution;
const Diagnostic = @import("../frontend/diag.zig").Diagnostic;
const Limits = @import("../limits.zig").Limits;
const Limit = @import("../limits.zig").Limit;
const Heap = @import("../runtime/heap.zig").Heap;
const heap_mod = @import("../runtime/heap.zig");
const bigint_mod = @import("../runtime/bigint.zig");
const Value = @import("../runtime/value.zig").Value;
const bc = @import("bytecode.zig");
const Op = bc.Op;
const Proto = bc.Proto;

pub const Error = error{ LimitExceeded, OutOfMemory };

pub const CompileOptions = struct {
    repl: bool = false,
    top_level_await: bool = false,
    is_module: bool = false,
    source_name: []const u8 = "",
    source: []const u8 = "",
};

/// Compiles a resolved script. String constants are allocated on `heap` (see Proto for
/// ownership); everything else with `gpa`. On LimitExceeded, `diag` says which limit
/// and where. On any error nothing is leaked and the heap is as before.
pub fn compile(gpa: Allocator, heap: *Heap, script: ast.Script, res: Resolution, limits: Limits, diag: *Diagnostic) Error!Proto {
    return compileWithOptions(gpa, heap, script, res, limits, .{}, diag);
}

pub fn compileWithOptions(gpa: Allocator, heap: *Heap, script: ast.Script, res: Resolution, limits: Limits, options: CompileOptions, diag: *Diagnostic) Error!Proto {
    const heap_mark = heap.mark();
    errdefer heap.rollback(heap_mark);
    var line_starts: std.ArrayList(u32) = .empty;
    defer line_starts.deinit(gpa);
    if (options.source.len > 0) {
        try line_starts.append(gpa, 0);
        for (options.source, 0..) |b, i| {
            if (b == '\n') try line_starts.append(gpa, @intCast(i + 1));
        }
    }
    var shared: Shared = .{
        .gpa = gpa,
        .heap = heap,
        .res = res,
        .limits = limits,
        .options = options,
        .diag = diag,
        .script_strict = script.is_strict or options.is_module,
        .line_starts = line_starts.items,
    };
    return shared.proto(.script, null, script.statements);
}

/// State shared by the compilers of all functions of one script.
const Shared = struct {
    gpa: Allocator,
    heap: *Heap,
    res: Resolution,
    limits: Limits,
    options: CompileOptions = .{},
    diag: *Diagnostic,
    script_strict: bool = false,
    /// Precomputed byte offsets of each 1-based line start in `options.source` (compile-time only).
    line_starts: []const u32 = &.{},
    /// Code bytes of all Protos so far (Limits.max_code_bytes bounds the whole script).
    code_bytes: usize = 0,

    fn locateOffset(s: *const Shared, offset: u32) struct { line: u32, col: u32 } {
        const starts = s.line_starts;
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= offset) lo = mid else hi = mid;
        }
        return .{ .line = @intCast(lo + 1), .col = offset -| starts[lo] + 1 };
    }

    /// Compiles one script or function into a Proto (and, recursively, its functions).
    fn proto(s: *Shared, kind: @FieldType(Proto, "kind"), f: ?*const ast.Function, body: []const ast.Stmt) Error!Proto {
        var c: Compiler = .{
            .s = s,
            .function = if (f) |func| func.id else 0,
            .is_async_generator = if (f) |func| func.is_async and func.is_generator else false,
        };
        defer c.deinit();

        if (f) |func| {
            // A named expression's own name: the running closure (visible to parameter defaults).
            if (func.kind == .expression) if (func.name) |n| {
                if (c.binding(n.binding).captured) try c.emit(.new_cell, &.{c.slotOf(n.binding)});
                try c.emit(.push_callee, &.{});
                try c.initBinding(n.binding);
            };
            const fn_info = c.s.res.functions[func.id];
            if (fn_info.is_simple_params) {
                // Parameters arrive as plain values; box the captured ones before `make_arguments`
                // so sloppy mapped arguments can share the exact same parameter Cells.
                for (func.params) |p| {
                    const b = p.pattern.data.binding.binding;
                    if (c.binding(b).captured) {
                        try c.emit(.box_local, &.{c.slotOf(b)});
                    } else {
                        c.markSlotInit(c.slotOf(b));
                    }
                }
            }
            if (fn_info.arguments_binding) |ab| {
                if (c.binding(ab).captured) try c.emit(.new_cell, &.{c.slotOf(ab)});
                try c.emit(.make_arguments, &.{});
                try c.initBinding(ab);
            }
            if (!func.is_arrow) if (fn_info.this_binding) |tb| {
                try c.emit(.new_cell, &.{c.slotOf(tb)});
            };
            if (!func.is_arrow) if (fn_info.new_target_binding) |ntb| {
                if (c.binding(ntb).captured) {
                    try c.emit(.box_local, &.{c.slotOf(ntb)});
                } else {
                    c.markSlotInit(c.slotOf(ntb));
                }
            };
            if (!fn_info.is_simple_params) {
                for (func.params) |p| try c.enterPatternBindings(p.pattern);
                for (func.params, 0..) |p, i| {
                    if (p.is_rest) {
                        try c.emit(.rest_array, &.{@intCast(i)});
                    } else {
                        try c.emit(.get_arg, &.{@intCast(i)});
                        if (p.default) |def| {
                            const skip = try c.jumpIfNotUndefined();
                            try c.emit(.pop, &.{});
                            try c.expr(def);
                            c.patch(skip, c.here());
                        }
                    }
                    try c.bindPattern(p.pattern, .init);
                }
            }
            // Parameters bind on the call; the generator object is returned here (D67).
            if (func.is_generator) try c.emit(.generator_start, &.{});
        }
        // Hoisted `var` bindings start as `undefined` (fresh cell if captured) before any statement runs.
        for (c.s.res.functions[c.function].var_bindings) |vb| {
            const b = c.binding(vb);
            if (b.repl_index != null) continue;
            if (b.global_name) |gname| {
                try c.emit(.define_global_var, &.{try c.name(gname)});
                continue;
            }
            const sl = c.slotOf(vb);
            if (b.captured) {
                try c.emit(.new_cell, &.{sl});
                try c.emit(.push_undefined, &.{});
                try c.emit(.init_cell, &.{sl});
            } else {
                try c.emit(.push_undefined, &.{});
                try c.emit(.init_local, &.{sl});
                c.markSlotInit(sl);
            }
        }
        const completes = try c.statementsImpl(body, .{ .start = 0, .end = 0 }, kind == .script and s.options.repl, kind == .function);
        if (completes) switch (kind) {
            .script => if (s.options.top_level_await) {
                try c.emit(.push_undefined, &.{});
                try c.emit(.@"return", &.{});
            } else {
                try c.emit(.halt, &.{});
            },
            .function => {
                try c.emit(.push_undefined, &.{});
                try c.emit(.@"return", &.{});
            },
        };
        return c.finish(kind, f);
    }
};

const Loop = struct {
    /// Offsets of the operands of `break` jumps, patched to the loop's end.
    breaks: std.ArrayList(u32) = .empty,
    /// Same for `continue`, patched to the loop's continue point.
    continues: std.ArrayList(u32) = .empty,
    /// Set for `for...of` loops so `return`/outer jumps close the iterator.
    iter_slot: ?u32 = null,
    /// `for await`: closing awaits `return()`'s result (AsyncIteratorClose, D68).
    is_await: bool = false,
};

const JumpTarget = union(enum) {
    loop_break: *Loop,
    loop_continue: *Loop,
    switch_break: *std.ArrayList(u32),

    fn eql(a: JumpTarget, b: JumpTarget) bool {
        return switch (a) {
            .loop_break => |pa| b == .loop_break and pa == b.loop_break,
            .loop_continue => |pa| b == .loop_continue and pa == b.loop_continue,
            .switch_break => |pa| b == .switch_break and pa == b.switch_break,
        };
    }

    fn append(self: JumpTarget, gpa: std.mem.Allocator, j: u32) !void {
        switch (self) {
            .loop_break => |l| try l.breaks.append(gpa, j),
            .loop_continue => |l| try l.continues.append(gpa, j),
            .switch_break => |s| try s.append(gpa, j),
        }
    }
};

const FinallyContext = struct {
    kind_slot: u32,
    val_slot: u32,
    to_finally: std.ArrayList(u32) = .empty,
    jumps: std.ArrayList(JumpTarget) = .empty,
    has_return: bool = false,

    fn deinit(fc: *FinallyContext, gpa: std.mem.Allocator) void {
        fc.to_finally.deinit(gpa);
        fc.jumps.deinit(gpa);
    }

    fn addJump(fc: *FinallyContext, gpa: std.mem.Allocator, jt: JumpTarget) !u32 {
        for (fc.jumps.items, 0..) |existing, i| {
            if (existing.eql(jt)) return @intCast(3 + i);
        }
        try fc.jumps.append(gpa, jt);
        return @intCast(3 + fc.jumps.items.len - 1);
    }
};

const LabelTarget = struct {
    name: []const u8,
    breaks: std.ArrayList(u32) = .empty,
    loop: ?*Loop = null,
};

const ControlContext = union(enum) {
    loop: *Loop,
    @"switch": *std.ArrayList(u32),
    label: *LabelTarget,
    finally_region: *FinallyContext,
    finally_body: *FinallyContext,
    iter_cleanup: u32,
};

const BigIntIndexCtx = struct {
    pub fn hash(_: @This(), b: *const heap_mod.BigInt) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(&.{@intFromBool(b.negative)});
        hasher.update(std.mem.sliceAsBytes(b.limbs));
        return hasher.final();
    }
    pub fn eql(_: @This(), a: *const heap_mod.BigInt, b: *const heap_mod.BigInt) bool {
        return a.negative == b.negative and std.mem.eql(u64, a.limbs, b.limbs);
    }
};

/// The compiler of one function (or the script).
const Compiler = struct {
    s: *Shared,
    /// Resolution.functions index of the function being compiled.
    function: u32,
    /// `yield` and `return e` await their operand; `yield*` is async (D68).
    is_async_generator: bool = false,
    /// Bitset of local slots 0..63 guaranteed initialized on all paths reaching the current PC (M54).
    init_slots: u64 = 0,

    code: std.ArrayList(u8) = .empty,
    consts: std.ArrayList(Value) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    functions: std.ArrayList(Proto) = .empty,
    handlers: std.ArrayList(Proto.ExceptionHandler) = .empty,
    templates: std.ArrayList(Proto.TemplateSite) = .empty,
    line_table: std.ArrayList(Proto.LineEntry) = .empty,
    last_line: u32 = 0,
    last_col: u32 = 0,
    // Deduplication. Numbers by bit pattern, so 0 and -0 stay distinct and every NaN
    // literal (there is only one bit pattern the lexer produces) shares one entry.
    number_index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    // Strings by content; keys are the literals' UTF-16 units as bytes, which live in
    // the AST arena for the whole compilation.
    string_index: std.StringHashMapUnmanaged(u32) = .empty,
    bigint_index: std.HashMapUnmanaged(*const heap_mod.BigInt, u32, BigIntIndexCtx, std.hash_map.default_max_load_percentage) = .empty,
    name_index: std.StringHashMapUnmanaged(u32) = .empty,

    depth: u32 = 0,
    max_stack: u32 = 0,
    temp_depth: u32 = 0,
    max_temp: u32 = 0,
    /// Active control contexts (loops, switches, finally regions/bodies), innermost last.
    controls: std.ArrayList(ControlContext) = .empty,
    /// Span of the statement being compiled, for limit diagnostics.
    span: ast.Span = .{ .start = 0, .end = 0 },

    /// Frees everything not handed over by `finish` (all of it, after an error).
    fn deinit(c: *Compiler) void {
        const gpa = c.s.gpa;
        c.number_index.deinit(gpa);
        c.string_index.deinit(gpa);
        c.bigint_index.deinit(gpa);
        c.name_index.deinit(gpa);
        c.code.deinit(gpa);
        c.consts.deinit(gpa);
        for (c.names.items) |n| gpa.free(n);
        c.names.deinit(gpa);
        for (c.functions.items) |*f| f.deinit(gpa);
        c.functions.deinit(gpa);
        c.handlers.deinit(gpa);
        for (c.templates.items) |t| {
            gpa.free(t.cooked);
            gpa.free(t.raw);
        }
        c.templates.deinit(gpa);
        c.line_table.deinit(gpa);
        c.controls.deinit(gpa);
    }

    /// Moves everything into a Proto. On failure nothing has moved, so `deinit` still
    /// frees it all.
    fn finish(c: *Compiler, kind: @FieldType(Proto, "kind"), f: ?*const ast.Function) Error!Proto {
        const gpa = c.s.gpa;
        const info = c.s.res.functions[c.function];
        const captures = try gpa.alloc(Proto.Capture, info.captures.len);
        errdefer gpa.free(captures);
        for (info.captures, captures) |from, *to| to.* = switch (from.from) {
            .parent_slot => |i| .{ .from = .parent_slot, .index = i },
            .parent_capture => |i| .{ .from = .parent_capture, .index = i },
        };
        const fn_name: []const u8 = if (f) |func| (if (func.name) |n| n.name else "") else "";
        const name_copy = try gpa.dupe(u8, fn_name);
        errdefer gpa.free(name_copy);
        const inferred_src: []const u8 = if (f) |func| func.inferred_name else "";
        const inferred_copy: []const u8 = if (inferred_src.len > 0) try gpa.dupe(u8, inferred_src) else "";
        errdefer if (inferred_copy.len > 0) gpa.free(inferred_copy);
        // Exact-size slices, allocated before anything is moved out of the lists.
        const code = try gpa.dupe(u8, c.code.items);
        errdefer gpa.free(code);
        try threadJumps(gpa, code);
        const consts = try gpa.dupe(Value, c.consts.items);
        errdefer gpa.free(consts);
        const names = try gpa.dupe([]const u8, c.names.items);
        errdefer gpa.free(names);
        const name_atoms = try gpa.alloc(*@import("../runtime/heap.zig").String, c.names.items.len);
        errdefer gpa.free(name_atoms);
        for (c.names.items, 0..) |n, i| {
            name_atoms[i] = c.s.heap.internUtf8(n) catch |e| switch (e) {
                error.LimitExceeded => return c.limit(c.s.heap.limit_hit.?),
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        const handlers = try gpa.dupe(Proto.ExceptionHandler, c.handlers.items);
        errdefer gpa.free(handlers);
        const source_name: []const u8 = if (c.s.options.source_name.len > 0) try gpa.dupe(u8, c.s.options.source_name) else "";
        errdefer if (source_name.len > 0) gpa.free(source_name);
        const line_table: []const Proto.LineEntry = if (c.line_table.items.len > 0) try gpa.dupe(Proto.LineEntry, c.line_table.items) else &.{};
        errdefer if (line_table.len > 0) gpa.free(line_table);
        const functions = try gpa.dupe(Proto, c.functions.items);
        errdefer gpa.free(functions);
        const templates = try c.templates.toOwnedSlice(gpa);
        // Ownership of names and nested Protos has moved: don't free them twice.
        c.names.clearRetainingCapacity();
        c.functions.clearRetainingCapacity();
        const is_arrow = if (f) |func| func.is_arrow else false;
        const is_async = if (f) |func| func.is_async or func.is_generator else c.s.options.top_level_await;
        const is_class_constructor = if (f) |func| func.is_class_constructor else false;
        const slot_count = info.slot_count + c.max_temp;
        const new_target_slot = if (f != null and !f.?.is_arrow and info.new_target_binding != null) c.slotOf(info.new_target_binding.?) else null;
        const fast_call_arity: u8 = if (!is_async and !is_class_constructor and !is_arrow and info.param_slot == 0 and new_target_slot == null and info.param_count == slot_count and slot_count <= 2)
            @intCast(slot_count)
        else
            255;

        return .{
            .kind = kind,
            .is_arrow = is_arrow,
            .is_async = is_async,
            .is_generator = if (f) |func| func.is_generator else false,
            .is_async_generator = if (f) |func| func.is_async and func.is_generator else false,
            .is_method = if (f) |func| func.is_method else false,
            .is_class_constructor = is_class_constructor,
            .is_strict = if (f) |func| func.is_strict else c.s.script_strict,
            .has_mapped_arguments = if (f) |func| (!func.is_strict and !func.is_arrow and info.is_simple_params) else false,
            .has_super_ctor = if (f) |func| func.has_super_ctor else false,
            .has_home_object = if (f) |func| func.has_home_object else false,
            .fast_call_arity = fast_call_arity,
            .length = if (f) |func| func.length else 0,
            .name = name_copy,
            .inferred_name = inferred_copy,
            .code = code,
            .consts = consts,
            .names = names,
            .name_atoms = name_atoms,
            .slot_count = slot_count,
            .max_stack = c.max_stack,
            .param_count = info.param_count,
            .param_slot = info.param_slot,
            .this_slot = if (f != null and !f.?.is_arrow and info.this_binding != null) c.slotOf(info.this_binding.?) else null,
            .lexical_this_capture = info.lexical_this_capture,
            .new_target_slot = new_target_slot,
            .captures = captures,
            .functions = functions,
            .handlers = handlers,
            .templates = templates,
            .repl_count = @intCast(c.s.res.repl_bindings.len),
            .is_module = if (f == null) c.s.options.is_module else false,
            .source_name = source_name,
            .line_table = line_table,
        };
    }

    fn binding(c: *const Compiler, b: u32) Resolution.Binding {
        return c.s.res.bindings[b];
    }

    fn slotOf(c: *const Compiler, b: u32) u32 {
        return c.s.res.bindings[b].slot;
    }

    fn limit(c: *Compiler, which: Limit) Error {
        c.s.diag.* = .{ .detail = .{ .limit_exceeded = which }, .start = c.span.start, .end = c.span.end };
        return error.LimitExceeded;
    }

    // ---- emission

    /// Appends an instruction and applies its stack effect.
    fn emit(c: *Compiler, op: Op, operands: []const u32) Error!void {
        const info = op.info();
        std.debug.assert(operands.len == info.operands.len);
        if (c.s.code_bytes + op.size() > c.s.limits.max_code_bytes) return c.limit(.code_bytes);
        if (c.s.line_starts.len > 0) {
            const loc = c.s.locateOffset(c.span.start);
            if (loc.line != c.last_line or loc.col != c.last_col) {
                try c.line_table.append(c.s.gpa, .{ .pc = c.here(), .line = loc.line, .col = loc.col });
                c.last_line = loc.line;
                c.last_col = loc.col;
            }
        }
        try c.code.ensureUnusedCapacity(c.s.gpa, op.size());
        c.code.appendAssumeCapacity(@backingInt(op));
        for (operands) |x| c.code.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, x)));
        c.s.code_bytes += op.size();

        const argc: u32 = if (info.operands.len > 0 and info.operands[0] == .argc) operands[0] else 0;
        c.depth -= @intCast(op.popsWith(argc)); // underflow here is a compiler bug (safety-checked)
        c.depth += info.pushes;
        c.max_stack = @max(c.max_stack, c.depth);
    }

    fn here(c: *const Compiler) u32 {
        return @intCast(c.code.items.len); // < max_code_bytes < 4 GiB
    }

    /// Emits a forward jump and returns the offset of its target operand, to `patch`.
    fn jumpForward(c: *Compiler, op: Op) Error!u32 {
        try c.emit(op, &.{0});
        return c.here() - 4;
    }

    fn patch(c: *Compiler, operand: u32, target: u32) void {
        std.mem.writeInt(u32, c.code.items[operand..][0..4], target, .little);
    }

    /// Threads jumps whose target is an unconditional `jump` directly to the final destination,
    /// only when the intermediate `jump` remains reachable by fallthrough (preserving zero
    /// unreachable instructions) and without turning a backward jump into a forward jump
    /// (preserving loop safepoint checks).
    fn threadJumps(gpa: Allocator, code: []u8) Error!void {
        if (code.len == 0) return;
        const fallthrough = try gpa.alloc(bool, code.len);
        defer gpa.free(fallthrough);
        @memset(fallthrough, false);

        var pc: usize = 0;
        while (pc < code.len) {
            const op: Op = @fromBackingInt(@intCast(code[pc]));
            const next_pc = pc + op.size();
            if (next_pc < code.len) {
                switch (op) {
                    .jump, .@"return", .throw, .halt => {},
                    else => fallthrough[next_pc] = true,
                }
            }
            pc = next_pc;
        }

        pc = 0;
        while (pc < code.len) {
            const op: Op = @fromBackingInt(@intCast(code[pc]));
            const sz = op.size();
            switch (op) {
                .jump,
                .jump_if_false,
                .jump_if_true,
                .lt_jump_if_false,
                .le_jump_if_false,
                .gt_jump_if_false,
                .ge_jump_if_false,
                .strict_eq_jump_if_false,
                .strict_ne_jump_if_false,
                .lt_local_const_jif,
                .le_local_const_jif,
                .strict_eq_local_const_jif,
                .strict_ne_local_const_jif,
                => {
                    const orig_tgt = std.mem.readInt(u32, code[pc + 1 ..][0..4], .little);
                    const was_back = orig_tgt <= pc;
                    var tgt = orig_tgt;
                    var hops: u8 = 0;
                    while (hops < 16 and tgt < code.len and fallthrough[tgt]) : (hops += 1) {
                        const top: Op = @fromBackingInt(@intCast(code[tgt]));
                        if (top != .jump) break;
                        const next_tgt = std.mem.readInt(u32, code[tgt + 1 ..][0..4], .little);
                        if (next_tgt == tgt) break;
                        if (was_back and next_tgt > pc) break;
                        tgt = next_tgt;
                    }
                    if (tgt != orig_tgt) {
                        std.mem.writeInt(u32, code[pc + 1 ..][0..4], tgt, .little);
                    }
                },
                else => {},
            }
            pc += sz;
        }
    }

    // ---- pools

    fn constant(c: *Compiler, v: Value) Error!u32 {
        if (c.consts.items.len >= c.s.limits.max_constants) return c.limit(.constants);
        try c.consts.append(c.s.gpa, v);
        return @intCast(c.consts.items.len - 1);
    }

    fn number(c: *Compiler, n: f64) Error!u32 {
        const gop = try c.number_index.getOrPut(c.s.gpa, @bitCast(n));
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = c.number_index.remove(@bitCast(n));
        gop.value_ptr.* = try c.constant(Value.fromNumber(n));
        return gop.value_ptr.*;
    }

    fn string(c: *Compiler, units: []const u16) Error!u32 {
        const key = std.mem.sliceAsBytes(units);
        const gop = try c.string_index.getOrPut(c.s.gpa, key);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = c.string_index.remove(key);
        if (c.consts.items.len >= c.s.limits.max_constants) return c.limit(.constants);
        const str = c.s.heap.newString(&.{.{ .utf16 = units }}) catch |e| switch (e) {
            error.LimitExceeded => return c.limit(c.s.heap.limit_hit.?),
            error.OutOfMemory => return error.OutOfMemory,
        };
        // On a later failure the string is freed by the heap rollback in `compile`.
        gop.key_ptr.* = std.mem.sliceAsBytes(str.units);
        gop.value_ptr.* = try c.constant(Value.fromString(str));
        return gop.value_ptr.*;
    }

    fn bigintConst(c: *Compiler, raw: []const u8) Error!u32 {
        if (c.consts.items.len >= c.s.limits.max_constants) return c.limit(.constants);
        const b = bigint_mod.parseLiteralToHeap(c.s.heap, c.s.gpa, c.s.limits.max_bigint_bits, raw) catch |e| switch (e) {
            error.LimitExceeded => return c.limit(c.s.heap.limit_hit orelse .heap_bytes),
            error.OutOfMemory => return error.OutOfMemory,
        };
        const gop = try c.bigint_index.getOrPut(c.s.gpa, b);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = c.bigint_index.remove(b);
        gop.value_ptr.* = try c.constant(Value.fromBigInt(b));
        return gop.value_ptr.*;
    }

    fn name(c: *Compiler, text: []const u8) Error!u32 {
        const gop = try c.name_index.getOrPut(c.s.gpa, text);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = c.name_index.remove(text);
        if (c.names.items.len >= c.s.limits.max_constants) return c.limit(.constants);
        try c.names.ensureUnusedCapacity(c.s.gpa, 1);
        const copy = try c.s.gpa.dupe(u8, text);
        c.names.appendAssumeCapacity(copy);
        gop.key_ptr.* = copy; // the key must not point into the source after we return
        gop.value_ptr.* = @intCast(c.names.items.len - 1);
        return gop.value_ptr.*;
    }

    // ---- statements

    /// Statements of a script, function body or block, in order, stopping after one
    /// that cannot complete normally. Scope entry first, like the tree-walker: all
    /// let/const of the scope enter the TDZ (fresh cells for captured ones), then the
    /// function declarations are created (hoisted and initialised).
    fn allocTemp(c: *Compiler) u32 {
        const info = c.s.res.functions[c.function];
        const slot = info.slot_count + c.temp_depth;
        c.temp_depth += 1;
        c.max_temp = @max(c.max_temp, c.temp_depth);
        return slot;
    }

    fn freeTemp(c: *Compiler) void {
        c.temp_depth -= 1;
    }

    /// Emits a jump to skip the default if the top of the stack is NOT `undefined`.
    /// Leaves the value on the stack in both branches.
    fn jumpIfNotUndefined(c: *Compiler) Error!u32 {
        try c.emit(.dup, &.{});
        try c.emit(.push_undefined, &.{});
        try c.emit(.strict_eq, &.{});
        return c.jumpForward(.jump_if_false);
    }

    fn statements(c: *Compiler, stmts: []const ast.Stmt, span: ast.Span) Error!bool {
        return c.statementsImpl(stmts, span, false, false);
    }

    fn statementsImpl(c: *Compiler, stmts: []const ast.Stmt, span: ast.Span, repl_top: bool, is_fn_body: bool) Error!bool {
        c.span = span;
        const is_module_top = c.function == 0 and c.s.options.is_module;
        const saved_init = c.init_slots;
        defer c.init_slots = saved_init;

        // Inside nested loops/blocks, skip dead `clear_local` for leading simple
        // non-captured `let`/`const` declarations whose pure, non-allocating initializers
        // cannot observe TDZ or trigger GC while the previous iteration's value is in the slot (M54).
        // At a function's top-level body (`is_fn_body`), `enterCall`/`initLocalsSlow` already
        // zeroed all non-parameter slots to `.uninit`, so every non-captured `clear_local` is dead.
        var skip_clear_prefix: usize = 0;
        if (!is_fn_body and (c.controls.items.len > 0 or c.function > 0)) {
            var has_hoisted = false;
            for (stmts) |s| switch (s.data) {
                .function, .class => {
                    has_hoisted = true;
                    break;
                },
                else => {},
            };
            if (!has_hoisted) {
                var pending_slots: u64 = 0;
                for (stmts) |s| switch (s.data) {
                    .declaration => |decl| if (decl.kind != .@"var") for (decl.declarators) |d| {
                        if (d.pattern.data == .binding) {
                            const b = d.pattern.data.binding.binding;
                            if (c.binding(b).repl_index == null and !c.binding(b).captured) {
                                const sl = c.slotOf(b);
                                if (sl < 64) pending_slots |= (@as(u64, 1) << @intCast(sl));
                            }
                        }
                    },
                    else => {},
                };
                for (stmts) |s| {
                    if (s.data != .declaration) break;
                    const decl = s.data.declaration;
                    if (decl.kind == .@"var") break;
                    var all_safe = true;
                    for (decl.declarators) |d| {
                        if (d.pattern.data != .binding or d.init == null) {
                            all_safe = false;
                            break;
                        }
                        const b = d.pattern.data.binding.binding;
                        if (c.binding(b).repl_index != null or c.binding(b).captured or c.slotOf(b) >= 64) {
                            all_safe = false;
                            break;
                        }
                        if (!c.isPureNoPendingTdz(d.init.?, pending_slots)) {
                            all_safe = false;
                            break;
                        }
                    }
                    if (!all_safe) break;
                    for (decl.declarators) |d| {
                        const sl = c.slotOf(d.pattern.data.binding.binding);
                        pending_slots &= ~(@as(u64, 1) << @intCast(sl));
                    }
                    skip_clear_prefix += 1;
                }
            }
        }

        for (stmts, 0..) |s, si| switch (s.data) {
            .declaration => |decl| if (decl.kind != .@"var" and si >= skip_clear_prefix) {
                for (decl.declarators) |d| try c.enterPatternBindingsImpl(d.pattern, is_fn_body);
            },
            .function => |f| {
                const b = c.binding(f.name.?.binding);
                if (b.repl_index == null and b.alias_of == null and b.captured) try c.emit(.new_cell, &.{c.slotOf(f.name.?.binding)});
            },
            .class => |cls| try c.enterBinding(cls.name.?.binding),
            else => {},
        };
        for (stmts) |s| switch (s.data) {
            .function => |f| {
                if (is_module_top) {
                    _ = try c.compileTopFunction(f);
                } else {
                    try c.closure(f);
                    try c.initBinding(f.name.?.binding);
                }
            },
            .export_decl => |exp| switch (exp) {
                .function => |f| {
                    _ = try c.compileTopFunction(f);
                },
                .default_function => |df| {
                    _ = try c.compileTopFunction(df.func);
                },
                else => {},
            },
            else => {},
        };
        for (stmts, 0..) |s, idx| {
            if (repl_top and idx + 1 == stmts.len and s.data == .expression) {
                c.span = s.span;
                try c.expr(s.data.expression);
                if (c.s.options.top_level_await) {
                    try c.emit(.@"return", &.{});
                    return false;
                }
                try c.emit(.save_repl_result, &.{});
                continue;
            }
            if (!try c.stmt(s)) return false;
        }
        return true;
    }

    fn enterPatternBindings(c: *Compiler, pat: *const ast.Pattern) Error!void {
        return c.enterPatternBindingsImpl(pat, false);
    }

    fn enterPatternBindingsImpl(c: *Compiler, pat: *const ast.Pattern, slots_already_uninit: bool) Error!void {
        switch (pat.data) {
            .binding => |d| {
                if (slots_already_uninit and c.binding(d.binding).repl_index == null and c.binding(d.binding).global_name == null and !c.binding(d.binding).captured) {
                    c.clearSlotInit(c.slotOf(d.binding));
                    return;
                }
                try c.enterBinding(d.binding);
            },
            .target => {},
            .array => |arr| {
                for (arr.elems) |maybe| if (maybe) |el| try c.enterPatternBindingsImpl(el.pattern, slots_already_uninit);
                if (arr.rest) |r| try c.enterPatternBindingsImpl(r, slots_already_uninit);
            },
            .object => |obj| {
                for (obj.props) |pr| try c.enterPatternBindingsImpl(pr.pattern, slots_already_uninit);
                if (obj.rest) |r| try c.enterPatternBindingsImpl(r, slots_already_uninit);
            },
        }
    }

    inline fn markSlotInit(c: *Compiler, slot: u32) void {
        if (slot < 64) c.init_slots |= (@as(u64, 1) << @intCast(slot));
    }

    inline fn clearSlotInit(c: *Compiler, slot: u32) void {
        if (slot < 64) c.init_slots &= ~(@as(u64, 1) << @intCast(slot));
    }

    inline fn isSlotInit(c: *const Compiler, slot: u32) bool {
        return slot < 64 and (c.init_slots & (@as(u64, 1) << @intCast(slot))) != 0;
    }

    /// True if `e` is a non-allocating expression that cannot observe any non-captured local
    /// binding in `pending_slots` (before its initializer runs). Allocating forms (`call`,
    /// `new_call`, `array`, `object`) are excluded so loop-body slots don't keep the previous
    /// iteration's heap object rooted across the next iteration's allocation.
    fn isPureNoPendingTdz(c: *const Compiler, e: *const ast.Expr, pending_slots: u64) bool {
        return switch (e.data) {
            .number, .string, .boolean, .null, .bigint, .this => true,
            .identifier => |ref| switch (c.s.res.refs[ref.id]) {
                .local => |b| blk: {
                    if (c.binding(b).captured) break :blk true;
                    const sl = c.slotOf(b);
                    break :blk sl >= 64 or (pending_slots & (@as(u64, 1) << @intCast(sl))) == 0;
                },
                .global, .capture => true,
                else => false,
            },
            .unary => |u| u.op != .typeof and c.isPureNoPendingTdz(u.operand, pending_slots),
            .binary => |b| c.isPureNoPendingTdz(b.lhs, pending_slots) and c.isPureNoPendingTdz(b.rhs, pending_slots),
            .conditional => |cond| c.isPureNoPendingTdz(cond.cond, pending_slots) and
                c.isPureNoPendingTdz(cond.then_expr, pending_slots) and
                c.isPureNoPendingTdz(cond.else_expr, pending_slots),
            .member => |m| c.isPureNoPendingTdz(m.object, pending_slots) and switch (m.key) {
                .computed => |k| c.isPureNoPendingTdz(k, pending_slots),
                else => true,
            },
            else => false,
        };
    }

    /// The binding's scope is being entered: TDZ (a fresh cell if captured).
    fn enterBinding(c: *Compiler, b: u32) Error!void {
        if (c.binding(b).repl_index != null or c.binding(b).global_name != null) return;
        const sl = c.slotOf(b);
        c.clearSlotInit(sl);
        try c.emit(if (c.binding(b).captured) .new_cell else .clear_local, &.{sl});
    }

    /// Pops the top of the stack into binding `b` of this function (no TDZ/const check).
    fn initBinding(c: *Compiler, b: u32) Error!void {
        if (c.binding(b).repl_index) |repl_idx| {
            try c.emit(.init_repl, &.{repl_idx});
            return;
        }
        if (c.binding(b).global_name) |gname| {
            try c.emit(.set_global, &.{try c.name(gname)});
            try c.emit(.pop, &.{});
            return;
        }
        const sl = c.slotOf(b);
        if (c.binding(b).captured) {
            try c.emit(.init_cell, &.{sl});
        } else {
            try c.emit(.init_local, &.{sl});
            c.markSlotInit(sl);
        }
    }

    fn declare(c: *Compiler, decl: ast.Declaration) Error!void {
        for (decl.declarators) |d| {
            // Hoisted `var x;` without an initializer is a no-op (must not clobber an existing value).
            if (decl.kind == .@"var" and d.init == null) continue;
            if (d.init) |init| try c.expr(init) else try c.emit(.push_undefined, &.{});
            try c.bindPattern(d.pattern, .init);
        }
    }

    /// Compiles a nested function and appends its Proto without emitting `make_closure`
    /// (used for module top-level functions hoisted at Link time, D72).
    fn compileTopFunction(c: *Compiler, f: *const ast.Function) Error!u32 {
        const outer_span = c.span;
        var child = try c.s.proto(.function, f, f.body);
        {
            errdefer child.deinit(c.s.gpa);
            try c.functions.append(c.s.gpa, child);
        }
        c.span = outer_span;
        return @intCast(c.functions.items.len - 1);
    }

    /// `make_closure` for a nested function, compiling it first.
    fn closure(c: *Compiler, f: *const ast.Function) Error!void {
        const idx = try c.compileTopFunction(f);
        try c.emit(.make_closure, &.{idx});
    }

    /// Returns whether control can reach the end of the statement.
    fn stmt(c: *Compiler, s: ast.Stmt) Error!bool {
        c.span = s.span;
        switch (s.data) {
            .empty, .function => {}, // functions were created on entry to the body
            .expression => |e| try c.exprDiscard(e),
            .declaration => |decl| try c.declare(decl),
            .class => |cls| {
                try c.compileClass(cls, false);
                try c.initBinding(cls.name.?.binding);
            },
            .block => |stmts| return c.statements(stmts, s.span),
            .@"return" => |v| {
                if (v) |e| {
                    if (!c.is_async_generator and !c.hasReturnCleanup() and e.data == .conditional) {
                        try c.compileReturnConditional(e.data.conditional);
                        return false;
                    }
                    try c.expr(e);
                    if (c.is_async_generator) try c.emit(.await, &.{}); // D68
                } else try c.emit(.push_undefined, &.{});
                try c.emitReturn();
                return false;
            },
            .throw => |e| {
                try c.expr(e);
                try c.emit(.throw, &.{});
                return false;
            },
            .@"try" => |t| return c.compileTry(t, s.span),
            .@"if" => |i| {
                var to_else: std.ArrayList(u32) = .empty;
                defer to_else.deinit(c.s.gpa);
                try c.compileJumpIfFalse(i.cond, &to_else);
                const saved_init = c.init_slots;
                const then_completes = try c.stmt(i.then.*);
                c.init_slots = saved_init;
                const e = i.@"else" orelse {
                    c.patchAll(to_else.items, c.here());
                    return true;
                };
                const to_end = if (then_completes) try c.jumpForward(.jump) else null;
                c.patchAll(to_else.items, c.here());
                const else_completes = try c.stmt(e.*);
                c.init_slots = saved_init;
                if (to_end) |j| c.patch(j, c.here());
                return then_completes or else_completes;
            },
            .@"while" => |w| {
                const saved_init = c.init_slots;
                defer c.init_slots = saved_init;
                // top: cond; jump_if_false end; body; jump top; end:
                var loop: Loop = .{};
                defer c.deinitLoop(&loop);
                c.attachLabelsToLoop(&loop);
                c.attachLabelsToLoop(&loop);
                const top = c.here();
                var to_end: std.ArrayList(u32) = .empty;
                defer to_end.deinit(c.s.gpa);
                try c.compileJumpIfFalse(w.cond, &to_end);
                if (try c.loopBody(&loop, w.body.*)) try c.emit(.jump, &.{top});
                c.patchAll(to_end.items, c.here());
                for (loop.continues.items) |j| c.patch(j, top);
                for (loop.breaks.items) |j| c.patch(j, c.here());
                return true; // the condition can be false
            },
            .do_while => |dw| {
                const saved_init = c.init_slots;
                defer c.init_slots = saved_init;
                // top: body; cont: cond; jump_if_true top; end:
                var loop: Loop = .{};
                defer c.deinitLoop(&loop);
                c.attachLabelsToLoop(&loop);
                c.attachLabelsToLoop(&loop);
                const top = c.here();
                const body_completes = try c.loopBody(&loop, dw.body.*);
                if (body_completes or loop.continues.items.len > 0) {
                    for (loop.continues.items) |j| c.patch(j, c.here());
                    try c.expr(dw.cond);
                    try c.emit(.jump_if_true, &.{top});
                }
                for (loop.breaks.items) |j| c.patch(j, c.here());
                return body_completes or loop.continues.items.len > 0 or loop.breaks.items.len > 0;
            },
            .@"switch" => |sw| return c.compileSwitch(sw),
            .@"for" => |f| {
                const saved_init = c.init_slots;
                defer c.init_slots = saved_init;
                // init; [copy]; top: [cond; jump_if_false end]; body;
                // cont: [copy]; [update; pop]; jump top; end:
                // `copy` gives captured `let` head bindings fresh cells per iteration
                // (CreatePerIterationEnvironment), as the tree-walker copies its record.
                var copies: []const ast.DeclItem = &.{};
                if (f.init) |init| switch (init) {
                    .declaration => |decl| {
                        if (decl.kind != .@"var") {
                            for (decl.declarators) |d| try c.enterPatternBindings(d.pattern);
                        }
                        try c.declare(decl);
                        if (decl.kind == .let) copies = decl.declarators;
                    },
                    .expression => |e| try c.exprDiscard(e),
                };
                try c.perIteration(copies);
                var loop: Loop = .{};
                defer c.deinitLoop(&loop);
                c.attachLabelsToLoop(&loop);
                c.attachLabelsToLoop(&loop);
                const top = c.here();
                var to_end: std.ArrayList(u32) = .empty;
                defer to_end.deinit(c.s.gpa);
                if (f.cond) |cond| try c.compileJumpIfFalse(cond, &to_end);
                const body_completes = try c.loopBody(&loop, f.body.*);
                // `continue` lands on the copy and the update, which still run (as in treewalk).
                if (body_completes or loop.continues.items.len > 0) {
                    for (loop.continues.items) |j| c.patch(j, c.here());
                    try c.perIteration(copies);
                    if (f.update) |u| try c.exprDiscard(u);
                    try c.emit(.jump, &.{top});
                }
                c.patchAll(to_end.items, c.here());
                for (loop.breaks.items) |j| c.patch(j, c.here());
                return f.cond != null or loop.breaks.items.len > 0;
            },
            .for_of => |f| {
                const saved_init = c.init_slots;
                defer c.init_slots = saved_init;
                // Store iterator in a hidden local slot so the operand stack stays empty
                // across `body` (preserving `return`/`try`/`break`/`continue` stack invariants).
                const loop_depth = c.depth;
                const iter_slot = c.allocTemp();
                defer c.freeTemp();

                var single_copy: [1]ast.DeclItem = undefined;
                var copies: []const ast.DeclItem = &.{};
                if (f.target == .declaration and f.target.declaration.kind != .@"var") {
                    const pat = f.target.declaration.pattern;
                    try c.enterPatternBindings(pat);
                    single_copy[0] = .{ .pattern = pat, .init = null, .span = pat.span };
                    copies = &single_copy;
                }
                try c.expr(f.iterable);
                try c.emit(if (f.is_await) .get_async_iter else .get_iter, &.{});
                try c.emit(.init_local, &.{iter_slot});
                var loop: Loop = .{ .iter_slot = iter_slot, .is_await = f.is_await };
                defer c.deinitLoop(&loop);
                c.attachLabelsToLoop(&loop);
                const top = c.here();
                try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                if (f.is_await) { // `for await` (D68): await each `next()` result
                    try c.emit(.async_iter_next, &.{});
                    try c.emit(.await, &.{});
                    try c.emit(.async_iter_result, &.{});
                } else try c.emit(.iter_next, &.{});
                const to_end = try c.jumpForward(.jump_if_true);
                const body_bind_start = c.here();
                switch (f.target) {
                    .declaration => |decl| {
                        try c.perIteration(copies);
                        try c.bindPattern(decl.pattern, .init);
                    },
                    .target => |t| {
                        try c.bindPattern(t, .assign);
                    },
                }
                const body_completes = try c.loopBody(&loop, f.body.*);
                const body_end = c.here();
                if (body_completes) try c.emit(.jump, &.{top});
                for (loop.continues.items) |j| c.patch(j, top);
                if (body_end > body_bind_start) {
                    const catch_pc = c.here();
                    c.depth = loop_depth + 1;
                    c.max_stack = @max(c.max_stack, c.depth);
                    try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                    if (f.is_await) try c.emitAsyncClose(true) else try c.emit(.iter_close_throw, &.{});
                    try c.emit(.clear_local, &.{iter_slot});
                    try c.emit(.throw, &.{});
                    try c.handlers.append(c.s.gpa, .{
                        .try_start = body_bind_start,
                        .try_end = body_end,
                        .catch_pc = catch_pc,
                        .stack_depth = loop_depth,
                        .has_binding = true,
                    });
                }
                if (loop.breaks.items.len > 0) {
                    c.depth = loop_depth;
                    for (loop.breaks.items) |j| c.patch(j, c.here());
                    try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                    if (f.is_await) try c.emitAsyncClose(false) else try c.emit(.iter_close, &.{});
                    const after_break = try c.jumpForward(.jump);
                    c.patch(to_end, c.here());
                    // At `to_end` (reached only from `jump_if_true` after `iter_next`), the
                    // stack holds `[undefined]` (`depth + 1` relative to body).
                    c.depth = loop_depth + 1;
                    try c.emit(.pop, &.{});
                    c.patch(after_break, c.here());
                } else {
                    c.patch(to_end, c.here());
                    c.depth = loop_depth + 1;
                    try c.emit(.pop, &.{});
                }
                try c.emit(.clear_local, &.{iter_slot});
                return true;
            },
            .for_in => |f| {
                const saved_init = c.init_slots;
                defer c.init_slots = saved_init;
                const loop_depth = c.depth;
                const iter_slot = c.allocTemp();
                defer c.freeTemp();

                var single_copy: [1]ast.DeclItem = undefined;
                var copies: []const ast.DeclItem = &.{};
                if (f.target == .declaration and f.target.declaration.kind != .@"var") {
                    const pat = f.target.declaration.pattern;
                    try c.enterPatternBindings(pat);
                    single_copy[0] = .{ .pattern = pat, .init = null, .span = pat.span };
                    copies = &single_copy;
                }
                try c.expr(f.object);
                try c.emit(.for_in_init, &.{});
                try c.emit(.init_local, &.{iter_slot});
                var loop: Loop = .{};
                defer c.deinitLoop(&loop);
                c.attachLabelsToLoop(&loop);
                const top = c.here();
                try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                try c.emit(.for_in_next, &.{});
                const to_end = try c.jumpForward(.jump_if_true);
                switch (f.target) {
                    .declaration => |decl| {
                        try c.perIteration(copies);
                        try c.bindPattern(decl.pattern, .init);
                    },
                    .target => |t| try c.bindPattern(t, .assign),
                }
                const body_completes = try c.loopBody(&loop, f.body.*);
                if (body_completes) try c.emit(.jump, &.{top});
                for (loop.continues.items) |j| c.patch(j, top);
                c.patch(to_end, c.here());
                c.depth = loop_depth + 1;
                try c.emit(.pop, &.{});
                for (loop.breaks.items) |j| c.patch(j, c.here());
                try c.emit(.clear_local, &.{iter_slot});
                return true;
            },
            .import_decl => return true,
            .export_decl => |exp| switch (exp) {
                .declaration => |decl| {
                    try c.declare(decl);
                    return true;
                },
                .class => |cls| {
                    try c.compileClass(cls, false);
                    try c.initBinding(cls.name.?.binding);
                    return true;
                },
                .default_expr => |de| {
                    try c.expr(de.expr);
                    try c.initBinding(de.binding);
                    return true;
                },
                .default_class => |dc| {
                    try c.compileClass(dc.cls, false);
                    if (dc.cls.name) |n| {
                        try c.emit(.dup, &.{});
                        try c.initBinding(n.binding);
                    }
                    try c.initBinding(dc.binding);
                    return true;
                },
                .function, .default_function, .named, .reexport_named, .reexport_all => return true,
            },
            .labeled => |l| {
                var target: LabelTarget = .{ .name = l.label };
                defer target.breaks.deinit(c.s.gpa);
                try c.controls.append(c.s.gpa, .{ .label = &target });
                const body_completes = blk: {
                    defer _ = c.controls.pop();
                    break :blk try c.stmt(l.body.*);
                };
                for (target.breaks.items) |j| c.patch(j, c.here());
                return body_completes or target.breaks.items.len > 0;
            },
            // The parser guarantees break/continue only occur inside valid loops/switches/labels.
            .@"break" => |maybe_lbl| {
                var i = c.controls.items.len;
                const jt: JumpTarget = if (maybe_lbl) |lbl| while (i > 0) {
                    i -= 1;
                    switch (c.controls.items[i]) {
                        .label => |lt| if (std.mem.eql(u8, lt.name, lbl)) break .{ .switch_break = &lt.breaks },
                        else => {},
                    }
                } else unreachable else while (i > 0) {
                    i -= 1;
                    switch (c.controls.items[i]) {
                        .loop => |l| break .{ .loop_break = l },
                        .@"switch" => |sb| break .{ .switch_break = sb },
                        .label, .finally_region, .finally_body, .iter_cleanup => {},
                    }
                } else unreachable;
                try c.emitJump(jt);
                return false;
            },
            .@"continue" => |maybe_lbl| {
                var i = c.controls.items.len;
                const jt: JumpTarget = if (maybe_lbl) |lbl| while (i > 0) {
                    i -= 1;
                    switch (c.controls.items[i]) {
                        .label => |lt| if (std.mem.eql(u8, lt.name, lbl)) break .{ .loop_continue = lt.loop.? },
                        else => {},
                    }
                } else unreachable else while (i > 0) {
                    i -= 1;
                    switch (c.controls.items[i]) {
                        .loop => |l| break .{ .loop_continue = l },
                        .@"switch", .label, .finally_region, .finally_body, .iter_cleanup => {},
                    }
                } else unreachable;
                try c.emitJump(jt);
                return false;
            },
        }
        return true;
    }

    fn emitIterClose(c: *Compiler, slot: u32, is_await: bool) Error!void {
        // Clear `slot` before closing so throwing in `return()` does not double-close.
        try c.emit(.get_local, &.{ slot, try c.name("<iter>") });
        try c.emit(.push_undefined, &.{});
        try c.emit(.init_local, &.{slot});
        if (is_await) try c.emitAsyncClose(false) else try c.emit(.iter_close, &.{});
        try c.emit(.clear_local, &.{slot});
    }

    /// AsyncIteratorClose of the record on top of the stack (D68): [record] → []. On a throw
    /// completion (`is_throw`) a rejected `return()` promise is ignored, through a handler
    /// around the `await`, so the original exception wins.
    fn emitAsyncClose(c: *Compiler, is_throw: bool) Error!void {
        const base = c.depth - 1;
        try c.emit(if (is_throw) .async_iter_close_throw else .async_iter_close, &.{});
        const to_skip = try c.jumpForward(.jump_if_false); // [result]
        const await_pc = c.here();
        try c.emit(.await, &.{});
        if (is_throw) {
            // The awaited value or the caught rejection: both are dropped.
            const after = c.here();
            try c.handlers.append(c.s.gpa, .{
                .try_start = await_pc,
                .try_end = after,
                .catch_pc = after,
                .stack_depth = base,
                .has_binding = true,
            });
            c.patch(to_skip, c.here());
            try c.emit(.pop, &.{});
        } else {
            try c.emit(.async_iter_close_check, &.{});
            const to_end = try c.jumpForward(.jump);
            c.patch(to_skip, c.here());
            c.depth = base + 1;
            try c.emit(.pop, &.{});
            c.patch(to_end, c.here());
        }
        c.depth = base;
    }

    fn hasReturnCleanup(c: *const Compiler) bool {
        for (c.controls.items) |ctrl| switch (ctrl) {
            .finally_body, .finally_region, .iter_cleanup => return true,
            .loop => |l| if (l.iter_slot != null) return true,
            .@"switch", .label => {},
        };
        return false;
    }

    fn compileReturnConditional(c: *Compiler, cond: @FieldType(ast.Expr.Data, "conditional")) Error!void {
        var to_else: std.ArrayList(u32) = .empty;
        defer to_else.deinit(c.s.gpa);
        try c.compileJumpIfFalse(cond.cond, &to_else);
        const saved_init = c.init_slots;
        const saved_span = c.span;
        c.span = cond.then_expr.span;
        if (cond.then_expr.data == .conditional) {
            try c.compileReturnConditional(cond.then_expr.data.conditional);
        } else {
            try c.expr(cond.then_expr);
            try c.emit(.@"return", &.{});
        }
        c.init_slots = saved_init;
        c.patchAll(to_else.items, c.here());
        c.span = cond.else_expr.span;
        if (cond.else_expr.data == .conditional) {
            try c.compileReturnConditional(cond.else_expr.data.conditional);
        } else {
            try c.expr(cond.else_expr);
            try c.emit(.@"return", &.{});
        }
        c.span = saved_span;
        c.init_slots = saved_init;
    }

    fn emitReturn(c: *Compiler) Error!void {
        var i = c.controls.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.controls.items[i]) {
                .finally_body => |fb| {
                    try c.emit(.clear_local, &.{fb.kind_slot});
                    try c.emit(.clear_local, &.{fb.val_slot});
                },
                .finally_region => |fr| {
                    fr.has_return = true;
                    try c.emit(.init_local, &.{fr.val_slot});
                    try c.emit(.push_const, &.{try c.number(2)});
                    try c.emit(.init_local, &.{fr.kind_slot});
                    try fr.to_finally.append(c.s.gpa, try c.jumpForward(.jump));
                    return;
                },
                .loop => |l| if (l.iter_slot) |slot| try c.emitIterClose(slot, l.is_await),
                .iter_cleanup => |slot| try c.emitIterClose(slot, false),
                .@"switch", .label => {},
            }
        }
        try c.emit(.@"return", &.{});
    }

    /// A `return` of the value on top of the stack from inside an expression (a generator
    /// resumed with `return()`, D67): drops the operands below it first, since statements
    /// run on an empty stack and `return` (or a `finally` jump) expects only the value.
    fn returnFromExpr(c: *Compiler) Error!void {
        if (c.depth > 1) {
            const tmp = c.allocTemp();
            defer c.freeTemp();
            try c.emit(.init_local, &.{tmp});
            while (c.depth > 0) try c.emit(.pop, &.{});
            try c.emit(.get_local, &.{ tmp, try c.name("<yield>") });
            try c.emit(.clear_local, &.{tmp});
        }
        try c.emitReturn();
    }

    /// `yield* e` (D67): a loop around `yield_star_step`, the inner iterator in a hidden
    /// slot; inner results are yielded raw, and the resume's [value, mode] feeds the next round.
    /// In an async generator (D68) each round awaits the inner result between
    /// `async_yield_star_call` and `async_yield_star_result`, and yields its value.
    fn yieldStar(c: *Compiler, operand: *const ast.Expr) Error!void {
        const iter_slot = c.allocTemp();
        defer c.freeTemp();
        try c.expr(operand);
        try c.emit(if (c.is_async_generator) .get_async_iter else .get_iter, &.{});
        try c.emit(.init_local, &.{iter_slot});
        try c.emit(.push_undefined, &.{});
        try c.emit(.push_const, &.{try c.number(0)});
        const top = c.here();
        const round = c.depth; // [received, mode]
        try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
        try c.emit(.rot3, &.{});
        if (c.is_async_generator) {
            try c.emit(.async_yield_star_call, &.{});
            try c.emit(.await, &.{});
            try c.emit(.async_yield_star_result, &.{});
        } else try c.emit(.yield_star_step, &.{});
        try c.emit(.dup, &.{});
        const to_yield = try c.jumpForward(.jump_if_false);
        try c.emit(.push_const, &.{try c.number(1)});
        try c.emit(.strict_eq, &.{});
        const to_return = try c.jumpForward(.jump_if_false);
        const to_done = try c.jumpForward(.jump);
        c.patch(to_return, c.here());
        try c.emit(.clear_local, &.{iter_slot});
        try c.returnFromExpr();
        c.patch(to_yield, c.here());
        c.depth = round; // [value, kind]
        try c.emit(.pop, &.{});
        try c.emit(.yield, &.{@intFromBool(!c.is_async_generator)});
        try c.emit(.jump, &.{top});
        c.patch(to_done, c.here());
        c.depth = round - 1; // [value]
        try c.emit(.clear_local, &.{iter_slot});
    }

    fn attachLabelsToLoop(c: *Compiler, loop: *Loop) void {
        var i = c.controls.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.controls.items[i]) {
                .label => |lt| lt.loop = loop,
                else => break,
            }
        }
    }

    fn emitJump(c: *Compiler, jt: JumpTarget) Error!void {
        var i = c.controls.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.controls.items[i]) {
                .loop => |l| switch (jt) {
                    .loop_break => |tl| if (l == tl) {
                        try jt.append(c.s.gpa, try c.jumpForward(.jump));
                        return;
                    } else if (l.iter_slot) |slot| try c.emitIterClose(slot, l.is_await),
                    .loop_continue => |tl| if (l == tl) {
                        try jt.append(c.s.gpa, try c.jumpForward(.jump));
                        return;
                    } else if (l.iter_slot) |slot| try c.emitIterClose(slot, l.is_await),
                    .switch_break => if (l.iter_slot) |slot| try c.emitIterClose(slot, l.is_await),
                },
                .@"switch" => |sb| switch (jt) {
                    .switch_break => |ts| if (sb == ts) {
                        try jt.append(c.s.gpa, try c.jumpForward(.jump));
                        return;
                    },
                    .loop_break, .loop_continue => {},
                },
                .label => |lt| switch (jt) {
                    .switch_break => |ts| if (&lt.breaks == ts) {
                        try jt.append(c.s.gpa, try c.jumpForward(.jump));
                        return;
                    },
                    .loop_break, .loop_continue => {},
                },
                .finally_body => |fb| {
                    try c.emit(.clear_local, &.{fb.kind_slot});
                    try c.emit(.clear_local, &.{fb.val_slot});
                },
                .finally_region => |fr| {
                    const kind_id = try fr.addJump(c.s.gpa, jt);
                    try c.emit(.push_const, &.{try c.number(@floatFromInt(kind_id))});
                    try c.emit(.init_local, &.{fr.kind_slot});
                    try fr.to_finally.append(c.s.gpa, try c.jumpForward(.jump));
                    return;
                },
                .iter_cleanup => |slot| try c.emitIterClose(slot, false),
            }
        }
        unreachable;
    }

    fn compileTryCatch(c: *Compiler, t: @FieldType(ast.Stmt.Data, "try"), span: ast.Span) Error!bool {
        const cb = t.catch_body orelse return c.statements(t.body, span);
        const try_depth = c.depth;
        const try_start = c.here();
        const try_completes = try c.statements(t.body, span);
        const try_end = c.here();
        const to_end = if (try_completes) try c.jumpForward(.jump) else null;
        const catch_pc = c.here();
        c.depth = try_depth;
        const saved_init = c.init_slots;
        if (t.catch_param) |cp| {
            c.depth += 1;
            c.max_stack = @max(c.max_stack, c.depth);
            try c.enterPatternBindings(cp);
            try c.bindPattern(cp, .init);
        }
        const catch_completes = try c.statements(cb, span);
        c.init_slots = saved_init;
        if (to_end) |j| c.patch(j, c.here());
        if (try_end > try_start) {
            try c.handlers.append(c.s.gpa, .{
                .try_start = try_start,
                .try_end = try_end,
                .catch_pc = catch_pc,
                .stack_depth = try_depth,
                .has_binding = t.catch_param != null,
            });
        }
        return try_completes or catch_completes;
    }

    fn compileTry(c: *Compiler, t: @FieldType(ast.Stmt.Data, "try"), span: ast.Span) Error!bool {
        const fb = t.finally_body orelse return c.compileTryCatch(t, span);
        const kind_slot = c.allocTemp();
        const val_slot = c.allocTemp();
        defer {
            c.freeTemp();
            c.freeTemp();
        }
        var fc: FinallyContext = .{ .kind_slot = kind_slot, .val_slot = val_slot };
        defer fc.deinit(c.s.gpa);

        const try_depth = c.depth;
        try c.controls.append(c.s.gpa, .{ .finally_region = &fc });
        const region_start = c.here();
        const region_completes = blk: {
            errdefer _ = c.controls.pop();
            const ok = try c.compileTryCatch(t, span);
            _ = c.controls.pop();
            break :blk ok;
        };
        const region_end = c.here();

        const to_finally_normal = if (region_completes) blk: {
            try c.emit(.push_const, &.{try c.number(0)});
            try c.emit(.init_local, &.{kind_slot});
            break :blk if (region_end > region_start) try c.jumpForward(.jump) else null;
        } else null;

        if (region_end > region_start) {
            const region_catch_pc = c.here();
            std.debug.assert(region_catch_pc < region_start or region_catch_pc >= region_end);
            c.depth = try_depth + 1;
            c.max_stack = @max(c.max_stack, c.depth);
            try c.emit(.init_local, &.{val_slot});
            try c.emit(.push_const, &.{try c.number(1)});
            try c.emit(.init_local, &.{kind_slot});
            try c.handlers.append(c.s.gpa, .{
                .try_start = region_start,
                .try_end = region_end,
                .catch_pc = region_catch_pc,
                .stack_depth = try_depth,
                .has_binding = true,
            });
        }

        const finally_pc = c.here();
        c.depth = try_depth;
        if (to_finally_normal) |j| c.patch(j, finally_pc);
        for (fc.to_finally.items) |j| c.patch(j, finally_pc);

        try c.controls.append(c.s.gpa, .{ .finally_body = &fc });
        const fin_start = c.here();
        const fin_completes = blk: {
            errdefer _ = c.controls.pop();
            const ok = try c.statements(fb, span);
            _ = c.controls.pop();
            break :blk ok;
        };
        const fin_end = c.here();

        if (fin_end > fin_start) {
            const to_dispatch = if (fin_completes) try c.jumpForward(.jump) else null;
            const fin_catch_pc = c.here();
            std.debug.assert(fin_catch_pc < fin_start or fin_catch_pc >= fin_end);
            c.depth = try_depth + 1;
            c.max_stack = @max(c.max_stack, c.depth);
            try c.emit(.clear_local, &.{kind_slot});
            try c.emit(.clear_local, &.{val_slot});
            try c.emit(.throw, &.{});
            try c.handlers.append(c.s.gpa, .{
                .try_start = fin_start,
                .try_end = fin_end,
                .catch_pc = fin_catch_pc,
                .stack_depth = try_depth,
                .has_binding = true,
            });
            if (to_dispatch) |j| c.patch(j, c.here());
        }

        if (!fin_completes) return false;
        c.depth = try_depth;

        const has_throw = region_end > region_start;
        const total_abrupt: usize = @as(usize, @intFromBool(has_throw)) + @as(usize, @intFromBool(fc.has_return)) + fc.jumps.items.len;
        var emitted: usize = 0;

        if (has_throw) {
            emitted += 1;
            const is_last_unconditional = !region_completes and emitted == total_abrupt;
            const next = if (!is_last_unconditional) blk: {
                try c.emit(.get_local, &.{ kind_slot, try c.name("<pending>") });
                try c.emit(.push_const, &.{try c.number(1)});
                try c.emit(.strict_eq, &.{});
                break :blk try c.jumpForward(.jump_if_false);
            } else null;
            try c.emit(.get_local, &.{ val_slot, try c.name("<pending>") });
            try c.emit(.clear_local, &.{kind_slot});
            try c.emit(.clear_local, &.{val_slot});
            try c.emit(.throw, &.{});
            if (next) |j| c.patch(j, c.here());
            c.depth = try_depth;
        }
        if (fc.has_return) {
            emitted += 1;
            const is_last_unconditional = !region_completes and emitted == total_abrupt;
            const next = if (!is_last_unconditional) blk: {
                try c.emit(.get_local, &.{ kind_slot, try c.name("<pending>") });
                try c.emit(.push_const, &.{try c.number(2)});
                try c.emit(.strict_eq, &.{});
                break :blk try c.jumpForward(.jump_if_false);
            } else null;
            try c.emit(.get_local, &.{ val_slot, try c.name("<pending>") });
            try c.emit(.clear_local, &.{kind_slot});
            try c.emit(.clear_local, &.{val_slot});
            try c.emitReturn();
            if (next) |j| c.patch(j, c.here());
            c.depth = try_depth;
        }
        for (fc.jumps.items, 0..) |jt, idx| {
            emitted += 1;
            const is_last_unconditional = !region_completes and emitted == total_abrupt;
            const next = if (!is_last_unconditional) blk: {
                try c.emit(.get_local, &.{ kind_slot, try c.name("<pending>") });
                try c.emit(.push_const, &.{try c.number(@floatFromInt(3 + idx))});
                try c.emit(.strict_eq, &.{});
                break :blk try c.jumpForward(.jump_if_false);
            } else null;
            try c.emit(.clear_local, &.{kind_slot});
            try c.emit(.clear_local, &.{val_slot});
            try c.emitJump(jt);
            if (next) |j| c.patch(j, c.here());
            c.depth = try_depth;
        }
        if (!region_completes) return false;
        try c.emit(.clear_local, &.{kind_slot});
        try c.emit(.clear_local, &.{val_slot});
        return true;
    }

    fn compileSwitch(c: *Compiler, sw: @FieldType(ast.Stmt.Data, "switch")) Error!bool {
        try c.expr(sw.discriminant);
        for (sw.cases) |cs| {
            for (cs.body) |s| switch (s.data) {
                .declaration => |d| if (d.kind != .@"var") for (d.declarators) |decl| try c.enterPatternBindings(decl.pattern),
                else => {},
            };
        }

        const case_jumps = try c.s.gpa.alloc(u32, sw.cases.len);
        defer c.s.gpa.free(case_jumps);

        var default_idx: ?usize = null;
        var last_test_idx: ?usize = null;
        for (sw.cases, 0..) |cs, i| {
            if (cs.test_expr != null) {
                last_test_idx = i;
            } else {
                default_idx = i;
            }
        }

        var no_match_jump: ?u32 = null;
        var fallthrough_last = false;
        if (last_test_idx) |last_idx| {
            fallthrough_last = for (sw.cases[0..last_idx]) |cs| {
                if (cs.test_expr == null or cs.body.len > 0) break false;
            } else true;

            for (sw.cases, 0..) |cs, i| {
                const te = cs.test_expr orelse continue;
                if (i == last_idx) {
                    try c.expr(te);
                    no_match_jump = try c.jumpForward(.strict_eq_jump_if_false);
                    if (!fallthrough_last) {
                        case_jumps[i] = try c.jumpForward(.jump);
                    }
                } else {
                    try c.emit(.dup, &.{});
                    try c.expr(te);
                    const to_next = try c.jumpForward(.strict_eq_jump_if_false);
                    try c.emit(.pop, &.{});
                    case_jumps[i] = try c.jumpForward(.jump);
                    c.patch(to_next, c.here());
                    c.depth += 1; // `to_next` bypassed `pop`, so `disc` is still on the stack
                }
            }
        } else {
            try c.emit(.pop, &.{});
        }

        var switch_breaks: std.ArrayList(u32) = .empty;
        defer switch_breaks.deinit(c.s.gpa);
        try c.controls.append(c.s.gpa, .{ .@"switch" = &switch_breaks });
        defer _ = c.controls.pop();

        var last_completes = true;
        const switch_init = c.init_slots;
        for (sw.cases, 0..) |cs, i| {
            c.init_slots = switch_init;
            if (cs.test_expr != null) {
                if (!(fallthrough_last and i == last_test_idx.?)) {
                    c.patch(case_jumps[i], c.here());
                }
            } else if (no_match_jump) |j| {
                c.patch(j, c.here());
            }
            const is_last_clause = (i + 1 == sw.cases.len);
            var clause_completes = true;
            for (cs.body, 0..) |s, si| {
                if (clause_completes) {
                    if (is_last_clause and si + 1 == cs.body.len and s.data == .@"break" and s.data.@"break" == null) {
                        break;
                    }
                    clause_completes = try c.stmt(s);
                }
            }
            last_completes = clause_completes;
        }
        c.init_slots = switch_init;
        if (default_idx == null) {
            if (no_match_jump) |j| c.patch(j, c.here());
        }
        for (switch_breaks.items) |j| c.patch(j, c.here());
        return (default_idx == null) or (switch_breaks.items.len > 0) or last_completes;
    }

    fn perIteration(c: *Compiler, head: []const ast.DeclItem) Error!void {
        for (head) |d| try c.perIterationPattern(d.pattern);
    }

    fn perIterationPattern(c: *Compiler, pat: *const ast.Pattern) Error!void {
        switch (pat.data) {
            .binding => |d| if (c.binding(d.binding).captured) try c.emit(.fresh_cell, &.{c.slotOf(d.binding)}),
            .target => {},
            .array => |arr| {
                for (arr.elems) |maybe| if (maybe) |el| try c.perIterationPattern(el.pattern);
                if (arr.rest) |r| try c.perIterationPattern(r);
            },
            .object => |obj| {
                for (obj.props) |pr| try c.perIterationPattern(pr.pattern);
                if (obj.rest) |r| try c.perIterationPattern(r);
            },
        }
    }

    fn loopBody(c: *Compiler, loop: *Loop, body: ast.Stmt) Error!bool {
        try c.controls.append(c.s.gpa, .{ .loop = loop });
        defer _ = c.controls.pop();
        return c.stmt(body);
    }

    fn deinitLoop(c: *Compiler, loop: *Loop) void {
        loop.breaks.deinit(c.s.gpa);
        loop.continues.deinit(c.s.gpa);
    }

    // ---- expressions: each pushes exactly one value

    fn expr(c: *Compiler, e: *const ast.Expr) Error!void {
        const saved_span = c.span;
        c.span = e.span;
        defer c.span = saved_span;
        switch (e.data) {
            .number => |n| try c.emit(.push_const, &.{try c.number(n)}),
            .bigint => |raw| try c.emit(.push_const, &.{try c.bigintConst(raw)}),
            .string => |units| try c.emit(.push_const, &.{try c.string(units)}),
            .template => |t| {
                try c.emit(.push_const, &.{try c.string(t.quasis[0])});
                for (t.exprs, 0..) |ex, i| {
                    try c.expr(ex);
                    try c.emit(.to_string, &.{});
                    try c.emit(.add, &.{});
                    if (t.quasis[i + 1].len > 0) {
                        try c.emit(.push_const, &.{try c.string(t.quasis[i + 1])});
                        try c.emit(.add, &.{});
                    }
                }
            },
            .boolean => |b| try c.emit(if (b) .push_true else .push_false, &.{}),
            .null => try c.emit(.push_null, &.{}),
            .regexp => |rx| {
                var flags_u16: [8]u16 = undefined;
                for (rx.flags, 0..) |b, i| flags_u16[i] = b;
                const k_pat = try c.string(rx.pattern);
                const k_flags = try c.string(flags_u16[0..rx.flags.len]);
                try c.emit(.new_regexp, &.{ k_pat, k_flags });
            },
            .identifier => |ref| try c.read(ref),
            .function => |f| try c.closure(f),
            .class => |cls| try c.compileClass(cls, true),
            .super_call => |args| {
                const has_spread = for (args) |a| {
                    if (a.data == .spread) break true;
                } else false;
                if (has_spread) {
                    try c.compileArgsArray(args);
                    try c.emit(.super_call_spread, &.{});
                } else {
                    for (args) |a| try c.expr(a);
                    try c.emit(.super_call, &.{@intCast(args.len)});
                }
            },
            .super_call_forward => |ref| {
                try c.read(ref);
                try c.emit(.super_call_forward, &.{});
            },
            .super_member => |k| switch (k) {
                .name => |n| try c.emit(.super_get_prop, &.{try c.name(n)}),
                .computed => |ke| {
                    try c.emit(.push_this, &.{});
                    try c.emit(.pop, &.{});
                    try c.expr(ke);
                    try c.emit(.super_get_elem, &.{});
                },
                .string, .number => unreachable,
            },
            .delete_super => try c.emit(.throw_delete_super, &.{}),
            .private_in => |pi| {
                try c.expr(pi.rhs);
                try c.emitLoadResolvedRef(c.s.res.private_refs[pi.private_ref], pi.name);
                try c.emit(.in_private, &.{try c.name(pi.name)});
            },
            .new_target => {
                const fn_info = c.s.res.functions[c.function];
                if (fn_info.new_target_capture) |cap_idx| {
                    try c.emit(.get_capture, &.{ cap_idx, try c.name("new.target") });
                } else {
                    const ntb = fn_info.new_target_binding.?;
                    try c.emit(
                        if (c.binding(ntb).captured) .get_cell else .get_local,
                        &.{ c.slotOf(ntb), try c.name("new.target") },
                    );
                }
            },
            .import_meta => try c.emit(.get_import_meta, &.{}),
            .dynamic_import => |spec| {
                try c.expr(spec);
                try c.emit(.dynamic_import, &.{});
            },
            .await => |inner| {
                try c.expr(inner);
                try c.emit(.await, &.{});
            },
            .yield => |y| {
                if (y.star) return c.yieldStar(y.value.?);
                if (y.value) |v| try c.expr(v) else try c.emit(.push_undefined, &.{});
                if (c.is_async_generator) try c.emit(.await, &.{}); // AsyncGeneratorYield awaits (D68)
                try c.emit(.yield, &.{0});
                // [value, mode]: next → value; throw → throw value; return → `return value`.
                const resumed = c.depth;
                try c.emit(.dup, &.{});
                const to_next = try c.jumpForward(.jump_if_false);
                try c.emit(.push_const, &.{try c.number(1)});
                try c.emit(.strict_eq, &.{});
                const to_return = try c.jumpForward(.jump_if_false);
                try c.emit(.throw, &.{});
                c.patch(to_return, c.here());
                c.depth = resumed - 1;
                try c.returnFromExpr();
                c.patch(to_next, c.here());
                c.depth = resumed;
                try c.emit(.pop, &.{});
            },
            .unary => |u| {
                if (u.op == .void) {
                    try c.exprDiscard(u.operand);
                    try c.emit(.push_undefined, &.{});
                    return;
                }
                if (u.op == .typeof and u.operand.data == .identifier) {
                    const ref = u.operand.data.identifier;
                    if (c.s.res.refs[ref.id] == .global) {
                        try c.emit(.get_global_or_undefined, &.{try c.name(ref.name)});
                        try c.emit(.typeof, &.{});
                        return;
                    }
                }
                try c.expr(u.operand);
                try c.emit(switch (u.op) {
                    .neg => .neg,
                    .plus => .to_number,
                    .not => .not,
                    .bit_not => .bit_not,
                    .typeof => .typeof,
                    .void => unreachable,
                }, &.{});
            },
            .binary => |b| switch (b.op) {
                // lhs; dup; jump_if_(false|true) end; pop; rhs; end:
                // The kept copy is the result when short-circuiting ('' || 'd' is 'd').
                .logical_and, .logical_or => {
                    try c.expr(b.lhs);
                    try c.emit(.dup, &.{});
                    const to_end = try c.jumpForward(if (b.op == .logical_and) .jump_if_false else .jump_if_true);
                    try c.emit(.pop, &.{});
                    try c.expr(b.rhs);
                    c.patch(to_end, c.here());
                },
                .nullish => {
                    try c.expr(b.lhs);
                    const to_end = try c.jumpIfLogicalAssignShortCircuit(.nullish);
                    try c.emit(.pop, &.{});
                    try c.expr(b.rhs);
                    c.patch(to_end, c.here());
                },
                .comma => {
                    try c.expr(b.lhs);
                    try c.emit(.pop, &.{});
                    try c.expr(b.rhs);
                },
                else => {
                    if (b.lhs.data == .identifier) {
                        const lref = b.lhs.data.identifier;
                        if (c.s.res.refs[lref.id] == .local) {
                            const lb = c.s.res.refs[lref.id].local;
                            if (!c.binding(lb).captured) {
                                const ls = c.slotOf(lb);
                                if (c.isSlotInit(ls)) {
                                    if (b.rhs.data == .number) {
                                        const fused_lc: ?Op = switch (b.op) {
                                            .add => .add_local_const,
                                            .sub => .sub_local_const,
                                            .mul => .mul_local_const,
                                            .mod => .mod_local_const,
                                            else => null,
                                        };
                                        if (fused_lc) |fop| {
                                            try c.emit(fop, &.{ ls, try c.number(b.rhs.data.number) });
                                            return;
                                        }
                                    } else if (b.rhs.data == .identifier) {
                                        const rref = b.rhs.data.identifier;
                                        if (c.s.res.refs[rref.id] == .local) {
                                            const rb = c.s.res.refs[rref.id].local;
                                            if (!c.binding(rb).captured) {
                                                const rs = c.slotOf(rb);
                                                if (c.isSlotInit(rs)) {
                                                    const fused_ll: ?Op = switch (b.op) {
                                                        .add => .add_local_local,
                                                        .sub => .sub_local_local,
                                                        .mul => .mul_local_local,
                                                        .mod => .mod_local_local,
                                                        else => null,
                                                    };
                                                    if (fused_ll) |fop| {
                                                        try c.emit(fop, &.{ ls, rs });
                                                        return;
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    try c.expr(b.lhs);
                    if (b.rhs.data == .number) {
                        const fused: ?Op = switch (b.op) {
                            .add => .add_const,
                            .sub => .sub_const,
                            .mul => .mul_const,
                            .mod => .mod_const,
                            else => null,
                        };
                        if (fused) |fop| {
                            try c.emit(fop, &.{try c.number(b.rhs.data.number)});
                            return;
                        }
                    } else if (b.rhs.data == .identifier) {
                        const ref = b.rhs.data.identifier;
                        if (c.s.res.refs[ref.id] == .local) {
                            const lb = c.s.res.refs[ref.id].local;
                            if (!c.binding(lb).captured) {
                                const fused: ?Op = switch (b.op) {
                                    .add => .add_local,
                                    .sub => .sub_local,
                                    .mul => .mul_local,
                                    .mod => .mod_local,
                                    else => null,
                                };
                                if (fused) |fop| {
                                    try c.emit(fop, &.{ c.slotOf(lb), try c.name(ref.name) });
                                    return;
                                }
                            }
                        }
                    }
                    try c.expr(b.rhs);
                    try c.emit(binaryOp(b.op), &.{});
                },
            },
            .conditional => |cond| {
                // cond; jump_if_false else_lbl; then_expr; jump end; else_lbl: else_expr; end:
                var to_else: std.ArrayList(u32) = .empty;
                defer to_else.deinit(c.s.gpa);
                try c.compileJumpIfFalse(cond.cond, &to_else);
                try c.expr(cond.then_expr);
                const to_end = try c.jumpForward(.jump);
                c.depth -= 1; // else_expr starts at the pre-branch stack depth
                c.patchAll(to_else.items, c.here());
                try c.expr(cond.else_expr);
                c.patch(to_end, c.here());
            },
            .assign_pattern => |ap| {
                try c.expr(ap.value);
                try c.emit(.dup, &.{});
                try c.bindPattern(ap.pattern, .assign);
            },
            .hole => try c.emit(.push_hole, &.{}),
            .spread => unreachable,
            .assign => |a| switch (a.target) {
                .ref => |ref| switch (a.op) {
                    .plain => {
                        // x = e: evaluate e first; the TDZ and const checks happen on the write.
                        try c.expr(a.value);
                        try c.write(ref);
                    },
                    .compound => |op| {
                        // x op= e: read x (TDZ), evaluate e, apply op, then write (const check).
                        try c.read(ref);
                        try c.expr(a.value);
                        try c.emit(binaryOp(op), &.{});
                        try c.write(ref);
                    },
                    .logical_and, .logical_or, .nullish => {
                        try c.read(ref);
                        const to_short = try c.jumpIfLogicalAssignShortCircuit(a.op);
                        try c.emit(.pop, &.{});
                        try c.expr(a.value);
                        try c.write(ref);
                        c.patch(to_short, c.here());
                    },
                },
                // Base and key exactly once, before the right-hand side (dup/dup2 keep them
                // for the write). `op=` reads before evaluating the right-hand side.
                .member => |m| {
                    try c.expr(m.object);
                    const named = switch (m.key) {
                        .name => |n| n,
                        .computed => |k| blk: {
                            try c.expr(k);
                            break :blk null;
                        },
                        .string, .number => unreachable, // only in literals
                    };
                    switch (a.op) {
                        .plain => {
                            try c.expr(a.value);
                            if (named) |n| try c.emitMemberSet(m, n) else try c.emit(.set_elem, &.{});
                        },
                        .compound => |op| {
                            if (named) |n| {
                                try c.emit(.dup, &.{});
                                try c.emitMemberGet(m, n);
                            } else {
                                if (m.key.computed.data != .string and m.key.computed.data != .number) {
                                    try c.emit(.prep_elem_ref, &.{});
                                }
                                try c.emit(.dup2, &.{});
                                try c.emit(.get_elem, &.{});
                            }
                            try c.expr(a.value);
                            try c.emit(binaryOp(op), &.{});
                            if (named) |n| try c.emitMemberSet(m, n) else try c.emit(.set_elem, &.{});
                        },
                        .logical_and, .logical_or, .nullish => {
                            const computed = named == null;
                            if (named) |n| {
                                try c.emit(.dup, &.{});
                                try c.emitMemberGet(m, n);
                            } else {
                                if (m.key.computed.data != .string and m.key.computed.data != .number) {
                                    try c.emit(.prep_elem_ref, &.{});
                                }
                                try c.emit(.dup2, &.{});
                                try c.emit(.get_elem, &.{});
                            }
                            const to_short = try c.jumpIfLogicalAssignShortCircuit(a.op);
                            try c.emit(.pop, &.{});
                            try c.expr(a.value);
                            if (named) |n| try c.emitMemberSet(m, n) else try c.emit(.set_elem, &.{});
                            const to_end = try c.jumpForward(.jump);
                            // Short-circuit path arrives with [o, old] or [o, k, old]; move `old`
                            // below the kept target parts and pop them.
                            c.depth += if (computed) 2 else 1;
                            c.patch(to_short, c.here());
                            try c.emit(.dup, &.{});
                            try c.emit(if (computed) .rot4 else .rot3, &.{});
                            try c.emit(.pop, &.{});
                            try c.emit(.pop, &.{});
                            if (computed) try c.emit(.pop, &.{});
                            c.patch(to_end, c.here());
                        },
                    }
                },
                .super_member => |k| {
                    const named = switch (k) {
                        .name => |n| n,
                        .computed => |ke| blk: {
                            try c.emit(.push_this, &.{});
                            try c.emit(.pop, &.{});
                            try c.expr(ke);
                            break :blk null;
                        },
                        .string, .number => unreachable,
                    };
                    switch (a.op) {
                        .plain => {
                            try c.expr(a.value);
                            if (named) |n| try c.emit(.super_set_prop, &.{try c.name(n)}) else try c.emit(.super_set_elem, &.{});
                        },
                        .compound => |op| {
                            if (named) |n| {
                                try c.emit(.super_get_prop, &.{try c.name(n)});
                                try c.expr(a.value);
                                try c.emit(binaryOp(op), &.{});
                                try c.emit(.super_set_prop, &.{try c.name(n)});
                            } else {
                                try c.emit(.dup, &.{});
                                try c.emit(.super_get_elem, &.{});
                                try c.expr(a.value);
                                try c.emit(binaryOp(op), &.{});
                                try c.emit(.super_set_elem, &.{});
                            }
                        },
                        .logical_and, .logical_or, .nullish => {
                            if (named) |n| {
                                try c.emit(.super_get_prop, &.{try c.name(n)});
                                const to_short = try c.jumpIfLogicalAssignShortCircuit(a.op);
                                try c.emit(.pop, &.{});
                                try c.expr(a.value);
                                try c.emit(.super_set_prop, &.{try c.name(n)});
                                c.patch(to_short, c.here());
                            } else {
                                const k_slot = c.allocTemp();
                                defer c.freeTemp();
                                try c.emit(.init_local, &.{k_slot});
                                try c.emit(.get_local, &.{ k_slot, try c.name("<key>") });
                                try c.emit(.super_get_elem, &.{});
                                const to_short = try c.jumpIfLogicalAssignShortCircuit(a.op);
                                try c.emit(.pop, &.{});
                                try c.emit(.get_local, &.{ k_slot, try c.name("<key>") });
                                try c.expr(a.value);
                                try c.emit(.super_set_elem, &.{});
                                c.patch(to_short, c.here());
                                try c.emit(.clear_local, &.{k_slot});
                            }
                        },
                    }
                },
            },
            .update => |u| switch (u.target) {
                .ref => |ref| {
                    // Read, ToNumber, then write; the result is the new value (prefix) or the
                    // old one (postfix: keep a copy of it under the new value).
                    try c.read(ref);
                    try c.emit(.to_numeric, &.{});
                    if (!u.prefix) try c.emit(.dup, &.{});
                    try c.emit(if (u.op == .inc) .inc else .dec, &.{});
                    try c.write(ref);
                    if (!u.prefix) try c.emit(.pop, &.{});
                },
                // o.p++: o; dup; get_prop; to_number; [dup; rot3]; inc; set_prop; [pop]
                // o[k]++: o; k; dup2; get_elem; to_number; [dup; rot4]; inc; set_elem; [pop]
                // (rot moves a copy of the old value below base and key, for postfix).
                .member => |m| {
                    try c.expr(m.object);
                    const named = switch (m.key) {
                        .name => |n| n,
                        .computed => |k| blk: {
                            try c.expr(k);
                            break :blk null;
                        },
                        .string, .number => unreachable,
                    };
                    if (named) |n| {
                        try c.emit(.dup, &.{});
                        try c.emitMemberGet(m, n);
                    } else {
                        if (m.key.computed.data != .string and m.key.computed.data != .number) {
                            try c.emit(.prep_elem_ref, &.{});
                        }
                        try c.emit(.dup2, &.{});
                        try c.emit(.get_elem, &.{});
                    }
                    try c.emit(.to_numeric, &.{});
                    if (!u.prefix) {
                        try c.emit(.dup, &.{});
                        try c.emit(if (named == null) .rot4 else .rot3, &.{});
                    }
                    try c.emit(if (u.op == .inc) .inc else .dec, &.{});
                    if (named) |n| try c.emitMemberSet(m, n) else try c.emit(.set_elem, &.{});
                    if (!u.prefix) try c.emit(.pop, &.{});
                },
                .super_member => |k| {
                    const named = switch (k) {
                        .name => |n| n,
                        .computed => |ke| blk: {
                            try c.emit(.push_this, &.{});
                            try c.emit(.pop, &.{});
                            try c.expr(ke);
                            break :blk null;
                        },
                        .string, .number => unreachable,
                    };
                    if (named) |n| {
                        try c.emit(.super_get_prop, &.{try c.name(n)});
                        try c.emit(.to_numeric, &.{});
                        if (!u.prefix) try c.emit(.dup, &.{});
                        try c.emit(if (u.op == .inc) .inc else .dec, &.{});
                        try c.emit(.super_set_prop, &.{try c.name(n)});
                        if (!u.prefix) try c.emit(.pop, &.{});
                    } else {
                        const k_slot = c.allocTemp();
                        defer c.freeTemp();
                        const val_slot = c.allocTemp();
                        defer c.freeTemp();
                        try c.emit(.init_local, &.{k_slot});
                        try c.emit(.get_local, &.{ k_slot, try c.name("<key>") });
                        try c.emit(.super_get_elem, &.{});
                        try c.emit(.to_numeric, &.{});
                        if (!u.prefix) {
                            try c.emit(.dup, &.{});
                            try c.emit(.init_local, &.{val_slot});
                        }
                        try c.emit(if (u.op == .inc) .inc else .dec, &.{});
                        const new_slot = c.allocTemp();
                        defer c.freeTemp();
                        try c.emit(.init_local, &.{new_slot});
                        try c.emit(.get_local, &.{ k_slot, try c.name("<key>") });
                        try c.emit(.get_local, &.{ new_slot, try c.name("<val>") });
                        try c.emit(.super_set_elem, &.{});
                        if (!u.prefix) {
                            try c.emit(.pop, &.{});
                            try c.emit(.get_local, &.{ val_slot, try c.name("<old>") });
                            try c.emit(.clear_local, &.{val_slot});
                        }
                        try c.emit(.clear_local, &.{new_slot});
                        try c.emit(.clear_local, &.{k_slot});
                    }
                },
            },
            .member => |m| try c.member(m, .get),
            .optional_chain => |oc| try c.optionalChain(oc, false, false),
            .delete => |m| try c.member(m, .delete),
            .delete_optional => |oc| try c.optionalChain(oc, true, false),
            .this => try c.emit(.push_this, &.{}),
            .array => |items| {
                const has_spread = for (items) |item| {
                    if (item.data == .spread) break true;
                } else false;
                if (!has_spread) {
                    for (items) |item| try c.expr(item);
                    try c.emit(.new_array, &.{@intCast(items.len)});
                } else {
                    try c.compileArgsArray(items);
                }
            },
            .object => |props| {
                // Each key (if computed), then its value, in source order.
                try c.emit(.new_object, &.{});
                for (props) |prop| switch (prop) {
                    .prop => |pr| {
                        const acc_flags: ?u32 = switch (pr.kind) {
                            .init => null,
                            .getter => 2,
                            .setter => 3,
                        };
                        switch (pr.key) {
                            .name => |n| {
                                try c.expr(pr.value);
                                if (acc_flags) |f| {
                                    try c.emit(.define_accessor, &.{ try c.name(n), f });
                                } else {
                                    try c.emit(.define_prop, &.{try c.name(n)});
                                }
                            },
                            .string => |units| {
                                try c.emit(.push_const, &.{try c.string(units)});
                                try c.expr(pr.value);
                                if (acc_flags) |f| {
                                    try c.emit(.define_elem_accessor, &.{f});
                                } else {
                                    if (isAnonymousFnDef(pr.value)) try c.emit(.set_fn_name, &.{});
                                    try c.emit(.define_elem, &.{});
                                }
                            },
                            .number => |n| {
                                try c.emit(.push_const, &.{try c.number(n)});
                                try c.expr(pr.value);
                                if (acc_flags) |f| {
                                    try c.emit(.define_elem_accessor, &.{f});
                                } else {
                                    if (isAnonymousFnDef(pr.value)) try c.emit(.set_fn_name, &.{});
                                    try c.emit(.define_elem, &.{});
                                }
                            },
                            .computed => |k| {
                                try c.expr(k);
                                const val_is_pure = switch (pr.value.data) {
                                    .number, .string, .boolean, .null, .bigint => true,
                                    else => false,
                                };
                                if (!val_is_pure) try c.emit(.to_property_key, &.{});
                                try c.expr(pr.value);
                                if (acc_flags) |f| {
                                    try c.emit(.define_elem_accessor, &.{f});
                                } else {
                                    if (isAnonymousFnDef(pr.value)) try c.emit(.set_fn_name, &.{});
                                    try c.emit(.define_elem, &.{});
                                }
                            },
                        }
                    },
                    .spread => |sp| {
                        try c.expr(sp.expr);
                        try c.emit(.object_spread, &.{});
                    },
                    .cover_init => unreachable,
                };
            },
            .call => |call| {
                const method = try c.compileCallee(call.callee);
                const has_spread = for (call.args) |arg| {
                    if (arg.data == .spread) break true;
                } else false;
                if (has_spread) {
                    try c.compileArgsArray(call.args);
                    try c.emit(if (method) .call_method_spread else .call_spread, &.{});
                } else {
                    for (call.args) |arg| try c.expr(arg);
                    try c.emit(if (method) .call_method else .call, &.{@intCast(call.args.len)}); // args.len < source size
                }
            },
            .tagged_template => |tt| {
                const method = try c.compileCallee(tt.callee);
                const cooked_idx = try c.s.gpa.alloc(u32, tt.cooked.len);
                errdefer c.s.gpa.free(cooked_idx);
                const raw_idx = try c.s.gpa.alloc(u32, tt.raw.len);
                errdefer c.s.gpa.free(raw_idx);
                for (tt.cooked, 0..) |maybe_u, i| {
                    cooked_idx[i] = if (maybe_u) |u| try c.string(u) else std.math.maxInt(u32);
                }
                for (tt.raw, 0..) |u, i| {
                    raw_idx[i] = try c.string(u);
                }
                const site_idx: u32 = @intCast(c.templates.items.len);
                try c.templates.append(c.s.gpa, .{ .cooked = cooked_idx, .raw = raw_idx });
                try c.emit(.get_template_obj, &.{site_idx});
                for (tt.exprs) |ex| try c.expr(ex);
                try c.emit(if (method) .call_method else .call, &.{@intCast(tt.exprs.len + 1)});
            },
            .new_call => |nc| {
                try c.expr(nc.callee);
                const has_spread = for (nc.args) |arg| {
                    if (arg.data == .spread) break true;
                } else false;
                if (has_spread) {
                    try c.compileArgsArray(nc.args);
                    try c.emit(.new_call_spread, &.{});
                } else {
                    for (nc.args) |arg| try c.expr(arg);
                    try c.emit(.new_call, &.{@intCast(nc.args.len)});
                }
            },
        }
    }

    fn jumpIfNullish(c: *Compiler, targets: *std.ArrayList(u32)) Error!void {
        try c.emit(.dup, &.{});
        try c.emit(.push_null, &.{});
        try c.emit(.strict_eq, &.{});
        try targets.append(c.s.gpa, try c.jumpForward(.jump_if_true));
        try c.emit(.dup, &.{});
        try c.emit(.push_undefined, &.{});
        try c.emit(.strict_eq, &.{});
        try targets.append(c.s.gpa, try c.jumpForward(.jump_if_true));
    }

    fn isAnonymousFnDef(e: *const ast.Expr) bool {
        return switch (e.data) {
            .function => |f| f.name == null,
            .class => |cls| cls.name == null,
            else => false,
        };
    }

    fn optionalChainEndsWithProp(oc: ast.OptionalChain) bool {
        if (oc.steps.len == 0) return false;
        return switch (oc.steps[oc.steps.len - 1].kind) {
            .prop, .private_prop, .elem => true,
            .call => false,
        };
    }

    fn optionalChain(c: *Compiler, oc: ast.OptionalChain, is_delete: bool, keep_receiver: bool) Error!void {
        var short_1: std.ArrayList(u32) = .empty;
        defer short_1.deinit(c.s.gpa);
        var short_2: std.ArrayList(u32) = .empty;
        defer short_2.deinit(c.s.gpa);

        const base_depth = c.depth;
        var has_receiver = false;
        if (oc.steps[0].kind == .call and oc.base.data == .member) {
            const m = oc.base.data.member;
            try c.expr(m.object);
            try c.emit(.dup, &.{});
            switch (m.key) {
                .name => |n| try c.emitMemberGet(m, n),
                .computed => |k| {
                    try c.expr(k);
                    try c.emit(.get_elem, &.{});
                },
                .string, .number => unreachable,
            }
            has_receiver = true;
        } else if (oc.steps[0].kind == .call and oc.base.data == .super_member) {
            try c.emit(.push_this, &.{});
            switch (oc.base.data.super_member) {
                .name => |n| try c.emit(.super_get_prop, &.{try c.name(n)}),
                .computed => |k| {
                    try c.expr(k);
                    try c.emit(.super_get_elem, &.{});
                },
                .string, .number => unreachable,
            }
            has_receiver = true;
        } else if (oc.steps[0].kind == .call and oc.base.data == .optional_chain and optionalChainEndsWithProp(oc.base.data.optional_chain)) {
            try c.optionalChain(oc.base.data.optional_chain, false, true);
            has_receiver = true;
        } else {
            try c.expr(oc.base);
        }

        for (oc.steps, 0..) |step, i| {
            if (step.optional) {
                try c.jumpIfNullish(if (has_receiver) &short_2 else &short_1);
            }
            const want_recv = (i + 1 < oc.steps.len and oc.steps[i + 1].kind == .call) or (keep_receiver and i == oc.steps.len - 1);
            switch (step.kind) {
                .prop => |n| {
                    if (is_delete and i == oc.steps.len - 1) {
                        try c.emit(.delete_prop, &.{try c.name(n)});
                    } else {
                        if (want_recv) {
                            try c.emit(.dup, &.{});
                            has_receiver = true;
                        }
                        try c.emit(.get_prop, &.{try c.name(n)});
                    }
                },
                .private_prop => |pp| {
                    if (want_recv) {
                        try c.emit(.dup, &.{});
                        has_receiver = true;
                    }
                    try c.emitLoadResolvedRef(c.s.res.private_refs[pp.private_ref], pp.name);
                    try c.emit(.get_private, &.{try c.name(pp.name)});
                },
                .elem => |k| {
                    if (is_delete and i == oc.steps.len - 1) {
                        try c.expr(k);
                        try c.emit(.delete_elem, &.{});
                    } else {
                        if (want_recv) {
                            try c.emit(.dup, &.{});
                            has_receiver = true;
                        }
                        try c.expr(k);
                        try c.emit(.get_elem, &.{});
                    }
                },
                .call => |args| {
                    const has_spread = for (args) |arg| {
                        if (arg.data == .spread) break true;
                    } else false;
                    if (has_spread) {
                        try c.compileArgsArray(args);
                        try c.emit(if (has_receiver) .call_method_spread else .call_spread, &.{});
                    } else {
                        for (args) |arg| try c.expr(arg);
                        try c.emit(if (has_receiver) .call_method else .call, &.{@intCast(args.len)});
                    }
                    has_receiver = false;
                },
            }
        }
        std.debug.assert(has_receiver == keep_receiver);

        const to_end = try c.jumpForward(.jump);
        if (short_2.items.len > 0) {
            c.depth = base_depth + 2;
            for (short_2.items) |j| c.patch(j, c.here());
            try c.emit(.pop, &.{});
        } else {
            c.depth = base_depth + 1;
        }
        for (short_1.items) |j| c.patch(j, c.here());
        try c.emit(.pop, &.{});
        try c.emit(if (is_delete) .push_true else .push_undefined, &.{});
        if (keep_receiver) try c.emit(.push_undefined, &.{});
        c.patch(to_end, c.here());
    }

    fn compileArgsArray(c: *Compiler, items: []const *const ast.Expr) Error!void {
        try c.emit(.new_array, &.{0});
        for (items) |item| {
            if (item.data == .spread) {
                try c.expr(item.data.spread);
                try c.emit(.array_spread, &.{});
            } else {
                try c.expr(item);
                try c.emit(.array_push, &.{});
            }
        }
    }

    const MemberSlots = struct {
        base_slot: u32,
        key_slot: ?u32,
        prop_name: ?[]const u8,
        private_ref: ?u32 = null,
    };

    fn preEvalMemberTarget(c: *Compiler, pat: *const ast.Pattern) Error!?MemberSlots {
        if (pat.data != .target or pat.data.target != .member) return null;
        const m = pat.data.target.member;
        try c.expr(m.object);
        const base_slot = c.allocTemp();
        try c.emit(.init_local, &.{base_slot});
        switch (m.key) {
            .name => |n| return .{ .base_slot = base_slot, .key_slot = null, .prop_name = n, .private_ref = if (m.is_private) m.private_ref else null },
            .computed => |k| {
                try c.expr(k);
                const key_slot = c.allocTemp();
                try c.emit(.init_local, &.{key_slot});
                return .{ .base_slot = base_slot, .key_slot = key_slot, .prop_name = null };
            },
            .string, .number => unreachable,
        }
    }

    fn storeMemberSlots(c: *Compiler, ms: MemberSlots) Error!void {
        const val_slot = c.allocTemp();
        try c.emit(.init_local, &.{val_slot});
        try c.emit(.get_local, &.{ ms.base_slot, try c.name("<base>") });
        if (ms.key_slot) |ks| try c.emit(.get_local, &.{ ks, try c.name("<key>") });
        try c.emit(.get_local, &.{ val_slot, try c.name("<val>") });
        if (ms.prop_name) |n| {
            if (ms.private_ref) |pr| {
                try c.emitLoadResolvedRef(c.s.res.private_refs[pr], n);
                try c.emit(.set_private, &.{try c.name(n)});
            } else {
                try c.emit(.set_prop, &.{try c.name(n)});
            }
        } else {
            try c.emit(.set_elem, &.{});
        }
        try c.emit(.pop, &.{});
        try c.emit(.clear_local, &.{val_slot});
        c.freeTemp();
        if (ms.key_slot) |ks| {
            try c.emit(.clear_local, &.{ks});
            c.freeTemp();
        }
        try c.emit(.clear_local, &.{ms.base_slot});
        c.freeTemp();
    }

    /// Consumes the top of the stack and binds/assigns it according to `pat`.
    fn bindPattern(c: *Compiler, pat: *const ast.Pattern, mode: enum { init, assign }) Error!void {
        switch (pat.data) {
            .binding => |d| try c.initBinding(d.binding),
            .target => |t| switch (t) {
                .ref => |ref| {
                    try c.write(ref);
                    try c.emit(.pop, &.{});
                },
                .member => |m| {
                    const val_slot = c.allocTemp();
                    defer c.freeTemp();
                    try c.emit(.init_local, &.{val_slot});
                    try c.expr(m.object);
                    switch (m.key) {
                        .name => |n| {
                            try c.emit(.get_local, &.{ val_slot, try c.name("<val>") });
                            try c.emitMemberSet(m, n);
                        },
                        .computed => |k| {
                            try c.expr(k);
                            try c.emit(.get_local, &.{ val_slot, try c.name("<val>") });
                            try c.emit(.set_elem, &.{});
                        },
                        .string, .number => unreachable,
                    }
                    try c.emit(.pop, &.{});
                    try c.emit(.clear_local, &.{val_slot});
                },
                .super_member => |k| {
                    const val_slot = c.allocTemp();
                    defer c.freeTemp();
                    try c.emit(.init_local, &.{val_slot});
                    switch (k) {
                        .name => |n| {
                            try c.emit(.get_local, &.{ val_slot, try c.name("<val>") });
                            try c.emit(.super_set_prop, &.{try c.name(n)});
                        },
                        .computed => |ke| {
                            try c.emit(.push_this, &.{});
                            try c.emit(.pop, &.{});
                            try c.expr(ke);
                            try c.emit(.get_local, &.{ val_slot, try c.name("<val>") });
                            try c.emit(.super_set_elem, &.{});
                        },
                        .string, .number => unreachable,
                    }
                    try c.emit(.pop, &.{});
                    try c.emit(.clear_local, &.{val_slot});
                },
            },
            .array => |arr| {
                try c.emit(.get_iter, &.{});
                const iter_slot = c.allocTemp();
                defer c.freeTemp();
                try c.emit(.init_local, &.{iter_slot});
                const base_depth = c.depth;
                const elems_start = c.here();
                try c.controls.append(c.s.gpa, .{ .iter_cleanup = iter_slot });
                errdefer _ = c.controls.pop();
                for (arr.elems) |maybe_el| {
                    const el = maybe_el orelse {
                        try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                        try c.emit(.iter_next, &.{});
                        try c.emit(.pop, &.{});
                        try c.emit(.pop, &.{});
                        continue;
                    };
                    const ms = if (mode == .assign) try c.preEvalMemberTarget(el.pattern) else null;
                    try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                    try c.emit(.iter_next, &.{});
                    try c.emit(.pop, &.{});
                    if (el.default) |def| {
                        const skip = try c.jumpIfNotUndefined();
                        try c.emit(.pop, &.{});
                        try c.expr(def);
                        c.patch(skip, c.here());
                    }
                    if (ms) |slots| try c.storeMemberSlots(slots) else try c.bindPattern(el.pattern, mode);
                }
                if (arr.rest) |rest| {
                    const ms = if (mode == .assign) try c.preEvalMemberTarget(rest) else null;
                    try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                    try c.emit(.iter_rest, &.{});
                    if (ms) |slots| try c.storeMemberSlots(slots) else try c.bindPattern(rest, mode);
                }
                _ = c.controls.pop();
                const elems_end = c.here();
                if (arr.rest == null) {
                    try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                    try c.emit(.iter_close, &.{});
                }
                try c.emit(.clear_local, &.{iter_slot});
                if (elems_end > elems_start) {
                    const to_after = try c.jumpForward(.jump);
                    const catch_pc = c.here();
                    c.depth = base_depth + 1;
                    c.max_stack = @max(c.max_stack, c.depth);
                    try c.emit(.get_local, &.{ iter_slot, try c.name("<iter>") });
                    try c.emit(.iter_close_throw, &.{});
                    try c.emit(.clear_local, &.{iter_slot});
                    try c.emit(.throw, &.{});
                    try c.handlers.append(c.s.gpa, .{
                        .try_start = elems_start,
                        .try_end = elems_end,
                        .catch_pc = catch_pc,
                        .stack_depth = base_depth,
                        .has_binding = true,
                    });
                    c.patch(to_after, c.here());
                    c.depth = base_depth;
                }
            },
            .object => |obj| {
                try c.emit(.require_obj, &.{});
                const src_slot = c.allocTemp();
                defer c.freeTemp();
                try c.emit(.init_local, &.{src_slot});

                var computed_slots: std.ArrayList(u32) = .empty;
                defer computed_slots.deinit(c.s.gpa);

                for (obj.props) |pr| {
                    var k_slot: ?u32 = null;
                    if (pr.key == .computed) {
                        try c.expr(pr.key.computed);
                        try c.emit(.to_property_key, &.{});
                        k_slot = c.allocTemp();
                        try c.emit(.init_local, &.{k_slot.?});
                        try computed_slots.append(c.s.gpa, k_slot.?);
                    }
                    const ms = if (mode == .assign) try c.preEvalMemberTarget(pr.pattern) else null;
                    try c.emit(.get_local, &.{ src_slot, try c.name("<obj>") });
                    switch (pr.key) {
                        .name => |n| try c.emit(.get_prop, &.{try c.name(n)}),
                        .string => |u| {
                            try c.emit(.push_const, &.{try c.string(u)});
                            try c.emit(.get_elem, &.{});
                        },
                        .number => |n| {
                            try c.emit(.push_const, &.{try c.number(n)});
                            try c.emit(.get_elem, &.{});
                        },
                        .computed => {
                            try c.emit(.get_local, &.{ k_slot.?, try c.name("<key>") });
                            try c.emit(.get_elem, &.{});
                        },
                    }
                    if (pr.default) |def| {
                        const skip = try c.jumpIfNotUndefined();
                        try c.emit(.pop, &.{});
                        try c.expr(def);
                        c.patch(skip, c.here());
                    }
                    if (ms) |slots| try c.storeMemberSlots(slots) else try c.bindPattern(pr.pattern, mode);
                }
                if (obj.rest) |rest| {
                    const ms = if (mode == .assign) try c.preEvalMemberTarget(rest) else null;
                    try c.emit(.get_local, &.{ src_slot, try c.name("<obj>") });
                    var ci: usize = 0;
                    for (obj.props) |pr| switch (pr.key) {
                        .name => |n| {
                            const units = try c.s.gpa.alloc(u16, n.len);
                            defer c.s.gpa.free(units);
                            for (n, units) |ch, *u| u.* = ch;
                            try c.emit(.push_const, &.{try c.string(units)});
                        },
                        .string => |u| try c.emit(.push_const, &.{try c.string(u)}),
                        .number => |n| try c.emit(.push_const, &.{try c.number(n)}),
                        .computed => {
                            try c.emit(.get_local, &.{ computed_slots.items[ci], try c.name("<key>") });
                            ci += 1;
                        },
                    };
                    try c.emit(.object_rest, &.{@intCast(obj.props.len)});
                    if (ms) |slots| try c.storeMemberSlots(slots) else try c.bindPattern(rest, mode);
                }
                var i = computed_slots.items.len;
                while (i > 0) {
                    i -= 1;
                    try c.emit(.clear_local, &.{computed_slots.items[i]});
                    c.freeTemp();
                }
                try c.emit(.clear_local, &.{src_slot});
            },
        }
    }

    /// `o.name` / `o[k]`, read or deleted.
    fn member(c: *Compiler, m: ast.Member, comptime what: enum { get, delete }) Error!void {
        if (what == .get and !m.is_private and m.key == .name) {
            if (m.object.data == .this) {
                try c.emit(.get_this_prop, &.{try c.name(m.key.name)});
                return;
            }
            if (m.object.data == .identifier) {
                const oref = m.object.data.identifier;
                if (c.s.res.refs[oref.id] == .local) {
                    const ob = c.s.res.refs[oref.id].local;
                    if (!c.binding(ob).captured) {
                        const os = c.slotOf(ob);
                        if (c.isSlotInit(os)) {
                            try c.emit(.get_local_prop, &.{ os, try c.name(m.key.name) });
                            return;
                        }
                    }
                }
            }
        }
        if (what == .get and !m.is_private and m.key == .computed and m.object.data == .identifier and m.key.computed.data == .identifier) {
            const oref = m.object.data.identifier;
            const kref = m.key.computed.data.identifier;
            if (c.s.res.refs[oref.id] == .local and c.s.res.refs[kref.id] == .local) {
                const ob = c.s.res.refs[oref.id].local;
                const kb = c.s.res.refs[kref.id].local;
                if (!c.binding(ob).captured and !c.binding(kb).captured) {
                    const os = c.slotOf(ob);
                    const ks = c.slotOf(kb);
                    if (c.isSlotInit(os) and c.isSlotInit(ks)) {
                        try c.emit(.get_elem_local, &.{ os, ks });
                        return;
                    }
                }
            }
        }
        try c.expr(m.object);
        switch (m.key) {
            .name => |n| {
                if (what == .get) {
                    try c.emitMemberGet(m, n);
                } else {
                    try c.emit(.delete_prop, &.{try c.name(n)});
                }
            },
            .computed => |k| {
                try c.expr(k);
                try c.emit(if (what == .get) .get_elem else .delete_elem, &.{});
            },
            .string, .number => unreachable, // only in literals
        }
    }

    /// Compiles `e` in a value-discarded context (expression statements, `for` init/update),
    /// emitting superinstructions for common local updates and assignments (M52).
    fn exprDiscard(c: *Compiler, e: *const ast.Expr) Error!void {
        const saved_span = c.span;
        c.span = e.span;
        defer c.span = saved_span;
        switch (e.data) {
            .update => |u| switch (u.target) {
                .ref => |ref| {
                    if (c.s.res.refs[ref.id] == .local) {
                        const b = c.s.res.refs[ref.id].local;
                        if (!c.binding(b).captured and c.binding(b).kind != .@"const") {
                            try c.emit(if (u.op == .inc) .inc_local else .dec_local, &.{ c.slotOf(b), try c.name(ref.name) });
                            return;
                        }
                    }
                },
                .member => |m| if (!m.is_private and m.key == .name) {
                    // Statement-position `o.p++` / `o.p--` discards the result, so postfix
                    // needs no `dup`/`rot3`/`pop` and can finish with `set_prop_pop`.
                    try c.expr(m.object);
                    try c.emit(.dup, &.{});
                    try c.emitMemberGet(m, m.key.name);
                    try c.emit(.to_numeric, &.{});
                    try c.emit(if (u.op == .inc) .inc else .dec, &.{});
                    try c.emit(.set_prop_pop, &.{try c.name(m.key.name)});
                    return;
                },
                else => {},
            },
            .assign => |a| if (a.op == .plain) switch (a.target) {
                .ref => |ref| if (c.s.res.refs[ref.id] == .local) {
                    const b = c.s.res.refs[ref.id].local;
                    if (!c.binding(b).captured and c.binding(b).kind != .@"const") {
                        try c.expr(a.value);
                        try c.emit(.set_local_pop, &.{ c.slotOf(b), try c.name(ref.name) });
                        return;
                    }
                },
                .member => |m| if (!m.is_private) {
                    try c.expr(m.object);
                    switch (m.key) {
                        .name => |n| {
                            try c.expr(a.value);
                            try c.emit(.set_prop_pop, &.{try c.name(n)});
                            return;
                        },
                        .computed => |k| {
                            try c.expr(k);
                            try c.expr(a.value);
                            try c.emit(.set_elem_pop, &.{});
                            return;
                        },
                        .string, .number => unreachable,
                    }
                },
                else => {},
            },
            else => {},
        }
        try c.expr(e);
        try c.emit(.pop, &.{});
    }

    fn patchAll(c: *Compiler, jumps: []const u32, target: u32) void {
        for (jumps) |j| c.patch(j, target);
    }

    fn tryEmitLocalConstJif(c: *Compiler, lhs: *const ast.Expr, rhs: *const ast.Expr, op: Op) Error!?u32 {
        if (lhs.data != .identifier) return null;
        const lref = lhs.data.identifier;
        if (c.s.res.refs[lref.id] != .local) return null;
        const lb = c.s.res.refs[lref.id].local;
        if (c.binding(lb).captured) return null;
        const ls = c.slotOf(lb);
        if (!c.isSlotInit(ls)) return null;
        const k: u32 = switch (rhs.data) {
            .number => |n| try c.number(n),
            .string => |units| if (op == .strict_eq_local_const_jif or op == .strict_ne_local_const_jif)
                try c.string(units)
            else
                return null,
            else => return null,
        };
        const target_pos = c.here() + 1;
        try c.emit(op, &.{ 0, ls, k });
        return target_pos;
    }

    /// Evaluates condition `e` and appends forward jump sites taken when falsy,
    /// short-circuiting `&&`, `||`, and `!` without `dup`/`pop` and fusing
    /// relational/strict-equality ops into `*_jump_if_false` / `*_local_const_jif`.
    fn compileJumpIfFalse(c: *Compiler, e: *const ast.Expr, false_jumps: *std.ArrayList(u32)) Error!void {
        if (e.data == .unary and e.data.unary.op == .not) {
            return c.compileJumpIfTrue(e.data.unary.operand, false_jumps);
        }
        if (e.data == .binary) {
            const b = e.data.binary;
            if (b.op == .logical_and) {
                try c.compileJumpIfFalse(b.lhs, false_jumps);
                try c.compileJumpIfFalse(b.rhs, false_jumps);
                return;
            }
            if (b.op == .logical_or) {
                var true_jumps: std.ArrayList(u32) = .empty;
                defer true_jumps.deinit(c.s.gpa);
                try c.compileJumpIfTrue(b.lhs, &true_jumps);
                try c.compileJumpIfFalse(b.rhs, false_jumps);
                c.patchAll(true_jumps.items, c.here());
                return;
            }
            const lc_op: ?Op = switch (b.op) {
                .lt => .lt_local_const_jif,
                .le => .le_local_const_jif,
                .strict_eq => .strict_eq_local_const_jif,
                .strict_ne => .strict_ne_local_const_jif,
                else => null,
            };
            if (lc_op) |fop| {
                if (try c.tryEmitLocalConstJif(b.lhs, b.rhs, fop)) |j| {
                    try false_jumps.append(c.s.gpa, j);
                    return;
                }
            }
            const fused: ?Op = switch (b.op) {
                .lt => .lt_jump_if_false,
                .le => .le_jump_if_false,
                .gt => .gt_jump_if_false,
                .ge => .ge_jump_if_false,
                .strict_eq => .strict_eq_jump_if_false,
                .strict_ne => .strict_ne_jump_if_false,
                else => null,
            };
            if (fused) |fop| {
                try c.expr(b.lhs);
                try c.expr(b.rhs);
                try false_jumps.append(c.s.gpa, try c.jumpForward(fop));
                return;
            }
        }
        try c.expr(e);
        try false_jumps.append(c.s.gpa, try c.jumpForward(.jump_if_false));
    }

    /// Evaluates condition `e` and appends forward jump sites taken when truthy.
    /// Strict equality (`===`/`!==`) is inverted safely (handles NaN and -0);
    /// relational ops are NOT inverted because NaN makes both `a < b` and `a >= b` false.
    fn compileJumpIfTrue(c: *Compiler, e: *const ast.Expr, true_jumps: *std.ArrayList(u32)) Error!void {
        if (e.data == .unary and e.data.unary.op == .not) {
            return c.compileJumpIfFalse(e.data.unary.operand, true_jumps);
        }
        if (e.data == .binary) {
            const b = e.data.binary;
            if (b.op == .logical_or) {
                try c.compileJumpIfTrue(b.lhs, true_jumps);
                try c.compileJumpIfTrue(b.rhs, true_jumps);
                return;
            }
            if (b.op == .logical_and) {
                var false_jumps: std.ArrayList(u32) = .empty;
                defer false_jumps.deinit(c.s.gpa);
                try c.compileJumpIfFalse(b.lhs, &false_jumps);
                try c.compileJumpIfTrue(b.rhs, true_jumps);
                c.patchAll(false_jumps.items, c.here());
                return;
            }
            if (b.op == .strict_eq or b.op == .strict_ne) {
                const inv_lc: Op = if (b.op == .strict_eq) .strict_ne_local_const_jif else .strict_eq_local_const_jif;
                if (try c.tryEmitLocalConstJif(b.lhs, b.rhs, inv_lc)) |j| {
                    try true_jumps.append(c.s.gpa, j);
                    return;
                }
                const inv_op: Op = if (b.op == .strict_eq) .strict_ne_jump_if_false else .strict_eq_jump_if_false;
                try c.expr(b.lhs);
                try c.expr(b.rhs);
                try true_jumps.append(c.s.gpa, try c.jumpForward(inv_op));
                return;
            }
        }
        try c.expr(e);
        try true_jumps.append(c.s.gpa, try c.jumpForward(.jump_if_true));
    }

    fn read(c: *Compiler, ref: ast.Ref) Error!void {
        switch (c.s.res.refs[ref.id]) {
            .local => |b| try c.emit(if (c.binding(b).captured) .get_cell else .get_local, &.{ c.slotOf(b), try c.name(ref.name) }),
            .capture => |cap| try c.emit(.get_capture, &.{ cap.index, try c.name(ref.name) }),
            .global => try c.emit(.get_global, &.{try c.name(ref.name)}),
            .repl => |idx| try c.emit(.get_repl, &.{ idx, try c.name(ref.name) }),
        }
    }

    /// Writes the top of the stack to `ref`, keeping it. The resolver rejects writes to
    /// globals and to function-expression names.
    fn write(c: *Compiler, ref: ast.Ref) Error!void {
        switch (c.s.res.refs[ref.id]) {
            .local => |b| {
                const is_const = c.binding(b).kind == .@"const";
                const op: Op = if (c.binding(b).captured)
                    (if (is_const) .assign_const_cell else .set_cell)
                else
                    (if (is_const) .assign_const else .set_local);
                try c.emit(op, &.{ c.slotOf(b), try c.name(ref.name) });
            },
            .capture => |cap| {
                const op: Op = if (c.binding(cap.binding).kind == .@"const") .assign_const_capture else .set_capture;
                try c.emit(op, &.{ cap.index, try c.name(ref.name) });
            },
            .global => try c.emit(.set_global, &.{try c.name(ref.name)}),
            .repl => |idx| {
                const op: Op = if (c.s.res.repl_bindings[idx].kind == .@"const") .assign_const_repl else .set_repl;
                try c.emit(op, &.{ idx, try c.name(ref.name) });
            },
        }
    }

    /// Expects `[..., old]` on the stack. Emits a test that jumps to the returned
    /// target if the logical assignment should short-circuit (keeping `old`), or
    /// falls through (still with `[..., old]`) when the right-hand side should run.
    fn jumpIfLogicalAssignShortCircuit(c: *Compiler, op: ast.AssignOp) Error!u32 {
        switch (op) {
            .logical_and => {
                try c.emit(.dup, &.{});
                return c.jumpForward(.jump_if_false);
            },
            .logical_or => {
                try c.emit(.dup, &.{});
                return c.jumpForward(.jump_if_true);
            },
            .nullish => {
                try c.emit(.dup, &.{});
                try c.emit(.push_null, &.{});
                try c.emit(.strict_eq, &.{});
                const to_assign = try c.jumpForward(.jump_if_true);
                try c.emit(.dup, &.{});
                try c.emit(.push_undefined, &.{});
                try c.emit(.strict_eq, &.{});
                const to_short = try c.jumpForward(.jump_if_false);
                c.patch(to_assign, c.here());
                return to_short;
            },
            .plain, .compound => unreachable,
        }
    }

    fn compileCallee(c: *Compiler, callee: *const ast.Expr) Error!bool {
        // A member callee is a method call: [receiver, callee] (D41).
        if (callee.data == .super_member) {
            try c.emit(.push_this, &.{});
            switch (callee.data.super_member) {
                .name => |n| try c.emit(.super_get_prop, &.{try c.name(n)}),
                .computed => |k| {
                    try c.expr(k);
                    try c.emit(.super_get_elem, &.{});
                },
                .string, .number => unreachable,
            }
            return true;
        }
        if (callee.data == .optional_chain and optionalChainEndsWithProp(callee.data.optional_chain)) {
            try c.optionalChain(callee.data.optional_chain, false, true);
            return true;
        }
        const method = callee.data == .member;
        if (method) {
            const m = callee.data.member;
            if (!m.is_private and m.key == .name and m.object.data == .this) {
                try c.emit(.get_this_method, &.{try c.name(m.key.name)});
                return true;
            }
            try c.expr(m.object);
            try c.emit(.dup, &.{});
            switch (m.key) {
                .name => |n| try c.emitMemberGet(m, n),
                .computed => |k| {
                    try c.expr(k);
                    try c.emit(.get_elem, &.{});
                },
                .string, .number => unreachable,
            }
        } else try c.expr(callee);
        return method;
    }

    fn emitLoadResolvedRef(c: *Compiler, ref: Resolution.Ref, prop_name: []const u8) Error!void {
        switch (ref) {
            .local => |b| try c.emit(if (c.binding(b).captured) .get_cell else .get_local, &.{ c.slotOf(b), try c.name(prop_name) }),
            .capture => |cap| try c.emit(.get_capture, &.{ cap.index, try c.name(prop_name) }),
            .global, .repl => unreachable,
        }
    }

    fn emitMemberGet(c: *Compiler, m: ast.Member, n: []const u8) Error!void {
        if (m.is_private) {
            try c.emitLoadResolvedRef(c.s.res.private_refs[m.private_ref], n);
            try c.emit(.get_private, &.{try c.name(n)});
        } else {
            try c.emit(.get_prop, &.{try c.name(n)});
        }
    }

    fn emitMemberSet(c: *Compiler, m: ast.Member, n: []const u8) Error!void {
        if (m.is_private) {
            try c.emitLoadResolvedRef(c.s.res.private_refs[m.private_ref], n);
            try c.emit(.set_private, &.{try c.name(n)});
        } else {
            try c.emit(.set_prop, &.{try c.name(n)});
        }
    }

    fn emitPropertyKeyExpr(c: *Compiler, pk: ast.PropertyKey) Error!void {
        switch (pk) {
            .name => |n| {
                const str = c.s.heap.internUtf8(n) catch |e| switch (e) {
                    error.LimitExceeded => return error.LimitExceeded,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                try c.emit(.push_const, &.{try c.constant(Value.fromString(str))});
            },
            .string => |units| try c.emit(.push_const, &.{try c.string(units)}),
            .number => |num| try c.emit(.push_const, &.{try c.number(num)}),
            .computed => |k| try c.expr(k),
        }
    }

    fn emitClassMethod(c: *Compiler, ctor_slot: u32, proto_slot: u32, m: ast.ClassMethod) Error!void {
        const target_slot = if (m.is_static) ctor_slot else proto_slot;
        try c.emit(.get_local, &.{ target_slot, try c.name("<class>") });
        const acc_flags: ?u32 = switch (m.kind) {
            .method => null,
            .getter => 0,
            .setter => 1,
        };
        switch (m.key) {
            .name => |n| {
                try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
                try c.closure(m.func);
                try c.emit(.set_brand, &.{});
                if (acc_flags) |f| {
                    try c.emit(.define_accessor, &.{ try c.name(n), f });
                } else {
                    try c.emit(.define_method, &.{try c.name(n)});
                }
            },
            .string => |units| {
                try c.emit(.push_const, &.{try c.string(units)});
                try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
                try c.closure(m.func);
                try c.emit(.set_brand, &.{});
                if (acc_flags) |f| {
                    try c.emit(.define_elem_accessor, &.{f});
                } else {
                    try c.emit(.define_elem_method, &.{});
                }
            },
            .number => |num| {
                try c.emit(.push_const, &.{try c.number(num)});
                try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
                try c.closure(m.func);
                try c.emit(.set_brand, &.{});
                if (acc_flags) |f| {
                    try c.emit(.define_elem_accessor, &.{f});
                } else {
                    try c.emit(.define_elem_method, &.{});
                }
            },
            .computed => |k| {
                try c.expr(k);
                try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
                try c.closure(m.func);
                try c.emit(.set_brand, &.{});
                if (acc_flags) |f| {
                    try c.emit(.define_elem_accessor, &.{f});
                } else {
                    try c.emit(.define_elem_method, &.{});
                }
            },
        }
        try c.emit(.pop, &.{});
    }

    fn emitInstanceFieldInit(c: *Compiler, ctor_slot: u32, field_key_count: *u32, f: ast.ClassField) Error!void {
        var key_idx: u32 = 0;
        if (!f.is_private) {
            key_idx = field_key_count.*;
            field_key_count.* += 1;
            try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
            try c.emitPropertyKeyExpr(f.key);
            if (f.key == .computed or f.key == .number) try c.emit(.to_property_key, &.{});
            try c.emit(.store_field_key, &.{});
            try c.emit(.pop, &.{});
        }
        const kind_code: u32 = if (f.is_private) 1 else 0;
        const name_str: []const u8 = if (f.is_private) f.key.name else "";
        const anon_bit: u32 = if (!f.is_private and f.is_anon_fn_def) (@as(u32, 1) << 24) else 0;
        try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
        if (f.init) |init_fn| try c.closure(init_fn) else try c.emit(.push_undefined, &.{});
        try c.emit(.add_instance_init, &.{ try c.name(name_str), anon_bit | (kind_code << 16) | key_idx });
        try c.emit(.pop, &.{});
    }

    fn compileClass(c: *Compiler, cls: *const ast.Class, is_expr: bool) Error!void {
        _ = is_expr;
        const ctor_slot = c.allocTemp();
        defer c.freeTemp();
        const proto_slot = c.allocTemp();
        defer c.freeTemp();

        const name_b = c.s.res.class_names[cls.id];
        const brand_b = c.s.res.class_brands[cls.id];
        if (name_b) |nb| try c.enterBinding(nb);
        if (brand_b) |bb| try c.enterBinding(bb);

        try c.closure(cls.constructor);
        if (cls.super_class) |sc| {
            try c.expr(sc);
        } else {
            try c.emit(.push_undefined, &.{});
        }
        try c.emit(.setup_class, &.{if (cls.super_class != null) 1 else 0});
        // Stack: [ctor, ctor_proto]
        try c.emit(.init_local, &.{proto_slot});
        try c.emit(.init_local, &.{ctor_slot});

        if (brand_b) |bb| {
            try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
            try c.initBinding(bb);
        }

        // Private instance methods/accessors (installed before instance fields on `new C()`).
        for (cls.methods) |m| {
            if (m.is_static or !m.is_private) continue;
            const kind_code: u32 = switch (m.kind) {
                .method => 2, // private_method
                .getter => 3, // private_getter
                .setter => 4, // private_setter
            };
            try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
            try c.closure(m.func);
            try c.emit(.add_instance_init, &.{ try c.name(m.key.name), kind_code << 16 });
            try c.emit(.pop, &.{});
        }

        var static_key_slots = try c.s.gpa.alloc(?u32, cls.static_fields.len);
        defer c.s.gpa.free(static_key_slots);
        @memset(static_key_slots, null);

        var field_key_count: u32 = 0;
        if (cls.elements.len > 0) {
            for (cls.elements) |el| switch (el) {
                .method => |idx| {
                    const m = cls.methods[idx];
                    if (!m.is_private) try c.emitClassMethod(ctor_slot, proto_slot, m);
                },
                .instance_field => |idx| try c.emitInstanceFieldInit(ctor_slot, &field_key_count, cls.instance_fields[idx]),
                .static_field => |idx| {
                    const f = cls.static_fields[idx];
                    if (!f.is_private) {
                        const slot = c.allocTemp();
                        static_key_slots[idx] = slot;
                        try c.emitPropertyKeyExpr(f.key);
                        if (f.key == .computed or f.key == .number) try c.emit(.to_property_key, &.{});
                        try c.emit(.init_local, &.{slot});
                    }
                },
            };
        } else {
            for (cls.methods) |m| {
                if (!m.is_private) try c.emitClassMethod(ctor_slot, proto_slot, m);
            }
            for (cls.instance_fields) |f| try c.emitInstanceFieldInit(ctor_slot, &field_key_count, f);
            for (cls.static_fields, 0..) |f, i| {
                if (!f.is_private) {
                    const slot = c.allocTemp();
                    static_key_slots[i] = slot;
                    try c.emitPropertyKeyExpr(f.key);
                    if (f.key == .computed or f.key == .number) try c.emit(.to_property_key, &.{});
                    try c.emit(.init_local, &.{slot});
                }
            }
        }

        // ES Step 29: bind the inner immutable class name before static field initializers & static blocks.
        if (name_b) |nb| {
            try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
            try c.initBinding(nb);
        }

        for (cls.methods) |m| {
            if (!m.is_static or !m.is_private) continue;
            try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
            try c.closure(m.func);
            switch (m.kind) {
                .method => try c.emit(.define_private_method, &.{try c.name(m.key.name)}),
                .getter => try c.emit(.define_private_accessor, &.{ try c.name(m.key.name), 0 }),
                .setter => try c.emit(.define_private_accessor, &.{ try c.name(m.key.name), 1 }),
            }
            try c.emit(.pop, &.{});
        }
        for (cls.static_items) |item| switch (item) {
            .field => |idx| {
                const f = cls.static_fields[idx];
                try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
                if (!f.is_private) {
                    try c.emit(.get_local, &.{ static_key_slots[idx].?, try c.name("<key>") });
                }
                if (f.init) |init_fn| {
                    try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
                    try c.closure(init_fn);
                    try c.emit(.run_static_init, &.{});
                } else {
                    try c.emit(.push_undefined, &.{});
                }
                if (f.is_private) {
                    try c.emit(.define_private_field, &.{try c.name(f.key.name)});
                } else {
                    const anon_flag: u32 = if (f.is_anon_fn_def) 1 else 0;
                    try c.emit(.define_public_field, &.{anon_flag});
                }
                try c.emit(.pop, &.{});
            },
            .block => |blk_fn| {
                try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
                try c.closure(blk_fn);
                try c.emit(.run_static_init, &.{});
                try c.emit(.pop, &.{});
            },
        };
        var si = cls.static_fields.len;
        while (si > 0) {
            si -= 1;
            if (static_key_slots[si]) |slot| {
                try c.emit(.clear_local, &.{slot});
                c.freeTemp();
            }
        }

        try c.emit(.get_local, &.{ ctor_slot, try c.name("<class>") });
        if (brand_b) |bb| {
            c.clearSlotInit(c.slotOf(bb));
            try c.emit(.clear_local, &.{c.slotOf(bb)});
        }
        if (name_b) |nb| {
            c.clearSlotInit(c.slotOf(nb));
            try c.emit(.clear_local, &.{c.slotOf(nb)});
        }
        try c.emit(.clear_local, &.{ctor_slot});
        try c.emit(.clear_local, &.{proto_slot});
    }
};

fn binaryOp(op: ast.BinaryOp) Op {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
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
        .loose_eq => .loose_eq,
        .loose_ne => .loose_ne,
        .in => .in,
        .instanceof => .instanceof,
        .logical_and, .logical_or, .nullish, .comma => unreachable, // control flow, handled by the caller
    };
}
