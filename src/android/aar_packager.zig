//! Standalone Android Library (`.aar`) packaging, building, and `maven-publish` support.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const ephemeral = @import("../ephemeral.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const progress = @import("../progress.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const manifest_mod = @import("../model/manifest.zig");
const resolver_mod = @import("../deps/resolver.zig");
const iface = @import("../toolchain/interface.zig");
const java_tc = @import("../toolchain/java.zig");
const kotlin_tc = @import("../toolchain/kotlin.zig");
const jar_writer = @import("../toolchain/jar_writer.zig");
const publish = @import("../publish.zig");
const sdk_mod = @import("sdk.zig");
const aar_mod = @import("aar.zig");
const variant_mod = @import("variant.zig");
const manifest_merger = @import("manifest_merger.zig");
const resources = @import("resources.zig");
const codegen = @import("codegen.zig");
const ksp = @import("ksp.zig");
const databinding = @import("databinding.zig");
const hilt = @import("hilt.zig");
const ndk_cmake = @import("ndk_cmake.zig");
const plugins_mod = @import("plugins.zig");
const prefab_mod = @import("prefab.zig");

pub const PackageAarOptions = struct {
    manifest_path: []const u8,
    classes_jar_path: []const u8,
    r_txt_path: ?[]const u8 = null,
    res_dir: ?[]const u8 = null,
    assets_dir: ?[]const u8 = null,
    jni_dir: ?[]const u8 = null,
    proguard_path: ?[]const u8 = null,
    data_binding_dir: ?[]const u8 = null,
    lint_jar_path: ?[]const u8 = null,
    prefab_dir: ?[]const u8 = null,
    min_sdk: u32 = 24,
    output_aar_path: []const u8,
};

/// Packages a valid Android Archive (`.aar`) without a spurious `META-INF/MANIFEST.MF`.
pub fn packageAar(gpa: Allocator, io: Io, opts: PackageAarOptions) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const parent = fs_util.path.dirname(opts.output_aar_path) orelse ".";
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const stage_name = try std.fmt.allocPrint(a, ".eldrag-aar-stage-{s}", .{std.fmt.bytesToHex(rand_bytes, .lower)});
    const stage = try fs_util.path.join(a, &.{ parent, stage_name });
    try fs_util.deleteTreeIfExists(io, stage);
    try fs_util.createDirPath(io, stage);
    defer fs_util.deleteTreeIfExists(io, stage) catch {};

    try fs_util.copyFileCreatingParents(io, opts.manifest_path, try fs_util.path.join(a, &.{ stage, "AndroidManifest.xml" }));
    try fs_util.copyFileCreatingParents(io, opts.classes_jar_path, try fs_util.path.join(a, &.{ stage, "classes.jar" }));

    if (opts.r_txt_path) |rp| {
        if (fs_util.fileExists(io, rp)) {
            try fs_util.copyFileCreatingParents(io, rp, try fs_util.path.join(a, &.{ stage, "R.txt" }));
        }
    }
    if (opts.proguard_path) |pp| {
        if (fs_util.fileExists(io, pp)) {
            try fs_util.copyFileCreatingParents(io, pp, try fs_util.path.join(a, &.{ stage, "proguard.txt" }));
        }
    }

    if (opts.res_dir) |rd| try copySubDir(a, gpa, io, rd, try fs_util.path.join(a, &.{ stage, "res" }));
    if (opts.assets_dir) |ad| try copySubDir(a, gpa, io, ad, try fs_util.path.join(a, &.{ stage, "assets" }));
    if (opts.jni_dir) |jd| try copySubDir(a, gpa, io, jd, try fs_util.path.join(a, &.{ stage, "jni" }));
    if (opts.data_binding_dir) |dbd| try copySubDir(a, gpa, io, dbd, try fs_util.path.join(a, &.{ stage, "data-binding" }));
    if (opts.prefab_dir) |pd| try copySubDir(a, gpa, io, pd, try fs_util.path.join(a, &.{ stage, "prefab" }));
    if (opts.lint_jar_path) |lp| {
        if (fs_util.fileExists(io, lp)) {
            try fs_util.copyFileCreatingParents(io, lp, try fs_util.path.join(a, &.{ stage, "lint.jar" }));
        }
    }

    const meta = try std.fmt.allocPrint(
        a,
        "aarFormatVersion=1.0\naarMetadataVersion=1.0\nminCompileSdk=1\nminAndroidGradlePluginVersion=1.0.0\n",
        .{},
    );
    _ = opts.min_sdk;
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ stage, "META-INF", "com", "android", "build", "gradle", "aar-metadata.properties" }), meta);

    try jar_writer.writeDeterministicJar(gpa, io, .{
        .input_dirs = &.{stage},
        .output_jar_path = opts.output_aar_path,
        .write_manifest = false,
    });
}

fn copySubDir(a: Allocator, gpa: Allocator, io: Io, src: []const u8, dst: []const u8) !void {
    if (!fs_util.dirExists(io, src)) return;
    const files = try fs_util.collectFilesSorted(gpa, io, src, null);
    defer fs_util.freeStringList(gpa, files);
    for (files) |rel| {
        try fs_util.copyFileCreatingParents(io, try fs_util.path.join(a, &.{ src, rel }), try fs_util.path.join(a, &.{ dst, rel }));
    }
}

pub const LibraryBuildOptions = struct {
    storage_mode: ephemeral.StorageMode = .persistent_cas,
    build_type: []const u8 = "release",
    flavors: []const []const u8 = &.{},
    output_override: ?[]const u8 = null,
    publish_remote: bool = false,
    publish_local: bool = false,
    kotlinc_override: ?[]const u8 = null,
    local_m2_dir: ?[]const u8 = null,
    max_jobs: usize = 0,
    offline: bool = false,
    quiet: bool = false,
};

pub const LibraryBuildResult = struct {
    gpa: Allocator,
    success: bool,
    aar_path: []u8 = &.{},
    aar_size: u64 = 0,
    aar_sha256: [64]u8 = @splat('0'),
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *LibraryBuildResult) void {
        if (self.aar_path.len > 0) self.gpa.free(self.aar_path);
        if (self.error_msg) |em| self.gpa.free(em);
    }
};

pub fn buildAndroidLibraryAar(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    lib_proj: *const model.ProjectConfig,
    cas: ?*cas_mod.CacheStore,
    env_map: ?*const std.process.Environ.Map,
    toolchains: *iface.ToolchainRegistry,
    build_metrics: ?*metrics.BuildMetrics,
    stdout: *Io.Writer,
    opts: LibraryBuildOptions,
) anyerror!LibraryBuildResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var scratch = try ephemeral.ScratchSpace.init(gpa, io, env_map);
    defer scratch.cleanup();

    if (!opts.quiet) {
        progress.note("[eldrag] Native Android Library ({s}, zero Gradle)", .{opts.storage_mode.label()});
    }
    _ = stdout;

    var sdk = try sdk_mod.discover(
        gpa,
        io,
        env_map,
        lib_proj.android.compile_sdk,
        lib_proj.android.build_tools_version,
        lib_proj.android.ndk_version,
    );
    defer sdk.deinit();

    const v = try variant_mod.resolve(a, lib_proj.android, .{ .flavors = opts.flavors, .build_type = opts.build_type });
    const ns = blk: {
        if (lib_proj.android.namespace) |n| break :blk n;
        const mf = try fs_util.path.join(a, &.{ lib_proj.dir, "src", "main", "AndroidManifest.xml" });
        if (fs_util.readFileAlloc(a, io, mf, 512 * 1024) catch null) |xml| {
            if (aar_mod.parseManifestPackage(xml)) |mp| break :blk try a.dupe(u8, mp);
        }
        break :blk try std.fmt.allocPrint(a, "com.eldrag.{s}", .{lib_proj.name});
    };
    const min_sdk = std.fmt.parseInt(u32, v.min_sdk orelse "24", 10) catch 24;
    const target_sdk = std.fmt.parseInt(u32, v.target_sdk orelse (lib_proj.android.compile_sdk orelse "34"), 10) catch sdk.compile_sdk;

    if (lib_proj.hasPlugin(.android_fused_library)) {
        return buildFusedLibraryAar(gpa, io, ws, lib_proj, cas, env_map, toolchains, build_metrics, opts);
    }

    // Gather external dependencies, local project deps, lintPublish & repos
    var deps: std.ArrayList(model.ExternalDep) = .empty;
    var ksp_deps: std.ArrayList(model.ExternalDep) = .empty;
    var apt_deps: std.ArrayList(model.ExternalDep) = .empty;
    var local_proj_deps: std.ArrayList([]const u8) = .empty;
    var lint_proj_path: ?[]const u8 = null;
    var repos: std.ArrayList(model.RepoSpec) = .empty;
    for (lib_proj.repositories.items) |r| try repos.append(a, r);
    var has_google = false;
    var has_central = false;
    for (repos.items) |r| {
        if (r.kind == .google) has_google = true;
        if (r.kind == .maven_central) has_central = true;
    }
    if (!has_google) try repos.append(a, model.RepoSpec.google());
    if (!has_central) try repos.append(a, model.RepoSpec.mavenCentral());

    for (lib_proj.dependencies.items) |d| {
        if (d.scope.isTest() or d.scope == .baseline_profile) continue;
        if (d.variant) |vq| if (!v.matches(vq)) continue;
        if (d.scope == .lint_publish) {
            if (d.target == .project) lint_proj_path = d.target.project;
            continue;
        }
        if (d.target == .project) {
            try local_proj_deps.append(a, d.target.project);
            continue;
        }
        if (d.target != .external) continue;
        switch (d.scope) {
            .ksp => try ksp_deps.append(a, d.target.external),
            .annotation_processor, .kapt => try apt_deps.append(a, d.target.external),
            else => try deps.append(a, d.target.external),
        }
    }
    if (lib_proj.android.data_binding_enabled) {
        try deps.appendSlice(a, &databinding.runtime);
        try apt_deps.appendSlice(a, &databinding.compiler);
    }

    const has_kt = lib_proj.hasKotlin() or lib_proj.android.compose_enabled;
    const kt_ver = lib_proj.kotlinVersion();
    if (has_kt) {
        var has_stdlib = false;
        for (deps.items) |d| {
            if (std.mem.eql(u8, d.group, "org.jetbrains.kotlin") and std.mem.eql(u8, d.artifact, "kotlin-stdlib")) {
                has_stdlib = true;
                break;
            }
        }
        if (!has_stdlib) {
            try deps.append(a, .{ .group = "org.jetbrains.kotlin", .artifact = "kotlin-stdlib", .version = kt_ver });
        }
    }

    const deps_eph = if (opts.storage_mode == .ephemeral) try scratch.subDir("deps") else null;
    defer if (deps_eph) |de| gpa.free(de);

    const vm_opt = try resolver_mod.loadVerificationMetadata(a, io, ws.root_dir);
    var res = resolver_mod.Resolver.init(gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = deps_eph,
        .android_build_type = v.base_type,
        .resolution_strategy = lib_proj.resolution_strategy,
        .verification_hashes = if (vm_opt) |*vm| vm else null,
        .max_concurrency = if (opts.max_jobs > 0) opts.max_jobs else 16,
    });
    defer res.deinit();
    if (build_metrics) |m| res.setMetrics(m);

    var resolved = try res.resolve(deps.items, repos.items);
    defer resolved.deinit();

    var aar_inputs: std.ArrayList(aar_mod.AarInput) = .empty;
    var dep_jars: std.ArrayList([]const u8) = .empty;
    for (lib_proj.dependencies.items) |d| {
        if (d.target == .local_file or d.target == .local_file_tree) {
            var locals: std.ArrayList([]const u8) = .empty;
            try manifest_mod.collectLocalDepFiles(a, gpa, io, lib_proj.dir, d.target, repos.items, &locals);
            for (locals.items) |lp| {
                if (std.mem.endsWith(u8, lp, ".aar")) {
                    const sha = (hash.sha256FileWithSize(io, lp) catch continue).hex;
                    try aar_inputs.append(a, .{ .name = fs_util.path.basename(lp), .aar_path = lp, .sha256 = sha });
                } else if (std.mem.endsWith(u8, lp, ".jar")) {
                    try dep_jars.append(a, lp);
                }
            }
        }
    }
    for (resolved.artifacts) |art| {
        if (std.mem.eql(u8, art.ext, "aar") or std.mem.endsWith(u8, art.jar_path, ".aar")) {
            try aar_inputs.append(a, .{
                .name = try std.fmt.allocPrint(a, "{s}_{s}", .{ art.coord.group, art.coord.artifact }),
                .aar_path = art.jar_path,
                .sha256 = art.sha256,
            });
        } else {
            try dep_jars.append(a, art.jar_path);
        }
    }

    const aars_dir = try scratch.subDir("aars");
    defer gpa.free(aars_dir);
    const extracted = try aar_mod.extractAarsParallel(gpa, io, aar_inputs.items, aars_dir, opts.max_jobs, if (if (opts.storage_mode == .persistent_cas) cas else null) |c|
        try fs_util.path.join(a, &.{ c.root_dir, "tool-cache", "aar" })
    else
        null);
    defer aar_mod.freeExtractedAars(gpa, extracted);
    for (extracted) |ea| {
        for (ea.classes_jars) |cj| try dep_jars.append(a, cj);
    }

    const gen_dir = try scratch.subDir("gen");
    defer gpa.free(gen_dir);
    const src_manifest = try fs_util.path.join(a, &.{ lib_proj.dir, "src", "main", "AndroidManifest.xml" });
    const manifest_out = try fs_util.path.join(a, &.{ gen_dir, "AndroidManifest.xml" });
    if (fs_util.fileExists(io, src_manifest)) {
        try manifest_merger.mergeManifests(gpa, io, .{
            .app_manifest_path = src_manifest,
            .application_id = ns,
            .namespace = ns,
            .min_sdk = min_sdk,
            .target_sdk = target_sdk,
            .output_path = manifest_out,
        });
    } else {
        try fs_util.writeFileAtomic(gpa, io, manifest_out, try std.fmt.allocPrint(a, "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\" package=\"{s}\" />\n", .{ns}));
    }

    // Collect library source, res, assets, jniLibs dirs
    var src_dirs: std.ArrayList([]const u8) = .empty;
    var res_dirs: std.ArrayList(resources.ResourceDirInput) = .empty;
    var raw_res_dirs: std.ArrayList([]const u8) = .empty;
    for (extracted) |ea| {
        if (ea.res_dir) |rd| try res_dirs.append(a, .{ .dir_path = rd, .label = ea.name });
    }
    const sets_len = v.source_sets.len + 1;
    for (0..sets_len) |i| {
        const set = if (i == 0) "main" else v.source_sets[i - 1];
        for ([_][]const u8{ "java", "kotlin" }) |lang| {
            const sd = try fs_util.path.join(a, &.{ lib_proj.dir, "src", set, lang });
            if (fs_util.dirExists(io, sd)) try src_dirs.append(a, sd);
        }
        const rd = try fs_util.path.join(a, &.{ lib_proj.dir, "src", set, "res" });
        if (fs_util.dirExists(io, rd)) {
            try res_dirs.append(a, .{ .dir_path = rd, .label = set });
            try raw_res_dirs.append(a, rd);
        }
        for (lib_proj.android.source_sets) |sso| {
            if (!std.mem.eql(u8, sso.name, set)) continue;
            for (sso.java_dirs) |d| {
                const full = try fs_util.resolvePath(a, lib_proj.dir, d);
                if (fs_util.dirExists(io, full)) try src_dirs.append(a, full);
            }
            for (sso.kotlin_dirs) |d| {
                const full = try fs_util.resolvePath(a, lib_proj.dir, d);
                if (fs_util.dirExists(io, full)) try src_dirs.append(a, full);
            }
            for (sso.res_dirs) |d| {
                const full = try fs_util.resolvePath(a, lib_proj.dir, d);
                if (fs_util.dirExists(io, full)) {
                    try res_dirs.append(a, .{ .dir_path = full, .label = set });
                    try raw_res_dirs.append(a, full);
                }
            }
        }
    }
    if (lib_proj.hasPlugin(.kotlin_multiplatform) or lib_proj.kotlin.is_multiplatform) {
        for ([_][]const u8{ "commonMain", "androidMain", "jvmMain" }) |kmp_set| {
            for ([_][]const u8{ "java", "kotlin" }) |lang| {
                const kd = try fs_util.path.join(a, &.{ lib_proj.dir, "src", kmp_set, lang });
                if (fs_util.dirExists(io, kd)) try src_dirs.append(a, kd);
            }
        }
    }
    if (v.res_values.len > 0) {
        const rv_dir = try fs_util.path.join(a, &.{ gen_dir, "resValues" });
        if (try resources.writeGradleResValuesXml(gpa, io, rv_dir, v.res_values)) {
            try res_dirs.append(a, .{ .dir_path = rv_dir, .label = "resValues" });
            try raw_res_dirs.append(a, rv_dir);
        }
    }

    if (lib_proj.android.build_config_enabled) {
        const bc_fields = try a.alloc(manifest_merger.BuildConfigField, v.build_config_fields.len);
        for (v.build_config_fields, bc_fields) |e, *slot| {
            slot.* = .{ .type_name = e.type_name, .name = e.name, .value_expr = e.value_expr };
        }
        const bc_dir = try fs_util.path.join(a, &.{ gen_dir, "buildconfig" });
        const bc_p = try manifest_merger.generateBuildConfig(gpa, io, bc_dir, ns, ns, opts.build_type, v.debuggable, v.version_code orelse 1, v.version_name orelse "1.0", bc_fields);
        gpa.free(bc_p);
        try src_dirs.append(a, bc_dir);
    }

    if (lib_proj.android.aidl_enabled) {
        const aidl_bin = try fs_util.path.join(a, &.{ sdk.build_tools_dir, "aidl" });
        const fw_aidl = try fs_util.path.join(a, &.{ fs_util.path.dirname(sdk.android_jar) orelse "", "framework.aidl" });
        const aidl_out = try fs_util.path.join(a, &.{ gen_dir, "aidl" });
        const aidl_in = try fs_util.path.join(a, &.{ lib_proj.dir, "src", "main", "aidl" });
        if (try codegen.compileAidl(a, gpa, io, aidl_bin, fw_aidl, &.{aidl_in}, &.{aidl_in}, aidl_out)) |err| {
            return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "aidl failed:\n{s}", .{err}) };
        }
        try src_dirs.append(a, aidl_out);
    }

    if (lib_proj.android.view_binding_enabled) {
        const vb_out = try fs_util.path.join(a, &.{ gen_dir, "viewbinding" });
        try codegen.generateViewBindings(a, gpa, io, ns, raw_res_dirs.items, vb_out);
        try src_dirs.append(a, vb_out);
    }
    if (lib_proj.hasPlugin(.nav_safeargs)) {
        const sa_out = try fs_util.path.join(a, &.{ gen_dir, "safeargs" });
        if ((try plugins_mod.generateSafeArgs(a, gpa, io, ns, raw_res_dirs.items, sa_out)) > 0) {
            try src_dirs.append(a, sa_out);
        }
    }

    // Compile transitive local project(...) dependencies (JVM/Kotlin/Android library sources)
    for (local_proj_deps.items, 0..) |pp, pi| {
        const sub_p = ws.findProject(pp) orelse continue;
        const sub_res_d = try fs_util.path.join(a, &.{ sub_p.dir, "src", "main", "res" });
        if (fs_util.dirExists(io, sub_res_d)) {
            try res_dirs.append(a, .{ .dir_path = sub_res_d, .label = sub_p.name });
            try raw_res_dirs.append(a, sub_res_d);
        }
        var sub_kt: std.ArrayList([]const u8) = .empty;
        var sub_java: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "java", "kotlin" }) |lang| {
            const sd = try fs_util.path.join(a, &.{ sub_p.dir, "src", "main", lang });
            if (!fs_util.dirExists(io, sd)) continue;
            const fs = try fs_util.collectFilesSorted(gpa, io, sd, null);
            defer fs_util.freeStringList(gpa, fs);
            for (fs) |rel| {
                const full = try fs_util.path.join(a, &.{ sd, rel });
                if (std.mem.endsWith(u8, rel, ".kt")) try sub_kt.append(a, full);
                if (std.mem.endsWith(u8, rel, ".java")) try sub_java.append(a, full);
            }
        }
        if (sub_kt.items.len == 0 and sub_java.items.len == 0) continue;
        const sub_cls = try fs_util.path.join(a, &.{ scratch.root_dir, try std.fmt.allocPrint(a, "sub_{d}_cls", .{pi}) });
        if (sub_kt.items.len > 0) {
            try toolchains.ensureKotlin(.{
                .kotlinc_override = opts.kotlinc_override,
                .kotlin_version = kt_ver,
                .offline = opts.offline,
            }, if (opts.storage_mode == .persistent_cas) cas else null);
            const skc = try kotlin_tc.compileKotlin(gpa, io, &toolchains.java, &toolchains.kotlin, .{
                .module_name = sub_p.name,
                .kt_sources = sub_kt.items,
                .java_sources = sub_java.items,
                .output_dir = sub_cls,
                .argfile_path = try fs_util.path.join(a, &.{ gen_dir, try std.fmt.allocPrint(a, "sub_{d}_kt.args", .{pi}) }),
                .classpath = dep_jars.items,
                .cwd = sub_p.dir,
            }, build_metrics);
            defer gpa.free(skc.output);
            if (!skc.success) return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "kotlinc {s} failed:\n{s}", .{ pp, skc.output }) };
        }
        if (sub_java.items.len > 0) {
            const sjc = try java_tc.compileJava(gpa, io, &toolchains.java, .{
                .source_files = sub_java.items,
                .output_dir = sub_cls,
                .argfile_path = try fs_util.path.join(a, &.{ gen_dir, try std.fmt.allocPrint(a, "sub_{d}_jc.args", .{pi}) }),
                .classpath = dep_jars.items,
                .cwd = sub_p.dir,
            }, build_metrics);
            defer gpa.free(sjc.output);
            if (!sjc.success) return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "javac {s} failed:\n{s}", .{ pp, sjc.output }) };
        }
        const sub_jar = try fs_util.path.join(a, &.{ scratch.root_dir, try std.fmt.allocPrint(a, "sub_{d}.jar", .{pi}) });
        try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{sub_cls}, .output_jar_path = sub_jar });
        try dep_jars.append(a, sub_jar);
    }

    // Library Data Binding layout processing (runs before aapt2)
    var db_res: ?databinding.Result = null;
    if (lib_proj.android.data_binding_enabled) {
        var db_raw_dirs: std.ArrayList([]const u8) = .empty;
        for (raw_res_dirs.items) |rd| try db_raw_dirs.append(a, rd);
        var aar_dirs: std.ArrayList([]const u8) = .empty;
        for (extracted) |ea| try aar_dirs.append(a, ea.extract_dir);
        var db_tools_res = try res.resolve(&databinding.compiler, repos.items);
        defer db_tools_res.deinit();
        var db_tool_jars: std.ArrayList([]const u8) = .empty;
        for (db_tools_res.artifacts) |art| {
            if (std.mem.endsWith(u8, art.jar_path, ".jar")) try db_tool_jars.append(a, try a.dupe(u8, art.jar_path));
        }
        const done = try databinding.process(a, gpa, io, .{
            .java_path = toolchains.java.java_path,
            .tool_jars = db_tool_jars.items,
            .package = ns,
            .min_sdk = min_sdk,
            .is_library = true,
            .res_dirs = db_raw_dirs.items,
            .aar_dirs = aar_dirs.items,
            .work_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "databinding" }),
        });
        switch (done) {
            .failed => |msg| return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "library data binding failed:\n{s}", .{msg}) },
            .ok => |r| {
                db_res = r;
                try src_dirs.append(a, r.java_dir);
                for (r.res_dirs, 0..) |proc_dir, idx| {
                    raw_res_dirs.items[idx] = proc_dir;
                    for (res_dirs.items) |*rdi| {
                        if (std.mem.eql(u8, rdi.dir_path, db_raw_dirs.items[idx])) rdi.dir_path = proc_dir;
                    }
                }
            },
        }
    }

    // Run aapt2 to emit R.txt and R.java (compiled separately so R.class stays out of library classes.jar)
    const r_java_dir = try fs_util.path.join(a, &.{ gen_dir, "r_java" });
    const r_txt_path = try fs_util.path.join(a, &.{ gen_dir, "R.txt" });
    const ap_path = try fs_util.path.join(a, &.{ scratch.root_dir, "lib.ap_" });
    const r_classes_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "r_classes" });
    var r_cp: std.ArrayList([]const u8) = .empty;
    try r_cp.append(a, sdk.android_jar);

    if (raw_res_dirs.items.len > 0) {
        const flat_dir = try scratch.subDir("res-flat");
        defer gpa.free(flat_dir);
        const r_out = try resources.compileAndLinkResources(gpa, io, .{
            .sdk = &sdk,
            .res_dirs = res_dirs.items,
            .merged_manifest_path = manifest_out,
            .application_package = ns,
            .min_sdk = min_sdk,
            .target_sdk = target_sdk,
            .debug = v.debuggable,
            .scratch_dir = flat_dir,
            .output_ap_path = ap_path,
            .output_r_java_dir = r_java_dir,
            .output_r_txt_path = r_txt_path,
            .non_final_ids = true,
            .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "aapt2.args" }),
            .max_jobs = opts.max_jobs,
        }, build_metrics);
        defer gpa.free(r_out.output);
        if (!r_out.success) {
            return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "aapt2 failed:\n{s}", .{r_out.output}) };
        }
        const r_rels = try fs_util.collectFilesSorted(gpa, io, r_java_dir, ".java");
        defer fs_util.freeStringList(gpa, r_rels);
        if (r_rels.len > 0) {
            var r_abs: std.ArrayList([]const u8) = .empty;
            for (r_rels) |rel| try r_abs.append(a, try fs_util.path.join(a, &.{ r_java_dir, rel }));
            const r_jc = try java_tc.compileJava(gpa, io, &toolchains.java, .{
                .source_files = r_abs.items,
                .output_dir = r_classes_dir,
                .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "r_javac.args" }),
                .classpath = &.{sdk.android_jar},
                .source_compat = "17",
                .target_compat = "17",
                .cwd = lib_proj.dir,
            }, build_metrics);
            defer gpa.free(r_jc.output);
            if (!r_jc.success) {
                return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "javac R.java failed:\n{s}", .{r_jc.output}) };
            }
            try r_cp.append(a, r_classes_dir);
        }
    }

    var kt_files: std.ArrayList([]const u8) = .empty;
    var java_files: std.ArrayList([]const u8) = .empty;
    for (src_dirs.items) |sd| {
        const files = try fs_util.collectFilesSorted(gpa, io, sd, null);
        defer fs_util.freeStringList(gpa, files);
        for (files) |rel| {
            const full = try fs_util.path.join(a, &.{ sd, rel });
            if (std.mem.endsWith(u8, rel, ".kt")) try kt_files.append(a, full);
            if (std.mem.endsWith(u8, rel, ".java")) try java_files.append(a, full);
        }
    }

    var cp: std.ArrayList([]const u8) = .empty;
    try cp.appendSlice(a, r_cp.items);
    try cp.appendSlice(a, dep_jars.items);

    const cls_dir = try scratch.subDir("classes");
    defer gpa.free(cls_dir);
    try fs_util.createDirPath(io, cls_dir);

    if (ksp_deps.items.len > 0) {
        const ksp_work = try scratch.subDir("ksp");
        defer gpa.free(ksp_work);
        const ksp_dwork = try scratch.subDir("ksp-deps");
        defer gpa.free(ksp_dwork);
        const job: ksp.KspJob = .{
            .module_name = lib_proj.name,
            .project_base_dir = lib_proj.dir,
            .kotlin_version = kt_ver,
            .ksp_version = lib_proj.android.ksp_version orelse ksp.kspVersionForKotlin(kt_ver),
            .processor_deps = ksp_deps.items,
            .src_dirs = src_dirs.items,
            .ap_options = lib_proj.android.ksp_args,
        };
        var ksp_res = try ksp.runKspJob(gpa, io, &job, .{
            .java_path = toolchains.java.java_path,
            .compile_classpath = cp.items,
            .storage_mode = opts.storage_mode,
            .cas = cas,
            .local_m2_dir = opts.local_m2_dir,
            .scratch_dir = ksp_work,
            .deps_scratch_dir = ksp_dwork,
            .offline = opts.offline,
            .extra_repos = repos.items,
            .max_jobs = opts.max_jobs,
        }, build_metrics);
        defer ksp_res.deinit();
        if (!ksp_res.success) {
            return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "KSP failed:\n{s}", .{ksp_res.output}) };
        }
        for ([_][]const u8{ ksp_res.kotlin_out_dir, ksp_res.java_out_dir }) |dir| {
            if (!fs_util.dirExists(io, dir)) continue;
            const gen_files = try fs_util.collectFilesSorted(gpa, io, dir, null);
            defer fs_util.freeStringList(gpa, gen_files);
            for (gen_files) |rel| {
                const full = try fs_util.path.join(a, &.{ dir, rel });
                if (std.mem.endsWith(u8, rel, ".kt")) try kt_files.append(a, full);
                if (std.mem.endsWith(u8, rel, ".java")) try java_files.append(a, full);
            }
        }
    }

    if (kt_files.items.len > 0) {
        try toolchains.ensureKotlin(.{
            .kotlinc_override = opts.kotlinc_override,
            .kotlin_version = kt_ver,
            .offline = opts.offline,
            .require_exact_version = lib_proj.kotlin.version != null,
        }, if (opts.storage_mode == .persistent_cas) cas else null);
        const plugins = try kotlin_tc.compilerPlugins(a, lib_proj);
        const plugin_jars = try kotlin_tc.resolvePluginJars(a, gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{
            .offline = opts.offline,
            .local_m2_dir = opts.local_m2_dir,
        }, repos.items, plugins.artifacts, kt_ver);
        const kc = try kotlin_tc.compileKotlin(gpa, io, &toolchains.java, &toolchains.kotlin, .{
            .module_name = lib_proj.name,
            .kt_sources = kt_files.items,
            .java_sources = java_files.items,
            .output_dir = cls_dir,
            .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "kt.args" }),
            .classpath = cp.items,
            .jvm_target = lib_proj.kotlin.jvm_target orelse "17",
            .jvm_default = lib_proj.kotlin.jvm_default,
            .language_version = lib_proj.kotlin.language_version,
            .api_version = lib_proj.kotlin.api_version,
            .all_warnings_as_errors = lib_proj.kotlin.all_warnings_as_errors,
            .explicit_api_mode = lib_proj.kotlin.explicit_api_mode,
            .opt_in = lib_proj.kotlin.opt_in,
            .free_compiler_args = lib_proj.kotlin.free_compiler_args,
            .multiplatform = lib_proj.hasPlugin(.kotlin_multiplatform) or lib_proj.kotlin.is_multiplatform,
            .plugin_jars = plugin_jars,
            .plugin_options = plugins.options,
            .cwd = lib_proj.dir,
        }, build_metrics);
        defer gpa.free(kc.output);
        if (!kc.success) {
            return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "kotlinc failed:\n{s}", .{kc.output}) };
        }
    }

    if (java_files.items.len > 0) {
        var apt_jars: std.ArrayList([]const u8) = .empty;
        if (apt_deps.items.len > 0) {
            var apt_res = try res.resolve(apt_deps.items, repos.items);
            defer apt_res.deinit();
            for (apt_res.artifacts) |art| {
                if (std.mem.endsWith(u8, art.jar_path, ".jar")) try apt_jars.append(a, try a.dupe(u8, art.jar_path));
            }
        }
        var jcp: std.ArrayList([]const u8) = .empty;
        try jcp.append(a, cls_dir);
        try jcp.appendSlice(a, cp.items);
        var proc_args: std.ArrayList(model.KeyValPair) = .empty;
        try proc_args.appendSlice(a, lib_proj.android.ksp_args);
        if (db_res) |dbr| try proc_args.appendSlice(a, dbr.args);
        const jc = try java_tc.compileJava(gpa, io, &toolchains.java, .{
            .source_files = java_files.items,
            .output_dir = cls_dir,
            .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "java.args" }),
            .classpath = jcp.items,
            .source_compat = "17",
            .target_compat = "17",
            .processor_path = apt_jars.items,
            .processor_args = proc_args.items,
            .compiler_args = lib_proj.java.compiler_args,
            .generated_dir = try fs_util.path.join(a, &.{ gen_dir, "apt" }),
            .cwd = lib_proj.dir,
        }, build_metrics);
        defer gpa.free(jc.output);
        if (!jc.success) {
            return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "javac failed:\n{s}", .{jc.output}) };
        }
    }
    if (lib_proj.hasPlugin(.hilt)) {
        if (try hilt.transformDir(a, gpa, io, cls_dir)) |missing| {
            return .{ .gpa = gpa, .success = false, .error_msg = try std.fmt.allocPrint(gpa, "{s}: {s} was not generated; declare the Hilt compiler with ksp or kapt", .{ lib_proj.name, missing }) };
        }
    }

    // Build optional CMake / ndk-build native libraries into jni/<abi>/*.so
    var cmake_jni_dir: ?[]const u8 = null;
    if (lib_proj.android.cmake_path) |cmake_rel| {
        const cmake_abs = try fs_util.resolvePath(a, lib_proj.dir, cmake_rel);
        const cmake_dir = if (fs_util.dirExists(io, cmake_abs)) cmake_abs else (fs_util.path.dirname(cmake_abs) orelse lib_proj.dir);
        const abis = if (v.cmake_flags.abi_filters.len > 0)
            v.cmake_flags.abi_filters
        else if (lib_proj.android.abi_filters.len > 0)
            lib_proj.android.abi_filters
        else
            &[_][]const u8{ "arm64-v8a", "armeabi-v7a", "x86_64" };
        const pf_res: prefab_mod.PrefabGenerateResult = .{ .gpa = gpa, .prefab_root = try a.dupe(u8, ""), .package_count = 0 };
        var ndk_res = try ndk_cmake.buildNativeLibraries(gpa, io, .{
            .sdk = &sdk,
            .prefab = &pf_res,
            .specs = &.{.{
                .name = lib_proj.name,
                .source_dir = cmake_dir,
                .extra_cmake_args = v.cmake_flags.arguments,
                .c_flags = v.cmake_flags.c_flags,
                .cpp_flags = v.cmake_flags.cpp_flags,
                .targets = v.cmake_flags.targets,
                .min_sdk = min_sdk,
                .build_type = if (v.debuggable) "Debug" else "Release",
            }},
            .abis = abis,
            .scratch_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "ndk" }),
            .max_jobs = opts.max_jobs,
        }, build_metrics);
        defer ndk_res.deinit();
        if (!ndk_res.success) {
            return .{ .gpa = gpa, .success = false, .error_msg = try gpa.dupe(u8, ndk_res.error_output orelse "library CMake build failed") };
        }
        if (ndk_res.native_libs.len > 0) {
            const jroot = try fs_util.path.join(a, &.{ scratch.root_dir, "lib-jni" });
            for (ndk_res.native_libs) |nl| {
                const sub = if (std.mem.startsWith(u8, nl.archive_path, "lib/")) nl.archive_path["lib/".len..] else nl.archive_path;
                try fs_util.copyFileCreatingParents(io, nl.file_path, try fs_util.path.join(a, &.{ jroot, sub }));
            }
            cmake_jni_dir = jroot;
        }
    }
    if (lib_proj.android.ndk_build_path) |mk_rel| {
        const mk_abs = try fs_util.resolvePath(a, lib_proj.dir, mk_rel);
        const amk_cand = try fs_util.path.join(a, &.{ fs_util.path.dirname(mk_abs) orelse lib_proj.dir, "Application.mk" });
        const abis = if (v.ndk_build_flags.abi_filters.len > 0)
            v.ndk_build_flags.abi_filters
        else if (lib_proj.android.abi_filters.len > 0)
            lib_proj.android.abi_filters
        else
            &[_][]const u8{ "arm64-v8a", "armeabi-v7a", "x86_64" };
        var nb_res = try ndk_cmake.buildNdkBuildLibraries(gpa, io, .{
            .sdk = &sdk,
            .specs = &.{.{
                .name = lib_proj.name,
                .android_mk_path = mk_abs,
                .application_mk_path = if (fs_util.fileExists(io, amk_cand)) amk_cand else null,
                .arguments = v.ndk_build_flags.arguments,
                .c_flags = v.ndk_build_flags.c_flags,
                .cpp_flags = v.ndk_build_flags.cpp_flags,
                .targets = v.ndk_build_flags.targets,
                .min_sdk = min_sdk,
            }},
            .abis = abis,
            .scratch_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "ndkbuild" }),
            .max_jobs = opts.max_jobs,
        }, build_metrics);
        defer nb_res.deinit();
        if (!nb_res.success) {
            return .{ .gpa = gpa, .success = false, .error_msg = try gpa.dupe(u8, nb_res.error_output orelse "library ndk-build failed") };
        }
        if (nb_res.native_libs.len > 0) {
            const jroot = cmake_jni_dir orelse try fs_util.path.join(a, &.{ scratch.root_dir, "lib-jni" });
            for (nb_res.native_libs) |nl| {
                const sub = if (std.mem.startsWith(u8, nl.archive_path, "lib/")) nl.archive_path["lib/".len..] else nl.archive_path;
                try fs_util.copyFileCreatingParents(io, nl.file_path, try fs_util.path.join(a, &.{ jroot, sub }));
            }
            cmake_jni_dir = jroot;
        }
    }

    // Build optional lintPublish(project(":lint")) -> lint.jar
    var lint_jar_out: ?[]const u8 = null;
    if (lint_proj_path) |lp| {
        if (ws.findProject(lp)) |lproj| {
            var lsrc: std.ArrayList([]const u8) = .empty;
            const ljdir = try fs_util.path.join(a, &.{ lproj.dir, "src", "main", "java" });
            if (fs_util.dirExists(io, ljdir)) {
                const lfs = try fs_util.collectFilesSorted(gpa, io, ljdir, ".java");
                defer fs_util.freeStringList(gpa, lfs);
                for (lfs) |rel| try lsrc.append(a, try fs_util.path.join(a, &.{ ljdir, rel }));
            }
            if (lsrc.items.len > 0) {
                const lcls = try fs_util.path.join(a, &.{ scratch.root_dir, "lint-cls" });
                const ljc = try java_tc.compileJava(gpa, io, &toolchains.java, .{
                    .source_files = lsrc.items,
                    .output_dir = lcls,
                    .argfile_path = try fs_util.path.join(a, &.{ gen_dir, "lint.args" }),
                    .classpath = dep_jars.items,
                    .cwd = lproj.dir,
                }, build_metrics);
                defer gpa.free(ljc.output);
                if (ljc.success) {
                    const lj = try fs_util.path.join(a, &.{ scratch.root_dir, "lint.jar" });
                    try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{lcls}, .output_jar_path = lj });
                    lint_jar_out = lj;
                }
            }
        }
    }

    // Pack classes.jar (and main resources if any)
    var jar_inputs: std.ArrayList([]const u8) = .empty;
    try jar_inputs.append(a, cls_dir);
    const java_res_dir = try fs_util.path.join(a, &.{ lib_proj.dir, "src", "main", "resources" });
    if (fs_util.dirExists(io, java_res_dir)) try jar_inputs.append(a, java_res_dir);
    const classes_jar = try fs_util.path.join(a, &.{ scratch.root_dir, "classes.jar" });
    try jar_writer.writeDeterministicJar(gpa, io, .{
        .input_dirs = jar_inputs.items,
        .output_jar_path = classes_jar,
    });

    var pg_consumer_opt: ?[]const u8 = null;
    const default_pg_consumer = try fs_util.path.join(a, &.{ lib_proj.dir, "consumer-rules.pro" });
    if (v.consumer_proguard_files.len > 0) {
        var merged_pg: std.ArrayList(u8) = .empty;
        for (v.consumer_proguard_files) |cpf| {
            const full = try fs_util.resolvePath(a, lib_proj.dir, cpf);
            if (!fs_util.fileExists(io, full)) continue;
            const text = try fs_util.readFileAlloc(a, io, full, 4 * 1024 * 1024);
            try merged_pg.appendSlice(a, text);
            try merged_pg.append(a, '\n');
        }
        if (merged_pg.items.len > 0) {
            const mp = try fs_util.path.join(a, &.{ gen_dir, "consumer-rules.pro" });
            try fs_util.writeFileAtomic(gpa, io, mp, merged_pg.items);
            pg_consumer_opt = mp;
        }
    } else if (fs_util.fileExists(io, default_pg_consumer)) {
        pg_consumer_opt = default_pg_consumer;
    }
    const main_res = try fs_util.path.join(a, &.{ lib_proj.dir, "src", "main", "res" });
    const main_assets = try fs_util.path.join(a, &.{ lib_proj.dir, "src", "main", "assets" });
    const main_jni = cmake_jni_dir orelse try fs_util.path.join(a, &.{ lib_proj.dir, "src", "main", "jniLibs" });

    var prefab_aar_dir: ?[]const u8 = null;
    if (lib_proj.android.prefab_publishing_enabled and lib_proj.android.prefab_modules.len > 0) {
        const pf_out = try fs_util.path.join(a, &.{ scratch.root_dir, "prefab-aar" });
        const abis = if (lib_proj.android.abi_filters.len > 0) lib_proj.android.abi_filters else &[_][]const u8{ "arm64-v8a", "armeabi-v7a", "x86_64" };
        var pf_mods: std.ArrayList(ndk_cmake.PrefabAarModuleInput) = .empty;
        for (lib_proj.android.prefab_modules) |pm| {
            const hdr_dir: ?[]const u8 = if (pm.headers) |hd| try fs_util.resolvePath(a, lib_proj.dir, hd) else null;
            const AbiLib = @FieldType(ndk_cmake.PrefabAarModuleInput, "abi_libs");
            var abi_libs: std.ArrayList(std.meta.Child(AbiLib)) = .empty;
            const lib_base = if (pm.library_name) |ln| try std.fmt.allocPrint(a, "{s}.so", .{ln}) else try std.fmt.allocPrint(a, "lib{s}.so", .{pm.name});
            for (abis) |abi| {
                const cand = try fs_util.path.join(a, &.{ main_jni, abi, lib_base });
                if (fs_util.fileExists(io, cand)) try abi_libs.append(a, .{ .abi = abi, .so_path = cand });
            }
            try pf_mods.append(a, .{
                .name = pm.name,
                .headers_dir = hdr_dir,
                .library_name = pm.library_name,
                .abi_libs = abi_libs.items,
            });
        }
        try ndk_cmake.generatePrefabAarPackage(gpa, io, .{
            .package_name = lib_proj.name,
            .version = lib_proj.version,
            .modules = pf_mods.items,
            .out_prefab_dir = pf_out,
        });
        prefab_aar_dir = pf_out;
    }

    const final_aar = if (opts.output_override) |ov|
        try gpa.dupe(u8, ov)
    else
        try std.fmt.allocPrint(gpa, "{s}/build/outputs/aar/{s}-{s}.aar", .{ lib_proj.dir, lib_proj.name, v.name });
    errdefer gpa.free(final_aar);

    try packageAar(gpa, io, .{
        .manifest_path = manifest_out,
        .classes_jar_path = classes_jar,
        .r_txt_path = if (fs_util.fileExists(io, r_txt_path)) r_txt_path else null,
        .res_dir = if (fs_util.dirExists(io, main_res)) main_res else null,
        .assets_dir = if (fs_util.dirExists(io, main_assets)) main_assets else null,
        .jni_dir = if (fs_util.dirExists(io, main_jni)) main_jni else null,
        .proguard_path = pg_consumer_opt,
        .data_binding_dir = if (db_res) |dbr| dbr.aar_out_dir else null,
        .lint_jar_path = lint_jar_out,
        .prefab_dir = prefab_aar_dir,
        .min_sdk = min_sdk,
        .output_aar_path = final_aar,
    });

    if (opts.publish_remote or opts.publish_local) {
        const pub_repos: []const model.RepoSpec = if (opts.publish_local)
            &.{model.RepoSpec.mavenLocal()}
        else
            lib_proj.publish.repositories.items;
        if (pub_repos.len == 0) {
            return .{
                .gpa = gpa,
                .success = false,
                .aar_path = final_aar,
                .error_msg = try gpa.dupe(u8, "publishing { repositories { } } names no repository; use publishToMavenLocal"),
            };
        }
        const pom_xml = try publish.pomXmlWithPackaging(a, io, ws, lib_proj, "aar");
        const aar_bytes = try fs_util.readFileAlloc(a, io, final_aar, 1 << 30);
        const coords = try publish.coordinates(a, io, ws, lib_proj);
        var pub_files: std.ArrayList(publish.File) = .empty;
        try pub_files.append(a, .{ .suffix = ".pom", .bytes = pom_xml });
        try pub_files.append(a, .{ .suffix = ".aar", .bytes = aar_bytes });
        if (lib_proj.android.publishing.with_sources_jar or lib_proj.java.sources_jar) {
            const sj = try fs_util.path.join(a, &.{ scratch.root_dir, "sources.jar" });
            var sdirs: std.ArrayList([]const u8) = .empty;
            for (src_dirs.items) |sd| if (fs_util.dirExists(io, sd)) try sdirs.append(a, sd);
            if (sdirs.items.len > 0) {
                try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = sdirs.items, .output_jar_path = sj });
                try pub_files.append(a, .{ .suffix = "-sources.jar", .bytes = try fs_util.readFileAlloc(a, io, sj, 1 << 29) });
            }
        }
        if (lib_proj.android.publishing.with_javadoc_jar or lib_proj.java.javadoc_jar) {
            const jj_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "javadoc-empty" });
            try fs_util.createDirPath(io, jj_dir);
            const jj = try fs_util.path.join(a, &.{ scratch.root_dir, "javadoc.jar" });
            try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{jj_dir}, .output_jar_path = jj });
            try pub_files.append(a, .{ .suffix = "-javadoc.jar", .bytes = try fs_util.readFileAlloc(a, io, jj, 1 << 28) });
        }
        try pub_files.append(a, .{ .suffix = ".module", .bytes = try publish.moduleJson(a, io, ws, lib_proj, "aar", pub_files.items) });
        if (ws.cli_properties.get("signing.keyId")) |key_id| {
            const base_count = pub_files.items.len;
            for (0..base_count) |fi| {
                const f = pub_files.items[fi];
                if (try publish.signBytesGpg(a, gpa, io, f.bytes, key_id)) |sig| {
                    try pub_files.append(a, .{ .suffix = try std.mem.concat(a, u8, &.{ f.suffix, ".asc" }), .bytes = sig });
                }
            }
        }
        for (pub_repos) |repo| {
            const to = try publish.destination(a, ws, lib_proj, repo, opts.local_m2_dir);
            if (to == .http and opts.offline) {
                return .{
                    .gpa = gpa,
                    .success = false,
                    .aar_path = final_aar,
                    .error_msg = try std.fmt.allocPrint(gpa, "cannot publish to {s} with --offline", .{repo.url}),
                };
            }
            try publish.upload(a, io, to, coords, pub_files.items);
        }
    }

    const hr = try hash.sha256FileWithSize(io, final_aar);
    return .{
        .gpa = gpa,
        .success = true,
        .aar_path = final_aar,
        .aar_size = hr.size,
        .aar_sha256 = hr.hex,
    };
}

/// Builds a `com.android.fused-library` `.aar` by merging multiple AARs/JARs into a single archive.
pub fn buildFusedLibraryAar(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    fused_proj: *const model.ProjectConfig,
    cas: ?*cas_mod.CacheStore,
    env_map: ?*const std.process.Environ.Map,
    toolchains: *iface.ToolchainRegistry,
    build_metrics: ?*metrics.BuildMetrics,
    opts: LibraryBuildOptions,
) anyerror!LibraryBuildResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var scratch = try ephemeral.ScratchSpace.init(gpa, io, env_map);
    defer scratch.cleanup();

    const ns = fused_proj.android.namespace orelse try std.fmt.allocPrint(a, "com.eldrag.{s}", .{fused_proj.name});
    var aar_inputs: std.ArrayList(aar_mod.AarInput) = .empty;
    var ext_deps: std.ArrayList(model.ExternalDep) = .empty;
    var repos: std.ArrayList(model.RepoSpec) = .empty;
    for (fused_proj.repositories.items) |r| try repos.append(a, r);
    for (fused_proj.dependencies.items) |d| {
        switch (d.target) {
            .project => |pp| {
                const sp = ws.findProject(pp) orelse continue;
                if (sp.hasPlugin(.android_lib)) {
                    var discard: Io.Writer.Allocating = .init(gpa);
                    defer discard.deinit();
                    var sub_res = try buildAndroidLibraryAar(gpa, io, ws, sp, cas, env_map, toolchains, build_metrics, &discard.writer, opts);
                    defer sub_res.deinit();
                    if (!sub_res.success) return .{ .gpa = gpa, .success = false, .error_msg = try gpa.dupe(u8, sub_res.error_msg orelse "fused subproject failed") };
                    const sha = (hash.sha256FileWithSize(io, sub_res.aar_path) catch continue).hex;
                    const kept = try fs_util.path.join(a, &.{ scratch.root_dir, try std.fmt.allocPrint(a, "{s}.aar", .{sp.name}) });
                    try fs_util.copyFileCreatingParents(io, sub_res.aar_path, kept);
                    try aar_inputs.append(a, .{ .name = sp.name, .aar_path = kept, .sha256 = sha });
                }
            },
            .external => |ex| try ext_deps.append(a, ex),
            .local_file, .local_file_tree => {
                var locals: std.ArrayList([]const u8) = .empty;
                try manifest_mod.collectLocalDepFiles(a, gpa, io, fused_proj.dir, d.target, repos.items, &locals);
                for (locals.items) |lp| {
                    if (std.mem.endsWith(u8, lp, ".aar")) {
                        const sha = (hash.sha256FileWithSize(io, lp) catch continue).hex;
                        try aar_inputs.append(a, .{ .name = fs_util.path.basename(lp), .aar_path = lp, .sha256 = sha });
                    }
                }
            },
        }
    }
    var jars: std.ArrayList([]const u8) = .empty;
    if (ext_deps.items.len > 0) {
        var res = resolver_mod.Resolver.init(gpa, io, if (opts.storage_mode == .ephemeral) null else cas, .{ .offline = opts.offline, .local_m2_dir = opts.local_m2_dir });
        defer res.deinit();
        var resolved = try res.resolve(ext_deps.items, repos.items);
        defer resolved.deinit();
        for (resolved.artifacts) |art| {
            if (std.mem.endsWith(u8, art.jar_path, ".aar")) {
                try aar_inputs.append(a, .{ .name = art.coord.artifact, .aar_path = try a.dupe(u8, art.jar_path), .sha256 = art.sha256 });
            } else if (std.mem.endsWith(u8, art.jar_path, ".jar")) {
                try jars.append(a, try a.dupe(u8, art.jar_path));
            }
        }
    }

    const aars_dir = try fs_util.path.join(a, &.{ scratch.root_dir, "aars" });
    const extracted = try aar_mod.extractAarsParallel(gpa, io, aar_inputs.items, aars_dir, opts.max_jobs, null);
    defer aar_mod.freeExtractedAars(gpa, extracted);

    const fused_res = try fs_util.path.join(a, &.{ scratch.root_dir, "res" });
    const fused_assets = try fs_util.path.join(a, &.{ scratch.root_dir, "assets" });
    const fused_jni = try fs_util.path.join(a, &.{ scratch.root_dir, "jni" });
    const fused_cls = try fs_util.path.join(a, &.{ scratch.root_dir, "cls" });
    try fs_util.createDirPath(io, fused_cls);
    var lib_mfs: std.ArrayList([]const u8) = .empty;
    var pg_buf: std.ArrayList(u8) = .empty;
    for (extracted) |ea| {
        if (ea.manifest_path) |mp| try lib_mfs.append(a, mp);
        if (ea.res_dir) |rd| try copySubDir(a, gpa, io, rd, fused_res);
        if (ea.assets_dir) |ad| try copySubDir(a, gpa, io, ad, fused_assets);
        if (ea.jni_dir) |jd| try copySubDir(a, gpa, io, jd, fused_jni);
        if (ea.proguard_path) |pp| {
            const raw = fs_util.readFileAlloc(a, io, pp, 4 * 1024 * 1024) catch "";
            try pg_buf.appendSlice(a, raw);
            try pg_buf.append(a, '\n');
        }
        for (ea.classes_jars) |cj| try jars.append(a, cj);
    }
    for (jars.items) |jp| {
        var f = fs_util.openFile(io, jp, .{}) catch continue;
        defer f.close(io);
        var rb: [16 * 1024]u8 = undefined;
        var rdr = f.reader(io, &rb);
        var iter = std.zip.Iterator.init(&rdr) catch continue;
        var nbuf: [std.fs.max_path_bytes]u8 = undefined;
        while (try iter.next()) |ent| {
            const fnm = ent.getFilename(&rdr, &nbuf, .{ .allow_backslashes = true }) catch continue;
            if (fnm.len == 0 or std.mem.endsWith(u8, fnm, "/") or std.mem.startsWith(u8, fnm, "META-INF/MANIFEST.MF")) continue;
            var w: Io.Writer.Allocating = .init(gpa);
            defer w.deinit();
            ent.extractTo(&rdr, &w.writer) catch continue;
            try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ fused_cls, fnm }), w.written());
        }
    }
    const base_mf = try fs_util.path.join(a, &.{ scratch.root_dir, "base-manifest.xml" });
    try fs_util.writeFileAtomic(gpa, io, base_mf, try std.fmt.allocPrint(a, "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\" package=\"{s}\" />\n", .{ns}));
    const merged_mf = try fs_util.path.join(a, &.{ scratch.root_dir, "AndroidManifest.xml" });
    try manifest_merger.mergeManifests(gpa, io, .{
        .app_manifest_path = base_mf,
        .library_manifests = lib_mfs.items,
        .application_id = ns,
        .namespace = ns,
        .min_sdk = 24,
        .target_sdk = 34,
        .output_path = merged_mf,
    });
    const classes_jar = try fs_util.path.join(a, &.{ scratch.root_dir, "classes.jar" });
    try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{fused_cls}, .output_jar_path = classes_jar });
    var pg_path: ?[]const u8 = null;
    if (pg_buf.items.len > 0) {
        const p = try fs_util.path.join(a, &.{ scratch.root_dir, "proguard.txt" });
        try fs_util.writeFileAtomic(gpa, io, p, pg_buf.items);
        pg_path = p;
    }
    const final_aar = if (opts.output_override) |ov|
        try gpa.dupe(u8, ov)
    else
        try std.fmt.allocPrint(gpa, "{s}/build/outputs/aar/{s}.aar", .{ fused_proj.dir, fused_proj.name });
    errdefer gpa.free(final_aar);
    try packageAar(gpa, io, .{
        .manifest_path = merged_mf,
        .classes_jar_path = classes_jar,
        .res_dir = if (fs_util.dirExists(io, fused_res)) fused_res else null,
        .assets_dir = if (fs_util.dirExists(io, fused_assets)) fused_assets else null,
        .jni_dir = if (fs_util.dirExists(io, fused_jni)) fused_jni else null,
        .proguard_path = pg_path,
        .output_aar_path = final_aar,
    });
    const hr = try hash.sha256FileWithSize(io, final_aar);
    return .{ .gpa = gpa, .success = true, .aar_path = final_aar, .aar_size = hr.size, .aar_sha256 = hr.hex };
}

test "packageAar creates valid AAR archive that round-trips through aar.extractAar without MANIFEST.MF" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const mf = try fs_util.path.join(gpa, &.{ base, "AndroidManifest.xml" });
    defer gpa.free(mf);
    try fs_util.writeFileAtomic(gpa, io, mf, "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\" package=\"dev.eldrag.lib\"/>");

    const cls_jar = try fs_util.path.join(gpa, &.{ base, "classes.jar" });
    defer gpa.free(cls_jar);
    try fs_util.writeFileAtomic(gpa, io, cls_jar, "PK-classes-jar");

    const r_txt = try fs_util.path.join(gpa, &.{ base, "R.txt" });
    defer gpa.free(r_txt);
    try fs_util.writeFileAtomic(gpa, io, r_txt, "int string lib_name 0x7f010001\n");

    const pg = try fs_util.path.join(gpa, &.{ base, "consumer-rules.pro" });
    defer gpa.free(pg);
    try fs_util.writeFileAtomic(gpa, io, pg, "-keep class dev.eldrag.lib.** { *; }\n");

    const res_file = try fs_util.path.join(gpa, &.{ base, "res", "values", "strings.xml" });
    defer gpa.free(res_file);
    try fs_util.writeFileAtomic(gpa, io, res_file, "<resources><string name=\"lib_name\">Lib</string></resources>");

    const res_dir = try fs_util.path.join(gpa, &.{ base, "res" });
    defer gpa.free(res_dir);

    const out_aar = try fs_util.path.join(gpa, &.{ base, "out", "demo-release.aar" });
    defer gpa.free(out_aar);

    try packageAar(gpa, io, .{
        .manifest_path = mf,
        .classes_jar_path = cls_jar,
        .r_txt_path = r_txt,
        .res_dir = res_dir,
        .proguard_path = pg,
        .output_aar_path = out_aar,
    });

    const extract_dir = try fs_util.path.join(gpa, &.{ base, "extracted" });
    defer gpa.free(extract_dir);
    var ex = try aar_mod.extractAar(gpa, io, out_aar, extract_dir, "demo", false);
    defer ex.deinit();

    try testing.expectEqualStrings("dev.eldrag.lib", ex.package_name.?);
    try testing.expectEqual(@as(usize, 1), ex.classes_jars.len);
    try testing.expect(ex.r_txt_path != null);
    try testing.expect(ex.res_dir != null);
    try testing.expect(ex.proguard_path != null);

    // Confirm no META-INF/MANIFEST.MF and aar-metadata.properties exists
    const bad_mf = try fs_util.path.join(gpa, &.{ extract_dir, "META-INF", "MANIFEST.MF" });
    defer gpa.free(bad_mf);
    try testing.expect(!fs_util.fileExists(io, bad_mf));
    const good_meta = try fs_util.path.join(gpa, &.{ extract_dir, "META-INF", "com", "android", "build", "gradle", "aar-metadata.properties" });
    defer gpa.free(good_meta);
    try testing.expect(fs_util.fileExists(io, good_meta));
}

test "packageAar bundles data-binding and lint.jar and buildFusedLibraryAar merges two AARs" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Prepare AAR 1 with data-binding + lint.jar + proguard
    const cls1 = try fs_util.path.join(a, &.{ base, "c1" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ cls1, "com/one/A.txt" }), "A");
    const j1 = try fs_util.path.join(a, &.{ base, "c1.jar" });
    try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{cls1}, .output_jar_path = j1 });
    const mf1 = try fs_util.path.join(a, &.{ base, "m1.xml" });
    try fs_util.writeFileAtomic(gpa, io, mf1, "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\" package=\"com.one\"><uses-permission android:name=\"android.permission.INTERNET\"/></manifest>");
    const db1 = try fs_util.path.join(a, &.{ base, "db1" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ db1, "info.json" }), "{}");
    const lint1 = try fs_util.path.join(a, &.{ base, "lint1.jar" });
    try fs_util.writeFileAtomic(gpa, io, lint1, "LINTJAR");
    const aar1 = try fs_util.path.join(a, &.{ base, "a1.aar" });
    try packageAar(gpa, io, .{
        .manifest_path = mf1,
        .classes_jar_path = j1,
        .data_binding_dir = db1,
        .lint_jar_path = lint1,
        .output_aar_path = aar1,
    });
    const ex1_dir = try fs_util.path.join(a, &.{ base, "ex1" });
    var ex1 = try aar_mod.extractAar(gpa, io, aar1, ex1_dir, "a1", false);
    defer ex1.deinit();
    try testing.expect(fs_util.fileExists(io, try fs_util.path.join(a, &.{ ex1_dir, "data-binding", "info.json" })));
    try testing.expect(fs_util.fileExists(io, try fs_util.path.join(a, &.{ ex1_dir, "lint.jar" })));

    // Prepare AAR 2 and fuse both via buildFusedLibraryAar
    const cls2 = try fs_util.path.join(a, &.{ base, "c2" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ cls2, "com/two/B.txt" }), "B");
    const j2 = try fs_util.path.join(a, &.{ base, "c2.jar" });
    try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{cls2}, .output_jar_path = j2 });
    const mf2 = try fs_util.path.join(a, &.{ base, "m2.xml" });
    try fs_util.writeFileAtomic(gpa, io, mf2, "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\" package=\"com.two\"><uses-permission android:name=\"android.permission.ACCESS_NETWORK_STATE\"/></manifest>");
    const aar2 = try fs_util.path.join(a, &.{ base, "a2.aar" });
    try packageAar(gpa, io, .{ .manifest_path = mf2, .classes_jar_path = j2, .output_aar_path = aar2 });

    var ws = try model.WorkspaceConfig.init(gpa, "fused-ws", base);
    defer ws.deinit();
    var fused_proj: model.ProjectConfig = .{
        .path = ":fused",
        .name = "fused",
        .dir = base,
        .android = .{ .namespace = "com.fused.lib" },
    };
    try fused_proj.addPlugin(ws.alloc(), .{ .kind = .android_fused_library, .id = "com.android.fused-library" });
    try fused_proj.dependencies.append(ws.alloc(), .{ .scope = .implementation, .target = .{ .local_file = aar1 } });
    try fused_proj.dependencies.append(ws.alloc(), .{ .scope = .implementation, .target = .{ .local_file = aar2 } });
    var tc = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer tc.deinit();
    const out_fused = try fs_util.path.join(a, &.{ base, "fused.aar" });
    var fres = try buildFusedLibraryAar(gpa, io, &ws, &fused_proj, null, null, &tc, null, .{ .output_override = out_fused, .offline = true, .quiet = true });
    defer fres.deinit();
    try testing.expect(fres.success);

    const ex_fused_dir = try fs_util.path.join(a, &.{ base, "ex_fused" });
    var exf = try aar_mod.extractAar(gpa, io, out_fused, ex_fused_dir, "fused", false);
    defer exf.deinit();
    const merged_mf_txt = try fs_util.readFileAlloc(a, io, exf.manifest_path.?, 65536);
    try testing.expect(std.mem.indexOf(u8, merged_mf_txt, "android.permission.INTERNET") != null);
    try testing.expect(std.mem.indexOf(u8, merged_mf_txt, "android.permission.ACCESS_NETWORK_STATE") != null);
}
