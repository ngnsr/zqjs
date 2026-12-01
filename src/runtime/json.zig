//! JSON.parse (M15.1) and JSON.stringify (M15.2).

const std = @import("std");
const Value = @import("value.zig").Value;
const Native = @import("value.zig").Native;
const heap_mod = @import("heap.zig");
const Object = heap_mod.Object;
const rt_mod = @import("runtime.zig");
const Runtime = rt_mod.Runtime;
const Error = rt_mod.Error;
const ops = @import("ops.zig");
const object = @import("object.zig");
const builtins = @import("builtins.zig");
const common = @import("builtins/common.zig");
const obj_builtins = @import("builtins/object.zig");
const bytecode = @import("../bytecode/bytecode.zig");

pub const parse_native: Native = .{ .name = "parse", .length = 2, .call = jsonParse };
pub const stringify_native: Native = .{ .name = "stringify", .length = 3, .call = jsonStringify };
pub const raw_json_native: Native = .{ .name = "rawJSON", .length = 1, .call = jsonRawJSON };
pub const is_raw_json_native: Native = .{ .name = "isRawJSON", .length = 1, .call = jsonIsRawJSON };

fn isJsonWhitespace(u: u16) bool {
    return u == 0x20 or u == 0x09 or u == 0x0A or u == 0x0D;
}

/// Validates that `units` is a single ECMA-404 JSON primitive with no leading/trailing
/// JSON whitespace (ES2026 `JSON.rawJSON`).
fn validateRawJsonPrimitive(rt: *Runtime, units: []const u16) Error!void {
    if (units.len == 0 or isJsonWhitespace(units[0]) or isJsonWhitespace(units[units.len - 1])) {
        return rt.throw(.SyntaxError, &.{.{ .ascii = "Invalid raw JSON text" }});
    }
    var p: Parser = .{
        .rt = rt,
        .realm = try builtins.realm(rt),
        .units = units,
    };
    switch (units[0]) {
        '{', '[' => return p.syntaxError("JSON.rawJSON cannot be an object or array"),
        '"' => try p.scanString(),
        't' => _ = try p.parseLiteral("true", Value.fromBool(true)),
        'f' => _ = try p.parseLiteral("false", Value.fromBool(false)),
        'n' => _ = try p.parseLiteral("null", .null),
        '-', '0'...'9' => try p.scanNumber(),
        else => return p.syntaxError("Unexpected token in JSON"),
    }
    if (p.pos != units.len) return p.syntaxError("Unexpected non-whitespace character after JSON");
}

fn jsonRawJSON(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    const text = if (args.len > 0) args[0] else Value.undefined;
    const str_val = try ops.toStringValue(rt, text);

    var root_buf = [_]Value{ str_val, .undefined };
    var roots: rt_mod.ValueRoots = .{ .values = &root_buf };
    try roots.register(rt);
    defer roots.unregister(rt);

    try validateRawJsonPrimitive(rt, str_val.asString().units);

    const r = try builtins.realm(rt);
    const obj = try rt.heap.newObject(null);
    root_buf[1] = Value.fromObject(obj);

    const raw_json_key = try rt.heap.internAscii("rawJSON");
    try rt.heap.defineProperty(obj, raw_json_key, .{
        .value = root_buf[0],
        .writable = false,
        .enumerable = true,
        .configurable = false,
    });
    obj.extensible = false;
    try rt.heap.weakMapSet(r.raw_json_objects, .{ .obj = &obj.obj }, root_buf[0]);
    return root_buf[1];
}

fn jsonIsRawJSON(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    const v = if (args.len > 0) args[0] else Value.undefined;
    if (!v.isObject()) return Value.fromBool(false);
    const r = try builtins.realm(rt);
    return Value.fromBool(heap_mod.Heap.weakMapHas(r.raw_json_objects, .{ .obj = &v.asObject().obj }));
}

const ObjectMap = std.AutoHashMapUnmanaged(object.Key, u32);

const ParseNode = struct {
    val: Value,
    kind: union(enum) {
        primitive: struct { start: usize, end: usize },
        array: struct { start: usize, len: usize },
        object: usize,
    },
};

/// Records initial parsed values and primitive source spans for `JSON.parse(text, reviver)`
/// (`json-parse-with-source`, ES2026). Allocated only when a callable reviver is supplied.
const ParseSnapshot = struct {
    units: []const u16,
    text_val: Value,
    nodes: std.ArrayList(ParseNode) = .empty,
    elements: std.ArrayList(u32) = .empty,
    objects: std.ArrayList(ObjectMap) = .empty,

    fn deinit(self: *ParseSnapshot, gpa: std.mem.Allocator) void {
        for (self.objects.items) |*m| m.deinit(gpa);
        self.objects.deinit(gpa);
        self.elements.deinit(gpa);
        self.nodes.deinit(gpa);
    }

    fn mark(ctx: *anyopaque, h: *heap_mod.Heap) void {
        const self: *ParseSnapshot = @ptrCast(@alignCast(ctx));
        h.markValue(self.text_val);
        for (self.nodes.items) |n| h.markValue(n.val);
        for (self.objects.items) |*m| {
            var it = m.keyIterator();
            while (it.next()) |k| switch (k.*) {
                .atom => |a| h.markObj(&a.obj),
                .symbol => |sym| h.markObj(&sym.obj),
                .index => {},
            };
        }
    }
};

/// Returns true if `reviver` could observe its 3rd argument (`context`, ES2026
/// `json-parse-with-source`). Pure 0/1/2-arg VM closures without `arguments` or
/// rest parameters cannot observe `context`, so we can skip building `ParseSnapshot`
/// and allocating `{ source }` context objects on every property.
fn reviverUsesContext(reviver: Value) bool {
    if (!reviver.isClosure()) return true;
    const cl = reviver.asClosure();
    if (cl.impl != .vm) return true;
    const proto: *const bytecode.Proto = @ptrCast(@alignCast(cl.impl.vm.proto));
    if (proto.param_count > 2) return true;
    const code = proto.code;
    var pc: usize = 0;
    while (pc < code.len) {
        const op: bytecode.Op = @fromBackingInt(@intCast(code[pc]));
        switch (op) {
            .make_arguments, .rest_array, .super_call_forward => return true,
            .get_arg => {
                const idx = bytecode.readU32(code, pc + 1);
                if (idx >= 2) return true;
            },
            else => {},
        }
        pc += op.size();
    }
    return false;
}

fn jsonParse(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    const text = if (args.len > 0) args[0] else Value.undefined;
    const text_val = try ops.toStringValue(rt, text);
    const has_reviver = args.len >= 2 and args[1].isFunction();
    const reviver = if (has_reviver) args[1] else Value.undefined;

    var text_roots_buf = [_]Value{ text_val, reviver };
    var text_roots: rt_mod.ValueRoots = .{ .values = &text_roots_buf };
    try text_roots.register(rt);
    defer text_roots.unregister(rt);

    const units = text_val.asString().units;
    if (!has_reviver) {
        return parse(rt, units);
    }

    const uses_ctx = reviverUsesContext(reviver);
    var snap: ParseSnapshot = .{ .units = units, .text_val = text_val };
    defer if (uses_ctx) snap.deinit(rt.gpa);
    if (uses_ctx) try rt.addRoots(.{ .ctx = &snap, .mark = ParseSnapshot.mark });
    defer if (uses_ctx) rt.removeRoots(&snap);

    const parsed: ParseResult = if (uses_ctx)
        try parseWithSnapshot(rt, units, &snap)
    else
        .{ .val = try parse(rt, units) };
    const r = try builtins.realm(rt);
    const root = try rt.heap.newObject(r.object_prototype);
    const empty_str = try rt.heap.internAscii("");
    var root_buf = [_]Value{ Value.fromObject(root), parsed.val, Value.fromString(empty_str) };
    var roots: rt_mod.ValueRoots = .{ .values = &root_buf };
    try roots.register(rt);
    defer roots.unregister(rt);

    try object.define(rt, root, object.namedAtom(empty_str), parsed.val);
    var internalizer: Internalizer = .{
        .rt = rt,
        .realm = r,
        .reviver = reviver,
        .snap = if (uses_ctx) &snap else null,
        .length_atom = empty_str,
        .source_atom = null,
    };
    try rt.addRoots(.{ .ctx = &internalizer, .mark = Internalizer.mark });
    defer rt.removeRoots(&internalizer);
    internalizer.length_atom = try rt.heap.internAscii("length");
    if (uses_ctx) internalizer.source_atom = try rt.heap.internAscii("source");

    return internalizer.internalize(
        root,
        object.namedAtom(empty_str),
        Value.fromString(empty_str),
        if (uses_ctx) parsed.node else null,
        0,
    );
}

const KeySliceRoot = struct {
    keys: []const object.Key,

    fn mark(ctx: *anyopaque, h: *heap_mod.Heap) void {
        const self: *KeySliceRoot = @ptrCast(@alignCast(ctx));
        for (self.keys) |k| switch (k) {
            .atom => |a| h.markObj(&a.obj),
            .symbol => |sym| h.markObj(&sym.obj),
            .index => {},
        };
    }
};

fn isArrayVal(rt: *Runtime, val: Value) Error!bool {
    var cur = val;
    while (cur.isObject()) {
        const o = cur.asObject();
        if (o.kind == .array) return true;
        if (o.kind == .proxy) {
            if (o.kind.proxy.handler == null) {
                return rt.throw(.TypeError, &.{.{ .ascii = "Cannot perform 'IsArray' on a proxy that has been revoked" }});
            }
            cur = o.kind.proxy.target orelse return false;
            continue;
        }
        return false;
    }
    return false;
}

fn createDataProperty(rt: *Runtime, target: Value, k: object.Key, v: Value) Error!void {
    _ = try obj_builtins.defineOwnPropertyParsed(rt, target, k, .{
        .has_val = true,
        .val = v,
        .has_writ = true,
        .writ_val = true,
        .has_enum = true,
        .enum_val = true,
        .has_conf = true,
        .conf_val = true,
    }, false);
}

fn formatU64(buf: *[24]u8, n_in: u64) []const u8 {
    if (n_in < 10) {
        buf[0] = @intCast('0' + n_in);
        return buf[0..1];
    }
    var n = n_in;
    var i: usize = buf.len;
    while (n > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
    }
    return buf[i..];
}

const Internalizer = struct {
    rt: *Runtime,
    realm: *const builtins.Realm,
    reviver: Value,
    snap: ?*const ParseSnapshot,
    length_atom: *heap_mod.String,
    source_atom: ?*heap_mod.String,
    small_idx: [64]?*heap_mod.String = @splat(null),

    fn mark(ctx: *anyopaque, h: *heap_mod.Heap) void {
        const self: *Internalizer = @ptrCast(@alignCast(ctx));
        h.markValue(self.reviver);
        h.markObj(&self.length_atom.obj);
        if (self.source_atom) |sa| h.markObj(&sa.obj);
        for (self.small_idx) |maybe_s| {
            if (maybe_s) |s| h.markObj(&s.obj);
        }
    }

    fn indexString(self: *Internalizer, i: u64) Error!*heap_mod.String {
        if (i < self.small_idx.len) {
            const idx: usize = @intCast(i);
            if (self.small_idx[idx]) |s| return s;
            var buf: [24]u8 = undefined;
            const s = try self.rt.heap.ascii(formatU64(&buf, i));
            self.small_idx[idx] = s;
            return s;
        }
        var buf: [24]u8 = undefined;
        return self.rt.heap.ascii(formatU64(&buf, i));
    }

    inline fn getProp(self: *Internalizer, holder: *Object, key: object.Key) Error!Value {
        if (holder.kind == .array and !holder.has_index_overrides and key == .index) {
            const idx = key.index;
            if (idx < holder.kind.array.items.len) {
                const raw = holder.kind.array.items[idx];
                if (!raw.isHole()) return raw;
            }
        } else if (holder.kind == .ordinary and holder.props == .shaped and key == .atom) {
            if (holder.props.shaped.shape) |leaf| {
                if (leaf.find(heap_mod.PropKey.fromAtom(key.atom))) |s| {
                    return holder.props.getShapedSlot(s.slot);
                }
            }
        }
        return object.get(self.rt, Value.fromObject(holder), key);
    }

    inline fn updateDataProperty(self: *Internalizer, target_obj: *Object, target: Value, k: object.Key, v: Value) Error!void {
        if (target_obj.kind == .array and target_obj.extensible and !target_obj.has_index_overrides and k == .index) {
            const idx = k.index;
            if (idx < target_obj.kind.array.items.len) {
                const existing = target_obj.kind.array.items[idx];
                if (!existing.isHole()) {
                    if (v.bits != existing.bits) self.rt.heap.storeElement(target_obj, idx, v);
                    return;
                }
            }
        } else if (target_obj.kind == .ordinary and target_obj.props == .shaped and k == .atom) {
            if (target_obj.props.shaped.shape) |leaf| {
                const pk = heap_mod.PropKey.fromAtom(k.atom);
                if (leaf.find(pk)) |s| {
                    if (s.attrs.writable and s.attrs.enumerable and s.attrs.configurable) {
                        const existing = target_obj.props.getShapedSlot(s.slot);
                        if (v.bits != existing.bits) try self.rt.heap.storePropKey(target_obj, pk, v);
                        return;
                    }
                }
            }
        }
        try createDataProperty(self.rt, target, k, v);
    }

    fn internalize(
        self: *Internalizer,
        holder: *Object,
        key: object.Key,
        name_val: Value,
        node_id: ?u32,
        depth: u16,
    ) Error!Value {
        const rt = self.rt;
        if (depth >= rt.limits.max_nesting_depth) return rt.limit(.nesting_depth);
        const val = try self.getProp(holder, key);
        var root_buf = [_]Value{ Value.fromObject(holder), name_val, val, .undefined, .undefined };
        var roots: rt_mod.ValueRoots = .{ .values = &root_buf };
        try roots.register(rt);
        defer roots.unregister(rt);

        const matched_node: ?ParseNode = if (self.snap) |sn| (if (node_id) |nid| blk: {
            const n = sn.nodes.items[nid];
            break :blk if (common.sameValue(val, n.val)) n else null;
        } else null) else null;

        if (val.isObject()) {
            const val_obj = val.asObject();
            if (try isArrayVal(rt, val)) {
                const len: u64 = if (val_obj.kind == .array)
                    val_obj.kind.array.items.len
                else blk: {
                    const len_val = try object.get(rt, val, object.namedAtom(self.length_atom));
                    const len_f = try common.toLength(rt, len_val);
                    break :blk @intFromFloat(len_f);
                };
                var i: u64 = 0;
                while (i < len) : (i += 1) {
                    const prop_str = try self.indexString(i);
                    const prop_val: Value = Value.fromString(prop_str);
                    root_buf[3] = prop_val;
                    const elem_key: object.Key = if (i <= std.math.maxInt(u32) - 1)
                        .{ .index = @intCast(i) }
                    else blk: {
                        var idx_buf: [24]u8 = undefined;
                        break :blk .{ .atom = try rt.heap.internAscii(formatU64(&idx_buf, i)) };
                    };
                    const child_nid: ?u32 = if (self.snap) |sn| (if (matched_node) |mn| switch (mn.kind) {
                        .array => |a| if (i < a.len) sn.elements.items[a.start + @as(usize, @intCast(i))] else null,
                        else => null,
                    } else null) else null;
                    const new_elem = try self.internalize(val_obj, elem_key, prop_val, child_nid, depth + 1);
                    root_buf[4] = new_elem;
                    if (new_elem.isUndefined()) {
                        _ = try object.delete(rt, val, elem_key);
                    } else {
                        try self.updateDataProperty(val_obj, val, elem_key, new_elem);
                    }
                    root_buf[3] = .undefined;
                    root_buf[4] = .undefined;
                }
            } else if (val_obj.kind == .ordinary and val_obj.props == .shaped) {
                if (val_obj.props.shaped.shape) |leaf| {
                    var shape_buf: [heap_mod.MAX_SHAPE_PROPS]*const heap_mod.Shape = undefined;
                    const ordered = leaf.collectOrdered(&shape_buf);
                    var has_index = false;
                    var key_vals: [heap_mod.MAX_SHAPE_PROPS]Value = undefined;
                    var n_keys: usize = 0;
                    for (ordered) |s| {
                        if (!s.attrs.enumerable or s.key.isSymbol()) continue;
                        const a = s.key.asAtom();
                        if (a.atom.?.index != null) {
                            has_index = true;
                            break;
                        }
                        key_vals[n_keys] = Value.fromString(a);
                        n_keys += 1;
                    }
                    if (!has_index) {
                        if (n_keys > 0) {
                            var key_roots: rt_mod.ValueRoots = .{ .values = key_vals[0..n_keys] };
                            try key_roots.register(rt);
                            defer key_roots.unregister(rt);
                            for (key_vals[0..n_keys]) |prop_val| {
                                const k: object.Key = .{ .atom = @constCast(prop_val.asString()) };
                                const child_nid: ?u32 = if (self.snap) |sn| (if (matched_node) |mn| switch (mn.kind) {
                                    .object => |map_idx| sn.objects.items[map_idx].get(k),
                                    else => null,
                                } else null) else null;
                                const new_elem = try self.internalize(val_obj, k, prop_val, child_nid, depth + 1);
                                root_buf[4] = new_elem;
                                if (new_elem.isUndefined()) {
                                    _ = try object.delete(rt, val, k);
                                } else {
                                    try self.updateDataProperty(val_obj, val, k, new_elem);
                                }
                                root_buf[4] = .undefined;
                            }
                        }
                    } else {
                        try self.internalizeObjectSlow(val_obj, val, matched_node, depth, &root_buf);
                    }
                }
            } else {
                try self.internalizeObjectSlow(val_obj, val, matched_node, depth, &root_buf);
            }
        }

        if (self.snap) |sn| {
            const context = try rt.heap.newObject(self.realm.object_prototype);
            root_buf[3] = Value.fromObject(context);
            if (!val.isObjectLike()) {
                if (matched_node) |mn| {
                    if (mn.kind == .primitive) {
                        const span = mn.kind.primitive;
                        const src_str = try rt.heap.newString(&.{.{ .utf16 = sn.units[span.start..span.end] }});
                        root_buf[4] = Value.fromString(src_str);
                        try object.define(rt, context, object.namedAtom(self.source_atom.?), root_buf[4]);
                    }
                }
            }
            return rt.callCallable(self.reviver, Value.fromObject(holder), &.{ name_val, val, root_buf[3] });
        }

        return rt.callCallable(self.reviver, Value.fromObject(holder), &.{ name_val, val });
    }

    fn internalizeObjectSlow(
        self: *Internalizer,
        val_obj: *Object,
        val: Value,
        matched_node: ?ParseNode,
        depth: u16,
        root_buf: *[5]Value,
    ) Error!void {
        const rt = self.rt;
        const keys = try object.ownKeys(rt, val_obj);
        defer rt.gpa.free(keys);
        var key_root: KeySliceRoot = .{ .keys = keys };
        try rt.addRoots(.{ .ctx = &key_root, .mark = KeySliceRoot.mark });
        defer rt.removeRoots(&key_root);

        for (keys) |k| {
            if (k == .symbol) continue;
            const prop_str = switch (k) {
                .atom => |a| a,
                .index => |i| try self.indexString(i),
                .symbol => unreachable,
            };
            const prop_val: Value = Value.fromString(prop_str);
            root_buf[3] = prop_val;
            const child_nid: ?u32 = if (self.snap) |sn| (if (matched_node) |mn| switch (mn.kind) {
                .object => |map_idx| sn.objects.items[map_idx].get(k),
                else => null,
            } else null) else null;
            const new_elem = try self.internalize(val_obj, k, prop_val, child_nid, depth + 1);
            root_buf[4] = new_elem;
            if (new_elem.isUndefined()) {
                _ = try object.delete(rt, val, k);
            } else {
                try self.updateDataProperty(val_obj, val, k, new_elem);
            }
            root_buf[3] = .undefined;
            root_buf[4] = .undefined;
        }
    }
};

const ParseResult = struct {
    val: Value,
    node: u32 = 0,
};

pub fn parse(rt: *Runtime, units: []const u16) Error!Value {
    const r = try builtins.realm(rt);
    var p: Parser = .{
        .rt = rt,
        .realm = r,
        .units = units,
    };
    defer p.str_buf.deinit(rt.gpa);

    const res = try p.parseValue();
    p.skipWhitespace();
    if (p.pos < p.units.len) return p.syntaxError("Unexpected non-whitespace character after JSON");
    return res.val;
}

fn parseWithSnapshot(rt: *Runtime, units: []const u16, snap: *ParseSnapshot) Error!ParseResult {
    const r = try builtins.realm(rt);
    var p: Parser = .{
        .rt = rt,
        .realm = r,
        .units = units,
        .snap = snap,
    };
    defer p.str_buf.deinit(rt.gpa);

    const res = try p.parseValue();
    p.skipWhitespace();
    if (p.pos < p.units.len) return p.syntaxError("Unexpected non-whitespace character after JSON");
    return res;
}

const Parser = struct {
    rt: *Runtime,
    realm: *const builtins.Realm,
    units: []const u16,
    snap: ?*ParseSnapshot = null,
    pos: usize = 0,
    depth: u16 = 0,
    str_buf: std.ArrayList(u16) = .empty,

    fn syntaxError(p: *Parser, msg: []const u8) Error {
        return p.rt.throw(.SyntaxError, &.{.{ .ascii = msg }});
    }

    fn skipWhitespace(p: *Parser) void {
        while (p.pos < p.units.len) {
            if (isJsonWhitespace(p.units[p.pos])) {
                p.pos += 1;
            } else {
                return;
            }
        }
    }

    fn parseValue(p: *Parser) Error!ParseResult {
        p.skipWhitespace();
        if (p.pos >= p.units.len) return p.syntaxError("Unexpected end of JSON input");
        const start = p.pos;
        const val: Value = switch (p.units[p.pos]) {
            '{' => return p.parseObject(),
            '[' => return p.parseArray(),
            '"' => Value.fromString(try p.parseString()),
            't' => try p.parseLiteral("true", Value.fromBool(true)),
            'f' => try p.parseLiteral("false", Value.fromBool(false)),
            'n' => try p.parseLiteral("null", .null),
            '-', '0'...'9' => try p.parseNumber(),
            else => return p.syntaxError("Unexpected token in JSON"),
        };
        if (p.snap) |snap| {
            const node_id: u32 = @intCast(snap.nodes.items.len);
            try snap.nodes.append(p.rt.gpa, .{
                .val = val,
                .kind = .{ .primitive = .{ .start = start, .end = p.pos } },
            });
            return .{ .val = val, .node = node_id };
        }
        return .{ .val = val };
    }

    fn parseObject(p: *Parser) Error!ParseResult {
        if (p.depth >= p.rt.limits.max_nesting_depth) return p.rt.limit(.nesting_depth);
        p.depth += 1;
        defer p.depth -= 1;

        p.pos += 1; // '{'
        const obj = try p.rt.heap.newObject(p.realm.object_prototype);
        var root_buf = [_]Value{ Value.fromObject(obj), .undefined, .undefined };
        var roots: rt_mod.ValueRoots = .{ .values = &root_buf };
        try roots.register(p.rt);
        defer roots.unregister(p.rt);

        var node_id: u32 = 0;
        var map_idx: usize = 0;
        if (p.snap) |snap| {
            map_idx = snap.objects.items.len;
            try snap.objects.append(p.rt.gpa, .{});
            node_id = @intCast(snap.nodes.items.len);
            try snap.nodes.append(p.rt.gpa, .{
                .val = Value.fromObject(obj),
                .kind = .{ .object = map_idx },
            });
        }

        p.skipWhitespace();
        if (p.pos < p.units.len and p.units[p.pos] == '}') {
            p.pos += 1;
            return .{ .val = Value.fromObject(obj), .node = node_id };
        }

        while (true) {
            p.skipWhitespace();
            if (p.pos >= p.units.len or p.units[p.pos] != '"') {
                return p.syntaxError("Expected property name in JSON");
            }
            const key_units = try p.parseStringUnits();
            const key = try object.keyUnits(p.rt, key_units);
            root_buf[1] = if (key == .atom) Value.fromString(key.atom) else .undefined;
            p.skipWhitespace();
            if (p.pos >= p.units.len or p.units[p.pos] != ':') {
                return p.syntaxError("Expected ':' after property name in JSON");
            }
            p.pos += 1;
            const child = try p.parseValue();
            root_buf[2] = child.val;
            try object.define(p.rt, obj, key, child.val);
            if (p.snap) |snap| {
                try snap.objects.items[map_idx].put(p.rt.gpa, key, child.node);
            }
            root_buf[1] = .undefined;
            root_buf[2] = .undefined;
            p.skipWhitespace();
            if (p.pos >= p.units.len) return p.syntaxError("Unexpected end of JSON input");
            switch (p.units[p.pos]) {
                ',' => p.pos += 1,
                '}' => {
                    p.pos += 1;
                    return .{ .val = Value.fromObject(obj), .node = node_id };
                },
                else => return p.syntaxError("Expected ',' or '}' in JSON object"),
            }
        }
    }

    fn parseArray(p: *Parser) Error!ParseResult {
        if (p.depth >= p.rt.limits.max_nesting_depth) return p.rt.limit(.nesting_depth);
        p.depth += 1;
        defer p.depth -= 1;

        p.pos += 1; // '['
        const arr = try p.rt.heap.newArray(p.realm.array_prototype);
        var root_buf = [_]Value{ Value.fromObject(arr), .undefined };
        var roots: rt_mod.ValueRoots = .{ .values = &root_buf };
        try roots.register(p.rt);
        defer roots.unregister(p.rt);

        var node_id: u32 = 0;
        var elems: std.ArrayList(u32) = .empty;
        defer elems.deinit(p.rt.gpa);
        if (p.snap) |snap| {
            node_id = @intCast(snap.nodes.items.len);
            try snap.nodes.append(p.rt.gpa, .{
                .val = Value.fromObject(arr),
                .kind = .{ .array = .{ .start = 0, .len = 0 } },
            });
        }

        p.skipWhitespace();
        if (p.pos < p.units.len and p.units[p.pos] == ']') {
            p.pos += 1;
            return .{ .val = Value.fromObject(arr), .node = node_id };
        }

        while (true) {
            const child = try p.parseValue();
            root_buf[1] = child.val;
            try p.rt.heap.appendElement(arr, child.val);
            if (p.snap != null) try elems.append(p.rt.gpa, child.node);
            root_buf[1] = .undefined;
            p.skipWhitespace();
            if (p.pos >= p.units.len) return p.syntaxError("Unexpected end of JSON input");
            switch (p.units[p.pos]) {
                ',' => p.pos += 1,
                ']' => {
                    p.pos += 1;
                    if (p.snap) |snap| {
                        const start = snap.elements.items.len;
                        try snap.elements.appendSlice(p.rt.gpa, elems.items);
                        snap.nodes.items[node_id].kind = .{ .array = .{ .start = start, .len = elems.items.len } };
                    }
                    return .{ .val = Value.fromObject(arr), .node = node_id };
                },
                else => return p.syntaxError("Expected ',' or ']' in JSON array"),
            }
        }
    }

    fn scanString(p: *Parser) Error!void {
        p.pos += 1; // opening '"'
        while (p.pos < p.units.len) {
            const u = p.units[p.pos];
            if (u == '"') {
                p.pos += 1;
                return;
            }
            if (u < 0x20) return p.syntaxError("Unescaped control character in JSON string");
            if (u == '\\') {
                p.pos += 1;
                if (p.pos >= p.units.len) return p.syntaxError("Unterminated string in JSON");
                const esc = p.units[p.pos];
                p.pos += 1;
                switch (esc) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                    'u' => _ = try p.parseHex4(),
                    else => return p.syntaxError("Bad escaped character in JSON"),
                }
            } else {
                p.pos += 1;
            }
        }
        return p.syntaxError("Unterminated string in JSON");
    }

    fn scanNumber(p: *Parser) Error!void {
        if (p.units[p.pos] == '-') {
            p.pos += 1;
            if (p.pos >= p.units.len) return p.syntaxError("Invalid number in JSON");
        }
        if (p.units[p.pos] == '0') {
            p.pos += 1;
            if (p.pos < p.units.len and isDigit(p.units[p.pos])) {
                return p.syntaxError("Unexpected number in JSON");
            }
        } else if (p.units[p.pos] >= '1' and p.units[p.pos] <= '9') {
            p.pos += 1;
            while (p.pos < p.units.len and isDigit(p.units[p.pos])) p.pos += 1;
        } else {
            return p.syntaxError("Invalid number in JSON");
        }

        if (p.pos < p.units.len and p.units[p.pos] == '.') {
            p.pos += 1;
            if (p.pos >= p.units.len or !isDigit(p.units[p.pos])) {
                return p.syntaxError("Invalid number in JSON");
            }
            while (p.pos < p.units.len and isDigit(p.units[p.pos])) p.pos += 1;
        }

        if (p.pos < p.units.len and (p.units[p.pos] == 'e' or p.units[p.pos] == 'E')) {
            p.pos += 1;
            if (p.pos < p.units.len and (p.units[p.pos] == '+' or p.units[p.pos] == '-')) p.pos += 1;
            if (p.pos >= p.units.len or !isDigit(p.units[p.pos])) {
                return p.syntaxError("Invalid number in JSON");
            }
            while (p.pos < p.units.len and isDigit(p.units[p.pos])) p.pos += 1;
        }
    }

    fn parseString(p: *Parser) Error!*heap_mod.String {
        const units = try p.parseStringUnits();
        return p.rt.heap.newString(&.{.{ .utf16 = units }});
    }

    fn parseStringUnits(p: *Parser) Error![]const u16 {
        p.pos += 1; // opening '"'
        const start = p.pos;
        const units = p.units;

        // Fast zero-copy scan using 8-lane SIMD for strings without escapes.
        const V = @Vector(8, u16);
        const v_ctrl: V = @splat(0x20);
        const v_quote: V = @splat('"');
        const v_slash: V = @splat('\\');
        var i = start;
        while (i + 8 <= units.len) : (i += 8) {
            const chunk: V = units[i..][0..8].*;
            const b1: @Vector(8, u1) = @bitCast(chunk < v_ctrl);
            const b2: @Vector(8, u1) = @bitCast(chunk == v_quote);
            const b3: @Vector(8, u1) = @bitCast(chunk == v_slash);
            if (@reduce(.Or, b1 | b2 | b3) != 0) break;
        }
        while (i < units.len) : (i += 1) {
            const u = units[i];
            if (u == '"') {
                const len = i - start;
                if (len > p.rt.limits.max_string_length) return p.rt.limit(.string_length);
                p.pos = i + 1;
                return units[start..i];
            }
            if (u < 0x20) return p.syntaxError("Unescaped control character in JSON string");
            if (u == '\\') break;
        }
        if (i >= units.len) return p.syntaxError("Unterminated string in JSON");

        // Slow path: string contains at least one backslash escape.
        p.str_buf.clearRetainingCapacity();
        if (i > start) {
            if (i - start > p.rt.limits.max_string_length) return p.rt.limit(.string_length);
            try p.str_buf.appendSlice(p.rt.gpa, units[start..i]);
        }
        p.pos = i;

        while (p.pos < p.units.len) {
            const u = p.units[p.pos];
            if (u == '"') {
                p.pos += 1;
                return p.str_buf.items;
            }
            if (u < 0x20) return p.syntaxError("Unescaped control character in JSON string");
            if (p.str_buf.items.len >= p.rt.limits.max_string_length) return p.rt.limit(.string_length);
            if (u == '\\') {
                p.pos += 1;
                if (p.pos >= p.units.len) return p.syntaxError("Unterminated string in JSON");
                const esc = p.units[p.pos];
                p.pos += 1;
                const ch: u16 = switch (esc) {
                    '"', '\\', '/' => esc,
                    'b' => 0x08,
                    'f' => 0x0C,
                    'n' => 0x0A,
                    'r' => 0x0D,
                    't' => 0x09,
                    'u' => try p.parseHex4(),
                    else => return p.syntaxError("Bad escaped character in JSON"),
                };
                try p.str_buf.append(p.rt.gpa, ch);
            } else {
                p.pos += 1;
                try p.str_buf.append(p.rt.gpa, u);
            }
        }
        return p.syntaxError("Unterminated string in JSON");
    }

    fn parseHex4(p: *Parser) Error!u16 {
        if (p.pos + 4 > p.units.len) return p.syntaxError("Bad Unicode escape in JSON");
        var out: u16 = 0;
        for (p.units[p.pos .. p.pos + 4]) |u| {
            const d: u16 = switch (u) {
                '0'...'9' => u - '0',
                'a'...'f' => u - 'a' + 10,
                'A'...'F' => u - 'A' + 10,
                else => return p.syntaxError("Bad Unicode escape in JSON"),
            };
            out = (out << 4) | d;
        }
        p.pos += 4;
        return out;
    }

    fn parseLiteral(p: *Parser, lit: []const u8, val: Value) Error!Value {
        if (p.pos + lit.len > p.units.len) return p.syntaxError("Unexpected end of JSON input");
        for (lit, 0..) |c, i| {
            if (p.units[p.pos + i] != c) return p.syntaxError("Unexpected token in JSON");
        }
        p.pos += lit.len;
        return val;
    }

    fn parseNumber(p: *Parser) Error!Value {
        const start = p.pos;
        const units = p.units;
        var pos = start;
        var neg = false;
        if (units[pos] == '-') {
            neg = true;
            pos += 1;
            if (pos >= units.len) return p.syntaxError("Invalid number in JSON");
        }
        var acc: u64 = 0;
        var digits: usize = 0;
        if (units[pos] == '0') {
            pos += 1;
            digits = 1;
            if (pos < units.len and isDigit(units[pos])) {
                return p.syntaxError("Unexpected number in JSON");
            }
        } else if (units[pos] >= '1' and units[pos] <= '9') {
            while (pos < units.len and isDigit(units[pos])) : (pos += 1) {
                digits += 1;
                if (digits <= 15) {
                    acc = acc * 10 + (units[pos] - '0');
                }
            }
        } else {
            return p.syntaxError("Invalid number in JSON");
        }

        // Fast path for exact integers (<= 15 digits, no fraction or exponent).
        if (digits <= 15 and (pos >= units.len or (units[pos] != '.' and units[pos] != 'e' and units[pos] != 'E'))) {
            p.pos = pos;
            if (neg) {
                return if (acc == 0) Value.fromNumber(-0.0) else Value.fromNumber(-@as(f64, @floatFromInt(acc)));
            }
            return Value.fromNumber(@as(f64, @floatFromInt(acc)));
        }

        // Slow path: floating point, exponent, or >15 digits.
        p.pos = start;
        try p.scanNumber();

        const slice = p.units[start..p.pos];
        var stack_buf: [128]u8 = undefined;
        const heap_buf = if (slice.len > stack_buf.len) try p.rt.gpa.alloc(u8, slice.len) else null;
        defer if (heap_buf) |b| p.rt.gpa.free(b);
        const ascii = if (heap_buf) |b| b else stack_buf[0..slice.len];
        for (slice, 0..) |u, i| ascii[i] = @intCast(u);

        const n = std.fmt.parseFloat(f64, ascii) catch return p.syntaxError("Invalid number in JSON");
        return Value.fromNumber(n);
    }

    fn isDigit(u: u16) bool {
        return u >= '0' and u <= '9';
    }
};

// ------------------------------------------------------------ JSON.stringify (M15.2)

const StringListRoot = struct {
    list: *const std.ArrayList(*const heap_mod.String),

    fn mark(ctx: *anyopaque, h: *heap_mod.Heap) void {
        const self: *StringListRoot = @ptrCast(@alignCast(ctx));
        for (self.list.items) |str| h.markObj(@constCast(&str.obj));
    }
};

fn jsonStringify(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    const val = if (args.len > 0) args[0] else Value.undefined;
    var replacer_fn: ?Value = null;
    var prop_list: std.ArrayList(*const heap_mod.String) = .empty;
    defer prop_list.deinit(rt.gpa);

    var root_buf = [_]Value{ val, if (args.len >= 2) args[1] else .undefined, if (args.len >= 3) args[2] else .undefined, .undefined };
    var roots: rt_mod.ValueRoots = .{ .values = &root_buf };
    try roots.register(rt);
    defer roots.unregister(rt);

    var prop_list_root: StringListRoot = .{ .list = &prop_list };
    try rt.addRoots(.{ .ctx = &prop_list_root, .mark = StringListRoot.mark });
    defer rt.removeRoots(&prop_list_root);

    var use_prop_list = false;
    if (args.len >= 2) {
        if (args[1].isFunction()) {
            replacer_fn = args[1];
        } else if (try isArrayVal(rt, args[1])) {
            use_prop_list = true;
            const replacer = args[1];
            const len_val = try object.get(rt, replacer, try object.named(rt, "length"));
            root_buf[3] = len_val;
            const len_f = try common.toLength(rt, len_val);
            root_buf[3] = .undefined;
            const len: u64 = @intFromFloat(len_f);
            var k: u64 = 0;
            while (k < len) : (k += 1) {
                const elem_key: object.Key = if (k <= std.math.maxInt(u32) - 1)
                    .{ .index = @intCast(k) }
                else blk: {
                    var idx_buf: [24]u8 = undefined;
                    const idx_str = std.fmt.bufPrint(&idx_buf, "{d}", .{k}) catch unreachable;
                    break :blk .{ .atom = try rt.heap.internAscii(idx_str) };
                };
                const item = try object.get(rt, replacer, elem_key);
                root_buf[3] = item;
                const cand: ?*const heap_mod.String = switch (item.unpack()) {
                    .string => |s| s,
                    .number => |n| blk: {
                        var buf: ops.NumberBuf = undefined;
                        break :blk try rt.heap.ascii(ops.formatNumber(&buf, n));
                    },
                    .object => |o| if (o.kind == .primitive_wrapper and (o.kind.primitive_wrapper.isString() or o.kind.primitive_wrapper.isNumber()))
                        (try ops.toStringValue(rt, item)).asString()
                    else
                        null,
                    else => null,
                };
                root_buf[3] = .undefined;
                if (cand) |c| {
                    var dup = false;
                    for (prop_list.items) |existing| {
                        if (std.mem.eql(u16, existing.units, c.units)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try prop_list.append(rt.gpa, c);
                }
            }
        }
    }

    var gap_buf: [10]u16 = undefined;
    var gap_len: usize = 0;
    if (args.len >= 3) {
        var space = args[2];
        if (space.isObject() and space.asObject().kind == .primitive_wrapper) {
            const pv = space.asObject().kind.primitive_wrapper;
            if (pv.isNumber()) {
                space = Value.fromNumber(try ops.toNumber(rt, space));
            } else if (pv.isString()) {
                space = try ops.toStringValue(rt, space);
            }
        }
        switch (space.unpack()) {
            .number => |n| {
                if (!std.math.isNan(n)) {
                    const clamped = if (std.math.isInf(n))
                        (if (n > 0) @as(f64, 10.0) else @as(f64, 0.0))
                    else
                        @min(10.0, @max(0.0, @trunc(n)));
                    gap_len = @intFromFloat(clamped);
                    @memset(gap_buf[0..gap_len], ' ');
                }
            },
            .string => |str| {
                gap_len = @min(10, str.units.len);
                @memcpy(gap_buf[0..gap_len], str.units[0..gap_len]);
            },
            else => {},
        }
    }

    return (try stringifyWithOptions(rt, val, replacer_fn, if (use_prop_list) prop_list.items else null, gap_buf[0..gap_len])) orelse Value.undefined;
}

pub fn stringify(rt: *Runtime, val: Value) Error!?Value {
    return stringifyWithOptions(rt, val, null, null, &.{});
}

fn stringifyWithOptions(
    rt: *Runtime,
    val: Value,
    replacer_fn: ?Value,
    property_list: ?[]const *const heap_mod.String,
    gap: []const u16,
) Error!?Value {
    const r = try builtins.realm(rt);
    const to_json_atom = try rt.heap.internAscii("toJSON");
    var s: Stringifier = .{
        .rt = rt,
        .to_json_atom = to_json_atom,
        .raw_json_objects = r.raw_json_objects,
        .replacer_fn = replacer_fn,
        .property_list = property_list,
        .gap = gap,
    };
    defer s.out.deinit(rt.gpa);
    defer s.stack.deinit(rt.gpa);
    try s.out.ensureTotalCapacity(rt.gpa, 256);

    try rt.addRoots(.{ .ctx = &s, .mark = Stringifier.mark });
    defer rt.removeRoots(&s);

    const holder = try rt.heap.newObject(r.object_prototype);
    const empty_str = try rt.heap.internAscii("");
    const empty_key: Value = Value.fromString(empty_str);

    var val_roots_buf = [_]Value{ val, Value.fromObject(holder), empty_key };
    var val_roots = rt_mod.ValueRoots{ .values = &val_roots_buf };
    try val_roots.register(rt);
    defer val_roots.unregister(rt);

    try object.define(rt, holder, object.namedAtom(empty_str), val);
    if (!try s.writeValue(Value.fromObject(holder), val, empty_key)) return null;
    const str = try rt.heap.newString(&.{.{ .utf16 = s.out.items }});
    return Value.fromString(str);
}

const Stringifier = struct {
    const KeyNode = struct {
        keys: []const object.Key,
        prev: ?*KeyNode,
    };

    rt: *Runtime,
    to_json_atom: *heap_mod.String,
    raw_json_objects: *const Object,
    replacer_fn: ?Value = null,
    property_list: ?[]const *const heap_mod.String = null,
    gap: []const u16 = &.{},
    out: std.ArrayList(u16) = .empty,
    stack: std.ArrayList(*Object) = .empty,
    key_nodes: ?*KeyNode = null,

    fn mark(ctx: *anyopaque, h: *heap_mod.Heap) void {
        const s: *Stringifier = @ptrCast(@alignCast(ctx));
        h.markObj(@constCast(&s.to_json_atom.obj));
        if (s.replacer_fn) |rf| h.markValue(rf);
        if (s.property_list) |pl| {
            for (pl) |str| h.markObj(@constCast(&str.obj));
        }
        for (s.stack.items) |o| h.markObj(&o.obj);
        var kn = s.key_nodes;
        while (kn) |node| : (kn = node.prev) {
            for (node.keys) |k| switch (k) {
                .atom => |a| h.markObj(&a.obj),
                .symbol => |sym| h.markObj(&sym.obj),
                .index => {},
            };
        }
    }

    fn writeIndent(s: *Stringifier, level: usize) Error!void {
        try s.writeUnit('\n');
        for (0..level) |_| {
            if (s.out.items.len + s.gap.len > s.rt.limits.max_string_length) return s.rt.limit(.string_length);
            try s.out.ensureUnusedCapacity(s.rt.gpa, s.gap.len);
            for (s.gap) |u| s.out.appendAssumeCapacity(u);
        }
    }

    fn writeUnit(s: *Stringifier, u: u16) Error!void {
        if (s.out.items.len >= s.rt.limits.max_string_length) return s.rt.limit(.string_length);
        try s.out.append(s.rt.gpa, u);
    }

    fn writeAscii(s: *Stringifier, text: []const u8) Error!void {
        if (s.out.items.len + text.len > s.rt.limits.max_string_length) return s.rt.limit(.string_length);
        try s.out.ensureUnusedCapacity(s.rt.gpa, text.len);
        for (text) |c| s.out.appendAssumeCapacity(c);
    }

    fn writeUnits(s: *Stringifier, units: []const u16) Error!void {
        if (s.out.items.len + units.len > s.rt.limits.max_string_length) return s.rt.limit(.string_length);
        try s.out.appendSlice(s.rt.gpa, units);
    }

    fn writeValue(s: *Stringifier, holder_val: Value, v_in: Value, key_val: Value) Error!bool {
        heap_mod.checkValue(v_in);
        var v = v_in;
        var roots_buf = [_]Value{ holder_val, v, key_val };
        var roots = rt_mod.ValueRoots{ .values = &roots_buf };
        const may_call = v.isObjectLike() or s.replacer_fn != null;
        if (may_call) try roots.register(s.rt);
        defer if (may_call) roots.unregister(s.rt);

        if (v.isObjectLike() or v.isBigInt()) {
            const to_json = try object.get(s.rt, v, object.namedAtom(s.to_json_atom));
            if (to_json.isFunction()) {
                v = try s.rt.callCallable(to_json, v, &.{key_val});
                roots_buf[1] = v;
            }
        }
        if (s.replacer_fn) |rf| {
            v = try s.rt.callCallable(rf, holder_val, &.{ key_val, v });
            roots_buf[1] = v;
        }
        if (v.isObject() and v.asObject().kind == .primitive_wrapper) {
            const pv = v.asObject().kind.primitive_wrapper;
            if (pv.isNumber()) {
                v = Value.fromNumber(try ops.toNumber(s.rt, v));
                roots_buf[1] = v;
            } else if (pv.isString()) {
                v = try ops.toStringValue(s.rt, v);
                roots_buf[1] = v;
            } else if (pv.isBool() or pv.isBigInt()) {
                v = pv;
                roots_buf[1] = v;
            }
        }

        switch (v.unpack()) {
            .undefined, .native, .closure, .symbol => return false,
            .bigint => return s.rt.throw(.TypeError, &.{.{ .ascii = "Do not know how to serialize a BigInt" }}),
            .null => {
                try s.writeAscii("null");
                return true;
            },
            .boolean => |b| {
                try s.writeAscii(if (b) "true" else "false");
                return true;
            },
            .number => |n| {
                if (std.math.isNan(n) or std.math.isInf(n)) {
                    try s.writeAscii("null");
                } else if (n >= -2147483648.0 and n <= 2147483647.0) {
                    const iv: i32 = @intFromFloat(n);
                    if (@as(f64, @floatFromInt(iv)) == n) {
                        var ibuf: [24]u8 = undefined;
                        if (iv < 0) {
                            try s.writeUnit('-');
                            const abs_u: u64 = @intCast(-@as(i64, iv));
                            try s.writeAscii(formatU64(&ibuf, abs_u));
                        } else {
                            try s.writeAscii(formatU64(&ibuf, @intCast(iv)));
                        }
                    } else {
                        var buf: ops.NumberBuf = undefined;
                        try s.writeAscii(ops.formatNumber(&buf, n));
                    }
                } else {
                    var buf: ops.NumberBuf = undefined;
                    try s.writeAscii(ops.formatNumber(&buf, n));
                }
                return true;
            },
            .string => |str| {
                try s.writeString(str.units);
                return true;
            },
            .object => |o| {
                if (heap_mod.Heap.weakMapGet(s.raw_json_objects, .{ .obj = &o.obj })) |raw_val| {
                    try s.writeUnits(raw_val.asString().units);
                    return true;
                }
                if (try builtins.isArray(s.rt, Value.fromObject(o))) {
                    if (o.kind == .array) {
                        try s.writeArray(o);
                    } else {
                        try s.writeArrayLike(o);
                    }
                } else {
                    try s.writeObject(o);
                }
                return true;
            },
        }
    }

    fn pushAncestor(s: *Stringifier, o: *Object) Error!void {
        for (s.stack.items) |anc| {
            if (anc == o) return s.rt.throw(.TypeError, &.{.{ .ascii = "Converting circular structure to JSON" }});
        }
        if (s.stack.items.len >= s.rt.limits.max_nesting_depth) return s.rt.limit(.nesting_depth);
        try s.stack.append(s.rt.gpa, o);
    }

    fn writeArray(s: *Stringifier, arr: *Object) Error!void {
        try s.pushAncestor(arr);
        defer _ = s.stack.pop();

        const len = arr.kind.array.items.len;
        if (len == 0) {
            try s.writeAscii("[]");
            return;
        }

        var roots_buf = [_]Value{ Value.fromObject(arr), .undefined, .undefined };
        var roots = rt_mod.ValueRoots{ .values = &roots_buf };
        try roots.register(s.rt);
        defer roots.unregister(s.rt);

        const step_indent = s.stack.items.len;
        try s.writeUnit('[');
        for (0..len) |i| {
            if (i > 0) try s.writeUnit(',');
            if (s.gap.len > 0) try s.writeIndent(step_indent);
            const raw: Value = if (i < arr.kind.array.items.len) arr.kind.array.items[i] else .undefined;
            const elem: Value = if (raw.isHole()) try object.get(s.rt, Value.fromObject(arr), .{ .index = @intCast(i) }) else raw;
            const key_val: Value = if (s.replacer_fn != null or elem.isObjectLike() or elem.isBigInt()) blk: {
                roots_buf[2] = elem;
                var buf: [24]u8 = undefined;
                const kv: Value = Value.fromString(try s.rt.heap.ascii(formatU64(&buf, i)));
                roots_buf[1] = kv;
                break :blk kv;
            } else .undefined;
            if (!try s.writeValue(Value.fromObject(arr), elem, key_val)) try s.writeAscii("null");
            roots_buf[1] = .undefined;
            roots_buf[2] = .undefined;
        }
        if (s.gap.len > 0) try s.writeIndent(step_indent - 1);
        try s.writeUnit(']');
    }

    fn writeArrayLike(s: *Stringifier, arr: *Object) Error!void {
        try s.pushAncestor(arr);
        defer _ = s.stack.pop();

        var roots_buf = [_]Value{ Value.fromObject(arr), .undefined, .undefined };
        var roots = rt_mod.ValueRoots{ .values = &roots_buf };
        try roots.register(s.rt);
        defer roots.unregister(s.rt);

        const len_val = try object.get(s.rt, Value.fromObject(arr), try object.named(s.rt, "length"));
        const len_n = try ops.toNumber(s.rt, len_val);
        const len: usize = if (std.math.isNan(len_n) or len_n <= 0) 0 else @intFromFloat(@min(@trunc(len_n), @as(f64, @floatFromInt(s.rt.limits.max_stack_slots))));
        if (len == 0) {
            try s.writeAscii("[]");
            return;
        }

        const step_indent = s.stack.items.len;
        try s.writeUnit('[');
        for (0..len) |i| {
            if (i > 0) try s.writeUnit(',');
            if (s.gap.len > 0) try s.writeIndent(step_indent);
            const elem = try object.get(s.rt, Value.fromObject(arr), .{ .index = @intCast(i) });
            roots_buf[2] = elem;
            var buf: [20]u8 = undefined;
            const idx_str = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
            const key_val: Value = Value.fromString(try s.rt.heap.ascii(idx_str));
            roots_buf[1] = key_val;
            if (!try s.writeValue(Value.fromObject(arr), elem, key_val)) try s.writeAscii("null");
            roots_buf[2] = .undefined;
        }
        if (s.gap.len > 0) try s.writeIndent(step_indent - 1);
        try s.writeUnit(']');
    }

    fn writeObject(s: *Stringifier, obj: *Object) Error!void {
        try s.pushAncestor(obj);
        defer _ = s.stack.pop();

        var roots_buf = [_]Value{ Value.fromObject(obj), .undefined };
        var roots = rt_mod.ValueRoots{ .values = &roots_buf };
        try roots.register(s.rt);
        defer roots.unregister(s.rt);

        const step_indent = s.stack.items.len;
        try s.writeUnit('{');
        var wrote = false;

        if (s.property_list) |pl| {
            for (pl) |prop_str| {
                const key_val: Value = Value.fromString(prop_str);
                roots_buf[1] = key_val;
                const k = try object.keyUnits(s.rt, prop_str.units);
                const val = try object.get(s.rt, Value.fromObject(obj), k);
                const mark_pos = s.out.items.len;
                if (wrote) try s.writeUnit(',');
                if (s.gap.len > 0) try s.writeIndent(step_indent);
                try s.writeString(prop_str.units);
                try s.writeUnit(':');
                if (s.gap.len > 0) try s.writeUnit(' ');
                if (try s.writeValue(Value.fromObject(obj), val, key_val)) {
                    wrote = true;
                } else {
                    s.out.items.len = mark_pos;
                }
            }
        } else if (obj.kind == .ordinary and obj.props == .shaped) {
            if (obj.props.shaped.shape) |leaf| {
                var shape_buf: [heap_mod.MAX_SHAPE_PROPS]*const heap_mod.Shape = undefined;
                const ordered = leaf.collectOrdered(&shape_buf);
                var has_index = false;
                var key_vals: [heap_mod.MAX_SHAPE_PROPS]Value = undefined;
                var slots: [heap_mod.MAX_SHAPE_PROPS]u16 = undefined;
                var n_keys: usize = 0;
                for (ordered) |sh| {
                    if (!sh.attrs.enumerable or sh.key.isSymbol()) continue;
                    const a = sh.key.asAtom();
                    if (a.atom.?.index != null) {
                        has_index = true;
                        break;
                    }
                    key_vals[n_keys] = Value.fromString(a);
                    slots[n_keys] = sh.slot;
                    n_keys += 1;
                }
                if (!has_index) {
                    if (n_keys > 0) {
                        var key_roots: rt_mod.ValueRoots = .{ .values = key_vals[0..n_keys] };
                        try key_roots.register(s.rt);
                        defer key_roots.unregister(s.rt);
                        for (key_vals[0..n_keys], slots[0..n_keys]) |key_val, slot| {
                            const atom = @constCast(key_val.asString());
                            const val: Value = if (obj.props == .shaped and obj.props.shaped.shape == leaf)
                                obj.props.getShapedSlot(slot)
                            else
                                try object.get(s.rt, Value.fromObject(obj), .{ .atom = atom });
                            if (s.replacer_fn == null) {
                                switch (val.unpack()) {
                                    .undefined, .native, .closure, .symbol => continue,
                                    else => {},
                                }
                            }
                            const mark_pos = s.out.items.len;
                            if (wrote) try s.writeUnit(',');
                            if (s.gap.len > 0) try s.writeIndent(step_indent);
                            try s.writeString(atom.units);
                            try s.writeUnit(':');
                            if (s.gap.len > 0) try s.writeUnit(' ');
                            if (try s.writeValue(Value.fromObject(obj), val, key_val)) {
                                wrote = true;
                            } else {
                                s.out.items.len = mark_pos;
                            }
                        }
                    }
                } else {
                    try s.writeObjectSlow(obj, step_indent, &wrote, &roots_buf);
                }
            }
        } else {
            try s.writeObjectSlow(obj, step_indent, &wrote, &roots_buf);
        }
        if (wrote and s.gap.len > 0) try s.writeIndent(step_indent - 1);
        try s.writeUnit('}');
    }

    fn writeObjectSlow(s: *Stringifier, obj: *Object, step_indent: usize, wrote: *bool, roots_buf: *[2]Value) Error!void {
        const keys = try object.ownKeys(s.rt, obj);
        defer s.rt.gpa.free(keys);
        var key_node = KeyNode{ .keys = keys, .prev = s.key_nodes };
        s.key_nodes = &key_node;
        defer s.key_nodes = key_node.prev;

        for (keys) |k| {
            if (k == .symbol) continue;
            const key_val: Value = switch (k) {
                .atom => |a| Value.fromString(a),
                .index => |i| blk: {
                    var buf: [24]u8 = undefined;
                    break :blk Value.fromString(try s.rt.heap.ascii(formatU64(&buf, i)));
                },
                .symbol => unreachable,
            };
            roots_buf[1] = key_val;
            const val = try object.get(s.rt, Value.fromObject(obj), k);
            // Save position so if property value is omitted (undefined/function), no key/comma is left.
            const mark_pos = s.out.items.len;
            if (wrote.*) try s.writeUnit(',');
            if (s.gap.len > 0) try s.writeIndent(step_indent);
            switch (k) {
                .atom => |a| try s.writeString(a.units),
                .index => |i| {
                    var buf: [24]u8 = undefined;
                    try s.writeUnit('"');
                    try s.writeAscii(formatU64(&buf, i));
                    try s.writeUnit('"');
                },
                .symbol => unreachable,
            }
            try s.writeUnit(':');
            if (s.gap.len > 0) try s.writeUnit(' ');
            if (try s.writeValue(Value.fromObject(obj), val, key_val)) {
                wrote.* = true;
            } else {
                s.out.items.len = mark_pos;
            }
        }
    }

    inline fn needsEscape(u: u16) bool {
        return u < 0x20 or u == '"' or u == '\\' or (u >= 0xD800 and u <= 0xDFFF);
    }

    fn writeString(s: *Stringifier, units: []const u16) Error!void {
        // Fast scan for clean runs using 8-lane SIMD when length >= 8.
        const V = @Vector(8, u16);
        const v_ctrl: V = @splat(0x20);
        const v_quote: V = @splat('"');
        const v_slash: V = @splat('\\');
        const v_surr_mask: V = @splat(0xF800);
        const v_surr_val: V = @splat(0xD800);

        var i: usize = 0;
        while (i + 8 <= units.len) : (i += 8) {
            const chunk: V = units[i..][0..8].*;
            const b1: @Vector(8, u1) = @bitCast(chunk < v_ctrl);
            const b2: @Vector(8, u1) = @bitCast(chunk == v_quote);
            const b3: @Vector(8, u1) = @bitCast(chunk == v_slash);
            const b4: @Vector(8, u1) = @bitCast((chunk & v_surr_mask) == v_surr_val);
            if (@reduce(.Or, b1 | b2 | b3 | b4) != 0) break;
        }
        while (i < units.len and !needsEscape(units[i])) : (i += 1) {}

        if (i == units.len) {
            // Entire string is clean — single capacity check + bulk copy.
            if (s.out.items.len + units.len + 2 > s.rt.limits.max_string_length) return s.rt.limit(.string_length);
            try s.out.ensureUnusedCapacity(s.rt.gpa, units.len + 2);
            s.out.appendAssumeCapacity('"');
            s.out.appendSliceAssumeCapacity(units);
            s.out.appendAssumeCapacity('"');
            return;
        }

        try s.writeUnit('"');
        if (i > 0) try s.writeUnits(units[0..i]);
        while (i < units.len) {
            const u = units[i];
            switch (u) {
                '"' => {
                    try s.writeAscii("\\\"");
                    i += 1;
                },
                '\\' => {
                    try s.writeAscii("\\\\");
                    i += 1;
                },
                0x08 => {
                    try s.writeAscii("\\b");
                    i += 1;
                },
                0x0C => {
                    try s.writeAscii("\\f");
                    i += 1;
                },
                0x0A => {
                    try s.writeAscii("\\n");
                    i += 1;
                },
                0x0D => {
                    try s.writeAscii("\\r");
                    i += 1;
                },
                0x09 => {
                    try s.writeAscii("\\t");
                    i += 1;
                },
                0x00...0x07, 0x0B, 0x0E...0x1F => {
                    try s.writeUnicodeEscape(u);
                    i += 1;
                },
                0xD800...0xDBFF => {
                    if (i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF) {
                        try s.writeUnit(u);
                        try s.writeUnit(units[i + 1]);
                        i += 2;
                    } else {
                        try s.writeUnicodeEscape(u);
                        i += 1;
                    }
                },
                0xDC00...0xDFFF => {
                    try s.writeUnicodeEscape(u);
                    i += 1;
                },
                else => {
                    const run_start = i;
                    i += 1;
                    while (i < units.len and !needsEscape(units[i])) : (i += 1) {}
                    try s.writeUnits(units[run_start..i]);
                },
            }
        }
        try s.writeUnit('"');
    }

    fn writeUnicodeEscape(s: *Stringifier, u: u16) Error!void {
        const hex = "0123456789abcdef";
        try s.writeAscii(&.{
            '\\',
            'u',
            hex[(u >> 12) & 0xF],
            hex[(u >> 8) & 0xF],
            hex[(u >> 4) & 0xF],
            hex[u & 0xF],
        });
    }
};
