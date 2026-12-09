const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const progress = @import("../progress.zig");
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");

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
                .java, .java_library, .application, .maven_publish, .groovy, .kotlin_jvm, .kotlin_kapt, .ksp, .kotlin_serialization, .kotlin_allopen, .kotlin_spring, .kotlin_noarg, .kotlin_jpa => {},
                .kotlin_parcelize, .hilt, .room, .android_app, .android_lib, .android_test, .kotlin_android, .kotlin_compose, .baselineprofile, .google_services, .firebase_crashlytics, .react_native => {
                    if (!native_android) {
                        plg = .unsupported_native;
                    }
                },
                .unknown => {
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

/// Runs Tier 2/3 projects in a `--no-daemon` Gradle. Eldrag never skips the run: build logic can
/// read any file or variable, so only Gradle's own checks know whether outputs are current.
pub fn executeEphemeralBridge(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    cas: *cas_mod.CacheStore,
    env_map: *const std.process.Environ.Map,
    build_metrics: ?*metrics.BuildMetrics,
    stdout: *Io.Writer,
    opts: BridgeBuildOptions,
) !BridgeBuildResult {
    const mapped = try mapBridgeTasks(gpa, ws, opts.selectors);
    errdefer fs_util.freeStringList(gpa, mapped);

    const android_home = resolveAndroidHome(gpa, io, env_map) catch null;
    defer if (android_home) |ah| gpa.free(ah);

    const tasks_joined = try std.mem.join(gpa, "+", mapped);
    defer gpa.free(tasks_joined);
    const bridge_task_label = try std.fmt.allocPrint(gpa, "bridge:{s}", .{tasks_joined});
    defer gpa.free(bridge_task_label);

    const gradlew_path = try findGradleExecutable(gpa, io, ws.root_dir, env_map) orelse {
        return .{
            .gpa = gpa,
            .status = .failed,
            .mapped_tasks = mapped,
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
    if (opts.rerun_tasks) try argv.append(gpa, "--rerun-tasks");
    if (opts.no_cache) try argv.append(gpa, "--no-build-cache");

    if (!opts.quiet) {
        try stdout.print("Spawning ephemeral zero-daemon Gradle worker: {s}", .{gradlew_path});
        for (mapped) |t| try stdout.print(" {s}", .{t});
        try stdout.writeAll(" --no-daemon\n");
        try stdout.flush();
    }

    const t0 = Io.Clock.awake.now(io);
    if (build_metrics) |m| m.recordProcessSpawn();

    // Gradle draws its own progress from here.
    progress.idle();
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
        if (build_metrics) |m| m.recordTask(bridge_task_label, .failed, dur_ms, null) catch {};
        return .{
            .gpa = gpa,
            .status = .failed,
            .mapped_tasks = mapped,
            .outputs = try gpa.alloc(BridgeOutputFile, 0),
            .gradle_user_home_used = used_guh,
            .error_msg = try std.fmt.allocPrint(gpa, "ephemeral Gradle worker failed ({f})", .{term}),
        };
    }

    const outs = try collectBridgeOutputs(gpa, io, ws, mapped);
    if (build_metrics) |m| m.recordTask(bridge_task_label, .executed, dur_ms, null) catch {};
    return .{
        .gpa = gpa,
        .status = .executed,
        .mapped_tasks = mapped,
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
