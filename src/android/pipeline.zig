const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const ephemeral = @import("../ephemeral.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const manifest_mod = @import("../model/manifest.zig");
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
const plugins_mod = @import("plugins.zig");
pub const sqldelight_mod = @import("sqldelight.zig");
pub const ksp = @import("ksp.zig");
pub const react_native = @import("react_native.zig");
pub const dex = @import("dex.zig");
pub const apk_packager = @import("apk_packager.zig");
pub const bundle_mod = @import("bundle.zig");
pub const crashlytics = @import("crashlytics.zig");
const signing = @import("signing.zig");
const variant_mod = @import("variant.zig");
const mockable = @import("mockable.zig");
const baseline = @import("baseline.zig");
const databinding = @import("databinding.zig");
const progress = @import("../progress.zig");
const jar_abi = @import("../toolchain/abi.zig");
const codegen = @import("codegen.zig");
const apt = @import("apt.zig");
const hilt = @import("hilt.zig");
const device_test = @import("device_test.zig");
const lint_mod = @import("lint.zig");
pub const task_cache = @import("task_cache.zig");
const jar_writer = @import("../toolchain/jar_writer.zig");

pub const LocalLibraryModule = manifest_merger.LocalLibraryModule;

pub const NativeAndroidBuildOptions = struct {
    storage_mode: ephemeral.StorageMode = .persistent_cas,
    /// Where task results are kept (the project's build folder). Falls back to the dependency cache.
    app_cas: ?*cas_mod.CacheStore = null,
    build_type: []const u8 = "debug",
    /// One product flavor per dimension.
    flavors: []const []const u8 = &.{},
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
    /// `adb install` the APK once it is signed.
    install: bool = false,
    /// Compile and run `src/test` on the JVM instead of packaging an APK.
    unit_test: bool = false,
    /// `--tests` patterns.
    test_filters: []const []const u8 = &.{},
    /// Run `src/androidTest` on the connected device.
    device_test: bool = false,
    /// Compile, then run the SDK's `lint` instead of packaging.
    lint: bool = false,
    /// Reuse a warm idle-timeout Kotlin compiler worker JVM when `storage_mode == .persistent_cas`.
    use_kotlin_worker: bool = false,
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

fn processorDeps(a: Allocator, p: *const model.ProjectConfig, scope: model.DepScope) ![]const model.ExternalDep {
    var out: std.ArrayList(model.ExternalDep) = .empty;
    for (p.dependencies.items) |d| {
        if (d.scope == scope and d.target == .external) try out.append(a, d.target.external);
    }
    return out.items;
}

fn processorProjectPaths(a: Allocator, p: *const model.ProjectConfig, scope: model.DepScope) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (p.dependencies.items) |d| {
        if (d.scope == scope and d.target == .project) try out.append(a, d.target.project);
    }
    return out.items;
}

fn resolveProcessorProjectJars(
    a: Allocator,
    mod_jar_by_path: *const std.StringHashMap([]const u8),
    paths: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (paths) |pp| {
        if (mod_jar_by_path.get(pp)) |jp| try appendUniqueStr(a, &out, jp);
    }
    return out.items;
}

/// The jars of `roots` and everything they pull in.
fn resolveJars(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    cas: ?*cas_mod.CacheStore,
    opts: NativeAndroidBuildOptions,
    roots: []const model.ExternalDep,
    repos: []const model.RepoSpec,
    eph_dir: ?[]const u8,
    build_metrics: ?*metrics.BuildMetrics,
) ![]const []const u8 {
    if (roots.len == 0) return &.{};
    if (eph_dir) |d| try fs_util.createDirPath(io, d);
    var client = resolver_mod.Resolver.init(gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = eph_dir,
        .max_concurrency = 8,
    });
    defer client.deinit();
    if (build_metrics) |m| client.setMetrics(m);
    var resolved = try client.resolve(roots, repos);
    defer resolved.deinit();
    var jars: std.ArrayList([]const u8) = .empty;
    for (resolved.artifacts) |art| {
        if (std.mem.endsWith(u8, art.jar_path, ".jar")) try appendUniqueStr(a, &jars, try a.dupe(u8, art.jar_path));
    }
    return jars.items;
}

/// How a module's compile runs: annotation processors, their options, and Kotlin compiler plugins.
const Processing = struct {
    path: []const []const u8 = &.{},
    /// kapt already processed the module.
    off: bool = false,
    args: []const manifest_merger.KeyVal = &.{},
    plugin_jars: []const []const u8 = &.{},
    plugin_options: []const []const u8 = &.{},
    opt_in: []const []const u8 = &.{},
    free_compiler_args: []const []const u8 = &.{},
    language_version: ?[]const u8 = null,
    api_version: ?[]const u8 = null,
    all_warnings_as_errors: bool = false,
    explicit_api_mode: ?[]const u8 = null,
};

fn expandArgs(a: Allocator, args: []const model.KeyValPair, project_dir: []const u8, root_dir: []const u8) ![]const manifest_merger.KeyVal {
    const out = try a.alloc(manifest_merger.KeyVal, args.len);
    for (args, out) |kv, *slot| slot.* = .{ .key = kv.key, .val = try expandGradlePathVars(a, kv.val, project_dir, root_dir) };
    return out;
}

/// Arguments such as `room.schemaLocation` name folders of this checkout; the key must be the
/// same in every checkout, or a shared cache never hits.
fn hashArgs(a: Allocator, h: *hash.Hasher, args: []const manifest_merger.KeyVal, root_dir: []const u8) !void {
    for (args) |kv| {
        h.updateStr(kv.key);
        h.updateStr(try std.mem.replaceOwned(u8, a, kv.val, root_dir, "$rootDir"));
    }
}

/// The library modules to build, dependencies first: every Android library, plus the plain
/// Java and Kotlin modules something depends on.
fn libraryProjects(a: Allocator, ws: *const model.WorkspaceConfig, app: *const model.ProjectConfig, v: variant_mod.Variant) ![]const *const model.ProjectConfig {
    var out: std.ArrayList(*const model.ProjectConfig) = .empty;
    var seen: std.StringHashMap(void) = .init(a);
    try visitProject(a, ws, app, app, v, &seen, &out);
    for (ws.projects.items) |*p| {
        if (p.hasPlugin(.android_lib)) try visitProject(a, ws, p, app, v, &seen, &out);
    }
    return out.items;
}

/// The variant of a library module that goes into `v`; a plain Java or Kotlin module has none.
fn libraryVariant(a: Allocator, p: *const model.ProjectConfig, app: *const model.ProjectConfig, v: variant_mod.Variant) !variant_mod.Variant {
    if (!p.hasPlugin(.android_lib)) return v;
    return variant_mod.resolve(a, p.android, try variant_mod.forLibrary(a, p.android, app.android, v));
}

/// `src/main/<sub>` and the same under each of the variant's source sets that has it.
fn sourceSetDirs(a: Allocator, io: Io, module_dir: []const u8, source_sets: []const []const u8, sub: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, try fs_util.path.join(a, &.{ module_dir, "src", "main", sub }));
    for (source_sets) |set| {
        const dir = try fs_util.path.join(a, &.{ module_dir, "src", set, sub });
        if (fs_util.dirExists(io, dir)) try out.append(a, dir);
    }
    return out.items;
}

fn buildConfigFields(a: Allocator, entries: []const model.BuildConfigEntry) ![]const manifest_merger.BuildConfigField {
    const out = try a.alloc(manifest_merger.BuildConfigField, entries.len);
    for (entries, out) |e, *slot| slot.* = .{ .type_name = e.type_name, .name = e.name, .value_expr = e.value_expr };
    return out;
}

fn visitNormalProject(
    a: Allocator,
    ws: *const model.WorkspaceConfig,
    p: *const model.ProjectConfig,
    v: variant_mod.Variant,
    seen: *std.StringHashMap(void),
) !void {
    if ((try seen.getOrPut(p.path)).found_existing) return;
    for (p.dependencies.items) |d| {
        if (d.target != .project or d.scope.isTest() or d.scope == .baseline_profile or d.scope == .ksp or d.scope == .kapt or d.scope == .annotation_processor or !wantsDep(v, d)) continue;
        for (ws.projects.items) |*dep| {
            if (std.mem.eql(u8, dep.path, d.target.project)) try visitNormalProject(a, ws, dep, v, seen);
        }
    }
}

fn visitProject(
    a: Allocator,
    ws: *const model.WorkspaceConfig,
    p: *const model.ProjectConfig,
    app: *const model.ProjectConfig,
    v: variant_mod.Variant,
    seen: *std.StringHashMap(void),
    out: *std.ArrayList(*const model.ProjectConfig),
) !void {
    if ((try seen.getOrPut(p.path)).found_existing) return;
    for (p.dependencies.items) |d| {
        if (d.target != .project or d.scope.isTest() or d.scope == .baseline_profile or !wantsDep(v, d)) continue;
        for (ws.projects.items) |*dep| {
            if (std.mem.eql(u8, dep.path, d.target.project)) try visitProject(a, ws, dep, app, v, seen, out);
        }
    }
    if (p != app and !p.hasPlugin(.android_app) and !p.hasPlugin(.android_test)) try out.append(a, p);
}

pub const KaptJob = struct {
    module_name: []const u8,
    plugin_jars: []const []const u8,
    processors: []const []const u8,
    classpath: []const []const u8,
    jvm_target: []const u8,
    work_dir: []const u8,
    cwd: []const u8,
    args: []const manifest_merger.KeyVal = &.{},
};

/// Runs the processors over the module's sources and adds what they generate to `kt` and `java`.
pub fn runKapt(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    toolchains: *iface.ToolchainRegistry,
    job: KaptJob,
    kt: *std.ArrayList([]const u8),
    java: *std.ArrayList([]const u8),
    build_metrics: ?*metrics.BuildMetrics,
) !?[]const u8 {
    var dirs: [5][]const u8 = undefined;
    for ([_][]const u8{ "sources", "classes", "stubs", "kotlin", "out" }, 0..) |name, i| {
        dirs[i] = try fs_util.path.join(a, &.{ job.work_dir, name });
        try fs_util.createDirPath(io, dirs[i]);
    }
    const prefix = "plugin:org.jetbrains.kotlin.kapt3:";
    var ap_options: std.ArrayList([2][]const u8) = .empty;
    try ap_options.append(a, .{ "kapt.kotlin.generated", dirs[3] });
    for (job.args) |kv| try ap_options.append(a, .{ kv.key, kv.val });
    var options: std.ArrayList([]const u8) = .empty;
    try options.append(a, prefix ++ "aptMode=stubsAndApt");
    try options.append(a, try std.fmt.allocPrint(a, prefix ++ "sources={s}", .{dirs[0]}));
    try options.append(a, try std.fmt.allocPrint(a, prefix ++ "classes={s}", .{dirs[1]}));
    try options.append(a, try std.fmt.allocPrint(a, prefix ++ "stubs={s}", .{dirs[2]}));
    try options.append(a, try std.fmt.allocPrint(a, prefix ++ "apoptions={s}", .{try apt.encodeOptions(a, ap_options.items)}));
    for (job.processors) |jar| try options.append(a, try std.fmt.allocPrint(a, prefix ++ "apclasspath={s}", .{jar}));

    const res = try kotlin_tc.compileKotlin(gpa, io, &toolchains.java, &toolchains.kotlin, .{
        .module_name = job.module_name,
        .kt_sources = kt.items,
        .java_sources = java.items,
        .output_dir = dirs[4],
        .argfile_path = try fs_util.path.join(a, &.{ job.work_dir, "kapt.args" }),
        .classpath = job.classpath,
        .jvm_target = job.jvm_target,
        .plugin_jars = job.plugin_jars,
        .plugin_options = options.items,
        .cwd = job.cwd,
    }, build_metrics);
    defer gpa.free(res.output);
    if (!res.success) return try a.dupe(u8, res.output);
    try collectKtAndJava(a, gpa, io, dirs[0], kt, java);
    try collectKtAndJava(a, gpa, io, dirs[3], kt, java);
    return null;
}

/// Runs KSP and adds what it generates to `kt` and `java`. Returns the processor output on failure.
fn runKsp(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    toolchains: *iface.ToolchainRegistry,
    opts: NativeAndroidBuildOptions,
    cas: ?*cas_mod.CacheStore,
    scratch: *ephemeral.ScratchSpace,
    repos: []const model.RepoSpec,
    job: *ksp.KspJob,
    classpath: []const []const u8,
    kt: *std.ArrayList([]const u8),
    java: *std.ArrayList([]const u8),
    resources_out: *?[]const u8,
    build_metrics: ?*metrics.BuildMetrics,
) !?[]const u8 {
    progress.detail("running KSP", .{});
    const work = try scratch.subDir("ksp");
    defer gpa.free(work);
    const deps = try scratch.subDir("ksp-deps");
    defer gpa.free(deps);
    var res = try ksp.runKspJob(gpa, io, job, .{
        .java_path = toolchains.java.java_path,
        .compile_classpath = classpath,
        .storage_mode = opts.storage_mode,
        .cas = cas,
        .local_m2_dir = opts.local_m2_dir,
        .scratch_dir = work,
        .deps_scratch_dir = deps,
        .offline = opts.offline,
        .extra_repos = repos,
        .max_jobs = opts.max_jobs,
    }, build_metrics);
    defer res.deinit();
    if (!res.success) return try a.dupe(u8, res.output);
    try collectKtAndJava(a, gpa, io, try a.dupe(u8, res.kotlin_out_dir), kt, java);
    try collectKtAndJava(a, gpa, io, try a.dupe(u8, res.java_out_dir), kt, java);
    resources_out.* = try a.dupe(u8, res.res_out_dir);
    return null;
}

/// Generated resources join the compiled classes, so they are cached and packaged with them.
fn copyTree(a: Allocator, gpa: Allocator, io: Io, from: []const u8, to: []const u8) !void {
    const rels = try fs_util.collectFilesSorted(gpa, io, from, null);
    defer fs_util.freeStringList(gpa, rels);
    for (rels) |rel| {
        try fs_util.copyFileCreatingParents(io, try fs_util.path.join(a, &.{ from, rel }), try fs_util.path.join(a, &.{ to, rel }));
    }
}

/// `src/test`, `src/testDebug`, `src/testFree`...
fn testSourceDirs(a: Allocator, app_dir: []const u8, prefix: []const u8, source_sets: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (0..source_sets.len + 1) |i| {
        var set: []const u8 = prefix;
        if (i > 0) {
            const upper = try a.dupe(u8, source_sets[i - 1]);
            upper[0] = std.ascii.toUpper(upper[0]);
            set = try std.mem.concat(a, u8, &.{ prefix, upper });
        }
        for ([_][]const u8{ "java", "kotlin" }) |lang| try out.append(a, try fs_util.path.join(a, &.{ app_dir, "src", set, lang }));
    }
    return out.items;
}

const Sources = struct {
    name: []const u8,
    kt: []const []const u8,
    java: []const []const u8,
    out_dir: []const u8,
    classpath: []const []const u8,
    /// Where `internal` declarations come from.
    friends: []const []const u8,
    jvm_target: []const u8,
    work_dir: []const u8,
    cwd: []const u8,
    plugin_jars: []const []const u8 = &.{},
    plugin_options: []const []const u8 = &.{},
};

/// Kotlin, then Java. Returns the compiler output on failure.
fn compileSources(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    toolchains: *iface.ToolchainRegistry,
    s: Sources,
    opts: NativeAndroidBuildOptions,
    kotlin_version: []const u8,
    kotlin_eph_dir: ?[]const u8,
    exact_kotlin: bool,
    cas: ?*cas_mod.CacheStore,
    build_metrics: ?*metrics.BuildMetrics,
) !?[]const u8 {
    if (s.kt.len > 0) {
        try toolchains.ensureKotlin(.{
            .kotlinc_override = opts.kotlinc_override,
            .kotlin_version = kotlin_version,
            .offline = opts.offline,
            .ephemeral_dir = kotlin_eph_dir,
            .require_exact_version = exact_kotlin,
        }, if (opts.storage_mode == .persistent_cas) cas else null);
        const res = try kotlin_tc.compileKotlin(gpa, io, &toolchains.java, &toolchains.kotlin, .{
            .module_name = s.name,
            .kt_sources = s.kt,
            .java_sources = s.java,
            .output_dir = s.out_dir,
            .argfile_path = try fs_util.path.join(a, &.{ s.work_dir, "test_kt.args" }),
            .classpath = s.classpath,
            .friend_paths = s.friends,
            .plugin_jars = s.plugin_jars,
            .plugin_options = s.plugin_options,
            .jvm_target = s.jvm_target,
            .cwd = s.cwd,
        }, build_metrics);
        defer gpa.free(res.output);
        if (!res.success) return try a.dupe(u8, res.output);
    }
    if (s.java.len > 0) {
        const res = try java_tc.compileJava(gpa, io, &toolchains.java, .{
            .source_files = s.java,
            .output_dir = s.out_dir,
            .argfile_path = try fs_util.path.join(a, &.{ s.work_dir, "test_java.args" }),
            .classpath = try std.mem.concat(a, []const u8, &.{ &.{s.out_dir}, s.classpath }),
            .source_compat = "17",
            .target_compat = "17",
            .cwd = s.cwd,
        }, build_metrics);
        defer gpa.free(res.output);
        if (!res.success) return try a.dupe(u8, res.output);
    }
    return null;
}

fn wantsDep(v: variant_mod.Variant, d: model.DependencyDecl) bool {
    if (d.variant) |q| return v.matches(q);
    return switch (d.scope) {
        .debug_implementation => v.matches("debug"),
        .release_implementation => v.matches("release"),
        else => true,
    };
}

fn appSourceDirsWithOverrides(a: Allocator, app_dir: []const u8, source_sets: []const []const u8, overrides: []const model.SourceSetOverride) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (0..source_sets.len + 1) |i| {
        const set = if (i == 0) "main" else source_sets[i - 1];
        for ([_][]const u8{ "java", "kotlin" }) |lang| try out.append(a, try fs_util.path.join(a, &.{ app_dir, "src", set, lang }));
        for (overrides) |ov| {
            if (!std.mem.eql(u8, ov.name, set)) continue;
            for (ov.java_dirs) |d| try out.append(a, try fs_util.resolvePath(a, app_dir, d));
            for (ov.kotlin_dirs) |d| try out.append(a, try fs_util.resolvePath(a, app_dir, d));
        }
    }
    return out.items;
}

fn appSourceDirs(a: Allocator, app_dir: []const u8, source_sets: []const []const u8) ![]const []const u8 {
    return appSourceDirsWithOverrides(a, app_dir, source_sets, &.{});
}

/// Gradle's layout: `apk/free/debug/app-free-debug.apk`, `bundle/freeDebug/app-free-debug.aab`.
fn defaultOutputPath(gpa: Allocator, a: Allocator, app_dir: []const u8, opts: NativeAndroidBuildOptions) ![]u8 {
    const ref: variant_mod.Ref = .{ .flavors = opts.flavors, .build_type = opts.build_type };
    var dashed: std.ArrayList(u8) = .empty;
    for (opts.flavors) |f| try dashed.print(a, "{s}-", .{f});
    try dashed.appendSlice(a, opts.build_type);
    const flavor = if (opts.flavors.len == 0) "" else try (variant_mod.Ref{ .flavors = opts.flavors[0 .. opts.flavors.len - 1], .build_type = opts.flavors[opts.flavors.len - 1] }).name(a);
    const dir = if (opts.bundle)
        try fs_util.path.join(a, &.{ "bundle", try ref.name(a) })
    else
        try fs_util.path.join(a, &.{ "apk", flavor, opts.build_type });
    return std.fmt.allocPrint(gpa, "{s}/build/outputs/{s}/app-{s}.{s}", .{ app_dir, dir, dashed.items, if (opts.bundle) "aab" else "apk" });
}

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

    const v = try variant_mod.resolve(a, app.android, .{ .flavors = opts.flavors, .build_type = opts.build_type });

    const t_all = Io.Clock.awake.now(io);
    if (!opts.quiet) {
        progress.note("[eldrag] Native Android ({s}, zero Gradle)", .{opts.storage_mode.label()});
        if (opts.verbose) progress.note("[eldrag] Scratch root  : {s}", .{scratch.root_dir});
    }

    // --keystore wins; otherwise the build type's `signingConfigs` entry, as Gradle would.
    // Read before building, so a release whose key is unreadable fails at once.
    var keystore_path = opts.keystore_path;
    var key_alias = opts.key_alias;
    var ks_pass_spec = opts.ks_pass_spec;
    var key_pass_spec = opts.key_pass_spec;
    var sign_enable_v1: ?bool = null;
    var sign_enable_v2: ?bool = null;
    var sign_enable_v3: ?bool = null;
    var sign_enable_v4: ?bool = null;
    var signer_env: ?std.process.Environ.Map = null;
    defer if (signer_env) |*m| m.deinit();
    if (keystore_path == null) {
        const release = !v.debuggable;
        const wanted = v.signing;
        var missing: ?[]const u8 = null;
        var declared = false;
        for (app.android.signing_configs) |cfg| {
            if (wanted == null or !std.mem.eql(u8, cfg.name, wanted.?)) continue;
            declared = true;
            switch (try signing.resolve(a, .{ .io = io, .env = env_map, .cli_props = &ws.cli_properties, .root_dir = ws.root_dir, .module_dir = app.dir }, cfg)) {
                .ok => |r| {
                    missing = null;
                    keystore_path = r.keystore;
                    key_alias = r.key_alias;
                    sign_enable_v1 = cfg.enable_v1;
                    sign_enable_v2 = cfg.enable_v2;
                    sign_enable_v3 = cfg.enable_v3;
                    sign_enable_v4 = cfg.enable_v4;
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
                    if (!opts.quiet) progress.note("[eldrag] Signing with signingConfigs.{s} ({s})", .{ cfg.name, fs_util.path.basename(r.keystore) });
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
                progress.note("[eldrag] warning: signingConfigs.{s}: cannot read {s}", .{ name, what });
            }
        }
        try stdout.flush();
    }

    progress.step("Finding the Android SDK");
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
    const min_sdk: u32 = parseU32Or(v.min_sdk, 24);
    const target_sdk: u32 = parseU32Or(v.target_sdk, sdk.compile_sdk);
    const version_code: u32 = v.version_code orelse 1;
    const version_name: []const u8 = v.version_name orelse "1.0";
    const is_debug = v.debuggable;
    const application_id = v.application_id orelse base_application_id;

    var enable_r8 = opts.minify_enabled orelse v.minify;
    const enable_shrink_resources = opts.shrink_resources orelse v.shrink_resources;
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

    const task_cas: ?*cas_mod.CacheStore = if (opts.storage_mode == .persistent_cas) (opts.app_cas orelse cas) else null;

    const defer_rn_bundle = !opts.unit_test and !opts.lint;
    if (ws.rn_root_dir != null) progress.step("Preparing React Native");
    var rn_prep_opt: ?react_native.PreparedRnProject = if (ws.rn_root_dir) |rn_root|
        try react_native.prepareRnProjectWithOptions(gpa, io, rn_root, app, scratch.root_dir, v.base_type, env_map, task_cas, build_metrics, defer_rn_bundle)
    else
        null;
    defer if (rn_prep_opt) |*rp| rp.deinit();

    // Overlap `:rn:bundleJs` + `:rn:hermesCompile` with `:app:resolveDeps` + `:app:extractAars`.
    const RnBundleBg = struct {
        gpa: Allocator,
        io: Io,
        spec: react_native.RnBundleSpec,
        task_cas: ?*cas_mod.CacheStore,
        build_metrics: ?*metrics.BuildMetrics,
        has_res: bool = false,
        err_msg: ?[]const u8 = null,

        fn run(ctx: *@This()) void {
            ctx.has_res = react_native.runRnBundle(ctx.gpa, ctx.io, ctx.spec, ctx.task_cas, ctx.build_metrics) catch |err| {
                ctx.err_msg = @errorName(err);
                return;
            };
        }
    };
    var rn_bundle_bg: RnBundleBg = undefined;
    var rn_bundle_thread: ?std.Thread = null;
    defer if (rn_bundle_thread) |t| t.join();
    if (rn_prep_opt) |rp| {
        if (rp.pending_bundle) |bspec| {
            rn_bundle_bg = .{
                .gpa = gpa,
                .io = io,
                .spec = bspec,
                .task_cas = task_cas,
                .build_metrics = build_metrics,
            };
            rn_bundle_thread = try std.Thread.spawn(.{}, RnBundleBg.run, .{&rn_bundle_bg});
        }
    }
    var rn_bundle_assets_joined: ?[]const u8 = null;
    var rn_bundle_res_joined: ?[]const u8 = null;

    // 2. Gather local library modules from workspace + extra_modules + RN autolinked modules
    var local_mods: std.ArrayList(LocalLibraryModule) = .empty;
    const aidl_bin = try fs_util.path.join(a, &.{ sdk.build_tools_dir, "aidl" });
    const framework_aidl = try fs_util.path.join(a, &.{ fs_util.path.dirname(sdk.android_jar) orelse "", "framework.aidl" });
    var aidl_includes: std.ArrayList([]const u8) = .empty;
    for (ws.projects.items) |*p| {
        if (p.isAndroid() and p.android.aidl_enabled) try aidl_includes.append(a, try fs_util.path.join(a, &.{ p.dir, "src", "main", "aidl" }));
    }
    // Mark projects reachable via normal (non-processor) deps so processor-only modules stay off the app DEX/classpath.
    var normal_reachable = std.StringHashMap(void).init(a);
    try visitNormalProject(a, ws, app, v, &normal_reachable);
    for (try libraryProjects(a, ws, app, v)) |p| {
        const is_proc_only = !normal_reachable.contains(p.path);
        const android_lib = p.hasPlugin(.android_lib);
        const mf = try fs_util.path.join(a, &.{ p.dir, "src", "main", "AndroidManifest.xml" });
        const ns = if (!android_lib) "" else blk: {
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
        const lv = libraryVariant(a, p, app, v) catch |err| switch (err) {
            error.NoMatchingLibraryFlavor => return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "{s} has no flavor that matches the app's {s} variant; add missingDimensionStrategy or matchingFallbacks", .{ p.path, v.name }) },
            else => return err,
        };
        var mod_pg_files: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "consumer-rules.pro", "proguard-rules.pro" }) |pg_name| {
            const pg_p = try fs_util.path.join(a, &.{ p.dir, pg_name });
            if (fs_util.fileExists(io, pg_p)) try mod_pg_files.append(a, pg_p);
        }
        for (lv.consumer_proguard_files) |cpf| {
            const pg_p = try fs_util.resolvePath(a, p.dir, cpf);
            if (fs_util.fileExists(io, pg_p)) try appendUniqueStr(a, &mod_pg_files, pg_p);
        }
        const sets: []const []const u8 = if (android_lib) lv.source_sets else &.{};
        var mod_direct_deps: std.ArrayList(model.ExternalDep) = .empty;
        for (p.dependencies.items) |d| {
            if (d.scope.isTest() or d.scope == .baseline_profile or d.scope == .kapt or d.scope == .annotation_processor or d.scope == .core_library_desugaring or !wantsDep(lv, d)) continue;
            switch (d.target) {
                .external => |ed| try mod_direct_deps.append(a, ed),
                else => {},
            }
        }
        var mod_src_dirs: std.ArrayList([]const u8) = .empty;
        try mod_src_dirs.appendSlice(a, try sourceSetDirs(a, io, p.dir, sets, "java"));
        try mod_src_dirs.appendSlice(a, try sourceSetDirs(a, io, p.dir, sets, "kotlin"));
        if (p.hasPlugin(.kotlin_multiplatform) or p.kotlin.is_multiplatform) {
            for ([_][]const u8{ "commonMain", "androidMain", "jvmMain" }) |kmp_set| {
                for ([_][]const u8{ "java", "kotlin" }) |lang| {
                    const kd = try fs_util.path.join(a, &.{ p.dir, "src", kmp_set, lang });
                    if (fs_util.dirExists(io, kd)) try mod_src_dirs.append(a, kd);
                }
            }
        }
        var mod_res_list: std.ArrayList([]const u8) = .empty;
        try mod_res_list.appendSlice(a, try sourceSetDirs(a, io, p.dir, sets, "res"));
        var mod_assets_list: std.ArrayList([]const u8) = .empty;
        try mod_assets_list.appendSlice(a, try sourceSetDirs(a, io, p.dir, sets, "assets"));
        var mod_jni_list: std.ArrayList([]const u8) = .empty;
        try mod_jni_list.appendSlice(a, try sourceSetDirs(a, io, p.dir, sets, "jniLibs"));
        var mod_aidl_list: std.ArrayList([]const u8) = .empty;
        try mod_aidl_list.appendSlice(a, try sourceSetDirs(a, io, p.dir, sets, "aidl"));
        var mod_mf_eff = mf;
        for (p.android.source_sets) |sso| {
            var match_set = std.mem.eql(u8, sso.name, "main");
            for (sets) |sn| if (std.mem.eql(u8, sso.name, sn)) {
                match_set = true;
            };
            if (!match_set) continue;
            for (sso.java_dirs) |d| {
                const full = try fs_util.resolvePath(a, p.dir, d);
                if (fs_util.dirExists(io, full)) try mod_src_dirs.append(a, full);
            }
            for (sso.kotlin_dirs) |d| {
                const full = try fs_util.resolvePath(a, p.dir, d);
                if (fs_util.dirExists(io, full)) try mod_src_dirs.append(a, full);
            }
            for (sso.res_dirs) |d| {
                const full = try fs_util.resolvePath(a, p.dir, d);
                if (fs_util.dirExists(io, full)) try mod_res_list.append(a, full);
            }
            for (sso.assets_dirs) |d| {
                const full = try fs_util.resolvePath(a, p.dir, d);
                if (fs_util.dirExists(io, full)) try mod_assets_list.append(a, full);
            }
            for (sso.jni_libs_dirs) |d| {
                const full = try fs_util.resolvePath(a, p.dir, d);
                if (fs_util.dirExists(io, full)) try mod_jni_list.append(a, full);
            }
            for (sso.aidl_dirs) |d| {
                const full = try fs_util.resolvePath(a, p.dir, d);
                if (fs_util.dirExists(io, full)) try mod_aidl_list.append(a, full);
            }
            if (sso.manifest_file) |smf| mod_mf_eff = try fs_util.resolvePath(a, p.dir, smf);
        }
        if (android_lib and lv.res_values.len > 0) {
            const rv_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "resValues", p.name });
            if (try resources.writeGradleResValuesXml(gpa, io, rv_dir, lv.res_values)) {
                try mod_res_list.append(a, rv_dir);
            }
        }
        const mod_res_dirs = mod_res_list.items;
        var mod_manifests: std.ArrayList([]const u8) = .empty;
        for (sets) |set| {
            const set_mf = try fs_util.path.join(a, &.{ p.dir, "src", set, "AndroidManifest.xml" });
            if (fs_util.fileExists(io, set_mf)) try mod_manifests.append(a, set_mf);
        }
        if (p.android.aidl_enabled) {
            const out = try fs_util.path.join(a, &.{ scratch.root_dir, "aidl", p.name });
            if (try codegen.compileAidl(a, gpa, io, aidl_bin, framework_aidl, mod_aidl_list.items, aidl_includes.items, out)) |err| {
                return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "aidl failed:\n{s}", .{err}) };
            }
            try mod_src_dirs.append(a, out);
        }
        if (p.android.view_binding_enabled) {
            const out = try fs_util.path.join(a, &.{ scratch.root_dir, "viewbinding", p.name });
            try codegen.generateViewBindings(a, gpa, io, ns, mod_res_dirs, out);
            try mod_src_dirs.append(a, out);
        }
        if (p.hasPlugin(.nav_safeargs)) {
            const out = try fs_util.path.join(a, &.{ scratch.root_dir, "safeargs", p.name });
            if ((try plugins_mod.generateSafeArgs(a, gpa, io, ns, mod_res_dirs, out)) > 0) {
                try mod_src_dirs.append(a, out);
            }
        }
        try local_mods.append(a, .{
            .name = p.name,
            .namespace = ns,
            .manifest_path = if (android_lib and fs_util.fileExists(io, mod_mf_eff)) mod_mf_eff else null,
            .src_dirs = mod_src_dirs.items,
            .extra_manifests = mod_manifests.items,
            .res_dirs = mod_res_dirs,
            .assets_dirs = mod_assets_list.items,
            .jni_libs_dirs = mod_jni_list.items,
            .has_build_config = android_lib and p.android.build_config_enabled,
            .build_config_fields = try buildConfigFields(a, lv.build_config_fields),
            .proguard_files = mod_pg_files.items,
            .direct_deps = mod_direct_deps.items,
            .processors = try processorDeps(a, p, .annotation_processor),
            .kapt_processors = try processorDeps(a, p, .kapt),
            .ksp_processors = try processorDeps(a, p, .ksp),
            .processor_project_paths = try processorProjectPaths(a, p, .annotation_processor),
            .kapt_project_paths = try processorProjectPaths(a, p, .kapt),
            .ksp_project_paths = try processorProjectPaths(a, p, .ksp),
            .is_processor_only = is_proc_only,
            .project_path = p.path,
            .processor_args = try expandArgs(a, p.android.ksp_args, p.dir, ws.root_dir),
            .kotlin_plugins = try kotlin_tc.compilerPlugins(a, p),
            .sqldelight_version = p.android.sqldelight_version,
            .sqldelight_databases = p.android.sqldelight_databases,
            .kotlin_jvm_target = p.kotlin.jvm_target,
            .kotlin_opt_in = p.kotlin.opt_in,
            .kotlin_free_compiler_args = p.kotlin.free_compiler_args,
            .kotlin_language_version = p.kotlin.language_version,
            .kotlin_api_version = p.kotlin.api_version,
            .kotlin_all_warnings_as_errors = p.kotlin.all_warnings_as_errors,
            .kotlin_explicit_api_mode = p.kotlin.explicit_api_mode,
            .dir = p.dir,
            .hilt = p.hasPlugin(.hilt),
            .data_binding = android_lib and p.android.data_binding_enabled,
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
    var desugar_deps: std.ArrayList(model.ExternalDep) = .empty;
    var local_dep_files: std.ArrayList([]const u8) = .empty;
    var desugaring_enabled = app.android.core_library_desugaring_enabled;
    var all_repos: std.ArrayList(model.RepoSpec) = .empty;
    var has_kotlin_code = app.hasKotlin() or app.android.compose_enabled or app.hasPlugin(.sqldelight) or app.android.sqldelight_databases.len > 0 or (rn_prep_opt != null);

    for (ws.projects.items) |p| {
        if (p.android.core_library_desugaring_enabled) desugaring_enabled = true;
        for (p.repositories.items) |r| try appendUniqueRepo(a, &all_repos, r);
        if (p.hasPlugin(.android_test)) continue;
        // A library the app does not use may have no matching variant; the module loop above reports one it does.
        const pv = libraryVariant(a, &p, app, v) catch v;
        for (p.dependencies.items) |d| {
            const for_unit_test = opts.unit_test and std.mem.eql(u8, p.path, app.path) and
                (d.scope == .test_implementation or d.scope == .test_compile_only or d.scope == .test_runtime_only);
            // ponytail: test libraries go into the app under test, so the test APK holds only test classes.
            // Resolve them separately if one ever upgrades a library the app uses.
            const for_device_test = opts.device_test and std.mem.eql(u8, p.path, app.path) and d.scope == .android_test_implementation;
            if ((d.scope.isTest() and !for_unit_test and !for_device_test) or d.scope == .baseline_profile) continue;
            if (!wantsDep(pv, d)) continue;
            if (d.scope == .kapt or d.scope == .annotation_processor or d.scope == .lint_checks or d.scope == .lint_publish) continue;
            if (d.scope == .core_library_desugaring) {
                switch (d.target) {
                    .external => |ext| try desugar_deps.append(a, ext),
                    else => {},
                }
                continue;
            }
            if (d.scope == .ksp) {
                if (std.mem.eql(u8, p.path, app.path)) {
                    switch (d.target) {
                        .external => |ext| try app_ksp_deps.append(a, ext),
                        else => {},
                    }
                }
                continue;
            }
            switch (d.target) {
                .external => |ext| {
                    var found_flat: std.ArrayList([]const u8) = .empty;
                    try manifest_mod.collectLocalDepFiles(a, gpa, io, p.dir, d.target, p.repositories.items, &found_flat);
                    if (found_flat.items.len > 0) {
                        for (found_flat.items) |fp_item| try appendUniqueStr(a, &local_dep_files, fp_item);
                    } else {
                        try all_deps.append(a, ext);
                    }
                },
                .local_file, .local_file_tree => {
                    var found_local: std.ArrayList([]const u8) = .empty;
                    try manifest_mod.collectLocalDepFiles(a, gpa, io, p.dir, d.target, p.repositories.items, &found_local);
                    for (found_local.items) |fp_item| try appendUniqueStr(a, &local_dep_files, fp_item);
                },
                .project => {},
            }
        }
        if (p.hasKotlin() or p.android.compose_enabled or p.hasPlugin(.sqldelight) or p.android.sqldelight_databases.len > 0) has_kotlin_code = true;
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

    var any_data_binding = app.android.data_binding_enabled;
    for (local_mods.items) |lm| if (lm.data_binding) {
        any_data_binding = true;
    };
    if (any_data_binding) try all_deps.appendSlice(a, &databinding.runtime);

    const effective_kotlin_ver = if (app.kotlin.version) |kv| kv else if (rn_prep_opt) |rp| rp.kotlin_version else app.kotlinVersion();
    for (ws.projects.items) |p| {
        if (!p.isAndroid() or !p.android.view_binding_enabled) continue;
        try all_deps.append(a, .{ .group = "androidx.databinding", .artifact = "viewbinding", .version = "8.7.3", .ext = "aar" });
        break;
    }

    const app_plugins = try kotlin_tc.compilerPlugins(a, app);
    var uses_plugins = app_plugins.artifacts.len > 0;
    for (local_mods.items) |lm| {
        if (lm.kotlin_plugins.artifacts.len > 0) uses_plugins = true;
    }
    var uses_kapt = app.hasKotlin() and (try processorDeps(a, app, .kapt)).len > 0;
    if (app.hasKotlin() and app.android.data_binding_enabled) uses_kapt = true;
    for (local_mods.items) |lm| {
        if (lm.kapt_processors.len > 0 or lm.data_binding) uses_kapt = true;
    }
    const needs_exact_kotlin = uses_plugins or uses_kapt or (app.kotlin.version != null);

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

    progress.step(":app:resolveDeps");
    // The compiler is part of this step: a first build spends most of it downloading that.
    const t_dep0 = Io.Clock.awake.now(io);
    if (has_kotlin_code) progress.detail("preparing the Kotlin compiler", .{});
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
            .embeddable_only = uses_plugins or uses_kapt,
        }, if (opts.storage_mode == .persistent_cas) cas else null);
    }

    const plugin_resolver: resolver_mod.ResolveOptions = .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = kotlin_eph_dir,
        .max_concurrency = 4,
    };
    const plugin_cas = if (opts.storage_mode == .ephemeral) null else cas;
    const app_plugin_jars = try kotlin_tc.resolvePluginJars(a, gpa, io, plugin_cas, plugin_resolver, all_repos.items, app_plugins.artifacts, effective_kotlin_ver);
    const app_args = try expandArgs(a, app.android.ksp_args, app.dir, ws.root_dir);

    // 4. Parallel Maven + Gradle .module + AAR resolution
    const deps_eph_dir = if (opts.storage_mode == .ephemeral) blk: {
        const sd = try scratch.subDir("deps");
        defer gpa.free(sd);
        break :blk try a.dupe(u8, sd);
    } else null;

    const vm_opt = try resolver_mod.loadVerificationMetadata(a, io, ws.root_dir);
    var res = resolver_mod.Resolver.init(gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = deps_eph_dir,
        .android_build_type = v.base_type,
        .resolution_strategy = app.resolution_strategy,
        .verification_hashes = if (vm_opt) |*vm| vm else null,
        .max_concurrency = if (opts.max_jobs > 0) opts.max_jobs else 24,
    });
    defer res.deinit();
    if (build_metrics) |m| res.setMetrics(m);

    progress.detail("resolving {d} dependencies", .{all_deps.items.len});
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

    for (local_dep_files.items) |lf| {
        const hr = hash.sha256FileWithSize(io, lf) catch continue;
        if (std.mem.endsWith(u8, lf, ".aar")) {
            try aar_inputs.append(a, .{ .name = fs_util.path.basename(lf), .aar_path = lf, .sha256 = hr.hex });
            try aar_groups.append(a, "local");
            try aar_shas.append(a, hr.hex);
        } else if (std.mem.endsWith(u8, lf, ".jar")) {
            try dep_jars.append(a, lf);
            try dep_jar_groups_raw.append(a, "local");
            try dep_jar_shas_raw.append(a, hr.hex);
        }
    }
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
    progress.step(":app:extractAars");
    const t_aar0 = Io.Clock.awake.now(io);
    const extracted_aars = try aar_mod.extractAarsParallel(gpa, io, aar_inputs.items, aars_dir, opts.max_jobs, if (if (opts.storage_mode == .persistent_cas) cas else null) |c|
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
    var all_dep_jar_shas: std.ArrayList([64]u8) = .empty;
    var dep_jar_groups: std.ArrayList([]const u8) = .empty;
    var unified_deps_hasher = hash.Hasher.init();
    unified_deps_hasher.updateTag("android:deps:v1");
    for (dep_jars.items, dep_jar_groups_raw.items, dep_jar_shas_raw.items) |j, g, sha| {
        try all_dep_jars_and_aars.append(a, j);
        try all_dep_jar_shas.append(a, sha);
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
            var ch = hash.Hasher.init();
            ch.updateRaw(&sha);
            ch.updateStr(fs_util.path.basename(cj));
            try all_dep_jar_shas.append(a, ch.finalHex());
            try dep_jar_groups.append(a, g);
        }
    }
    const unified_deps_hash = unified_deps_hasher.finalHex();

    // 5b. Prefab CMake generation + parallel multi-ABI NDK CMake/Ninja + llvm-strip
    // Skip native compilation for host JVM unit tests and lint.
    const run_ndk = !opts.unit_test and !opts.lint;
    const need_ndk_before_res = app.hasPlugin(.firebase_crashlytics) and v.crashlytics_native_symbols;
    const effective_abis: ?[]const []const u8 = opts.abis orelse
        if (app.android.abi_filters.len > 0) app.android.abi_filters else if (rn_prep_opt) |rp| rp.default_abis else null;
    var ndk_cmake_res: ndk_cmake.NdkCmakeResult = .{ .gpa = gpa, .success = true };
    defer ndk_cmake_res.deinit();
    var ndk_build_res: ndk_cmake.NdkCmakeResult = .{ .gpa = gpa, .success = true };
    defer ndk_build_res.deinit();
    var pf_res_bg: ?prefab.PrefabGenerateResult = null;
    defer if (pf_res_bg) |*p| p.deinit();
    var ndk_scratch_bg: ?[]u8 = null;
    defer if (ndk_scratch_bg) |ns| gpa.free(ns);
    var nb_scratch_bg: ?[]u8 = null;
    defer if (nb_scratch_bg) |ns| gpa.free(ns);

    var combined_cmake_specs: std.ArrayList(ndk_cmake.CmakeBuildSpec) = .empty;
    if (run_ndk) {
        if (rn_prep_opt) |rp| {
            for (rp.cmake_specs) |cs| try combined_cmake_specs.append(a, cs);
        }
        // The app's CMake project, and every library module's.
        var cmake_projects: std.ArrayList(*const model.ProjectConfig) = .empty;
        try cmake_projects.append(a, app);
        try cmake_projects.appendSlice(a, try libraryProjects(a, ws, app, v));
        for (cmake_projects.items) |proj| {
            const cmake_rel = proj.android.cmake_path orelse continue;
            const cmake_abs = if (fs_util.path.isAbsolute(cmake_rel))
                cmake_rel
            else
                try fs_util.path.join(a, &.{ proj.dir, cmake_rel });
            const cmake_src_dir = if (fs_util.dirExists(io, cmake_abs))
                cmake_abs
            else
                (fs_util.path.dirname(cmake_abs) orelse proj.dir);

            var dup_cmake = false;
            for (combined_cmake_specs.items) |ex| {
                if (std.mem.eql(u8, ex.source_dir, cmake_src_dir)) {
                    dup_cmake = true;
                    break;
                }
            }
            if (!dup_cmake) {
                // The whole path, as two modules may share a short name.
                const name = try a.dupe(u8, if (proj == app) proj.name else std.mem.trimStart(u8, proj.path, ":"));
                std.mem.replaceScalar(u8, name, ':', '_');
                const flags = if (proj == app) v.cmake_flags else proj.android.cmake_flags;
                try combined_cmake_specs.append(a, .{
                    .name = name,
                    .source_dir = cmake_src_dir,
                    .extra_cmake_args = flags.arguments,
                    .c_flags = flags.c_flags,
                    .cpp_flags = flags.cpp_flags,
                    .targets = flags.targets,
                    .min_sdk = min_sdk,
                    .build_type = if (is_debug) "Debug" else "Release",
                    .stl = "c++_static",
                });
            }
        }
    }

    var ndk_build_specs: std.ArrayList(ndk_cmake.NdkBuildSpec) = .empty;
    if (run_ndk) {
        var nb_projects: std.ArrayList(*const model.ProjectConfig) = .empty;
        try nb_projects.append(a, app);
        try nb_projects.appendSlice(a, try libraryProjects(a, ws, app, v));
        for (nb_projects.items) |proj| {
            const mk_rel = proj.android.ndk_build_path orelse continue;
            const mk_abs = try fs_util.resolvePath(a, proj.dir, mk_rel);
            const amk_cand = try fs_util.path.join(a, &.{ fs_util.path.dirname(mk_abs) orelse proj.dir, "Application.mk" });
            const flags = if (proj == app) v.ndk_build_flags else proj.android.ndk_build_flags;
            try ndk_build_specs.append(a, .{
                .name = proj.name,
                .android_mk_path = mk_abs,
                .application_mk_path = if (fs_util.fileExists(io, amk_cand)) amk_cand else null,
                .arguments = flags.arguments,
                .c_flags = flags.c_flags,
                .cpp_flags = flags.cpp_flags,
                .targets = flags.targets,
                .min_sdk = min_sdk,
            });
        }
    }

    const persistent_cxx_dir: ?[]const u8 = if (opts.storage_mode == .persistent_cas)
        try fs_util.path.join(a, &.{ app.dir, "build", "eldrag", "cmake", v.name })
    else
        null;
    const persistent_prefab_dir: ?[]const u8 = if (opts.storage_mode == .persistent_cas)
        try fs_util.path.join(a, &.{ app.dir, "build", "eldrag", "prefab", v.name })
    else
        null;

    var ndk_unstripped_root: ?[]const u8 = null;
    var ndk_cache_key: ?[64]u8 = null;
    var ndk_cache_hit = false;
    var ndk_target_abis: []const []const u8 = &.{};
    if (run_ndk and combined_cmake_specs.items.len > 0) {
        const default_ndk_abis = [_][]const u8{ "arm64-v8a", "armeabi-v7a", "x86", "x86_64" };
        ndk_target_abis = effective_abis orelse if (rn_prep_opt) |rp| rp.default_abis else &default_ndk_abis;

        ndk_scratch_bg = try scratch.subDir("ndk");
        const t_ndk0 = Io.Clock.awake.now(io);
        const ndk_unstripped: ?[]const u8 = if (app.hasPlugin(.firebase_crashlytics) and v.crashlytics_native_symbols)
            try fs_util.path.join(a, &.{ ndk_scratch_bg.?, "unstripped" })
        else
            null;
        ndk_unstripped_root = ndk_unstripped;
        if (task_cas != null and opts.native_symbols_out_dir == null) {
            ndk_cache_key = try computeNdkCmakeKey(
                gpa,
                io,
                &sdk,
                ndk_target_abis,
                combined_cmake_specs.items,
                extracted_aars,
                aar_shas.items,
                rn_prep_opt,
            );
            const stripped_restore = try fs_util.path.join(gpa, &.{ ndk_scratch_bg.?, "stripped" });
            errdefer gpa.free(stripped_restore);
            if (try restoreNdkOutputs(task_cas.?, gpa, io, &ndk_cache_key.?, stripped_restore, ndk_unstripped)) {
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
    }

    const default_nb_abis = [_][]const u8{ "arm64-v8a", "armeabi-v7a", "x86", "x86_64" };
    const nb_abis: []const []const u8 = if (run_ndk and ndk_build_specs.items.len > 0)
        (effective_abis orelse if (rn_prep_opt) |rp| rp.default_abis else &default_nb_abis)
    else
        &.{};
    if (run_ndk and ndk_build_specs.items.len > 0) {
        nb_scratch_bg = try scratch.subDir("ndkbuild");
    }

    const need_cmake_run = run_ndk and combined_cmake_specs.items.len > 0 and !ndk_cache_hit;
    const need_nb_run = run_ndk and ndk_build_specs.items.len > 0;
    if (need_cmake_run) {
        const prefab_dir = if (persistent_prefab_dir) |pp| blk: {
            try fs_util.createDirPath(io, pp);
            break :blk pp;
        } else blk: {
            const tmp_pf = try scratch.subDir("prefab");
            defer gpa.free(tmp_pf);
            break :blk try a.dupe(u8, tmp_pf);
        };
        progress.step(":app:prefabConfig");
        const t_pf0 = Io.Clock.awake.now(io);
        pf_res_bg = try prefab.generatePrefabConfigs(gpa, io, extracted_aars, ndk_target_abis, prefab_dir);
        if (build_metrics) |m| m.recordTask(":app:prefabConfig", .executed, t_pf0.untilNow(io, .awake).toMilliseconds(), null) catch {};
    }

    const NdkBgCtx = struct {
        gpa: Allocator,
        io: Io,
        sdk: *const sdk_mod.AndroidSdk,
        pf_res: ?*const prefab.PrefabGenerateResult,
        cmake_specs: []const ndk_cmake.CmakeBuildSpec,
        cmake_abis: []const []const u8,
        ndk_scratch: []const u8,
        persistent_cxx_dir: ?[]const u8,
        symbols_out_dir: ?[]const u8,
        unstripped_dir: ?[]const u8,
        max_jobs: usize,
        task_cas: ?*cas_mod.CacheStore,
        ndk_cache_key: ?[64]u8,
        cmake_res: *ndk_cmake.NdkCmakeResult,
        nb_specs: []const ndk_cmake.NdkBuildSpec,
        nb_abis: []const []const u8,
        nb_scratch: []const u8,
        nb_res: *ndk_cmake.NdkCmakeResult,
        build_metrics: ?*metrics.BuildMetrics,

        fn run(ctx: *@This()) void {
            if (ctx.cmake_specs.len > 0 and ctx.pf_res != null) {
                const t_cm0 = Io.Clock.awake.now(ctx.io);
                ctx.cmake_res.* = ndk_cmake.buildNativeLibraries(ctx.gpa, ctx.io, .{
                    .sdk = ctx.sdk,
                    .prefab = ctx.pf_res.?,
                    .specs = ctx.cmake_specs,
                    .abis = ctx.cmake_abis,
                    .scratch_dir = ctx.ndk_scratch,
                    .persistent_cxx_dir = ctx.persistent_cxx_dir,
                    .symbols_out_dir = ctx.symbols_out_dir,
                    .unstripped_dir = ctx.unstripped_dir,
                    .max_jobs = ctx.max_jobs,
                }, ctx.build_metrics) catch |err| .{
                    .gpa = ctx.gpa,
                    .success = false,
                    .error_output = std.fmt.allocPrint(ctx.gpa, "NDK CMake error: {s}", .{@errorName(err)}) catch null,
                };
                if (ctx.build_metrics) |m| m.recordTask(":app:ndkCmake", if (ctx.cmake_res.success) .executed else .failed, t_cm0.untilNow(ctx.io, .awake).toMilliseconds(), ctx.ndk_cache_key) catch {};
                if (ctx.cmake_res.success and ctx.task_cas != null and ctx.ndk_cache_key != null and ctx.cmake_res.stripped_dir.len > 0) {
                    task_cache.storeDirAction(ctx.task_cas.?, ctx.gpa, ctx.io, ":app:ndkCmake", &ctx.ndk_cache_key.?, ctx.cmake_res.stripped_dir) catch {};
                    if (ctx.unstripped_dir) |keep| {
                        const uk = unstrippedKey(&ctx.ndk_cache_key.?);
                        task_cache.storeDirAction(ctx.task_cas.?, ctx.gpa, ctx.io, ":app:ndkCmake", &uk, keep) catch {};
                    }
                }
                if (!ctx.cmake_res.success) return;
            }
            if (ctx.nb_specs.len > 0) {
                const t_nb0 = Io.Clock.awake.now(ctx.io);
                ctx.nb_res.* = ndk_cmake.buildNdkBuildLibraries(ctx.gpa, ctx.io, .{
                    .sdk = ctx.sdk,
                    .specs = ctx.nb_specs,
                    .abis = ctx.nb_abis,
                    .scratch_dir = ctx.nb_scratch,
                    .max_jobs = ctx.max_jobs,
                }, ctx.build_metrics) catch |err| .{
                    .gpa = ctx.gpa,
                    .success = false,
                    .error_output = std.fmt.allocPrint(ctx.gpa, "NDK ndk-build error: {s}", .{@errorName(err)}) catch null,
                };
                if (ctx.build_metrics) |m| m.recordTask(":app:ndkBuild", if (ctx.nb_res.success) .executed else .failed, t_nb0.untilNow(ctx.io, .awake).toMilliseconds(), null) catch {};
            }
        }
    };

    var ndk_bg_ctx: NdkBgCtx = .{
        .gpa = gpa,
        .io = io,
        .sdk = &sdk,
        .pf_res = if (pf_res_bg) |*p| p else null,
        .cmake_specs = if (need_cmake_run) combined_cmake_specs.items else &.{},
        .cmake_abis = ndk_target_abis,
        .ndk_scratch = ndk_scratch_bg orelse "",
        .persistent_cxx_dir = persistent_cxx_dir,
        .symbols_out_dir = opts.native_symbols_out_dir,
        .unstripped_dir = ndk_unstripped_root,
        .max_jobs = opts.max_jobs,
        .task_cas = task_cas,
        .ndk_cache_key = ndk_cache_key,
        .cmake_res = &ndk_cmake_res,
        .nb_specs = if (need_nb_run) ndk_build_specs.items else &.{},
        .nb_abis = nb_abis,
        .nb_scratch = nb_scratch_bg orelse "",
        .nb_res = &ndk_build_res,
        .build_metrics = build_metrics,
    };

    var ndk_thread: ?std.Thread = null;
    defer if (ndk_thread) |t| t.join();
    if (need_cmake_run or need_nb_run) {
        if (need_ndk_before_res) {
            if (need_cmake_run) progress.step(":app:ndkCmake");
            ndk_bg_ctx.run();
            if (opts.storage_mode != .persistent_cas) {
                scratch.discardSubDir("prefab");
                scratch.discardSubDir("cmake-shims");
            }
            if (!ndk_cmake_res.success) {
                return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.measureBytes(),
                    .error_msg = try gpa.dupe(u8, ndk_cmake_res.error_output orelse "NDK CMake build failed"),
                };
            }
            if (!ndk_build_res.success) {
                return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.measureBytes(),
                    .error_msg = try gpa.dupe(u8, ndk_build_res.error_output orelse "NDK ndk-build failed"),
                };
            }
        } else {
            // Overlap NDK CMake/Ninja/ndk-build with aapt2, Kotlin/Java compilation, and D8!
            ndk_thread = try std.Thread.spawn(.{}, NdkBgCtx.run, .{&ndk_bg_ctx});
        }
    }

    // 6. Manifest merge + google-services.json + BuildConfig.java
    const gen_dir = try scratch.subDir("gen");
    defer gpa.free(gen_dir);

    var app_manifest = try fs_util.path.join(a, &.{ app.dir, "src", "main", "AndroidManifest.xml" });
    for (app.android.source_sets) |sso| {
        if (std.mem.eql(u8, sso.name, "main")) {
            if (sso.manifest_file) |smf| app_manifest = try fs_util.resolvePath(a, app.dir, smf);
        }
    }
    var lib_manifests: std.ArrayList([]const u8) = .empty;
    var overlay_manifests: std.ArrayList([]const u8) = .empty;
    for (v.source_sets) |set| {
        const mf = try fs_util.path.join(a, &.{ app.dir, "src", set, "AndroidManifest.xml" });
        if (fs_util.fileExists(io, mf)) try overlay_manifests.append(a, mf);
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
        if (lm.namespace.len > 0) {
            try local_pkgs.put(lm.namespace, {});
            try extra_packages.append(a, lm.namespace);
        }
        if (lm.manifest_path) |mp| {
            if (fs_util.fileExists(io, mp)) try lib_manifests.append(a, mp);
        }
        try lib_manifests.appendSlice(a, lm.extra_manifests);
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
    for (v.manifest_placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, .{ .key = ph.key, .val = ph.val });
    const secrets_res: ?plugins_mod.SecretsResult = if (app.hasPlugin(.secrets_gradle))
        try plugins_mod.loadSecrets(a, io, app.dir, ws.root_dir, app.android.secrets_props_file, app.android.secrets_default_file, app.android.secrets_ignore_list)
    else
        null;
    if (secrets_res) |sr| {
        for (sr.placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, ph);
    }
    if (rn_prep_opt) |rp| {
        for (rp.manifest_placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, ph);
    }
    for (opts.manifest_placeholders) |ph| try upsertKeyVal(a, &merged_placeholders, ph);

    const merged_manifest = try fs_util.path.join(a, &.{ gen_dir, "AndroidManifest.xml" });
    const merger_report_path = try fs_util.path.join(a, &.{ app.dir, "build", "outputs", "logs", try std.fmt.allocPrint(a, "manifest-merger-{s}-report.txt", .{v.name}) });
    try manifest_merger.mergeManifests(gpa, io, .{
        .app_manifest_path = app_manifest,
        .library_manifests = lib_manifests.items,
        .overlay_manifests = overlay_manifests.items,
        .application_id = application_id,
        .namespace = app_pkg,
        .min_sdk = min_sdk,
        .target_sdk = target_sdk,
        .version_code = version_code,
        .version_name = version_name,
        .placeholders = merged_placeholders.items,
        .output_path = merged_manifest,
        .report_path = merger_report_path,
    });

    // Native libraries, gathered early: Crashlytics wants their build IDs in the resources.
    var effective_excludes: std.ArrayList([]const u8) = .empty;
    for (opts.exclude_native_libs) |ex| try effective_excludes.append(a, ex);
    for (app.android.packaging_excludes) |ex| try effective_excludes.append(a, ex);
    if (rn_prep_opt) |rp| {
        for (rp.exclude_native_libs) |ex| try effective_excludes.append(a, ex);
    }

    var native_libs: std.ArrayList(apk_packager.NativeLibInput) = .empty;
    var seen_so = std.StringHashMap(void).init(a);
    if (ndk_thread == null) {
        for (ndk_cmake_res.native_libs) |nl| {
            if (!abiAllowed(effective_abis, abiFromArchivePath(nl.archive_path))) continue;
            if (isExcludedNativeLib(effective_excludes.items, nl.archive_path)) continue;
            if (!seen_so.contains(nl.archive_path)) {
                try seen_so.put(nl.archive_path, {});
                try native_libs.append(a, nl);
            }
        }
        for (ndk_build_res.native_libs) |nl| {
            if (!abiAllowed(effective_abis, abiFromArchivePath(nl.archive_path))) continue;
            if (isExcludedNativeLib(effective_excludes.items, nl.archive_path)) continue;
            if (!seen_so.contains(nl.archive_path)) {
                try seen_so.put(nl.archive_path, {});
                try native_libs.append(a, nl);
            }
        }
    }
    var already_stripped_count = native_libs.items.len;
    for (opts.extra_native_libs) |nl| {
        if (!abiAllowed(effective_abis, abiFromArchivePath(nl.archive_path))) continue;
        if (isExcludedNativeLib(effective_excludes.items, nl.archive_path)) continue;
        if (!seen_so.contains(nl.archive_path)) {
            try seen_so.put(nl.archive_path, {});
            try native_libs.append(a, nl);
        }
    }
    // The first copy of a library wins, so the most specific source set goes first.
    var set_i = v.source_sets.len + 1;
    while (set_i > 0) {
        set_i -= 1;
        const set = if (set_i == 0) "main" else v.source_sets[set_i - 1];
        const app_jni = try fs_util.path.join(a, &.{ app.dir, "src", set, "jniLibs" });
        try collectJniLibs(a, gpa, io, app_jni, effective_abis, effective_excludes.items, &seen_so, &native_libs);
        for (app.android.source_sets) |sso| {
            if (!std.mem.eql(u8, sso.name, set)) continue;
            for (sso.jni_libs_dirs) |jd| {
                try collectJniLibs(a, gpa, io, try fs_util.resolvePath(a, app.dir, jd), effective_abis, effective_excludes.items, &seen_so, &native_libs);
            }
        }
    }
    for (local_mods.items) |lm| {
        for (lm.jni_libs_dirs) |jd| {
            try collectJniLibs(a, gpa, io, jd, effective_abis, effective_excludes.items, &seen_so, &native_libs);
        }
    }
    var aar_jni_start = native_libs.items.len;
    for (extracted_aars) |ea| {
        if (ea.jni_dir) |jd| {
            try collectJniLibs(a, gpa, io, jd, effective_abis, effective_excludes.items, &seen_so, &native_libs);
        }
    }

    const gs_json = try fs_util.path.join(a, &.{ app.dir, "google-services.json" });
    const gs_res_dir = try fs_util.path.join(a, &.{ gen_dir, "gs_res" });
    const gs_values_xml = try fs_util.path.join(a, &.{ gs_res_dir, "values", "values.xml" });
    const has_gs = try manifest_merger.generateGoogleServicesXml(gpa, io, gs_json, application_id, gs_values_xml);

    const has_crashlytics = app.hasPlugin(.firebase_crashlytics);
    var crashlytics_mapping_id: []const u8 = crashlytics.blank_mapping_id;
    var crashlytics_libs: ?[]const u8 = null;
    if (has_crashlytics) {
        const values_dir = try fs_util.path.join(a, &.{ gs_res_dir, "values" });
        // As the plugin does: a new ID for every build that uploads a mapping, zeros for one that does not.
        if (v.crashlytics_mapping_upload) crashlytics_mapping_id = try a.dupe(u8, &crashlytics.newMappingId(io));
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ values_dir, "com_google_firebase_crashlytics_mappingfileid.xml" }), try crashlytics.mappingIdXml(a, crashlytics_mapping_id));
        fs_util.deleteFileIfExists(io, try fs_util.path.join(a, &.{ values_dir, "crashlytics.xml" })) catch {};
        const build_ids_xml = try fs_util.path.join(a, &.{ values_dir, "com_google_firebase_crashlytics_build_ids.xml" });
        if (v.crashlytics_native_symbols) {
            // Unstripped copies, taken now: the strip step later works on some of these files in place.
            const libs_dir = try scratch.subDir("crashlytics-libs");
            defer gpa.free(libs_dir);
            for (native_libs.items) |nl| {
                if (!std.mem.startsWith(u8, nl.archive_path, "lib/")) continue;
                const abi_and_name = nl.archive_path["lib/".len..];
                const kept = if (ndk_unstripped_root) |root| try fs_util.path.join(a, &.{ root, abi_and_name }) else "";
                const from = if (kept.len > 0 and fs_util.fileExists(io, kept)) kept else nl.file_path;
                try fs_util.copyFileCreatingParents(io, from, try fs_util.path.join(a, &.{ libs_dir, abi_and_name }));
            }
            crashlytics_libs = try a.dupe(u8, libs_dir);
            const ids = try crashlytics.collectBuildIds(a, io, libs_dir);
            try fs_util.writeFileAtomic(gpa, io, build_ids_xml, try crashlytics.buildIdsXml(a, ids));
        } else {
            fs_util.deleteFileIfExists(io, build_ids_xml) catch {};
        }
    }

    var app_bc_fields: std.ArrayList(manifest_merger.BuildConfigField) = .empty;
    if (opts.flavors.len > 0) {
        const flavor = try (variant_mod.Ref{ .flavors = opts.flavors[0 .. opts.flavors.len - 1], .build_type = opts.flavors[opts.flavors.len - 1] }).name(a);
        try upsertBuildConfigField(a, &app_bc_fields, .{ .type_name = "String", .name = "FLAVOR", .value_expr = try std.fmt.allocPrint(a, "\"{s}\"", .{flavor}) });
        if (opts.flavors.len > 1 and app.android.flavor_dimensions.len == opts.flavors.len) {
            for (app.android.flavor_dimensions, opts.flavors) |dim, name| {
                try upsertBuildConfigField(a, &app_bc_fields, .{ .type_name = "String", .name = try std.fmt.allocPrint(a, "FLAVOR_{s}", .{dim}), .value_expr = try std.fmt.allocPrint(a, "\"{s}\"", .{name}) });
            }
        }
    }
    for (v.build_config_fields) |bf| {
        try upsertBuildConfigField(a, &app_bc_fields, .{
            .type_name = bf.type_name,
            .name = bf.name,
            .value_expr = bf.value_expr,
        });
    }
    if (secrets_res) |sr| {
        for (sr.build_config_fields) |bf| try upsertBuildConfigField(a, &app_bc_fields, bf);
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
    // Process library module Data Binding layouts before aapt2 so resources are <layout>-stripped.
    var lib_db_aar_dirs: std.ArrayList([]const u8) = .empty;
    var db_tool_jars_cached: ?[]const []const u8 = null;
    var extracted_aar_dirs_all: std.ArrayList([]const u8) = .empty;
    for (extracted_aars) |ea| try extracted_aar_dirs_all.append(a, ea.extract_dir);
    for (local_mods.items) |*lm| {
        if (!lm.data_binding) continue;
        if (db_tool_jars_cached == null) {
            db_tool_jars_cached = try resolveJars(a, gpa, io, cas, opts, &databinding.compiler, all_repos.items, if (opts.storage_mode == .ephemeral) try fs_util.path.join(a, &.{ scratch.root_dir, "processors" }) else null, build_metrics);
        }
        const lib_done = try databinding.process(a, gpa, io, .{
            .java_path = toolchains.java.java_path,
            .tool_jars = db_tool_jars_cached.?,
            .package = lm.namespace,
            .min_sdk = min_sdk,
            .is_library = true,
            .res_dirs = lm.res_dirs,
            .aar_dirs = extracted_aar_dirs_all.items,
            .extra_dep_artifact_dirs = lib_db_aar_dirs.items,
            .work_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "databinding", lm.name }),
        });
        switch (lib_done) {
            .failed => |output| return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "{s}: library data binding failed:\n{s}", .{ lm.name, output }) },
            .ok => |result| {
                lm.res_dirs = result.res_dirs;
                lm.data_binding_aar_dir = result.aar_out_dir;
                try lib_db_aar_dirs.append(a, result.aar_out_dir);
                lm.src_dirs = try std.mem.concat(a, []const u8, &.{ lm.src_dirs, &.{result.java_dir} });
                lm.processors = try std.mem.concat(a, model.ExternalDep, &.{ lm.processors, &databinding.compiler });
                lm.kapt_processors = try std.mem.concat(a, model.ExternalDep, &.{ lm.kapt_processors, &databinding.compiler });
                lm.processor_args = try std.mem.concat(a, manifest_merger.KeyVal, &.{ lm.processor_args, result.args });
            },
        }
    }

    var res_inputs: std.ArrayList(resources.ResourceDirInput) = .empty;
    for (extracted_aars, 0..) |ea, ei| {
        if (ea.res_dir) |rd| {
            const ikey: ?[]const u8 = if (ei < aar_shas.items.len) try a.dupe(u8, &aar_shas.items[ei]) else null;
            try res_inputs.append(a, .{ .dir_path = rd, .label = ea.name, .immutable_key = ikey });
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
    if (rn_bundle_thread) |t| {
        t.join();
        rn_bundle_thread = null;
        if (rn_bundle_bg.err_msg) |em| {
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = try std.fmt.allocPrint(gpa, "React Native bundle failed: {s}", .{em}),
            };
        }
        rn_bundle_assets_joined = rn_bundle_bg.spec.rn_bundle_assets;
        if (rn_bundle_bg.has_res) rn_bundle_res_joined = rn_bundle_bg.spec.rn_bundle_res;
    }
    if (rn_bundle_res_joined) |rd| {
        try res_inputs.append(a, .{ .dir_path = rd, .label = "rn_bundle_res" });
    }
    if (rn_prep_opt) |rp| {
        for (rp.extra_res_dirs) |rd| {
            if (aar_mod.dirHasAnyFile(gpa, io, rd)) {
                try res_inputs.append(a, .{ .dir_path = rd, .label = "rn_bundle_res" });
            }
        }
    }
    const app_res_main = try fs_util.path.join(a, &.{ app.dir, "src", "main", "res" });
    var app_res: std.ArrayList(resources.ResourceDirInput) = .empty;
    try app_res.append(a, .{ .dir_path = app_res_main, .label = "app_main" });
    for (app.android.source_sets) |sso| {
        if (!std.mem.eql(u8, sso.name, "main")) continue;
        for (sso.res_dirs) |rd| try app_res.append(a, .{ .dir_path = try fs_util.resolvePath(a, app.dir, rd), .label = "app_main_extra" });
    }
    for (v.source_sets) |set| {
        const set_res = try fs_util.path.join(a, &.{ app.dir, "src", set, "res" });
        if (fs_util.dirExists(io, set_res)) try app_res.append(a, .{ .dir_path = set_res, .label = set });
        for (app.android.source_sets) |sso| {
            if (!std.mem.eql(u8, sso.name, set)) continue;
            for (sso.res_dirs) |rd| {
                const full = try fs_util.resolvePath(a, app.dir, rd);
                if (fs_util.dirExists(io, full)) try app_res.append(a, .{ .dir_path = full, .label = set });
            }
        }
    }
    if (v.res_values.len > 0) {
        const rv_dir = try fs_util.path.join(a, &.{ gen_dir, "resValues" });
        if (try resources.writeGradleResValuesXml(gpa, io, rv_dir, v.res_values)) {
            try app_res.append(a, .{ .dir_path = rv_dir, .label = "resValues" });
        }
    }
    if (app.android.android_resources.generate_locale_config) {
        var scan_dirs: std.ArrayList([]const u8) = .empty;
        for (app_res.items) |r| try scan_dirs.append(a, r.dir_path);
        const locales = if (app.android.android_resources.locale_filters.len > 0)
            app.android.android_resources.locale_filters
        else
            try resources.collectLocaleQualifiers(a, io, scan_dirs.items);
        const lc_dir = try fs_util.path.join(a, &.{ gen_dir, "localeConfig" });
        if (try resources.writeLocaleConfigXml(gpa, io, lc_dir, locales)) {
            try app_res.append(a, .{ .dir_path = lc_dir, .label = "localeConfig" });
            const mf_raw = try fs_util.readFileAlloc(a, io, merged_manifest, 4 * 1024 * 1024);
            if (std.mem.indexOf(u8, mf_raw, "android:localeConfig=") == null) {
                if (std.mem.indexOf(u8, mf_raw, "<application")) |app_pos| {
                    const patched = try std.fmt.allocPrint(a, "{s}<application android:localeConfig=\"@xml/_generated_res_locale_config\"{s}", .{ mf_raw[0..app_pos], mf_raw[app_pos + "<application".len ..] });
                    try fs_util.writeFileAtomic(gpa, io, merged_manifest, patched);
                }
            }
        }
    }
    if (app.hasPlugin(.oss_licenses)) {
        const oss_res_dir = try fs_util.path.join(a, &.{ gen_dir, "oss-licenses-res" });
        try plugins_mod.generateOssLicensesResources(a, gpa, io, all_deps.items, oss_res_dir);
        try app_res.append(a, .{ .dir_path = oss_res_dir, .label = "ossLicenses" });
    }
    // Data binding rewrites the layouts, so aapt2 gets its copies of the app's resources.
    var bindings: ?databinding.Result = null;
    if (app.android.data_binding_enabled) {
        progress.step(":app:dataBindingLayouts");
        const t_db0 = Io.Clock.awake.now(io);
        var dirs: std.ArrayList([]const u8) = .empty;
        for (app_res.items) |r| try dirs.append(a, r.dir_path);
        const tool_jars = db_tool_jars_cached orelse try resolveJars(a, gpa, io, cas, opts, &databinding.compiler, all_repos.items, if (opts.storage_mode == .ephemeral) try fs_util.path.join(a, &.{ scratch.root_dir, "processors" }) else null, build_metrics);
        const done = try databinding.process(a, gpa, io, .{
            .java_path = toolchains.java.java_path,
            .tool_jars = tool_jars,
            .package = app_pkg,
            .min_sdk = min_sdk,
            .res_dirs = dirs.items,
            .aar_dirs = extracted_aar_dirs_all.items,
            .extra_dep_artifact_dirs = lib_db_aar_dirs.items,
            .work_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "databinding" }),
        });
        if (build_metrics) |m| m.recordTask(":app:dataBindingLayouts", if (done == .ok) .executed else .failed, t_db0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        switch (done) {
            .failed => |output| return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "data binding failed:\n{s}", .{output}) },
            .ok => |result| {
                bindings = result;
                for (app_res.items, result.res_dirs) |*r, processed| r.dir_path = processed;
            },
        }
    }
    try res_inputs.appendSlice(a, app_res.items);

    const res_flat_scratch = try scratch.subDir("res-flat");
    defer gpa.free(res_flat_scratch);
    const ap_path = try fs_util.path.join(a, &.{ scratch.root_dir, "resources.ap_" });
    const proto_ap_path = try fs_util.path.join(a, &.{ scratch.root_dir, "resources.proto.ap_" });
    const link_out_ap = if (enable_shrink_resources) proto_ap_path else ap_path;
    const r_java_dir = try fs_util.path.join(a, &.{ gen_dir, "r_java" });
    const app_r_txt_path = try fs_util.path.join(a, &.{ gen_dir, "R.txt" });
    const aapt_pg_path: ?[]const u8 = if (enable_r8) try fs_util.path.join(a, &.{ gen_dir, "aapt_rules.pro" }) else null;
    const aapt_argfile = try fs_util.path.join(a, &.{ gen_dir, "aapt2_link.args" });

    progress.step(":app:aapt2Link");
    const t_res0 = Io.Clock.awake.now(io);
    const classes_root = try scratch.subDir("classes");
    defer gpa.free(classes_root);

    var compile_class_dirs: std.ArrayList([]const u8) = .empty;
    var compile_class_hashes: std.ArrayList([64]u8) = .empty;
    // What compile tasks key on; dexing and shrinking need the exact bytes above.
    var compile_abi_hashes: std.ArrayList([64]u8) = .empty;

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
        ah.updateInt(u8, if (app.android.non_final_res_ids orelse enable_shrink_resources) 1 else 0);
        ah.updateInt(u8, if (app.android.android_resources.generate_locale_config) 1 else 0);
        if (app.android.android_resources.cruncher_enabled) |ce| ah.updateInt(u8, if (ce) 2 else 1);
        for (app.android.android_resources.no_compress) |nc| ah.updateStr(nc);
        for (app.android.android_resources.locale_filters) |lf| ah.updateStr(lf);
        for (app.android.android_resources.additional_parameters) |ap| ah.updateStr(ap);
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
                    try compile_abi_hashes.append(a, jar_abi.hashJar(gpa, io, cached_r_jar) catch hr.hex);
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
            .flat_cache_dir = if (opts.storage_mode == .persistent_cas) try fs_util.path.join(a, &.{ app.dir, "build", "eldrag", "aapt2-flat" }) else null,
            .output_ap_path = link_out_ap,
            .output_r_java_dir = r_java_dir,
            .output_r_txt_path = app_r_txt_path,
            .output_proguard_rules_path = aapt_pg_path,
            .proto_format = enable_shrink_resources or opts.bundle,
            .non_final_ids = app.android.non_final_res_ids orelse enable_shrink_resources,
            .no_compress = app.android.android_resources.no_compress,
            .res_configs = app.android.android_resources.locale_filters,
            .additional_parameters = app.android.android_resources.additional_parameters,
            .cruncher_enabled = app.android.android_resources.cruncher_enabled,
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
            progress.step(":app:compileRJava");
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
                try compile_abi_hashes.append(a, jar_abi.hashJar(gpa, io, r_jar) catch hr.hex);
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

    const processor_eph_dir: ?[]const u8 = if (opts.storage_mode == .ephemeral) try fs_util.path.join(a, &.{ scratch.root_dir, "processors" }) else null;
    const kapt_plugin_jars: []const []const u8 = if (!uses_kapt) &.{} else try resolveJars(a, gpa, io, cas, opts, &.{.{
        .group = "org.jetbrains.kotlin",
        .artifact = "kotlin-annotation-processing-embeddable",
        .version = effective_kotlin_ver,
    }}, all_repos.items, processor_eph_dir, build_metrics);

    // 8b. Compile local library modules (with per-module CAS JAR cache in persistent-cas mode)
    const kt_worker_dir: ?[]const u8 = if (opts.use_kotlin_worker and opts.storage_mode == .persistent_cas)
        (if (cas) |c| c.root_dir else null)
    else
        null;
    if (local_mods.items.len > 0) progress.step(":app:compileLocalLibs");
    const t_libs0 = Io.Clock.awake.now(io);
    var local_mods_total: usize = 0;
    var local_mods_cached: usize = 0;
    var mod_jar_by_path = std.StringHashMap([]const u8).init(a);
    for (local_mods.items, 0..) |lm, m_idx| {
        progress.detail("{s} ({d} of {d} modules)", .{ lm.name, m_idx + 1, local_mods.items.len });
        const mod_plugin_jars = try kotlin_tc.resolvePluginJars(a, gpa, io, plugin_cas, plugin_resolver, all_repos.items, lm.kotlin_plugins.artifacts, effective_kotlin_ver);
        var mod_kt: std.ArrayList([]const u8) = .empty;
        var mod_java: std.ArrayList([]const u8) = .empty;
        for (lm.extra_kt_files) |ek| try appendUniqueStr(a, &mod_kt, ek);
        for (lm.extra_java_files) |ej| try appendUniqueStr(a, &mod_java, ej);
        if (mod_bc_paths.items[m_idx].len > 0) {
            try appendUniqueStr(a, &mod_java, mod_bc_paths.items[m_idx]);
        }
        var mod_src_dirs_eff: std.ArrayList([]const u8) = .empty;
        for (lm.src_dirs) |sd| try mod_src_dirs_eff.append(a, sd);
        if (lm.sqldelight_databases.len > 0) {
            const sq_lbl = try std.fmt.allocPrint(a, ":{s}:sqldelight", .{lm.name});
            progress.step(sq_lbl);
            const t_sq0 = Io.Clock.awake.now(io);
            const sq_deps_dir = if (opts.storage_mode == .ephemeral)
                try fs_util.path.join(a, &.{ scratch.root_dir, "sqldelight-deps" })
            else
                try fs_util.path.join(a, &.{ scratch.root_dir, "sqldelight-tmp" });
            const sq_res = try sqldelight_mod.generateDatabases(a, gpa, io, .{
                .module_name = lm.name,
                .module_dir = lm.dir,
                .sqldelight_version = lm.sqldelight_version orelse app.android.sqldelight_version,
                .databases = lm.sqldelight_databases,
                .out_root_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "sqldelight", lm.name }),
                .java_info = &toolchains.java,
                .storage_mode = opts.storage_mode,
                .cas = cas,
                .task_cas = task_cas,
                .deps_scratch_dir = sq_deps_dir,
                .repos = all_repos.items,
                .local_m2_dir = opts.local_m2_dir,
                .offline = opts.offline,
                .max_jobs = opts.max_jobs,
                .build_metrics = build_metrics,
            });
            if (build_metrics) |m| {
                const st: metrics.TaskStatus = if (sq_res.error_msg != null) .failed else if (sq_res.all_cached) .from_cache else .executed;
                m.recordTask(sq_lbl, st, t_sq0.untilNow(io, .awake).toMilliseconds(), null) catch {};
            }
            if (sq_res.error_msg) |emsg| {
                defer gpa.free(emsg);
                return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.measureBytes(),
                    .error_msg = try std.fmt.allocPrint(gpa, "SQLDelight failed in {s}:\n{s}", .{ lm.name, emsg }),
                };
            }
            for (sq_res.out_dirs) |od| try mod_src_dirs_eff.append(a, od);
        }
        for (mod_src_dirs_eff.items) |sd| {
            try collectKtAndJavaFiltered(a, gpa, io, sd, lm.exclude_src_prefixes, &mod_kt, &mod_java);
        }
        var ksp_job: ?ksp.KspJob = null;
        if (rn_prep_opt) |rp| {
            for (rp.ksp_targets) |kt| {
                if (rn_mod_offset + kt.module_index == m_idx) ksp_job = kt.job;
            }
        }
        if (ksp_job == null and (lm.ksp_processors.len > 0 or lm.ksp_project_paths.len > 0)) {
            ksp_job = .{
                .module_name = lm.name,
                .project_base_dir = lm.dir,
                .kotlin_version = effective_kotlin_ver,
                .ksp_version = app.android.ksp_version orelse ksp.kspVersionForKotlin(effective_kotlin_ver),
                .processor_deps = lm.ksp_processors,
                .extra_processor_jars = try resolveProcessorProjectJars(a, &mod_jar_by_path, lm.ksp_project_paths),
                .src_dirs = mod_src_dirs_eff.items,
                .extra_java_roots = &.{bc_root},
                .ap_options = lm.processor_args,
            };
        }
        var mod_ksp_res: ?[]const u8 = null;
        if (ksp_job) |job| {
            var with_bc = job;
            if (mod_bc_paths.items[m_idx].len > 0) with_bc.extra_sources = try a.dupe([]const u8, &.{mod_bc_paths.items[m_idx]});
            const ksp_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);
            if (try runKsp(a, gpa, io, toolchains, opts, cas, &scratch, all_repos.items, &with_bc, ksp_cp, &mod_kt, &mod_java, &mod_ksp_res, build_metrics)) |err| {
                return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "KSP failed in {s}:\n{s}", .{ lm.name, err }) };
            }
        }

        const mod_cls_dir = try fs_util.path.join(a, &.{ classes_root, try std.fmt.allocPrint(a, "mod_{d}", .{m_idx}) });
        if (mod_kt.items.len == 0 and mod_java.items.len == 0) continue;
        local_mods_total += 1;

        var mod_processors: []const []const u8 = &.{};
        var mod_kapt: []const []const u8 = &.{};
        {
            const mod_kapt_proj = try resolveProcessorProjectJars(a, &mod_jar_by_path, lm.kapt_project_paths);
            const mod_apt_proj = try resolveProcessorProjectJars(a, &mod_jar_by_path, lm.processor_project_paths);
            const with_kapt = mod_kt.items.len > 0 and (lm.kapt_processors.len > 0 or mod_kapt_proj.len > 0);
            const javac_deps = if (with_kapt) lm.processors else try std.mem.concat(a, model.ExternalDep, &.{ lm.processors, lm.kapt_processors });
            const ext_procs = try resolveJars(a, gpa, io, cas, opts, javac_deps, all_repos.items, processor_eph_dir, build_metrics);
            mod_processors = try std.mem.concat(a, []const u8, &.{ ext_procs, mod_apt_proj, if (!with_kapt) mod_kapt_proj else &.{} });
            if (with_kapt) {
                const ext_kapt = try resolveJars(a, gpa, io, cas, opts, lm.kapt_processors, all_repos.items, processor_eph_dir, build_metrics);
                mod_kapt = try std.mem.concat(a, []const u8, &.{ ext_kapt, mod_kapt_proj });
            }
        }

        var mod_cache_key: ?[64]u8 = null;
        if (task_cas) |tcas| {
            var mh = hash.Hasher.init();
            mh.updateTag("android:compileLocalMod:v1");
            mh.updateStr(lm.name);
            mh.updateStr(lm.namespace);
            mh.updateStr(effective_kotlin_ver);
            mh.updateStr(lm.kotlin_jvm_target orelse app.kotlin.jvm_target orelse "17");
            for (lm.kotlin_opt_in) |oi| mh.updateStr(oi);
            for (lm.kotlin_free_compiler_args) |fa| mh.updateStr(fa);
            if (lm.kotlin_language_version) |lv| mh.updateStr(lv);
            if (lm.kotlin_api_version) |av| mh.updateStr(av);
            mh.updateInt(u8, if (lm.kotlin_all_warnings_as_errors) 1 else 0);
            if (lm.kotlin_explicit_api_mode) |ea| mh.updateStr(ea);
            mh.updateInt(u32, sdk.compile_sdk);
            mh.updateRaw(&unified_deps_hash);
            for (compile_abi_hashes.items) |ch| mh.updateRaw(&ch);
            mh.updateInt(u64, @intCast(mod_kt.items.len));
            for (mod_kt.items) |kf| task_cache.hashFileIfPresent(io, &mh, fs_util.path.basename(kf), kf);
            mh.updateInt(u64, @intCast(mod_java.items.len));
            for (mod_java.items) |jf| task_cache.hashFileIfPresent(io, &mh, fs_util.path.basename(jf), jf);
            for (mod_processors) |pj| task_cache.hashFileIfPresent(io, &mh, fs_util.path.basename(pj), pj);
            for (mod_kapt) |pj| task_cache.hashFileIfPresent(io, &mh, fs_util.path.basename(pj), pj);
            for (mod_plugin_jars) |pj| task_cache.hashFileIfPresent(io, &mh, fs_util.path.basename(pj), pj);
            for (lm.kotlin_plugins.options) |o| mh.updateStr(o);
            try hashArgs(a, &mh, lm.processor_args, ws.root_dir);
            mh.updateStr(if (lm.hilt) "hilt" else "");
            mh.updateStr(if (lm.is_processor_only) "proc" else "lib");
            if (lm.is_processor_only and lm.dir.len > 0) {
                const res_dir = try fs_util.path.join(a, &.{ lm.dir, "src", "main", "resources" });
                if (fs_util.dirExists(io, res_dir)) {
                    const res_rels = try fs_util.collectFilesSorted(gpa, io, res_dir, null);
                    defer fs_util.freeStringList(gpa, res_rels);
                    mh.updateInt(u64, @intCast(res_rels.len));
                    for (res_rels) |rel| {
                        const full = try fs_util.path.join(a, &.{ res_dir, rel });
                        task_cache.hashFileIfPresent(io, &mh, rel, full);
                    }
                }
            }
            const mk = mh.finalHex();
            mod_cache_key = mk;

            if (try task_cache.restoreCachedJar(tcas, gpa, &mk)) |hit_val| {
                var hit = hit_val;
                defer hit.deinit(gpa);
                const jar_copy = try a.dupe(u8, hit.jar_path);
                if (lm.project_path.len > 0) try mod_jar_by_path.put(lm.project_path, jar_copy);
                if (!lm.is_processor_only) {
                    try compile_class_dirs.append(a, jar_copy);
                    try compile_class_hashes.append(a, hit.sha256);
                    try compile_abi_hashes.append(a, jar_abi.hashJar(gpa, io, hit.jar_path) catch hit.sha256);
                }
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
        if (mod_kapt.len > 0) {
            if (try runKapt(a, gpa, io, toolchains, .{
                .module_name = lm.name,
                .plugin_jars = kapt_plugin_jars,
                .processors = mod_kapt,
                .classpath = mod_cp,
                .jvm_target = app.kotlin.jvm_target orelse "17",
                .work_dir = try fs_util.path.join(a, &.{ gen_dir, "kapt", lm.name }),
                .args = lm.processor_args,
                .cwd = app.dir,
            }, &mod_kt, &mod_java, build_metrics)) |err| {
                return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "kapt failed in {s}:\n{s}", .{ lm.name, err }) };
            }
        }
        const mod_javac: Processing = .{
            .path = mod_processors,
            .off = mod_kapt.len > 0,
            .args = lm.processor_args,
            .plugin_jars = mod_plugin_jars,
            .plugin_options = lm.kotlin_plugins.options,
            .opt_in = lm.kotlin_opt_in,
            .free_compiler_args = lm.kotlin_free_compiler_args,
            .language_version = lm.kotlin_language_version,
            .api_version = lm.kotlin_api_version,
            .all_warnings_as_errors = lm.kotlin_all_warnings_as_errors,
            .explicit_api_mode = lm.kotlin_explicit_api_mode,
        };
        const mod_jvm_target = lm.kotlin_jvm_target orelse app.kotlin.jvm_target orelse "17";
        var compile_err_msg: ?[]u8 = try compileLocalModuleOnce(
            a,
            gpa,
            io,
            toolchains,
            app.dir,
            mod_jvm_target,
            gen_dir,
            m_idx,
            lm.name,
            mod_kt.items,
            mod_java.items,
            mod_cls_dir,
            mod_cp,
            mod_javac,
            kt_worker_dir,
            env_map,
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
                v.base_type,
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
                    mod_jvm_target,
                    gen_dir,
                    m_idx,
                    lm.name,
                    mod_kt.items,
                    mod_java.items,
                    mod_cls_dir,
                    iso.classpath,
                    mod_javac,
                    kt_worker_dir,
                    env_map,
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
        if (mod_ksp_res) |dir| try copyTree(a, gpa, io, dir, mod_cls_dir);
        if (lm.is_processor_only and lm.dir.len > 0) {
            const res_dir = try fs_util.path.join(a, &.{ lm.dir, "src", "main", "resources" });
            if (fs_util.dirExists(io, res_dir)) try copyTree(a, gpa, io, res_dir, mod_cls_dir);
        }
        if (lm.hilt) {
            if (try hilt.transformDir(a, gpa, io, mod_cls_dir)) |missing| {
                return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "{s}: {s} was not generated; declare the Hilt compiler with ksp or kapt", .{ lm.name, missing }) };
            }
        }

        if (task_cas) |tcas| {
            if (mod_cache_key) |mk| {
                const tmp_jar = try fs_util.path.join(a, &.{ classes_root, try std.fmt.allocPrint(a, "mod_{d}.jar", .{m_idx}) });
                const task_lbl = try std.fmt.allocPrint(a, ":{s}:compile", .{lm.name});
                if (try task_cache.storeClassDirAsJar(tcas, gpa, io, task_lbl, &mk, mod_cls_dir, tmp_jar)) |stored_val| {
                    var stored = stored_val;
                    defer stored.deinit(gpa);
                    const jar_copy = try a.dupe(u8, stored.jar_path);
                    if (lm.project_path.len > 0) try mod_jar_by_path.put(lm.project_path, jar_copy);
                    if (!lm.is_processor_only) {
                        try compile_class_dirs.append(a, jar_copy);
                        try compile_class_hashes.append(a, stored.sha256);
                        try compile_abi_hashes.append(a, jar_abi.hashJar(gpa, io, stored.jar_path) catch stored.sha256);
                    }
                    fs_util.deleteTreeIfExists(io, mod_cls_dir) catch {};
                    continue;
                }
            }
        }
        if (lm.is_processor_only) {
            const proc_jar = try fs_util.path.join(a, &.{ classes_root, try std.fmt.allocPrint(a, "proc_{d}.jar", .{m_idx}) });
            try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{mod_cls_dir}, .output_jar_path = proc_jar });
            if (lm.project_path.len > 0) try mod_jar_by_path.put(lm.project_path, proc_jar);
        } else {
            try compile_class_dirs.append(a, mod_cls_dir);
        }
    }
    if (local_mods_total > 0) {
        if (build_metrics) |m| {
            const st: metrics.TaskStatus = if (local_mods_cached == local_mods_total) .from_cache else .executed;
            m.recordTask(":app:compileLocalLibs", st, t_libs0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        }
    }

    // 8c. Compile :app sources (Kotlin + Java + BuildConfig)
    var app_ksp_res: ?[]const u8 = null;
    var app_kt: std.ArrayList([]const u8) = .empty;
    var app_java: std.ArrayList([]const u8) = .empty;
    try appendUniqueStr(a, &app_java, app_bc_path);
    for (try appSourceDirsWithOverrides(a, app.dir, v.source_sets, app.android.source_sets)) |sd| {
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
    // Directories Eldrag generated, which processors must see too.
    var generated_dirs: std.ArrayList([]const u8) = .empty;
    if (app.android.aidl_enabled) {
        const out = try fs_util.path.join(a, &.{ scratch.root_dir, "aidl", "app" });
        var dirs: std.ArrayList([]const u8) = .empty;
        for (0..v.source_sets.len + 1) |i| {
            try dirs.append(a, try fs_util.path.join(a, &.{ app.dir, "src", if (i == 0) "main" else v.source_sets[i - 1], "aidl" }));
        }
        const includes = try std.mem.concat(a, []const u8, &.{ dirs.items, aidl_includes.items });
        if (try codegen.compileAidl(a, gpa, io, aidl_bin, framework_aidl, dirs.items, includes, out)) |err| {
            return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "aidl failed:\n{s}", .{err}) };
        }
        try collectKtAndJava(a, gpa, io, out, &app_kt, &app_java);
        try generated_dirs.append(a, out);
    }
    if (app.android.view_binding_enabled) {
        const out = try fs_util.path.join(a, &.{ scratch.root_dir, "viewbinding", "app" });
        var res_dirs: std.ArrayList([]const u8) = .empty;
        for (0..v.source_sets.len + 1) |i| {
            try res_dirs.append(a, try fs_util.path.join(a, &.{ app.dir, "src", if (i == 0) "main" else v.source_sets[i - 1], "res" }));
        }
        try codegen.generateViewBindings(a, gpa, io, app_pkg, res_dirs.items, out);
        try collectKtAndJava(a, gpa, io, out, &app_kt, &app_java);
        try generated_dirs.append(a, out);
    }
    if (app.hasPlugin(.nav_safeargs)) {
        const out = try fs_util.path.join(a, &.{ scratch.root_dir, "safeargs", "app" });
        var res_dirs: std.ArrayList([]const u8) = .empty;
        for (0..v.source_sets.len + 1) |i| {
            try res_dirs.append(a, try fs_util.path.join(a, &.{ app.dir, "src", if (i == 0) "main" else v.source_sets[i - 1], "res" }));
        }
        if ((try plugins_mod.generateSafeArgs(a, gpa, io, app_pkg, res_dirs.items, out)) > 0) {
            try collectKtAndJava(a, gpa, io, out, &app_kt, &app_java);
            try generated_dirs.append(a, out);
        }
    }
    if (app.hasPlugin(.protobuf)) {
        const proto_dir = try fs_util.path.join(a, &.{ app.dir, "src", "main", "proto" });
        if (fs_util.dirExists(io, proto_dir)) {
            const pfiles = try fs_util.collectFilesSorted(gpa, io, proto_dir, ".proto");
            defer fs_util.freeStringList(gpa, pfiles);
            if (pfiles.len > 0) {
                var protoc_bin: ?[]const u8 = null;
                if (env_map) |em| {
                    if (em.get("PATH")) |path_env| {
                        var pit = std.mem.splitScalar(u8, path_env, ':');
                        while (pit.next()) |pdir| {
                            if (pdir.len == 0) continue;
                            const cand = try fs_util.path.join(a, &.{ pdir, "protoc" });
                            if (fs_util.fileExists(io, cand)) {
                                protoc_bin = cand;
                                break;
                            }
                        }
                    }
                }
                const bin = protoc_bin orelse return .{
                    .gpa = gpa,
                    .success = false,
                    .peak_scratch_bytes = scratch.measureBytes(),
                    .error_msg = try gpa.dupe(u8, "com.google.protobuf plugin requires `protoc` on PATH to compile .proto sources"),
                };
                const pb_java = try fs_util.path.join(a, &.{ scratch.root_dir, "protobuf", "java" });
                const pb_kt: ?[]const u8 = if (app.android.protobuf_kotlin) try fs_util.path.join(a, &.{ scratch.root_dir, "protobuf", "kotlin" }) else null;
                if (try plugins_mod.generateProtobuf(a, gpa, io, bin, &.{proto_dir}, pb_java, pb_kt, app.android.protobuf_lite)) |err| {
                    return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "protoc failed:\n{s}", .{err}) };
                }
                try collectKtAndJava(a, gpa, io, pb_java, &app_kt, &app_java);
                try generated_dirs.append(a, pb_java);
                if (pb_kt) |pk| {
                    try collectKtAndJava(a, gpa, io, pk, &app_kt, &app_java);
                    try generated_dirs.append(a, pk);
                }
            }
        }
    }

    if (app.android.sqldelight_databases.len > 0) {
        progress.step(":app:sqldelight");
        const t_sq0 = Io.Clock.awake.now(io);
        const sq_deps_dir = if (opts.storage_mode == .ephemeral)
            try fs_util.path.join(a, &.{ scratch.root_dir, "sqldelight-deps" })
        else
            try fs_util.path.join(a, &.{ scratch.root_dir, "sqldelight-tmp" });
        const sq_res = try sqldelight_mod.generateDatabases(a, gpa, io, .{
            .module_name = app.name,
            .module_dir = app.dir,
            .sqldelight_version = app.android.sqldelight_version,
            .databases = app.android.sqldelight_databases,
            .out_root_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "sqldelight", "app" }),
            .java_info = &toolchains.java,
            .storage_mode = opts.storage_mode,
            .cas = cas,
            .task_cas = task_cas,
            .deps_scratch_dir = sq_deps_dir,
            .repos = all_repos.items,
            .local_m2_dir = opts.local_m2_dir,
            .offline = opts.offline,
            .max_jobs = opts.max_jobs,
            .build_metrics = build_metrics,
        });
        if (build_metrics) |m| {
            const st: metrics.TaskStatus = if (sq_res.error_msg != null) .failed else if (sq_res.all_cached) .from_cache else .executed;
            m.recordTask(":app:sqldelight", st, t_sq0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        }
        if (sq_res.error_msg) |emsg| {
            defer gpa.free(emsg);
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = try std.fmt.allocPrint(gpa, "SQLDelight failed:\n{s}", .{emsg}),
            };
        }
        for (sq_res.out_dirs) |od| {
            try collectKtAndJava(a, gpa, io, od, &app_kt, &app_java);
            try generated_dirs.append(a, od);
        }
    }
    if (bindings) |b| {
        try collectKtAndJava(a, gpa, io, b.java_dir, &app_kt, &app_java);
        try generated_dirs.append(a, b.java_dir);
    }

    // After the libraries, so processors in :app can see their classes.
    const app_ksp_proj_jars = try resolveProcessorProjectJars(a, &mod_jar_by_path, try processorProjectPaths(a, app, .ksp));
    if (app_ksp_deps.items.len > 0 or app_ksp_proj_jars.len > 0) {
        var ksp_src_dirs: std.ArrayList([]const u8) = .empty;
        for (try appSourceDirs(a, app.dir, v.source_sets)) |sd| {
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
        for (generated_dirs.items) |gd| {
            if (fs_util.dirExists(io, gd)) try appendUniqueStr(a, &ksp_src_dirs, gd);
        }
        var job: ksp.KspJob = .{
            .module_name = app.name,
            .project_base_dir = app.dir,
            .kotlin_version = effective_kotlin_ver,
            .ksp_version = app.android.ksp_version orelse ksp.kspVersionForKotlin(effective_kotlin_ver),
            .processor_deps = app_ksp_deps.items,
            .extra_processor_jars = app_ksp_proj_jars,
            .src_dirs = ksp_src_dirs.items,
            .extra_sources = &.{app_bc_path},
            .extra_java_roots = &.{bc_root},
            .ap_options = app_args,
        };
        const ksp_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);
        progress.step(":app:ksp");
        const t_ksp0 = Io.Clock.awake.now(io);
        const ksp_failure = try runKsp(a, gpa, io, toolchains, opts, cas, &scratch, all_repos.items, &job, ksp_cp, &app_kt, &app_java, &app_ksp_res, build_metrics);
        if (build_metrics) |m| m.recordTask(":app:ksp", if (ksp_failure == null) .executed else .failed, t_ksp0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        if (ksp_failure) |err| {
            return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "KSP failed:\n{s}", .{err}) };
        }
    }

    const app_cls_dir = try fs_util.path.join(a, &.{ classes_root, "app" });
    const app_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);

    // The binding compiler sees Kotlin sources only through kapt.
    const app_kapt_proj_jars = try resolveProcessorProjectJars(a, &mod_jar_by_path, try processorProjectPaths(a, app, .kapt));
    const app_apt_proj_jars = try resolveProcessorProjectJars(a, &mod_jar_by_path, try processorProjectPaths(a, app, .annotation_processor));
    const binding_compiler: []const model.ExternalDep = if (bindings != null) &databinding.compiler else &.{};
    const app_with_kapt = app_kt.items.len > 0 and ((try processorDeps(a, app, .kapt)).len > 0 or app_kapt_proj_jars.len > 0 or bindings != null);
    const kapt_deps = try std.mem.concat(a, model.ExternalDep, &.{ try processorDeps(a, app, .kapt), if (app_with_kapt) binding_compiler else &.{} });
    const app_ext_processors = try resolveJars(a, gpa, io, cas, opts, if (app_with_kapt)
        try processorDeps(a, app, .annotation_processor)
    else
        try std.mem.concat(a, model.ExternalDep, &.{ try processorDeps(a, app, .annotation_processor), kapt_deps, binding_compiler }), all_repos.items, processor_eph_dir, build_metrics);
    const app_processors = try std.mem.concat(a, []const u8, &.{ app_ext_processors, app_apt_proj_jars, if (!app_with_kapt) app_kapt_proj_jars else &.{} });
    const app_ext_kapt: []const []const u8 = if (app_with_kapt) try resolveJars(a, gpa, io, cas, opts, kapt_deps, all_repos.items, processor_eph_dir, build_metrics) else &.{};
    const app_kapt: []const []const u8 = if (app_with_kapt) try std.mem.concat(a, []const u8, &.{ app_ext_kapt, app_kapt_proj_jars }) else &.{};
    const processor_args = if (bindings) |b| try std.mem.concat(a, manifest_merger.KeyVal, &.{ app_args, b.args }) else app_args;

    var app_cache_key: ?[64]u8 = null;
    var app_cache_hit = false;
    if (task_cas) |tcas| {
        progress.step(":app:compileKotlin");
        const t_ac0 = Io.Clock.awake.now(io);
        var aph = hash.Hasher.init();
        aph.updateTag("android:compileApp:v1");
        aph.updateStr(app.name);
        aph.updateStr(effective_kotlin_ver);
        aph.updateStr(app.kotlin.jvm_target orelse "17");
        aph.updateInt(u32, sdk.compile_sdk);
        aph.updateRaw(&unified_deps_hash);
        for (compile_abi_hashes.items) |ch| aph.updateRaw(&ch);
        for (app_plugin_jars) |pj| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(pj), pj);
        for (app_plugins.options) |o| aph.updateStr(o);
        try hashArgs(a, &aph, app_args, ws.root_dir);
        aph.updateStr(if (app.hasPlugin(.hilt)) "hilt" else "");
        if (bindings) |b| try task_cache.hashDirTreeFiltered(gpa, io, &aph, "layout-info", b.info_dir, null, &.{}, &.{});
        aph.updateInt(u64, @intCast(app_kt.items.len));
        for (app_kt.items) |kf| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(kf), kf);
        aph.updateInt(u64, @intCast(app_java.items.len));
        for (app_java.items) |jf| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(jf), jf);
        for (app_processors) |pj| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(pj), pj);
        for (app_kapt) |pj| task_cache.hashFileIfPresent(io, &aph, fs_util.path.basename(pj), pj);
        const ak = aph.finalHex();
        app_cache_key = ak;

        if (try task_cache.restoreCachedJar(tcas, gpa, &ak)) |hit_val| {
            var hit = hit_val;
            defer hit.deinit(gpa);
            try compile_class_dirs.append(a, try a.dupe(u8, hit.jar_path));
            try compile_class_hashes.append(a, hit.sha256);
            try compile_abi_hashes.append(a, jar_abi.hashJar(gpa, io, hit.jar_path) catch hit.sha256);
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

            if (app_kapt.len > 0) {
                progress.step(":app:kapt");
                const t_kapt0 = Io.Clock.awake.now(io);
                const err = try runKapt(a, gpa, io, toolchains, .{
                    .module_name = app.name,
                    .plugin_jars = kapt_plugin_jars,
                    .processors = app_kapt,
                    .classpath = app_cp,
                    .jvm_target = app.kotlin.jvm_target orelse "17",
                    .work_dir = try fs_util.path.join(a, &.{ gen_dir, "kapt", "app" }),
                    .args = processor_args,
                    .cwd = app.dir,
                }, &app_kt, &app_java, build_metrics);
                if (build_metrics) |m| m.recordTask(":app:kapt", if (err == null) .executed else .failed, t_kapt0.untilNow(io, .awake).toMilliseconds(), null) catch {};
                if (err) |e| return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "kapt failed:\n{s}", .{e}) };
            }

            progress.step(":app:compileKotlin");
            const t_kt0 = Io.Clock.awake.now(io);
            const app_kcp_deps = try processorDeps(a, app, .kotlin_compiler_plugin_classpath);
            const app_kcp_jars = if (app_kcp_deps.len > 0)
                try resolveJars(a, gpa, io, cas, opts, app_kcp_deps, all_repos.items, if (opts.storage_mode == .ephemeral) try fs_util.path.join(a, &.{ scratch.root_dir, "kcp" }) else null, build_metrics)
            else
                &.{};
            const all_app_plugin_jars = try std.mem.concat(a, []const u8, &.{ app_plugin_jars, app_kcp_jars });
            const kc_out = try kotlin_tc.compileKotlin(gpa, io, &toolchains.java, &toolchains.kotlin, .{
                .module_name = app.name,
                .kt_sources = app_kt.items,
                .java_sources = app_java.items,
                .output_dir = app_cls_dir,
                .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "app_kt.args" }),
                .classpath = app_cp,
                .jvm_target = app.kotlin.jvm_target orelse "17",
                .jvm_default = app.kotlin.jvm_default,
                .language_version = app.kotlin.language_version,
                .api_version = app.kotlin.api_version,
                .all_warnings_as_errors = app.kotlin.all_warnings_as_errors,
                .explicit_api_mode = app.kotlin.explicit_api_mode,
                .opt_in = app.kotlin.opt_in,
                .free_compiler_args = app.kotlin.free_compiler_args,
                .multiplatform = app.hasPlugin(.kotlin_multiplatform) or app.kotlin.is_multiplatform,
                .plugin_jars = all_app_plugin_jars,
                .plugin_options = app_plugins.options,
                .worker_cache_dir = if (opts.use_kotlin_worker and opts.storage_mode == .persistent_cas) (if (cas) |c| c.root_dir else null) else null,
                .env_map = env_map,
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
            progress.step(":app:compileJava");
            const t_jv0 = Io.Clock.awake.now(io);
            const jc_out = try java_tc.compileJava(gpa, io, &toolchains.java, .{
                .source_files = app_java.items,
                .output_dir = app_cls_dir,
                .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "app_java.args" }),
                .classpath = jcp.items,
                .source_compat = "17",
                .target_compat = "17",
                .processor_path = app_processors,
                .generated_dir = if (app_processors.len > 0) try fs_util.path.join(a, &.{ gen_dir, "apt", "app" }) else null,
                .no_processing = app_kapt.len > 0,
                .processor_args = processor_args,
                .compiler_args = app.java.compiler_args,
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

        if (app_ksp_res) |dir| try copyTree(a, gpa, io, dir, app_cls_dir);
        if (app.hasPlugin(.hilt)) {
            if (try hilt.transformDir(a, gpa, io, app_cls_dir)) |missing| {
                return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "{s} was not generated; declare the Hilt compiler with ksp or kapt", .{missing}) };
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
                    try compile_abi_hashes.append(a, jar_abi.hashJar(gpa, io, stored.jar_path) catch stored.sha256);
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

    if (opts.lint) {
        var res_dirs: std.ArrayList([]const u8) = .empty;
        for (0..v.source_sets.len + 1) |i| {
            try res_dirs.append(a, try fs_util.path.join(a, &.{ app.dir, "src", if (i == 0) "main" else v.source_sets[i - 1], "res" }));
        }
        var lint_libs: std.ArrayList(lint_mod.LibraryModule) = .empty;
        for (local_mods.items) |lm| {
            if (lm.is_processor_only or lm.dir.len == 0 or lm.namespace.len == 0) continue;
            try lint_libs.append(a, .{
                .name = lm.name,
                .manifest = lm.manifest_path,
                .source_dirs = lm.src_dirs,
                .resource_dirs = lm.res_dirs,
                .classpath = all_dep_jars_and_aars.items,
            });
        }
        const config = if (app.android.lint_config) |lc|
            try fs_util.resolvePath(a, app.dir, lc)
        else
            try fs_util.path.join(a, &.{ app.dir, "lint.xml" });
        const lint_rule_jars = try resolveJars(a, gpa, io, cas, opts, try processorDeps(a, app, .lint_checks), all_repos.items, processor_eph_dir, build_metrics);
        const sarif_report = if (app.android.lint_sarif_report) try std.fmt.allocPrint(a, "{s}/build/reports/lint-results-{s}.sarif", .{ app.dir, v.name }) else null;
        const xml_report = if (app.android.lint_xml_report) try std.fmt.allocPrint(a, "{s}/build/reports/lint-results-{s}.xml", .{ app.dir, v.name }) else null;
        const report = try std.fmt.allocPrint(a, "{s}/build/reports/lint-results-{s}.html", .{ app.dir, v.name });
        progress.step(":app:lint");
        const t_lt0 = Io.Clock.awake.now(io);
        const checked = try lint_mod.run(a, gpa, io, .{
            .sdk_root = sdk.sdk_root,
            .java_path = toolchains.java.java_path,
            .compile_sdk = sdk.compile_sdk,
            .manifest = app_manifest,
            .merged_manifest = merged_manifest,
            // Binding classes count as sources: lint does not look for resource uses in generated ones.
            .source_dirs = try std.mem.concat(a, []const u8, &.{ try appSourceDirs(a, app.dir, v.source_sets), &.{try fs_util.path.join(a, &.{ scratch.root_dir, "viewbinding", "app" })} }),
            .test_dirs = try testSourceDirs(a, app.dir, "test", v.source_sets),
            .generated_dirs = &.{
                bc_root,
                try fs_util.path.join(a, &.{ scratch.root_dir, "aidl", "app" }),
            },
            .resource_dirs = res_dirs.items,
            .classpath = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items),
            .library_modules = lint_libs.items,
            .config = if (fs_util.fileExists(io, config)) config else null,
            .baseline = if (app.android.lint_baseline) |b| try fs_util.resolvePath(a, app.dir, b) else null,
            .disable = app.android.lint_disable,
            .check_only = app.android.lint_check_only,
            .enable = app.android.lint_enable,
            .error_ids = app.android.lint_error,
            .warning_ids = app.android.lint_warning,
            .fatal_ids = app.android.lint_fatal,
            .sarif_report = sarif_report,
            .xml_report = xml_report,
            .lint_rule_jars = lint_rule_jars,
            .warnings_as_errors = app.android.lint_warnings_as_errors,
            .html_report = report,
            .work_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "lint" }),
            .env = env_map,
        });
        const passed = checked.clean or !app.android.lint_abort_on_error;
        if (build_metrics) |m| m.recordTask(":app:lint", if (passed) .executed else .failed, t_lt0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        if (!passed) return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "lint failed (report: {s}):\n{s}", .{ report, checked.output }) };
        if (!opts.quiet) {
            progress.write(std.mem.trim(u8, checked.output, " \r\n"));
            progress.note("Lint report: {s}", .{report});
        }
        return .{ .gpa = gpa, .success = true };
    }

    var assets_dirs: std.ArrayList(apk_packager.AssetsDirInput) = .empty;
    var asset_set = v.source_sets.len + 1;
    while (asset_set > 0) {
        asset_set -= 1;
        const set = if (asset_set == 0) "main" else v.source_sets[asset_set - 1];
        const app_assets = try fs_util.path.join(a, &.{ app.dir, "src", set, "assets" });
        if (aar_mod.dirHasAnyFile(gpa, io, app_assets)) try assets_dirs.append(a, .{ .dir_path = app_assets });
        for (app.android.source_sets) |sso| {
            if (!std.mem.eql(u8, sso.name, set)) continue;
            for (sso.assets_dirs) |ad| {
                const full = try fs_util.resolvePath(a, app.dir, ad);
                if (aar_mod.dirHasAnyFile(gpa, io, full)) try assets_dirs.append(a, .{ .dir_path = full });
            }
        }
    }
    for (opts.extra_assets_dirs) |ead| {
        if (aar_mod.dirHasAnyFile(gpa, io, ead)) {
            try assets_dirs.append(a, .{ .dir_path = ead });
        }
    }
    if (rn_bundle_assets_joined) |ead| {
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

    if (opts.unit_test) {
        var test_kt: std.ArrayList([]const u8) = .empty;
        var test_java: std.ArrayList([]const u8) = .empty;
        for (try testSourceDirs(a, app.dir, "test", v.source_sets)) |sd| {
            try collectKtAndJava(a, gpa, io, sd, &test_kt, &test_java);
        }
        if (test_kt.items.len == 0 and test_java.items.len == 0) {
            if (!opts.quiet) progress.note("[eldrag] No unit tests in {s}", .{try fs_util.path.join(a, &.{ app.dir, "src", "test" })});
            return .{ .gpa = gpa, .success = true };
        }
        const test_cls_dir = try fs_util.path.join(a, &.{ classes_root, "unit-test" });
        var main_cp_list: std.ArrayList([]const u8) = .empty;
        try main_cp_list.appendSlice(a, try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items));
        // Compile testFixtures from local Android library modules that enable testFixtures
        for (ws.projects.items) |*p| {
            if (!p.android.test_fixtures_enabled) continue;
            const tf_out = try fs_util.path.join(a, &.{ classes_root, try std.fmt.allocPrint(a, "testFixtures_{s}", .{p.name}) });
            var tf_kt: std.ArrayList([]const u8) = .empty;
            var tf_java: std.ArrayList([]const u8) = .empty;
            for ([_][]const u8{ "kotlin", "java" }) |lang| {
                try collectKtAndJava(a, gpa, io, try fs_util.path.join(a, &.{ p.dir, "src", "testFixtures", lang }), &tf_kt, &tf_java);
            }
            if (tf_kt.items.len == 0 and tf_java.items.len == 0) continue;
            if (try compileSources(a, gpa, io, toolchains, .{
                .name = p.name,
                .kt = tf_kt.items,
                .java = tf_java.items,
                .out_dir = tf_out,
                .classpath = main_cp_list.items,
                .friends = compile_class_dirs.items,
                .plugin_jars = app_plugin_jars,
                .plugin_options = app_plugins.options,
                .jvm_target = p.kotlin.jvm_target orelse "17",
                .work_dir = gen_dir,
                .cwd = p.dir,
            }, opts, effective_kotlin_ver, kotlin_eph_dir, needs_exact_kotlin, cas, build_metrics)) |msg| {
                return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "testFixtures compilation failed in {s}:\n{s}", .{ p.path, msg }) };
            }
            try main_cp_list.append(a, tf_out);
        }
        const main_cp = main_cp_list.items;
        const failed = try compileSources(a, gpa, io, toolchains, .{
            .name = app.name,
            .kt = test_kt.items,
            .java = test_java.items,
            .out_dir = test_cls_dir,
            .classpath = main_cp,
            .friends = compile_class_dirs.items,
            .plugin_jars = app_plugin_jars,
            .plugin_options = app_plugins.options,
            .jvm_target = app.kotlin.jvm_target orelse "17",
            .work_dir = gen_dir,
            .cwd = app.dir,
        }, opts, effective_kotlin_ver, kotlin_eph_dir, needs_exact_kotlin, cas, build_metrics);
        if (failed) |msg| return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "unit test compilation failed:\n{s}", .{msg}) };

        // android.jar goes last: it only holds stubs, so real classes must win.
        const mockable_jar = try fs_util.path.join(a, &.{ scratch.root_dir, "mockable-android.jar" });
        try mockable.write(gpa, io, sdk.android_jar, mockable_jar, app.android.unit_tests_return_defaults);
        var run_cp: std.ArrayList([]const u8) = .empty;
        try run_cp.append(a, test_cls_dir);
        try run_cp.append(a, try fs_util.path.join(a, &.{ app.dir, "src", "test", "resources" }));
        for (main_cp) |c| {
            if (!std.mem.eql(u8, c, sdk.android_jar)) try run_cp.append(a, c);
        }
        try run_cp.append(a, mockable_jar);
        if (app.android.unit_tests_include_resources) {
            // What Robolectric reads to find the app. Like AGP's, the resource APK carries the assets too.
            const test_ap = try fs_util.path.join(a, &.{ scratch.root_dir, "apk-for-local-test.ap_" });
            try apk_packager.packageAlignedApk(gpa, io, .{
                .ap_path = ap_path,
                .dex_files = &.{},
                .assets_dirs = assets_dirs.items,
                .output_unsigned_apk_path = test_ap,
            });
            const config_root = try fs_util.path.join(a, &.{ scratch.root_dir, "test-config" });
            try fs_util.writeFile(io, try fs_util.path.join(a, &.{ config_root, "com", "android", "tools", "test_config.properties" }), try std.fmt.allocPrint(a,
                \\android_merged_manifest={s}
                \\android_merged_assets={s}
                \\android_resource_apk={s}
                \\android_custom_package={s}
                \\
            , .{ merged_manifest, try fs_util.path.join(a, &.{ app.dir, "src", "main", "assets" }), test_ap, app_pkg }));
            try run_cp.append(a, config_root);
        }
        progress.step(":app:unitTest");
        const t_ut0 = Io.Clock.awake.now(io);
        const ut_report_dir = try std.fmt.allocPrint(a, "{s}/build/test-results/test{s}UnitTest", .{ app.dir, try capitalized(a, v.name) });
        const ran = try java_tc.runTests(gpa, io, &toolchains.java, .{
            .test_class_dirs = &.{test_cls_dir},
            .classpath = run_cp.items,
            .cwd = app.dir,
            .jvm_args = app.java.test_jvm_args,
            .system_properties = app.java.test_system_properties,
            .environment = app.java.test_environment,
            .filters = opts.test_filters,
            .include_tags = app.java.test_include_tags,
            .exclude_tags = app.java.test_exclude_tags,
            .jacoco_agent_jar = app.java.jacoco_agent_jar,
            .jacoco_destfile = if (app.java.jacoco_agent_jar != null) try std.fmt.allocPrint(a, "{s}/build/jacoco/test{s}UnitTest.exec", .{ app.dir, try capitalized(a, v.name) }) else null,
            .work_dir = gen_dir,
            .report_dir = ut_report_dir,
        }, build_metrics);
        defer gpa.free(ran.output);
        if (build_metrics) |m| m.recordTask(":app:unitTest", if (ran.success) .executed else .failed, t_ut0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        if (!ran.success) return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "unit tests failed:\n{s}", .{ran.output}) };
        if (!opts.quiet) progress.write(std.mem.trim(u8, ran.output, " \r\n"));
        return .{ .gpa = gpa, .success = true };
    }

    var test_dex: []const []const u8 = &.{};
    if (opts.device_test) {
        if (enable_r8) return .{ .gpa = gpa, .success = false, .error_msg = try gpa.dupe(u8, "instrumented tests need an unminified variant") };
        var test_kt: std.ArrayList([]const u8) = .empty;
        var test_java: std.ArrayList([]const u8) = .empty;
        for (try testSourceDirs(a, app.dir, "androidTest", v.source_sets)) |sd| {
            try collectKtAndJava(a, gpa, io, sd, &test_kt, &test_java);
        }
        for (ws.projects.items) |*p| {
            if (!p.hasPlugin(.android_test)) continue;
            if (p.android.target_project_path) |tp| {
                if (!std.mem.eql(u8, tp, app.path)) continue;
            }
            for ([_][]const u8{ "java", "kotlin" }) |lang| {
                try collectKtAndJava(a, gpa, io, try fs_util.path.join(a, &.{ p.dir, "src", "main", lang }), &test_kt, &test_java);
            }
        }
        if (test_kt.items.len == 0 and test_java.items.len == 0) {
            if (!opts.quiet) progress.note("[eldrag] No instrumented tests in {s}", .{try fs_util.path.join(a, &.{ app.dir, "src", "androidTest" })});
            return .{ .gpa = gpa, .success = true };
        }
        const test_cls_dir = try fs_util.path.join(a, &.{ classes_root, "android-test" });
        const main_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);
        const failed = try compileSources(a, gpa, io, toolchains, .{
            .name = app.name,
            .kt = test_kt.items,
            .java = test_java.items,
            .out_dir = test_cls_dir,
            .classpath = main_cp,
            .friends = compile_class_dirs.items,
            .plugin_jars = app_plugin_jars,
            .plugin_options = app_plugins.options,
            .jvm_target = app.kotlin.jvm_target orelse "17",
            .work_dir = gen_dir,
            .cwd = app.dir,
        }, opts, effective_kotlin_ver, kotlin_eph_dir, needs_exact_kotlin, cas, build_metrics);
        if (failed) |msg| return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "instrumented test compilation failed:\n{s}", .{msg}) };
        switch (try device_test.dexClasses(a, gpa, io, .{
            .java_path = toolchains.java.java_path,
            .d8_jar = sdk.d8_jar_path,
            .android_jar = sdk.android_jar,
            .min_sdk = min_sdk,
            .classes_dir = test_cls_dir,
            .classpath = main_cp,
            .out_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "android-test-dex" }),
        })) {
            .ok => |files| test_dex = files,
            .failed => |msg| return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "dexing the instrumented tests failed:\n{s}", .{msg}) },
        }
    }

    if (opts.storage_mode == .ephemeral) {
        scratch.discardSubDir("kotlin-compiler");
    }

    // 9. Compile/shrink all classes & JARs into DEX via R8 (release/minify) or D8 (+ L8 if coreLibraryDesugaring is on)
    var desugar_jars: []const []const u8 = &.{};
    var desugar_json_path: ?[]const u8 = null;
    var desugar_pg_out: ?[]const u8 = null;
    var desugar_hash: [64]u8 = @splat('0');
    if (desugaring_enabled and desugar_deps.items.len > 0) {
        const ds_eph = if (opts.storage_mode == .ephemeral) try fs_util.path.join(a, &.{ scratch.root_dir, "desugar-deps" }) else null;
        desugar_jars = try resolveJars(a, gpa, io, cas, opts, desugar_deps.items, all_repos.items, ds_eph, build_metrics);
        const dj_target = try fs_util.path.join(a, &.{ scratch.root_dir, "desugar.json" });
        if (try dex.extractDesugarConfigJson(gpa, io, desugar_jars, dj_target)) |found_dj| {
            defer gpa.free(found_dj);
            desugar_json_path = try a.dupe(u8, found_dj);
            if (enable_r8) desugar_pg_out = try fs_util.path.join(a, &.{ scratch.root_dir, "desugar-keep.pro" });
            var dsh = hash.Hasher.init();
            task_cache.hashFileIfPresent(io, &dsh, "desugar.json", found_dj);
            for (desugar_jars) |dj| task_cache.hashFileIfPresent(io, &dsh, fs_util.path.basename(dj), dj);
            desugar_hash = dsh.finalHex();
        }
    }

    var dex_inputs: std.ArrayList([]const u8) = .empty;
    for (compile_class_dirs.items) |cd| try dex_inputs.append(a, cd);
    for (all_dep_jars_and_aars.items) |jp| try dex_inputs.append(a, jp);

    // Java resources, highest priority first: the variant's source sets, main, then libraries.
    var java_res_dirs: std.ArrayList([]const u8) = .empty;
    var set_index = v.source_sets.len + 1;
    while (set_index > 0) {
        set_index -= 1;
        const set = if (set_index == 0) "main" else v.source_sets[set_index - 1];
        const dir = try fs_util.path.join(a, &.{ app.dir, "src", set, "resources" });
        if (fs_util.dirExists(io, dir)) try java_res_dirs.append(a, dir);
    }
    for (local_mods.items) |lm| {
        if (lm.dir.len == 0) continue;
        const dir = try fs_util.path.join(a, &.{ lm.dir, "src", "main", "resources" });
        if (fs_util.dirExists(io, dir)) try java_res_dirs.append(a, dir);
    }
    // R8 rewrites service files to match what it renames, so it has to see them.
    if (enable_r8) try dex_inputs.appendSlice(a, java_res_dirs.items);
    const mapping_path = try fs_util.path.join(a, &.{ scratch.root_dir, "mapping.txt" });

    const dex_out_dir = try scratch.subDir("dex");
    defer gpa.free(dex_out_dir);
    const dex_stage = try scratch.subDir("dex-stage");
    defer gpa.free(dex_stage);

    // Like AGP, only builds that are not debuggable carry a baseline profile.
    var profile: ?[]const u8 = null;
    var profgen: []const u8 = "";
    if (!v.debuggable) {
        const merged = try fs_util.path.join(a, &.{ scratch.root_dir, "baseline-prof.txt" });
        var library_dirs: std.ArrayList([]const u8) = .empty;
        for (local_mods.items) |lm| {
            if (lm.dir.len > 0) try library_dirs.append(a, lm.dir);
        }
        var aar_dirs: std.ArrayList([]const u8) = .empty;
        for (extracted_aars) |ea| try aar_dirs.append(a, ea.extract_dir);
        if (try baseline.merge(a, gpa, io, .{ .app_dir = app.dir, .source_sets = v.source_sets, .variant = v.name, .library_dirs = library_dirs.items, .aar_dirs = aar_dirs.items }, merged)) {
            if (try baseline.findProfgen(a, io, sdk.sdk_root)) |tool| {
                profile = merged;
                profgen = tool;
            } else if (!opts.quiet) {
                progress.note("warning: the baseline profile is not compiled; install the SDK's command-line tools for profgen", .{});
            }
        }
    }
    const renamed_profile = try fs_util.path.join(a, &.{ scratch.root_dir, "baseline-prof.r8.txt" });
    // AGP 8 runs R8 in full mode unless gradle.properties says otherwise.
    const full_mode_setting = try signing.value(a, .{ .io = io, .env = env_map, .cli_props = &ws.cli_properties, .root_dir = ws.root_dir, .module_dir = app.dir }, .{ .from = .gradle_property, .key = "android.enableR8.fullMode" });
    const pg_compat = full_mode_setting != null and std.mem.eql(u8, std.mem.trim(u8, full_mode_setting.?, " \r"), "false");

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
        for (v.proguard_files) |apf| {
            const rp = if (fs_util.path.isAbsolute(apf)) apf else try fs_util.path.join(a, &.{ app.dir, apf });
            if (fs_util.fileExists(io, rp)) try appendUniqueStr(a, &pg_rules, rp);
        }
        const default_app_pg = try fs_util.path.join(a, &.{ app.dir, "proguard-rules.pro" });
        if (fs_util.fileExists(io, default_app_pg)) try appendUniqueStr(a, &pg_rules, default_app_pg);
        for (opts.extra_proguard_files) |epf| {
            const rp = if (fs_util.fileExists(io, epf) or fs_util.path.isAbsolute(epf)) epf else try fs_util.path.join(a, &.{ app.dir, epf });
            if (fs_util.fileExists(io, rp)) try appendUniqueStr(a, &pg_rules, rp);
        }

        const uses_libs = try dex.collectManifestUsesLibraries(a, io, merged_manifest);
        var r8_extra_libs: std.ArrayList([]const u8) = .empty;
        var uses_lib_dontwarn: std.ArrayList(u8) = .empty;
        const opt_dir = try fs_util.path.join(a, &.{ fs_util.path.dirname(sdk.android_jar) orelse "", "optional" });
        for (uses_libs) |lib_name| {
            const opt_jar = try fs_util.path.join(a, &.{ opt_dir, try std.fmt.allocPrint(a, "{s}.jar", .{lib_name}) });
            if (fs_util.fileExists(io, opt_jar)) {
                try appendUniqueStr(a, &r8_extra_libs, opt_jar);
            } else {
                try uses_lib_dontwarn.print(a, "-dontwarn {s}.**\n", .{lib_name});
            }
        }
        if (uses_lib_dontwarn.items.len > 0) {
            const dw_path = try fs_util.path.join(a, &.{ gen_dir, "uses-library-dontwarn.pro" });
            try fs_util.writeFileAtomic(gpa, io, dw_path, uses_lib_dontwarn.items);
            try appendUniqueStr(a, &pg_rules, dw_path);
        }

        progress.step(":app:r8Shrink");
        const t_r80 = Io.Clock.awake.now(io);
        var r8_cache_key: ?[64]u8 = null;
        if (task_cas != null) {
            var rh = hash.Hasher.init();
            rh.updateTag("android:r8Shrink:v2");
            for (java_res_dirs.items) |dir| try task_cache.hashDirTreeFiltered(gpa, io, &rh, "java_res", dir, null, &.{}, &.{});
            rh.updateInt(u8, if (pg_compat) 1 else 0);
            if (profile) |path| task_cache.hashFileIfPresent(io, &rh, "art_profile", path);
            rh.updateInt(u32, min_sdk);
            rh.updateInt(u32, sdk.compile_sdk);
            rh.updateInt(u8, if (is_debug) 1 else 0);
            rh.updateInt(u8, if (opts.obfuscate) 1 else 0);
            rh.updateInt(u8, if (enable_shrink_resources) 1 else 0);
            rh.updateRaw(&unified_deps_hash);
            if (desugar_json_path != null) rh.updateRaw(&desugar_hash);
            if (opts.bundle) rh.updateTag("aab");
            for (compile_class_hashes.items) |ch| rh.updateRaw(&ch);
            for (pg_rules.items) |pf| task_cache.hashFileIfPresent(io, &rh, fs_util.path.basename(pf), pf);
            for (r8_extra_libs.items) |el| task_cache.hashFileIfPresent(io, &rh, fs_util.path.basename(el), el);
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
                if (r8_ok and profile != null) {
                    const cached = try fs_util.path.join(a, &.{ r8_restore_stage, "baseline-prof.r8.txt" });
                    if (fs_util.fileExists(io, cached)) _ = try fs_util.hardLinkOrCopy(io, cached, renamed_profile) else r8_ok = false;
                }
                if (r8_ok) {
                    const cached_mapping = try fs_util.path.join(a, &.{ r8_restore_stage, "mapping.txt" });
                    if (fs_util.fileExists(io, cached_mapping)) _ = try fs_util.hardLinkOrCopy(io, cached_mapping, mapping_path) else r8_ok = false;
                }
                if (r8_ok) {
                    const cached_res = try fs_util.path.join(a, &.{ r8_restore_stage, "java-res" });
                    if (fs_util.dirExists(io, cached_res)) try copyTree(a, gpa, io, cached_res, dex_out_dir);
                    const dex_rels = try fs_util.collectFilesSorted(gpa, io, r8_restore_stage, ".dex");
                    defer fs_util.freeStringList(gpa, dex_rels);
                    if (dex_rels.len > 0) {
                        for (dex_rels) |dr| {
                            if (std.mem.indexOfScalar(u8, dr, '/') != null) continue;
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
            .pg_compat = pg_compat,
            .art_profile = if (profile) |path| .{ path, renamed_profile } else null,
            .obfuscate = opts.obfuscate,
            .input_jars_and_dirs = dex_inputs.items,
            .proguard_files = pg_rules.items,
            .extra_lib_jars = r8_extra_libs.items,
            .android_resources_in = if (enable_shrink_resources) proto_ap_path else null,
            .android_resources_out = if (!enable_shrink_resources) null else if (opts.bundle) ap_path else shrunk_proto_ap,
            .pg_map_output = mapping_path,
            .desugared_lib_json = desugar_json_path,
            .desugared_lib_pg_conf_output = desugar_pg_out,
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
            progress.step(":app:aapt2Convert");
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
                if (fs_util.fileExists(io, mapping_path)) try r8_entries.append(a, .{ .rel_path = "mapping.txt", .abs_path = mapping_path });
                const outputs = try fs_util.collectFilesSorted(gpa, io, dex_out_dir, null);
                defer fs_util.freeStringList(gpa, outputs);
                for (outputs) |rel| {
                    if (std.mem.indexOfScalar(u8, rel, '/') == null and std.mem.endsWith(u8, rel, ".dex")) continue;
                    try r8_entries.append(a, .{
                        .rel_path = try std.fmt.allocPrint(a, "java-res/{s}", .{rel}),
                        .abs_path = try fs_util.path.join(a, &.{ dex_out_dir, rel }),
                    });
                }
                if (profile != null and fs_util.fileExists(io, renamed_profile)) {
                    try r8_entries.append(a, .{ .rel_path = "baseline-prof.r8.txt", .abs_path = renamed_profile });
                }
                task_cache.storeFilesAction(tcas, gpa, ":app:r8Shrink", &rk, r8_entries.items) catch {};
            }
        }
        break :blk r8_out;
    } else blk: {
        progress.step(":app:d8Dex");
        const t_dx0 = Io.Clock.awake.now(io);
        var dex_cache_key: ?[64]u8 = null;
        if (task_cas) |tcas| {
            var dh = hash.Hasher.init();
            dh.updateTag("android:d8Dex:v1");
            dh.updateInt(u32, min_sdk);
            dh.updateInt(u32, sdk.compile_sdk);
            dh.updateInt(u8, if (is_debug) 1 else 0);
            dh.updateRaw(&unified_deps_hash);
            if (desugar_json_path != null) dh.updateRaw(&desugar_hash);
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

            // Tier 2: per-JAR / bucketed pre-dexing + parallel D8 + DEX merge
            if (all_dep_jars_and_aars.items.len > 0 and compile_class_dirs.items.len > 0) {
                var dep_bucket_inputs = try a.alloc(dex.DepBucketInput, all_dep_jars_and_aars.items.len);
                for (all_dep_jars_and_aars.items, all_dep_jar_shas.items, 0..) |jp, jsha, bi| {
                    dep_bucket_inputs[bi] = .{ .jar_path = jp, .sha256 = jsha };
                }
                const buckets_dir = try fs_util.path.join(a, &.{ dex_stage, "dep-buckets" });
                const pre_dexed = try dex.preDexDepBucketsParallel(gpa, io, tcas, .{
                    .java_path = toolchains.java.java_path,
                    .sdk = &sdk,
                    .min_sdk = min_sdk,
                    .debug = is_debug,
                    .desugared_lib_json = desugar_json_path,
                    .desugar_hash = if (desugar_json_path != null) &desugar_hash else null,
                    .deps = dep_bucket_inputs,
                    .all_classpath_jars = all_dep_jars_and_aars.items,
                    .scratch_dir = buckets_dir,
                    .cwd = app.dir,
                    .max_jobs = opts.max_jobs,
                }, build_metrics);
                if (pre_dexed) |bucket_zips| {
                    defer fs_util.freeStringList(gpa, bucket_zips);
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
                        .desugared_lib_json = desugar_json_path,
                        .output_dex_dir = dex_out_dir,
                        .output_zip_path = app_dex_zip,
                        .scratch_dir = app_stage,
                        .cwd = app.dir,
                    }, build_metrics);
                    defer app_d8.deinit(gpa);

                    if (app_d8.success and fs_util.fileExists(io, app_dex_zip)) {
                        var merge_inputs: std.ArrayList([]const u8) = .empty;
                        try merge_inputs.append(a, app_dex_zip);
                        for (bucket_zips) |bz| try merge_inputs.append(a, bz);
                        const merge_stage = try fs_util.path.join(a, &.{ dex_stage, "merge-stage" });
                        var merge_d8 = try dex.compileToDex(gpa, io, .{
                            .java_path = toolchains.java.java_path,
                            .sdk = &sdk,
                            .min_sdk = min_sdk,
                            .debug = is_debug,
                            .intermediate = false,
                            .input_jars_and_dirs = merge_inputs.items,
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
            .desugared_lib_json = desugar_json_path,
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

    var all_dex_files: std.ArrayList([]const u8) = .empty;
    try all_dex_files.appendSlice(a, dex_res.dex_files);
    if (desugar_json_path) |dlj| {
        const l8_out_dir = try scratch.subDir("l8-dex");
        defer gpa.free(l8_out_dir);
        const l8_stage = try scratch.subDir("l8-stage");
        defer gpa.free(l8_stage);
        progress.step(":app:l8DexDesugaring");
        const t_l8 = Io.Clock.awake.now(io);
        var l8_res = try dex.compileDesugaredLibWithL8(gpa, io, .{
            .java_path = toolchains.java.java_path,
            .sdk = &sdk,
            .min_sdk = min_sdk,
            .debug = is_debug,
            .desugared_lib_json = dlj,
            .desugar_jars = desugar_jars,
            .pg_conf_path = desugar_pg_out,
            .output_dex_dir = l8_out_dir,
            .scratch_dir = l8_stage,
            .cwd = app.dir,
        }, build_metrics);
        defer l8_res.deinit(gpa);
        if (build_metrics) |m| m.recordTask(":app:l8DexDesugaring", if (l8_res.success) .executed else .failed, t_l8.untilNow(io, .awake).toMilliseconds(), null) catch {};
        if (!l8_res.success) {
            return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "L8 coreLibraryDesugaring failed:\n{s}", .{l8_res.output}) };
        }
        for (l8_res.dex_files) |ldf| {
            const idx = all_dex_files.items.len + 1;
            const renamed = try fs_util.path.join(a, &.{ dex_out_dir, try std.fmt.allocPrint(a, "classes{d}.dex", .{idx}) });
            try fs_util.copyFileCreatingParents(io, ldf, renamed);
            try all_dex_files.append(a, renamed);
        }
    }

    // Use-and-throw: discard generated Java/R/class/codegen/KSP dirs immediately after dexing!
    scratch.discardSubDir("gen");
    scratch.discardSubDir("classes");
    scratch.discardSubDir("rn-codegen");
    scratch.discardSubDir("ksp");

    // Join background NDK CMake/Ninja/ndk-build thread before stripping/packaging.
    if (ndk_thread) |t| {
        t.join();
        ndk_thread = null;
        if (opts.storage_mode != .persistent_cas) {
            scratch.discardSubDir("prefab");
            scratch.discardSubDir("cmake-shims");
        }
        if (!ndk_cmake_res.success) {
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = try gpa.dupe(u8, ndk_cmake_res.error_output orelse "NDK CMake build failed"),
            };
        }
        if (!ndk_build_res.success) {
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = try gpa.dupe(u8, ndk_build_res.error_output orelse "NDK ndk-build failed"),
            };
        }
        var prepended: std.ArrayList(apk_packager.NativeLibInput) = .empty;
        var seen_ndk = std.StringHashMap(void).init(a);
        for (ndk_cmake_res.native_libs) |nl| {
            if (!abiAllowed(effective_abis, abiFromArchivePath(nl.archive_path))) continue;
            if (isExcludedNativeLib(effective_excludes.items, nl.archive_path)) continue;
            if (!seen_ndk.contains(nl.archive_path)) {
                try seen_ndk.put(nl.archive_path, {});
                try prepended.append(a, nl);
            }
        }
        for (ndk_build_res.native_libs) |nl| {
            if (!abiAllowed(effective_abis, abiFromArchivePath(nl.archive_path))) continue;
            if (isExcludedNativeLib(effective_excludes.items, nl.archive_path)) continue;
            if (!seen_ndk.contains(nl.archive_path)) {
                try seen_ndk.put(nl.archive_path, {});
                try prepended.append(a, nl);
            }
        }
        if (prepended.items.len > 0) {
            var merged: std.ArrayList(apk_packager.NativeLibInput) = .empty;
            for (prepended.items) |nl| try merged.append(a, nl);
            var dropped_before_aar: usize = 0;
            for (native_libs.items, 0..) |nl, idx| {
                if (seen_ndk.contains(nl.archive_path)) {
                    if (idx < aar_jni_start) dropped_before_aar += 1;
                    continue;
                }
                try merged.append(a, nl);
            }
            already_stripped_count = prepended.items.len;
            aar_jni_start = aar_jni_start + prepended.items.len - dropped_before_aar;
            native_libs = merged;
        }
    }

    // 10. Strip native .so libraries + collect assets (the libraries were gathered before resources)
    if (opts.strip_native_libs) {
        if (sdk.llvm_strip_path) |strip_bin| {
            if (native_libs.items.len > already_stripped_count) {
                var strip_targets: std.ArrayList(ndk_cmake.StripTarget) = .empty;
                for (already_stripped_count..native_libs.items.len) |idx| {
                    var keep_unstripped = false;
                    for (app.android.packaging.do_not_strip) |dns| {
                        if (apk_packager.antMatch(dns, native_libs.items[idx].archive_path)) {
                            keep_unstripped = true;
                            break;
                        }
                    }
                    if (keep_unstripped) continue;
                    try strip_targets.append(a, .{
                        .archive_path = native_libs.items[idx].archive_path,
                        .src_path = native_libs.items[idx].file_path,
                        .in_place = idx >= aar_jni_start, // ONLY scratch AAR libs are stripped in-place
                    });
                }
                if (strip_targets.items.len > 0) {
                    const jni_stripped_dir = try scratch.subDir("jni-stripped");
                    defer gpa.free(jni_stripped_dir);
                    progress.step(":app:stripNativeLibs");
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
                    var si: usize = 0;
                    for (already_stripped_count..native_libs.items.len) |idx| {
                        var keep_unstripped = false;
                        for (app.android.packaging.do_not_strip) |dns| {
                            if (apk_packager.antMatch(dns, native_libs.items[idx].archive_path)) {
                                keep_unstripped = true;
                                break;
                            }
                        }
                        if (keep_unstripped) continue;
                        native_libs.items[idx].file_path = try a.dupe(u8, stripped_paths[si]);
                        si += 1;
                    }
                }
            }
        }
    }

    // Collect assets (app highest priority -> extra -> local libs -> AARs)
    const profile_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "profile" });
    if (profile) |path| {
        progress.step(":app:compileArtProfile");
        const t_bp0 = Io.Clock.awake.now(io);
        const failed = try baseline.compile(a, gpa, io, profgen, if (enable_r8) renamed_profile else path, dex_res.dex_files, profile_dir, env_map);
        if (build_metrics) |m| m.recordTask(":app:compileArtProfile", if (failed == null) .executed else .failed, t_bp0.untilNow(io, .awake).toMilliseconds(), null) catch {};
        if (failed) |msg| return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "profgen failed:\n{s}", .{msg}) };
        // A bundle carries it as metadata instead, and Play installs it.
        if (!opts.bundle) try assets_dirs.append(a, .{ .dir_path = profile_dir });
    }

    // 11. Aligned streaming APK packaging (DEFLATE dex/assets, 16 KiB STORE .so)
    const unsigned_apk = try fs_util.path.join(a, &.{ scratch.root_dir, if (opts.bundle) "base.zip" else "app-unsigned.apk" });
    progress.step(if (opts.bundle) ":app:packageModule" else ":app:packageApk");
    const t_pk0 = Io.Clock.awake.now(io);
    // R8's output already holds every Java resource, renamed to match its DEX.
    var resource_dirs: std.ArrayList([]const u8) = .empty;
    var resource_jars: std.ArrayList([]const u8) = .empty;
    if (enable_r8) {
        try resource_dirs.append(a, dex_out_dir);
    } else {
        try resource_dirs.appendSlice(a, java_res_dirs.items);
        for (compile_class_dirs.items) |cd| {
            if (fs_util.fileExists(io, cd)) try resource_jars.append(a, cd) else try resource_dirs.append(a, cd);
        }
        try resource_jars.appendSlice(a, all_dep_jars_and_aars.items);
    }
    var pack_opts: apk_packager.PackageApkOptions = .{
        .ap_path = ap_path,
        .dex_files = all_dex_files.items,
        .native_libs = native_libs.items,
        .assets_dirs = assets_dirs.items,
        .resource_jars = resource_jars.items,
        .resource_dirs = resource_dirs.items,
        .output_unsigned_apk_path = unsigned_apk,
        .compress_dex = app.android.packaging.dex_use_legacy_packaging orelse opts.compress_dex,
        .compress_assets = opts.compress_dex,
        .compress_native_libs = app.android.packaging.jni_use_legacy_packaging orelse false,
        .release_compression = !is_debug,
        .bundle_module = opts.bundle,
        .excludes = app.android.packaging_excludes,
        .merges = app.android.packaging.merges,
        .no_compress_exts = app.android.android_resources.no_compress,
    };
    // `splits.abi` gives one APK per ABI (and a universal one if asked); a bundle splits by itself.
    var targets: std.ArrayList(SplitTarget) = .empty;
    const abi_splits: ?model.AbiSplits = if (opts.bundle) null else app.android.abi_splits;
    if (abi_splits) |sp| {
        if (sp.universal) {
            try apk_packager.packageAlignedApk(gpa, io, pack_opts);
            try targets.append(a, .{ .label = "universal", .unsigned = unsigned_apk });
        }
        for (sp.abis) |abi| {
            if (!abiAllowed(effective_abis, abi)) continue;
            var own: std.ArrayList(apk_packager.NativeLibInput) = .empty;
            for (native_libs.items) |nl| {
                if (std.mem.eql(u8, abiFromArchivePath(nl.archive_path), abi)) try own.append(a, nl);
            }
            if (own.items.len == 0) {
                if (!opts.quiet) progress.note("[eldrag] No native libraries for {s}; no split APK for it", .{abi});
                continue;
            }
            pack_opts.native_libs = own.items;
            pack_opts.output_unsigned_apk_path = try fs_util.path.join(a, &.{ scratch.root_dir, try std.fmt.allocPrint(a, "app-unsigned-{s}.apk", .{abi}) });
            try apk_packager.packageAlignedApk(gpa, io, pack_opts);
            try targets.append(a, .{ .label = abi, .unsigned = pack_opts.output_unsigned_apk_path });
        }
    }
    if (targets.items.len == 0) {
        try apk_packager.packageAlignedApk(gpa, io, pack_opts);
        try targets.append(a, .{ .label = "", .unsigned = unsigned_apk });
    }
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

    // 11b. `.aab`: build optional dynamic feature / asset pack module zips, then bundletool
    var unsigned_out: []const u8 = targets.items[0].unsigned;
    if (opts.bundle) {
        var extra_bundle_zips: std.ArrayList([]const u8) = .empty;
        for (app.android.dynamic_features) |df_path| {
            const df_proj = ws.findProject(df_path) orelse continue;
            const df_work = try fs_util.path.join(a, &.{ scratch.root_dir, "dyn", df_proj.name });
            try fs_util.createDirPath(io, df_work);
            const df_ns = df_proj.android.namespace orelse try std.fmt.allocPrint(a, "{s}.{s}", .{ application_id, df_proj.name });
            const df_mf = try fs_util.path.join(a, &.{ df_proj.dir, "src", "main", "AndroidManifest.xml" });
            const df_mf_out = try fs_util.path.join(a, &.{ df_work, "AndroidManifest.xml" });
            if (fs_util.fileExists(io, df_mf)) {
                try manifest_merger.mergeManifests(gpa, io, .{
                    .app_manifest_path = df_mf,
                    .application_id = application_id,
                    .namespace = df_ns,
                    .min_sdk = min_sdk,
                    .target_sdk = target_sdk,
                    .output_path = df_mf_out,
                });
            } else {
                try fs_util.writeFileAtomic(gpa, io, df_mf_out, try std.fmt.allocPrint(a,
                    \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" xmlns:dist="http://schemas.android.com/apk/distribution" package="{s}" split="{s}">
                    \\  <dist:module dist:instant="false" dist:title="{s}"><dist:delivery><dist:on-demand/></dist:delivery><dist:fusing dist:include="true"/></dist:module>
                    \\</manifest>
                , .{ application_id, df_proj.name, df_proj.name }));
            }
            const df_ap = try fs_util.path.join(a, &.{ df_work, "feat.proto.ap_" });
            const df_res_dir = try fs_util.path.join(a, &.{ df_proj.dir, "src", "main", "res" });
            var df_res_in: std.ArrayList(resources.ResourceDirInput) = .empty;
            if (fs_util.dirExists(io, df_res_dir)) try df_res_in.append(a, .{ .dir_path = df_res_dir, .label = df_proj.name });
            const df_r_out = try resources.compileAndLinkResources(gpa, io, .{
                .sdk = &sdk,
                .res_dirs = df_res_in.items,
                .merged_manifest_path = df_mf_out,
                .application_package = df_ns,
                .min_sdk = min_sdk,
                .target_sdk = target_sdk,
                .debug = is_debug,
                .scratch_dir = try fs_util.path.join(a, &.{ df_work, "flat" }),
                .output_ap_path = df_ap,
                .output_r_java_dir = try fs_util.path.join(a, &.{ df_work, "r_java" }),
                .proto_format = true,
                .argfile_path = try fs_util.path.join(a, &.{ df_work, "aapt.args" }),
                .max_jobs = opts.max_jobs,
            }, build_metrics);
            defer gpa.free(df_r_out.output);
            if (!df_r_out.success) return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "dynamic feature {s} aapt2 failed:\n{s}", .{ df_path, df_r_out.output }) };

            var df_kt: std.ArrayList([]const u8) = .empty;
            var df_java: std.ArrayList([]const u8) = .empty;
            for (try appSourceDirsWithOverrides(a, df_proj.dir, v.source_sets, df_proj.android.source_sets)) |sd| {
                try collectKtAndJava(a, gpa, io, sd, &df_kt, &df_java);
            }
            var df_dex_files: []const []const u8 = &.{};
            if (df_kt.items.len > 0 or df_java.items.len > 0) {
                const df_cls = try fs_util.path.join(a, &.{ df_work, "cls" });
                const df_cp = try buildCompileClasspath(a, sdk.android_jar, compile_class_dirs.items, all_dep_jars_and_aars.items);
                if (try compileSources(a, gpa, io, toolchains, .{
                    .name = df_proj.name,
                    .kt = df_kt.items,
                    .java = df_java.items,
                    .out_dir = df_cls,
                    .classpath = df_cp,
                    .friends = compile_class_dirs.items,
                    .plugin_jars = app_plugin_jars,
                    .plugin_options = app_plugins.options,
                    .jvm_target = df_proj.kotlin.jvm_target orelse "17",
                    .work_dir = df_work,
                    .cwd = df_proj.dir,
                }, opts, effective_kotlin_ver, kotlin_eph_dir, needs_exact_kotlin, cas, build_metrics)) |msg| {
                    return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "dynamic feature {s} compile failed:\n{s}", .{ df_path, msg }) };
                }
                const df_dex_dir = try fs_util.path.join(a, &.{ df_work, "dex" });
                var df_d8 = try dex.compileToDex(gpa, io, .{
                    .java_path = toolchains.java.java_path,
                    .sdk = &sdk,
                    .min_sdk = min_sdk,
                    .debug = is_debug,
                    .input_jars_and_dirs = &.{df_cls},
                    .classpath_jars = df_cp,
                    .output_dex_dir = df_dex_dir,
                    .scratch_dir = try fs_util.path.join(a, &.{ df_work, "d8-s" }),
                    .cwd = df_proj.dir,
                }, build_metrics);
                if (!df_d8.success) {
                    const em = try std.fmt.allocPrint(gpa, "dynamic feature {s} D8 failed:\n{s}", .{ df_path, df_d8.output });
                    df_d8.deinit(gpa);
                    return .{ .gpa = gpa, .success = false, .error_msg = em };
                }
                const df_mut = try a.alloc([]const u8, df_d8.dex_files.len);
                for (df_d8.dex_files, 0..) |dp, di| {
                    df_mut[di] = try a.dupe(u8, dp);
                }
                df_dex_files = df_mut;
                df_d8.deinit(gpa);
            }
            const df_assets = try fs_util.path.join(a, &.{ df_proj.dir, "src", "main", "assets" });
            var df_assets_in: std.ArrayList(apk_packager.AssetsDirInput) = .empty;
            if (aar_mod.dirHasAnyFile(gpa, io, df_assets)) try df_assets_in.append(a, .{ .dir_path = df_assets });
            const df_zip = try fs_util.path.join(a, &.{ scratch.root_dir, try std.fmt.allocPrint(a, "{s}.zip", .{df_proj.name}) });
            try apk_packager.packageAlignedApk(gpa, io, .{
                .ap_path = df_ap,
                .dex_files = df_dex_files,
                .assets_dirs = df_assets_in.items,
                .bundle_module = true,
                .output_unsigned_apk_path = df_zip,
            });
            try extra_bundle_zips.append(a, df_zip);
        }

        for (app.android.asset_packs) |ap_proj_path| {
            const ap_proj = ws.findProject(ap_proj_path) orelse continue;
            const pack_name = ap_proj.android.asset_pack_name orelse ap_proj.name;
            const ap_work = try fs_util.path.join(a, &.{ scratch.root_dir, "apack", pack_name });
            try fs_util.createDirPath(io, ap_work);
            const ap_mf = try fs_util.path.join(a, &.{ ap_work, "AndroidManifest.xml" });
            try fs_util.writeFileAtomic(gpa, io, ap_mf, try std.fmt.allocPrint(a,
                \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" xmlns:dist="http://schemas.android.com/apk/distribution" package="{s}.{s}" split="{s}">
                \\  <dist:module dist:type="asset-pack"><dist:delivery><dist:{s}/></dist:delivery><dist:fusing dist:include="true"/></dist:module>
                \\</manifest>
            , .{ application_id, pack_name, pack_name, ap_proj.android.asset_pack_delivery }));
            const ap_proto = try fs_util.path.join(a, &.{ ap_work, "pack.proto.ap_" });
            const lk = try std.process.run(gpa, io, .{
                .argv = &.{ sdk.aapt2_path, "link", "--proto-format", "-I", sdk.android_jar, "--manifest", ap_mf, "-o", ap_proto },
            });
            defer {
                gpa.free(lk.stdout);
                gpa.free(lk.stderr);
            }
            if (!lk.term.success()) return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "asset pack {s} aapt2 failed:\n{s}", .{ pack_name, lk.stderr }) };
            const ap_assets = try fs_util.path.join(a, &.{ ap_proj.dir, "src", "main", "assets" });
            var ap_assets_in: std.ArrayList(apk_packager.AssetsDirInput) = .empty;
            if (aar_mod.dirHasAnyFile(gpa, io, ap_assets)) try ap_assets_in.append(a, .{ .dir_path = ap_assets });
            const ap_zip = try fs_util.path.join(a, &.{ scratch.root_dir, try std.fmt.allocPrint(a, "{s}.zip", .{pack_name}) });
            try apk_packager.packageAlignedApk(gpa, io, .{
                .ap_path = ap_proto,
                .dex_files = &.{},
                .assets_dirs = ap_assets_in.items,
                .bundle_module = true,
                .output_unsigned_apk_path = ap_zip,
            });
            try extra_bundle_zips.append(a, ap_zip);
        }

        const bundle_scratch = try scratch.subDir("bundle");
        defer gpa.free(bundle_scratch);
        unsigned_out = try fs_util.path.join(a, &.{ scratch.root_dir, "app-unsigned.aab" });
        progress.step(":app:packageBundle");
        const t_bn0 = Io.Clock.awake.now(io);
        const bn_out = try bundle_mod.buildBundle(gpa, io, .{
            .java_path = toolchains.java.java_path,
            .module_zip_path = unsigned_apk,
            .extra_module_zips = extra_bundle_zips.items,
            .output_aab_path = unsigned_out,
            .mapping_path = if (enable_r8) mapping_path else null,
            .profile_dir = if (profile != null) profile_dir else null,
            .bundle_cfg = app.android.bundle,
            .jni_use_legacy_packaging = app.android.packaging.jni_use_legacy_packaging,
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
    if (!is_debug and keystore_path == null and v.signing == null and !opts.quiet) {
        progress.note("[eldrag] Note: no release key; signing with a debug keystore", .{});
    }
    try stdout.flush();
    var final_apk = if (opts.output_apk_override) |over|
        try gpa.dupe(u8, over)
    else
        try defaultOutputPath(gpa, a, app.dir, opts);
    errdefer gpa.free(final_apk);
    const base_apk = try a.dupe(u8, final_apk);
    if (targets.items[0].label.len > 0) {
        const primary = try splitOutputPath(gpa, final_apk, opts.build_type, targets.items[0].label);
        gpa.free(final_apk);
        final_apk = primary;
    }

    const proj_debug_ks = try fs_util.path.join(a, &.{ app.dir, "debug.keystore" });
    const keytool = try deriveKeytoolPath(a, toolchains.java.javac_path);
    const home_dir = if (env_map) |em| em.get("HOME") else null;
    const sign_scratch = try scratch.subDir("sign");
    defer gpa.free(sign_scratch);

    progress.step(if (opts.bundle) ":app:signBundle" else ":app:signApk");
    const t_sg0 = Io.Clock.awake.now(io);
    const sign_options: apk_packager.SignApkOptions = .{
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
        .enable_v1 = sign_enable_v1,
        .enable_v2 = sign_enable_v2,
        .enable_v3 = sign_enable_v3,
        .enable_v4 = sign_enable_v4,
        .environ_map = if (signer_env) |*m| m else null,
        .scratch_dir = sign_scratch,
        .home_dir = home_dir,
    };
    const sign_out = try apk_packager.signApk(gpa, io, sign_options, build_metrics);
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

    // The other `splits.abi` APKs, signed the same way.
    var split_apks: std.ArrayList([]const u8) = .empty;
    for (targets.items[1..]) |t| {
        const path = try splitOutputPath(a, base_apk, opts.build_type, t.label);
        var split_sign = sign_options;
        split_sign.unsigned_apk_path = t.unsigned;
        split_sign.final_apk_path = path;
        const split_out = try apk_packager.signApk(gpa, io, split_sign, build_metrics);
        defer gpa.free(split_out.output);
        if (!split_out.success) {
            gpa.free(final_apk);
            return .{ .gpa = gpa, .success = false, .peak_scratch_bytes = scratch.measureBytes(), .error_msg = try std.fmt.allocPrint(gpa, "signing {s} failed:\n{s}", .{ path, split_out.output }) };
        }
        try split_apks.append(a, path);
        if (!opts.quiet) {
            const size = (try hash.sha256FileWithSize(io, path)).size;
            progress.note("  Output: {s} ({d:.2} MiB)", .{ path, @as(f64, @floatFromInt(size)) / (1024.0 * 1024.0) });
        }
    }

    if (has_crashlytics) {
        const want_mapping = v.crashlytics_mapping_upload and enable_r8;
        if (want_mapping or crashlytics_libs != null) {
            const work = try scratch.subDir("crashlytics");
            defer gpa.free(work);
            crashlytics.publish(gpa, io, .{
                .java_path = toolchains.java.java_path,
                .variant_cap = try capitalized(a, v.name),
                .application_id = application_id,
                .google_app_id = try manifest_merger.googleAppId(a, io, gs_json, application_id),
                .mapping_path = if (want_mapping) mapping_path else null,
                .mapping_id = crashlytics_mapping_id,
                .libs_dir = crashlytics_libs,
                .work_dir = work,
                .cas = if (opts.storage_mode == .ephemeral) null else cas,
                .repos = all_repos.items,
                .local_m2_dir = opts.local_m2_dir,
                .offline = opts.offline,
                .env = env_map,
                .quiet = opts.quiet,
            }, build_metrics);
            scratch.discardSubDir("crashlytics");
            scratch.discardSubDir("crashlytics-libs");
        }
    }

    if (enable_r8) {
        // Needed to read this build's stack traces; AGP writes it to the same place.
        try fs_util.copyFileCreatingParents(io, mapping_path, try fs_util.path.join(a, &.{ app.dir, "build", "outputs", "mapping", v.name, "mapping.txt" }));
        if (opts.mapping_out_path) |out| try fs_util.copyFileCreatingParents(io, mapping_path, out);
    }

    if (opts.install) {
        const adb = try fs_util.path.join(a, &.{ sdk.sdk_root, "platform-tools", "adb" });
        const install_apk = if (split_apks.items.len > 0) try deviceSplit(a, io, adb, env_map, targets.items, final_apk, base_apk, opts.build_type) else final_apk;
        const installed = try std.process.run(a, io, .{ .argv = &.{ adb, "install", "-r", install_apk }, .environ_map = env_map });
        if (!installed.term.success()) {
            gpa.free(final_apk);
            return .{
                .gpa = gpa,
                .success = false,
                .peak_scratch_bytes = scratch.measureBytes(),
                .error_msg = try std.fmt.allocPrint(gpa, "adb install failed:\n{s}{s}", .{ installed.stdout, installed.stderr }),
            };
        }
        if (!opts.quiet) progress.note("[eldrag] Installed {s}", .{application_id});
    }

    if (opts.device_test) {
        const ran = try device_test.run(a, gpa, io, .{
            .aapt2 = sdk.aapt2_path,
            .adb = try fs_util.path.join(a, &.{ sdk.sdk_root, "platform-tools", "adb" }),
            .sign = sign_options,
            .android_jar = sdk.android_jar,
            .application_id = application_id,
            .runner = app.android.test_runner orelse "androidx.test.runner.AndroidJUnitRunner",
            .target_sdk = target_sdk,
            .dex_files = test_dex,
            .app_apk = final_apk,
            .work_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "android-test-apk" }),
            .env = env_map,
        });
        if (!ran.passed) {
            gpa.free(final_apk);
            return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "instrumented tests failed:\n{s}", .{ran.output}) };
        }
        if (!opts.quiet) progress.write(std.mem.trim(u8, ran.output, " \r\n"));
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
    const major = if (std.mem.indexOfScalar(u8, stripped, '.')) |dot| stripped[0..dot] else stripped;
    return std.fmt.parseInt(u32, major, 10) catch default_val;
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

/// The action holding the as-built libraries next to the stripped ones stored under `key`.
fn unstrippedKey(key: *const [64]u8) [64]u8 {
    var h = hash.Hasher.init();
    h.updateRaw(key);
    h.updateTag("unstripped");
    return h.finalHex();
}

/// Restores the stripped libraries and, when wanted, the unstripped ones. Missing either is a miss.
fn restoreNdkOutputs(cas: *cas_mod.CacheStore, gpa: Allocator, io: Io, key: *const [64]u8, stripped_dir: []const u8, unstripped_dir: ?[]const u8) !bool {
    if (!try task_cache.restoreDirAction(cas, gpa, io, key, stripped_dir)) return false;
    const keep = unstripped_dir orelse return true;
    const unstripped_key = unstrippedKey(key);
    if (try task_cache.restoreDirAction(cas, gpa, io, &unstripped_key, keep)) return true;
    fs_util.deleteTreeIfExists(io, stripped_dir) catch {};
    return false;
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
    processing: Processing,
    worker_cache_dir: ?[]const u8,
    env_map: ?*const std.process.Environ.Map,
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
            .language_version = processing.language_version,
            .api_version = processing.api_version,
            .all_warnings_as_errors = processing.all_warnings_as_errors,
            .explicit_api_mode = processing.explicit_api_mode,
            .opt_in = processing.opt_in,
            .free_compiler_args = processing.free_compiler_args,
            .plugin_jars = processing.plugin_jars,
            .plugin_options = processing.plugin_options,
            .worker_cache_dir = worker_cache_dir,
            .env_map = env_map,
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
            .processor_path = processing.path,
            .generated_dir = if (processing.path.len > 0) try fs_util.path.join(a, &.{ gen_dir, "apt", mod_name }) else null,
            .no_processing = processing.off,
            .processor_args = processing.args,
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
    library_variant: []const u8,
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
        .android_build_type = library_variant,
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

fn capitalized(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.dupe(u8, s);
    if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}

const SplitTarget = struct {
    /// The ABI, `universal`, or empty for the one APK of a build without splits.
    label: []const u8,
    unsigned: []const u8,
};

/// `app-release.apk` becomes `app-arm64-v8a-release.apk`, as Gradle names an ABI split.
fn splitOutputPath(alloc: Allocator, base: []const u8, build_type: []const u8, label: []const u8) ![]u8 {
    const stem = if (std.mem.endsWith(u8, base, ".apk")) base[0 .. base.len - 4] else base;
    const suffix = try std.fmt.allocPrint(alloc, "-{s}", .{build_type});
    defer alloc.free(suffix);
    const cut = if (std.mem.endsWith(u8, stem, suffix)) stem.len - suffix.len else stem.len;
    return std.fmt.allocPrint(alloc, "{s}-{s}{s}.apk", .{ stem[0..cut], label, stem[cut..] });
}

/// Of the split APKs, the one for the first ABI the connected device lists; else the universal or first one.
fn deviceSplit(a: Allocator, io: Io, adb: []const u8, env: ?*const std.process.Environ.Map, targets: []const SplitTarget, primary: []const u8, base: []const u8, build_type: []const u8) ![]const u8 {
    const res = std.process.run(a, io, .{ .argv = &.{ adb, "shell", "getprop", "ro.product.cpu.abilist" }, .environ_map = env }) catch return primary;
    var abis = std.mem.splitScalar(u8, std.mem.trim(u8, res.stdout, " \r\n"), ',');
    while (abis.next()) |abi| {
        for (targets) |t| {
            if (std.mem.eql(u8, t.label, abi)) return splitOutputPath(a, base, build_type, abi);
        }
    }
    return primary;
}

fn isExcludedNativeLib(excludes: []const []const u8, archive_path: []const u8) bool {
    const base = fs_util.path.basename(archive_path);
    for (excludes) |ex| {
        if (std.mem.eql(u8, base, ex) or std.mem.eql(u8, archive_path, ex) or apk_packager.antMatch(ex, archive_path)) return true;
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
