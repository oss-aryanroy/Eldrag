const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const fp = @import("../cache/fingerprint.zig");
const model = @import("../model/build_model.zig");
const iface = @import("interface.zig");

pub const TierStatus = enum {
    full_native,
    partial_with_bridge,
    unsupported_native,

    pub fn label(self: TierStatus) []const u8 {
        return switch (self) {
            .full_native => "Tier 1 Native (Zero Daemon)",
            .partial_with_bridge => "Tier 2 Required (Gradle Tooling Bridge)",
            .unsupported_native => "Tier 3 Required (Ephemeral Gradle Bridge)",
        };
    }
};

/// Contract for the Phase 2 ephemeral Gradle Tooling API JVM exporter.
/// Eldrag spawns a one-shot JVM extractor only on build-script cache miss,
/// receives this normalized JSON IR, stores it in CAS, and exits the JVM immediately.
pub const ToolingModelContract = struct {
    schema_version: u32 = 1,
    gradle_version: []const u8,
    root_name: []const u8,
    projects: []const ToolingProjectIR,
};

pub const ToolingProjectIR = struct {
    path: []const u8,
    dir: []const u8,
    plugins: []const []const u8,
    compile_classpath: []const []const u8,
    runtime_classpath: []const []const u8,
    test_compile_classpath: []const []const u8,
    test_runtime_classpath: []const []const u8,
    main_class: ?[]const u8 = null,
};

pub const ProjectCompatSummary = struct {
    project_path: []const u8,
    config_compat: TierStatus,
    task_compat: TierStatus,
    plugin_compat: TierStatus,
    android: model.AndroidConfig = .{},
    is_android: bool = false,
    issues: []const model.CompatIssue,
};

pub const CompatReport = struct {
    gpa: Allocator,
    overall: TierStatus,
    rn_root_dir: ?[]const u8 = null,
    projects: []ProjectCompatSummary,

    pub fn deinit(self: *CompatReport) void {
        self.gpa.free(self.projects);
    }
};

/// Returns true when the workspace is a native-supported Android or React Native build
/// that Eldrag can compile and package directly in Zig with zero Gradle invocation.
pub fn canBuildNativelyAndroid(ws: *const model.WorkspaceConfig) bool {
    var has_android_app = false;
    const is_rn = ws.rn_root_dir != null;
    for (ws.projects.items) |proj| {
        if (proj.hasPlugin(.android_app)) has_android_app = true;
        if (proj.android.is_react_native and !is_rn) return false;
        for (proj.plugins.items) |p| {
            switch (p.kind) {
                .groovy, .unknown => return false,
                .react_native => if (!is_rn) return false,
                else => {},
            }
        }
    }
    return has_android_app;
}

/// Evaluates Gradle compatibility explicitly across the three independent axes:
/// 1. Configuration Compatibility (DSL / settings parsing)
/// 2. Task Execution Compatibility (native DAG vs custom Gradle tasks)
/// 3. Plugin Compatibility (built-in JVM plugins vs third-party / Android / RN plugins)
pub fn analyzeWorkspaceCompatibility(gpa: Allocator, ws: *const model.WorkspaceConfig) !CompatReport {
    const summaries = try gpa.alloc(ProjectCompatSummary, ws.projects.items.len);
    const native_android = canBuildNativelyAndroid(ws);
    var overall: TierStatus = .full_native;

    for (ws.projects.items, 0..) |proj, i| {
        var cfg: TierStatus = .full_native;
        const tsk: TierStatus = .full_native;
        var plg: TierStatus = .full_native;

        for (proj.plugins.items) |p| {
            switch (p.kind) {
                .java, .java_library, .application, .kotlin_jvm => {},
                .android_app, .android_lib, .android_test, .kotlin_android, .kotlin_compose, .ksp, .baselineprofile, .google_services, .firebase_crashlytics, .react_native => {
                    if (!native_android) {
                        plg = .unsupported_native;
                    }
                },
                .groovy, .unknown => {
                    plg = .unsupported_native;
                },
            }
        }

        for (proj.compat_issues.items) |ci| {
            if (native_android and (std.mem.eql(u8, ci.code, "COMPAT_ANDROID") or std.mem.eql(u8, ci.code, "COMPAT_REACT_NATIVE"))) {
                continue;
            }
            if (std.mem.eql(u8, ci.code, "COMPAT_PLUGIN") or
                std.mem.eql(u8, ci.code, "COMPAT_ANDROID") or
                std.mem.eql(u8, ci.code, "COMPAT_REACT_NATIVE"))
            {
                plg = .unsupported_native;
                if (cfg == .full_native) cfg = .partial_with_bridge;
            } else if (cfg == .full_native) {
                cfg = .partial_with_bridge;
            }
        }

        if (plg == .unsupported_native) {
            overall = .unsupported_native;
        } else if ((cfg == .partial_with_bridge or tsk == .partial_with_bridge) and overall == .full_native) {
            overall = .partial_with_bridge;
        }

        summaries[i] = .{
            .project_path = proj.path,
            .config_compat = cfg,
            .task_compat = tsk,
            .plugin_compat = plg,
            .android = proj.android,
            .is_android = proj.isAndroid(),
            .issues = proj.compat_issues.items,
        };
    }

    return .{
        .gpa = gpa,
        .overall = overall,
        .rn_root_dir = ws.rn_root_dir,
        .projects = summaries,
    };
}

pub fn writeCompatReport(report: *const CompatReport, w: *Io.Writer) !void {
    try w.writeAll("=== Gradle Compatibility Analysis (3-Axis Model) ===\n");
    try w.print("Overall Status: {s}\n", .{report.overall.label()});
    if (report.rn_root_dir) |rn| {
        try w.print("React Native  : {s}\n", .{rn});
    }
    try w.writeByte('\n');

    for (report.projects) |p| {
        try w.print("Project {s}:\n", .{p.project_path});
        try w.print("  Configuration Compatibility : {s}\n", .{p.config_compat.label()});
        try w.print("  Task Execution Compatibility: {s}\n", .{p.task_compat.label()});
        try w.print("  Plugin Compatibility        : {s}\n", .{p.plugin_compat.label()});
        if (p.is_android or p.android.is_react_native) {
            try w.print(
                "  Android / RN Metadata       : appId={s}, compileSdk={s}, minSdk={s}, targetSdk={s}, ndk={s}, reactNative={s}, releaseKeystore={s}\n",
                .{
                    p.android.application_id orelse p.android.namespace orelse "unset",
                    p.android.compile_sdk orelse "unset",
                    p.android.min_sdk orelse "unset",
                    p.android.target_sdk orelse "unset",
                    p.android.ndk_version orelse "unset",
                    if (p.android.is_react_native) "true" else "false",
                    if (p.android.has_release_keystore) "present" else "absent",
                },
            );
        }
        if (p.issues.len > 0) {
            try w.print("  Diagnostics ({d}):\n", .{p.issues.len});
            for (p.issues) |ci| {
                try w.print("    - {s}:{d}:{d} [{s}] {s}\n", .{ ci.file, ci.line, ci.col, ci.code, ci.message });
            }
        }
    }
}

pub const BridgeOutputFile = struct {
    path: []u8,
    sha256: [64]u8,
    size: u64,
};

pub const BridgeBuildOptions = struct {
    selectors: []const []const u8,
    no_cache: bool = false,
    rerun_tasks: bool = false,
    offline: bool = false,
    quiet: bool = false,
};

pub const BridgeBuildResult = struct {
    gpa: Allocator,
    status: metrics.TaskStatus,
    mapped_tasks: [][]u8,
    action_key: [64]u8,
    outputs: []BridgeOutputFile,
    gradle_user_home_used: ?[]u8 = null,
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *BridgeBuildResult) void {
        fs_util.freeStringList(self.gpa, self.mapped_tasks);
        for (self.outputs) |o| self.gpa.free(o.path);
        self.gpa.free(self.outputs);
        if (self.gradle_user_home_used) |guh| self.gpa.free(guh);
        if (self.error_msg) |em| self.gpa.free(em);
    }
};

/// Returns a workspace-external state directory inside CAS so user repositories remain clean.
pub fn workspaceExternalStateDirAlloc(gpa: Allocator, cas_root: []const u8, ws_root_dir: []const u8) ![]u8 {
    const h = hash.sha256Bytes(ws_root_dir);
    return fs_util.path.join(gpa, &.{ cas_root, "workspaces", h[0..16] });
}

/// Executes Tier 2/3 Gradle projects with native Zig input fingerprinting, zero-JVM
/// UP-TO-DATE & CAS FROM-CACHE short-circuiting, and ephemeral `--no-daemon` invocation.
pub fn executeEphemeralBridge(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    cas: *cas_mod.CacheStore,
    stat_cache: *fp.StatCache,
    env_map: *const std.process.Environ.Map,
    toolchains: *const iface.ToolchainRegistry,
    build_metrics: ?*metrics.BuildMetrics,
    stdout: *Io.Writer,
    opts: BridgeBuildOptions,
) !BridgeBuildResult {
    const mapped = try mapBridgeTasks(gpa, ws, opts.selectors);
    errdefer fs_util.freeStringList(gpa, mapped);

    const is_clean = blk: {
        for (mapped) |t| {
            if (std.mem.eql(u8, t, "clean") or std.mem.endsWith(u8, t, ":clean")) break :blk true;
        }
        break :blk false;
    };

    const android_home = resolveAndroidHome(gpa, io, env_map) catch null;
    defer if (android_home) |ah| gpa.free(ah);

    const ak = try computeBridgeActionKey(gpa, io, ws, stat_cache, toolchains.java.version, android_home, mapped);

    const state_dir = try workspaceExternalStateDirAlloc(gpa, cas.root_dir, ws.root_dir);
    defer gpa.free(state_dir);

    const tasks_joined = try std.mem.join(gpa, "+", mapped);
    defer gpa.free(tasks_joined);
    const tasks_hash = hash.sha256Bytes(tasks_joined);
    const state_file_name = try std.fmt.allocPrint(gpa, "bridge_{s}.json", .{tasks_hash[0..16]});
    defer gpa.free(state_file_name);
    const state_path = try fs_util.path.join(gpa, &.{ state_dir, state_file_name });
    defer gpa.free(state_path);

    const bridge_task_label = try std.fmt.allocPrint(gpa, "bridge:{s}", .{tasks_joined});
    defer gpa.free(bridge_task_label);

    // 1. Native Zig UP-TO-DATE check (0 JVMs spawned!)
    if (!is_clean and !opts.rerun_tasks) {
        if (try fp.isTaskUpToDate(gpa, io, stat_cache, state_path, &ak, null)) {
            const outs = try readRecordedOutputsFromState(gpa, io, state_path);
            if (build_metrics) |m| {
                m.recordTask(bridge_task_label, .up_to_date, 0, ak) catch {};
            }
            return .{
                .gpa = gpa,
                .status = .up_to_date,
                .mapped_tasks = mapped,
                .action_key = ak,
                .outputs = outs,
            };
        }
    }

    // 2. CAS FROM-CACHE check (0 JVMs spawned!)
    if (!is_clean and !opts.no_cache and !opts.rerun_tasks) {
        if (try cas.getAction(gpa, &ak)) |act_val| {
            var act = act_val;
            defer act.deinit(gpa);

            var restored = try gpa.alloc(BridgeOutputFile, act.outputs.len);
            var filled: usize = 0;
            errdefer {
                for (restored[0..filled]) |o| gpa.free(o.path);
                gpa.free(restored);
            }

            var recs = try gpa.alloc(fp.OutputFileRecord, act.outputs.len);
            defer gpa.free(recs);

            for (act.outputs, 0..) |o, i| {
                const bp = try cas.blobPathAlloc(gpa, &o.sha256);
                defer gpa.free(bp);
                const dest = try fs_util.resolvePath(gpa, ws.root_dir, o.rel_path);
                try fs_util.copyFileCreatingParents(io, bp, dest);

                restored[i] = .{
                    .path = dest,
                    .sha256 = o.sha256,
                    .size = o.size,
                };
                filled += 1;
                recs[i] = .{
                    .rel_path = dest,
                    .sha256 = o.sha256,
                    .size = o.size,
                };
            }

            try fp.saveTaskState(gpa, io, state_path, bridge_task_label, &ak, recs);
            if (build_metrics) |m| {
                m.recordTask(bridge_task_label, .from_cache, 0, ak) catch {};
            }
            return .{
                .gpa = gpa,
                .status = .from_cache,
                .mapped_tasks = mapped,
                .action_key = ak,
                .outputs = restored,
            };
        }
    }

    // 3. Ephemeral zero-daemon Gradle execution
    const gradlew_path = try findGradleExecutable(gpa, io, ws.root_dir, env_map) orelse {
        return .{
            .gpa = gpa,
            .status = .failed,
            .mapped_tasks = mapped,
            .action_key = ak,
            .outputs = try gpa.alloc(BridgeOutputFile, 0),
            .error_msg = try gpa.dupe(u8, "neither ./gradlew nor gradle found on PATH"),
        };
    };
    defer gpa.free(gradlew_path);

    var child_env = try env_map.clone(gpa);
    defer child_env.deinit();

    // Validate GRADLE_USER_HOME (recover cleanly if pointing to an unmounted external drive)
    const fallback_guh = try fs_util.path.join(gpa, &.{ cas.root_dir, "gradle-bridge-home" });
    var used_guh: ?[]u8 = null;
    if (env_map.get("GRADLE_USER_HOME")) |existing_guh| {
        if (!isPathOrParentAccessible(io, existing_guh)) {
            try fs_util.createDirPath(io, fallback_guh);
            try child_env.put("GRADLE_USER_HOME", fallback_guh);
            used_guh = try gpa.dupe(u8, fallback_guh);
            if (!opts.quiet) {
                try stdout.print("Note: GRADLE_USER_HOME '{s}' is inaccessible; isolating Gradle cache under '{s}'\n", .{
                    existing_guh,
                    fallback_guh,
                });
                try stdout.flush();
            }
        } else {
            used_guh = try gpa.dupe(u8, existing_guh);
        }
    } else {
        try fs_util.createDirPath(io, fallback_guh);
        try child_env.put("GRADLE_USER_HOME", fallback_guh);
        used_guh = try gpa.dupe(u8, fallback_guh);
    }
    gpa.free(fallback_guh);
    errdefer if (used_guh) |ug| gpa.free(ug);

    if (android_home) |ah| {
        try child_env.put("ANDROID_HOME", ah);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, gradlew_path);
    for (mapped) |t| try argv.append(gpa, t);
    try argv.appendSlice(gpa, &.{
        "--no-daemon",
        "-Dorg.gradle.daemon=false",
        "-Pkotlin.compiler.execution.strategy=in-process",
        "--console=plain",
    });
    if (opts.offline) try argv.append(gpa, "--offline");

    if (!opts.quiet) {
        try stdout.print("Spawning ephemeral zero-daemon Gradle worker: {s}", .{gradlew_path});
        for (mapped) |t| try stdout.print(" {s}", .{t});
        try stdout.writeAll(" --no-daemon\n");
        try stdout.flush();
    }

    const t0 = Io.Clock.awake.now(io);
    if (build_metrics) |m| m.recordProcessSpawn();

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = ws.root_dir },
        .environ_map = &child_env,
        .stdout = if (opts.quiet) .ignore else .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    const dur_ms = t0.untilNow(io, .awake).toMilliseconds();

    if (!term.success()) {
        if (build_metrics) |m| m.recordTask(bridge_task_label, .failed, dur_ms, ak) catch {};
        return .{
            .gpa = gpa,
            .status = .failed,
            .mapped_tasks = mapped,
            .action_key = ak,
            .outputs = try gpa.alloc(BridgeOutputFile, 0),
            .gradle_user_home_used = used_guh,
            .error_msg = try std.fmt.allocPrint(gpa, "ephemeral Gradle worker failed ({f})", .{term}),
        };
    }

    if (is_clean) {
        fs_util.deleteFileIfExists(io, state_path) catch {};
        if (build_metrics) |m| m.recordTask(bridge_task_label, .executed, dur_ms, ak) catch {};
        return .{
            .gpa = gpa,
            .status = .executed,
            .mapped_tasks = mapped,
            .action_key = ak,
            .outputs = try gpa.alloc(BridgeOutputFile, 0),
            .gradle_user_home_used = used_guh,
        };
    }

    // Snapshot generated APK/AAB outputs matching built variants
    const outs = try collectBridgeOutputs(gpa, io, ws, mapped);
    errdefer {
        for (outs) |o| gpa.free(o.path);
        gpa.free(outs);
    }

    var state_recs = try gpa.alloc(fp.OutputFileRecord, outs.len);
    defer gpa.free(state_recs);
    var total_out_bytes: u64 = 0;
    for (outs, 0..) |*o, i| {
        total_out_bytes += o.size;
        state_recs[i] = .{
            .rel_path = o.path,
            .sha256 = o.sha256,
            .size = o.size,
        };
    }
    try fp.saveTaskState(gpa, io, state_path, bridge_task_label, &ak, state_recs);

    // Store outputs into CAS if within half the cache max budget
    const cas_budget = cas.stats().max_bytes;
    if (outs.len > 0 and total_out_bytes <= cas_budget / 2) {
        var act_outs = try gpa.alloc(cas_mod.ActionOutput, outs.len);
        defer gpa.free(act_outs);
        var rel_bufs = try gpa.alloc([]u8, outs.len);
        var rel_filled: usize = 0;
        defer {
            for (rel_bufs[0..rel_filled]) |rb| gpa.free(rb);
            gpa.free(rel_bufs);
        }

        for (outs, 0..) |*o, i| {
            _ = try cas.putFile(o.path, .artifact);
            const rel = try fs_util.path.relativeAlloc(gpa, ws.root_dir, env_map, ws.root_dir, o.path);
            rel_bufs[i] = rel;
            rel_filled += 1;
            act_outs[i] = .{
                .rel_path = rel,
                .sha256 = o.sha256,
                .size = o.size,
            };
        }
        try cas.putAction(bridge_task_label, &ak, act_outs);
    }

    if (build_metrics) |m| m.recordTask(bridge_task_label, .executed, dur_ms, ak) catch {};
    return .{
        .gpa = gpa,
        .status = .executed,
        .mapped_tasks = mapped,
        .action_key = ak,
        .outputs = outs,
        .gradle_user_home_used = used_guh,
    };
}

fn mapBridgeTasks(gpa: Allocator, ws: *const model.WorkspaceConfig, selectors: []const []const u8) ![][]u8 {
    if (selectors.len == 0 or (selectors.len == 1 and std.mem.eql(u8, selectors[0], "build"))) {
        for (ws.projects.items) |p| {
            if (p.hasPlugin(.android_app)) {
                const task = if (std.mem.eql(u8, p.path, ":"))
                    try gpa.dupe(u8, ":assembleDebug")
                else
                    try std.fmt.allocPrint(gpa, "{s}:assembleDebug", .{p.path});
                var out = try gpa.alloc([]u8, 1);
                out[0] = task;
                return out;
            }
        }
        var out = try gpa.alloc([]u8, 1);
        out[0] = try gpa.dupe(u8, "assemble");
        return out;
    }

    var out = try gpa.alloc([]u8, selectors.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (selectors, 0..) |sel, i| {
        out[i] = try gpa.dupe(u8, sel);
        filled += 1;
    }
    return out;
}

fn resolveAndroidHome(gpa: Allocator, io: Io, env_map: *const std.process.Environ.Map) ![]u8 {
    if (env_map.get("ANDROID_HOME")) |ah| {
        if (fs_util.dirExists(io, ah)) return gpa.dupe(u8, ah);
    }
    if (env_map.get("ANDROID_SDK_ROOT")) |asr| {
        if (fs_util.dirExists(io, asr)) return gpa.dupe(u8, asr);
    }
    if (env_map.get("HOME")) |home| {
        const mac_sdk = try fs_util.path.join(gpa, &.{ home, "Library", "Android", "sdk" });
        if (fs_util.dirExists(io, mac_sdk)) return mac_sdk;
        gpa.free(mac_sdk);
    }
    return error.AndroidSdkNotFound;
}

fn isPathOrParentAccessible(io: Io, target: []const u8) bool {
    if (fs_util.dirExists(io, target)) return true;
    if (fs_util.path.dirname(target)) |parent| {
        return fs_util.dirExists(io, parent);
    }
    return false;
}

fn findGradleExecutable(
    gpa: Allocator,
    io: Io,
    ws_root: []const u8,
    env_map: *const std.process.Environ.Map,
) !?[]u8 {
    const gradlew = try fs_util.path.join(gpa, &.{ ws_root, "gradlew" });
    if (fs_util.fileExists(io, gradlew)) return gradlew;
    gpa.free(gradlew);

    if (env_map.get("PATH")) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const cand = try fs_util.path.join(gpa, &.{ dir, "gradle" });
            if (fs_util.fileExists(io, cand)) return cand;
            gpa.free(cand);
        }
    }
    return null;
}

fn computeBridgeActionKey(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    stat_cache: *fp.StatCache,
    java_ver: []const u8,
    android_home: ?[]const u8,
    mapped_tasks: []const []u8,
) ![64]u8 {
    var refs: std.ArrayList(fp.InputFileRef) = .empty;
    defer {
        for (refs.items) |r| {
            gpa.free(r.rel_path);
            gpa.free(r.abs_path);
        }
        refs.deinit(gpa);
    }

    const skip = [_][]const u8{ "node_modules", "build", ".gradle", ".cxx", ".git", ".kotlin", ".eldrag", "ios" };

    // Root Gradle scripts/properties
    const root_files = [_][]const u8{
        "settings.gradle",
        "settings.gradle.kts",
        "build.gradle",
        "build.gradle.kts",
        "gradle.properties",
        "local.properties",
        "gradle/wrapper/gradle-wrapper.properties",
    };
    for (root_files) |rf| {
        const abs = try fs_util.path.join(gpa, &.{ ws.root_dir, rf });
        if (fs_util.fileExists(io, abs)) {
            try refs.append(gpa, .{
                .rel_path = try std.fmt.allocPrint(gpa, "gradle-root/{s}", .{rf}),
                .abs_path = abs,
            });
        } else {
            gpa.free(abs);
        }
    }

    // Per-subproject scripts, manifests, keystores, and src/**
    for (ws.projects.items) |proj| {
        for ([_][]const u8{ "build.gradle", "build.gradle.kts", "proguard-rules.pro", "google-services.json", "debug.keystore" }) |pf| {
            const abs = try fs_util.path.join(gpa, &.{ proj.dir, pf });
            if (fs_util.fileExists(io, abs)) {
                try refs.append(gpa, .{
                    .rel_path = try std.fmt.allocPrint(gpa, "proj/{s}/{s}", .{ proj.name, pf }),
                    .abs_path = abs,
                });
            } else {
                gpa.free(abs);
            }
        }

        const src_dir = try fs_util.path.join(gpa, &.{ proj.dir, "src" });
        defer gpa.free(src_dir);
        const src_files = try fs_util.collectFilesFilteredSorted(gpa, io, src_dir, null, &skip);
        defer fs_util.freeStringList(gpa, src_files);
        for (src_files) |rel| {
            try refs.append(gpa, .{
                .rel_path = try std.fmt.allocPrint(gpa, "proj/{s}/src/{s}", .{ proj.name, rel }),
                .abs_path = try fs_util.resolvePath(gpa, src_dir, rel),
            });
        }
    }

    // React Native JS/TS/config inputs if detected
    if (ws.rn_root_dir) |rn_root| {
        const rn_cfg_files = [_][]const u8{
            "package.json",
            "yarn.lock",
            "package-lock.json",
            "app.json",
            "index.js",
            "App.tsx",
            "App.ts",
            "App.js",
            "babel.config.js",
            "metro.config.js",
            "tsconfig.json",
        };
        for (rn_cfg_files) |rf| {
            const abs = try fs_util.path.join(gpa, &.{ rn_root, rf });
            if (fs_util.fileExists(io, abs)) {
                try refs.append(gpa, .{
                    .rel_path = try std.fmt.allocPrint(gpa, "rn/{s}", .{rf}),
                    .abs_path = abs,
                });
            } else {
                gpa.free(abs);
            }
        }

        const rn_src = try fs_util.path.join(gpa, &.{ rn_root, "src" });
        defer gpa.free(rn_src);
        const rn_src_files = try fs_util.collectFilesFilteredSorted(gpa, io, rn_src, null, &skip);
        defer fs_util.freeStringList(gpa, rn_src_files);
        for (rn_src_files) |rel| {
            try refs.append(gpa, .{
                .rel_path = try std.fmt.allocPrint(gpa, "rn/src/{s}", .{rel}),
                .abs_path = try fs_util.resolvePath(gpa, rn_src, rel),
            });
        }
    }

    var flags = try gpa.alloc([]const u8, mapped_tasks.len);
    defer gpa.free(flags);
    for (mapped_tasks, 0..) |mt, i| flags[i] = mt;

    const extras: []const []const u8 = if (android_home) |ah| &.{ah} else &.{};

    return fp.computeActionKey(gpa, stat_cache, .{
        .task_name = "eldrag-ephemeral-bridge",
        .tool_version = java_ver,
        .flags = flags,
        .script_hashes = &.{ws.settings_sha256},
        .input_files = refs.items,
        .extra_strings = extras,
    });
}

fn collectBridgeOutputs(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    mapped_tasks: []const []u8,
) ![]BridgeOutputFile {
    var want_debug = false;
    var want_release = false;
    for (mapped_tasks) |t| {
        if (std.mem.indexOf(u8, t, "Debug") != null) want_debug = true;
        if (std.mem.indexOf(u8, t, "Release") != null) want_release = true;
    }

    var results: std.ArrayList(BridgeOutputFile) = .empty;
    errdefer {
        for (results.items) |o| gpa.free(o.path);
        results.deinit(gpa);
    }

    for (ws.projects.items) |proj| {
        for ([_][]const u8{ "apk", "bundle" }) |kind_dir| {
            const out_base = try fs_util.path.join(gpa, &.{ proj.dir, "build", "outputs", kind_dir });
            defer gpa.free(out_base);

            const files = try fs_util.collectFilesSorted(gpa, io, out_base, null);
            defer fs_util.freeStringList(gpa, files);

            for (files) |rel| {
                if (!std.mem.endsWith(u8, rel, ".apk") and !std.mem.endsWith(u8, rel, ".aab")) continue;
                if (want_debug and !want_release and std.mem.indexOf(u8, rel, "debug") == null) continue;
                if (want_release and !want_debug and std.mem.indexOf(u8, rel, "release") == null) continue;

                const abs = try fs_util.resolvePath(gpa, out_base, rel);
                errdefer gpa.free(abs);
                const hr = try hash.sha256FileWithSize(io, abs);
                try results.append(gpa, .{
                    .path = abs,
                    .sha256 = hr.hex,
                    .size = hr.size,
                });
            }
        }
    }

    return try results.toOwnedSlice(gpa);
}

fn readRecordedOutputsFromState(gpa: Allocator, io: Io, state_path: []const u8) ![]BridgeOutputFile {
    const JsonTaskOutput = struct {
        rel_path: []const u8,
        sha256: []const u8,
        size: u64,
    };
    const JsonTaskState = struct {
        outputs: []const JsonTaskOutput,
    };

    const raw = try fs_util.readFileAlloc(gpa, io, state_path, 16 * 1024 * 1024);
    defer gpa.free(raw);
    const parsed = try std.json.parseFromSlice(JsonTaskState, gpa, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    var outs = try gpa.alloc(BridgeOutputFile, parsed.value.outputs.len);
    var filled: usize = 0;
    errdefer {
        for (outs[0..filled]) |o| gpa.free(o.path);
        gpa.free(outs);
    }

    for (parsed.value.outputs, 0..) |o, i| {
        var sha: [64]u8 = @splat('0');
        if (o.sha256.len == 64) @memcpy(&sha, o.sha256);
        outs[i] = .{
            .path = try gpa.dupe(u8, o.rel_path),
            .sha256 = sha,
            .size = o.size,
        };
        filled += 1;
    }
    return outs;
}

test "analyzeWorkspaceCompatibility separates configuration, task, and plugin compatibility" {
    const testing = std.testing;
    var ws = try model.WorkspaceConfig.init(testing.allocator, "compat-test", "/tmp/compat-test");
    defer ws.deinit();
    const a = ws.alloc();

    var p1: model.ProjectConfig = .{
        .path = ":lib",
        .name = "lib",
        .dir = "/tmp/compat-test/lib",
    };
    try p1.addPlugin(a, .{ .kind = .java_library, .id = "java-library" });

    var p2: model.ProjectConfig = .{
        .path = ":android-app",
        .name = "android-app",
        .dir = "/tmp/compat-test/android-app",
    };
    try p2.addPlugin(a, .{ .kind = .android_app, .id = "com.android.application" });

    try ws.projects.append(a, p1);
    try ws.projects.append(a, p2);

    // Pure Android app without third-party/RN plugins is now natively supported in Tier 1
    var report = try analyzeWorkspaceCompatibility(testing.allocator, &ws);
    defer report.deinit();
    try testing.expectEqual(TierStatus.full_native, report.overall);
    try testing.expectEqual(TierStatus.full_native, report.projects[0].plugin_compat);
    try testing.expectEqual(TierStatus.full_native, report.projects[1].plugin_compat);

    const mapped = try mapBridgeTasks(testing.allocator, &ws, &.{"build"});
    defer fs_util.freeStringList(testing.allocator, mapped);
    try testing.expectEqual(@as(usize, 1), mapped.len);
    try testing.expectEqualStrings(":android-app:assembleDebug", mapped[0]);

    // Adding an unknown custom plugin classifies plugin compatibility as Tier 3 unsupported_native
    try ws.projects.items[1].addPlugin(a, .{ .kind = .unknown, .id = "com.custom.thirdparty" });
    var report2 = try analyzeWorkspaceCompatibility(testing.allocator, &ws);
    defer report2.deinit();
    try testing.expectEqual(TierStatus.unsupported_native, report2.overall);
    try testing.expectEqual(TierStatus.full_native, report2.projects[0].plugin_compat);
    try testing.expectEqual(TierStatus.unsupported_native, report2.projects[1].plugin_compat);
}
