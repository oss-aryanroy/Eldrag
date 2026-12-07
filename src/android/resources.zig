const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const java_tc = @import("../toolchain/java.zig");
const sdk_mod = @import("sdk.zig");
const aar_mod = @import("aar.zig");

pub const ResourceDirInput = struct {
    dir_path: []const u8,
    label: []const u8,
};

pub const ResourceLinkOptions = struct {
    sdk: *const sdk_mod.AndroidSdk,
    /// Ordered lowest priority (AARs, subprojects, generated) to highest priority (app res last).
    res_dirs: []const ResourceDirInput,
    merged_manifest_path: []const u8,
    application_package: []const u8,
    extra_packages: []const []const u8 = &.{},
    min_sdk: u32,
    target_sdk: u32,
    version_code: u32 = 1,
    version_name: []const u8 = "1.0",
    debug: bool = true,
    scratch_dir: []const u8,
    output_ap_path: []const u8,
    output_r_java_dir: []const u8,
    output_r_txt_path: ?[]const u8 = null,
    output_proguard_rules_path: ?[]const u8 = null,
    proto_format: bool = false,
    non_final_ids: bool = false,
    argfile_path: []const u8,
    max_jobs: usize = 0,
};

pub const ResourceOutcome = struct {
    success: bool,
    output: []u8,
};

pub fn compileAndLinkResources(
    gpa: Allocator,
    io: Io,
    opts: ResourceLinkOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !ResourceOutcome {
    // Filter to existing non-empty resource directories, keeping exact priority order.
    var active: std.ArrayList(ResourceDirInput) = .empty;
    defer active.deinit(gpa);
    for (opts.res_dirs) |rd| {
        if (aar_mod.dirHasAnyFile(gpa, io, rd.dir_path)) {
            try active.append(gpa, rd);
        }
    }

    try fs_util.createDirPath(io, opts.scratch_dir);
    try fs_util.createDirPath(io, opts.output_r_java_dir);
    if (fs_util.path.dirname(opts.output_ap_path)) |ap_parent| {
        try fs_util.createDirPath(io, ap_parent);
    }

    const zip_paths = try gpa.alloc([]u8, active.items.len);
    const comp_ok = try gpa.alloc(bool, active.items.len);
    const comp_logs = try gpa.alloc([]u8, active.items.len);
    defer {
        for (zip_paths) |zp| if (zp.len > 0) gpa.free(zp);
        gpa.free(zip_paths);
        gpa.free(comp_ok);
        for (comp_logs) |cl| if (cl.len > 0) gpa.free(cl);
        gpa.free(comp_logs);
    }
    @memset(zip_paths, &.{});
    @memset(comp_ok, false);
    @memset(comp_logs, &.{});

    for (active.items, 0..) |rd, i| {
        zip_paths[i] = try std.fmt.allocPrint(gpa, "{s}/{d:0>3}_{s}.flat.zip", .{
            opts.scratch_dir,
            i,
            sanitizeLabel(rd.label),
        });
    }

    // 1. Parallel `aapt2 compile` across all resource directories
    if (active.items.len > 0) {
        var next_idx = std.atomic.Value(usize).init(0);
        const Ctx = struct {
            gpa: Allocator,
            io: Io,
            aapt2: []const u8,
            debug: bool,
            items: []const ResourceDirInput,
            zip_paths: [][]u8,
            comp_ok: []bool,
            comp_logs: [][]u8,
            next_idx: *std.atomic.Value(usize),
            build_metrics: ?*metrics.BuildMetrics,

            fn run(ctx: *@This()) void {
                while (true) {
                    const idx = ctx.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= ctx.items.len) break;

                    var argv: std.ArrayList([]const u8) = .empty;
                    defer argv.deinit(ctx.gpa);
                    argv.appendSlice(ctx.gpa, &.{ ctx.aapt2, "compile", "--legacy" }) catch continue;
                    if (ctx.debug) {
                        argv.append(ctx.gpa, "--no-crunch") catch continue;
                    }
                    argv.appendSlice(ctx.gpa, &.{
                        "--dir",
                        ctx.items[idx].dir_path,
                        "-o",
                        ctx.zip_paths[idx],
                    }) catch continue;

                    if (ctx.build_metrics) |m| m.recordProcessSpawn();
                    const res = std.process.run(ctx.gpa, ctx.io, .{
                        .argv = argv.items,
                        .stdout_limit = .limited(2 * 1024 * 1024),
                        .stderr_limit = .limited(2 * 1024 * 1024),
                    }) catch |err| {
                        ctx.comp_logs[idx] = std.fmt.allocPrint(ctx.gpa, "aapt2 compile spawn failed: {s}", .{@errorName(err)}) catch &.{};
                        continue;
                    };
                    defer {
                        ctx.gpa.free(res.stdout);
                        ctx.gpa.free(res.stderr);
                    }
                    ctx.comp_ok[idx] = res.term.success();
                    ctx.comp_logs[idx] = java_tc.joinOutput(ctx.gpa, res.stdout, res.stderr) catch &.{};
                }
            }
        };

        var ctx: Ctx = .{
            .gpa = gpa,
            .io = io,
            .aapt2 = opts.sdk.aapt2_path,
            .debug = opts.debug,
            .items = active.items,
            .zip_paths = zip_paths,
            .comp_ok = comp_ok,
            .comp_logs = comp_logs,
            .next_idx = &next_idx,
            .build_metrics = build_metrics,
        };

        const cpu = std.Thread.getCpuCount() catch 4;
        const workers = @min(if (opts.max_jobs > 0) opts.max_jobs else cpu, active.items.len);
        if (workers <= 1) {
            ctx.run();
        } else {
            var threads = try gpa.alloc(std.Thread, workers);
            defer gpa.free(threads);
            var spawned: usize = 0;
            errdefer for (threads[0..spawned]) |t| t.join();
            while (spawned < workers) : (spawned += 1) {
                threads[spawned] = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
            }
            for (threads[0..spawned]) |t| t.join();
        }

        for (comp_ok, comp_logs) |ok, log| {
            if (!ok) {
                fs_util.deleteTreeIfExists(io, opts.scratch_dir) catch {};
                return .{
                    .success = false,
                    .output = try gpa.dupe(u8, log),
                };
            }
        }
    }

    // 2. Build argv directly for `aapt2 link` (`aapt2 link` does not parse options inside @argfile)
    var link_argv: std.ArrayList([]const u8) = .empty;
    defer link_argv.deinit(gpa);

    try link_argv.appendSlice(gpa, &.{
        opts.sdk.aapt2_path,
        "link",
        "-I",
        opts.sdk.android_jar,
        "--manifest",
        opts.merged_manifest_path,
        "--java",
        opts.output_r_java_dir,
        "-o",
        opts.output_ap_path,
        "--auto-add-overlay",
        "--no-version-vectors",
    });

    if (opts.debug) {
        try link_argv.append(gpa, "--debug-mode");
    }

    const min_s = try std.fmt.allocPrint(gpa, "{d}", .{opts.min_sdk});
    defer gpa.free(min_s);
    const tgt_s = try std.fmt.allocPrint(gpa, "{d}", .{opts.target_sdk});
    defer gpa.free(tgt_s);
    const vc_s = try std.fmt.allocPrint(gpa, "{d}", .{opts.version_code});
    defer gpa.free(vc_s);

    try link_argv.appendSlice(gpa, &.{
        "--min-sdk-version",
        min_s,
        "--target-sdk-version",
        tgt_s,
        "--version-code",
        vc_s,
        "--version-name",
        opts.version_name,
    });

    // Deduplicate extra packages (exclude application_package)
    var uniq_pkgs: std.ArrayList([]const u8) = .empty;
    defer uniq_pkgs.deinit(gpa);
    var seen_pkgs = std.StringHashMap(void).init(gpa);
    defer seen_pkgs.deinit();
    try seen_pkgs.put(opts.application_package, {});
    for (opts.extra_packages) |pkg| {
        if (pkg.len == 0 or seen_pkgs.contains(pkg)) continue;
        try seen_pkgs.put(pkg, {});
        try uniq_pkgs.append(gpa, pkg);
    }
    var joined_pkgs_opt: ?[]u8 = null;
    defer if (joined_pkgs_opt) |jp| gpa.free(jp);
    if (uniq_pkgs.items.len > 0) {
        joined_pkgs_opt = try std.mem.join(gpa, ":", uniq_pkgs.items);
        try link_argv.appendSlice(gpa, &.{ "--extra-packages", joined_pkgs_opt.? });
    }

    if (opts.output_r_txt_path) |r_txt| {
        if (fs_util.path.dirname(r_txt)) |rp| {
            try fs_util.createDirPath(io, rp);
        }
        try link_argv.appendSlice(gpa, &.{ "--output-text-symbols", r_txt });
    }
    if (opts.output_proguard_rules_path) |pg_out| {
        if (fs_util.path.dirname(pg_out)) |pp| {
            try fs_util.createDirPath(io, pp);
        }
        try link_argv.appendSlice(gpa, &.{ "--proguard", pg_out, "--proguard-conditional-keep-rules" });
    }
    if (opts.proto_format) {
        try link_argv.append(gpa, "--proto-format");
    }
    if (opts.non_final_ids) {
        try link_argv.append(gpa, "--non-final-ids");
    }

    // Lowest-priority zip as base positional input, remaining zips via `-R <zip>` overlays
    for (zip_paths, 0..) |zp, idx| {
        if (idx > 0) {
            try link_argv.append(gpa, "-R");
        }
        try link_argv.append(gpa, zp);
    }
    _ = opts.argfile_path;

    if (build_metrics) |m| m.recordProcessSpawn();
    const link_res = try std.process.run(gpa, io, .{
        .argv = link_argv.items,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer {
        gpa.free(link_res.stdout);
        gpa.free(link_res.stderr);
    }

    // Use-and-throw: immediately dispose of intermediate .flat.zip scratch directory
    fs_util.deleteTreeIfExists(io, opts.scratch_dir) catch {};

    return .{
        .success = link_res.term.success(),
        .output = try java_tc.joinOutput(gpa, link_res.stdout, link_res.stderr),
    };
}

fn sanitizeLabel(raw: []const u8) []const u8 {
    _ = raw;
    return "res";
}

pub const RTxtEntry = struct {
    java_type: []const u8,
    res_type: []const u8,
    name: []const u8,
    value: []const u8,
};

pub const AppSymbolTable = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.StringHashMap(RTxtEntry),

    pub fn deinit(self: *AppSymbolTable) void {
        self.arena.deinit();
    }

    pub fn lookup(self: *const AppSymbolTable, res_type: []const u8, name: []const u8) ?RTxtEntry {
        var stack_buf: [512]u8 = undefined;
        const needed = res_type.len + 1 + name.len;
        if (needed <= stack_buf.len) {
            @memcpy(stack_buf[0..res_type.len], res_type);
            stack_buf[res_type.len] = 0;
            @memcpy(stack_buf[res_type.len + 1 .. needed], name);
            return self.entries.get(stack_buf[0..needed]);
        }
        const a = self.arena.child_allocator;
        const tmp_k = std.fmt.allocPrint(a, "{s}\x00{s}", .{ res_type, name }) catch return null;
        defer a.free(tmp_k);
        return self.entries.get(tmp_k);
    }
};

fn parseRTxtLine(line_raw: []const u8) ?RTxtEntry {
    const line = std.mem.trim(u8, line_raw, " \t\r\n");
    if (line.len == 0) return null;

    var idx: usize = 0;
    const t0_start = idx;
    while (idx < line.len and !std.ascii.isWhitespace(line[idx])) : (idx += 1) {}
    const java_type = line[t0_start..idx];
    while (idx < line.len and std.ascii.isWhitespace(line[idx])) : (idx += 1) {}

    const t1_start = idx;
    while (idx < line.len and !std.ascii.isWhitespace(line[idx])) : (idx += 1) {}
    const res_type = line[t1_start..idx];
    while (idx < line.len and std.ascii.isWhitespace(line[idx])) : (idx += 1) {}

    const t2_start = idx;
    while (idx < line.len and !std.ascii.isWhitespace(line[idx])) : (idx += 1) {}
    const sym_name = line[t2_start..idx];
    while (idx < line.len and std.ascii.isWhitespace(line[idx])) : (idx += 1) {}

    const value = std.mem.trim(u8, line[idx..], " \t\r\n");
    if (java_type.len == 0 or res_type.len == 0 or sym_name.len == 0 or value.len == 0) return null;
    return .{
        .java_type = java_type,
        .res_type = res_type,
        .name = sym_name,
        .value = value,
    };
}

pub fn parseAppRTxt(gpa: Allocator, io: Io, app_r_txt_path: []const u8) !AppSymbolTable {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var entries = std.StringHashMap(RTxtEntry).init(a);
    const raw = try fs_util.readFileAlloc(a, io, app_r_txt_path, 64 * 1024 * 1024);

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const parsed = parseRTxtLine(line) orelse continue;
        const key = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ parsed.res_type, parsed.name });
        try entries.put(key, parsed);
    }

    return .{
        .arena = arena,
        .entries = entries,
    };
}

pub fn generateSlimRJavaFromSymbolTable(
    gpa: Allocator,
    io: Io,
    app_syms: *const AppSymbolTable,
    pkg_name: []const u8,
    lib_r_txt_path: []const u8,
    out_r_java_dir: []const u8,
    non_final_ids: bool,
) !bool {
    if (pkg_name.len == 0) return false;

    const pkg_rel = try gpa.dupe(u8, pkg_name);
    defer gpa.free(pkg_rel);
    std.mem.replaceScalar(u8, pkg_rel, '.', '/');

    const out_path = try fs_util.path.join(gpa, &.{ out_r_java_dir, pkg_rel, "R.java" });
    defer gpa.free(out_path);
    if (fs_util.fileExists(io, out_path)) return false;

    const lib_raw = fs_util.readFileAlloc(gpa, io, lib_r_txt_path, 32 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer gpa.free(lib_raw);

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    var by_type = std.StringHashMap(std.ArrayList(RTxtEntry)).init(a);
    var type_order: std.ArrayList([]const u8) = .empty;
    var seen_fields = std.StringHashMap(void).init(a);

    var lines = std.mem.splitScalar(u8, lib_raw, '\n');
    while (lines.next()) |line| {
        const lib_ent = parseRTxtLine(line) orelse continue;
        const resolved = app_syms.lookup(lib_ent.res_type, lib_ent.name) orelse continue;
        const field_k = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ resolved.res_type, resolved.name });
        if (seen_fields.contains(field_k)) continue;
        try seen_fields.put(field_k, {});

        const gop = try by_type.getOrPut(resolved.res_type);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
            try type_order.append(a, resolved.res_type);
        }
        try gop.value_ptr.append(a, resolved);
    }

    if (type_order.items.len == 0) return false;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    try buf.appendSlice(gpa, "// AUTO-GENERATED SLIM R.java BY ELDRAG\npackage ");
    try buf.appendSlice(gpa, pkg_name);
    try buf.appendSlice(gpa, ";\n\npublic final class R {\n");

    for (type_order.items) |rt| {
        const items = by_type.get(rt).?.items;
        const cls_hdr = try std.fmt.allocPrint(gpa, "  public static final class {s} {{\n", .{rt});
        defer gpa.free(cls_hdr);
        try buf.appendSlice(gpa, cls_hdr);

        for (items) |ent| {
            const line_out = if (non_final_ids)
                try std.fmt.allocPrint(gpa, "    public static {s} {s} = {s};\n", .{
                    ent.java_type,
                    ent.name,
                    ent.value,
                })
            else
                try std.fmt.allocPrint(gpa, "    public static final {s} {s} = {s};\n", .{
                    ent.java_type,
                    ent.name,
                    ent.value,
                });
            defer gpa.free(line_out);
            try buf.appendSlice(gpa, line_out);
        }
        try buf.appendSlice(gpa, "  }\n");
    }
    try buf.appendSlice(gpa, "}\n");

    try fs_util.writeFileAtomic(gpa, io, out_path, buf.items);
    return true;
}

pub fn convertProtoResourcesToBinary(
    gpa: Allocator,
    io: Io,
    aapt2_path: []const u8,
    input_proto_ap: []const u8,
    output_binary_ap: []const u8,
    build_metrics: ?*metrics.BuildMetrics,
) !ResourceOutcome {
    if (fs_util.path.dirname(output_binary_ap)) |parent| {
        try fs_util.createDirPath(io, parent);
    }
    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{
            aapt2_path,
            "convert",
            "--output-format",
            "binary",
            "-o",
            output_binary_ap,
            input_proto_ap,
        },
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(2 * 1024 * 1024),
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    return .{
        .success = res.term.success(),
        .output = try java_tc.joinOutput(gpa, res.stdout, res.stderr),
    };
}

pub fn generateSlimRJavaFromRTxt(
    gpa: Allocator,
    io: Io,
    app_r_txt_path: []const u8,
    pkg_name: []const u8,
    lib_r_txt_path: []const u8,
    out_r_java_dir: []const u8,
) !bool {
    var syms = try parseAppRTxt(gpa, io, app_r_txt_path);
    defer syms.deinit();
    return generateSlimRJavaFromSymbolTable(gpa, io, &syms, pkg_name, lib_r_txt_path, out_r_java_dir, false);
}

test "generateSlimRJavaFromRTxt emits int and int[] styleable entries from app R.txt" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const app_r_txt = try fs_util.path.join(gpa, &.{ base, "app_R.txt" });
    defer gpa.free(app_r_txt);
    const lib_r_txt = try fs_util.path.join(gpa, &.{ base, "lib_R.txt" });
    defer gpa.free(lib_r_txt);
    const out_dir = try fs_util.path.join(gpa, &.{ base, "r_java" });
    defer gpa.free(out_dir);

    try fs_util.writeFileAtomic(gpa, io, app_r_txt,
        \\int string app_name 0x7f0c0001
        \\int id action_bar 0x7f080010
        \\int id unused_by_lib 0x7f080099
        \\int[] styleable FooWidget { 0x7f040001, 0x7f040002 }
        \\int styleable FooWidget_bar 0
    );
    try fs_util.writeFileAtomic(gpa, io, lib_r_txt,
        \\int id action_bar 0x0
        \\int[] styleable FooWidget { 0x0, 0x0 }
        \\int styleable FooWidget_bar 0
    );

    const wrote = try generateSlimRJavaFromRTxt(gpa, io, app_r_txt, "com.ex.widget", lib_r_txt, out_dir);
    try testing.expect(wrote);

    const emitted_p = try fs_util.path.join(gpa, &.{ out_dir, "com/ex/widget/R.java" });
    defer gpa.free(emitted_p);
    const content = try fs_util.readFileAlloc(gpa, io, emitted_p, 64 * 1024);
    defer gpa.free(content);

    try testing.expect(std.mem.indexOf(u8, content, "package com.ex.widget;") != null);
    try testing.expect(std.mem.indexOf(u8, content, "public static final int action_bar = 0x7f080010;") != null);
    try testing.expect(std.mem.indexOf(u8, content, "public static final int[] FooWidget = { 0x7f040001, 0x7f040002 };") != null);
    try testing.expect(std.mem.indexOf(u8, content, "public static final int FooWidget_bar = 0;") != null);
    try testing.expect(std.mem.indexOf(u8, content, "unused_by_lib") == null);
}

test "generateSlimRJavaFromSymbolTable omits final modifier when non_final_ids is enabled" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const app_r_txt = try fs_util.path.join(gpa, &.{ base, "app_R.txt" });
    defer gpa.free(app_r_txt);
    const lib_r_txt = try fs_util.path.join(gpa, &.{ base, "lib_R.txt" });
    defer gpa.free(lib_r_txt);
    const out_dir = try fs_util.path.join(gpa, &.{ base, "r_java" });
    defer gpa.free(out_dir);

    try fs_util.writeFileAtomic(gpa, io, app_r_txt, "int string used_str 0x7f0c0002\n");
    try fs_util.writeFileAtomic(gpa, io, lib_r_txt, "int string used_str 0x0\n");

    var syms = try parseAppRTxt(gpa, io, app_r_txt);
    defer syms.deinit();
    const wrote = try generateSlimRJavaFromSymbolTable(gpa, io, &syms, "com.ex.nonfinal", lib_r_txt, out_dir, true);
    try testing.expect(wrote);

    const emitted_p = try fs_util.path.join(gpa, &.{ out_dir, "com/ex/nonfinal/R.java" });
    defer gpa.free(emitted_p);
    const content = try fs_util.readFileAlloc(gpa, io, emitted_p, 64 * 1024);
    defer gpa.free(content);

    try testing.expect(std.mem.indexOf(u8, content, "public static int used_str = 0x7f0c0002;") != null);
    try testing.expect(std.mem.indexOf(u8, content, "public static final int") == null);
}
