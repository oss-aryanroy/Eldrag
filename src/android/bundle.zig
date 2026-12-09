const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const model = @import("../model/build_model.zig");
const resolver_mod = @import("../deps/resolver.zig");
const cas_mod = @import("../cache/cas.zig");
const java_tc = @import("../toolchain/java.zig");

pub const bundletool_version = "1.18.1";

// Same as AGP: store .so files uncompressed and 16 KiB aligned in the APKs Play generates.
const bundle_config =
    \\{"optimizations":{"uncompressNativeLibraries":{"enabled":true,"alignment":"PAGE_ALIGNMENT_16K"}}}
;

pub const BuildBundleOptions = struct {
    java_path: []const u8,
    module_zip_path: []const u8,
    output_aab_path: []const u8,
    /// R8 mapping.txt, embedded so Play can deobfuscate crash reports.
    mapping_path: ?[]const u8 = null,
    /// The directory holding `dexopt/baseline.prof{,m}`.
    profile_dir: ?[]const u8 = null,
    scratch_dir: []const u8,
    cas: ?*cas_mod.CacheStore,
    repos: []const model.RepoSpec,
    local_m2_dir: ?[]const u8 = null,
    offline: bool = false,
};

pub const Outcome = struct {
    success: bool,
    output: []u8,
};

/// Fetches bundletool from Maven and turns a bundle module zip into an unsigned `.aab`.
pub fn buildBundle(
    gpa: Allocator,
    io: Io,
    opts: BuildBundleOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !Outcome {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var res = resolver_mod.Resolver.init(gpa, io, opts.cas, .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = if (opts.cas == null) opts.scratch_dir else null,
    });
    defer res.deinit();
    if (build_metrics) |m| res.setMetrics(m);
    var resolved = try res.resolve(&.{.{
        .group = "com.android.tools.build",
        .artifact = "bundletool",
        .version = bundletool_version,
    }}, opts.repos);
    defer resolved.deinit();

    var jars: std.ArrayList([]const u8) = .empty;
    for (resolved.artifacts) |art| {
        if (std.mem.endsWith(u8, art.jar_path, ".jar")) try jars.append(a, art.jar_path);
    }
    const classpath = try std.mem.join(a, ":", jars.items);

    const config_path = try fs_util.path.join(a, &.{ opts.scratch_dir, "BundleConfig.json" });
    try fs_util.writeFileAtomic(gpa, io, config_path, bundle_config);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        opts.java_path,
        "-cp",
        classpath,
        "com.android.tools.build.bundletool.BundleToolMain",
        "build-bundle",
        "--overwrite",
        try std.fmt.allocPrint(a, "--modules={s}", .{opts.module_zip_path}),
        try std.fmt.allocPrint(a, "--output={s}", .{opts.output_aab_path}),
        try std.fmt.allocPrint(a, "--config={s}", .{config_path}),
    });
    if (opts.mapping_path) |mp| {
        try argv.append(a, try std.fmt.allocPrint(a, "--metadata-file=com.android.tools.build.obfuscation/proguard.map:{s}", .{mp}));
    }

    if (opts.profile_dir) |dir| {
        for ([_][]const u8{ "baseline.prof", "baseline.profm" }) |name| {
            try argv.append(a, try std.fmt.allocPrint(a, "--metadata-file=com.android.tools.build.profiles/{s}:{s}/dexopt/{s}", .{ name, dir, name }));
        }
    }

    if (build_metrics) |m| m.recordProcessSpawn();
    const proc = try std.process.run(gpa, io, .{
        .argv = argv.items,
    });
    defer {
        gpa.free(proc.stdout);
        gpa.free(proc.stderr);
    }
    return .{
        .success = proc.term.success(),
        .output = try java_tc.joinOutput(gpa, proc.stdout, proc.stderr),
    };
}
