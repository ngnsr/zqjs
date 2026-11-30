//! CLI.
//!   zqjs [options] FILE | zqjs [options] - | zqjs [options] -e SOURCE
//! options:
//!   -v, -V, --version  print version and exit
//!   --sandbox        disable JS/REPL filesystem access (imports, .load/.save, history)
//!   --test           harness output mode (used to compare with node)
//!   --dump-ast       print the resolved AST instead of running
//!   --dump-bytecode  compile, verify and print the bytecode instead of running
//!   --max-steps N    execution budget; 0 = unlimited (default: cli_default_steps)
//!   --max-heap SIZE  heap limit (e.g. 64M, 512K, 1G; default: 256M)
//!   --engine=E       vm (default) or treewalk (the reference interpreter)
//!   --trace          VM: print each instruction and the operand stack to stderr
//!   --verify-heap    verify the heap after every collection (a GC debugging aid)

const std = @import("std");
const cli_options = @import("cli_options");
const zqjs = @import("zqjs_internal");
const api = @import("zqjs");

const usage =
    \\usage: zqjs [--repl] [options]
    \\       zqjs [--test | --dump-ast | --dump-bytecode] [options] FILE | -
    \\       zqjs [--test | --dump-ast | --dump-bytecode] [options] -e SOURCE
    \\       zqjs -v | -V | --version
    \\
    \\  -v, -V, --version  print version and exit
    \\  --repl             start the interactive REPL
    \\  --module           execute input as an ES Module (default for .mjs files)
    \\  --preload FILE     execute script FILE in the same runtime before the entry (repeatable)
    \\  --sandbox          disable JS/REPL filesystem access (imports, .load/.save, history)
    \\  --no-color         disable ANSI colors in REPL output
    \\  --max-steps N      stop after N execution steps (0 = unlimited, default 200000000)
    \\  --max-heap SIZE    heap limit in bytes with optional B/K/M/G suffix (default 256M)
    \\  --engine=vm        run on the bytecode VM (default)
    \\  --engine=treewalk  run on the tree-walking reference interpreter
    \\  --trace            VM: print each instruction and the operand stack to stderr
    \\  --verify-heap      verify the heap after every garbage collection
    \\
;

/// The library default is unlimited (embedders choose their own budget), but at the
/// command line an accidental infinite loop should stop by itself: ~25M steps/s in a
/// Debug build, so this ends a runaway script within seconds.
const cli_default_steps: u64 = 200_000_000;

/// `-v` like node; `-V` and `--version` as before.
fn isVersionFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "-v");
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator(); // process lifetime
    const args = try init.minimal.args.toSlice(arena);
    // The runtime's allocator (M8.1 P2): smp_allocator in release builds, where libc
    // malloc's free was ~80% of a minor collection; safe builds keep the std default,
    // which checks for leaks. Embedders choose their own (Runtime.init takes one).
    const gpa = if (@import("builtin").cpu.arch.isWasm())
        std.heap.wasm_allocator
    else if (std.debug.runtime_safety)
        init.gpa
    else
        std.heap.smp_allocator;

    // Streaming, not positional, writers: with `> file 2>&1` both descriptors share one
    // file offset, and positional writers would each start at 0 and overwrite each other.
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &err_buf);
    const out = &stdout.interface;
    const err = &stderr.interface;
    defer err.flush() catch {};
    defer if (zqjs.alloc_profile.enabled) zqjs.alloc_profile.finish(err);
    defer out.flush() catch {}; // runs first: program output before the error report

    var rest = args[1..];
    const Command = enum { run, @"test", dump, dump_bytecode, repl };
    var command: Command = .run;
    var no_color = false;
    var force_module = false;
    var sandbox = false;
    var preloads: std.ArrayList([]const u8) = .empty;
    var limits: zqjs.Limits = .{ .max_steps = cli_default_steps };
    var options: zqjs.RunOptions = .{};
    while (rest.len > 0 and (std.mem.startsWith(u8, rest[0], "--") or isVersionFlag(rest[0]))) {
        if (isVersionFlag(rest[0])) {
            try out.print("zqjs {s}\n", .{cli_options.version});
            return 0;
        } else if (std.mem.eql(u8, rest[0], "--repl")) {
            command = .repl;
        } else if (std.mem.eql(u8, rest[0], "--module")) {
            force_module = true;
        } else if (std.mem.eql(u8, rest[0], "--preload") and rest.len > 1) {
            try preloads.append(arena, rest[1]);
            rest = rest[1..];
        } else if (std.mem.eql(u8, rest[0], "--sandbox")) {
            sandbox = true;
            options.allow_fs_imports = false;
        } else if (std.mem.eql(u8, rest[0], "--no-color")) {
            no_color = true;
        } else if (std.mem.eql(u8, rest[0], "--test")) {
            command = .@"test";
        } else if (std.mem.eql(u8, rest[0], "--dump-ast")) {
            command = .dump;
        } else if (std.mem.eql(u8, rest[0], "--dump-bytecode")) {
            command = .dump_bytecode;
        } else if (std.mem.startsWith(u8, rest[0], "--engine=")) {
            options.engine = std.meta.stringToEnum(zqjs.Engine, rest[0]["--engine=".len..]) orelse {
                try err.writeAll(usage);
                return 2;
            };
        } else if (std.mem.eql(u8, rest[0], "--trace")) {
            options.trace = err;
        } else if (std.mem.eql(u8, rest[0], "--verify-heap")) {
            options.verify_heap = true;
        } else if (std.mem.eql(u8, rest[0], "--max-steps") and rest.len > 1) {
            const n = std.fmt.parseInt(u64, rest[1], 10) catch {
                try err.print("--max-steps: not a number: {s}\n", .{rest[1]});
                return 2;
            };
            limits.max_steps = if (n == 0) std.math.maxInt(u64) else n;
            rest = rest[1..];
        } else if (std.mem.eql(u8, rest[0], "--max-heap") and rest.len > 1) {
            const bytes = zqjs.limits.parseByteSize(rest[1]) orelse {
                try err.print("--max-heap: invalid size: {s}\n", .{rest[1]});
                return 2;
            };
            limits.max_heap_bytes = bytes;
            rest = rest[1..];
        } else {
            try err.writeAll(usage);
            return 2;
        }
        rest = rest[1..];
    }

    if (command == .repl or (command == .run and rest.len == 0)) {
        if (rest.len != 0) {
            try err.writeAll(usage);
            return 2;
        }
        const env_no_color = init.environ_map.get("NO_COLOR") != null;
        const color = !no_color and !env_no_color and zqjs.repl.editor.LineEditor.isTty();
        const history_path: ?[]const u8 = if (sandbox)
            null
        else if (init.environ_map.get("ZQJS_REPL_HISTORY")) |hp|
            (if (hp.len == 0) null else hp)
        else if (init.environ_map.get("HOME")) |home|
            try std.fmt.allocPrint(arena, "{s}/.zqjs_history", .{home})
        else
            null;

        const session = try zqjs.repl.Session.create(gpa, out, err, .{
            .limits = limits,
            .engine = options.engine,
            .trace = options.trace != null,
            .verify_heap = options.verify_heap,
            .color = color,
            .sandbox = sandbox,
            .io = io,
            .history_path = history_path,
        });
        defer session.destroy();
        return session.runLoop();
    }

    const is_eval = rest.len == 2 and std.mem.eql(u8, rest[0], "-e");
    const is_stdin = rest.len == 1 and std.mem.eql(u8, rest[0], "-");
    const name: []const u8, const source: []const u8 = blk: {
        if (is_eval) break :blk .{ "<eval>", rest[1] };
        if (is_stdin) {
            var in_buf: [4096]u8 = undefined;
            var stdin_reader = std.Io.File.stdin().readerStreaming(io, &in_buf);
            const data = stdin_reader.interface.allocRemaining(arena, .limited(limits.max_source_bytes + 1)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => {
                    try err.print("<stdin>: LimitExceeded(source_bytes)\n", .{});
                    return 1;
                },
                error.ReadFailed => {
                    const err_name = if (stdin_reader.err) |re| @errorName(re) else @errorName(e);
                    try err.print("<stdin>: cannot read stdin: {s}\n", .{err_name});
                    return 1;
                },
            };
            if (data.len > limits.max_source_bytes) {
                try err.print("<stdin>: LimitExceeded(source_bytes)\n", .{});
                return 1;
            }
            break :blk .{ "<stdin>", data };
        }
        if (rest.len == 1) break :blk .{ rest[0], std.Io.Dir.cwd().readFileAlloc(io, rest[0], arena, .limited(limits.max_source_bytes + 1)) catch |e| switch (e) {
            error.StreamTooLong => {
                try err.print("{s}: LimitExceeded(source_bytes)\n", .{rest[0]});
                return 1;
            },
            else => {
                try err.print("{s}: cannot read file: {s}\n", .{ rest[0], @errorName(e) });
                return 1;
            },
        } };
        try err.writeAll(usage);
        return 2;
    };

    const is_module = force_module or (!is_eval and !is_stdin and std.mem.endsWith(u8, name, ".mjs"));

    switch (command) {
        .run => {
            if (preloads.items.len > 0) {
                return runWithPreloads(gpa, arena, io, preloads.items, name, source, is_module, limits, options, out, err);
            }
            if (is_module) {
                return zqjs.runModule(gpa, name, source, io, limits, options, out, err);
            }
            if (options.engine == .vm and options.trace == null and !options.verify_heap) {
                return runPublic(gpa, io, name, source, limits, options.allow_fs_imports, out, err);
            }
            return zqjs.runSource(gpa, name, source, limits, options, out, err);
        },
        .@"test" => {
            options.mode = .harness;
            if (preloads.items.len > 0) {
                return runWithPreloads(gpa, arena, io, preloads.items, name, source, is_module, limits, options, out, err);
            }
            if (is_module) {
                return zqjs.runModule(gpa, name, source, io, limits, options, out, err);
            }
            return zqjs.runSource(gpa, name, source, limits, options, out, err);
        },
        .dump => return dump(arena, name, source, limits, out, err),
        .dump_bytecode => return dumpBytecode(gpa, arena, name, source, limits, out, err),
        .repl => unreachable,
    }
}

fn runWithPreloads(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    preloads: []const []const u8,
    name: []const u8,
    source: []const u8,
    is_module: bool,
    limits: zqjs.Limits,
    options: zqjs.RunOptions,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) !u8 {
    const mode = options.mode;
    const report = if (mode == .harness) out else err;

    var pool: zqjs.module.PreloadPool = .{};
    defer pool.deinit(gpa);

    var rt = zqjs.Runtime.init(gpa, limits, out);
    defer rt.deinit();
    rt.stack_base = @frameAddress();
    rt.heap.collect_always = options.collect_always or rt.heap.collect_always;
    rt.heap.verify_always = options.verify_heap or rt.heap.verify_always;

    try rt.addRoots(.{ .ctx = &pool, .mark = zqjs.module.PreloadPool.markRoots });
    defer rt.removeRoots(&pool);

    var fs_loader: zqjs.module.FsLoader = .{
        .gpa = gpa,
        .io = io,
        .max_source_bytes = limits.max_source_bytes,
        .fallback_referrer = name,
    };
    if (options.allow_fs_imports) {
        rt.modules.loader = fs_loader.loader();
    }

    for (preloads) |preload_path| {
        const preload_src = std.Io.Dir.cwd().readFileAlloc(io, preload_path, arena, .limited(limits.max_source_bytes + 1)) catch |e| switch (e) {
            error.StreamTooLong => {
                try report.print("{s}: LimitExceeded(source_bytes)\n", .{preload_path});
                return 1;
            },
            else => {
                try report.print("{s}: cannot read file: {s}\n", .{ preload_path, @errorName(e) });
                return 1;
            },
        };
        var diag: zqjs.Diagnostic = .{};
        zqjs.module.runPreloadScript(&rt, arena, preload_src, options.engine, true, &diag, &pool) catch |e| {
            return reportPreloadOrModuleErr(&rt, e, diag, preload_src, preload_path, mode, report);
        };
    }

    if (is_module) {
        const canonical = if (options.allow_fs_imports)
            zqjs.module.resolveFsPath(gpa, io, null, name) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ModuleNotFound => try gpa.dupe(u8, name),
            }
        else
            try gpa.dupe(u8, name);
        defer gpa.free(canonical);

        var mod_diag: zqjs.module.ModuleDiag = .{};
        _ = zqjs.module.runEntry(&rt, canonical, source, options.engine, &mod_diag) catch |e| {
            if (e == error.ModuleNotFound) {
                try report.print("{s}: Cannot find module '{s}'\n", .{ name, mod_diag.name });
                return 1;
            }
            return reportPreloadOrModuleErr(&rt, e, mod_diag.diag, mod_diag.source, name, mode, report);
        };
        return 0;
    }

    var diag: zqjs.Diagnostic = .{};
    zqjs.module.runPreloadScript(&rt, arena, source, options.engine, false, &diag, &pool) catch |e| {
        return reportPreloadOrModuleErr(&rt, e, diag, source, name, mode, report);
    };
    return 0;
}

fn reportPreloadOrModuleErr(
    rt: *zqjs.Runtime,
    e: anyerror,
    diag: zqjs.Diagnostic,
    source: []const u8,
    name: []const u8,
    mode: zqjs.RunMode,
    report: *std.Io.Writer,
) !u8 {
    switch (e) {
        error.OutOfMemory, error.WriteFailed => |host| return host,
        error.InvalidBytecode, error.Internal => {
            try report.print("{s}: internal error: {s}\n", .{ name, rt.internal_reason orelse "invalid bytecode" });
            return 70;
        },
        error.Unsupported => {
            if (rt.unsupported) |u| {
                try report.print("{s}: Unsupported({s}): {s}", .{ name, @tagName(u), u.description() });
                if (rt.unsupported_name) |n| {
                    try report.writeAll(" ('");
                    try zqjs.ops.writeUtf16(report, n.units);
                    try report.writeAll("')");
                }
                try report.writeByte('\n');
            } else if (diag.detail == .unsupported) {
                if (source.len > 0) {
                    try diag.render(source, name, report);
                } else {
                    const u = diag.detail.unsupported;
                    try report.print("{s}: Unsupported({s}): {s}\n", .{ name, @tagName(u), u.description() });
                }
            } else {
                try report.print("{s}: Unsupported\n", .{name});
            }
            return 1;
        },
        error.SyntaxError => {
            const has_diag = diag.detail != .syntax_error or diag.detail.syntax_error.len > 0 or diag.end > diag.start;
            if (source.len > 0 and has_diag) {
                try diag.render(source, name, report);
            } else if (diag.detail == .syntax_error and diag.detail.syntax_error.len > 0) {
                try report.print("{s}: SyntaxError: {s}\n", .{ name, diag.detail.syntax_error });
            } else {
                try report.print("{s}: SyntaxError\n", .{name});
            }
            return 1;
        },
        error.Thrown => {
            try zqjs.thrown.write(rt, report, mode == .harness);
            return 1;
        },
        error.HostError => {
            try report.print("{s}: {s}\n", .{ name, rt.host_message_buf[0..rt.host_message_len] });
            return 1;
        },
        error.LimitExceeded => {
            const lim = rt.limitHit() orelse switch (diag.detail) {
                .limit_exceeded => |l| l,
                else => null,
            };
            if (lim) |l| {
                try report.print("{s}: LimitExceeded({s})\n", .{ name, @tagName(l) });
            } else {
                try report.print("{s}: LimitExceeded\n", .{name});
            }
            return 1;
        },
        else => {
            try report.print("{s}: {s}\n", .{ name, @errorName(e) });
            return 1;
        },
    }
}

fn runPublic(gpa: std.mem.Allocator, io: std.Io, name: []const u8, source: []const u8, limits: api.Limits, allow_fs_imports: bool, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const rt = try api.Runtime.create(gpa, .{ .limits = limits, .output = out });
    defer rt.destroy();

    var fs_loader: zqjs.module.FsLoader = .{
        .gpa = gpa,
        .io = io,
        .max_source_bytes = limits.max_source_bytes,
        .fallback_referrer = name,
    };
    if (allow_fs_imports) {
        rt.setModuleLoader(fs_loader.loader()) catch unreachable;
    }

    var diag: api.Diagnostic = .{};
    const program = rt.compile(name, source, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => unreachable,
        error.Source => {
            try diag.render(source, name, err);
            return 1;
        },
        error.Internal => {
            try err.print("{s}: internal error\n", .{name});
            return 70;
        },
    };
    defer program.destroy();

    var failure: api.Failure = .{};
    rt.run(program, &failure) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => unreachable,
        error.OutputFailed => return error.WriteFailed,
        error.Internal => {
            try err.print("{s}: internal error\n", .{name});
            return 70;
        },
        error.Thrown => {
            // A thrown value's text already reads "Uncaught …"; an engine-raised exception's
            // is the bare "TypeError: …" (E10), so prefix it to match runSource.
            const msg = failure.message();
            try err.print("{s}{s}\n", .{ if (std.mem.startsWith(u8, msg, "Uncaught ")) "" else "Uncaught ", msg });
            if (failure.stack().len > 0) try err.print("{s}\n", .{failure.stack()});
            return 1;
        },
        error.LimitExceeded, error.Unsupported, error.HostError => {
            try err.print("{s}: {s}\n", .{ name, failure.message() });
            return 1;
        },
    };
    return 0;
}

fn dump(arena: std.mem.Allocator, name: []const u8, source: []const u8, limits: zqjs.Limits, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var diag: zqjs.Diagnostic = .{};
    const script = zqjs.parse(arena, source, limits, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try diag.render(source, name, err);
            return 1;
        },
    };
    const resolution = zqjs.resolve(arena, script, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try diag.render(source, name, err);
            return 1;
        },
    };
    try zqjs.dump.script(script, resolution, out);
    return 0;
}

fn dumpBytecode(gpa: std.mem.Allocator, arena: std.mem.Allocator, name: []const u8, source: []const u8, limits: zqjs.Limits, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var diag: zqjs.Diagnostic = .{};
    const script = zqjs.parse(arena, source, limits, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try diag.render(source, name, err);
            return 1;
        },
    };
    const resolution = zqjs.resolve(arena, script, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try diag.render(source, name, err);
            return 1;
        },
    };
    var heap = zqjs.Heap.init(gpa, limits);
    defer heap.deinit();
    var proto = zqjs.compile(gpa, &heap, script, resolution, limits, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.LimitExceeded => {
            try diag.render(source, name, err);
            return 1;
        },
    };
    defer proto.deinit(gpa);
    var failure: zqjs.verify.Failure = .{};
    _ = zqjs.verify.verify(gpa, &proto, limits, &failure) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.InvalidBytecode => {
            // No listing: the disassembler trusts operands, which is exactly what failed.
            try err.print("{s}: internal error: invalid bytecode at {d}: {s}\n", .{ name, failure.pc, failure.reason });
            return 70;
        },
    };
    try zqjs.disassemble(proto, out);
    return 0;
}
