const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const progress = @import("../progress.zig");
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const coords = @import("../deps/coords.zig");
const manifest_merger = @import("manifest_merger.zig");
const ndk_cmake = @import("ndk_cmake.zig");
const ksp = @import("ksp.zig");
const aar_mod = @import("aar.zig");
const task_cache = @import("task_cache.zig");
const java_tc = @import("../toolchain/java.zig");

pub const RnKspTarget = struct {
    module_index: usize,
    job: ksp.KspJob,
};

pub const RnBundleSpec = struct {
    rn_root: []const u8,
    rn_version: []const u8,
    node_bin: []const u8,
    cli_js: []const u8,
    entry_file: []const u8,
    bundle_command: []const u8,
    bundle_asset: []const u8,
    rn_bundle_dir: []const u8,
    rn_bundle_assets: []const u8,
    rn_bundle_res: []const u8,
    metro_out: []const u8,
    final_bundle: []const u8,
    hermesc_path: ?[]const u8 = null,
    hermes_enabled: bool = true,
    extra_packager_args: []const []const u8 = &.{},
    hermes_flags: []const []const u8 = &.{},
};

pub const PreparedRnProject = struct {
    gpa: Allocator,
    arena: *std.heap.ArenaAllocator,
    rn_version: []const u8,
    rn_minor: u32,
    kotlin_version: []const u8,
    new_arch_enabled: bool,
    hermes_enabled: bool,
    default_abis: []const []const u8,
    min_sdk: u32,
    extra_modules: []const manifest_merger.LocalLibraryModule,
    extra_deps: []const model.ExternalDep,
    extra_repos: []const model.RepoSpec,
    extra_app_src_dirs: []const []const u8,
    extra_assets_dirs: []const []const u8 = &.{},
    extra_res_dirs: []const []const u8 = &.{},
    pending_bundle: ?RnBundleSpec = null,
    extra_app_build_config: []const manifest_merger.BuildConfigField,
    manifest_placeholders: []const manifest_merger.KeyVal,
    exclude_native_libs: []const []const u8,
    cmake_specs: []const ndk_cmake.CmakeBuildSpec,
    ksp_targets: []const RnKspTarget,
    codegen_root: []const u8 = "",
    autolink_jni_dir: []const u8 = "",

    pub fn deinit(self: *PreparedRnProject) void {
        self.arena.deinit();
        self.gpa.destroy(self.arena);
    }
};

const RnCodegenConfig = struct {
    name: []const u8,
    type_str: []const u8,
    js_srcs_dir: []const u8,
    java_package_name: []const u8,
    includes_generated_code: bool,
};

const RnDepEntry = struct {
    dep_name: []const u8,
    root_dir: []const u8,
    source_dir: []const u8,
    library_name: ?[]const u8 = null,
    package_import_path: ?[]const u8 = null,
    package_instance: ?[]const u8 = null,
    cmake_lists_path: ?[]const u8 = null,
    cxx_cmake_lists_path: ?[]const u8 = null,
    cxx_header_name: ?[]const u8 = null,
    component_descriptors: []const []const u8 = &.{},
    codegen: ?RnCodegenConfig = null,
    firebase_sdk_version: ?[]const u8 = null,
    play_services_auth_version: ?[]const u8 = null,
    has_screens_android_cmake: bool = false,
};

pub fn prepareRnProject(
    gpa: Allocator,
    io: Io,
    rn_root: []const u8,
    app: *const model.ProjectConfig,
    scratch_root: []const u8,
    build_type: []const u8,
    env_map: ?*const std.process.Environ.Map,
    task_cas: ?*cas_mod.CacheStore,
    build_metrics: ?*metrics.BuildMetrics,
) !PreparedRnProject {
    return prepareRnProjectWithOptions(gpa, io, rn_root, app, scratch_root, build_type, env_map, task_cas, build_metrics, false);
}

pub fn prepareRnProjectWithOptions(
    gpa: Allocator,
    io: Io,
    rn_root: []const u8,
    app: *const model.ProjectConfig,
    scratch_root: []const u8,
    build_type: []const u8,
    env_map: ?*const std.process.Environ.Map,
    task_cas: ?*cas_mod.CacheStore,
    build_metrics: ?*metrics.BuildMetrics,
    defer_bundle: bool,
) !PreparedRnProject {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    // 1. Read android/gradle.properties, react-native/package.json, libs.versions.toml, android/build.gradle ext
    const android_dir = try fs_util.path.join(a, &.{ rn_root, "android" });
    const gradlew_props_path = try fs_util.path.join(a, &.{ android_dir, "gradle.properties" });
    var root_props = std.StringHashMap([]const u8).init(a);
    parsePropertiesInto(a, io, gradlew_props_path, &root_props);

    const new_arch_enabled = if (root_props.get("newArchEnabled")) |v| std.ascii.eqlIgnoreCase(v, "true") else true;
    const hermes_enabled = app.android.react.hermes_enabled orelse (if (root_props.get("hermesEnabled")) |v| std.ascii.eqlIgnoreCase(v, "true") else true);

    const abis_csv = root_props.get("reactNativeArchitectures") orelse "armeabi-v7a,arm64-v8a,x86,x86_64";
    var abi_list: std.ArrayList([]const u8) = .empty;
    var abi_it = std.mem.splitScalar(u8, abis_csv, ',');
    while (abi_it.next()) |seg| {
        const tr = std.mem.trim(u8, seg, " \t\r\n");
        if (tr.len > 0) try abi_list.append(a, try a.dupe(u8, tr));
    }
    if (abi_list.items.len == 0) {
        try abi_list.appendSlice(a, &.{ "armeabi-v7a", "arm64-v8a", "x86", "x86_64" });
    }

    const rn_pkg_dir = try fs_util.path.join(a, &.{ rn_root, "node_modules", "react-native" });
    const rn_pkg_json_path = try fs_util.path.join(a, &.{ rn_pkg_dir, "package.json" });
    const rn_version = blk: {
        const raw = fs_util.readFileAlloc(a, io, rn_pkg_json_path, 512 * 1024) catch break :blk "0.80.1";
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true }) catch break :blk "0.80.1";
        if (parsed.value == .object) {
            if (parsed.value.object.get("version")) |vv| {
                if (vv == .string and vv.string.len > 0) break :blk try a.dupe(u8, vv.string);
            }
        }
        break :blk "0.80.1";
    };
    const rn_minor = parseMinorVersion(rn_version) orelse 80;

    var libs_versions = std.StringHashMap([]const u8).init(a);
    const toml_path = try fs_util.path.join(a, &.{ rn_pkg_dir, "gradle", "libs.versions.toml" });
    parseTomlVersions(a, io, toml_path, &libs_versions);

    var root_ext = std.StringHashMap([]const u8).init(a);
    const root_gradle_path = try fs_util.path.join(a, &.{ android_dir, "build.gradle" });
    parseExtAssignments(a, io, root_gradle_path, &root_ext);

    const kotlin_version = root_ext.get("kotlinVersion") orelse libs_versions.get("kotlin") orelse "2.1.20";
    const min_sdk_str = root_ext.get("minSdkVersion") orelse libs_versions.get("minSdk") orelse app.android.min_sdk orelse "24";
    const min_sdk = std.fmt.parseInt(u32, min_sdk_str, 10) catch 24;
    const compile_sdk_str = root_ext.get("compileSdkVersion") orelse libs_versions.get("compileSdk") orelse app.android.compile_sdk orelse "36";
    const compile_sdk = std.fmt.parseInt(u32, compile_sdk_str, 10) catch 36;

    // 2. Execute react-native config (cached in task_cas keyed by package manifests & lockfiles)
    const node_bin = try findNodeBinary(a, io, env_map);
    const cli_js = try fs_util.path.join(a, &.{ rn_pkg_dir, "cli.js" });

    progress.step(":rn:config");
    const t_cfg0 = Io.Clock.awake.now(io);
    const cfg_cache_dir = try fs_util.path.join(a, &.{ scratch_root, "rn-config-cache" });
    const cfg_cache_file = try fs_util.path.join(a, &.{ cfg_cache_dir, "config.json" });
    var cfg_cache_key: ?[64]u8 = null;
    var cfg_stdout_owned: ?[]u8 = null;
    defer if (cfg_stdout_owned) |cs| gpa.free(cs);

    if (task_cas) |tcas| {
        const ck = try computeRnConfigKey(gpa, io, rn_root, rn_version);
        cfg_cache_key = ck;
        if (try task_cache.restoreDirAction(tcas, gpa, io, &ck, cfg_cache_dir)) {
            if (fs_util.readFileAlloc(gpa, io, cfg_cache_file, 16 * 1024 * 1024) catch null) |cached_bytes| {
                cfg_stdout_owned = cached_bytes;
                if (build_metrics) |m| m.recordTask(":rn:config", .from_cache, t_cfg0.untilNow(io, .awake).toMilliseconds(), ck) catch {};
            }
        }
    }

    if (cfg_stdout_owned == null) {
        if (build_metrics) |m| m.recordProcessSpawn();
        const cfg_proc = if (fs_util.fileExists(io, cli_js))
            try std.process.run(gpa, io, .{
                .argv = &.{ node_bin, cli_js, "config" },
                .cwd = .{ .path = rn_root },
            })
        else
            try std.process.run(gpa, io, .{
                .argv = &.{ "npx", "--no-install", "react-native", "config" },
                .cwd = .{ .path = rn_root },
            });
        defer gpa.free(cfg_proc.stderr);
        const cfg_ms = t_cfg0.untilNow(io, .awake).toMilliseconds();
        if (build_metrics) |m| m.recordTask(":rn:config", if (cfg_proc.term.success()) .executed else .failed, cfg_ms, cfg_cache_key) catch {};
        if (!cfg_proc.term.success()) {
            gpa.free(cfg_proc.stdout);
            return error.ReactNativeConfigFailed;
        }
        cfg_stdout_owned = cfg_proc.stdout;
        if (task_cas) |tcas| {
            if (cfg_cache_key) |ck| {
                fs_util.writeFileAtomic(gpa, io, cfg_cache_file, cfg_proc.stdout) catch {};
                task_cache.storeFilesAction(tcas, gpa, ":rn:config", &ck, &.{.{
                    .rel_path = "config.json",
                    .abs_path = cfg_cache_file,
                }}) catch {};
            }
        }
    }

    const rn_deps = try parseRnConfigOutput(a, io, cfg_stdout_owned.?);

    // 3. Generate specs with @react-native/codegen into scratch in ONE Node process (cached in task_cas)
    const codegen_root = try fs_util.path.join(a, &.{ scratch_root, "rn-codegen" });
    try fs_util.createDirPath(io, codegen_root);
    try runBatchCodegen(gpa, a, io, node_bin, rn_root, rn_version, rn_deps, codegen_root, task_cas, build_metrics);

    // 4. Generate autolinking Java & JNI sources inside <scratch>/rn-app-build
    const rn_app_build_dir = try fs_util.path.join(a, &.{ scratch_root, "rn-app-build" });
    const autolink_java_dir = try fs_util.path.join(a, &.{ rn_app_build_dir, "generated", "autolinking", "src", "main", "java" });
    const autolink_jni_dir = try fs_util.path.join(a, &.{ rn_app_build_dir, "generated", "autolinking", "src", "main", "jni" });
    const shims_root = try fs_util.path.join(a, &.{ scratch_root, "cmake-shims" });

    const app_pkg = app.android.namespace orelse app.android.application_id orelse "com.example.app";
    try emitPackageListJava(a, io, autolink_java_dir, rn_deps);
    try emitEntryPointJava(a, io, autolink_java_dir, app_pkg);
    try emitAutolinkingJni(a, io, autolink_jni_dir, rn_deps, codegen_root, shims_root);
    _ = try discoverAndGenerateExpoModules(a, gpa, io, rn_root, autolink_java_dir);

    // 5. Read firebase.json (optional) & compute placeholders + FIREBASE_JSON_RAW
    const firebase_json_path = try fs_util.path.join(a, &.{ rn_root, "firebase.json" });
    const firebase_raw_opt = fs_util.readFileAlloc(a, io, firebase_json_path, 512 * 1024) catch null;
    const firebase_json_raw = if (firebase_raw_opt) |fr| blk: {
        const tr = std.mem.trim(u8, fr, " \t\r\n");
        break :blk if (tr.len > 0) tr else "{}";
    } else "{}";
    const firebase_raw_escaped = try escapeJavaStringLiteral(a, firebase_json_raw);
    const app_json_path = try fs_util.path.join(a, &.{ rn_root, "app.json" });
    const app_json_raw_opt = fs_util.readFileAlloc(a, io, app_json_path, 512 * 1024) catch null;
    const admob_json_raw = try extractAppJsonSubObjectRaw(a, app_json_raw_opt, "react-native-google-mobile-ads");
    const admob_raw_escaped = try escapeJavaStringLiteral(a, admob_json_raw);
    const placeholders = try extractRnPlaceholders(a, firebase_raw_opt, app_json_raw_opt);

    // 6. Topologically order modules by inter-module Gradle dependencies
    // (e.g. @react-native-firebase/app -> messaging, react-native-svg -> gesture-handler,
    // react-native-nitro-modules -> nitro-image -> vision-camera)
    const ordered_deps = try orderRnDeps(a, io, rn_deps);

    var local_mods: std.ArrayList(manifest_merger.LocalLibraryModule) = .empty;
    var extra_deps: std.ArrayList(model.ExternalDep) = .empty;
    var extra_repos: std.ArrayList(model.RepoSpec) = .empty;
    var cmake_specs: std.ArrayList(ndk_cmake.CmakeBuildSpec) = .empty;
    var ksp_targets: std.ArrayList(RnKspTarget) = .empty;

    // Core React Native Android dependencies
    try extra_deps.append(a, .{ .group = "com.facebook.react", .artifact = "react-android", .version = rn_version });
    if (hermes_enabled) {
        try extra_deps.append(a, .{ .group = "com.facebook.react", .artifact = "hermes-android", .version = rn_version });
    } else {
        const jsc_v = libs_versions.get("jsc-android") orelse "2026004.0.1";
        try extra_deps.append(a, .{ .group = "io.github.react-native-community", .artifact = "jsc-android", .version = jsc_v });
    }
    try extra_deps.append(a, .{ .group = "org.jetbrains.kotlin", .artifact = "kotlin-stdlib", .version = kotlin_version });

    const fresco_ver = libs_versions.get("fresco") orelse "3.6.0";
    var mod_vars = std.StringHashMap([]const u8).init(a);
    {
        var it = libs_versions.iterator();
        while (it.next()) |kv| try mod_vars.put(kv.key_ptr.*, kv.value_ptr.*);
    }
    try mod_vars.put("FRESCO_VERSION", fresco_ver);
    {
        var it = root_ext.iterator();
        while (it.next()) |kv| try mod_vars.put(kv.key_ptr.*, kv.value_ptr.*);
    }
    {
        var it = root_props.iterator();
        while (it.next()) |kv| try mod_vars.put(kv.key_ptr.*, kv.value_ptr.*);
    }

    var has_reanimated = false;
    var has_svg = false;
    for (ordered_deps) |d| {
        if (std.mem.eql(u8, d.dep_name, "react-native-reanimated")) has_reanimated = true;
        if (std.mem.eql(u8, d.dep_name, "react-native-svg")) has_svg = true;
    }

    for (ordered_deps) |dep| {
        const mod_idx = local_mods.items.len;
        const mod_build_gradle = try fs_util.path.join(a, &.{ dep.source_dir, "build.gradle" });
        const bg_raw = fs_util.readFileAlloc(a, io, mod_build_gradle, 1024 * 1024) catch "";

        // Module-local properties & variables
        var local_vars = std.StringHashMap([]const u8).init(a);
        {
            var it = mod_vars.iterator();
            while (it.next()) |kv| try local_vars.put(kv.key_ptr.*, kv.value_ptr.*);
        }
        parseModuleVars(a, io, dep.root_dir, dep.source_dir, bg_raw, &local_vars);

        if (dep.firebase_sdk_version) |fb_ver| {
            try local_vars.put("firebaseBomVersion", fb_ver);
            try extra_deps.append(a, .{
                .group = "com.google.firebase",
                .artifact = "firebase-bom",
                .version = fb_ver,
                .is_platform = true,
            });
            try extra_deps.append(a, .{ .group = "com.google.firebase", .artifact = "firebase-common", .version = "" });
        }
        if (dep.play_services_auth_version) |psa| {
            try extra_deps.append(a, .{
                .group = "com.google.android.gms",
                .artifact = "play-services-auth",
                .version = psa,
            });
        }
        if (std.mem.eql(u8, dep.dep_name, "@react-native-firebase/messaging")) {
            try extra_deps.append(a, .{ .group = "com.google.firebase", .artifact = "firebase-messaging", .version = "" });
        }

        // Local Maven libs repo (e.g. @notifee/react-native/android/libs)
        const libs_dir = try fs_util.path.join(a, &.{ dep.source_dir, "libs" });
        if (fs_util.dirExists(io, libs_dir)) {
            const url = try std.fmt.allocPrint(a, "file://{s}", .{libs_dir});
            try appendUniqueRepo(a, &extra_repos, .{ .kind = .maven_url, .url = url });
        }
        // Custom HTTP Maven repos declared by the RN library (e.g. https://jitpack.io in react-native-pdf)
        try parseModuleGradleRepos(a, bg_raw, &extra_repos);

        // Namespace resolution
        const mf_path = try fs_util.path.join(a, &.{ dep.source_dir, "src", "main", "AndroidManifest.xml" });
        const ns = resolveModuleNamespace(a, io, dep, bg_raw, mf_path);

        // Source directories (RN NewArch / OldArch + optional integration sourceSets)
        var src_dirs: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "src/main/java", "src/main/kotlin" }) |rel_sd| {
            const sd = try fs_util.path.join(a, &.{ dep.source_dir, rel_sd });
            if (fs_util.dirExists(io, sd)) try src_dirs.append(a, sd);
        }

        // AsyncStorage v2 kotlinPackage vs v1 javaPackage switch
        const use_next_storage = if (local_vars.get("AsyncStorage_useNextStorage")) |v|
            std.ascii.eqlIgnoreCase(v, "true")
        else
            false;
        {
            const chosen_pkg = if (use_next_storage) "src/kotlinPackage/java" else "src/javaPackage/java";
            const pkg_sd = try fs_util.path.join(a, &.{ dep.source_dir, chosen_pkg });
            if (fs_util.dirExists(io, pkg_sd)) try src_dirs.append(a, pkg_sd);
        }

        // Optional reanimated / svg integration sourceSets (e.g. react-native-gesture-handler)
        {
            const reanim_sd = try fs_util.path.join(a, &.{ dep.source_dir, if (has_reanimated) "reanimated/src/main/java" else "noreanimated/src/main/java" });
            if (fs_util.dirExists(io, reanim_sd)) try src_dirs.append(a, reanim_sd);
            const svg_sd = try fs_util.path.join(a, &.{ dep.source_dir, if (has_svg) "svg/src/main/java" else "nosvg/src/main/java" });
            if (fs_util.dirExists(io, svg_sd)) try src_dirs.append(a, svg_sd);
        }

        if (new_arch_enabled) {
            if (dep.codegen) |cg| {
                if (!cg.includes_generated_code) {
                    const cg_java = try fs_util.path.join(a, &.{ codegen_root, cg.name, "java" });
                    if (fs_util.dirExists(io, cg_java)) try src_dirs.append(a, cg_java);
                }
            }
            for ([_][]const u8{ "src/newarch", "src/fabric/java", "src/turbo", "fabric/src/main/java" }) |rel_sd| {
                const sd = try fs_util.path.join(a, &.{ dep.source_dir, rel_sd });
                if (fs_util.dirExists(io, sd)) try src_dirs.append(a, sd);
            }
        } else {
            const oldarch_java = try fs_util.path.join(a, &.{ dep.source_dir, "src/oldarch/java" });
            if (fs_util.dirExists(io, oldarch_java)) {
                try src_dirs.append(a, oldarch_java);
            } else {
                const oldarch_root = try fs_util.path.join(a, &.{ dep.source_dir, "src/oldarch" });
                if (fs_util.dirExists(io, oldarch_root)) try src_dirs.append(a, oldarch_root);
            }
            for ([_][]const u8{ "src/paper/java", "src/legacy", "paper/src/main/java" }) |rel_sd| {
                const sd = try fs_util.path.join(a, &.{ dep.source_dir, rel_sd });
                if (fs_util.dirExists(io, sd)) try src_dirs.append(a, sd);
            }
        }
        const rn_src_java = try fs_util.path.join(a, &.{ dep.source_dir, "src", "reactnative", "java" });
        if (fs_util.dirExists(io, rn_src_java)) try src_dirs.append(a, rn_src_java);

        const versioned_dir = try fs_util.path.join(a, &.{ dep.source_dir, "src", "versioned" });
        if (fs_util.dirExists(io, versioned_dir)) {
            try collectVersionedSrcDirs(a, io, versioned_dir, rn_minor, &src_dirs);
        }

        // Nitrogen generated Android Kotlin/Java sources (react-native-nitro-modules / vision-camera / nitro-image)
        for ([_][]const u8{ "nitrogen/generated/android/kotlin", "nitrogen/generated/android/java" }) |rel_ng| {
            const ng_dir = try fs_util.path.join(a, &.{ dep.root_dir, rel_ng });
            if (fs_util.dirExists(io, ng_dir)) try src_dirs.append(a, ng_dir);
        }

        // Resource directories (handle src/main/res/base + v33 split for react-native-screens)
        var res_dirs: std.ArrayList([]const u8) = .empty;
        const res_base = try fs_util.path.join(a, &.{ dep.source_dir, "src", "main", "res", "base" });
        if (fs_util.dirExists(io, res_base)) {
            try res_dirs.append(a, res_base);
            if (compile_sdk >= 33) {
                const res_v33 = try fs_util.path.join(a, &.{ dep.source_dir, "src", "main", "res", "v33" });
                if (fs_util.dirExists(io, res_v33)) try res_dirs.append(a, res_v33);
            }
        } else {
            const res_main = try fs_util.path.join(a, &.{ dep.source_dir, "src", "main", "res" });
            if (fs_util.dirExists(io, res_main)) try res_dirs.append(a, res_main);
        }

        const assets_dir = try fs_util.path.join(a, &.{ dep.source_dir, "src", "main", "assets" });
        const jni_libs_dir = try fs_util.path.join(a, &.{ dep.source_dir, "src", "main", "jniLibs" });

        // BuildConfig fields
        var bc_fields: std.ArrayList(manifest_merger.BuildConfigField) = .empty;
        try bc_fields.append(a, .{
            .type_name = "String",
            .name = "LIBRARY_PACKAGE_NAME",
            .value_expr = try std.fmt.allocPrint(a, "\"{s}\"", .{ns}),
        });
        if (std.mem.indexOf(u8, bg_raw, "IS_NEW_ARCHITECTURE_ENABLED") != null) {
            try bc_fields.append(a, .{
                .type_name = "boolean",
                .name = "IS_NEW_ARCHITECTURE_ENABLED",
                .value_expr = if (new_arch_enabled) "true" else "false",
            });
        }
        if (std.mem.indexOf(u8, bg_raw, "\"REACT_NATIVE_MINOR_VERSION\"") != null or
            std.mem.indexOf(u8, bg_raw, "'REACT_NATIVE_MINOR_VERSION'") != null)
        {
            try bc_fields.append(a, .{
                .type_name = "int",
                .name = "REACT_NATIVE_MINOR_VERSION",
                .value_expr = try std.fmt.allocPrint(a, "{d}", .{rn_minor}),
            });
        }
        for ([_]struct { field: []const u8, prop: []const u8 }{
            .{ .field = "USE_EXOPLAYER_IMA", .prop = "useExoplayerIMA" },
            .{ .field = "USE_EXOPLAYER_SMOOTH_STREAMING", .prop = "useExoplayerSmoothStreaming" },
            .{ .field = "USE_EXOPLAYER_DASH", .prop = "useExoplayerDash" },
            .{ .field = "USE_EXOPLAYER_HLS", .prop = "useExoplayerHls" },
            .{ .field = "USE_EXOPLAYER_RTSP", .prop = "useExoplayerRtsp" },
        }) |exo| {
            if (std.mem.indexOf(u8, bg_raw, exo.field) != null) {
                const val = if (local_vars.get(exo.prop)) |v|
                    if (std.ascii.eqlIgnoreCase(v, "true")) "true" else "false"
                else
                    "false";
                try bc_fields.append(a, .{
                    .type_name = "boolean",
                    .name = exo.field,
                    .value_expr = val,
                });
            }
        }
        if (std.mem.indexOf(u8, bg_raw, "AsyncStorage_db_size") != null) {
            const db_mb = local_vars.get("AsyncStorage_db_size_in_MB") orelse "6";
            try bc_fields.append(a, .{
                .type_name = "Long",
                .name = "AsyncStorage_db_size",
                .value_expr = try std.fmt.allocPrint(a, "{s}L", .{db_mb}),
            });
        }
        if (std.mem.indexOf(u8, bg_raw, "AsyncStorage_useDedicatedExecutor") != null) {
            const ded = if (local_vars.get("AsyncStorage_dedicatedExecutor")) |v|
                if (std.ascii.eqlIgnoreCase(v, "true")) "true" else "false"
            else
                "false";
            try bc_fields.append(a, .{
                .type_name = "boolean",
                .name = "AsyncStorage_useDedicatedExecutor",
                .value_expr = ded,
            });
        }
        if (std.mem.indexOf(u8, bg_raw, "AsyncStorage_useNextStorage") != null) {
            try bc_fields.append(a, .{
                .type_name = "boolean",
                .name = "AsyncStorage_useNextStorage",
                .value_expr = if (use_next_storage) "true" else "false",
            });
        }
        if (std.mem.startsWith(u8, dep.dep_name, "@react-native-firebase/")) {
            try bc_fields.append(a, .{
                .type_name = "String",
                .name = "FIREBASE_JSON_RAW",
                .value_expr = try std.fmt.allocPrint(a, "\"{s}\"", .{firebase_raw_escaped}),
            });
        }
        if (std.mem.eql(u8, dep.dep_name, "react-native-google-mobile-ads") or
            std.mem.indexOf(u8, bg_raw, "app-json.gradle") != null)
        {
            try bc_fields.append(a, .{
                .type_name = "String",
                .name = "GOOGLE_MOBILE_ADS_JSON_RAW",
                .value_expr = try std.fmt.allocPrint(a, "\"{s}\"", .{admob_raw_escaped}),
            });
        }

        // Parse module dependencies & KSP processor dependencies from build.gradle
        var mod_direct_deps: std.ArrayList(model.ExternalDep) = .empty;
        var mod_ksp_procs: std.ArrayList(model.ExternalDep) = .empty;
        try parseModuleGradleDeps(a, bg_raw, &local_vars, &mod_direct_deps, &mod_ksp_procs);
        for (mod_direct_deps.items) |md| {
            try appendUniqueDep(a, &extra_deps, md);
        }

        // Only v2 has the optional "next storage" (and a javaPackage/kotlinPackage split); v3 always needs Room.
        const async_v2_layout = blk: {
            for ([_][]const u8{ "src/javaPackage", "src/kotlinPackage" }) |rel| {
                if (fs_util.dirExists(io, try fs_util.path.join(a, &.{ dep.source_dir, rel }))) break :blk true;
            }
            break :blk false;
        };
        const skip_ksp_for_legacy_async = std.mem.eql(u8, dep.dep_name, "@react-native-async-storage/async-storage") and async_v2_layout and !use_next_storage;
        if (mod_ksp_procs.items.len > 0 and !skip_ksp_for_legacy_async) {
            const mod_kt_ver = local_vars.get("kotlinVersion") orelse kotlin_version;
            const mod_ksp_ver = local_vars.get("kspVersion") orelse ksp.kspVersionForKotlin(mod_kt_ver);
            try ksp_targets.append(a, .{
                .module_index = mod_idx,
                .job = .{
                    .module_name = try sanitizeIdent(a, dep.dep_name),
                    .project_base_dir = dep.source_dir,
                    .kotlin_version = mod_kt_ver,
                    .ksp_version = mod_ksp_ver,
                    .processor_deps = try a.dupe(model.ExternalDep, mod_ksp_procs.items),
                    .src_dirs = try a.dupe([]const u8, src_dirs.items),
                },
            });
        }

        // Separate NDK CMake build if <sourceDir>/CMakeLists.txt or externalNativeBuild.cmake.path exists
        const cmake_src_dir: ?[]const u8 = blk: {
            const root_cmake = try fs_util.path.join(a, &.{ dep.source_dir, "CMakeLists.txt" });
            if (fs_util.fileExists(io, root_cmake)) break :blk dep.source_dir;
            if (parseExternalNativeCmakeRelPath(bg_raw)) |rel_cmake| {
                const full_cmake = try fs_util.path.join(a, &.{ dep.source_dir, rel_cmake });
                if (fs_util.fileExists(io, full_cmake)) {
                    if (fs_util.path.dirname(full_cmake)) |d| break :blk try a.dupe(u8, d);
                }
            }
            break :blk null;
        };
        if (cmake_src_dir) |cm_dir| {
            const cmake_bt = if (std.ascii.eqlIgnoreCase(build_type, "release")) "Release" else "Debug";
            const react_android_mod = try fs_util.path.join(a, &.{ rn_pkg_dir, "ReactAndroid" });
            var cm_args: std.ArrayList([]const u8) = .empty;
            try cm_args.append(a, if (new_arch_enabled) "-DRNS_NEW_ARCH_ENABLED=true" else "-DRNS_NEW_ARCH_ENABLED=false");
            try cm_args.append(a, try std.fmt.allocPrint(a, "-DREACT_ANDROID_DIR={s}", .{react_android_mod}));
            try cm_args.append(a, try std.fmt.allocPrint(a, "-DREACT_NATIVE_DIR={s}", .{rn_pkg_dir}));
            try cm_args.append(a, try std.fmt.allocPrint(a, "-DREACT_NATIVE_MINOR_VERSION={d}", .{rn_minor}));
            if (try parseCmakeCppFlags(a, bg_raw)) |cxx_flags| {
                try cm_args.append(a, try std.fmt.allocPrint(a, "-DCMAKE_CXX_FLAGS={s}", .{cxx_flags}));
            }

            const prefab_pub = try preparePrefabPublish(a, io, dep.dep_name, dep.source_dir, bg_raw, scratch_root);
            const cmake_deps = try collectCmakeDeps(a, io, dep.source_dir, dep.root_dir, cm_dir, bg_raw);

            try cmake_specs.append(a, .{
                .name = dep.dep_name,
                .source_dir = cm_dir,
                .extra_cmake_args = try a.dupe([]const u8, cm_args.items),
                .min_sdk = min_sdk,
                .build_type = cmake_bt,
                .prefab_publish = prefab_pub,
                .depends_on = cmake_deps,
            });
        }

        var mod_pg_files: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "consumer-rules.pro", "proguard-rules.pro" }) |pg_name| {
            const pg_p = try fs_util.path.join(a, &.{ dep.source_dir, pg_name });
            if (fs_util.fileExists(io, pg_p)) {
                try mod_pg_files.append(a, pg_p);
            }
        }

        var exclude_src_prefixes: std.ArrayList([]const u8) = .empty;
        try parseSourceSetExcludes(a, bg_raw, &exclude_src_prefixes);

        try local_mods.append(a, .{
            .name = dep.dep_name,
            .namespace = ns,
            .manifest_path = if (fs_util.fileExists(io, mf_path)) mf_path else null,
            .src_dirs = try a.dupe([]const u8, src_dirs.items),
            .res_dirs = try a.dupe([]const u8, res_dirs.items),
            .assets_dirs = if (fs_util.dirExists(io, assets_dir)) try a.dupe([]const u8, &.{assets_dir}) else &.{},
            .jni_libs_dirs = if (fs_util.dirExists(io, jni_libs_dir)) try a.dupe([]const u8, &.{jni_libs_dir}) else &.{},
            .has_build_config = true,
            .build_config_fields = try a.dupe(manifest_merger.BuildConfigField, bc_fields.items),
            .proguard_files = try a.dupe([]const u8, mod_pg_files.items),
            .direct_deps = try a.dupe(model.ExternalDep, mod_direct_deps.items),
            .exclude_src_prefixes = try a.dupe([]const u8, exclude_src_prefixes.items),
        });
    }

    // Main app CMake build (default-app-setup linking libappmodules.so + autolinked codegen targets)
    const app_cmake_bt = if (std.ascii.eqlIgnoreCase(build_type, "release")) "Release" else "Debug";
    const default_app_setup = try fs_util.path.join(a, &.{ rn_pkg_dir, "ReactAndroid", "cmake-utils", "default-app-setup" });
    const react_android_dir = try fs_util.path.join(a, &.{ rn_pkg_dir, "ReactAndroid" });
    if (fs_util.fileExists(io, try fs_util.path.join(a, &.{ default_app_setup, "CMakeLists.txt" }))) {
        const app_cmake_args = try a.dupe([]const u8, &.{
            try std.fmt.allocPrint(a, "-DPROJECT_BUILD_DIR={s}", .{rn_app_build_dir}),
            try std.fmt.allocPrint(a, "-DPROJECT_ROOT_DIR={s}", .{android_dir}),
            try std.fmt.allocPrint(a, "-DREACT_ANDROID_DIR={s}", .{react_android_dir}),
        });
        var app_cm_deps: std.ArrayList([]const u8) = .empty;
        for (cmake_specs.items) |cs| {
            if (cs.prefab_publish != null) try app_cm_deps.append(a, cs.name);
        }
        try cmake_specs.append(a, .{
            .name = ":app:appmodules",
            .source_dir = default_app_setup,
            .extra_cmake_args = app_cmake_args,
            .min_sdk = min_sdk,
            .build_type = app_cmake_bt,
            .depends_on = try a.dupe([]const u8, app_cm_deps.items),
        });
    }

    const app_bc_fields = try a.dupe(manifest_merger.BuildConfigField, &.{
        .{
            .type_name = "boolean",
            .name = "IS_HERMES_ENABLED",
            .value_expr = if (hermes_enabled) "true" else "false",
        },
        .{
            .type_name = "boolean",
            .name = "IS_NEW_ARCHITECTURE_ENABLED",
            .value_expr = if (new_arch_enabled) "true" else "false",
        },
    });

    const excludes: []const []const u8 = if (hermes_enabled) &.{"libjsctooling.so"} else &.{};

    // Release JS + Hermes bytecode bundling (`assets/index.android.bundle` + Metro drawable resources)
    var extra_assets_dirs: std.ArrayList([]const u8) = .empty;
    var extra_res_dirs: std.ArrayList([]const u8) = .empty;
    var pending_bundle: ?RnBundleSpec = null;
    if (std.ascii.eqlIgnoreCase(build_type, "release")) {
        const rn_bundle_dir = try fs_util.path.join(a, &.{ scratch_root, "rn-bundle" });
        const rn_bundle_assets = try fs_util.path.join(a, &.{ rn_bundle_dir, "assets" });
        const rn_bundle_res = try fs_util.path.join(a, &.{ rn_bundle_dir, "res" });
        try fs_util.createDirPath(io, rn_bundle_assets);
        try fs_util.createDirPath(io, rn_bundle_res);

        const entry_file: []const u8 = app.android.react.entry_file orelse blk: {
            for ([_][]const u8{
                "index.android.js",
                "index.js",
                "index.android.ts",
                "index.ts",
                "index.android.tsx",
                "index.tsx",
            }) |cand| {
                const full = try fs_util.path.join(a, &.{ rn_root, cand });
                if (fs_util.fileExists(io, full)) break :blk cand;
            }
            break :blk "index.js";
        };

        const hermesc_path: ?[]const u8 = if (hermes_enabled) blk: {
            const os_bin = switch (builtin.os.tag) {
                .macos => "osx-bin",
                .linux => "linux64-bin",
                else => "linux64-bin",
            };
            for ([_][]const []const u8{
                &.{ rn_pkg_dir, "sdks", "hermesc", os_bin, "hermesc" },
                &.{ rn_root, "node_modules", "hermes-compiler", "hermesc", os_bin, "hermesc" },
            }) |parts| {
                const cand = try fs_util.path.join(a, parts);
                if (fs_util.fileExists(io, cand)) break :blk cand;
            }
            break :blk null;
        } else null;

        const bundle_asset = app.android.react.bundle_asset_name orelse "index.android.bundle";
        const final_bundle = try fs_util.path.join(a, &.{ rn_bundle_assets, bundle_asset });
        const metro_out = if (hermesc_path != null)
            try fs_util.path.join(a, &.{ rn_bundle_dir, try std.fmt.allocPrint(a, "{s}.js", .{bundle_asset}) })
        else
            final_bundle;

        const spec: RnBundleSpec = .{
            .rn_root = rn_root,
            .rn_version = rn_version,
            .node_bin = node_bin,
            .cli_js = cli_js,
            .entry_file = entry_file,
            .bundle_command = app.android.react.bundle_command orelse "bundle",
            .bundle_asset = bundle_asset,
            .rn_bundle_dir = rn_bundle_dir,
            .rn_bundle_assets = rn_bundle_assets,
            .rn_bundle_res = rn_bundle_res,
            .metro_out = metro_out,
            .final_bundle = final_bundle,
            .hermesc_path = hermesc_path,
            .hermes_enabled = hermes_enabled,
            .extra_packager_args = app.android.react.extra_packager_args,
            .hermes_flags = app.android.react.hermes_flags,
        };

        if (defer_bundle) {
            pending_bundle = spec;
        } else {
            const has_res = try runRnBundle(gpa, io, spec, task_cas, build_metrics);
            try extra_assets_dirs.append(a, rn_bundle_assets);
            if (has_res) try extra_res_dirs.append(a, rn_bundle_res);
        }
    }

    return .{
        .gpa = gpa,
        .arena = arena,
        .rn_version = rn_version,
        .rn_minor = rn_minor,
        .kotlin_version = kotlin_version,
        .new_arch_enabled = new_arch_enabled,
        .hermes_enabled = hermes_enabled,
        .default_abis = abi_list.items,
        .min_sdk = min_sdk,
        .extra_modules = local_mods.items,
        .extra_deps = extra_deps.items,
        .extra_repos = extra_repos.items,
        .extra_app_src_dirs = try a.dupe([]const u8, &.{autolink_java_dir}),
        .extra_assets_dirs = extra_assets_dirs.items,
        .extra_res_dirs = extra_res_dirs.items,
        .pending_bundle = pending_bundle,
        .extra_app_build_config = app_bc_fields,
        .manifest_placeholders = placeholders,
        .exclude_native_libs = excludes,
        .cmake_specs = cmake_specs.items,
        .ksp_targets = ksp_targets.items,
        .codegen_root = codegen_root,
        .autolink_jni_dir = autolink_jni_dir,
    };
}

/// Runs Metro JS bundling and optional Hermes bytecode compilation (with CAS caching).
/// Safe to execute on a background thread while dependency resolution runs.
/// Returns `true` when Metro produced drawable/raw resources in `spec.rn_bundle_res`.
pub fn runRnBundle(
    gpa: Allocator,
    io: Io,
    spec: RnBundleSpec,
    task_cas: ?*cas_mod.CacheStore,
    build_metrics: ?*metrics.BuildMetrics,
) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const t_bun0 = Io.Clock.awake.now(io);
    var bundle_cache_key: ?[64]u8 = null;
    var bundle_cache_hit = false;
    if (task_cas) |tcas| {
        var bh = hash.Hasher.init();
        bh.updateTag("rn:bundle:v1");
        bh.updateStr(spec.rn_version);
        bh.updateStr(spec.entry_file);
        bh.updateInt(u8, if (spec.hermes_enabled) 1 else 0);
        if (spec.hermesc_path) |hc| {
            if (fs_util.statFile(io, hc)) |st| {
                bh.updateInt(u64, st.size);
            } else |_| {}
        }
        const rn_skip_dirs = [_][]const u8{
            "node_modules", "android", "ios",     ".git",
            ".gradle",      ".expo",   "build",   "dist",
            "coverage",     ".idea",   ".vscode", "Pods",
            "vendor",
        };
        try task_cache.hashDirTreeFiltered(gpa, io, &bh, "rn_root", spec.rn_root, null, &.{}, &rn_skip_dirs);
        for ([_][]const u8{ "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "package.json" }) |lf| {
            const lp = try fs_util.path.join(a, &.{ spec.rn_root, lf });
            task_cache.hashFileIfPresent(io, &bh, lf, lp);
        }
        const bk = bh.finalHex();
        bundle_cache_key = bk;

        if (try task_cache.restoreDirAction(tcas, gpa, io, &bk, spec.rn_bundle_dir)) {
            bundle_cache_hit = true;
            const hit_ms = t_bun0.untilNow(io, .awake).toMilliseconds();
            if (build_metrics) |m| {
                m.recordTask(":rn:bundleJs", .from_cache, hit_ms, bk) catch {};
                if (spec.hermesc_path != null) {
                    m.recordTask(":rn:hermesCompile", .from_cache, 0, bk) catch {};
                }
            }
        }
    }

    if (!bundle_cache_hit) {
        if (build_metrics) |m| m.recordProcessSpawn();
        var bun_argv: std.ArrayList([]const u8) = .empty;
        if (fs_util.fileExists(io, spec.cli_js)) {
            try bun_argv.appendSlice(a, &.{ spec.node_bin, spec.cli_js });
        } else {
            try bun_argv.appendSlice(a, &.{ "npx", "--no-install", "react-native" });
        }
        try bun_argv.appendSlice(a, &.{ spec.bundle_command, "--platform", "android", "--dev", "false" });
        if (task_cas == null) {
            try bun_argv.append(a, "--reset-cache");
        }
        try bun_argv.appendSlice(a, &.{
            "--entry-file",    spec.entry_file,
            "--bundle-output", spec.metro_out,
            "--assets-dest",   spec.rn_bundle_res,
        });
        for (spec.extra_packager_args) |epa| try bun_argv.append(a, epa);

        const bundle_proc = try std.process.run(gpa, io, .{
            .argv = bun_argv.items,
            .cwd = .{ .path = spec.rn_root },
        });
        defer {
            gpa.free(bundle_proc.stdout);
            gpa.free(bundle_proc.stderr);
        }
        if (build_metrics) |m| {
            m.recordTask(":rn:bundleJs", if (bundle_proc.term.success()) .executed else .failed, t_bun0.untilNow(io, .awake).toMilliseconds(), bundle_cache_key) catch {};
        }
        if (!bundle_proc.term.success()) return error.ReactNativeBundleFailed;

        if (spec.hermesc_path) |hc| {
            const t_hm0 = Io.Clock.awake.now(io);
            if (build_metrics) |m| m.recordProcessSpawn();
            var h_argv: std.ArrayList([]const u8) = .empty;
            try h_argv.appendSlice(a, &.{
                hc,
                "-emit-binary",
                "-max-diagnostic-width=80",
                "-out",
                spec.final_bundle,
            });
            if (spec.hermes_flags.len > 0) {
                try h_argv.appendSlice(a, spec.hermes_flags);
            } else {
                try h_argv.appendSlice(a, &.{ "-O", "-w" });
            }
            try h_argv.append(a, spec.metro_out);
            const h_proc = try std.process.run(gpa, io, .{
                .argv = h_argv.items,
                .cwd = .{ .path = spec.rn_root },
            });
            defer {
                gpa.free(h_proc.stdout);
                gpa.free(h_proc.stderr);
            }
            fs_util.deleteFileIfExists(io, spec.metro_out) catch {};
            if (build_metrics) |m| {
                m.recordTask(":rn:hermesCompile", if (h_proc.term.success()) .executed else .failed, t_hm0.untilNow(io, .awake).toMilliseconds(), bundle_cache_key) catch {};
            }
            if (!h_proc.term.success()) return error.HermesCompileFailed;
        }

        if (task_cas) |tcas| {
            if (bundle_cache_key) |bk| {
                task_cache.storeDirAction(tcas, gpa, io, ":rn:bundleJs", &bk, spec.rn_bundle_dir) catch {};
            }
        }
    }

    return aar_mod.dirHasAnyFile(gpa, io, spec.rn_bundle_res);
}

fn findNodeBinary(a: Allocator, io: Io, env_map: ?*const std.process.Environ.Map) ![]const u8 {
    if (env_map) |em| {
        if (em.get("NODE_BINARY")) |nb| {
            if (nb.len > 0 and fs_util.fileExists(io, nb)) return try a.dupe(u8, nb);
        }
    }
    for ([_][]const u8{
        "/opt/homebrew/bin/node",
        "/usr/local/bin/node",
        "/usr/bin/node",
    }) |cand| {
        if (fs_util.fileExists(io, cand)) return cand;
    }
    return "node";
}

fn parseMinorVersion(ver: []const u8) ?u32 {
    var it = std.mem.splitScalar(u8, ver, '.');
    _ = it.next() orelse return null;
    const min_s = it.next() orelse return null;
    var digits_end: usize = 0;
    while (digits_end < min_s.len and std.ascii.isDigit(min_s[digits_end])) : (digits_end += 1) {}
    if (digits_end == 0) return null;
    return std.fmt.parseInt(u32, min_s[0..digits_end], 10) catch null;
}

fn parsePropertiesInto(a: Allocator, io: Io, path: []const u8, map: *std.StringHashMap([]const u8)) void {
    const raw = fs_util.readFileAlloc(a, io, path, 256 * 1024) catch return;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n");
        if (line.len == 0 or line[0] == '#' or line[0] == '!') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = std.mem.trim(u8, line[0..eq], " \t");
        const v = std.mem.trim(u8, line[eq + 1 ..], " \t\"'");
        if (k.len > 0) map.put(k, v) catch {};
    }
}

fn parseTomlVersions(a: Allocator, io: Io, toml_path: []const u8, map: *std.StringHashMap([]const u8)) void {
    const raw = fs_util.readFileAlloc(a, io, toml_path, 512 * 1024) catch return;
    var in_versions = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_versions = std.mem.eql(u8, line, "[versions]");
            continue;
        }
        if (!in_versions) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = std.mem.trim(u8, line[0..eq], " \t\"'");
        var v = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.indexOfScalar(u8, v, '#')) |c| v = std.mem.trim(u8, v[0..c], " \t");
        v = std.mem.trim(u8, v, "\"'");
        if (k.len > 0 and v.len > 0) map.put(k, v) catch {};
    }
}

fn parseExtAssignments(a: Allocator, io: Io, gradle_path: []const u8, map: *std.StringHashMap([]const u8)) void {
    const raw = fs_util.readFileAlloc(a, io, gradle_path, 512 * 1024) catch return;
    var in_ext = false;
    var brace_depth: usize = 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const stripped = stripLineComment(line_raw);
        const line = std.mem.trim(u8, stripped, " \t\r\n");
        if (line.len == 0) continue;
        if (!in_ext) {
            if ((std.mem.startsWith(u8, line, "ext ") or std.mem.startsWith(u8, line, "ext{")) and
                std.mem.indexOfScalar(u8, line, '{') != null)
            {
                in_ext = true;
                brace_depth = 1;
            }
            continue;
        }
        for (line) |ch| {
            if (ch == '{') brace_depth += 1 else if (ch == '}') {
                brace_depth -|= 1;
                if (brace_depth == 0) in_ext = false;
            }
        }
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const k = std.mem.trim(u8, line[0..eq], " \t\"'");
            const v = std.mem.trim(u8, line[eq + 1 ..], " \t\",';");
            if (k.len > 0 and v.len > 0) map.put(k, v) catch {};
        }
    }
}

fn parseRnConfigOutput(a: Allocator, io: Io, stdout_bytes: []const u8) ![]const RnDepEntry {
    // Locate JSON object start cleanly in case react-native prints warnings before '{'
    const json_start = std.mem.indexOfScalar(u8, stdout_bytes, '{') orelse return error.InvalidRnConfigJson;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, stdout_bytes[json_start..], .{ .ignore_unknown_fields = true });
    if (parsed.value != .object) return error.InvalidRnConfigJson;

    const deps_v = parsed.value.object.get("dependencies") orelse return &.{};
    if (deps_v != .object) return &.{};

    var keys: std.ArrayList([]const u8) = .empty;
    var kit = deps_v.object.iterator();
    while (kit.next()) |kv| try keys.append(a, kv.key_ptr.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    var out: std.ArrayList(RnDepEntry) = .empty;
    for (keys.items) |dep_name| {
        const dv = deps_v.object.get(dep_name) orelse continue;
        if (dv != .object) continue;
        const root_v = dv.object.get("root") orelse continue;
        if (root_v != .string) continue;
        const root_dir = try a.dupe(u8, root_v.string);

        const plats_v = dv.object.get("platforms") orelse continue;
        if (plats_v != .object) continue;
        const and_v = plats_v.object.get("android") orelse continue;
        if (and_v != .object) continue;

        const sd_v = and_v.object.get("sourceDir") orelse continue;
        if (sd_v != .string or sd_v.string.len == 0) continue;

        var entry: RnDepEntry = .{
            .dep_name = try a.dupe(u8, dep_name),
            .root_dir = root_dir,
            .source_dir = try a.dupe(u8, sd_v.string),
        };
        entry.library_name = jsonOptStr(a, and_v.object, "libraryName");
        entry.package_import_path = jsonOptStr(a, and_v.object, "packageImportPath");
        entry.package_instance = jsonOptStr(a, and_v.object, "packageInstance");
        entry.cmake_lists_path = jsonOptStr(a, and_v.object, "cmakeListsPath");
        entry.cxx_cmake_lists_path = jsonOptStr(a, and_v.object, "cxxModuleCMakeListsPath");
        entry.cxx_header_name = jsonOptStr(a, and_v.object, "cxxModuleHeaderName");

        if (and_v.object.get("componentDescriptors")) |cdv| {
            if (cdv == .array) {
                var cds: std.ArrayList([]const u8) = .empty;
                for (cdv.array.items) |it| {
                    if (it == .string and it.string.len > 0) {
                        try cds.append(a, try a.dupe(u8, it.string));
                    }
                }
                entry.component_descriptors = cds.items;
            }
        }

        // Read <root>/package.json for codegenConfig and sdkVersions
        const pj_path = try fs_util.path.join(a, &.{ root_dir, "package.json" });
        if (fs_util.readFileAlloc(a, io, pj_path, 512 * 1024) catch null) |pj_raw| {
            if (std.json.parseFromSlice(std.json.Value, a, pj_raw, .{ .ignore_unknown_fields = true }) catch null) |pj| {
                if (pj.value == .object) {
                    if (pj.value.object.get("codegenConfig")) |cgv| {
                        if (cgv == .object) {
                            const cg_name = jsonOptStr(a, cgv.object, "name") orelse entry.library_name orelse "";
                            const cg_type = jsonOptStr(a, cgv.object, "type") orelse "all";
                            const js_rel = jsonOptStr(a, cgv.object, "jsSrcsDir") orelse "src";
                            var java_pkg: []const u8 = "com.facebook.fbreact.specs";
                            if (cgv.object.get("android")) |cg_and| {
                                if (cg_and == .object) {
                                    if (jsonOptStr(a, cg_and.object, "javaPackageName")) |jp| java_pkg = jp;
                                }
                            }
                            var incl_gen = false;
                            if (cgv.object.get("includesGeneratedCode")) |igv| {
                                if (igv == .bool) incl_gen = igv.bool;
                            }
                            if (cg_name.len > 0) {
                                entry.codegen = .{
                                    .name = cg_name,
                                    .type_str = cg_type,
                                    .js_srcs_dir = try fs_util.path.resolve(a, &.{ root_dir, js_rel }),
                                    .java_package_name = java_pkg,
                                    .includes_generated_code = incl_gen,
                                };
                            }
                        }
                    }
                    if (pj.value.object.get("sdkVersions")) |svv| {
                        if (svv == .object) {
                            if (svv.object.get("android")) |sav| {
                                if (sav == .object) {
                                    entry.firebase_sdk_version = jsonOptStr(a, sav.object, "firebase");
                                    entry.play_services_auth_version = jsonOptStr(a, sav.object, "playServicesAuth");
                                }
                            }
                        }
                    }
                }
            }
        }

        const mod_cmake = try fs_util.path.join(a, &.{ entry.source_dir, "CMakeLists.txt" });
        entry.has_screens_android_cmake = fs_util.fileExists(io, mod_cmake);

        try out.append(a, entry);
    }

    return out.items;
}

fn jsonOptStr(a: Allocator, obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) (a.dupe(u8, s) catch null) else null,
        else => null,
    };
}

fn computeRnConfigKey(gpa: Allocator, io: Io, rn_root: []const u8, rn_version: []const u8) ![64]u8 {
    var h = hash.Hasher.init();
    h.updateTag("rn:config:v1");
    h.updateStr(rn_root);
    h.updateStr(rn_version);

    const has_lockfile = blk: {
        var found = false;
        for ([_][]const u8{
            "package.json",
            "react-native.config.js",
            "react-native.config.cjs",
            "android/gradle.properties",
            "android/settings.gradle",
            "android/settings.gradle.kts",
            "package-lock.json",
            "yarn.lock",
            "pnpm-lock.yaml",
        }) |rel| {
            const p = try fs_util.path.join(gpa, &.{ rn_root, rel });
            defer gpa.free(p);
            if (std.mem.endsWith(u8, rel, "lock.json") or std.mem.endsWith(u8, rel, ".lock") or std.mem.endsWith(u8, rel, ".yaml")) {
                if (fs_util.fileExists(io, p)) found = true;
            }
            task_cache.hashFileIfPresent(io, &h, rel, p);
        }
        break :blk found;
    };

    const nm_dir = try fs_util.path.join(gpa, &.{ rn_root, "node_modules" });
    defer gpa.free(nm_dir);
    if (fs_util.statFile(io, nm_dir)) |st| {
        h.updateInt(i64, @intCast(std.math.clamp(st.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64))));
    } else |_| {
        h.updateTag("<no-nm>");
    }

    if (!has_lockfile and fs_util.dirExists(io, nm_dir)) {
        var names: std.ArrayList([]u8) = .empty;
        defer fs_util.freeStringList(gpa, names.items);
        var d = fs_util.openDir(io, nm_dir, .{ .iterate = true }) catch null;
        if (d) |*dir| {
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |ent| {
                if (ent.kind != .directory and ent.kind != .sym_link) continue;
                if (ent.name.len > 0 and ent.name[0] == '.') continue;
                if (ent.name[0] == '@') {
                    const scope_p = try fs_util.path.join(gpa, &.{ nm_dir, ent.name });
                    defer gpa.free(scope_p);
                    var sd = fs_util.openDir(io, scope_p, .{ .iterate = true }) catch continue;
                    defer sd.close(io);
                    var sit = sd.iterate();
                    while (sit.next(io) catch null) |sent| {
                        if (sent.kind != .directory and sent.kind != .sym_link) continue;
                        try names.append(gpa, try std.fmt.allocPrint(gpa, "{s}/{s}/package.json", .{ ent.name, sent.name }));
                    }
                } else {
                    try names.append(gpa, try std.fmt.allocPrint(gpa, "{s}/package.json", .{ent.name}));
                }
            }
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lt(_: void, x: []u8, y: []u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (names.items) |rel_pkg| {
            const full_pkg = try fs_util.path.join(gpa, &.{ nm_dir, rel_pkg });
            defer gpa.free(full_pkg);
            task_cache.hashFileIfPresent(io, &h, rel_pkg, full_pkg);
        }
    }

    return h.finalHex();
}

fn runBatchCodegen(
    gpa: Allocator,
    a: Allocator,
    io: Io,
    node_bin: []const u8,
    rn_root: []const u8,
    rn_version: []const u8,
    deps: []const RnDepEntry,
    codegen_root: []const u8,
    task_cas: ?*cas_mod.CacheStore,
    build_metrics: ?*metrics.BuildMetrics,
) !void {
    const CodegenJobJson = struct {
        libraryName: []const u8,
        libraryType: []const u8,
        jsSrcsDir: []const u8,
        javaPackageName: []const u8,
        outDir: []const u8,
    };
    var targets: std.ArrayList(CodegenJobJson) = .empty;
    for (deps) |dep| {
        const cg = dep.codegen orelse continue;
        if (cg.includes_generated_code) continue;
        if (!fs_util.dirExists(io, cg.js_srcs_dir)) continue;
        const out_dir = try fs_util.path.join(a, &.{ codegen_root, cg.name });
        try targets.append(a, .{
            .libraryName = cg.name,
            .libraryType = cg.type_str,
            .jsSrcsDir = cg.js_srcs_dir,
            .javaPackageName = cg.java_package_name,
            .outDir = out_dir,
        });
    }
    if (targets.items.len == 0) return;

    progress.step(":rn:codegen");
    const t0 = Io.Clock.awake.now(io);
    var cg_cache_key: ?[64]u8 = null;
    if (task_cas) |tcas| {
        var ch = hash.Hasher.init();
        ch.updateTag("rn:codegen:v1");
        ch.updateStr(rn_root);
        ch.updateStr(rn_version);
        const cg_exts = [_][]const u8{ ".js", ".ts", ".tsx", ".flow", ".json" };
        const cg_skip = [_][]const u8{ "node_modules", ".git", "build" };
        for (targets.items) |t| {
            ch.updateStr(t.libraryName);
            ch.updateStr(t.libraryType);
            ch.updateStr(t.javaPackageName);
            try task_cache.hashDirTreeFiltered(gpa, io, &ch, t.libraryName, t.jsSrcsDir, &cg_exts, &.{}, &cg_skip);
        }
        const ck = ch.finalHex();
        cg_cache_key = ck;
        if (try task_cache.restoreDirAction(tcas, gpa, io, &ck, codegen_root)) {
            if (build_metrics) |m| m.recordTask(":rn:codegen", .from_cache, t0.untilNow(io, .awake).toMilliseconds(), ck) catch {};
            return;
        }
    }

    const targets_json = try std.json.Stringify.valueAlloc(a, targets.items, .{});
    const rn_root_json = try std.json.Stringify.valueAlloc(a, rn_root, .{});

    const script = try std.fmt.allocPrint(a,
        \\'use strict';
        \\const path = require('path');
        \\const fs = require('fs');
        \\const RN_ROOT = {s};
        \\const TARGETS = {s};
        \\const {{ combineSchemasInFileList }} = require(path.join(RN_ROOT, 'node_modules/@react-native/codegen/lib/cli/combine/combine-js-to-schema'));
        \\const executor = require(path.join(RN_ROOT, 'node_modules/react-native/scripts/codegen/generate-specs-cli-executor'));
        \\for (const t of TARGETS) {{
        \\  fs.mkdirSync(t.outDir, {{ recursive: true }});
        \\  const schema = combineSchemasInFileList([t.jsSrcsDir], 'android', null);
        \\  if (schema && schema.modules && Object.keys(schema.modules).length > 0) {{
        \\    executor.generateSpecFromInMemorySchema('android', schema, t.outDir, t.libraryName, t.javaPackageName, 'all', false);
        \\  }}
        \\}}
        \\
    , .{ rn_root_json, targets_json });

    const script_path = try fs_util.path.join(a, &.{ codegen_root, "run-codegen.cjs" });
    try fs_util.writeFileAtomic(gpa, io, script_path, script);

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ node_bin, script_path },
        .cwd = .{ .path = rn_root },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    const ms = t0.untilNow(io, .awake).toMilliseconds();
    if (build_metrics) |m| m.recordTask(":rn:codegen", if (res.term.success()) .executed else .failed, ms, cg_cache_key) catch {};
    if (!res.term.success()) {
        return error.ReactNativeCodegenFailed;
    }
    fs_util.deleteFileIfExists(io, script_path) catch {};
    if (task_cas) |tcas| {
        if (cg_cache_key) |ck| {
            task_cache.storeDirAction(tcas, gpa, io, ":rn:codegen", &ck, codegen_root) catch {};
        }
    }
}

/// Scans `node_modules/**/expo-module.config.json` (unscoped and `@scope/*`) and emits
/// `expo/modules/ExpoModulesPackageList.java` containing all discovered Android module classes.
pub fn discoverAndGenerateExpoModules(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    rn_root: []const u8,
    out_java_dir: []const u8,
) ![]const []const u8 {
    const nm_dir = try fs_util.path.join(a, &.{ rn_root, "node_modules" });
    var classes: std.ArrayList([]const u8) = .empty;
    var dir = Io.Dir.cwd().openDir(io, nm_dir, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);

    var cand_dirs: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory) continue;
        const p = try fs_util.path.join(a, &.{ nm_dir, ent.name });
        if (ent.name.len > 0 and ent.name[0] == '@') {
            var sdir = Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch continue;
            defer sdir.close(io);
            var sit = sdir.iterate();
            while (sit.next(io) catch null) |sent| {
                if (sent.kind != .directory) continue;
                try cand_dirs.append(a, try fs_util.path.join(a, &.{ p, sent.name }));
            }
        } else {
            try cand_dirs.append(a, p);
        }
    }
    std.mem.sort([]const u8, cand_dirs.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    for (cand_dirs.items) |pkg_dir| {
        const cfg_p = try fs_util.path.join(a, &.{ pkg_dir, "expo-module.config.json" });
        if (!fs_util.fileExists(io, cfg_p)) continue;
        const raw = fs_util.readFileAlloc(a, io, cfg_p, 256 * 1024) catch continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true }) catch continue;
        if (parsed.value != .object) continue;
        const android_v = parsed.value.object.get("android") orelse continue;
        if (android_v != .object) continue;
        const mods_v = android_v.object.get("modules") orelse continue;
        if (mods_v != .array) continue;
        for (mods_v.array.items) |mv| {
            if (mv == .string and mv.string.len > 0) try classes.append(a, try a.dupe(u8, mv.string));
        }
    }
    if (classes.items.len == 0) return &.{};

    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a,
        \\package expo.modules;
        \\import java.util.Arrays;
        \\import java.util.Collections;
        \\import java.util.List;
        \\public class ExpoModulesPackageList {
        \\  public static List<String> getModuleClassNames() {
        \\    return Arrays.asList(
        \\
    );
    for (classes.items, 0..) |cls, i| {
        try src.print(a, "      \"{s}\"{s}\n", .{ cls, if (i + 1 < classes.items.len) "," else "" });
    }
    try src.appendSlice(a,
        \\    );
        \\  }
        \\  public static List<Object> getPackageList() {
        \\    return Collections.emptyList();
        \\  }
        \\}
        \\
    );
    const pkg_dir = try fs_util.path.join(a, &.{ out_java_dir, "expo", "modules" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ pkg_dir, "ExpoModulesPackageList.java" }), src.items);
    return classes.items;
}

pub fn emitPackageListJava(a: Allocator, io: Io, java_root: []const u8, deps: []const RnDepEntry) !void {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a,
        \\package com.facebook.react;
        \\
        \\import android.app.Application;
        \\import android.content.Context;
        \\import android.content.res.Resources;
        \\
        \\import com.facebook.react.ReactPackage;
        \\import com.facebook.react.shell.MainPackageConfig;
        \\import com.facebook.react.shell.MainReactPackage;
        \\import java.util.Arrays;
        \\import java.util.ArrayList;
        \\
        \\
    );

    for (deps) |dep| {
        if (dep.package_import_path) |pip| {
            try buf.appendSlice(a, try std.fmt.allocPrint(a, "// {s}\n{s}\n", .{ dep.dep_name, pip }));
        }
    }

    try buf.appendSlice(a,
        \\
        \\public class PackageList {
        \\  private Application application;
        \\  private ReactNativeHost reactNativeHost;
        \\  private MainPackageConfig mConfig;
        \\
        \\  public PackageList(ReactNativeHost reactNativeHost) {
        \\    this(reactNativeHost, null);
        \\  }
        \\
        \\  public PackageList(Application application) {
        \\    this(application, null);
        \\  }
        \\
        \\  public PackageList(ReactNativeHost reactNativeHost, MainPackageConfig config) {
        \\    this.reactNativeHost = reactNativeHost;
        \\    mConfig = config;
        \\  }
        \\
        \\  public PackageList(Application application, MainPackageConfig config) {
        \\    this.reactNativeHost = null;
        \\    this.application = application;
        \\    mConfig = config;
        \\  }
        \\
        \\  private ReactNativeHost getReactNativeHost() {
        \\    return this.reactNativeHost;
        \\  }
        \\
        \\  private Resources getResources() {
        \\    return this.getApplication().getResources();
        \\  }
        \\
        \\  private Application getApplication() {
        \\    if (this.reactNativeHost == null) return this.application;
        \\    return this.reactNativeHost.getApplication();
        \\  }
        \\
        \\  private Context getApplicationContext() {
        \\    return this.getApplication().getApplicationContext();
        \\  }
        \\
        \\  public ArrayList<ReactPackage> getPackages() {
        \\    return new ArrayList<>(Arrays.<ReactPackage>asList(
        \\      new MainReactPackage(mConfig)
    );

    for (deps) |dep| {
        if (dep.package_instance) |inst| {
            try buf.appendSlice(a, try std.fmt.allocPrint(a, ",\n      {s}", .{inst}));
        }
    }

    try buf.appendSlice(a,
        \\
        \\    ));
        \\  }
        \\}
        \\
    );

    const out_path = try fs_util.path.join(a, &.{ java_root, "com", "facebook", "react", "PackageList.java" });
    try fs_util.writeFileAtomic(a, io, out_path, buf.items);
}

pub fn emitEntryPointJava(a: Allocator, io: Io, java_root: []const u8, app_pkg: []const u8) !void {
    const content = try std.fmt.allocPrint(a,
        \\package com.facebook.react;
        \\
        \\import android.content.Context;
        \\
        \\import com.facebook.react.defaults.DefaultNewArchitectureEntryPoint;
        \\import com.facebook.react.soloader.OpenSourceMergedSoMapping;
        \\import com.facebook.soloader.SoLoader;
        \\
        \\import java.io.IOException;
        \\
        \\public class ReactNativeApplicationEntryPoint {{
        \\  public static void loadReactNative(Context context) {{
        \\    try {{
        \\      SoLoader.init(context, OpenSourceMergedSoMapping.INSTANCE);
        \\    }} catch (IOException error) {{
        \\      throw new RuntimeException(error);
        \\    }}
        \\
        \\    if ({s}.BuildConfig.IS_NEW_ARCHITECTURE_ENABLED) {{
        \\      DefaultNewArchitectureEntryPoint.load();
        \\    }}
        \\  }}
        \\}}
        \\
    , .{app_pkg});

    const out_path = try fs_util.path.join(a, &.{ java_root, "com", "facebook", "react", "ReactNativeApplicationEntryPoint.java" });
    try fs_util.writeFileAtomic(a, io, out_path, content);
}

pub fn emitAutolinkingJni(
    a: Allocator,
    io: Io,
    jni_dir: []const u8,
    deps: []const RnDepEntry,
    codegen_root: []const u8,
    shims_root: []const u8,
) !void {
    try fs_util.createDirPath(io, jni_dir);

    // 1. autolinking.h
    const h_content =
        \\#pragma once
        \\
        \\#include <ReactCommon/CallInvoker.h>
        \\#include <ReactCommon/JavaTurboModule.h>
        \\#include <ReactCommon/TurboModule.h>
        \\#include <jsi/jsi.h>
        \\#include <react/renderer/componentregistry/ComponentDescriptorProviderRegistry.h>
        \\
        \\namespace facebook {
        \\namespace react {
        \\
        \\std::shared_ptr<TurboModule> autolinking_ModuleProvider(const std::string moduleName, const JavaTurboModule::InitParams &params);
        \\std::shared_ptr<TurboModule> autolinking_cxxModuleProvider(const std::string moduleName, const std::shared_ptr<CallInvoker>& jsInvoker);
        \\void autolinking_registerProviders(std::shared_ptr<ComponentDescriptorProviderRegistry const> providerRegistry);
        \\
        \\} // namespace react
        \\} // namespace facebook
        \\
    ;
    try fs_util.writeFileAtomic(a, io, try fs_util.path.join(a, &.{ jni_dir, "autolinking.h" }), h_content);

    // 2. autolinking.cpp
    var cpp: std.ArrayList(u8) = .empty;
    try cpp.appendSlice(a, "#include \"autolinking.h\"\n");
    for (deps) |dep| {
        if (dep.library_name) |lib| {
            try cpp.appendSlice(a, try std.fmt.allocPrint(a, "#include <{s}.h>\n", .{lib}));
            if (dep.component_descriptors.len > 0) {
                try cpp.appendSlice(a, try std.fmt.allocPrint(a, "#include <react/renderer/components/{s}/ComponentDescriptors.h>\n", .{lib}));
            }
        }
        if (dep.cxx_header_name) |hdr| {
            try cpp.appendSlice(a, try std.fmt.allocPrint(a, "#include <{s}.h>\n", .{hdr}));
        }
    }

    try cpp.appendSlice(a,
        \\
        \\namespace facebook {
        \\namespace react {
        \\
        \\std::shared_ptr<TurboModule> autolinking_ModuleProvider(const std::string moduleName, const JavaTurboModule::InitParams &params) {
        \\
    );
    for (deps) |dep| {
        if (dep.library_name) |lib| {
            try cpp.appendSlice(a, try std.fmt.allocPrint(a,
                \\  auto module_{s} = {s}_ModuleProvider(moduleName, params);
                \\  if (module_{s} != nullptr) {{
                \\    return module_{s};
                \\  }}
                \\
            , .{ lib, lib, lib, lib }));
        }
    }
    try cpp.appendSlice(a, "  return nullptr;\n}\n\n");

    try cpp.appendSlice(a, "std::shared_ptr<TurboModule> autolinking_cxxModuleProvider(const std::string moduleName, const std::shared_ptr<CallInvoker>& jsInvoker) {\n");
    try cpp.appendSlice(a, "  return nullptr;\n}\n\n");

    try cpp.appendSlice(a, "void autolinking_registerProviders(std::shared_ptr<ComponentDescriptorProviderRegistry const> providerRegistry) {\n");
    for (deps) |dep| {
        for (dep.component_descriptors) |cd| {
            try cpp.appendSlice(a, try std.fmt.allocPrint(
                a,
                "  providerRegistry->add(concreteComponentDescriptorProvider<{s}>());\n",
                .{cd},
            ));
        }
    }
    try cpp.appendSlice(a,
        \\  return;
        \\}
        \\
        \\} // namespace react
        \\} // namespace facebook
        \\
    );
    try fs_util.writeFileAtomic(a, io, try fs_util.path.join(a, &.{ jni_dir, "autolinking.cpp" }), cpp.items);

    // 3. Android-autolinking.cmake + custom JNI scratch shims
    var cmk: std.ArrayList(u8) = .empty;
    var targets: std.ArrayList([]const u8) = .empty;
    try cmk.appendSlice(a,
        \\cmake_minimum_required(VERSION 3.13)
        \\set(CMAKE_VERBOSE_MAKEFILE on)
        \\set(REACTNATIVE_MERGED_SO true)
        \\
        \\
    );

    for (deps) |dep| {
        const lib = dep.library_name orelse continue;
        const orig_cmake = dep.cmake_lists_path orelse continue;

        const sub_dir: []const u8 = blk: {
            const is_generated_path = std.mem.indexOf(u8, orig_cmake, "build/generated/source/codegen/jni/CMakeLists.txt") != null;
            if (is_generated_path) {
                break :blk try fs_util.path.join(a, &.{ codegen_root, lib, "jni" });
            }
            if (dep.codegen) |cg| {
                if (!cg.includes_generated_code) {
                    const real_jni_dir = fs_util.path.dirname(orig_cmake) orelse dep.source_dir;
                    const cg_jni_dir = try fs_util.path.join(a, &.{ codegen_root, cg.name, "jni" });
                    const orig_raw = fs_util.readFileAlloc(a, io, orig_cmake, 1024 * 1024) catch break :blk real_jni_dir;
                    const rewritten = try rewriteCustomJniCmake(a, orig_raw, real_jni_dir, cg_jni_dir);
                    const shim_dir = try fs_util.path.join(a, &.{ shims_root, lib });
                    try fs_util.writeFileAtomic(a, io, try fs_util.path.join(a, &.{ shim_dir, "CMakeLists.txt" }), rewritten);
                    break :blk shim_dir;
                }
            }
            break :blk fs_util.path.dirname(orig_cmake) orelse dep.source_dir;
        };

        if (fs_util.fileExists(io, try fs_util.path.join(a, &.{ sub_dir, "CMakeLists.txt" }))) {
            try cmk.appendSlice(a, try std.fmt.allocPrint(a, "add_subdirectory(\"{s}/\" {s}_autolinked_build)\n", .{ sub_dir, lib }));
            try targets.append(a, try std.fmt.allocPrint(a, "react_codegen_{s}", .{lib}));
        }
    }

    try cmk.appendSlice(a, "\nset(AUTOLINKED_LIBRARIES\n");
    for (targets.items) |tgt| {
        try cmk.appendSlice(a, try std.fmt.allocPrint(a, "  {s}\n", .{tgt}));
    }
    try cmk.appendSlice(a, ")\n");
    try fs_util.writeFileAtomic(a, io, try fs_util.path.join(a, &.{ jni_dir, "Android-autolinking.cmake" }), cmk.items);
}

/// Rewrites a library's hand-written `android/src/main/jni/CMakeLists.txt` into a scratch shim
/// referencing read-only source files in `real_jni_dir` and generated specs in `codegen_jni_dir`.
pub fn rewriteCustomJniCmake(
    a: Allocator,
    raw: []const u8,
    real_jni_dir: []const u8,
    codegen_jni_dir: []const u8,
) ![]const u8 {
    // 1. Line-independent macro substitutions
    var s = try replaceAll(a, raw, "${CMAKE_CURRENT_SOURCE_DIR}", real_jni_dir);
    s = try replaceAll(a, s, "${LIB_ANDROID_DIR}/build/generated/source/codegen/jni", codegen_jni_dir);
    s = try replaceAll(a, s, "${RNSVG_GENERATED_DIR}/source/codegen/jni", codegen_jni_dir);

    // 2. Line-level rewrites for generated jni set(...), bare *.cpp globs, and standalone `.` include dir
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;

        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, ".")) {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "  {s}", .{real_jni_dir}));
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "set(") and
            std.mem.indexOf(u8, trimmed, "generated/source/codegen/jni") != null)
        {
            if (std.mem.indexOfAny(u8, trimmed[4..], " \t")) |sp_rel| {
                const var_name = trimmed[4 .. 4 + sp_rel];
                try out.appendSlice(a, try std.fmt.allocPrint(a, "set({s} \"{s}\")", .{ var_name, codegen_jni_dir }));
                continue;
            }
        }
        const replaced_glob = try replaceWhitespaceStarCpp(a, line, real_jni_dir);
        try out.appendSlice(a, replaced_glob);
    }
    return out.items;
}

fn replaceWhitespaceStarCpp(a: Allocator, line: []const u8, real_jni_dir: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (i + "*.cpp".len <= line.len and std.mem.eql(u8, line[i .. i + "*.cpp".len], "*.cpp")) {
            if (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t' or line[i - 1] == '(') {
                try out.appendSlice(a, real_jni_dir);
                try out.appendSlice(a, "/*.cpp");
                i += "*.cpp".len;
                continue;
            }
        }
        try out.append(a, line[i]);
        i += 1;
    }
    return out.items;
}

fn replaceAll(a: Allocator, haystack: []const u8, needle: []const u8, repl: []const u8) ![]const u8 {
    if (needle.len == 0) return haystack;
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |hit| {
        try out.appendSlice(a, haystack[pos..hit]);
        try out.appendSlice(a, repl);
        pos = hit + needle.len;
    }
    try out.appendSlice(a, haystack[pos..]);
    return out.items;
}

fn gradleProjectRefMatchesDep(ref_raw: []const u8, dep_name: []const u8) bool {
    const ref = std.mem.trimStart(u8, ref_raw, ":");
    if (std.mem.eql(u8, ref, dep_name)) return true;
    // RN autolinking maps scoped packages like "@scope/pkg" -> "scope_pkg"
    if (dep_name.len > 1 and dep_name[0] == '@') {
        const trimmed = dep_name[1..];
        if (ref.len == trimmed.len) {
            var match = true;
            for (ref, trimmed) |rc, dc| {
                const expected: u8 = if (dc == '/') '_' else dc;
                if (rc != expected) {
                    match = false;
                    break;
                }
            }
            if (match) return true;
        }
    }
    return false;
}

fn orderRnDeps(a: Allocator, io: Io, deps: []const RnDepEntry) ![]const RnDepEntry {
    if (deps.len <= 1) return deps;

    const dep_lists = try a.alloc([]const usize, deps.len);
    for (deps, 0..) |d, idx| {
        var reqs: std.ArrayList(usize) = .empty;
        // Implicit @react-native-firebase/app dependency for sibling Firebase RN packages
        if (std.mem.startsWith(u8, d.dep_name, "@react-native-firebase/") and
            !std.mem.eql(u8, d.dep_name, "@react-native-firebase/app"))
        {
            for (deps, 0..) |other, oi| {
                if (oi != idx and std.mem.eql(u8, other.dep_name, "@react-native-firebase/app")) {
                    try reqs.append(a, oi);
                }
            }
        }

        const bg_p = try fs_util.path.join(a, &.{ d.source_dir, "build.gradle" });
        const bg_raw = fs_util.readFileAlloc(a, io, bg_p, 1024 * 1024) catch "";
        var lines = std.mem.splitScalar(u8, bg_raw, '\n');
        while (lines.next()) |lr| {
            const line = std.mem.trim(u8, stripLineComment(lr), " \t\r\n");
            var scan_pos: usize = 0;
            while (scan_pos < line.len) {
                const p1 = std.mem.indexOfPos(u8, line, scan_pos, "project(");
                const p2 = std.mem.indexOfPos(u8, line, scan_pos, "findProject(");
                const p3 = std.mem.indexOfPos(u8, line, scan_pos, "subprojects.find");
                var hit_opt: ?usize = p1;
                if (p2) |v| hit_opt = if (hit_opt) |cur| @min(cur, v) else v;
                if (p3) |v| hit_opt = if (hit_opt) |cur| @min(cur, v) else v;
                const hit = hit_opt orelse break;
                if (extractFirstQuotedString(line[hit..])) |proj_ref| {
                    for (deps, 0..) |other, oi| {
                        if (oi != idx and gradleProjectRefMatchesDep(proj_ref, other.dep_name)) {
                            var dup = false;
                            for (reqs.items) |ex| {
                                if (ex == oi) {
                                    dup = true;
                                    break;
                                }
                            }
                            if (!dup) try reqs.append(a, oi);
                        }
                    }
                }
                scan_pos = hit + 8;
            }
        }
        dep_lists[idx] = reqs.items;
    }

    const done = try a.alloc(bool, deps.len);
    @memset(done, false);
    var ordered: std.ArrayList(RnDepEntry) = .empty;

    while (ordered.items.len < deps.len) {
        var progressed = false;
        for (deps, 0..) |d, idx| {
            if (done[idx]) continue;
            var ready = true;
            for (dep_lists[idx]) |req_idx| {
                if (!done[req_idx]) {
                    ready = false;
                    break;
                }
            }
            if (ready) {
                done[idx] = true;
                try ordered.append(a, d);
                progressed = true;
            }
        }
        if (!progressed) {
            // Cycle fallback: emit remaining in original order
            for (deps, 0..) |d, idx| {
                if (!done[idx]) {
                    done[idx] = true;
                    try ordered.append(a, d);
                }
            }
        }
    }
    return ordered.items;
}

fn resolveModuleNamespace(a: Allocator, io: Io, dep: RnDepEntry, bg_raw: []const u8, mf_path: []const u8) []const u8 {
    if (extractGradleQuotedAssign(bg_raw, "namespace")) |ns| {
        return a.dupe(u8, ns) catch ns;
    }
    if (fs_util.readFileAlloc(a, io, mf_path, 512 * 1024) catch null) |xml| {
        if (aar_mod.parseManifestPackage(xml)) |pkg| return a.dupe(u8, pkg) catch pkg;
    }
    if (dep.codegen) |cg| {
        if (cg.java_package_name.len > 0) return cg.java_package_name;
    }
    return "com.eldrag.rnlib";
}

fn extractGradleQuotedAssign(raw: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, stripLineComment(line_raw), " \t\r\n");
        if (!std.mem.startsWith(u8, line, key)) continue;
        const rest = std.mem.trim(u8, line[key.len..], " \t");
        if (rest.len == 0) continue;
        const after = if (rest[0] == '=') std.mem.trim(u8, rest[1..], " \t") else rest;
        if (after.len >= 2 and (after[0] == '"' or after[0] == '\'')) {
            const q = after[0];
            if (std.mem.indexOfScalarPos(u8, after, 1, q)) |end_q| {
                return after[1..end_q];
            }
        }
    }
    return null;
}

fn collectVersionedSrcDirs(a: Allocator, io: Io, versioned_root: []const u8, rn_minor: u32, out: *std.ArrayList([]const u8)) !void {
    var dir = Io.Dir.cwd().openDir(io, versioned_root, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var cat_names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (ent.kind == .directory) try cat_names.append(a, try a.dupe(u8, ent.name));
    }
    std.mem.sort([]const u8, cat_names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    for (cat_names.items) |cat| {
        const cat_dir = try fs_util.path.join(a, &.{ versioned_root, cat });
        var sub_dir = Io.Dir.cwd().openDir(io, cat_dir, .{ .iterate = true }) catch continue;
        defer sub_dir.close(io);

        var best_ver: ?u32 = null;
        var has_latest = false;
        var sit = sub_dir.iterate();
        while (try sit.next(io)) |sent| {
            if (sent.kind != .directory) continue;
            if (std.mem.eql(u8, sent.name, "latest")) {
                has_latest = true;
                continue;
            }
            const v = std.fmt.parseInt(u32, sent.name, 10) catch continue;
            if (rn_minor <= v) {
                if (best_ver == null or v < best_ver.?) best_ver = v;
            }
        }
        const chosen = if (best_ver) |bv|
            try std.fmt.allocPrint(a, "{d}", .{bv})
        else if (has_latest)
            "latest"
        else
            continue;
        const p = try fs_util.path.join(a, &.{ cat_dir, chosen });
        if (fs_util.dirExists(io, p)) try out.append(a, p);
    }
}

fn parseModuleVars(
    a: Allocator,
    io: Io,
    root_dir: []const u8,
    source_dir: []const u8,
    bg_raw: []const u8,
    vars: *std.StringHashMap([]const u8),
) void {
    // 1. gradle.properties inside module android dir (handles AsyncStorage_*, RNVideo_* prefix too)
    const gp_path = fs_util.path.join(a, &.{ source_dir, "gradle.properties" }) catch return;
    var tmp_props = std.StringHashMap([]const u8).init(a);
    parsePropertiesInto(a, io, gp_path, &tmp_props);
    var it = tmp_props.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        vars.put(k, v) catch {};
        if (std.mem.indexOfScalar(u8, k, '_')) |us| {
            const short_k = k[us + 1 ..];
            if (!vars.contains(short_k)) vars.put(short_k, v) catch {};
        }
    }

    // 1b. <root_dir>/package.json `sdkVersions.android` entries (Invertase packages like react-native-google-mobile-ads)
    var pkg_sdk_android = std.StringHashMap([]const u8).init(a);
    if (fs_util.path.join(a, &.{ root_dir, "package.json" })) |pj_path| {
        if (fs_util.readFileAlloc(a, io, pj_path, 512 * 1024)) |pj_raw| {
            if (std.json.parseFromSlice(std.json.Value, a, pj_raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
                if (parsed.value == .object) {
                    if (parsed.value.object.get("sdkVersions")) |sv| {
                        if (sv == .object) {
                            if (sv.object.get("android")) |av| {
                                if (av == .object) {
                                    var ait = av.object.iterator();
                                    while (ait.next()) |entry| {
                                        switch (entry.value_ptr.*) {
                                            .string => |s| pkg_sdk_android.put(entry.key_ptr.*, s) catch {},
                                            .integer => |n| {
                                                if (std.fmt.allocPrint(a, "{d}", .{n})) |ns| {
                                                    pkg_sdk_android.put(entry.key_ptr.*, ns) catch {};
                                                } else |_| {}
                                            },
                                            else => {},
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else |_| {}
    } else |_| {}

    // 2. def VAR = ... / safeExtGet(...) / packageJson['sdkVersions']['android']['...'] inside build.gradle
    var lines = std.mem.splitScalar(u8, bg_raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, stripLineComment(line_raw), " \t\r\n");
        if (!std.mem.startsWith(u8, line, "def ") and
            std.mem.indexOf(u8, line, "safeExtGet(") == null) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const lhs_raw = std.mem.trim(u8, line[0..eq], " \t");
        const lhs = if (std.mem.startsWith(u8, lhs_raw, "def "))
            std.mem.trim(u8, lhs_raw["def ".len..], " \t")
        else
            lhs_raw;
        if (lhs.len == 0 or std.mem.indexOfScalar(u8, lhs, ' ') != null) continue;

        const rhs = std.mem.trim(u8, line[eq + 1 ..], " \t;");
        if (std.mem.indexOf(u8, rhs, "safeExtGet(")) |sg_pos| {
            if (parseSafeExtGet(a, rhs[sg_pos..], vars)) |val| {
                vars.put(lhs, val) catch {};
            }
        } else if (std.mem.indexOf(u8, rhs, "sdkVersions") != null and std.mem.indexOf(u8, rhs, "android") != null) {
            if (std.mem.indexOf(u8, rhs, "android")) |apos| {
                const after_android = rhs[apos + "android".len ..];
                if (std.mem.indexOfScalar(u8, after_android, '[')) |lb| {
                    if (extractFirstQuotedString(after_android[lb..])) |sdk_key| {
                        if (pkg_sdk_android.get(sdk_key)) |val| {
                            vars.put(lhs, val) catch {};
                        }
                    }
                }
            }
        } else if (rhs.len >= 2 and (rhs[0] == '"' or rhs[0] == '\'')) {
            const trimmed = std.mem.trim(u8, rhs, "\"'");
            if (std.mem.indexOf(u8, trimmed, "${") == null) {
                vars.put(lhs, trimmed) catch {};
            }
        }
    }

    // Convenience snake_case aliases for AsyncStorage
    if (vars.get("roomVersion")) |rv| vars.put("room_version", rv) catch {};
    if (vars.get("sharedStorageVersion")) |sv| vars.put("shared_storage_version", sv) catch {};
}

fn parseSafeExtGet(a: Allocator, call: []const u8, vars: *const std.StringHashMap([]const u8)) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, call, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, call, ')') orelse return null;
    if (close <= open + 1) return null;
    const inner = call[open + 1 .. close];
    const comma = std.mem.indexOfScalar(u8, inner, ',') orelse {
        const key_only = std.mem.trim(u8, inner, " \t\"'");
        if (key_only.len == 0) return null;
        if (vars.get(key_only)) |v| return a.dupe(u8, v) catch v;
        return null;
    };
    const key = std.mem.trim(u8, inner[0..comma], " \t\"'");
    const fb_raw = std.mem.trim(u8, inner[comma + 1 ..], " \t");
    if (vars.get(key)) |v| return v;
    if (std.mem.eql(u8, fb_raw, "null")) return "null";
    if (fb_raw.len >= 2 and (fb_raw[0] == '"' or fb_raw[0] == '\'')) {
        return std.mem.trim(u8, fb_raw, "\"'");
    }
    if (vars.get(fb_raw)) |v| return v;
    if (fb_raw.len > 0) return a.dupe(u8, fb_raw) catch fb_raw;
    return null;
}

fn parseExternalNativeCmakeRelPath(bg_raw: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, bg_raw, '\n');
    var in_cmake = false;
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, stripLineComment(line_raw), " \t\r\n");
        if (std.mem.indexOf(u8, line, "cmake") != null and std.mem.indexOfScalar(u8, line, '{') != null) {
            in_cmake = true;
            continue;
        }
        if (in_cmake) {
            if (std.mem.startsWith(u8, line, "path ") or std.mem.startsWith(u8, line, "path(") or std.mem.startsWith(u8, line, "path=")) {
                if (extractFirstQuotedString(line)) |q| {
                    if (std.mem.endsWith(u8, q, "CMakeLists.txt")) return q;
                }
            }
            if (std.mem.eql(u8, line, "}")) in_cmake = false;
        }
    }
    return null;
}

fn extractFirstQuotedString(s: []const u8) ?[]const u8 {
    for (s, 0..) |c, i| {
        if (c == '"' or c == '\'') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, c)) |end| {
                return s[i + 1 .. end];
            }
            return null;
        }
    }
    return null;
}

/// Extracts safe C++ compiler flags (such as `-frtti`, `-fexceptions`, `-fstack-protector-all`,
/// `-std=...`, `-D...`) from `externalNativeBuild { cmake { cppFlags ... } }` in `build.gradle`.
/// Strips `-Werror` and optimization flags (`-O1`/`-O2`/`-g`) so NDK CMake build type controls optimization.
fn parseCmakeCppFlags(a: Allocator, bg_raw: []const u8) !?[]const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    var seen = std.StringHashMap(void).init(a);
    var lines = std.mem.splitScalar(u8, bg_raw, '\n');

    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, stripLineComment(line_raw), " \t\r\n");
        if (!std.mem.startsWith(u8, line, "cppFlags")) continue;
        // Scan all quoted chunks on the cppFlags line
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const q = line[i];
            if (q == '"' or q == '\'') {
                if (std.mem.indexOfScalarPos(u8, line, i + 1, q)) |end| {
                    var toks = std.mem.tokenizeAny(u8, line[i + 1 .. end], " \t");
                    while (toks.next()) |tok| {
                        if (std.mem.eql(u8, tok, "-frtti") or
                            std.mem.eql(u8, tok, "-fexceptions") or
                            std.mem.startsWith(u8, tok, "-fstack-protector") or
                            std.mem.startsWith(u8, tok, "-D"))
                        {
                            if (!seen.contains(tok)) {
                                try seen.put(tok, {});
                                try flags.append(a, tok);
                            }
                        }
                    }
                    i = end;
                }
            }
        }
    }
    if (flags.items.len == 0) return null;
    return try std.mem.join(a, " ", flags.items);
}

const ParsedPrefabDecl = struct {
    target_name: []const u8,
    headers_raw: ?[]const u8 = null,
};

fn parsePrefabDecl(bg_raw: []const u8) ?ParsedPrefabDecl {
    // Require `prefabPublishing true` or `prefabPublishing = true`
    var has_pub = false;
    {
        var it = std.mem.splitScalar(u8, bg_raw, '\n');
        while (it.next()) |lr| {
            const line = std.mem.trim(u8, stripLineComment(lr), " \t\r\n");
            if (std.mem.startsWith(u8, line, "prefabPublishing") and std.mem.indexOf(u8, line, "true") != null) {
                has_pub = true;
                break;
            }
        }
    }
    if (!has_pub) return null;

    var in_prefab = false;
    var depth: usize = 0;
    var target_name: ?[]const u8 = null;
    var headers_raw: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, bg_raw, '\n');
    while (it.next()) |lr| {
        const line = std.mem.trim(u8, stripLineComment(lr), " \t\r\n");
        if (line.len == 0) continue;
        if (!in_prefab) {
            if ((std.mem.startsWith(u8, line, "prefab ") or std.mem.startsWith(u8, line, "prefab{")) and
                std.mem.indexOfScalar(u8, line, '{') != null)
            {
                in_prefab = true;
                depth = countDeltaBraces(line);
            }
            continue;
        }
        if (target_name == null and depth == 1) {
            if (std.mem.indexOfScalar(u8, line, '{')) |lb| {
                const cand = std.mem.trim(u8, line[0..lb], " \t");
                if (cand.len > 0 and std.mem.indexOfScalar(u8, cand, ' ') == null) {
                    target_name = cand;
                }
            }
        } else if (target_name != null and std.mem.startsWith(u8, line, "headers")) {
            if (extractFirstQuotedString(line)) |h| headers_raw = h;
        }
        depth = updateDepth(depth, line);
        if (depth == 0) break;
    }
    const tn = target_name orelse return null;
    return .{ .target_name = tn, .headers_raw = headers_raw };
}

fn preparePrefabPublish(
    a: Allocator,
    io: Io,
    dep_name: []const u8,
    source_dir: []const u8,
    bg_raw: []const u8,
    scratch_root: []const u8,
) !?ndk_cmake.PrefabPublishSpec {
    const decl = parsePrefabDecl(bg_raw) orelse return null;
    var inc_dir: ?[]const u8 = null;

    if (decl.headers_raw) |h_raw| {
        // Check if headers are staged by a Copy task (e.g. Nitro's `prepareHeaders`) into `${project.buildDir}/...`
        if (std.mem.indexOf(u8, h_raw, "buildDir") != null) {
            const safe_name = try sanitizeIdent(a, dep_name);
            const stage_root = try fs_util.path.join(a, &.{ scratch_root, "prefab-headers", safe_name });
            try fs_util.createDirPath(io, stage_root);

            // Parse `tasks.register('prepareHeaders', Copy)` (or any Copy task with `into` matching headers_raw)
            var from_dirs: std.ArrayList([]const u8) = .empty;
            var exts: std.ArrayList([]const u8) = .empty;
            var dest_subdir: []const u8 = "";

            const trimmed_h = std.mem.trimEnd(u8, h_raw, "/");
            var in_copy = false;
            var copy_depth: usize = 0;
            var it = std.mem.splitScalar(u8, bg_raw, '\n');
            while (it.next()) |lr| {
                const line = std.mem.trim(u8, stripLineComment(lr), " \t\r\n");
                if (line.len == 0) continue;
                if (!in_copy) {
                    if (std.mem.indexOf(u8, line, "Copy") != null and
                        std.mem.indexOf(u8, line, "Header") != null and
                        std.mem.indexOfScalar(u8, line, '{') != null)
                    {
                        in_copy = true;
                        copy_depth = countDeltaBraces(line);
                    }
                    continue;
                }
                if (std.mem.startsWith(u8, line, "from ") and std.mem.indexOf(u8, line, "fileTree") != null) {
                    if (extractFirstQuotedString(line)) |rel_d| {
                        try from_dirs.append(a, rel_d);
                    }
                } else if (std.mem.startsWith(u8, line, "include ")) {
                    if (extractFirstQuotedString(line)) |pat| {
                        if (std.mem.startsWith(u8, pat, "*.")) {
                            try exts.append(a, pat[1..]); // e.g. ".hpp"
                        }
                    }
                } else if (std.mem.startsWith(u8, line, "into ")) {
                    if (extractFirstQuotedString(line)) |into_raw| {
                        const trimmed_into = std.mem.trimEnd(u8, into_raw, "/");
                        if (std.mem.startsWith(u8, trimmed_into, trimmed_h) and trimmed_into.len > trimmed_h.len) {
                            dest_subdir = std.mem.trim(u8, trimmed_into[trimmed_h.len..], "/");
                        }
                    }
                }
                copy_depth = updateDepth(copy_depth, line);
                if (copy_depth == 0) in_copy = false;
            }

            const copy_dest = if (dest_subdir.len > 0)
                try fs_util.path.join(a, &.{ stage_root, dest_subdir })
            else
                stage_root;
            try fs_util.createDirPath(io, copy_dest);

            const wanted_exts: []const []const u8 = if (exts.items.len > 0) exts.items else &.{ ".hpp", ".h" };
            for (from_dirs.items) |rel_d| {
                const src_root = try fs_util.path.join(a, &.{ source_dir, rel_d });
                if (!fs_util.dirExists(io, src_root)) continue;
                for (wanted_exts) |ext| {
                    const files = fs_util.collectFilesSorted(a, io, src_root, ext) catch continue;
                    for (files) |rel_f| {
                        const src_f = try fs_util.path.join(a, &.{ src_root, rel_f });
                        const dst_f = try fs_util.path.join(a, &.{ copy_dest, fs_util.path.basename(rel_f) });
                        fs_util.copyFileCreatingParents(io, src_f, dst_f) catch {};
                    }
                }
            }
            inc_dir = stage_root;
        } else if (std.mem.indexOfScalar(u8, h_raw, '$') == null) {
            const direct = try fs_util.path.join(a, &.{ source_dir, h_raw });
            if (fs_util.dirExists(io, direct)) inc_dir = direct;
        }
    }

    return .{
        .package_name = dep_name,
        .target_name = try a.dupe(u8, decl.target_name),
        .include_dir = inc_dir,
    };
}

fn collectCmakeDeps(
    a: Allocator,
    io: Io,
    source_dir: []const u8,
    root_dir: []const u8,
    cmake_dir: []const u8,
    bg_raw: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var seen = std.StringHashMap(void).init(a);

    // 1. Gradle `project(":<name>")` dependencies
    var it = std.mem.splitScalar(u8, bg_raw, '\n');
    while (it.next()) |lr| {
        const line = std.mem.trim(u8, stripLineComment(lr), " \t\r\n");
        if (std.mem.indexOf(u8, line, "project(")) |pi| {
            if (extractFirstQuotedString(line[pi..])) |proj_ref| {
                const name = std.mem.trimStart(u8, proj_ref, ":");
                if (name.len > 0 and !seen.contains(name)) {
                    const duped = try a.dupe(u8, name);
                    try seen.put(duped, {});
                    try out.append(a, duped);
                }
            }
        }
    }

    // 2. `find_package(<name> ...)` in CMakeLists.txt and any Nitrogen `+autolinking.cmake`
    var cmake_files: std.ArrayList([]const u8) = .empty;
    try cmake_files.append(a, try fs_util.path.join(a, &.{ cmake_dir, "CMakeLists.txt" }));
    const ng_android = try fs_util.path.join(a, &.{ root_dir, "nitrogen", "generated", "android" });
    if (fs_util.dirExists(io, ng_android)) {
        const ng_files = fs_util.collectFilesSorted(a, io, ng_android, ".cmake") catch &.{};
        for (ng_files) |rf| {
            try cmake_files.append(a, try fs_util.path.join(a, &.{ ng_android, rf }));
        }
    }
    _ = source_dir;

    for (cmake_files.items) |cf| {
        const raw = fs_util.readFileAlloc(a, io, cf, 512 * 1024) catch continue;
        var clines = std.mem.splitScalar(u8, raw, '\n');
        while (clines.next()) |lr| {
            const line = std.mem.trim(u8, lr, " \t\r\n");
            if (std.mem.startsWith(u8, line, "#")) continue;
            if (std.mem.indexOf(u8, line, "find_package(")) |fp| {
                const rest = line[fp + "find_package(".len ..];
                var toks = std.mem.tokenizeAny(u8, rest, " \t)\r\n");
                if (toks.next()) |pkg| {
                    if (pkg.len > 0 and pkg[0] != '$' and !seen.contains(pkg)) {
                        const duped = try a.dupe(u8, pkg);
                        try seen.put(duped, {});
                        try out.append(a, duped);
                    }
                }
            }
        }
    }

    return try a.dupe([]const u8, out.items);
}

fn parseSourceSetExcludes(
    a: Allocator,
    bg_raw: []const u8,
    out_excludes: *std.ArrayList([]const u8),
) !void {
    var in_ss = false;
    var ss_depth: usize = 0;
    var lines = std.mem.splitScalar(u8, bg_raw, '\n');
    while (lines.next()) |lr| {
        const line = std.mem.trim(u8, stripLineComment(lr), " \t\r\n");
        if (line.len == 0) continue;
        if (!in_ss) {
            if (std.mem.startsWith(u8, line, "sourceSets") and std.mem.indexOfScalar(u8, line, '{') != null) {
                in_ss = true;
                ss_depth = countDeltaBraces(line);
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "exclude ") or std.mem.startsWith(u8, line, "exclude(")) {
            if (extractFirstQuotedString(line)) |pat| {
                const trimmed = std.mem.trim(u8, pat, "/ ");
                if (trimmed.len > 0 and std.mem.indexOfScalar(u8, trimmed, '*') == null) {
                    try out_excludes.append(a, try a.dupe(u8, trimmed));
                }
            }
        }
        ss_depth = updateDepth(ss_depth, line);
        if (ss_depth == 0) in_ss = false;
    }
}

fn parseModuleGradleRepos(
    a: Allocator,
    bg_raw: []const u8,
    out_repos: *std.ArrayList(model.RepoSpec),
) !void {
    var in_repos = false;
    var repos_brace_depth: usize = 0;
    var block_skip_depth: usize = 0;
    var lines = std.mem.splitScalar(u8, bg_raw, '\n');

    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, stripLineComment(line_raw), " \t\r\n");
        if (line.len == 0) continue;

        if (!in_repos) {
            if (std.mem.startsWith(u8, line, "buildscript") and
                std.mem.indexOfScalar(u8, line, '{') != null)
            {
                block_skip_depth = countDeltaBraces(line);
                continue;
            }
            if (block_skip_depth > 0) {
                block_skip_depth = updateDepth(block_skip_depth, line);
                continue;
            }
            if ((std.mem.startsWith(u8, line, "repositories ") or std.mem.startsWith(u8, line, "repositories{")) and
                std.mem.indexOfScalar(u8, line, '{') != null)
            {
                in_repos = true;
                repos_brace_depth = countDeltaBraces(line);
            }
            continue;
        }

        // Scan quoted strings on lines mentioning http:// or https://
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const q = line[i];
            if (q == '\'' or q == '"') {
                const start = i + 1;
                if (std.mem.indexOfScalarPos(u8, line, start, q)) |end| {
                    const candidate = std.mem.trimEnd(u8, line[start..end], "/");
                    if ((std.mem.startsWith(u8, candidate, "https://") or std.mem.startsWith(u8, candidate, "http://")) and
                        std.mem.indexOfScalar(u8, candidate, '$') == null and
                        std.mem.indexOf(u8, candidate, "plugins.gradle.org") == null)
                    {
                        try appendUniqueRepo(a, out_repos, .{
                            .kind = .maven_url,
                            .url = try a.dupe(u8, candidate),
                        });
                    }
                    i = end;
                }
            }
        }

        repos_brace_depth = updateDepth(repos_brace_depth, line);
        if (repos_brace_depth == 0) in_repos = false;
    }
}

fn parseModuleGradleDeps(
    a: Allocator,
    bg_raw: []const u8,
    vars: *const std.StringHashMap([]const u8),
    out_deps: *std.ArrayList(model.ExternalDep),
    out_ksp: *std.ArrayList(model.ExternalDep),
) !void {
    var in_dependencies = false;
    var deps_brace_depth: usize = 0;
    var block_skip_depth: usize = 0; // buildscript / constraints
    var lines = std.mem.splitScalar(u8, bg_raw, '\n');

    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, stripLineComment(line_raw), " \t\r\n");
        if (line.len == 0) continue;

        if (!in_dependencies) {
            if ((std.mem.startsWith(u8, line, "buildscript") or std.mem.startsWith(u8, line, "constraints")) and
                std.mem.indexOfScalar(u8, line, '{') != null)
            {
                block_skip_depth = countDeltaBraces(line);
                continue;
            }
            if (block_skip_depth > 0) {
                block_skip_depth = updateDepth(block_skip_depth, line);
                continue;
            }
            if ((std.mem.startsWith(u8, line, "dependencies ") or std.mem.startsWith(u8, line, "dependencies{")) and
                std.mem.indexOfScalar(u8, line, '{') != null)
            {
                in_dependencies = true;
                deps_brace_depth = countDeltaBraces(line);
            }
            continue;
        }

        if (block_skip_depth > 0) {
            block_skip_depth = updateDepth(block_skip_depth, line);
            continue;
        }
        if ((std.mem.startsWith(u8, line, "constraints") or std.mem.startsWith(u8, line, "if ")) and
            std.mem.indexOfScalar(u8, line, '{') != null)
        {
            // Skip constraints { ... } and conditional optional deps like if (firebaseBomVersion)
            if (std.mem.startsWith(u8, line, "constraints") or
                std.mem.indexOf(u8, line, "BomVersion") != null or
                std.mem.indexOf(u8, line, "IidVersion") != null or
                std.mem.indexOf(u8, line, "AppSetVersion") != null)
            {
                block_skip_depth = countDeltaBraces(line);
                continue;
            }
        }

        deps_brace_depth = updateDepth(deps_brace_depth, line);
        if (deps_brace_depth == 0) {
            in_dependencies = false;
            continue;
        }

        // Check `implementation`, `api`, `ksp`
        const kind: enum { none, dep, ksp_proc } = if (startsWithDepKw(line, "implementation") or startsWithDepKw(line, "api"))
            .dep
        else if (startsWithDepKw(line, "ksp"))
            .ksp_proc
        else
            .none;
        if (kind == .none) continue;

        // Skip project(...) / findProject(...) / test / fileTree
        if (std.mem.indexOf(u8, line, "findProject") != null or
            std.mem.indexOf(u8, line, "project(") != null or
            std.mem.indexOf(u8, line, "ReactNative.ext") != null)
        {
            continue;
        }

        const is_platform = std.mem.indexOf(u8, line, "platform(") != null;

        // Pattern A: Groovy map notation: group: 'app.notifee', name:'core', version: '+'
        if (std.mem.indexOf(u8, line, "group:") != null and std.mem.indexOf(u8, line, "name:") != null) {
            const g = extractMapVal(line, "group:") orelse continue;
            const n = extractMapVal(line, "name:") orelse continue;
            const v_raw = extractMapVal(line, "version:") orelse "";
            const v = try expandVars(a, v_raw, vars);
            if (isUnresolvedOrLegacyDep(g, n, v)) continue;
            const target_list = if (kind == .ksp_proc) out_ksp else out_deps;
            try appendUniqueDep(a, target_list, .{ .group = g, .artifact = n, .version = v, .is_platform = is_platform });
            continue;
        }

        // Pattern B: String literal notation "group:artifact:version" or 'group:artifact'
        if (extractQuotedInside(line)) |raw_coord| {
            const expanded = try expandVars(a, raw_coord, vars);
            var segs = std.mem.splitScalar(u8, expanded, ':');
            const g = segs.next() orelse continue;
            const n = segs.next() orelse continue;
            const v_raw = segs.next() orelse "";
            const v = std.mem.trim(u8, v_raw, " \t");
            if (isUnresolvedOrLegacyDep(g, n, v)) continue;
            const target_list = if (kind == .ksp_proc) out_ksp else out_deps;
            try appendUniqueDep(a, target_list, .{ .group = g, .artifact = n, .version = v, .is_platform = is_platform });
        }
    }
}

fn isUnresolvedOrLegacyDep(group: []const u8, artifact: []const u8, version: []const u8) bool {
    if (group.len == 0 or artifact.len == 0) return true;
    if (std.mem.eql(u8, group, "com.facebook.react") and
        (std.mem.eql(u8, artifact, "react-native") or std.mem.eql(u8, artifact, "react-android") or std.mem.eql(u8, artifact, "hermes-android")))
    {
        return true;
    }
    if (std.mem.indexOf(u8, version, "null") != null or std.mem.indexOfScalar(u8, version, '$') != null) {
        return true;
    }
    return false;
}

fn startsWithDepKw(line: []const u8, kw: []const u8) bool {
    if (!std.mem.startsWith(u8, line, kw)) return false;
    if (line.len == kw.len) return false;
    const nxt = line[kw.len];
    return nxt == ' ' or nxt == '\t' or nxt == '(';
}

fn countDeltaBraces(s: []const u8) usize {
    var d: usize = 0;
    for (s) |c| {
        if (c == '{') d += 1 else if (c == '}') d -|= 1;
    }
    return d;
}

fn updateDepth(cur: usize, s: []const u8) usize {
    var d = cur;
    for (s) |c| {
        if (c == '{') d += 1 else if (c == '}') {
            d -|= 1;
            if (d == 0) return 0;
        }
    }
    return d;
}

fn extractQuotedInside(s: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (ch != '"' and ch != '\'') continue;
        const q = ch;
        const start = i + 1;
        var j = start;
        var interp_depth: usize = 0;
        while (j < s.len) : (j += 1) {
            if (s[j] == '\\' and j + 1 < s.len) {
                j += 1;
                continue;
            }
            if (q == '"' and s[j] == '$' and j + 1 < s.len and s[j + 1] == '{') {
                interp_depth += 1;
                j += 1;
                continue;
            }
            if (interp_depth > 0) {
                if (s[j] == '{') {
                    interp_depth += 1;
                } else if (s[j] == '}') {
                    interp_depth -= 1;
                }
                continue;
            }
            if (s[j] == q) return s[start..j];
        }
    }
    return null;
}

fn extractMapVal(line: []const u8, key: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, line, key) orelse return null;
    const rest = std.mem.trim(u8, line[idx + key.len ..], " \t");
    if (rest.len >= 2 and (rest[0] == '\'' or rest[0] == '"')) {
        const q = rest[0];
        if (std.mem.indexOfScalarPos(u8, rest, 1, q)) |end| return rest[1..end];
    }
    return null;
}

fn expandVars(a: Allocator, input: []const u8, vars: *const std.StringHashMap([]const u8)) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '$' and i + 1 < input.len) {
            if (input[i + 1] == '{') {
                if (std.mem.indexOfScalarPos(u8, input, i + 2, '}')) |close| {
                    const expr = std.mem.trim(u8, input[i + 2 .. close], " \t");
                    if (std.mem.indexOf(u8, expr, "safeExtGet(")) |sg| {
                        if (parseSafeExtGet(a, expr[sg..], vars)) |val| {
                            try out.appendSlice(a, val);
                            i = close + 1;
                            continue;
                        }
                    } else if (vars.get(expr)) |val| {
                        try out.appendSlice(a, val);
                        i = close + 1;
                        continue;
                    }
                    try out.appendSlice(a, input[i .. close + 1]);
                    i = close + 1;
                    continue;
                }
            } else if (std.ascii.isAlphabetic(input[i + 1]) or input[i + 1] == '_') {
                var j = i + 1;
                while (j < input.len and (std.ascii.isAlphanumeric(input[j]) or input[j] == '_')) : (j += 1) {}
                const name = input[i + 1 .. j];
                if (vars.get(name)) |val| {
                    try out.appendSlice(a, val);
                    i = j;
                    continue;
                }
            }
        }
        try out.append(a, input[i]);
        i += 1;
    }
    return out.items;
}

fn extractAppJsonSubObjectRaw(a: Allocator, app_json_raw_opt: ?[]const u8, key: []const u8) ![]const u8 {
    if (app_json_raw_opt) |raw| {
        if (std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
            if (parsed.value == .object) {
                if (parsed.value.object.get(key)) |sub| {
                    return try std.json.Stringify.valueAlloc(a, sub, .{});
                }
            }
        }
    }
    return "{}";
}

fn extractRnPlaceholders(
    a: Allocator,
    firebase_raw_opt: ?[]const u8,
    app_json_raw_opt: ?[]const u8,
) ![]const manifest_merger.KeyVal {
    var data_collection: []const u8 = "true";
    var delivery_metrics: []const u8 = "false";
    var auto_init: []const u8 = "true";
    var delegation: []const u8 = "false";
    var channel_id: []const u8 = "";
    var color: []const u8 = "@color/white";

    if (firebase_raw_opt) |raw| {
        if (std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
            if (parsed.value == .object) {
                if (parsed.value.object.get("react-native")) |rnv| {
                    if (rnv == .object) {
                        if (jsonBool(rnv.object, "app_data_collection_default_enabled")) |b| {
                            data_collection = if (b) "true" else "false";
                            auto_init = data_collection;
                        }
                        if (jsonBool(rnv.object, "analytics_auto_collection_enabled")) |b| {
                            _ = b;
                        }
                        if (jsonBool(rnv.object, "messaging_android_delivery_metrics_export_to_big_query")) |b| {
                            delivery_metrics = if (b) "true" else "false";
                        }
                        if (jsonBool(rnv.object, "messaging_auto_init_enabled")) |b| {
                            auto_init = if (b) "true" else "false";
                        }
                        if (jsonBool(rnv.object, "messaging_android_notification_delegation_enabled")) |b| {
                            delegation = if (b) "true" else "false";
                        }
                        if (jsonOptStr(a, rnv.object, "messaging_android_notification_channel_id")) |cid| channel_id = cid;
                        if (jsonOptStr(a, rnv.object, "messaging_android_notification_color")) |col| color = col;
                    }
                }
            }
        }
    }

    var admob_app_id: []const u8 = "";
    var admob_delay_init: []const u8 = "false";
    var admob_opt_init: []const u8 = "true";
    var admob_opt_ad_loading: []const u8 = "true";

    if (app_json_raw_opt) |raw| {
        if (std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
            if (parsed.value == .object) {
                if (parsed.value.object.get("react-native-google-mobile-ads")) |gma| {
                    if (gma == .object) {
                        if (jsonOptStr(a, gma.object, "android_app_id")) |aid| admob_app_id = aid;
                        if (jsonBool(gma.object, "delay_app_measurement_init")) |b| {
                            admob_delay_init = if (b) "true" else "false";
                        }
                        if (jsonBool(gma.object, "optimize_initialization")) |b| {
                            admob_opt_init = if (b) "true" else "false";
                        }
                        if (jsonBool(gma.object, "optimize_ad_loading")) |b| {
                            admob_opt_ad_loading = if (b) "true" else "false";
                        }
                    }
                }
            }
        }
    }

    return a.dupe(manifest_merger.KeyVal, &.{
        .{ .key = "firebaseJsonDataCollectionDefaultEnabled", .val = data_collection },
        .{ .key = "firebaseJsonDeliveryMetricsExportEnabled", .val = delivery_metrics },
        .{ .key = "firebaseJsonAutoInitEnabled", .val = auto_init },
        .{ .key = "firebaseJsonNotificationDelegationEnabled", .val = delegation },
        .{ .key = "firebaseJsonNotificationChannelId", .val = channel_id },
        .{ .key = "firebaseJsonNotificationColor", .val = color },
        .{ .key = "appJSONGoogleMobileAdsAppID", .val = admob_app_id },
        .{ .key = "appJSONGoogleMobileAdsDelayAppMeasurementInit", .val = admob_delay_init },
        .{ .key = "appJSONGoogleMobileAdsOptimizeInitialization", .val = admob_opt_init },
        .{ .key = "appJSONGoogleMobileAdsOptimizeAdLoading", .val = admob_opt_ad_loading },
    });
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn escapeJavaStringLiteral(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(a, "\\\\"),
            '"' => try out.appendSlice(a, "\\\""),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            else => try out.append(a, ch),
        }
    }
    return out.items;
}

fn sanitizeIdent(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            try out.append(a, ch);
        } else {
            try out.append(a, '_');
        }
    }
    return out.items;
}

fn stripLineComment(line: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i + 1 < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\' and (in_single or in_double)) {
            i += 1;
            continue;
        }
        if (c == '\'' and !in_double) {
            in_single = !in_single;
        } else if (c == '"' and !in_single) {
            in_double = !in_double;
        } else if (!in_single and !in_double and c == '/' and line[i + 1] == '/') {
            return line[0..i];
        }
    }
    return line;
}

fn appendUniqueRepo(a: Allocator, list: *std.ArrayList(model.RepoSpec), r: model.RepoSpec) !void {
    for (list.items) |ex| {
        if (ex.kind == r.kind and std.mem.eql(u8, ex.url, r.url)) return;
    }
    try list.append(a, r);
}

fn appendUniqueDep(a: Allocator, list: *std.ArrayList(model.ExternalDep), d: model.ExternalDep) !void {
    for (list.items) |*ex| {
        if (std.mem.eql(u8, ex.group, d.group) and std.mem.eql(u8, ex.artifact, d.artifact) and ex.is_platform == d.is_platform) {
            if (d.version.len > 0) {
                const d_is_plus = std.mem.indexOfScalar(u8, d.version, '+') != null;
                const ex_is_plus = std.mem.indexOfScalar(u8, ex.version, '+') != null;
                if (ex.version.len == 0 or (ex_is_plus and !d_is_plus) or
                    (!d_is_plus and !ex_is_plus and coords.compareMavenVersion(d.version, ex.version) == .gt))
                {
                    ex.version = d.version;
                }
            }
            return;
        }
    }
    try list.append(a, d);
}

test "rewriteCustomJniCmake rewrites safe-area-context and svg paths cleanly into scratch shims" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sac_sample =
        \\set(LIB_ANDROID_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../..)
        \\set(LIB_COMMON_DIR ${LIB_ANDROID_DIR}/../common/cpp)
        \\set(LIB_ANDROID_GENERATED_JNI_DIR ${LIB_ANDROID_DIR}/build/generated/source/codegen/jni)
        \\file(GLOB LIB_CUSTOM_SRCS CONFIGURE_DEPENDS *.cpp ${LIB_COMMON_DIR}/react/renderer/components/${LIB_LITERAL}/*.cpp)
        \\target_include_directories(
        \\  ${LIB_TARGET_NAME}
        \\  PUBLIC
        \\  .
        \\  ${LIB_COMMON_DIR}
        \\)
        \\target_include_directories(${CMAKE_PROJECT_NAME} PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
    ;
    const rewritten = try rewriteCustomJniCmake(a, sac_sample, "/nm/sac/android/src/main/jni", "/scratch/cg/sac/jni");
    try testing.expect(std.mem.indexOf(u8, rewritten, "set(LIB_ANDROID_DIR /nm/sac/android/src/main/jni/../../..)") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "set(LIB_ANDROID_GENERATED_JNI_DIR /scratch/cg/sac/jni)") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "/nm/sac/android/src/main/jni/*.cpp ${LIB_COMMON_DIR}/react/renderer/components/${LIB_LITERAL}/*.cpp") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "\n  /nm/sac/android/src/main/jni\n") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "${CMAKE_CURRENT_SOURCE_DIR}") == null);

    const svg_sample =
        \\set(RNSVG_GENERATED_DIR ${RNSVG_ANDROID_DIR}/build/generated)
        \\set(RNSVG_GENERATED_JNI_DIR ${RNSVG_GENERATED_DIR}/source/codegen/jni)
    ;
    const svg_rew = try rewriteCustomJniCmake(a, svg_sample, "/nm/svg/jni", "/scratch/cg/rnsvg/jni");
    try testing.expect(std.mem.indexOf(u8, svg_rew, "set(RNSVG_GENERATED_JNI_DIR /scratch/cg/rnsvg/jni)") != null);
}

test "emitPackageListJava and emitAutolinkingJni generate valid RN 0.80 autolinking outputs" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);

    const deps = [_]RnDepEntry{.{
        .dep_name = "react-native-svg",
        .root_dir = try fs_util.path.join(a, &.{ base, "nm/svg" }),
        .source_dir = try fs_util.path.join(a, &.{ base, "nm/svg/android" }),
        .library_name = "rnsvg",
        .package_import_path = "import com.horcrux.svg.SvgPackage;",
        .package_instance = "new SvgPackage()",
        .cmake_lists_path = try fs_util.path.join(a, &.{ base, "nm/svg/android/build/generated/source/codegen/jni/CMakeLists.txt" }),
        .component_descriptors = &.{"RNSVGCircleComponentDescriptor"},
    }};

    const java_dir = try fs_util.path.join(a, &.{ base, "java" });
    const jni_dir = try fs_util.path.join(a, &.{ base, "jni" });
    const cg_root = try fs_util.path.join(a, &.{ base, "cg" });
    const shims = try fs_util.path.join(a, &.{ base, "shims" });
    try fs_util.writeFileAtomic(a, io, try fs_util.path.join(a, &.{ cg_root, "rnsvg/jni/CMakeLists.txt" }), "add_library(react_codegen_rnsvg OBJECT x.cpp)\n");

    try emitPackageListJava(a, io, java_dir, &deps);
    try emitEntryPointJava(a, io, java_dir, "com.ex.app");
    try emitAutolinkingJni(a, io, jni_dir, &deps, cg_root, shims);

    const pkg_list = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ java_dir, "com/facebook/react/PackageList.java" }), 32 * 1024);
    try testing.expect(std.mem.indexOf(u8, pkg_list, "new SvgPackage()") != null);

    const cmk = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ jni_dir, "Android-autolinking.cmake" }), 32 * 1024);
    try testing.expect(std.mem.indexOf(u8, cmk, "rnsvg/jni/") != null);
    try testing.expect(std.mem.indexOf(u8, cmk, "react_codegen_rnsvg") != null);

    const cpp = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ jni_dir, "autolinking.cpp" }), 32 * 1024);
    try testing.expect(std.mem.indexOf(u8, cpp, "RNSVGCircleComponentDescriptor") != null);
}

test "parseModuleGradleDeps handles nested quotes inside ${safeExtGet(...)} interpolation" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const vars = std.StringHashMap([]const u8).init(a);
    var deps: std.ArrayList(model.ExternalDep) = .empty;
    var ksp_deps: std.ArrayList(model.ExternalDep) = .empty;

    const sample =
        \\dependencies {
        \\  implementation "com.google.android.material:material:${safeExtGet("materialVersion", "1.14.0-alpha09")}"
        \\  implementation "com.google.android.gms:play-services-location:${safeExtGet('googlePlayServicesLocationVersion', '21.3.0')}"
        \\}
    ;
    try parseModuleGradleDeps(a, sample, &vars, &deps, &ksp_deps);
    try testing.expectEqual(@as(usize, 2), deps.items.len);
    try testing.expectEqualStrings("com.google.android.material", deps.items[0].group);
    try testing.expectEqualStrings("material", deps.items[0].artifact);
    try testing.expectEqualStrings("1.14.0-alpha09", deps.items[0].version);
    try testing.expectEqualStrings("21.3.0", deps.items[1].version);

    // Ensure duplicate lower version does not clobber higher version and higher version upgrades lower
    try appendUniqueDep(a, &deps, .{ .group = "com.google.android.material", .artifact = "material", .version = "1.12.0" });
    try testing.expectEqualStrings("1.14.0-alpha09", deps.items[0].version);
    try appendUniqueDep(a, &deps, .{ .group = "androidx.work", .artifact = "work-runtime", .version = "2.8.0" });
    try appendUniqueDep(a, &deps, .{ .group = "androidx.work", .artifact = "work-runtime", .version = "2.9.1" });
    try testing.expectEqualStrings("2.9.1", deps.items[2].version);
}

test "parseModuleGradleRepos extracts HTTP Maven repos outside buildscript" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var repos: std.ArrayList(model.RepoSpec) = .empty;
    const sample =
        \\buildscript {
        \\    repositories {
        \\        maven { url "https://plugins.gradle.org/m2/" }
        \\        maven { url "https://buildscript-only.example/repo" }
        \\    }
        \\}
        \\repositories {
        \\    maven { url "$projectDir/../node_modules/react-native/android" }
        \\    maven { url 'https://jitpack.io/' }
        \\    maven {
        \\        url = "https://maven.cashfree.com/release"
        \\    }
        \\}
    ;
    try parseModuleGradleRepos(a, sample, &repos);
    try testing.expectEqual(@as(usize, 2), repos.items.len);
    try testing.expectEqualStrings("https://jitpack.io", repos.items[0].url);
    try testing.expectEqualStrings("https://maven.cashfree.com/release", repos.items[1].url);
}

test "parsePrefabDecl and parseCmakeCppFlags handle Nitro module build.gradle" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sample =
        \\android {
        \\  defaultConfig {
        \\    externalNativeBuild {
        \\      cmake {
        \\        cppFlags "-frtti -fexceptions -Wall -Wextra -fstack-protector-all"
        \\      }
        \\    }
        \\  }
        \\  externalNativeBuild {
        \\    cmake {
        \\      path "src/main/jni/CMakeLists.txt"
        \\    }
        \\  }
        \\  buildFeatures {
        \\    prefab true
        \\    prefabPublishing true
        \\  }
        \\  prefab {
        \\    NitroModules {
        \\      headers "${project.buildDir}/headers/nitromodules/"
        \\    }
        \\  }
        \\}
    ;
    const decl = parsePrefabDecl(sample) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("NitroModules", decl.target_name);
    try testing.expectEqualStrings("${project.buildDir}/headers/nitromodules/", decl.headers_raw.?);

    const flags = (try parseCmakeCppFlags(a, sample)) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("-frtti -fexceptions -fstack-protector-all", flags);

    const rel_cm = parseExternalNativeCmakeRelPath(sample) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("src/main/jni/CMakeLists.txt", rel_cm);

    // 1-arg safeExtGet('prop') lookup from gradle.properties vars (react-native-video)
    var vars = std.StringHashMap([]const u8).init(a);
    try vars.put("media3Version", "1.8.0");
    const m3 = parseSafeExtGet(a, "safeExtGet('media3Version')", &vars) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1.8.0", m3);

    // Topological RN dep ordering (NitroModules -> NitroImage -> VisionCamera, svg -> gesture-handler)
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const gh_dir = try fs_util.path.join(a, &.{ base, "gh" });
    const svg_dir = try fs_util.path.join(a, &.{ base, "svg" });
    const ni_dir = try fs_util.path.join(a, &.{ base, "ni" });
    const nm_dir = try fs_util.path.join(a, &.{ base, "nm" });
    try fs_util.writeFileAtomic(a, testing.io, try fs_util.path.join(a, &.{ gh_dir, "build.gradle" }), "implementation rootProject.subprojects.find { it.name == 'react-native-svg' }\n");
    try fs_util.writeFileAtomic(a, testing.io, try fs_util.path.join(a, &.{ svg_dir, "build.gradle" }), "");
    try fs_util.writeFileAtomic(a, testing.io, try fs_util.path.join(a, &.{ ni_dir, "build.gradle" }), "dependencies { implementation project(':react-native-nitro-modules') }\n");
    try fs_util.writeFileAtomic(a, testing.io, try fs_util.path.join(a, &.{ nm_dir, "build.gradle" }), "");

    const raw_deps = [_]RnDepEntry{
        .{ .dep_name = "react-native-gesture-handler", .root_dir = gh_dir, .source_dir = gh_dir },
        .{ .dep_name = "react-native-nitro-image", .root_dir = ni_dir, .source_dir = ni_dir },
        .{ .dep_name = "react-native-nitro-modules", .root_dir = nm_dir, .source_dir = nm_dir },
        .{ .dep_name = "react-native-svg", .root_dir = svg_dir, .source_dir = svg_dir },
    };
    const sorted = try orderRnDeps(a, testing.io, &raw_deps);
    var idx_gh: usize = 0;
    var idx_svg: usize = 0;
    var idx_ni: usize = 0;
    var idx_nm: usize = 0;
    for (sorted, 0..) |d, i| {
        if (std.mem.eql(u8, d.dep_name, "react-native-gesture-handler")) idx_gh = i;
        if (std.mem.eql(u8, d.dep_name, "react-native-svg")) idx_svg = i;
        if (std.mem.eql(u8, d.dep_name, "react-native-nitro-image")) idx_ni = i;
        if (std.mem.eql(u8, d.dep_name, "react-native-nitro-modules")) idx_nm = i;
    }
    try testing.expect(idx_svg < idx_gh);
    try testing.expect(idx_nm < idx_ni);

    // package.json sdkVersions.android + app.json AdMob placeholders
    const gma_root = try fs_util.path.join(a, &.{ base, "gma" });
    const gma_android = try fs_util.path.join(a, &.{ gma_root, "android" });
    try fs_util.writeFileAtomic(a, testing.io, try fs_util.path.join(a, &.{ gma_root, "package.json" }),
        \\{"name":"react-native-google-mobile-ads","sdkVersions":{"android":{"googleMobileAds":"24.5.0","googleUmp":"3.2.0"}}}
    );
    const gma_bg =
        \\def googleMobileAdsVersion = packageJson['sdkVersions']['android']['googleMobileAds']
        \\def googleUmpVersion = packageJson['sdkVersions']['android']['googleUmp']
    ;
    var gma_vars = std.StringHashMap([]const u8).init(a);
    parseModuleVars(a, testing.io, gma_root, gma_android, gma_bg, &gma_vars);
    try testing.expectEqualStrings("24.5.0", gma_vars.get("googleMobileAdsVersion").?);
    try testing.expectEqualStrings("3.2.0", gma_vars.get("googleUmpVersion").?);

    const phs = try extractRnPlaceholders(a, null,
        \\{"react-native-google-mobile-ads":{"android_app_id":"ca-app-pub-123~456"}}
    );
    var saw_admob_id = false;
    for (phs) |kv| {
        if (std.mem.eql(u8, kv.key, "appJSONGoogleMobileAdsAppID")) {
            try testing.expectEqualStrings("ca-app-pub-123~456", kv.val);
            saw_admob_id = true;
        }
    }
    try testing.expect(saw_admob_id);
}

test "computeRnConfigKey is deterministic and invalidates when package.json changes" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const pkg_p = try fs_util.path.join(gpa, &.{ base, "package.json" });
    defer gpa.free(pkg_p);
    try fs_util.writeFileAtomic(gpa, io, pkg_p, "{\"name\":\"rn-demo\",\"version\":\"1.0.0\"}\n");

    const k1 = try computeRnConfigKey(gpa, io, base, "0.80.1");
    const k2 = try computeRnConfigKey(gpa, io, base, "0.80.1");
    try testing.expectEqualStrings(&k1, &k2);

    try fs_util.writeFileAtomic(gpa, io, pkg_p, "{\"name\":\"rn-demo\",\"version\":\"1.0.1\",\"dependencies\":{\"x\":\"1.0\"}}\n");
    const k3 = try computeRnConfigKey(gpa, io, base, "0.80.1");
    try testing.expect(!std.mem.eql(u8, &k1, &k3));
}

test "discoverAndGenerateExpoModules scans unscoped and scoped expo-module.config.json" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    try fs_util.writeFileAtomic(
        gpa,
        io,
        try fs_util.path.join(a, &.{ base, "node_modules", "expo-camera", "expo-module.config.json" }),
        "{\"platforms\":[\"android\"],\"android\":{\"modules\":[\"expo.modules.camera.CameraViewModule\"]}}\n",
    );
    try fs_util.writeFileAtomic(
        gpa,
        io,
        try fs_util.path.join(a, &.{ base, "node_modules", "@acme", "expo-foo", "expo-module.config.json" }),
        "{\"platforms\":[\"android\"],\"android\":{\"modules\":[\"com.acme.FooModule\"]}}\n",
    );

    const out_dir = try fs_util.path.join(a, &.{ base, "gen" });
    const classes = try discoverAndGenerateExpoModules(a, gpa, io, base, out_dir);
    try testing.expectEqual(@as(usize, 2), classes.len);
    const java_src = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ out_dir, "expo", "modules", "ExpoModulesPackageList.java" }), 4096);
    try testing.expect(std.mem.indexOf(u8, java_src, "com.acme.FooModule") != null);
    try testing.expect(std.mem.indexOf(u8, java_src, "expo.modules.camera.CameraViewModule") != null);
}
