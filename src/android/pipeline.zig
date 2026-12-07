const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const ephemeral = @import("../ephemeral.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const resolver_mod = @import("../deps/resolver.zig");
const iface = @import("../toolchain/interface.zig");
const java_tc = @import("../toolchain/java.zig");
const kotlin_tc = @import("../toolchain/kotlin.zig");

pub const sdk_mod = @import("sdk.zig");
pub const aar_mod = @import("aar.zig");
pub const manifest_merger = @import("manifest_merger.zig");
pub const resources = @import("resources.zig");
pub const prefab = @import("prefab.zig");
pub const ndk_cmake = @import("ndk_cmake.zig");
pub const ksp = @import("ksp.zig");
pub const react_native = @import("react_native.zig");
pub const dex = @import("dex.zig");
pub const apk_packager = @import("apk_packager.zig");
pub const bundle_mod = @import("bundle.zig");
const signing = @import("signing.zig");
pub const task_cache = @import("task_cache.zig");
const jar_writer = @import("../toolchain/jar_writer.zig");

pub const LocalLibraryModule = manifest_merger.LocalLibraryModule;

pub const NativeAndroidBuildOptions = struct {
    storage_mode: ephemeral.StorageMode = .ephemeral,
    build_type: []const u8 = "debug",
    abis: ?[]const []const u8 = null,
    output_apk_override: ?[]const u8 = null,
    /// Produce a signed `.aab` instead of an APK.
    bundle: bool = false,
    kotlinc_override: ?[]const u8 = null,
    local_m2_dir: ?[]const u8 = null,
    max_jobs: usize = 0,
    offline: bool = false,
    quiet: bool = false,
    verbose: bool = false,
    extra_modules: []const LocalLibraryModule = &.{},
    extra_deps: []const model.ExternalDep = &.{},
    extra_repos: []const model.RepoSpec = &.{},
    extra_app_src_dirs: []const []const u8 = &.{},
    extra_app_build_config: []const manifest_merger.BuildConfigField = &.{},
    extra_assets_dirs: []const []const u8 = &.{},
    extra_native_libs: []const apk_packager.NativeLibInput = &.{},
    exclude_native_libs: []const []const u8 = &.{},
    extra_r_packages: []const []const u8 = &.{},
    manifest_placeholders: []const manifest_merger.KeyVal = &.{},
    minify_enabled: ?bool = null,
    shrink_resources: ?bool = null,
    obfuscate: bool = true,
    strip_native_libs: bool = true,
    compress_dex: bool = true,
    extra_proguard_files: []const []const u8 = &.{},
    mapping_out_path: ?[]const u8 = null,
    keystore_path: ?[]const u8 = null,
    key_alias: ?[]const u8 = null,
    ks_pass_spec: ?[]const u8 = null,
    key_pass_spec: ?[]const u8 = null,
    native_symbols_out_dir: ?[]const u8 = null,
};

pub const NativeAndroidBuildResult = struct {
    gpa: Allocator,
    success: bool,
    apk_path: []u8 = &.{},
    apk_size: u64 = 0,
    apk_sha256: [64]u8 = @splat('0'),
    peak_scratch_bytes: u64 = 0,
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *NativeAndroidBuildResult) void {
        if (self.apk_path.len > 0) self.gpa.free(self.apk_path);
        if (self.error_msg) |em| self.gpa.free(em);
    }
};

pub fn buildAndroidWorkspace(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    cas: ?*cas_mod.CacheStore,
    env_map: ?*const std.process.Environ.Map,
    toolchains: *iface.ToolchainRegistry,
    build_metrics: ?*metrics.BuildMetrics,
    stdout: *Io.Writer,
    opts: NativeAndroidBuildOptions,
) !NativeAndroidBuildResult {
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    // Locate primary Android application module
    var app_proj: ?*const model.ProjectConfig = null;
    for (ws.projects.items) |*p| {
        if (p.hasPlugin(.android_app)) {
            app_proj = p;
            break;
        }
    }
    const app = app_proj orelse {
        return .{
            .gpa = gpa,
            .success = false,
            .error_msg = try gpa.dupe(u8, "no com.android.application project found in workspace"),
        };
    };

    var scratch = try ephemeral.ScratchSpace.init(gpa, io, env_map);
    defer scratch.cleanup();

    const t_all = Io.Clock.awake.now(io);
    if (!opts.quiet) {
        try stdout.print("[eldrag] Native Android ({s}, zero Gradle)\n", .{opts.storage_mode.label()});
        try stdout.print("[eldrag] Scratch root  : {s}\n", .{scratch.root_dir});
        try stdout.flush();
    }

    // --keystore wins; otherwise the build type's `signingConfigs` entry, as Gradle would.
    // Read before building, so a release whose key is unreadable fails at once.
    var keystore_path = opts.keystore_path;
    var key_alias = opts.key_alias;
    var ks_pass_spec = opts.ks_pass_spec;
    var key_pass_spec = opts.key_pass_spec;
    var signer_env: ?std.process.Environ.Map = null;
    defer if (signer_env) |*m| m.deinit();
    if (keystore_path == null) {
        const release = std.ascii.eqlIgnoreCase(opts.build_type, "release");
        const wanted: ?[]const u8 = if (release) app.android.release_signing else app.android.debug_signing orelse "debug";
        var missing: ?[]const u8 = null;
        var declared = false;
        for (app.android.signing_configs) |cfg| {
            if (wanted == null or !std.mem.eql(u8, cfg.name, wanted.?)) continue;
            declared = true;
            switch (try signing.resolve(a, .{ .io = io, .env = env_map, .root_dir = ws.root_dir, .module_dir = app.dir }, cfg)) {
                .ok => |r| {
                    missing = null;
                    keystore_path = r.keystore;
                    key_alias = r.key_alias;
                    if (env_map) |em| {
                        signer_env = try em.clone(gpa);
                        try signer_env.?.put("ELDRAG_KS_PASS", r.store_password);
                        try signer_env.?.put("ELDRAG_KEY_PASS", r.key_password);
                        ks_pass_spec = "env:ELDRAG_KS_PASS";
                        key_pass_spec = "env:ELDRAG_KEY_PASS";
                    } else {
                        ks_pass_spec = try std.fmt.allocPrint(a, "pass:{s}", .{r.store_password});
                        key_pass_spec = try std.fmt.allocPrint(a, "pass:{s}", .{r.key_password});
                    }
                    if (!opts.quiet) try stdout.print("[eldrag] Signing with signingConfigs.{s} ({s})\n", .{ cfg.name, fs_util.path.basename(r.keystore) });
                },
                .missing => |what| missing = what,
            }
        }
        // "debug" needs no declaration: it is the built-in debug keystore.
        if (wanted) |name| {
            if (!declared and !std.mem.eql(u8, name, "debug")) missing = "its declaration";
            if (missing) |what| {
                if (release) return .{
                    .gpa = gpa,
                    .success = false,
                    .error_msg = try std.fmt.allocPrint(gpa, "signingConfigs.{s}: cannot read {s}. Fix it or pass --keystore.", .{ name, what }),
                };
                try stdout.print("[eldrag] warning: signingConfigs.{s}: cannot read {s}\n", .{ name, what });
            }
        }
        try stdout.flush();
    }

    // 1. Discover Android SDK
    var sdk = try sdk_mod.discover(
        gpa,
        io,
        env_map,
        app.android.compile_sdk,
        app.android.build_tools_version,
        app.android.ndk_version,
    );
    defer sdk.deinit();

    const app_pkg = app.android.namespace orelse app.android.application_id orelse "com.example.app";
    const base_application_id = app.android.application_id orelse app_pkg;
    const min_sdk: u32 = parseU32Or(app.android.min_sdk, 24);
    const target_sdk: u32 = parseU32Or(app.android.target_sdk, sdk.compile_sdk);
    const version_code: u32 = app.android.version_code orelse 1;
    const version_name: []const u8 = app.android.version_name orelse "1.0";
    const is_debug = !std.ascii.eqlIgnoreCase(opts.build_type, "release");
    const application_id = if (is_debug) blk: {
        if (app.android.debug_application_id_suffix) |sfx| {
            break :blk try std.fmt.allocPrint(a, "{s}{s}", .{ base_application_id, sfx });
        }
        break :blk base_application_id;
    } else base_application_id;

    var enable_r8 = opts.minify_enabled orelse (if (!is_debug) app.android.minify_enabled_release orelse false else false);
    const enable_shrink_resources = opts.shrink_resources orelse (if (!is_debug) app.android.shrink_resources_release orelse false else false);
    if (enable_shrink_resources and !enable_r8) {
        if (opts.minify_enabled == false) {
            return .{
                .gpa = gpa,
                .success = false,
                .error_msg = try gpa.dupe(u8, "--shrink-resources requires R8 minification (remove --no-minify)"),
            };
        }
        enable_r8 = true;
    }

    const task_cas: ?*cas_mod.CacheStore = if (opts.storage_mode == .persistent_cas) cas else null;

    var rn_prep_opt: ?react_native.PreparedRnProject = if (ws.rn_root_dir) |rn_root|
        try react_native.prepareRnProject(gpa, io, rn_root, app, scratch.root_dir, opts.build_type, env_map, task_cas, build_metrics)
    else
        null;
    defer if (rn_prep_opt) |*rp| rp.deinit();

    // 2. Gather local library modules from workspace + extra_modules + RN autolinked modules
    var local_mods: std.ArrayList(LocalLibraryModule) = .empty;
    for (ws.projects.items) |*p| {
        if (!p.hasPlugin(.android_lib)) continue;
        const mf = try fs_util.path.join(a, &.{ p.dir, "src", "main", "AndroidManifest.xml" });
        const ns = blk: {
            if (p.android.namespace) |n| break :blk n;
            if (fs_util.readFileAlloc(a, io, mf, 512 * 1024) catch null) |xml| {
                if (aar_mod.parseManifestPackage(xml)) |mp| break :blk try a.dupe(u8, mp);
            }
            break :blk try std.fmt.allocPrint(a, "com.eldrag.{s}", .{p.name});
        };
        if (rn_prep_opt) |rp| {
            var already_in_rn = false;
            for (rp.extra_modules) |rm| {
                if (std.mem.eql(u8, rm.name, p.name) or std.mem.eql(u8, rm.namespace, ns)) {
                    already_in_rn = true;
                    break;
                }
            }
            if (already_in_rn) continue;
        }
        var mod_pg_files: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "consumer-rules.pro", "proguard-rules.pro" }) |pg_name| {
            const pg_p = try fs_util.path.join(a, &.{ p.dir, pg_name });
            if (fs_util.fileExists(io, pg_p)) try mod_pg_files.append(a, pg_p);
        }
        var mod_direct_deps: std.ArrayList(model.ExternalDep) = .empty;
        for (p.dependencies.items) |d| {
            if (d.scope.isTest() or d.scope == .baseline_profile) continue;
            switch (d.target) {
                .external => |ed| try mod_direct_deps.append(a, ed),
                else => {},
            }
        }
        try local_mods.append(a, .{
            .name = p.name,
            .namespace = ns,
            .manifest_path = if (fs_util.fileExists(io, mf)) mf else null,
            .src_dirs = try a.dupe([]const u8, &.{
                try fs_util.path.join(a, &.{ p.dir, "src", "main", "java" }),
                try fs_util.path.join(a, &.{ p.dir, "src", "main", "kotlin" }),
            }),
            .res_dirs = try a.dupe([]const u8, &.{try fs_util.path.join(a, &.{ p.dir, "src", "main", "res" })}),
            .assets_dirs = try a.dupe([]const u8, &.{try fs_util.path.join(a, &.{ p.dir, "src", "main", "assets" })}),
            .jni_libs_dirs = try a.dupe([]const u8, &.{try fs_util.path.join(a, &.{ p.dir, "src", "main", "jniLibs" })}),
            .proguard_files = mod_pg_files.items,
            .direct_deps = mod_direct_deps.items,
        });
    }
    for (opts.extra_modules) |em| {
        try local_mods.append(a, em);
    }
    const rn_mod_offset = local_mods.items.len;
    if (rn_prep_opt) |rp| {
        for (rp.extra_modules) |rm| try local_mods.append(a, rm);
    }

    // 3. Gather external dependencies and repositories
    var all_deps: std.ArrayList(model.ExternalDep) = .empty;
    var app_ksp_deps: std.ArrayList(model.ExternalDep) = .empty;
    var all_repos: std.ArrayList(model.RepoSpec) = .empty;
    var has_kotlin_code = app.hasKotlin() or app.android.compose_enabled or (rn_prep_opt != null);

    for (ws.projects.items) |p| {
        for (p.repositories.items) |r| try appendUniqueRepo(a, &all_repos, r);
        if (p.hasPlugin(.android_test)) continue;
        for (p.dependencies.items) |d| {
            if (d.scope.isTest() or d.scope == .baseline_profile) continue;
            if (d.scope == .debug_implementation and !is_debug) continue;
            if (d.scope == .release_implementation and is_debug) continue;
            if (d.scope == .ksp) {
                if (std.mem.eql(u8, p.path, app.path)) {
                    switch (d.target) {
                        .external => |ext| try app_ksp_deps.append(a, ext),
                        .project => {},
                    }
                }
                continue;
            }
            switch (d.target) {
                .external => |ext| try all_deps.append(a, ext),
                .project => {},
            }
        }
        if (p.hasKotlin() or p.android.compose_enabled) has_kotlin_code = true;
    }
    for (opts.extra_repos) |r| try appendUniqueRepo(a, &all_repos, r);
    for (opts.extra_deps) |ed| try all_deps.append(a, ed);
    if (rn_prep_opt) |rp| {
        for (rp.extra_repos) |r| try appendUniqueRepo(a, &all_repos, r);
        for (rp.extra_deps) |ed| try all_deps.append(a, ed);

        var filtered_deps: std.ArrayList(model.ExternalDep) = .empty;
        for (all_deps.items) |dep| {
            if (std.mem.eql(u8, dep.group, "com.facebook.react")) {
                if (std.mem.eql(u8, dep.artifact, "react-native")) continue;
                if (std.mem.eql(u8, dep.artifact, "react-android") or std.mem.eql(u8, dep.artifact, "hermes-android")) {
                    var fixed = dep;
                    if (fixed.version.len == 0 or std.mem.eql(u8, fixed.version, "unspecified")) {
                        fixed.version = rp.rn_version;
                    }
                    try filtered_deps.append(a, fixed);
                    continue;
                }
            }
            if (rp.hermes_enabled and std.mem.eql(u8, dep.group, "io.github.react-native-community") and
                std.mem.startsWith(u8, dep.artifact, "jsc-android"))
            {
                continue;
            }
            try filtered_deps.append(a, dep);
        }
        all_deps = filtered_deps;
    }

    try appendUniqueRepo(a, &all_repos, model.RepoSpec.google());
    try appendUniqueRepo(a, &all_repos, model.RepoSpec.mavenCentral());

    const effective_kotlin_ver = if (app.kotlin.version) |kv| kv else if (rn_prep_opt) |rp| rp.kotlin_version else app.kotlinVersion();
    const uses_compose = app.hasPlugin(.kotlin_compose) or app.android.compose_enabled;
    const needs_exact_kotlin = uses_compose or (app.kotlin.version != null);

    if (has_kotlin_code) {
        var has_stdlib_dep = false;
        for (all_deps.items) |*dep| {
            if (std.mem.eql(u8, dep.group, "org.jetbrains.kotlin") and std.mem.eql(u8, dep.artifact, "kotlin-stdlib")) {
                if (dep.version.len == 0 or std.mem.eql(u8, dep.version, "unspecified")) {
                    dep.version = effective_kotlin_ver;
                }
                has_stdlib_dep = true;
                break;
            }
        }
        if (!has_stdlib_dep) {
            try all_deps.append(a, .{
                .group = "org.jetbrains.kotlin",
                .artifact = "kotlin-stdlib",
                .version = effective_kotlin_ver,
            });
        }
    }

    const kotlin_eph_dir: ?[]const u8 = if (has_kotlin_code and opts.storage_mode == .ephemeral) blk: {
        const kd = try scratch.subDir("kotlin-compiler");
        defer gpa.free(kd);
        break :blk try a.dupe(u8, kd);
    } else null;

    if (has_kotlin_code) {
        try toolchains.ensureKotlin(.{
            .kotlinc_override = opts.kotlinc_override,
            .kotlin_version = effective_kotlin_ver,
            .offline = opts.offline,
            .ephemeral_dir = kotlin_eph_dir,
            .require_exact_version = needs_exact_kotlin,
        }, if (opts.storage_mode == .persistent_cas) cas else null);
    }

    var compose_plugin_jars: std.ArrayList([]const u8) = .empty;
    if (uses_compose) {
        var cp_res_client = resolver_mod.Resolver.init(gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{
            .offline = opts.offline,
            .local_m2_dir = opts.local_m2_dir,
            .ephemeral_dir = kotlin_eph_dir,
            .max_concurrency = 4,
        });
        defer cp_res_client.deinit();
        if (build_metrics) |m| cp_res_client.setMetrics(m);

        var cp_resolved = try cp_res_client.resolve(&.{.{
            .group = "org.jetbrains.kotlin",
            .artifact = "kotlin-compose-compiler-plugin-embeddable",
            .version = effective_kotlin_ver,
        }}, all_repos.items);
        defer cp_resolved.deinit();

        for (cp_resolved.artifacts) |art| {
            const is_plugin_jar = (std.mem.eql(u8, art.coord.artifact, "kotlin-compose-compiler-plugin-embeddable") or
                std.mem.indexOf(u8, art.jar_path, "kotlin-compose-compiler-plugin-embeddable") != null) and
                std.mem.endsWith(u8, art.jar_path, ".jar");
            if (is_plugin_jar) {
                try appendUniqueStr(a, &compose_plugin_jars, try a.dupe(u8, art.jar_path));
            }
        }
    }

    // 4. Parallel Maven + Gradle .module + AAR resolution
    const deps_eph_dir = if (opts.storage_mode == .ephemeral) blk: {
        const sd = try scratch.subDir("deps");
        defer gpa.free(sd);
        break :blk try a.dupe(u8, sd);
    } else null;

    var res = resolver_mod.Resolver.init(gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = deps_eph_dir,
        .android_build_type = opts.build_type,
        .max_concurrency = if (opts.max_jobs > 0) opts.max_jobs else 24,
    });
    defer res.deinit();
    if (build_metrics) |m| res.setMetrics(m);

    const t_dep0 = Io.Clock.awake.now(io);
    var resolved = try res.resolve(all_deps.items, all_repos.items);
    defer resolved.deinit();
    if (build_metrics) |m| m.recordTask(":app:resolveDeps", .executed, t_dep0.untilNow(io, .awake).toMilliseconds(), null) catch {};

    var aar_inputs: std.ArrayList(aar_mod.AarInput) = .empty;
    var aar_groups: std.ArrayList([]const u8) = .empty;
    var aar_shas: std.ArrayList([64]u8) = .empty;
    var dep_jars: std.ArrayList([]const u8) = .empty;
    var dep_jar_groups_raw: std.ArrayList([]const u8) = .empty;
    var dep_jar_shas_raw: std.ArrayList([64]u8) = .empty;
    var raw_aar_files: std.ArrayList([]const u8) = .empty;

    for (resolved.artifacts) |art| {
        const is_aar = std.mem.eql(u8, art.ext, "aar") or std.mem.endsWith(u8, art.jar_path, ".aar");
        if (is_aar) {
            const name = try std.fmt.allocPrint(a, "{s}_{s}", .{ art.coord.group, art.coord.artifact });
            try aar_inputs.append(a, .{ .name = name, .aar_path = art.jar_path, .sha256 = art.sha256 });
            try aar_groups.append(a, art.coord.group);
            try aar_shas.append(a, art.sha256);
            try raw_aar_files.append(a, art.jar_path);
        } else {
            try dep_jars.append(a, art.jar_path);
            try dep_jar_groups_raw.append(a, art.coord.group);
            try dep_jar_shas_raw.append(a, art.sha256);
        }
    }

    // 5. Parallel AAR extraction + ephemeral compressed AAR disposal
    const aars_dir = try scratch.subDir("aars");
    defer gpa.free(aars_dir);
    const t_aar0 = Io.Clock.awake.now(io);
    const extracted_aars = try aar_mod.extractAarsParallel(gpa, io, aar_inputs.items, aars_dir, opts.max_jobs, if (task_cas) |c|
        try fs_util.path.join(a, &.{ c.root_dir, "tool-cache", "aar" })
    else
        null);
    defer aar_mod.freeExtractedAars(gpa, extracted_aars);
    if (build_metrics) |m| m.recordTask(":app:extractAars", .executed, t_aar0.untilNow(io, .awake).toMilliseconds(), null) catch {};

    _ = scratch.measureBytes();
    if (opts.storage_mode == .ephemeral) {
        // Delete raw .aar zip files immediately once unpacked to cut peak disk footprint
        for (raw_aar_files.items) |raw_p| {
            fs_util.deleteFileIfExists(io, raw_p) catch {};
        }
    }

    var all_dep_jars_and_aars: std.ArrayList([]const u8) = .empty;
    var dep_jar_groups: std.ArrayList([]const u8) = .empty;
    var unified_deps_hasher = hash.Hasher.init();
    unified_deps_hasher.updateTag("android:deps:v1");
    for (dep_jars.items, dep_jar_groups_raw.items, dep_jar_shas_raw.items) |j, g, sha| {
        try all_dep_jars_and_aars.append(a, j);
        try dep_jar_groups.append(a, g);
        unified_deps_hasher.updateStr(g);
        unified_deps_hasher.updateRaw(&sha);
    }
    for (extracted_aars, 0..) |ea, ei| {
        const g = if (ei < aar_groups.items.len) aar_groups.items[ei] else "";
        const sha = if (ei < aar_shas.items.len) aar_shas.items[ei] else @as([64]u8, @splat('0'));
        unified_deps_hasher.updateStr(ea.name);
        unified_deps_hasher.updateRaw(&sha);
        for (ea.classes_jars) |cj| {
            try all_dep_jars_and_aars.append(a, cj);
            try dep_jar_groups.append(a, g);
        }
    }
    const unified_deps_hash = unified_deps_hasher.finalHex();

    // 5b. Prefab CMake generation + parallel multi-ABI NDK CMake/Ninja + llvm-strip
    const effective_abis: ?[]const []const u8 = opts.abis orelse
        if (app.android.abi_filters.len > 0) app.android.abi_filters else if (rn_prep_opt) |rp| rp.default_abis else null;
    var ndk_cmake_res: ndk_cmake.NdkCmakeResult = .{ .gpa = gpa, .success = true };
    defer ndk_cmake_res.deinit();

    var combined_cmake_specs: std.ArrayList(ndk_cmake.CmakeBuildSpec) = .empty;
    if (rn_prep_opt) |rp| {
        for (rp.cmake_specs) |cs| try combined_cmake_specs.append(a, cs);
    }
    if (app.android.cmake_path) |cmake_rel| {
        const cmake_abs = if (fs_util.path.isAbsolute(cmake_rel))
            cmake_rel
        else
            try fs_util.path.join(a, &.{ app.dir, cmake_rel });
        const cmake_src_dir = if (fs_util.dirExists(io, cmake_abs))
            cmake_abs
        else
            (fs_util.path.dirname(cmake_abs) orelse app.dir);

        var dup_cmake = false;
        for (combined_cmake_specs.items) |ex| {
            if (std.mem.eql(u8, ex.source_dir, cmake_src_dir)) {
                dup_cmake = true;
                break;
            }
        }
        if (!dup_cmake) {
            try combined_cmake_specs.append(a, .{
                .name = app.name,
                .source_dir = cmake_src_dir,
                .min_sdk = min_sdk,
                .build_type = if (is_debug) "Debug" else "Release",
                .stl = "c++_static",
            });
        }
    }

    if (combined_cmake_specs.items.len > 0) {
        const default_ndk_abis = [_][]const u8{ "arm64-v8a", "armeabi-v7a", "x86", "x86_64" };
        const target_abis = effective_abis orelse if (rn_prep_opt) |rp| rp.default_abis else &default_ndk_abis;

        const ndk_scratch = try scratch.subDir("ndk");
        defer gpa.free(ndk_scratch);
        const t_ndk0 = Io.Clock.awake.now(io);

        var ndk_cache_key: ?[64]u8 = null;
        var ndk_cache_hit = false;
        if (task_cas != null and opts.native_symbols_out_dir == null) {
            ndk_cache_key = try computeNdkCmakeKey(
                gpa,
                io,
                &sdk,
                target_abis,
                combined_cmake_specs.items,
                extracted_aars,
                aar_shas.items,
                rn_prep_opt,
            );
            const stripped_restore = try fs_util.path.join(gpa, &.{ ndk_scratch, "stripped" });
            errdefer gpa.free(stripped_restore);
            if (try task_cache.restoreDirAction(task_cas.?, gpa, io, &ndk_cache_key.?, stripped_restore)) {
                const rels = try fs_util.collectFilesSorted(gpa, io, stripped_restore, ".so");
                defer fs_util.freeStringList(gpa, rels);
                var out_libs: std.ArrayList(apk_packager.NativeLibInput) = .empty;
                errdefer {
                    for (out_libs.items) |nl| {
                        gpa.free(nl.archive_path);
                        gpa.free(nl.file_path);
                    }
                    out_libs.deinit(gpa);
                }
                for (rels) |rel| {
                    const arc = try std.fmt.allocPrint(gpa, "lib/{s}", .{rel});
                    errdefer gpa.free(arc);
                    const full = try fs_util.path.join(gpa, &.{ stripped_restore, rel });
                    errdefer gpa.free(full);
                    try out_libs.append(gpa, .{ .archive_path = arc, .file_path = full });
                }
                ndk_cmake_res = .{
                    .gpa = gpa,
                    .success = true,
                    .native_libs = try out_libs.toOwnedSlice(gpa),
                    .stripped_dir = stripped_restore,
                };
                ndk_cache_hit = true;
                if (build_metrics) |m| {
                    m.recordTask(":app:prefabConfig", .skipped, 0, null) catch {};
                    m.recordTask(":app:ndkCmake", .from_cache, t_ndk0.untilNow(io, .awake).toMilliseconds(), ndk_cache_key) catch {};
                }
            } else {
                gpa.free(stripped_restore);
            }
        }

        if (!ndk_cache_hit) {
            const prefab_dir = try scratch.subDir("prefab");
            defer gpa.free(prefab_dir);
            const t_pf0 = Io.Clock.awake.now(io);
            var pf_res = try prefab.generatePrefabConfigs(gpa, io, extracted_aars, target_abis, prefab_dir);
            defer pf_res.deinit();
            if (build_metrics) |m| m.recordTask(":app:prefabConfig", .executed, t_pf0.untilNow(io, .awake).toMilliseconds(), null) catch {};

            const t_cm0 = Io.Clock.awake.now(io);
            ndk_cmake_res = try ndk_cmake.buildNativeLibraries(gpa, io, .{
                .sdk = &sdk,
                .prefab = &pf_res,
                .specs = combined_cmake_specs.items,
                .abis = target_abis,
                .scratch_dir = ndk_scratch,
                .symbols_out_dir = opts.native_symbols_out_dir,
                .max_jobs = opts.max_jobs,
            }, build_metrics);
            if (build_metrics) |m| m.recordTask(":app:ndkCmake", if (ndk_cmake_res.success) .executed else .failed, t_cm0.untilNow(io, .awake).toMilliseconds(), ndk_cache_key) catch {};

            if (ndk_cmake_res.success and task_cas != null and ndk_cache_key != null and ndk_cmake_res.stripped_dir.len > 0) {
                task_cache.storeDirAction(task_cas.?, gpa, io, ":app:ndkCmake", &ndk_cache_key.?, ndk_cmake_res.stripped_dir) catch {};
            }
        }

        _ = scratch.measureBytes();
        scratch.discardSubDir("prefab");
        scratch.discardSubDir("cmake-shims");

        if (!ndk_cmake_res.success) {
            const err_s = ndk_cmake_res.error_output orelse "NDK CMake build failed";
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.peak_bytes,
                .error_msg = try gpa.dupe(u8, err_s),
            };
        }
    }

    // 6. Manifest merge + google-services.json + BuildConfig.java
    const gen_dir = try scratch.subDir("gen");
    defer gpa.free(gen_dir);

    const app_manifest = try fs_util.path.join(a, &.{ app.dir, "src", "main", "AndroidManifest.xml" });
    var lib_manifests: std.ArrayList([]const u8) = .empty;
    const app_bt_manifest = try fs_util.path.join(a, &.{ app.dir, "src", opts.build_type, "AndroidManifest.xml" });
    if (fs_util.fileExists(io, app_bt_manifest)) {
        try lib_manifests.append(a, app_bt_manifest);
    }

    var local_pkgs = std.StringHashMap(void).init(a);
    try local_pkgs.put(app_pkg, {});
    var extra_packages: std.ArrayList([]const u8) = .empty;
    try extra_packages.append(a, app_pkg);
    for (opts.extra_r_packages) |ep| {
        try local_pkgs.put(ep, {});
        try extra_packages.append(a, ep);
    }

    for (local_mods.items) |lm| {
        try local_pkgs.put(lm.namespace, {});
        try extra_packages.append(a, lm.namespace);
        if (lm.manifest_path) |mp| {
            if (fs_util.fileExists(io, mp)) try lib_manifests.append(a, mp);
        }
    }

    const AarREntry = struct { pkg: []const u8, r_txt_path: []const u8 };
    var aar_r_entries: std.ArrayList(AarREntry) = .empty;
    for (extracted_aars) |ea| {
        if (ea.manifest_path) |mp| try lib_manifests.append(a, mp);
        if (ea.package_name) |pn| {
            if (!local_pkgs.contains(pn)) {
                if (ea.r_txt_path) |rt| {
                    if (fs_util.fileExists(io, rt)) {
                        try aar_r_entries.append(a, .{ .pkg = pn, .r_txt_path = rt });
                        continue;
                    }
                }
            }
            try extra_packages.append(a, pn);
        }
    }

    var merged_placeholders: std.ArrayList(manifest_merger.KeyVal) = .empty;
    for (app.android.manifest_placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, .{ .key = ph.key, .val = ph.val });
    if (is_debug) {
        for (app.android.debug_manifest_placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, .{ .key = ph.key, .val = ph.val });
    }
    if (rn_prep_opt) |rp| {
        for (rp.manifest_placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, ph);
    }
    for (opts.manifest_placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, ph);

    const merged_manifest = try fs_util.path.join(a, &.{ gen_dir, "AndroidManifest.xml" });
    try manifest_merger.mergeManifests(gpa, io, .{
        .app_manifest_path = app_manifest,
        .library_manifests = lib_manifests.items,
        .application_id = application_id,
        .min_sdk = min_sdk,
        .target_sdk = target_sdk,
        .version_code = version_code,
        .version_name = version_name,
        .placeholders = merged_placeholders.items,
        .output_path = merged_manifest,
    });

    const gs_json = try fs_util.path.join(a, &.{ app.dir, "google-services.json" });
    const gs_res_dir = try fs_util.path.join(a, &.{ gen_dir, "gs_res" });
    const gs_values_xml = try fs_util.path.join(a, &.{ gs_res_dir, "values", "values.xml" });
    const has_gs = try manifest_merger.generateGoogleServicesXml(gpa, io, gs_json, application_id, gs_values_xml);

    const has_crashlytics = app.hasPlugin(.firebase_crashlytics);
    if (has_crashlytics) {
        const xml = try fs_util.path.join(a, &.{ gs_res_dir, "values", "crashlytics.xml" });
        try fs_util.writeFileAtomic(gpa, io, xml, manifest_merger.crashlytics_values_xml);
    }

    var app_bc_fields: std.ArrayList(manifest_merger.BuildConfigField) = .empty;
    for (app.android.build_config_fields) |bf| {
        try upsertBuildConfigField(a, &app_bc_fields, .{
            .type_name = bf.type_name,
            .name = bf.name,
            .value_expr = bf.value_expr,
        });
    }
    if (rn_prep_opt) |rp| {
        for (rp.extra_app_build_config) |bf| try upsertBuildConfigField(a, &app_bc_fields, bf);
    }
    for (opts.extra_app_build_config) |bf| try upsertBuildConfigField(a, &app_bc_fields, bf);

    const bc_root = try fs_util.path.join(a, &.{ gen_dir, "buildconfig" });
    const app_bc_path = try manifest_merger.generateBuildConfig(
        gpa,
        io,
        bc_root,
        app_pkg,
        application_id,
        opts.build_type,
        is_debug,
        version_code,
        version_name,
        app_bc_fields.items,
    );
    defer gpa.free(app_bc_path);

    var mod_bc_paths: std.ArrayList([]const u8) = .empty;
    for (local_mods.items) |lm| {
        if (lm.has_build_config) {
            const p = try manifest_merger.generateBuildConfig(
                gpa,
                io,
                bc_root,
                lm.namespace,
                application_id,
                opts.build_type,
                is_debug,
                version_code,
                version_name,
                lm.build_config_fields,
            );
            try mod_bc_paths.append(a, try a.dupe(u8, p));
            gpa.free(p);
        } else {
            try mod_bc_paths.append(a, "");
        }
    }

    // 7. Compile & link Android resources via aapt2 (parallel compile, then immediate flat cleanup)
    var res_inputs: std.ArrayList(resources.ResourceDirInput) = .empty;
    for (extracted_aars) |ea| {
        if (ea.res_dir) |rd| {
            try res_inputs.append(a, .{ .dir_path = rd, .label = ea.name });
        }
    }
    for (local_mods.items) |lm| {
        for (lm.res_dirs) |rd| {
            try res_inputs.append(a, .{ .dir_path = rd, .label = lm.name });
        }
    }
    if (has_gs or has_crashlytics) {
        try res_inputs.append(a, .{ .dir_path = gs_res_dir, .label = "google_services" });
    }
    if (rn_prep_opt) |rp| {
        for (rp.extra_res_dirs) |rd| {
            if (aar_mod.dirHasAnyFile(gpa, io, rd)) {
                try res_inputs.append(a, .{ .dir_path = rd, .label = "rn_bundle_res" });
            }
        }
    }
    const app_res_main = try fs_util.path.join(a, &.{ app.dir, "src", "main", "res" });
    try res_inputs.append(a, .{ .dir_path = app_res_main, .label = "app_main" });
    const app_res_bt = try fs_util.path.join(a, &.{ app.dir, "src", opts.build_type, "res" });
    if (fs_util.dirExists(io, app_res_bt)) {
        try res_inputs.append(a, .{ .dir_path = app_res_bt, .label = opts.build_type });
    }

    const res_flat_scratch = try scratch.subDir("res-flat");
    defer gpa.free(res_flat_scratch);
    const ap_path = try fs_util.path.join(a, &.{ scratch.root_dir, "resources.ap_" });
    const proto_ap_path = try fs_util.path.join(a, &.{ scratch.root_dir, "resources.proto.ap_" });
    const link_out_ap = if (enable_shrink_resources) proto_ap_path else ap_path;
    const r_java_dir = try fs_util.path.join(a, &.{ gen_dir, "r_java" });
    const app_r_txt_path = try fs_util.path.join(a, &.{ gen_dir, "R.txt" });
    const aapt_pg_path: ?[]const u8 = if (enable_r8) try fs_util.path.join(a, &.{ gen_dir, "aapt_rules.pro" }) else null;
    const aapt_argfile = try fs_util.path.join(a, &.{ gen_dir, "aapt2_link.args" });

    const t_res0 = Io.Clock.awake.now(io);
    const classes_root = try scratch.subDir("classes");
    defer gpa.free(classes_root);

    var compile_class_dirs: std.ArrayList([]const u8) = .empty;
    var compile_class_hashes: std.ArrayList([64]u8) = .empty;

    var aapt_cache_key: ?[64]u8 = null;
    var aapt_cache_hit = false;
    const aapt_cache_stage = try fs_util.path.join(a, &.{ scratch.root_dir, "aapt-cache" });
    const aapt_ap_rel = if (enable_shrink_resources) "resources.proto.ap_" else "resources.ap_";

    if (task_cas) |tcas| {
        var ah = hash.Hasher.init();
        ah.updateTag("android:aapt2AndR:v1");
        ah.updateInt(u32, sdk.compile_sdk);
        ah.updateInt(u32, min_sdk);
        ah.updateInt(u32, target_sdk);
        ah.updateInt(u32, version_code);
        ah.updateStr(version_name);
        ah.updateInt(u8, if (is_debug) 1 else 0);
        ah.updateInt(u8, if (enable_r8) 1 else 0);
        ah.updateInt(u8, if (enable_shrink_resources) 1 else 0);
        ah.updateStr(application_id);
        if (opts.bundle) ah.updateTag("aab");
        ah.updateRaw(&unified_deps_hash);
        for (extra_packages.items) |ep| ah.updateStr(ep);
        task_cache.hashFileIfPresent(io, &ah, "merged_manifest", merged_manifest);

        // Hash non-AAR resource directories (AAR resources are already covered by unified_deps_hash)
        var non_aar_idx: usize = 0;
        for (extracted_aars) |ea| {
            if (ea.res_dir != null) non_aar_idx += 1;
        }
        for (res_inputs.items[non_aar_idx..]) |ri| {
            try task_cache.hashDirTreeFiltered(gpa, io, &ah, ri.label, ri.dir_path, null, &.{}, &.{".git"});
        }
        const ak = ah.finalHex();
        aapt_cache_key = ak;

        if (try task_cache.restoreDirAction(tcas, gpa, io, &ak, aapt_cache_stage)) {
            const cached_ap = try fs_util.path.join(a, &.{ aapt_cache_stage, aapt_ap_rel });
            if (fs_util.fileExists(io, cached_ap)) {
                _ = try fs_util.hardLinkOrCopy(io, cached_ap, link_out_ap);
                if (aapt_pg_path) |pg_dst| {
                    const cached_pg = try fs_util.path.join(a, &.{ aapt_cache_stage, "aapt_rules.pro" });
                    if (fs_util.fileExists(io, cached_pg)) {
                        _ = try fs_util.hardLinkOrCopy(io, cached_pg, pg_dst);
                    }
                }
                const cached_r_jar = try fs_util.path.join(a, &.{ aapt_cache_stage, "r_classes.jar" });
                if (fs_util.fileExists(io, cached_r_jar)) {
                    const hr = try hash.sha256FileWithSize(io, cached_r_jar);
                    try compile_class_dirs.append(a, cached_r_jar);
                    try compile_class_hashes.append(a, hr.hex);
                }
                aapt_cache_hit = true;
                const hit_ms = t_res0.untilNow(io, .awake).toMilliseconds();
                if (build_metrics) |m| {
                    m.recordTask(":app:aapt2Link", .from_cache, hit_ms, ak) catch {};
                    m.recordTask(":app:compileRJava", .from_cache, 0, ak) catch {};
                }
            }
        }
    }

    if (!aapt_cache_hit) {
        const res_out = try resources.compileAndLinkResources(gpa, io, .{
            .sdk = &sdk,
            .res_dirs = res_inputs.items,
            .merged_manifest_path = merged_manifest,
            .application_package = application_id,
            .extra_packages = extra_packages.items,
            .min_sdk = min_sdk,
            .target_sdk = target_sdk,
            .version_code = version_code,
            .version_name = version_name,
            .debug = is_debug,
            .scratch_dir = res_flat_scratch,
            .output_ap_path = link_out_ap,
            .output_r_java_dir = r_java_dir,
            .output_r_txt_path = app_r_txt_path,
            .output_proguard_rules_path = aapt_pg_path,
            .proto_format = enable_shrink_resources or opts.bundle,
            .non_final_ids = enable_shrink_resources,
            .argfile_path = aapt_argfile,
            .max_jobs = opts.max_jobs,
        }, build_metrics);
        defer gpa.free(res_out.output);
        const res_ms = t_res0.untilNow(io, .awake).toMilliseconds();
        if (build_metrics) |m| m.recordTask(":app:aapt2Link", if (res_out.success) .executed else .failed, res_ms, aapt_cache_key) catch {};

        if (!res_out.success) {
            _ = scratch.measureBytes();
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.peak_bytes,
                .error_msg = try std.fmt.allocPrint(gpa, "aapt2 failed:\n{s}", .{res_out.output}),
            };
        }

        if (aar_r_entries.items.len > 0 and fs_util.fileExists(io, app_r_txt_path)) {
            var app_syms = try resources.parseAppRTxt(gpa, io, app_r_txt_path);
            defer app_syms.deinit();
            for (aar_r_entries.items) |ent| {
                _ = try resources.generateSlimRJavaFromSymbolTable(gpa, io, &app_syms, ent.pkg, ent.r_txt_path, r_java_dir, enable_shrink_resources);
            }
        }

        // Collect generated R.java files
        const r_java_rels = try fs_util.collectFilesSorted(gpa, io, r_java_dir, ".java");
        defer fs_util.freeStringList(gpa, r_java_rels);
        var r_java_abs: std.ArrayList([]const u8) = .empty;
        for (r_java_rels) |rj| {
            try r_java_abs.append(a, try fs_util.path.join(a, &.{ r_java_dir, rj }));
        }

        // 8a. Pre-compile R.java so Kotlin modules can resolve R.* quickly
        const r_classes_dir = try fs_util.path.join(a, &.{ classes_root, "r_classes" });
        var r_jar_for_cache: ?[]const u8 = null;
        if (r_java_abs.items.len > 0) {
            const t_rc0 = Io.Clock.awake.now(io);
            const rc_arg = try fs_util.path.join(a, &.{ gen_dir, "javac_r.args" });
            const rc_out = try java_tc.compileJava(gpa, io, &toolchains.java, .{
                .source_files = r_java_abs.items,
                .output_dir = r_classes_dir,
                .argfile_path = rc_arg,
                .classpath = &.{sdk.android_jar},
                .source_compat = "17",
                .target_compat = "17",
                .cwd = app.dir,
            }, build_metrics);
            defer gpa.free(rc_out.output);
            if (build_metrics) |m| m.recordTask(":app:compileRJava", if (rc_out.success) .executed else .failed, t_rc0.untilNow(io, .awake).toMilliseconds(), aapt_cache_key) catch {};
            if (!rc_out.success) {
                return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.measureBytes(),
                    .error_msg = try std.fmt.allocPrint(gpa, "javac R.java failed:\n{s}", .{rc_out.output}),
                };
            }
            if (task_cas != null) {
                try fs_util.createDirPath(io, aapt_cache_stage);
                const r_jar = try fs_util.path.join(a, &.{ aapt_cache_stage, "r_classes.jar" });
                try jar_writer.writeDeterministicJar(gpa, io, .{
                    .input_dirs = &.{r_classes_dir},
                    .output_jar_path = r_jar,
                });
                const hr = try hash.sha256FileWithSize(io, r_jar);
                try compile_class_dirs.append(a, r_jar);
                try compile_class_hashes.append(a, hr.hex);
                r_jar_for_cache = r_jar;
            } else {
                try compile_class_dirs.append(a, r_classes_dir);
            }
        }

        if (task_cas) |tcas| {
            if (aapt_cache_key) |ak| {
                var store_entries: std.ArrayList(task_cache.FileEntry) = .empty;
                try store_entries.append(a, .{ .rel_path = aapt_ap_rel, .abs_path = link_out_ap });
                if (aapt_pg_path) |pg_p| {
                    if (fs_util.fileExists(io, pg_p)) {
                        try store_entries.append(a, .{ .rel_path = "aapt_rules.pro", .abs_path = pg_p });
                    }
                }
                if (r_jar_for_cache) |rj| {
                    try store_entries.append(a, .{ .rel_path = "r_classes.jar", .abs_path = rj });
                }
                task_cache.storeFilesAction(tcas, gpa, ":app:aapt2Link", &ak, store_entries.items) catch {};
            }
        }
    }

    // 8a.5. Run KSP symbol processing (RN local libraries + :app module)
    const mod_extra_src_dirs = try a.alloc(std.ArrayList([]const u8), local_mods.items.len);
    for (mod_extra_src_dirs) |*lst| lst.* = .empty;
    var app_ksp_src_dirs: std.ArrayList([]const u8) = .empty;

    const has_rn_ksp = if (rn_prep_opt) |rp| rp.ksp_targets.len > 0 else false;
    if (has_rn_ksp or app_ksp_deps.items.len > 0) {
        const ksp_scratch = try scratch.subDir("ksp");
        defer gpa.free(ksp_scratch);
        const ksp_deps_scratch = try scratch.subDir("ksp-deps");
        defer gpa.free(ksp_deps_scratch);

        const ksp_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);
        const t_ksp0 = Io.Clock.awake.now(io);
        var ksp_ok = true;
        var ksp_err_msg: ?[]u8 = null;

        if (rn_prep_opt) |rp| {
            for (rp.ksp_targets) |kt| {
                const m_idx = rn_mod_offset + kt.module_index;
                var extra_srcs: std.ArrayList([]const u8) = .empty;
                if (mod_bc_paths.items[m_idx].len > 0) {
                    try extra_srcs.append(a, mod_bc_paths.items[m_idx]);
                }
                var job_copy = kt.job;
                job_copy.extra_sources = extra_srcs.items;

                var ksp_res = try ksp.runKspJob(gpa, io, &job_copy, .{
                    .java_path = toolchains.java.java_path,
                    .compile_classpath = ksp_cp,
                    .storage_mode = opts.storage_mode,
                    .cas = cas,
                    .local_m2_dir = opts.local_m2_dir,
                    .scratch_dir = ksp_scratch,
                    .deps_scratch_dir = ksp_deps_scratch,
                    .offline = opts.offline,
                    .extra_repos = all_repos.items,
                    .max_jobs = opts.max_jobs,
                }, build_metrics);
                defer ksp_res.deinit();

                if (!ksp_res.success) {
                    ksp_ok = false;
                    ksp_err_msg = try std.fmt.allocPrint(gpa, "KSP failed in {s}:\n{s}", .{ kt.job.module_name, ksp_res.output });
                    break;
                }
                if (aar_mod.dirHasAnyFile(gpa, io, ksp_res.kotlin_out_dir)) {
                    try mod_extra_src_dirs[m_idx].append(a, try a.dupe(u8, ksp_res.kotlin_out_dir));
                }
                if (aar_mod.dirHasAnyFile(gpa, io, ksp_res.java_out_dir)) {
                    try mod_extra_src_dirs[m_idx].append(a, try a.dupe(u8, ksp_res.java_out_dir));
                }
            }
        }

        if (ksp_ok and app_ksp_deps.items.len > 0) {
            var ksp_src_dirs: std.ArrayList([]const u8) = .empty;
            for ([_][]const u8{
                try fs_util.path.join(a, &.{ app.dir, "src", "main", "java" }),
                try fs_util.path.join(a, &.{ app.dir, "src", "main", "kotlin" }),
                try fs_util.path.join(a, &.{ app.dir, "src", opts.build_type, "java" }),
                try fs_util.path.join(a, &.{ app.dir, "src", opts.build_type, "kotlin" }),
            }) |sd| {
                if (fs_util.dirExists(io, sd)) try appendUniqueStr(a, &ksp_src_dirs, sd);
            }
            for (opts.extra_app_src_dirs) |esd| {
                if (fs_util.dirExists(io, esd)) try appendUniqueStr(a, &ksp_src_dirs, esd);
            }
            if (rn_prep_opt) |rp| {
                for (rp.extra_app_src_dirs) |esd| {
                    if (fs_util.dirExists(io, esd)) try appendUniqueStr(a, &ksp_src_dirs, esd);
                }
            }

            var expanded_ksp_args: std.ArrayList(manifest_merger.KeyVal) = .empty;
            for (app.android.ksp_args) |kv| {
                try expanded_ksp_args.append(a, .{
                    .key = kv.key,
                    .val = try expandGradlePathVars(a, kv.val, app.dir, ws.root_dir),
                });
            }

            const app_ksp_ver = app.android.ksp_version orelse ksp.kspVersionForKotlin(effective_kotlin_ver);
            var app_ksp_job: ksp.KspJob = .{
                .module_name = app.name,
                .project_base_dir = app.dir,
                .kotlin_version = effective_kotlin_ver,
                .ksp_version = app_ksp_ver,
                .processor_deps = app_ksp_deps.items,
                .src_dirs = ksp_src_dirs.items,
                .extra_sources = &.{app_bc_path},
                .extra_java_roots = &.{bc_root},
                .ap_options = expanded_ksp_args.items,
            };

            var ksp_res = try ksp.runKspJob(gpa, io, &app_ksp_job, .{
                .java_path = toolchains.java.java_path,
                .compile_classpath = ksp_cp,
                .storage_mode = opts.storage_mode,
                .cas = cas,
                .local_m2_dir = opts.local_m2_dir,
                .scratch_dir = ksp_scratch,
                .deps_scratch_dir = ksp_deps_scratch,
                .offline = opts.offline,
                .extra_repos = all_repos.items,
                .max_jobs = opts.max_jobs,
            }, build_metrics);
            defer ksp_res.deinit();

            if (!ksp_res.success) {
                ksp_ok = false;
                ksp_err_msg = try std.fmt.allocPrint(gpa, "KSP failed in {s}:\n{s}", .{ app.name, ksp_res.output });
            } else {
                if (aar_mod.dirHasAnyFile(gpa, io, ksp_res.kotlin_out_dir)) {
                    try app_ksp_src_dirs.append(a, try a.dupe(u8, ksp_res.kotlin_out_dir));
                }
                if (aar_mod.dirHasAnyFile(gpa, io, ksp_res.java_out_dir)) {
                    try app_ksp_src_dirs.append(a, try a.dupe(u8, ksp_res.java_out_dir));
                }
            }
        }

        if (build_metrics) |m| m.recordTask(":app:ksp", if (ksp_ok) .executed else .failed, t_ksp0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        if (opts.storage_mode == .ephemeral) scratch.discardSubDir("ksp-deps");

        if (!ksp_ok) {
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = ksp_err_msg,
            };
        }
    }

    // 8b. Compile local library modules (with per-module CAS JAR cache in persistent-cas mode)
    const t_libs0 = Io.Clock.awake.now(io);
    var local_mods_total: usize = 0;
    var local_mods_cached: usize = 0;
    for (local_mods.items, 0..) |lm, m_idx| {
        var mod_kt: std.ArrayList([]const u8) = .empty;
        var mod_java: std.ArrayList([]const u8) = .empty;
        for (lm.extra_kt_files) |ek| try appendUniqueStr(a, &mod_kt, ek);
        for (lm.extra_java_files) |ej| try appendUniqueStr(a, &mod_java, ej);
        if (mod_bc_paths.items[m_idx].len > 0) {
            try appendUniqueStr(a, &mod_java, mod_bc_paths.items[m_idx]);
        }
        for (lm.src_dirs) |sd| {
            try collectKtAndJavaFiltered(a, gpa, io, sd, lm.exclude_src_prefixes, &mod_kt, &mod_java);
        }
        for (mod_extra_src_dirs[m_idx].items) |ksd| {
            try collectKtAndJava(a, gpa, io, ksd, &mod_kt, &mod_java);
        }

        const mod_cls_dir = try fs_util.path.join(a, &.{ classes_root, try std.fmt.allocPrint(a, "mod_{d}", .{m_idx}) });
        if (mod_kt.items.len == 0 and mod_java.items.len == 0) continue;
        local_mods_total += 1;

        var mod_cache_key: ?[64]u8 = null;
        if (task_cas) |tcas| {
            var mh = hash.Hasher.init();
            mh.updateTag("android:compileLocalMod:v1");
            mh.updateStr(lm.name);
            mh.updateStr(lm.namespace);
            mh.updateStr(effective_kotlin_ver);
            mh.updateStr(app.kotlin.jvm_target orelse "17");
            mh.updateInt(u32, sdk.compile_sdk);
            mh.updateRaw(&unified_deps_hash);
            for (compile_class_hashes.items) |ch| mh.updateRaw(&ch);
            mh.updateInt(u64, @intCast(mod_kt.items.len));
            for (mod_kt.items) |kf| task_cache.hashFileIfPresent(io, &mh, fs_util.path.basename(kf), kf);
            mh.updateInt(u64, @intCast(mod_java.items.len));
            for (mod_java.items) |jf| task_cache.hashFileIfPresent(io, &mh, fs_util.path.basename(jf), jf);
            const mk = mh.finalHex();
            mod_cache_key = mk;

            if (try task_cache.restoreCachedJar(tcas, gpa, &mk)) |hit_val| {
                var hit = hit_val;
                defer hit.deinit(gpa);
                try compile_class_dirs.append(a, try a.dupe(u8, hit.jar_path));
                try compile_class_hashes.append(a, hit.sha256);
                local_mods_cached += 1;
                continue;
            }
        }

        if (mod_kt.items.len > 0) {
            try toolchains.ensureKotlin(.{
                .kotlinc_override = opts.kotlinc_override,
                .kotlin_version = effective_kotlin_ver,
                .offline = opts.offline,
                .ephemeral_dir = kotlin_eph_dir,
                .require_exact_version = needs_exact_kotlin,
            }, if (opts.storage_mode == .persistent_cas) cas else null);
        }

        const mod_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);
        var compile_err_msg: ?[]u8 = try compileLocalModuleOnce(
            a,
            gpa,
            io,
            toolchains,
            app.dir,
            app.kotlin.jvm_target orelse "17",
            gen_dir,
            m_idx,
            lm.name,
            mod_kt.items,
            mod_java.items,
            mod_cls_dir,
            mod_cp,
            build_metrics,
        );

        // Per-module compile-classpath isolation fallback (matches Gradle subproject compileClasspath):
        // if a sibling module's transitive/runtime dependency upgraded a library's API across a
        // breaking version (e.g. media3 1.8.0 -> 1.9.0 via camera-video), retry compilation of this
        // library against its own declared versions for the mismatched group(s).
        if (compile_err_msg != null and lm.direct_deps.len > 0) {
            if (try buildIsolatedModuleClasspath(
                a,
                gpa,
                io,
                &scratch,
                opts,
                cas,
                all_repos.items,
                resolved.artifacts,
                lm.direct_deps,
                sdk.android_jar,
                compile_class_dirs.items,
                all_dep_jars_and_aars.items,
                dep_jar_groups.items,
                m_idx,
                build_metrics,
            )) |iso| {
                defer fs_util.deleteTreeIfExists(io, iso.scratch_dir) catch {};
                fs_util.deleteTreeIfExists(io, mod_cls_dir) catch {};
                const retry_err = try compileLocalModuleOnce(
                    a,
                    gpa,
                    io,
                    toolchains,
                    app.dir,
                    app.kotlin.jvm_target orelse "17",
                    gen_dir,
                    m_idx,
                    lm.name,
                    mod_kt.items,
                    mod_java.items,
                    mod_cls_dir,
                    iso.classpath,
                    build_metrics,
                );
                if (retry_err == null) {
                    gpa.free(compile_err_msg.?);
                    compile_err_msg = null;
                } else {
                    gpa.free(compile_err_msg.?);
                    compile_err_msg = retry_err;
                }
            }
        }

        if (compile_err_msg) |emsg| {
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = emsg,
            };
        }

        if (task_cas) |tcas| {
            if (mod_cache_key) |mk| {
                const tmp_jar = try fs_util.path.join(a, &.{ classes_root, try std.fmt.allocPrint(a, "mod_{d}.jar", .{m_idx}) });
                const task_lbl = try std.fmt.allocPrint(a, ":{s}:compile", .{lm.name});
                if (try task_cache.storeClassDirAsJar(tcas, gpa, io, task_lbl, &mk, mod_cls_dir, tmp_jar)) |stored_val| {
                    var stored = stored_val;
                    defer stored.deinit(gpa);
                    try compile_class_dirs.append(a, try a.dupe(u8, stored.jar_path));
                    try compile_class_hashes.append(a, stored.sha256);
                    fs_util.deleteTreeIfExists(io, mod_cls_dir) catch {};
                    continue;
                }
            }
        }
        try compile_class_dirs.append(a, mod_cls_dir);
    }
    if (local_mods_total > 0) {
        if (build_metrics) |m| {
            const st: metrics.TaskStatus = if (local_mods_cached == local_mods_total) .from_cache else .executed;
            m.recordTask(":app:compileLocalLibs", st, t_libs0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        }
    }

    // 8c. Compile :app sources (Kotlin + Java + BuildConfig)
    var app_kt: std.ArrayList([]const u8) = .empty;
    var app_java: std.ArrayList([]const u8) = .empty;
    try appendUniqueStr(a, &app_java, app_bc_path);
    for ([_][]const u8{
        try fs_util.path.join(a, &.{ app.dir, "src", "main", "java" }),
        try fs_util.path.join(a, &.{ app.dir, "src", "main", "kotlin" }),
        try fs_util.path.join(a, &.{ app.dir, "src", opts.build_type, "java" }),
        try fs_util.path.join(a, &.{ app.dir, "src", opts.build_type, "kotlin" }),
    }) |sd| {
        try collectKtAndJava(a, gpa, io, sd, &app_kt, &app_java);
    }
    for (opts.extra_app_src_dirs) |esd| {
        try collectKtAndJava(a, gpa, io, esd, &app_kt, &app_java);
    }
    if (rn_prep_opt) |rp| {
        for (rp.extra_app_src_dirs) |esd| {
            try collectKtAndJava(a, gpa, io, esd, &app_kt, &app_java);
        }
    }
    for (app_ksp_src_dirs.items) |ksd| {
        try collectKtAndJava(a, gpa, io, ksd, &app_kt, &app_java);
    }

    const app_cls_dir = try fs_util.path.join(a, &.{ classes_root, "app" });
    const app_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);

    var app_cache_key: ?[64]u8 = null;
    var app_cache_hit = false;
    if (task_cas) |tcas| {
        const t_ac0 = Io.Clock.awake.now(io);
        var aph = hash.Hasher.init();
        aph.updateTag("android:compileApp:v1");
        aph.updateStr(app.name);
        aph.updateStr(effective_kotlin_ver);
        aph.updateStr(app.kotlin.jvm_target orelse "17");
        aph.updateInt(u32, sdk.compile_sdk);
        aph.updateRaw(&unified_deps_hash);
        for (compile_class_hashes.items) |ch| aph.updateRaw(&ch);
        for (compose_plugin_jars.items) |pj| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(pj), pj);
        aph.updateInt(u64, @intCast(app_kt.items.len));
        for (app_kt.items) |kf| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(kf), kf);
        aph.updateInt(u64, @intCast(app_java.items.len));
        for (app_java.items) |jf| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(jf), jf);
        const ak = aph.finalHex();
        app_cache_key = ak;

        if (try task_cache.restoreCachedJar(tcas, gpa, &ak)) |hit_val| {
            var hit = hit_val;
            defer hit.deinit(gpa);
            try compile_class_dirs.append(a, try a.dupe(u8, hit.jar_path));
            try compile_class_hashes.append(a, hit.sha256);
            app_cache_hit = true;
            const hit_ms = t_ac0.untilNow(io, .awake).toMilliseconds();
            if (build_metrics) |m| {
                if (app_kt.items.len > 0) m.recordTask(":app:compileKotlin", .from_cache, hit_ms, ak) catch {};
                if (app_java.items.len > 0) m.recordTask(":app:compileJava", .from_cache, 0, ak) catch {};
            }
        }
    }

    if (!app_cache_hit) {
        if (app_kt.items.len > 0) {
            try toolchains.ensureKotlin(.{
                .kotlinc_override = opts.kotlinc_override,
                .kotlin_version = effective_kotlin_ver,
                .offline = opts.offline,
                .ephemeral_dir = kotlin_eph_dir,
                .require_exact_version = needs_exact_kotlin,
            }, if (opts.storage_mode == .persistent_cas) cas else null);

            const t_kt0 = Io.Clock.awake.now(io);
            const kc_out = try kotlin_tc.compileKotlin(gpa, io, &toolchains.java, &toolchains.kotlin, .{
                .module_name = app.name,
                .kt_sources = app_kt.items,
                .java_sources = app_java.items,
                .output_dir = app_cls_dir,
                .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "app_kt.args" }),
                .classpath = app_cp,
                .jvm_target = app.kotlin.jvm_target orelse "17",
                .plugin_jars = compose_plugin_jars.items,
                .cwd = app.dir,
            }, build_metrics);
            defer gpa.free(kc_out.output);
            if (build_metrics) |m| m.recordTask(":app:compileKotlin", if (kc_out.success) .executed else .failed, t_kt0.untilNow(io, .awake).toMilliseconds(), app_cache_key) catch {};
            if (!kc_out.success) {
                return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.measureBytes(),
                    .error_msg = try std.fmt.allocPrint(gpa, "kotlinc failed:\n{s}", .{kc_out.output}),
                };
            }
        }

        if (app_java.items.len > 0) {
            var jcp: std.ArrayList([]const u8) = .empty;
            try jcp.append(a, app_cls_dir);
            for (app_cp) |c| try jcp.append(a, c);
            const t_jv0 = Io.Clock.awake.now(io);
            const jc_out = try java_tc.compileJava(gpa, io, &toolchains.java, .{
                .source_files = app_java.items,
                .output_dir = app_cls_dir,
                .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "app_java.args" }),
                .classpath = jcp.items,
                .source_compat = "17",
                .target_compat = "17",
                .cwd = app.dir,
            }, build_metrics);
            defer gpa.free(jc_out.output);
            if (build_metrics) |m| m.recordTask(":app:compileJava", if (jc_out.success) .executed else .failed, t_jv0.untilNow(io, .awake).toMilliseconds(), app_cache_key) catch {};
            if (!jc_out.success) {
                return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.measureBytes(),
                    .error_msg = try std.fmt.allocPrint(gpa, "javac failed:\n{s}", .{jc_out.output}),
                };
            }
        }

        if (task_cas) |tcas| {
            if (app_cache_key) |ak| {
                const tmp_app_jar = try fs_util.path.join(a, &.{ classes_root, "app.jar" });
                if (try task_cache.storeClassDirAsJar(tcas, gpa, io, ":app:compile", &ak, app_cls_dir, tmp_app_jar)) |stored_val| {
                    var stored = stored_val;
                    defer stored.deinit(gpa);
                    try compile_class_dirs.append(a, try a.dupe(u8, stored.jar_path));
                    try compile_class_hashes.append(a, stored.sha256);
                } else {
                    try compile_class_dirs.append(a, app_cls_dir);
                }
            } else {
                try compile_class_dirs.append(a, app_cls_dir);
            }
        } else {
            try compile_class_dirs.append(a, app_cls_dir);
        }
    }

    if (opts.storage_mode == .ephemeral) {
        scratch.discardSubDir("kotlin-compiler");
    }

    // 9. Compile/shrink all classes & JARs into DEX via R8 (release/minify) or D8
    var dex_inputs: std.ArrayList([]const u8) = .empty;
    for (compile_class_dirs.items) |cd| try dex_inputs.append(a, cd);
    for (all_dep_jars_and_aars.items) |jp| try dex_inputs.append(a, jp);

    const dex_out_dir = try scratch.subDir("dex");
    defer gpa.free(dex_out_dir);
    const dex_stage = try scratch.subDir("dex-stage");
    defer gpa.free(dex_stage);

    var dex_res = if (enable_r8) blk: {
        var pg_rules: std.ArrayList([]const u8) = .empty;
        if (aapt_pg_path) |apg| {
            if (fs_util.fileExists(io, apg)) try appendUniqueStr(a, &pg_rules, apg);
        }
        for (extracted_aars) |ea| {
            if (ea.proguard_path) |epg| try appendUniqueStr(a, &pg_rules, epg);
        }
        for (local_mods.items) |lm| {
            for (lm.proguard_files) |lpg| try appendUniqueStr(a, &pg_rules, lpg);
        }
        for (app.android.proguard_files) |apf| {
            const rp = if (fs_util.path.isAbsolute(apf)) apf else try fs_util.path.join(a, &.{ app.dir, apf });
            if (fs_util.fileExists(io, rp)) try appendUniqueStr(a, &pg_rules, rp);
        }
        const default_app_pg = try fs_util.path.join(a, &.{ app.dir, "proguard-rules.pro" });
        if (fs_util.fileExists(io, default_app_pg)) try appendUniqueStr(a, &pg_rules, default_app_pg);
        for (opts.extra_proguard_files) |epf| {
            const rp = if (fs_util.fileExists(io, epf) or fs_util.path.isAbsolute(epf)) epf else try fs_util.path.join(a, &.{ app.dir, epf });
            if (fs_util.fileExists(io, rp)) try appendUniqueStr(a, &pg_rules, rp);
        }

        const t_r80 = Io.Clock.awake.now(io);
        var r8_cache_key: ?[64]u8 = null;
        if (task_cas != null and opts.mapping_out_path == null) {
            var rh = hash.Hasher.init();
            rh.updateTag("android:r8Shrink:v1");
            rh.updateInt(u32, min_sdk);
            rh.updateInt(u32, sdk.compile_sdk);
            rh.updateInt(u8, if (is_debug) 1 else 0);
            rh.updateInt(u8, if (opts.obfuscate) 1 else 0);
            rh.updateInt(u8, if (enable_shrink_resources) 1 else 0);
            rh.updateRaw(&unified_deps_hash);
            if (opts.bundle) rh.updateTag("aab");
            for (compile_class_hashes.items) |ch| rh.updateRaw(&ch);
            for (pg_rules.items) |pf| task_cache.hashFileIfPresent(io, &rh, fs_util.path.basename(pf), pf);
            if (enable_shrink_resources) task_cache.hashFileIfPresent(io, &rh, "proto_ap", proto_ap_path);
            const rk = rh.finalHex();
            r8_cache_key = rk;

            const r8_restore_stage = try fs_util.path.join(a, &.{ scratch.root_dir, "r8-cache" });
            if (try task_cache.restoreDirAction(task_cas.?, gpa, io, &rk, r8_restore_stage)) {
                var r8_ok = true;
                if (enable_shrink_resources) {
                    const cached_shrunk_ap = try fs_util.path.join(a, &.{ r8_restore_stage, "resources.ap_" });
                    if (fs_util.fileExists(io, cached_shrunk_ap)) {
                        _ = try fs_util.hardLinkOrCopy(io, cached_shrunk_ap, ap_path);
                        fs_util.deleteFileIfExists(io, cached_shrunk_ap) catch {};
                    } else {
                        r8_ok = false;
                    }
                }
                if (r8_ok) {
                    const dex_rels = try fs_util.collectFilesSorted(gpa, io, r8_restore_stage, ".dex");
                    defer fs_util.freeStringList(gpa, dex_rels);
                    if (dex_rels.len > 0) {
                        for (dex_rels) |dr| {
                            const src_d = try fs_util.path.join(a, &.{ r8_restore_stage, dr });
                            const dst_d = try fs_util.path.join(a, &.{ dex_out_dir, dr });
                            _ = try fs_util.hardLinkOrCopy(io, src_d, dst_d);
                        }
                        const dex_abs = try dex.collectDexFiles(gpa, io, dex_out_dir);
                        if (build_metrics) |m| {
                            m.recordTask(":app:r8Shrink", .from_cache, t_r80.untilNow(io, .awake).toMilliseconds(), rk) catch {};
                            if (enable_shrink_resources and !opts.bundle) m.recordTask(":app:aapt2Convert", .from_cache, 0, rk) catch {};
                        }
                        break :blk dex.DexOutcome{
                            .success = true,
                            .output = try gpa.dupe(u8, ""),
                            .dex_files = dex_abs,
                        };
                    }
                }
            }
        }

        const shrunk_proto_ap = try fs_util.path.join(a, &.{ scratch.root_dir, "resources.shrunk.proto.ap_" });
        var r8_out = try dex.shrinkAndCompileToDex(gpa, io, .{
            .java_path = toolchains.java.java_path,
            .sdk = &sdk,
            .min_sdk = min_sdk,
            .debug = is_debug,
            .pg_compat = true,
            .obfuscate = opts.obfuscate,
            .input_jars_and_dirs = dex_inputs.items,
            .proguard_files = pg_rules.items,
            .android_resources_in = if (enable_shrink_resources) proto_ap_path else null,
            .android_resources_out = if (!enable_shrink_resources) null else if (opts.bundle) ap_path else shrunk_proto_ap,
            .pg_map_output = opts.mapping_out_path,
            .thread_count = opts.max_jobs,
            .output_dex_dir = dex_out_dir,
            .scratch_dir = dex_stage,
            .cwd = app.dir,
        }, build_metrics);
        if (build_metrics) |m| m.recordTask(":app:r8Shrink", if (r8_out.success) .executed else .failed, t_r80.untilNow(io, .awake).toMilliseconds(), r8_cache_key) catch {};
        if (!r8_out.success) {
            const em = try std.fmt.allocPrint(gpa, "R8 failed:\n{s}", .{r8_out.output});
            r8_out.deinit(gpa);
            _ = scratch.measureBytes();
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.peak_bytes,
                .error_msg = em,
            };
        }

        if (enable_shrink_resources) fs_util.deleteFileIfExists(io, proto_ap_path) catch {};
        if (enable_shrink_resources and !opts.bundle) {
            const t_cv0 = Io.Clock.awake.now(io);
            const conv_out = try resources.convertProtoResourcesToBinary(gpa, io, sdk.aapt2_path, shrunk_proto_ap, ap_path, build_metrics);
            defer gpa.free(conv_out.output);
            if (build_metrics) |m| m.recordTask(":app:aapt2Convert", if (conv_out.success) .executed else .failed, t_cv0.untilNow(io, .awake).toMilliseconds(), r8_cache_key) catch {};
            fs_util.deleteFileIfExists(io, shrunk_proto_ap) catch {};
            if (!conv_out.success) {
                r8_out.deinit(gpa);
                _ = scratch.measureBytes();
                return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.peak_bytes,
                    .error_msg = try std.fmt.allocPrint(gpa, "aapt2 convert failed:\n{s}", .{conv_out.output}),
                };
            }
        }

        if (task_cas) |tcas| {
            if (r8_cache_key) |rk| {
                var r8_entries: std.ArrayList(task_cache.FileEntry) = .empty;
                for (r8_out.dex_files) |df| {
                    try r8_entries.append(a, .{ .rel_path = fs_util.path.basename(df), .abs_path = df });
                }
                if (enable_shrink_resources and fs_util.fileExists(io, ap_path)) {
                    try r8_entries.append(a, .{ .rel_path = "resources.ap_", .abs_path = ap_path });
                }
                task_cache.storeFilesAction(tcas, gpa, ":app:r8Shrink", &rk, r8_entries.items) catch {};
            }
        }
        break :blk r8_out;
    } else blk: {
        const t_dx0 = Io.Clock.awake.now(io);
        var dex_cache_key: ?[64]u8 = null;
        if (task_cas) |tcas| {
            var dh = hash.Hasher.init();
            dh.updateTag("android:d8Dex:v1");
            dh.updateInt(u32, min_sdk);
            dh.updateInt(u32, sdk.compile_sdk);
            dh.updateInt(u8, if (is_debug) 1 else 0);
            dh.updateRaw(&unified_deps_hash);
            for (compile_class_hashes.items) |ch| dh.updateRaw(&ch);
            const dk = dh.finalHex();
            dex_cache_key = dk;

            // Tier 1: full DEX cache hit (< 50 ms)
            if (try task_cache.restoreDirAction(tcas, gpa, io, &dk, dex_out_dir)) {
                const dex_abs = try dex.collectDexFiles(gpa, io, dex_out_dir);
                if (dex_abs.len > 0) {
                    if (build_metrics) |m| m.recordTask(":app:d8Dex", .from_cache, t_dx0.untilNow(io, .awake).toMilliseconds(), dk) catch {};
                    break :blk dex.DexOutcome{
                        .success = true,
                        .output = try gpa.dupe(u8, ""),
                        .dex_files = dex_abs,
                    };
                }
                fs_util.freeStringList(gpa, dex_abs);
            }

            // Tier 2: incremental two-stage D8 when external deps are unchanged (e.g. only :app edited)
            if (all_dep_jars_and_aars.items.len > 0 and compile_class_dirs.items.len > 0) {
                var dep_dh = hash.Hasher.init();
                dep_dh.updateTag("android:d8DepsArchive:v1");
                dep_dh.updateInt(u32, min_sdk);
                dep_dh.updateInt(u32, sdk.compile_sdk);
                dep_dh.updateInt(u8, if (is_debug) 1 else 0);
                dep_dh.updateRaw(&unified_deps_hash);
                const dep_dk = dep_dh.finalHex();

                const deps_dex_dir = try fs_util.path.join(a, &.{ dex_stage, "deps-dex" });
                try fs_util.createDirPath(io, deps_dex_dir);
                const deps_dex_zip = try fs_util.path.join(a, &.{ deps_dex_dir, "deps.dex.zip" });

                var have_deps_zip = try task_cache.restoreDirAction(tcas, gpa, io, &dep_dk, deps_dex_dir) and fs_util.fileExists(io, deps_dex_zip);
                if (!have_deps_zip) {
                    const dep_stage = try fs_util.path.join(a, &.{ dex_stage, "dep-stage" });
                    var dep_d8 = try dex.compileToDex(gpa, io, .{
                        .java_path = toolchains.java.java_path,
                        .sdk = &sdk,
                        .min_sdk = min_sdk,
                        .debug = is_debug,
                        .intermediate = true,
                        .input_jars_and_dirs = all_dep_jars_and_aars.items,
                        .output_dex_dir = deps_dex_dir,
                        .output_zip_path = deps_dex_zip,
                        .scratch_dir = dep_stage,
                        .cwd = app.dir,
                    }, build_metrics);
                    defer dep_d8.deinit(gpa);
                    if (dep_d8.success and fs_util.fileExists(io, deps_dex_zip)) {
                        task_cache.storeFilesAction(tcas, gpa, ":app:d8Deps", &dep_dk, &.{.{
                            .rel_path = "deps.dex.zip",
                            .abs_path = deps_dex_zip,
                        }}) catch {};
                        have_deps_zip = true;
                    }
                }

                if (have_deps_zip) {
                    const app_dex_zip = try fs_util.path.join(a, &.{ dex_stage, "app.dex.zip" });
                    const app_stage = try fs_util.path.join(a, &.{ dex_stage, "app-stage" });
                    var app_d8 = try dex.compileToDex(gpa, io, .{
                        .java_path = toolchains.java.java_path,
                        .sdk = &sdk,
                        .min_sdk = min_sdk,
                        .debug = is_debug,
                        .intermediate = true,
                        .input_jars_and_dirs = compile_class_dirs.items,
                        .classpath_jars = all_dep_jars_and_aars.items,
                        .output_dex_dir = dex_out_dir,
                        .output_zip_path = app_dex_zip,
                        .scratch_dir = app_stage,
                        .cwd = app.dir,
                    }, build_metrics);
                    defer app_d8.deinit(gpa);

                    if (app_d8.success and fs_util.fileExists(io, app_dex_zip)) {
                        const merge_stage = try fs_util.path.join(a, &.{ dex_stage, "merge-stage" });
                        var merge_d8 = try dex.compileToDex(gpa, io, .{
                            .java_path = toolchains.java.java_path,
                            .sdk = &sdk,
                            .min_sdk = min_sdk,
                            .debug = is_debug,
                            .intermediate = false,
                            .input_jars_and_dirs = &.{ app_dex_zip, deps_dex_zip },
                            .output_dex_dir = dex_out_dir,
                            .scratch_dir = merge_stage,
                            .cwd = app.dir,
                        }, build_metrics);
                        if (merge_d8.success) {
                            if (build_metrics) |m| m.recordTask(":app:d8Dex", .executed, t_dx0.untilNow(io, .awake).toMilliseconds(), dk) catch {};
                            task_cache.storeDirAction(tcas, gpa, io, ":app:d8Dex", &dk, dex_out_dir) catch {};
                            break :blk merge_d8;
                        }
                        merge_d8.deinit(gpa);
                    }
                }
            }
        }

        var d8_out = try dex.compileToDex(gpa, io, .{
            .java_path = toolchains.java.java_path,
            .sdk = &sdk,
            .min_sdk = min_sdk,
            .debug = is_debug,
            .input_jars_and_dirs = dex_inputs.items,
            .output_dex_dir = dex_out_dir,
            .scratch_dir = dex_stage,
            .cwd = app.dir,
        }, build_metrics);
        if (build_metrics) |m| m.recordTask(":app:d8Dex", if (d8_out.success) .executed else .failed, t_dx0.untilNow(io, .awake).toMilliseconds(), dex_cache_key) catch {};
        if (!d8_out.success) {
            const em = try std.fmt.allocPrint(gpa, "D8 failed:\n{s}", .{d8_out.output});
            d8_out.deinit(gpa);
            _ = scratch.measureBytes();
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.peak_bytes,
                .error_msg = em,
            };
        }
        if (task_cas) |tcas| {
            if (dex_cache_key) |dk| {
                task_cache.storeDirAction(tcas, gpa, io, ":app:d8Dex", &dk, dex_out_dir) catch {};
            }
        }
        break :blk d8_out;
    };
    defer dex_res.deinit(gpa);

    // Use-and-throw: discard generated Java/R/class/codegen/KSP dirs immediately after dexing!
    scratch.discardSubDir("gen");
    scratch.discardSubDir("classes");
    scratch.discardSubDir("rn-codegen");
    scratch.discardSubDir("ksp");

    // 10. Collect & strip native .so libraries + collect assets
    var effective_excludes: std.ArrayList([]const u8) = .empty;
    for (opts.exclude_native_libs) |ex| try effective_excludes.append(a, ex);
    if (rn_prep_opt) |rp| {
        for (rp.exclude_native_libs) |ex| try effective_excludes.append(a, ex);
    }

    var native_libs: std.ArrayList(apk_packager.NativeLibInput) = .empty;
    var seen_so = std.StringHashMap(void).init(a);
    for (ndk_cmake_res.native_libs) |nl| {
        if (!abiAllowed(effective_abis, abiFromArchivePath(nl.archive_path))) continue;
        if (isExcludedNativeLib(effective_excludes.items, nl.archive_path)) continue;
        if (!seen_so.contains(nl.archive_path)) {
            try seen_so.put(nl.archive_path, {});
            try native_libs.append(a, nl);
        }
    }
    const already_stripped_count = native_libs.items.len;
    for (opts.extra_native_libs) |nl| {
        if (!abiAllowed(effective_abis, abiFromArchivePath(nl.archive_path))) continue;
        if (isExcludedNativeLib(effective_excludes.items, nl.archive_path)) continue;
        if (!seen_so.contains(nl.archive_path)) {
            try seen_so.put(nl.archive_path, {});
            try native_libs.append(a, nl);
        }
    }
    const app_jni = try fs_util.path.join(a, &.{ app.dir, "src", "main", "jniLibs" });
    try collectJniLibs(a, gpa, io, app_jni, effective_abis, effective_excludes.items, &seen_so, &native_libs);
    for (local_mods.items) |lm| {
        for (lm.jni_libs_dirs) |jd| {
            try collectJniLibs(a, gpa, io, jd, effective_abis, effective_excludes.items, &seen_so, &native_libs);
        }
    }
    const aar_jni_start = native_libs.items.len;
    for (extracted_aars) |ea| {
        if (ea.jni_dir) |jd| {
            try collectJniLibs(a, gpa, io, jd, effective_abis, effective_excludes.items, &seen_so, &native_libs);
        }
    }

    if (opts.strip_native_libs) {
        if (sdk.llvm_strip_path) |strip_bin| {
            if (native_libs.items.len > already_stripped_count) {
                var strip_targets: std.ArrayList(ndk_cmake.StripTarget) = .empty;
                for (already_stripped_count..native_libs.items.len) |idx| {
                    try strip_targets.append(a, .{
                        .archive_path = native_libs.items[idx].archive_path,
                        .src_path = native_libs.items[idx].file_path,
                        .in_place = idx >= aar_jni_start, // ONLY scratch AAR libs are stripped in-place
                    });
                }
                const jni_stripped_dir = try scratch.subDir("jni-stripped");
                defer gpa.free(jni_stripped_dir);
                const t_st0 = Io.Clock.awake.now(io);
                const stripped_paths = try ndk_cmake.stripNativeLibsParallel(
                    gpa,
                    io,
                    strip_bin,
                    strip_targets.items,
                    jni_stripped_dir,
                    opts.max_jobs,
                    build_metrics,
                );
                defer fs_util.freeStringList(gpa, stripped_paths);
                if (build_metrics) |m| m.recordTask(":app:stripNativeLibs", .executed, t_st0.untilNow(io, .awake).toMilliseconds(), null) catch {};
                for (stripped_paths, 0..) |sp, rel_idx| {
                    native_libs.items[already_stripped_count + rel_idx].file_path = try a.dupe(u8, sp);
                }
            }
        }
    }

    // Collect assets (app highest priority -> extra -> local libs -> AARs)
    var assets_dirs: std.ArrayList(apk_packager.AssetsDirInput) = .empty;
    const app_assets = try fs_util.path.join(a, &.{ app.dir, "src", "main", "assets" });
    if (aar_mod.dirHasAnyFile(gpa, io, app_assets)) {
        try assets_dirs.append(a, .{ .dir_path = app_assets });
    }
    for (opts.extra_assets_dirs) |ead| {
        if (aar_mod.dirHasAnyFile(gpa, io, ead)) {
            try assets_dirs.append(a, .{ .dir_path = ead });
        }
    }
    if (rn_prep_opt) |rp| {
        for (rp.extra_assets_dirs) |ead| {
            if (aar_mod.dirHasAnyFile(gpa, io, ead)) {
                try assets_dirs.append(a, .{ .dir_path = ead });
            }
        }
    }
    for (local_mods.items) |lm| {
        for (lm.assets_dirs) |ad| {
            if (aar_mod.dirHasAnyFile(gpa, io, ad)) {
                try assets_dirs.append(a, .{ .dir_path = ad });
            }
        }
    }
    for (extracted_aars) |ea| {
        if (ea.assets_dir) |ad| {
            try assets_dirs.append(a, .{ .dir_path = ad });
        }
    }

    // 11. Aligned streaming APK packaging (DEFLATE dex/assets, 16 KiB STORE .so)
    const unsigned_apk = try fs_util.path.join(a, &.{ scratch.root_dir, if (opts.bundle) "base.zip" else "app-unsigned.apk" });
    const t_pk0 = Io.Clock.awake.now(io);
    try apk_packager.packageAlignedApk(gpa, io, .{
        .ap_path = ap_path,
        .dex_files = dex_res.dex_files,
        .native_libs = native_libs.items,
        .assets_dirs = assets_dirs.items,
        .resource_jars = all_dep_jars_and_aars.items,
        .output_unsigned_apk_path = unsigned_apk,
        .compress_dex = opts.compress_dex,
        .compress_assets = opts.compress_dex,
        .release_compression = !is_debug,
        .bundle_module = opts.bundle,
    });
    if (build_metrics) |m| m.recordTask(if (opts.bundle) ":app:packageModule" else ":app:packageApk", .executed, t_pk0.untilNow(io, .awake).toMilliseconds(), null) catch {};

    // Use-and-throw intermediates before signing!
    scratch.discardSubDir("jni-stripped");
    scratch.discardSubDir("ndk");
    scratch.discardSubDir("rn-app-build");
    scratch.discardSubDir("rn-bundle");
    scratch.discardSubDir("dex");
    scratch.discardSubDir("aars");
    if (opts.storage_mode == .ephemeral) {
        scratch.discardSubDir("deps");
    }
    fs_util.deleteFileIfExists(io, ap_path) catch {};

    // 11b. `.aab`: bundletool turns the base module zip into an unsigned bundle
    var unsigned_out: []const u8 = unsigned_apk;
    if (opts.bundle) {
        const bundle_scratch = try scratch.subDir("bundle");
        defer gpa.free(bundle_scratch);
        unsigned_out = try fs_util.path.join(a, &.{ scratch.root_dir, "app-unsigned.aab" });
        const t_bn0 = Io.Clock.awake.now(io);
        const bn_out = try bundle_mod.buildBundle(gpa, io, .{
            .java_path = toolchains.java.java_path,
            .module_zip_path = unsigned_apk,
            .output_aab_path = unsigned_out,
            .mapping_path = if (enable_r8) opts.mapping_out_path else null,
            .scratch_dir = bundle_scratch,
            .cas = if (opts.storage_mode == .ephemeral) null else cas,
            .repos = all_repos.items,
            .local_m2_dir = opts.local_m2_dir,
            .offline = opts.offline,
        }, build_metrics);
        defer gpa.free(bn_out.output);
        if (build_metrics) |m| m.recordTask(":app:packageBundle", if (bn_out.success) .executed else .failed, t_bn0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        if (!bn_out.success) {
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = try std.fmt.allocPrint(gpa, "bundletool failed:\n{s}", .{bn_out.output}),
            };
        }
    }

    // 12. Sign directly to the final output path
    // Play rejects debug-signed bundles.
    if (!is_debug and keystore_path == null and !opts.quiet) {
        try stdout.print("[eldrag] Note: no release key; signing with a debug keystore\n", .{});
    }
    try stdout.flush();
    const final_apk = if (opts.output_apk_override) |over|
        try gpa.dupe(u8, over)
    else
        try std.fmt.allocPrint(gpa, "{s}/build/outputs/{s}/{s}/app-{s}.{s}", .{
            app.dir,
            if (opts.bundle) "bundle" else "apk",
            opts.build_type,
            opts.build_type,
            if (opts.bundle) "aab" else "apk",
        });
    errdefer gpa.free(final_apk);

    const proj_debug_ks = try fs_util.path.join(a, &.{ app.dir, "debug.keystore" });
    const keytool = try deriveKeytoolPath(a, toolchains.java.javac_path);
    const home_dir = if (env_map) |em| em.get("HOME") else null;
    const sign_scratch = try scratch.subDir("sign");
    defer gpa.free(sign_scratch);

    const t_sg0 = Io.Clock.awake.now(io);
    const sign_out = try apk_packager.signApk(gpa, io, .{
        .java_path = toolchains.java.java_path,
        .keytool_path = keytool,
        .sdk = &sdk,
        .min_sdk = min_sdk,
        .unsigned_apk_path = unsigned_out,
        .jarsigner_path = if (opts.bundle) try fs_util.path.join(a, &.{ fs_util.path.dirname(keytool) orelse "", "jarsigner" }) else null,
        .final_apk_path = final_apk,
        .keystore_path = keystore_path orelse (if (fs_util.fileExists(io, proj_debug_ks)) proj_debug_ks else null),
        .key_alias = key_alias,
        .ks_pass_spec = ks_pass_spec,
        .key_pass_spec = key_pass_spec,
        .environ_map = if (signer_env) |*m| m else null,
        .scratch_dir = sign_scratch,
        .home_dir = home_dir,
    }, build_metrics);
    defer gpa.free(sign_out.output);
    if (build_metrics) |m| m.recordTask(if (opts.bundle) ":app:signBundle" else ":app:signApk", if (sign_out.success) .executed else .failed, t_sg0.untilNow(io, .awake).toMilliseconds(), null) catch {};

    if (!sign_out.success) {
        gpa.free(final_apk);
        _ = scratch.measureBytes();
        return .{
            .gpa = gpa,
            .success = false,
            .peak_scratch_bytes = scratch.peak_bytes,
            .error_msg = try std.fmt.allocPrint(gpa, "signing failed:\n{s}", .{sign_out.output}),
        };
    }

    _ = scratch.measureBytes();
    const peak_bytes = scratch.peak_bytes;
    if (build_metrics) |m| {
        m.recordScratchBytes(peak_bytes);
        m.storage_mode = opts.storage_mode.label();
    }

    const hr = try hash.sha256FileWithSize(io, final_apk);
    _ = t_all;

    return .{
        .gpa = gpa,
        .success = true,
        .apk_path = final_apk,
        .apk_size = hr.size,
        .apk_sha256 = hr.hex,
        .peak_scratch_bytes = peak_bytes,
    };
}

fn parseU32Or(raw: ?[]const u8, default_val: u32) u32 {
    const s = raw orelse return default_val;
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    const stripped = if (std.mem.startsWith(u8, trimmed, "android-"))
        trimmed["android-".len..]
    else
        trimmed;
    return std.fmt.parseInt(u32, stripped, 10) catch default_val;
}

fn appendUniqueRepo(a: Allocator, list: *std.ArrayList(model.RepoSpec), r: model.RepoSpec) !void {
    for (list.items) |existing| {
        if (existing.kind == r.kind and std.mem.eql(u8, existing.url, r.url)) return;
    }
    try list.append(a, r);
}

fn appendUniqueStr(a: Allocator, list: *std.ArrayList([]const u8), item: []const u8) !void {
    for (list.items) |ex| {
        if (std.mem.eql(u8, ex, item)) return;
    }
    try list.append(a, item);
}

fn collectKtAndJavaFiltered(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    dir_path: []const u8,
    exclude_prefixes: []const []const u8,
    kt_out: *std.ArrayList([]const u8),
    java_out: *std.ArrayList([]const u8),
) !void {
    if (exclude_prefixes.len == 0) return collectKtAndJava(a, gpa, io, dir_path, kt_out, java_out);
    if (!fs_util.dirExists(io, dir_path)) return;
    const files = try fs_util.collectFilesSorted(gpa, io, dir_path, null);
    defer fs_util.freeStringList(gpa, files);
    for (files) |rel| {
        var excluded = false;
        for (exclude_prefixes) |pfx| {
            if (std.mem.startsWith(u8, rel, pfx) and (rel.len == pfx.len or rel[pfx.len] == '/')) {
                excluded = true;
                break;
            }
        }
        if (excluded) continue;
        if (std.mem.endsWith(u8, rel, ".kt")) {
            try appendUniqueStr(a, kt_out, try fs_util.path.join(a, &.{ dir_path, rel }));
        } else if (std.mem.endsWith(u8, rel, ".java")) {
            try appendUniqueStr(a, java_out, try fs_util.path.join(a, &.{ dir_path, rel }));
        }
    }
}

fn collectKtAndJava(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    dir_path: []const u8,
    kt_list: *std.ArrayList([]const u8),
    java_list: *std.ArrayList([]const u8),
) !void {
    if (!fs_util.dirExists(io, dir_path)) return;
    const files = try fs_util.collectFilesSorted(gpa, io, dir_path, null);
    defer fs_util.freeStringList(gpa, files);
    for (files) |rel| {
        if (std.mem.endsWith(u8, rel, ".kt")) {
            const p = try fs_util.path.join(a, &.{ dir_path, rel });
            try appendUniqueStr(a, kt_list, p);
        } else if (std.mem.endsWith(u8, rel, ".java")) {
            const p = try fs_util.path.join(a, &.{ dir_path, rel });
            try appendUniqueStr(a, java_list, p);
        }
    }
}

fn computeNdkCmakeKey(
    gpa: Allocator,
    io: Io,
    sdk: *const sdk_mod.AndroidSdk,
    target_abis: []const []const u8,
    specs: []const ndk_cmake.CmakeBuildSpec,
    extracted_aars: []const aar_mod.ExtractedAar,
    aar_shas: []const [64]u8,
    rn_prep_opt: ?react_native.PreparedRnProject,
) ![64]u8 {
    var h = hash.Hasher.init();
    h.updateTag("android:ndkCmake:v1");
    if (sdk.ndk_dir) |nd| h.updateStr(fs_util.path.basename(nd));
    for (target_abis) |abi| h.updateStr(abi);

    const cxx_exts = [_][]const u8{ ".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp", ".hxx", ".cmake" };
    const cxx_names = [_][]const u8{"CMakeLists.txt"};
    const cxx_skip = [_][]const u8{ ".cxx", "build", "node_modules", ".git", ".gradle" };

    for (specs) |spec| {
        h.updateStr(spec.name);
        h.updateInt(u32, spec.min_sdk);
        h.updateStr(spec.build_type);
        h.updateStr(spec.stl);
        for (spec.extra_cmake_args) |arg| {
            // Skip ephemeral scratch paths (-DPROJECT_BUILD_DIR=...) — their contents are hashed below.
            if (std.mem.startsWith(u8, arg, "-DPROJECT_BUILD_DIR=")) continue;
            h.updateStr(arg);
        }
        try task_cache.hashDirTreeFiltered(gpa, io, &h, "cmake_src", spec.source_dir, &cxx_exts, &cxx_names, &cxx_skip);
        if (fs_util.path.dirname(spec.source_dir)) |parent| {
            for ([_][]const u8{ "cpp", "common/cpp", "nitrogen/generated" }) |sub| {
                const sib = try fs_util.path.join(gpa, &.{ parent, sub });
                defer gpa.free(sib);
                if (fs_util.dirExists(io, sib)) {
                    try task_cache.hashDirTreeFiltered(gpa, io, &h, sub, sib, &cxx_exts, &cxx_names, &cxx_skip);
                }
            }
        }
    }

    if (rn_prep_opt) |rp| {
        if (rp.autolink_jni_dir.len > 0) {
            // Hash autolinking.h + autolinking.cpp (Android-autolinking.cmake embeds ephemeral scratch paths,
            // while codegen_root contents hashed below cover all autolinked CMake/C++ inputs).
            for ([_][]const u8{ "autolinking.h", "autolinking.cpp" }) |f| {
                const p = try fs_util.path.join(gpa, &.{ rp.autolink_jni_dir, f });
                defer gpa.free(p);
                task_cache.hashFileIfPresent(io, &h, f, p);
            }
        }
        if (rp.codegen_root.len > 0) {
            try task_cache.hashDirTreeFiltered(gpa, io, &h, "rn_codegen", rp.codegen_root, &cxx_exts, &cxx_names, &cxx_skip);
        }
    }

    for (extracted_aars, 0..) |ea, ei| {
        if (ea.prefab_dir != null and ei < aar_shas.len) {
            h.updateStr(ea.name);
            h.updateRaw(&aar_shas[ei]);
        }
    }
    return h.finalHex();
}

fn compileLocalModuleOnce(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    toolchains: *iface.ToolchainRegistry,
    app_dir: []const u8,
    jvm_target: []const u8,
    gen_dir: []const u8,
    m_idx: usize,
    mod_name: []const u8,
    mod_kt: []const []const u8,
    mod_java: []const []const u8,
    mod_cls_dir: []const u8,
    mod_cp: []const []const u8,
    build_metrics: ?*metrics.BuildMetrics,
) !?[]u8 {
    if (mod_kt.len > 0) {
        const kc_out = try kotlin_tc.compileKotlin(gpa, io, &toolchains.java, &toolchains.kotlin, .{
            .module_name = mod_name,
            .kt_sources = mod_kt,
            .java_sources = mod_java,
            .output_dir = mod_cls_dir,
            .argfile_path = try fs_util.path.join(a, &.{ gen_dir, try std.fmt.allocPrint(a, "kt_{d}.args", .{m_idx}) }),
            .classpath = mod_cp,
            .jvm_target = jvm_target,
            .cwd = app_dir,
        }, build_metrics);
        defer gpa.free(kc_out.output);
        if (!kc_out.success) {
            return try std.fmt.allocPrint(gpa, "kotlinc failed in {s}:\n{s}", .{ mod_name, kc_out.output });
        }
    }
    if (mod_java.len > 0) {
        var jc_cp_list: std.ArrayList([]const u8) = .empty;
        try jc_cp_list.append(a, mod_cls_dir);
        for (mod_cp) |c| try jc_cp_list.append(a, c);
        const jc_out = try java_tc.compileJava(gpa, io, &toolchains.java, .{
            .source_files = mod_java,
            .output_dir = mod_cls_dir,
            .argfile_path = try fs_util.path.join(a, &.{ gen_dir, try std.fmt.allocPrint(a, "jc_{d}.args", .{m_idx}) }),
            .classpath = jc_cp_list.items,
            .source_compat = "17",
            .target_compat = "17",
            .cwd = app_dir,
        }, build_metrics);
        defer gpa.free(jc_out.output);
        if (!jc_out.success) {
            return try std.fmt.allocPrint(gpa, "javac failed in {s}:\n{s}", .{ mod_name, jc_out.output });
        }
    }
    return null;
}

const IsolatedClasspath = struct {
    classpath: []const []const u8,
    scratch_dir: []const u8,
};

fn buildIsolatedModuleClasspath(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    scratch: *ephemeral.ScratchSpace,
    opts: NativeAndroidBuildOptions,
    cas: ?*cas_mod.CacheStore,
    all_repos: []const model.RepoSpec,
    unified_artifacts: []const resolver_mod.ResolvedArtifact,
    direct_deps: []const model.ExternalDep,
    android_jar: []const u8,
    compile_class_dirs: []const []const u8,
    unified_dep_jars: []const []const u8,
    unified_dep_groups: []const []const u8,
    m_idx: usize,
    build_metrics: ?*metrics.BuildMetrics,
) !?IsolatedClasspath {
    var mismatched_groups = std.StringHashMap(void).init(a);
    for (direct_deps) |d| {
        if (d.is_platform or d.version.len == 0) continue;
        if (std.mem.indexOfAny(u8, d.version, "+[(") != null) continue;
        for (unified_artifacts) |art| {
            if (std.mem.eql(u8, art.coord.group, d.group) and std.mem.eql(u8, art.coord.artifact, d.artifact)) {
                if (!std.mem.eql(u8, art.coord.version, d.version)) {
                    try mismatched_groups.put(d.group, {});
                }
                break;
            }
        }
    }
    if (mismatched_groups.count() == 0) return null;

    var override_roots: std.ArrayList(model.ExternalDep) = .empty;
    for (direct_deps) |d| {
        if (mismatched_groups.contains(d.group)) {
            try override_roots.append(a, d);
        }
    }
    if (override_roots.items.len == 0) return null;

    const iso_tag = try std.fmt.allocPrint(a, "mod-cp-{d}", .{m_idx});
    const iso_root_gpa = try scratch.subDir(iso_tag);
    defer gpa.free(iso_root_gpa);
    const iso_root = try a.dupe(u8, iso_root_gpa);
    const iso_deps_dir = try fs_util.path.join(a, &.{ iso_root, "deps" });
    const iso_aars_dir = try fs_util.path.join(a, &.{ iso_root, "aars" });
    try fs_util.createDirPath(io, iso_deps_dir);
    try fs_util.createDirPath(io, iso_aars_dir);

    var iso_resolver = resolver_mod.Resolver.init(gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = if (opts.storage_mode == .ephemeral) iso_deps_dir else null,
        .max_concurrency = if (opts.max_jobs > 0) opts.max_jobs else 24,
        .android_build_type = opts.build_type,
    });
    defer iso_resolver.deinit();
    if (build_metrics) |m| iso_resolver.setMetrics(m);

    var iso_res = iso_resolver.resolve(override_roots.items, all_repos) catch return null;
    defer iso_res.deinit();

    var iso_aar_inputs: std.ArrayList(aar_mod.AarInput) = .empty;
    var iso_jars: std.ArrayList([]const u8) = .empty;
    for (iso_res.artifacts) |art| {
        // Only swap in artifacts belonging to the mismatched group(s) so transitive
        // older versions of unrelated groups (e.g. androidx.core) never shadow unified deps.
        if (!mismatched_groups.contains(art.coord.group)) continue;
        const is_aar = std.mem.eql(u8, art.ext, "aar") or std.mem.endsWith(u8, art.jar_path, ".aar");
        if (is_aar) {
            const nm = try std.fmt.allocPrint(a, "{s}_{s}", .{ art.coord.group, art.coord.artifact });
            try iso_aar_inputs.append(a, .{ .name = nm, .aar_path = try a.dupe(u8, art.jar_path) });
        } else {
            try iso_jars.append(a, try a.dupe(u8, art.jar_path));
        }
    }

    const iso_extracted = aar_mod.extractAarsParallel(gpa, io, iso_aar_inputs.items, iso_aars_dir, opts.max_jobs, null) catch return null;
    defer aar_mod.freeExtractedAars(gpa, iso_extracted);
    for (iso_extracted) |ea| {
        for (ea.classes_jars) |cj| {
            try iso_jars.append(a, try a.dupe(u8, cj));
        }
    }

    var filtered_dep_jars: std.ArrayList([]const u8) = .empty;
    for (iso_jars.items) |j| try filtered_dep_jars.append(a, j);
    for (unified_dep_jars, 0..) |j, idx| {
        const g = if (idx < unified_dep_groups.len) unified_dep_groups[idx] else "";
        if (!mismatched_groups.contains(g)) {
            try filtered_dep_jars.append(a, j);
        }
    }

    const iso_cp = try buildCompileClasspath(a, android_jar, compile_class_dirs, filtered_dep_jars.items);
    return .{
        .classpath = iso_cp,
        .scratch_dir = iso_root,
    };
}

fn buildCompileClasspath(
    a: Allocator,
    android_jar: []const u8,
    class_dirs: []const []const u8,
    dep_jars: []const []const u8,
) ![]const []const u8 {
    var cp: std.ArrayList([]const u8) = .empty;
    for (class_dirs) |cd| try cp.append(a, cd);
    try cp.append(a, android_jar);
    for (dep_jars) |dj| try cp.append(a, dj);
    return cp.items;
}

fn collectJniLibs(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    jni_dir: []const u8,
    abis_filter: ?[]const []const u8,
    excludes: []const []const u8,
    seen: *std.StringHashMap(void),
    out: *std.ArrayList(apk_packager.NativeLibInput),
) !void {
    if (!fs_util.dirExists(io, jni_dir)) return;
    const so_files = try fs_util.collectFilesSorted(gpa, io, jni_dir, ".so");
    defer fs_util.freeStringList(gpa, so_files);
    for (so_files) |rel| {
        // rel is "<abi>/<libfoo.so>"
        const slash = std.mem.indexOfScalar(u8, rel, '/') orelse continue;
        const abi = rel[0..slash];
        if (!abiAllowed(abis_filter, abi)) continue;
        const arc = try std.fmt.allocPrint(a, "lib/{s}", .{rel});
        if (isExcludedNativeLib(excludes, arc)) continue;
        if (seen.contains(arc)) continue;
        try seen.put(arc, {});
        const full = try fs_util.path.join(a, &.{ jni_dir, rel });
        try out.append(a, .{ .archive_path = arc, .file_path = full });
    }
}

fn isExcludedNativeLib(excludes: []const []const u8, archive_path: []const u8) bool {
    const base = fs_util.path.basename(archive_path);
    for (excludes) |ex| {
        if (std.mem.eql(u8, base, ex) or std.mem.eql(u8, archive_path, ex)) return true;
    }
    return false;
}

fn abiAllowed(abis_filter: ?[]const []const u8, abi: []const u8) bool {
    const allowed = abis_filter orelse return true;
    for (allowed) |cand| {
        if (std.mem.eql(u8, cand, abi)) return true;
    }
    return false;
}

fn abiFromArchivePath(arc: []const u8) []const u8 {
    if (std.mem.startsWith(u8, arc, "lib/")) {
        const rest = arc["lib/".len..];
        if (std.mem.indexOfScalar(u8, rest, '/')) |s| return rest[0..s];
    }
    return "";
}

fn deriveKeytoolPath(a: Allocator, javac_path: []const u8) ![]const u8 {
    if (fs_util.path.dirname(javac_path)) |dir| {
        return fs_util.path.join(a, &.{ dir, "keytool" });
    }
    return "keytool";
}

fn upsertKeyVal(a: Allocator, list: *std.ArrayList(manifest_merger.KeyVal), kv: manifest_merger.KeyVal) !void {
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.key, kv.key)) {
            item.val = kv.val;
            return;
        }
    }
    try list.append(a, kv);
}

fn upsertBuildConfigField(
    a: Allocator,
    list: *std.ArrayList(manifest_merger.BuildConfigField),
    bf: manifest_merger.BuildConfigField,
) !void {
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.name, bf.name)) {
            item.* = bf;
            return;
        }
    }
    try list.append(a, bf);
}

fn expandGradlePathVars(a: Allocator, raw: []const u8, project_dir: []const u8, root_dir: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '$') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (std.mem.startsWith(u8, raw[i..], "${projectDir}")) {
            try out.appendSlice(a, project_dir);
            i += "${projectDir}".len;
        } else if (std.mem.startsWith(u8, raw[i..], "$projectDir")) {
            try out.appendSlice(a, project_dir);
            i += "$projectDir".len;
        } else if (std.mem.startsWith(u8, raw[i..], "${rootDir}")) {
            try out.appendSlice(a, root_dir);
            i += "${rootDir}".len;
        } else if (std.mem.startsWith(u8, raw[i..], "$rootDir")) {
            try out.appendSlice(a, root_dir);
            i += "$rootDir".len;
        } else {
            try out.append(a, raw[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(a);
}
