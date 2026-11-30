//! Opt-in allocation profile (`zig build -Dalloc-profile`), for finding allocation and GC
//! hot spots: counts and bytes by heap kind, `Shape -> .dict` fallbacks, dense array backing
//! reallocations, and minor/major GC cycles with young survival ratio. Printed to stderr on
//! CLI exit (`src/main.zig`). Without the build option `enabled` is false and every hook
//! compiles away. The profile lives in a module variable, not in `Heap` or `Runtime`, so
//! struct layouts (`@sizeOf(heap.Object)`, `@sizeOf(Frame)`, etc.) are unchanged.

const std = @import("std");

pub const enabled: bool = @import("build_options").alloc_profile;

pub const Kind = enum {
    object,
    array,
    string,
    closure,
    cell,
    shape,
    map,
    set,
    regexp,
    array_buffer,
    typed_array,
    data_view,
    bigint,
    symbol,
    env,
    coroutine,
    promise,
    generator,
    iterator,
    weak_map,
    weak_set,
    proxy,
    date,
    primitive_wrapper,
    mapped_arguments,
    module_namespace,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .object => "Object",
            .array => "Array",
            .string => "String",
            .closure => "Closure",
            .cell => "Cell",
            .shape => "Shape",
            .map => "Map",
            .set => "Set",
            .regexp => "RegExp",
            .array_buffer => "ArrayBuffer",
            .typed_array => "TypedArray",
            .data_view => "DataView",
            .bigint => "BigInt",
            .symbol => "Symbol",
            .env => "Env",
            .coroutine => "Coroutine",
            .promise => "Promise",
            .generator => "Generator",
            .iterator => "Iterator",
            .weak_map => "WeakMap",
            .weak_set => "WeakSet",
            .proxy => "Proxy",
            .date => "Date",
            .primitive_wrapper => "PrimitiveWrapper",
            .mapped_arguments => "MappedArguments",
            .module_namespace => "ModuleNamespace",
        };
    }
};

pub const kind_count = @typeInfo(Kind).@"enum".field_names.len;

/// Process-wide allocation profile; zero-initialized, zero heap allocations.
pub var active: Profile = .{};

pub inline fn recordAlloc(kind: Kind, bytes: usize) void {
    active.alloc(kind, bytes);
}

pub inline fn recordShapeToDict() void {
    active.shape_to_dict += 1;
}

pub inline fn recordArrayRealloc(old_cap: usize, new_bytes: usize) void {
    active.arrayRealloc(old_cap, new_bytes);
}

pub inline fn recordGc(major: bool, young_survived: u64, young_swept: u64) void {
    active.gc(major, young_survived, young_swept);
}

/// Prints the profile to `w` (called on CLI exit in `src/main.zig`) and resets counters.
pub fn finish(w: *std.Io.Writer) void {
    if (!active.hasData()) return;
    active.dump(w) catch {};
    active = .{};
}

pub const Profile = struct {
    counts: [kind_count]u64 = @splat(0),
    bytes: [kind_count]u64 = @splat(0),
    shape_to_dict: u64 = 0,
    array_backing_init: u64 = 0,
    array_backing_grow: u64 = 0,
    array_backing_bytes: u64 = 0,
    gc_minor: u64 = 0,
    gc_major: u64 = 0,
    young_survived: u64 = 0,
    young_swept: u64 = 0,

    pub fn alloc(p: *Profile, kind: Kind, byte_count: usize) void {
        const idx = @backingInt(kind);
        p.counts[idx] += 1;
        p.bytes[idx] += byte_count;
    }

    pub fn arrayRealloc(p: *Profile, old_cap: usize, new_bytes: usize) void {
        if (old_cap == 0) {
            p.array_backing_init += 1;
        } else {
            p.array_backing_grow += 1;
        }
        p.array_backing_bytes += new_bytes;
    }

    pub fn gc(p: *Profile, major: bool, young_survived: u64, young_swept: u64) void {
        if (major) {
            p.gc_major += 1;
        } else {
            p.gc_minor += 1;
        }
        p.young_survived += young_survived;
        p.young_swept += young_swept;
    }

    pub fn hasData(p: *const Profile) bool {
        for (p.counts) |c| {
            if (c != 0) return true;
        }
        return p.gc_minor != 0 or p.gc_major != 0 or p.shape_to_dict != 0 or
            p.array_backing_init != 0 or p.array_backing_grow != 0;
    }

    pub fn dump(p: *const Profile, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var total_count: u64 = 0;
        var total_bytes: u64 = 0;
        var order: [kind_count]usize = undefined;
        var active_len: usize = 0;

        for (0..kind_count) |i| {
            total_count += p.counts[i];
            total_bytes += p.bytes[i];
            if (p.counts[i] != 0) {
                order[active_len] = i;
                active_len += 1;
            }
        }

        // Sort non-zero kinds by bytes descending (tie-break by count descending).
        var i: usize = 1;
        while (i < active_len) : (i += 1) {
            const key = order[i];
            var j = i;
            while (j > 0) : (j -= 1) {
                const prev = order[j - 1];
                if (p.bytes[prev] > p.bytes[key]) break;
                if (p.bytes[prev] == p.bytes[key] and p.counts[prev] >= p.counts[key]) break;
                order[j] = prev;
            }
            order[j] = key;
        }

        try w.writeAll("=== alloc-profile ===\n");
        try w.print("{s:<18} {s:>12} {s:>14} {s:>8}\n", .{ "Kind", "Count", "Bytes", "Share" });
        for (order[0..active_len]) |idx| {
            const kind: Kind = @fromBackingInt(@intCast(idx));
            const share: f64 = if (total_bytes > 0)
                @as(f64, @floatFromInt(p.bytes[idx])) * 100.0 / @as(f64, @floatFromInt(total_bytes))
            else
                0.0;
            try w.print("{s:<18} {d:>12} {d:>14} {d:>7.1}%\n", .{
                kind.label(),
                p.counts[idx],
                p.bytes[idx],
                share,
            });
        }
        try w.print("{s:<18} {d:>12} {d:>14} {s:>8}\n", .{ "Total", total_count, total_bytes, "100.0%" });

        const total_reallocs = p.array_backing_init + p.array_backing_grow;
        const total_gc = p.gc_minor + p.gc_major;
        const total_young = p.young_survived + p.young_swept;
        const survival_pct: f64 = if (total_young > 0)
            @as(f64, @floatFromInt(p.young_survived)) * 100.0 / @as(f64, @floatFromInt(total_young))
        else
            0.0;

        try w.print(
            "\nShape -> .dict: {d}\n" ++
                "Array reallocs: {d} (init: {d}, grow: {d}, {d} B)\n" ++
                "GC cycles:      {d} (minor: {d}, major: {d})\n" ++
                "Young survival: {d:.2}% ({d} / {d} objects)\n",
            .{
                p.shape_to_dict,
                total_reallocs,
                p.array_backing_init,
                p.array_backing_grow,
                p.array_backing_bytes,
                total_gc,
                p.gc_minor,
                p.gc_major,
                survival_pct,
                p.young_survived,
                total_young,
            },
        );
        try w.flush();
    }
};

test "alloc profile tracks kinds, fallbacks, array reallocs and GC survival" {
    var p: Profile = .{};
    try std.testing.expect(!p.hasData());

    p.alloc(.object, 128);
    p.alloc(.object, 128);
    p.alloc(.string, 64);
    p.alloc(.shape, 48);
    p.shape_to_dict += 3;
    p.arrayRealloc(0, 64);
    p.arrayRealloc(8, 160);
    p.gc(false, 25, 75);
    p.gc(true, 10, 90);

    try std.testing.expect(p.hasData());
    try std.testing.expectEqual(@as(u64, 2), p.counts[@backingInt(Kind.object)]);
    try std.testing.expectEqual(@as(u64, 256), p.bytes[@backingInt(Kind.object)]);
    try std.testing.expectEqual(@as(u64, 1), p.array_backing_init);
    try std.testing.expectEqual(@as(u64, 1), p.array_backing_grow);
    try std.testing.expectEqual(@as(u64, 224), p.array_backing_bytes);
    try std.testing.expectEqual(@as(u64, 1), p.gc_minor);
    try std.testing.expectEqual(@as(u64, 1), p.gc_major);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try p.dump(&w);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "=== alloc-profile ===\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Object") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "String") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Shape -> .dict: 3\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Array reallocs: 2 (init: 1, grow: 1, 224 B)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "GC cycles:      2 (minor: 1, major: 1)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Young survival: 17.50% (35 / 200 objects)\n") != null);
}
