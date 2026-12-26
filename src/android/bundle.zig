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

pub const BuildBundleOptions = struct {
    java_path: []const u8,
    module_zip_path: []const u8,
    extra_module_zips: []const []const u8 = &.{},
    output_aab_path: []const u8,
    /// R8 mapping.txt, embedded so Play can deobfuscate crash reports.
    mapping_path: ?[]const u8 = null,
    /// The directory holding `dexopt/baseline.prof{,m}`.
    profile_dir: ?[]const u8 = null,
    bundle_cfg: model.BundleConfig = .{},
    jni_use_legacy_packaging: ?bool = null,
    scratch_dir: []const u8,
    cas: ?*cas_mod.CacheStore,
    repos: []const model.RepoSpec,
    local_m2_dir: ?[]const u8 = null,
    offline: bool = false,
};

pub fn buildBundleConfigJson(gpa: Allocator, cfg: model.BundleConfig, jni_use_legacy: ?bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const uncompress = !(jni_use_legacy orelse false);
    try out.print(
        gpa,
        "{{\"optimizations\":{{\"uncompressNativeLibraries\":{{\"enabled\":{s},\"alignment\":\"PAGE_ALIGNMENT_16K\"}}",
        .{if (uncompress) "true" else "false"},
    );
    const dims = [_]struct { []const u8, ?bool }{
        .{ "LANGUAGE", cfg.language_split },
        .{ "SCREEN_DENSITY", cfg.density_split },
        .{ "ABI", cfg.abi_split },
        .{ "TEXTURE_COMPRESSION_FORMAT", cfg.texture_split },
        .{ "DEVICE_TIER", cfg.device_tier_split },
        .{ "COUNTRY_SET", cfg.country_set_split },
    };
    var has_dims = false;
    for (dims) |d| if (d[1] != null) {
        has_dims = true;
    };
    if (has_dims) {
        try out.appendSlice(gpa, ",\"splitsConfig\":{\"splitDimension\":[");
        var first = true;
        for (dims) |d| {
            if (d[1]) |enabled| {
                if (!first) try out.append(gpa, ',');
                first = false;
                try out.print(gpa, "{{\"value\":\"{s}\",\"negate\":{s}}}", .{ d[0], if (!enabled) "true" else "false" });
            }
        }
        try out.appendSlice(gpa, "]}");
    }
    if (cfg.store_archive) |sa| {
        try out.print(gpa, ",\"storeArchive\":{{\"enabled\":{s}}}", .{if (sa) "true" else "false"});
    }
    try out.appendSlice(gpa, "}}");
    return out.toOwnedSlice(gpa);
}

pub const Outcome = struct {
    success: bool,
    output: []u8,
};

pub fn formatModulesArg(a: Allocator, base_zip: []const u8, extra_zips: []const []const u8) ![]u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try all.append(a, base_zip);
    for (extra_zips) |ez| try all.append(a, ez);
    const joined = try std.mem.join(a, ",", all.items);
    return std.fmt.allocPrint(a, "--modules={s}", .{joined});
}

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
    const config_json = try buildBundleConfigJson(gpa, opts.bundle_cfg, opts.jni_use_legacy_packaging);
    defer gpa.free(config_json);
    try fs_util.writeFileAtomic(gpa, io, config_path, config_json);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        opts.java_path,
        "-cp",
        classpath,
        "com.android.tools.build.bundletool.BundleToolMain",
        "build-bundle",
        "--overwrite",
        try formatModulesArg(a, opts.module_zip_path, opts.extra_module_zips),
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

test "buildBundleConfigJson honors split dimensions, storeArchive, and jni legacy packaging" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const js = try buildBundleConfigJson(gpa, .{
        .language_split = false,
        .density_split = true,
        .abi_split = true,
        .store_archive = true,
    }, true);
    defer gpa.free(js);
    try testing.expect(std.mem.indexOf(u8, js, "\"uncompressNativeLibraries\":{\"enabled\":false,\"alignment\":\"PAGE_ALIGNMENT_16K\"}") != null);
    try testing.expect(std.mem.indexOf(u8, js, "{\"value\":\"LANGUAGE\",\"negate\":true}") != null);
    try testing.expect(std.mem.indexOf(u8, js, "{\"value\":\"SCREEN_DENSITY\",\"negate\":false}") != null);
    try testing.expect(std.mem.indexOf(u8, js, "{\"value\":\"ABI\",\"negate\":false}") != null);
    try testing.expect(std.mem.indexOf(u8, js, "\"storeArchive\":{\"enabled\":true}") != null);
}

test "formatModulesArg joins base and extra module zips with commas" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try formatModulesArg(arena.allocator(), "/b/base.zip", &.{ "/b/feat.zip", "/b/pack.zip" });
    try testing.expectEqualStrings("--modules=/b/base.zip,/b/feat.zip,/b/pack.zip", s);
}
