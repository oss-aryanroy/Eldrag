const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eldrag = @import("eldrag");

const fs_util = eldrag.fs_util;
const diagnostics = eldrag.diagnostics;
const metrics = eldrag.metrics;
const cas_mod = eldrag.cache.cas;
const cache_index = eldrag.cache.index;
const fp = eldrag.cache.fingerprint;
const model = eldrag.model.build_model;
const manifest = eldrag.model.manifest;
const resolver_mod = eldrag.deps.resolver;
const dag = eldrag.engine.dag;
const scheduler = eldrag.engine.scheduler;
const iface = eldrag.toolchain.interface;
const gradle_bridge = eldrag.toolchain.gradle_bridge;
const planner = eldrag.build_planner;

pub const eldrag_version = "0.1.0";

const Command = enum {
    build,
    run_app,
    tasks,
    deps,
    inspect,
    cache_cmd,
    version,
    help,
};

const CacheSubcommand = enum {
    stats,
    list,
    gc,
    verify,
    clean,
};

const CliConfig = struct {
    command: Command = .build,
    cache_sub: CacheSubcommand = .stats,
    project_dir: []const u8 = ".",
    cache_dir: ?[]const u8 = null,
    cache_max_bytes: ?u64 = null,
    jobs: usize = 0,
    no_cache: bool = false,
    rerun_tasks: bool = false,
    offline: bool = false,
    keep_going: bool = false,
    conflict_strategy: resolver_mod.ConflictStrategy = .highest,
    kotlinc_path: ?[]const u8 = null,
    show_metrics: bool = false,
    metrics_json_path: ?[]const u8 = null,
    verbose: bool = false,
    quiet: bool = false,
    native_only: bool = false,
    storage_mode: eldrag.ephemeral.StorageMode = .ephemeral,
    abis_csv: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    release_build: bool = false,
    minify_enabled: ?bool = null,
    shrink_resources: ?bool = null,
    no_obfuscate: bool = false,
    strip_native_libs: bool = true,
    compress_dex: bool = true,
    mapping_out_path: ?[]const u8 = null,
    proguard_files: std.ArrayList([]const u8) = .empty,
    keystore_path: ?[]const u8 = null,
    key_alias: ?[]const u8 = null,
    ks_pass_env: ?[]const u8 = null,
    key_pass_env: ?[]const u8 = null,
    native_symbols_out_dir: ?[]const u8 = null,
    build_config_env_specs: std.ArrayList([]const u8) = .empty,
    use_gradle_bridge: bool = false,
    json_output: bool = false,
    graph_output: bool = false,
    compat_output: bool = false,
    repair: bool = false,
    gc_max_bytes: ?u64 = null,
    positional: std.ArrayList([]const u8) = .empty,
    run_args: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *CliConfig, gpa: Allocator) void {
        self.proguard_files.deinit(gpa);
        self.build_config_env_specs.deinit(gpa);
        self.positional.deinit(gpa);
        self.run_args.deinit(gpa);
    }
};

fn parseCliArgs(gpa: Allocator, args: []const []const u8) !CliConfig {
    var cfg: CliConfig = .{};
    errdefer cfg.deinit(gpa);

    var i: usize = 1; // skip argv[0]
    var in_run_args = false;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (in_run_args) {
            try cfg.run_args.append(gpa, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            in_run_args = true;
            continue;
        }

        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            cfg.command = .help;
            return cfg;
        }
        if (std.mem.eql(u8, arg, "--version")) {
            cfg.command = .version;
            return cfg;
        }
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--project-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.project_dir = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--jobs")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.jobs = try std.fmt.parseInt(usize, args[i], 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "--cache-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.cache_dir = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--cache-max-bytes")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.cache_max_bytes = try cache_index.parseByteSize(args[i]);
            continue;
        }
        if (std.mem.eql(u8, arg, "--max-bytes")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.gc_max_bytes = try cache_index.parseByteSize(args[i]);
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-cache")) {
            cfg.no_cache = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--rerun-tasks")) {
            cfg.rerun_tasks = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--offline")) {
            cfg.offline = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--continue")) {
            cfg.keep_going = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--conflict-strategy")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.conflict_strategy = resolver_mod.ConflictStrategy.fromString(args[i]) orelse return error.InvalidFlagValue;
            continue;
        }
        if (std.mem.eql(u8, arg, "--kotlinc")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.kotlinc_path = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--metrics")) {
            cfg.show_metrics = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--metrics-json")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.metrics_json_path = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            cfg.verbose = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
            cfg.quiet = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--native-only")) {
            cfg.native_only = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--ephemeral")) {
            cfg.storage_mode = .ephemeral;
            continue;
        }
        if (std.mem.eql(u8, arg, "--keep-deps")) {
            cfg.storage_mode = .keep_deps;
            continue;
        }
        if (std.mem.eql(u8, arg, "--persistent-cache")) {
            cfg.storage_mode = .persistent_cas;
            continue;
        }
        if (std.mem.eql(u8, arg, "--abi")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.abis_csv = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.output_path = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--use-gradle-bridge")) {
            cfg.use_gradle_bridge = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--release")) {
            cfg.release_build = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--minify")) {
            cfg.minify_enabled = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-minify")) {
            cfg.minify_enabled = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--shrink-resources")) {
            cfg.shrink_resources = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-shrink-resources")) {
            cfg.shrink_resources = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-obfuscate")) {
            cfg.no_obfuscate = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-strip")) {
            cfg.strip_native_libs = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-compress-dex")) {
            cfg.compress_dex = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--proguard-rules")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            try cfg.proguard_files.append(gpa, args[i]);
            continue;
        }
        if (std.mem.eql(u8, arg, "--mapping-out")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.mapping_out_path = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--keystore")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.keystore_path = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--key-alias")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.key_alias = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--ks-pass-env")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.ks_pass_env = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--key-pass-env")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.key_pass_env = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--native-symbols-out")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.native_symbols_out_dir = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--build-config-env")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            try cfg.build_config_env_specs.append(gpa, args[i]);
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            cfg.json_output = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--graph")) {
            cfg.graph_output = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--compat")) {
            cfg.compat_output = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--repair")) {
            cfg.repair = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        }

        // First positional selects command if it matches a known subcommand
        if (cfg.positional.items.len == 0 and cfg.command == .build) {
            if (std.mem.eql(u8, arg, "build")) {
                cfg.command = .build;
                continue;
            } else if (std.mem.eql(u8, arg, "run")) {
                cfg.command = .run_app;
                continue;
            } else if (std.mem.eql(u8, arg, "tasks")) {
                cfg.command = .tasks;
                continue;
            } else if (std.mem.eql(u8, arg, "deps")) {
                cfg.command = .deps;
                continue;
            } else if (std.mem.eql(u8, arg, "inspect")) {
                cfg.command = .inspect;
                continue;
            } else if (std.mem.eql(u8, arg, "cache")) {
                cfg.command = .cache_cmd;
                if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                    i += 1;
                    const sub = args[i];
                    if (std.mem.eql(u8, sub, "stats")) cfg.cache_sub = .stats else if (std.mem.eql(u8, sub, "list")) cfg.cache_sub = .list else if (std.mem.eql(u8, sub, "gc")) cfg.cache_sub = .gc else if (std.mem.eql(u8, sub, "verify")) cfg.cache_sub = .verify else if (std.mem.eql(u8, sub, "clean")) cfg.cache_sub = .clean else return error.UnknownCacheSubcommand;
                }
                continue;
            } else if (std.mem.eql(u8, arg, "version")) {
                cfg.command = .version;
                continue;
            } else if (std.mem.eql(u8, arg, "help")) {
                cfg.command = .help;
                continue;
            }
        }

        try cfg.positional.append(gpa, arg);
    }

    return cfg;
}

pub fn main(init: std.process.Init) !u8 {
    return runCli(init) catch |err| {
        var err_buf: [2048]u8 = undefined;
        var err_fw: Io.File.Writer = .init(.stderr(), init.io, &err_buf);
        const stderr = &err_fw.interface;
        stderr.print("eldrag: error: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        if (@errorReturnTrace()) |et| std.debug.dumpErrorReturnTrace(et);
        return 1;
    };
}

fn runCli(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [8192]u8 = undefined;
    var out_fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const stdout = &out_fw.interface;

    var err_buf: [4096]u8 = undefined;
    var err_fw: Io.File.Writer = .init(.stderr(), io, &err_buf);
    const stderr = &err_fw.interface;

    var cfg = parseCliArgs(gpa, args) catch |err| {
        try stderr.print("eldrag: argument error ({s}). Run 'eldrag help' for usage.\n", .{@errorName(err)});
        try stderr.flush();
        return 2;
    };
    defer cfg.deinit(gpa);

    switch (cfg.command) {
        .version => {
            try stdout.print("eldrag {s} (Zig native Gradle-compatible build orchestrator)\n", .{eldrag_version});
            try stdout.flush();
            return 0;
        },
        .help => {
            try writeHelp(stdout);
            try stdout.flush();
            return 0;
        },
        else => {},
    }

    const cache_dir = try resolveCacheDir(gpa, &cfg, init.environ_map);
    defer gpa.free(cache_dir);

    const local_m2 = try resolveLocalM2Dir(gpa, init.environ_map);
    defer if (local_m2) |m2| gpa.free(m2);

    if (cfg.command == .cache_cmd) {
        var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, cfg.cache_max_bytes);
        defer cas.deinit();
        const rc = try handleCacheCommand(gpa, &cas, &cfg, stdout);
        try stdout.flush();
        return rc;
    }

    var build_metrics = metrics.BuildMetrics.init(gpa, io);
    defer build_metrics.deinit();

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();

    var ws = manifest.loadWorkspace(gpa, io, cfg.project_dir, &diags) catch |err| {
        try diags.writeAll(stderr);
        try stderr.flush();
        return if (err == error.NoBuildFileFound) 1 else err;
    };
    defer ws.deinit();

    var compat_report = try gradle_bridge.analyzeWorkspaceCompatibility(gpa, &ws);
    defer compat_report.deinit();

    if (cfg.command == .inspect) {
        if (cfg.json_output) {
            const json = try manifest.serializeWorkspaceJson(gpa, &ws);
            defer gpa.free(json);
            try stdout.print("{s}\n", .{json});
            try stdout.flush();
            return 0;
        }
        if (cfg.compat_output) {
            try gradle_bridge.writeCompatReport(&compat_report, stdout);
            try stdout.flush();
            return 0;
        }
    }

    if (diags.items.items.len > 0 and !cfg.quiet and cfg.verbose) {
        try diags.writeAll(stderr);
        try stderr.flush();
    }

    const is_native_android = (cfg.command == .build) and !cfg.use_gradle_bridge and gradle_bridge.canBuildNativelyAndroid(&ws);
    if (is_native_android) {
        if (unsupportedAndroidTask(cfg.positional.items)) |task| {
            try stderr.print("eldrag: cannot run '{s}'. For Android apps Eldrag runs build, assemble[Debug|Release] and bundle[Debug|Release]; for anything else use --use-gradle-bridge.\n", .{task});
            try stderr.flush();
            return 1;
        }
        const refused = try reportIgnoredSettings(&ws, cfg.quiet, cfg.build_config_env_specs.items, stderr);
        try stderr.flush();
        if (refused) return 1;

        var cas_opt: ?cas_mod.CacheStore = if (cfg.storage_mode != .ephemeral) blk: {
            var c = try cas_mod.CacheStore.init(gpa, io, cache_dir, cfg.cache_max_bytes);
            c.setMetrics(&build_metrics);
            break :blk c;
        } else null;
        defer if (cas_opt) |*c| c.deinit();

        const cas_ptr: ?*cas_mod.CacheStore = if (cas_opt) |*c| c else null;
        var toolchains = try iface.ToolchainRegistry.discoverJava(gpa, io, init.environ_map, &build_metrics, cas_ptr);
        defer toolchains.deinit();

        var abi_list: std.ArrayList([]const u8) = .empty;
        defer abi_list.deinit(gpa);
        if (cfg.abis_csv) |csv| {
            var it = std.mem.splitScalar(u8, csv, ',');
            while (it.next()) |seg| {
                const tr = std.mem.trim(u8, seg, " \t");
                if (tr.len > 0) try abi_list.append(gpa, tr);
            }
        }

        var ks_pass_spec_buf: ?[]u8 = null;
        defer if (ks_pass_spec_buf) |s| gpa.free(s);
        if (cfg.ks_pass_env) |env_name| {
            if (init.environ_map.get(env_name) == null) {
                try stderr.print("eldrag: environment variable '{s}' for --ks-pass-env is not set\n", .{env_name});
                try stderr.flush();
                return 1;
            }
            ks_pass_spec_buf = try std.fmt.allocPrint(gpa, "env:{s}", .{env_name});
        }

        var key_pass_spec_buf: ?[]u8 = null;
        defer if (key_pass_spec_buf) |s| gpa.free(s);
        if (cfg.key_pass_env) |env_name| {
            if (init.environ_map.get(env_name) == null) {
                try stderr.print("eldrag: environment variable '{s}' for --key-pass-env is not set\n", .{env_name});
                try stderr.flush();
                return 1;
            }
            key_pass_spec_buf = try std.fmt.allocPrint(gpa, "env:{s}", .{env_name});
        }

        var extra_bc_fields: std.ArrayList(eldrag.android.manifest_merger.BuildConfigField) = .empty;
        defer extra_bc_fields.deinit(gpa);
        var extra_bc_owned: std.ArrayList([]u8) = .empty;
        defer {
            for (extra_bc_owned.items) |buf| gpa.free(buf);
            extra_bc_owned.deinit(gpa);
        }
        for (cfg.build_config_env_specs.items) |spec| {
            const parsed = resolveBuildConfigEnvSpec(gpa, init.environ_map, spec) catch |err| switch (err) {
                error.MissingEnvVar => {
                    const eq_pos = std.mem.indexOfScalar(u8, spec, '=');
                    const var_label = if (eq_pos) |idx| spec[idx + 1 ..] else spec;
                    try stderr.print("eldrag: environment variable '{s}' for --build-config-env is not set\n", .{var_label});
                    try stderr.flush();
                    return 1;
                },
                else => {
                    try stderr.print("eldrag: invalid --build-config-env spec '{s}' (expected Type:NAME=ENV_VAR)\n", .{spec});
                    try stderr.flush();
                    return 1;
                },
            };
            try extra_bc_owned.append(gpa, parsed.owned_value_expr);
            try extra_bc_fields.append(gpa, parsed.field);
        }

        const build_type = if (cfg.release_build) "release" else detectRequestedAndroidBuildType(cfg.positional.items);
        var ares = try eldrag.android.pipeline.buildAndroidWorkspace(
            gpa,
            io,
            &ws,
            cas_ptr,
            init.environ_map,
            &toolchains,
            &build_metrics,
            stdout,
            .{
                .storage_mode = cfg.storage_mode,
                .build_type = build_type,
                .abis = if (abi_list.items.len > 0) abi_list.items else null,
                .output_apk_override = cfg.output_path,
                .bundle = requestsAndroidBundle(cfg.positional.items),
                .kotlinc_override = cfg.kotlinc_path,
                .local_m2_dir = local_m2,
                .max_jobs = cfg.jobs,
                .offline = cfg.offline,
                .quiet = cfg.quiet,
                .verbose = cfg.verbose,
                .extra_app_build_config = extra_bc_fields.items,
                .minify_enabled = cfg.minify_enabled,
                .shrink_resources = cfg.shrink_resources,
                .obfuscate = !cfg.no_obfuscate,
                .strip_native_libs = cfg.strip_native_libs,
                .compress_dex = cfg.compress_dex,
                .extra_proguard_files = cfg.proguard_files.items,
                .mapping_out_path = cfg.mapping_out_path,
                .keystore_path = cfg.keystore_path,
                .key_alias = cfg.key_alias,
                .ks_pass_spec = ks_pass_spec_buf,
                .key_pass_spec = key_pass_spec_buf,
                .native_symbols_out_dir = cfg.native_symbols_out_dir,
            },
        );
        defer ares.deinit();

        build_metrics.storage_mode = cfg.storage_mode.label();
        build_metrics.persistent_disk_bytes = if (cas_ptr) |cp| cp.stats().total_bytes else 0;
        build_metrics.finish();

        if (!cfg.quiet) {
            for (build_metrics.tasks.items) |tm| {
                try stdout.print("> Task {s} {s} ({d} ms)\n", .{
                    tm.task_name,
                    tm.status.label(),
                    tm.duration_ms,
                });
            }
        }

        if (!ares.success) {
            try stderr.print("\nFAILURE: {s}\n", .{ares.error_msg orelse "native Android build failed"});
            try stderr.print("BUILD FAILED in {d} ms\n", .{build_metrics.wallDurationMs()});
            try stdout.flush();
            try stderr.flush();
            return 1;
        }

        if (!cfg.quiet) {
            try stdout.print("  Output: {s} ({d:.2} MiB, sha256:{s}..)\n", .{
                ares.apk_path,
                @as(f64, @floatFromInt(ares.apk_size)) / (1024.0 * 1024.0),
                ares.apk_sha256[0..12],
            });
            try stdout.print("\nBUILD SUCCESSFUL in {d} ms (native Android, {s})\n", .{
                build_metrics.wallDurationMs(),
                cfg.storage_mode.label(),
            });
        }

        if (cfg.show_metrics) {
            try build_metrics.writeSummary(stdout);
        }
        if (cfg.metrics_json_path) |mj_path| {
            const mj = try build_metrics.toJsonAlloc(gpa);
            defer gpa.free(mj);
            try fs_util.writeFileAtomic(gpa, io, mj_path, mj);
        }

        try stdout.flush();
        try stderr.flush();
        return 0;
    }

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, cfg.cache_max_bytes);
    defer cas.deinit();
    cas.setMetrics(&build_metrics);

    const stat_path = if (compat_report.overall == .full_native)
        try fs_util.path.join(gpa, &.{ ws.root_dir, ".eldrag", "stat-cache.json" })
    else blk: {
        const ext_dir = try gradle_bridge.workspaceExternalStateDirAlloc(gpa, cas.root_dir, ws.root_dir);
        defer gpa.free(ext_dir);
        break :blk try fs_util.path.join(gpa, &.{ ext_dir, "stat-cache.json" });
    };
    defer gpa.free(stat_path);
    var stat_cache = try fp.StatCache.load(gpa, io, stat_path);
    defer {
        stat_cache.save() catch {};
        stat_cache.deinit();
    }

    var toolchains = try iface.ToolchainRegistry.discoverJava(gpa, io, init.environ_map, &build_metrics, &cas);
    defer toolchains.deinit();

    // Tier 2 / Tier 3 Ephemeral Bridge routing for React Native or imperative Gradle builds
    if (cfg.command == .build and (compat_report.overall != .full_native or cfg.use_gradle_bridge)) {
        if (cfg.native_only) {
            try stderr.writeAll("eldrag: --native-only set, refusing Tier 2/3 Gradle bridge fallback.\n\n");
            try gradle_bridge.writeCompatReport(&compat_report, stderr);
            try stderr.flush();
            return 1;
        }

        const selectors: []const []const u8 = if (cfg.positional.items.len > 0) cfg.positional.items else &.{"build"};
        if (!cfg.quiet) {
            try stdout.print("[eldrag] {s}\n", .{compat_report.overall.label()});
            try stdout.print("[eldrag] Gradle root  : {s}\n", .{ws.root_dir});
            if (ws.rn_root_dir) |rn| {
                try stdout.print("[eldrag] React Native : {s}\n", .{rn});
            }
            for (ws.projects.items) |p| {
                if (p.isAndroid()) {
                    try stdout.print(
                        "[eldrag] Android app  : {s} (appId={s}, compileSdk={s}, releaseKeystore={s})\n",
                        .{
                            p.path,
                            p.android.application_id orelse p.android.namespace orelse "unset",
                            p.android.compile_sdk orelse "unset",
                            if (p.android.has_release_keystore) "present" else "absent (defaulting build -> assembleDebug)",
                        },
                    );
                }
            }
            try stdout.flush();
        }

        var bres = try gradle_bridge.executeEphemeralBridge(
            gpa,
            io,
            &ws,
            &cas,
            &stat_cache,
            init.environ_map,
            &toolchains,
            &build_metrics,
            stdout,
            .{
                .selectors = selectors,
                .no_cache = cfg.no_cache,
                .rerun_tasks = cfg.rerun_tasks,
                .offline = cfg.offline,
                .quiet = cfg.quiet,
            },
        );
        defer bres.deinit();

        build_metrics.finish();

        if (!cfg.quiet) {
            for (build_metrics.tasks.items) |tm| {
                try stdout.print("> Task {s} {s} ({d} ms)\n", .{
                    tm.task_name,
                    tm.status.label(),
                    tm.duration_ms,
                });
            }
        }

        if (bres.status == .failed) {
            try stderr.print("\nFAILURE in bridge: {s}\n", .{bres.error_msg orelse "unknown error"});
            try stderr.print("BUILD FAILED in {d} ms\n", .{build_metrics.wallDurationMs()});
            try stdout.flush();
            try stderr.flush();
            return 1;
        }

        if (!cfg.quiet) {
            for (bres.outputs) |out| {
                try stdout.print("  Output: {s} ({d:.2} MiB, sha256:{s}..)\n", .{
                    out.path,
                    @as(f64, @floatFromInt(out.size)) / (1024.0 * 1024.0),
                    out.sha256[0..12],
                });
            }
            try stdout.print("\nBUILD SUCCESSFUL in {d} ms (bridge {s})\n", .{
                build_metrics.wallDurationMs(),
                bres.status.label(),
            });
        }

        if (cfg.show_metrics) {
            try build_metrics.writeSummary(stdout);
        }
        if (cfg.metrics_json_path) |mj_path| {
            const mj = try build_metrics.toJsonAlloc(gpa);
            defer gpa.free(mj);
            try fs_util.writeFileAtomic(gpa, io, mj_path, mj);
        }

        try stdout.flush();
        try stderr.flush();
        return 0;
    }

    var needs_kotlin = false;
    var kotlin_ver: []const u8 = "2.1.20";
    var require_exact_kotlin = false;
    for (ws.projects.items) |p| {
        if (p.hasKotlin()) {
            needs_kotlin = true;
            kotlin_ver = p.kotlinVersion();
            if (p.kotlin.version != null) require_exact_kotlin = true;
            for (p.plugins.items) |pl| {
                if ((pl.kind == .kotlin_jvm or pl.kind == .kotlin_android) and pl.version != null) {
                    require_exact_kotlin = true;
                }
            }
            break;
        }
    }
    if ((needs_kotlin and compat_report.overall == .full_native) or cfg.kotlinc_path != null) {
        try toolchains.ensureKotlin(.{
            .kotlinc_override = cfg.kotlinc_path,
            .kotlin_version = kotlin_ver,
            .offline = cfg.offline,
            .require_exact_version = require_exact_kotlin,
        }, &cas);
    }

    var plan = try planner.BuildPlan.create(
        gpa,
        io,
        &ws,
        &cas,
        &stat_cache,
        &toolchains,
        &build_metrics,
        &diags,
        .{
            .no_cache = cfg.no_cache,
            .rerun_tasks = cfg.rerun_tasks,
            .offline = cfg.offline,
            .conflict_strategy = cfg.conflict_strategy,
            .local_m2_dir = local_m2,
            .verbose = cfg.verbose,
        },
    );
    defer plan.deinit();

    if (cfg.command == .tasks) {
        try printTasks(&plan, stdout);
        try stdout.flush();
        return 0;
    }

    if (cfg.command == .inspect) {
        if (cfg.graph_output) {
            try printGraph(&plan, stdout);
        } else {
            const json = try manifest.serializeWorkspaceJson(gpa, &ws);
            defer gpa.free(json);
            try stdout.print("{s}\n\n", .{json});
            var report = try gradle_bridge.analyzeWorkspaceCompatibility(gpa, &ws);
            defer report.deinit();
            try gradle_bridge.writeCompatReport(&report, stdout);
        }
        try stdout.flush();
        return 0;
    }

    if (cfg.command == .deps) {
        const rc = try handleDepsCommand(gpa, &ws, &plan, &cfg, stdout, stderr);
        try stdout.flush();
        try stderr.flush();
        return rc;
    }

    if (cfg.command == .run_app) {
        const target_sel: ?[]const u8 = if (cfg.positional.items.len > 0) cfg.positional.items[0] else null;
        const proj = if (target_sel) |ts|
            ws.findProject(ts) orelse {
                try stderr.print("eldrag: unknown project '{s}'\n", .{ts});
                try stderr.flush();
                return 1;
            }
        else blk: {
            for (ws.projects.items) |*p| {
                if (p.java.main_class != null) break :blk p;
            }
            try stderr.writeAll("eldrag: no project configures application.mainClass\n");
            try stderr.flush();
            return 1;
        };

        const jar_task = try planner.qualifyTaskName(gpa, proj.path, "jar");
        defer gpa.free(jar_task);
        const res_task = try planner.qualifyTaskName(gpa, proj.path, "resolveDeps");
        defer gpa.free(res_task);

        var sum = try plan.execute(
            &.{ jar_task, res_task },
            .{ .max_jobs = cfg.jobs, .keep_going = cfg.keep_going },
            null,
        );
        defer sum.deinit();

        if (!sum.success) {
            try printFailures(&sum, stderr);
            try stderr.flush();
            return 1;
        }

        const app_res = try plan.runApplication(proj.path, cfg.run_args.items);
        defer {
            gpa.free(app_res.stdout);
            gpa.free(app_res.stderr);
        }
        if (app_res.stdout.len > 0) try stdout.writeAll(app_res.stdout);
        if (app_res.stderr.len > 0) try stderr.writeAll(app_res.stderr);
        try stdout.flush();
        try stderr.flush();
        return app_res.exit_code;
    }

    // Build / task execution command
    const selectors: []const []const u8 = if (cfg.positional.items.len > 0) cfg.positional.items else &.{"build"};

    var sum = plan.execute(
        selectors,
        .{ .max_jobs = cfg.jobs, .keep_going = cfg.keep_going },
        null,
    ) catch |err| {
        if (err == error.UnknownTask) {
            try stderr.writeAll("eldrag: unknown task selector. Run 'eldrag tasks' to see available tasks.\n");
            try stderr.flush();
            return 1;
        }
        return err;
    };
    defer sum.deinit();

    build_metrics.finish();

    if (!cfg.quiet) {
        for (build_metrics.tasks.items) |tm| {
            if (!cfg.verbose and tm.status == .up_to_date and isAliasTask(tm.task_name)) continue;
            try stdout.print("> Task {s} {s} ({d} ms)\n", .{
                tm.task_name,
                tm.status.label(),
                tm.duration_ms,
            });
        }
    }

    if (!sum.success) {
        try printFailures(&sum, stderr);
        try stderr.print("\nBUILD FAILED in {d} ms ({d} failed, {d} skipped, {d} executed)\n", .{
            build_metrics.wallDurationMs(),
            sum.failed,
            sum.skipped,
            sum.executed,
        });
        try stdout.flush();
        try stderr.flush();
        return 1;
    }

    if (!cfg.quiet) {
        try stdout.print("\nBUILD SUCCESSFUL in {d} ms ({d} executed, {d} from-cache, {d} up-to-date)\n", .{
            build_metrics.wallDurationMs(),
            sum.executed,
            sum.from_cache,
            sum.up_to_date,
        });
    }

    if (cfg.show_metrics) {
        try build_metrics.writeSummary(stdout);
    }
    if (cfg.metrics_json_path) |mj_path| {
        const mj = try build_metrics.toJsonAlloc(gpa);
        defer gpa.free(mj);
        try fs_util.writeFileAtomic(gpa, io, mj_path, mj);
    }

    try stdout.flush();
    try stderr.flush();
    return 0;
}

fn isAliasTask(qname: []const u8) bool {
    return std.mem.endsWith(u8, qname, ":classes") or
        std.mem.endsWith(u8, qname, ":assemble") or
        std.mem.endsWith(u8, qname, ":build");
}

fn printFailures(sum: *const scheduler.ScheduleSummary, stderr: *Io.Writer) !void {
    for (sum.errors) |e| {
        try stderr.print("\nFAILURE in {s}:\n{s}\n", .{ e.task_name, e.message });
    }
}

fn printTasks(plan: *const planner.BuildPlan, w: *Io.Writer) !void {
    try w.print("Workspace: {s} ({d} project(s))\n\n", .{ plan.ws.root_name, plan.ws.projects.items.len });
    for (plan.graph.nodes.items) |node| {
        try w.print("  {s:<28} {s}\n", .{ node.qualified_name, node.description });
    }
}

fn printGraph(plan: *const planner.BuildPlan, w: *Io.Writer) !void {
    try w.writeAll("digraph EldragTasks {\n");
    for (plan.graph.nodes.items) |node| {
        for (node.deps.items) |dep_id| {
            const dep_name = plan.graph.nodes.items[dep_id].qualified_name;
            try w.print("  \"{s}\" -> \"{s}\";\n", .{ node.qualified_name, dep_name });
        }
    }
    try w.writeAll("}\n");
}

fn handleDepsCommand(
    gpa: Allocator,
    ws: *const model.WorkspaceConfig,
    plan: *planner.BuildPlan,
    cfg: *const CliConfig,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    const filter_proj: ?[]const u8 = if (cfg.positional.items.len > 0) cfg.positional.items[0] else null;
    var selectors: std.ArrayList([]const u8) = .empty;
    defer {
        for (selectors.items) |s| gpa.free(s);
        selectors.deinit(gpa);
    }

    if (filter_proj) |fp_sel| {
        const p = ws.findProject(fp_sel) orelse {
            try stderr.print("eldrag: unknown project '{s}'\n", .{fp_sel});
            return 1;
        };
        try selectors.append(gpa, try planner.qualifyTaskName(gpa, p.path, "resolveDeps"));
    } else {
        for (ws.projects.items) |p| {
            try selectors.append(gpa, try planner.qualifyTaskName(gpa, p.path, "resolveDeps"));
        }
    }

    var sum = try plan.execute(selectors.items, .{ .max_jobs = cfg.jobs }, null);
    defer sum.deinit();
    if (!sum.success) {
        try printFailures(&sum, stderr);
        return 1;
    }

    for (ws.projects.items, 0..) |proj, idx| {
        if (filter_proj) |fp_sel| {
            if (ws.findProjectIndex(fp_sel) != idx) continue;
        }
        const st = &plan.project_states[idx];
        try stdout.print("Project {s}:\n", .{proj.path});
        for (proj.dependencies.items) |d| {
            switch (d.target) {
                .project => |pp| try stdout.print("  [{s}] project({s})\n", .{ d.scope.label(), pp }),
                .external => |ex| try stdout.print("  [{s}] {s}:{s}:{s}\n", .{ d.scope.label(), ex.group, ex.artifact, ex.version }),
            }
        }
        if (st.main_compile_deps) |*mc| {
            try printResolvedBucket("mainCompileClasspath", mc, stdout);
        }
        if (st.test_runtime_deps) |*tr| {
            try printResolvedBucket("testRuntimeClasspath", tr, stdout);
        }
        try stdout.writeByte('\n');
    }
    return 0;
}

fn printResolvedBucket(label: []const u8, res: *const resolver_mod.ResolveResult, w: *Io.Writer) !void {
    try w.print("  Resolved {s} ({d} artifacts, {d} cache hits, {d} downloaded):\n", .{
        label,
        res.artifacts.len,
        res.cache_hits,
        res.downloaded_count,
    });
    for (res.artifacts) |art| {
        try w.print("    - {s}:{s}:{s} ({d} bytes, sha256:{s}..)\n", .{
            art.coord.group,
            art.coord.artifact,
            art.coord.version,
            art.size,
            art.sha256[0..12],
        });
    }
    if (res.conflicts.len > 0) {
        try w.print("  Conflicts resolved ({d}):\n", .{res.conflicts.len});
        for (res.conflicts) |c| {
            try w.print("    - {s}: selected {s} ({s}) from [", .{
                c.group_artifact,
                c.selected_version,
                c.strategy.label(),
            });
            for (c.requested_versions, 0..) |rv, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(rv);
            }
            try w.writeAll("]\n");
        }
    }
}

fn handleCacheCommand(
    gpa: Allocator,
    cas: *cas_mod.CacheStore,
    cfg: *const CliConfig,
    stdout: *Io.Writer,
) !u8 {
    switch (cfg.cache_sub) {
        .stats => {
            const st = cas.stats();
            if (cfg.json_output) {
                const j = try std.json.Stringify.valueAlloc(gpa, st, .{ .whitespace = .indent_2 });
                defer gpa.free(j);
                try stdout.print("{s}\n", .{j});
            } else {
                try stdout.print("Cache Root       : {s}\n", .{cas.root_dir});
                try stdout.print("Entries          : {d} (deps: {d}, poms: {d}, artifacts: {d})\n", .{
                    st.entry_count,
                    st.deps.count,
                    st.poms.count,
                    st.artifacts.count,
                });
                try stdout.print("Physical Size    : {d} bytes ({d:.2} MiB)\n", .{
                    st.total_bytes,
                    @as(f64, @floatFromInt(st.total_bytes)) / (1024.0 * 1024.0),
                });
                try stdout.print("Logical Size     : {d} bytes ({d:.2} MiB)\n", .{
                    st.logical_bytes,
                    @as(f64, @floatFromInt(st.logical_bytes)) / (1024.0 * 1024.0),
                });
                try stdout.print("Max Limit        : {d} bytes ({d:.2} MiB, {d:.1}% used)\n", .{
                    st.max_bytes,
                    @as(f64, @floatFromInt(st.max_bytes)) / (1024.0 * 1024.0),
                    st.utilization_pct,
                });
                try stdout.print("Dedup Savings    : {d} hits, {d} bytes saved\n", .{
                    st.dedup_hits,
                    st.dedup_bytes_saved,
                });
            }
            return 0;
        },
        .list => {
            const blobs = try cas.listBlobs(gpa);
            defer gpa.free(blobs);
            for (blobs) |b| {
                try stdout.print("{s}  {s:<8}  {d:>10} B  hits={d}\n", .{
                    b.sha256[0..16],
                    b.meta.kind.label(),
                    b.meta.size,
                    b.meta.hits,
                });
            }
            return 0;
        },
        .gc => {
            const target = cfg.gc_max_bytes orelse cfg.cache_max_bytes orelse cas.stats().max_bytes;
            const res = try cas.evictToLimit(target);
            try stdout.print("GC complete: evicted {d} blobs ({d} bytes freed), {d} dangling actions removed, {d} bytes remaining\n", .{
                res.evicted_count,
                res.bytes_freed,
                res.dangling_actions_removed,
                res.remaining_bytes,
            });
            return 0;
        },
        .verify => {
            const rep = try cas.verify(cfg.repair);
            try stdout.print("Cache verification: checked={d}, corrupted={d}, missing={d}, orphaned={d}, repaired={d}, valid_bytes={d}\n", .{
                rep.checked_blobs,
                rep.corrupted_blobs,
                rep.missing_blobs,
                rep.orphaned_blobs,
                rep.repaired_entries,
                rep.total_valid_bytes,
            });
            return if (!cfg.repair and (rep.corrupted_blobs > 0 or rep.missing_blobs > 0)) 1 else 0;
        },
        .clean => {
            try cas.clean();
            try stdout.writeAll("Cache cleared.\n");
            return 0;
        },
    }
}

fn detectRequestedAndroidBuildType(selectors: []const []const u8) []const u8 {
    for (selectors) |sel| {
        if (std.mem.indexOf(u8, sel, "Release") != null or std.mem.indexOf(u8, sel, "release") != null) {
            return "release";
        }
    }
    return "debug";
}

/// The first selector the native Android build would silently turn into a plain debug build, if any.
fn unsupportedAndroidTask(selectors: []const []const u8) ?[]const u8 {
    var builds = selectors.len == 0;
    for (selectors) |sel| {
        const task = sel[if (std.mem.lastIndexOfScalar(u8, sel, ':')) |i| i + 1 else 0..];
        if (std.mem.eql(u8, task, "clean")) continue; // nothing is kept between builds to clean
        for ([_][]const u8{ "build", "assemble", "assembleDebug", "assembleRelease", "bundle", "bundleDebug", "bundleRelease" }) |name| {
            if (std.mem.eql(u8, task, name)) break;
        } else return sel;
        builds = true;
    }
    return if (builds) null else selectors[0];
}

/// Prints what the native Android build will not honour. True when it must not build at all.
fn reportIgnoredSettings(ws: anytype, quiet: bool, bc_specs: []const []const u8, w: *std.Io.Writer) !bool {
    var refused = false;
    for (ws.projects.items) |*proj| {
        if (proj.hasPlugin(.android_test)) continue; // test-only modules are never part of the app
        issues: for (proj.compat_issues.items) |ci| {
            const flavors = std.mem.eql(u8, ci.code, "UNSUPPORTED_FLAVORS");
            const fatal = flavors and proj.hasPlugin(.android_app);
            if (fatal) {
                refused = true;
            } else {
                if (quiet) continue;
                for ([_][]const u8{ "IGNORED_SETTING", "IGNORED_BUILD_CONFIG", "UNSUPPORTED_FLAVORS", "COMPAT_DEP", "COMPAT_DEP_COND" }) |code| {
                    if (std.mem.eql(u8, ci.code, code)) break;
                } else continue;
                if (std.mem.eql(u8, ci.code, "IGNORED_BUILD_CONFIG")) {
                    for (bc_specs) |spec| { // Type:NAME=ENV_VAR supplies the field after all
                        const from = (std.mem.indexOfScalar(u8, spec, ':') orelse continue) + 1;
                        const to = std.mem.indexOfScalarPos(u8, spec, from, '=') orelse continue;
                        var key_buf: [160]u8 = undefined;
                        const key = std.fmt.bufPrint(&key_buf, "buildConfigField {s} ", .{spec[from..to]}) catch continue;
                        if (std.mem.startsWith(u8, ci.message, key)) continue :issues;
                    }
                }
            }
            try w.print("{s}:{d}: {s}: {s}\n", .{ ci.file, ci.line, if (fatal) "error" else "warning", ci.message });
        }
        if (refused) try w.writeAll("eldrag: not building: the output would not match what Gradle produces. Use --use-gradle-bridge.\n");
    }
    return refused;
}

test "only the tasks the native Android build really runs are accepted" {
    const testing = std.testing;
    try testing.expect(unsupportedAndroidTask(&.{}) == null);
    try testing.expect(unsupportedAndroidTask(&.{ "clean", ":app:assembleRelease" }) == null);
    try testing.expectEqualStrings("assembleBeta", unsupportedAndroidTask(&.{"assembleBeta"}).?);
    try testing.expectEqualStrings(":app:installDebug", unsupportedAndroidTask(&.{":app:installDebug"}).?);
    try testing.expectEqualStrings("clean", unsupportedAndroidTask(&.{"clean"}).?);
}

fn requestsAndroidBundle(selectors: []const []const u8) bool {
    for (selectors) |sel| {
        const task = sel[if (std.mem.lastIndexOfScalar(u8, sel, ':')) |i| i + 1 else 0..];
        for ([_][]const u8{ "bundle", "bundleDebug", "bundleRelease" }) |name| {
            if (std.mem.eql(u8, task, name)) return true;
        }
    }
    return false;
}

test "requestsAndroidBundle matches Gradle bundle tasks only" {
    try std.testing.expect(requestsAndroidBundle(&.{":app:bundleRelease"}));
    try std.testing.expect(requestsAndroidBundle(&.{"bundleDebug"}));
    try std.testing.expect(!requestsAndroidBundle(&.{ "assembleRelease", ":bundle:build" }));
}

fn resolveCacheDir(gpa: Allocator, cfg: *const CliConfig, env_map: *const std.process.Environ.Map) ![]u8 {
    if (cfg.cache_dir) |cd| return gpa.dupe(u8, cd);
    if (env_map.get("ELDRAG_CACHE_DIR")) |ecd| return gpa.dupe(u8, ecd);
    if (env_map.get("HOME")) |home| return fs_util.path.join(gpa, &.{ home, ".eldrag", "cache" });
    return gpa.dupe(u8, ".eldrag-cache");
}

fn resolveLocalM2Dir(gpa: Allocator, env_map: *const std.process.Environ.Map) !?[]u8 {
    if (env_map.get("HOME")) |home| {
        const p = try fs_util.path.join(gpa, &.{ home, ".m2", "repository" });
        return p;
    }
    return null;
}

fn writeHelp(w: *Io.Writer) !void {
    try w.writeAll(
        \\Eldrag — Native Zig Gradle-Compatible Build Orchestrator
        \\
        \\USAGE:
        \\  eldrag [options] [command | tasks...]
        \\
        \\COMMANDS:
        \\  build [tasks...]       Build specified tasks (default: build)
        \\                         Android: bundleRelease / bundleDebug produce a .aab
        \\  run [project] [-- ...] Run application mainClass for project
        \\  tasks                  List all discovered projects and tasks
        \\  deps [project]         Resolve and display dependency graph & conflicts
        \\  inspect [--json|--graph|--compat]
        \\                         Inspect workspace IR, task DAG, or Gradle compatibility
        \\  cache <stats|list|gc|verify|clean>
        \\                         Manage bounded content-addressable artifact cache
        \\  version                Show version information
        \\  help                   Show this help message
        \\
        \\OPTIONS:
        \\  -p, --project-dir <dir>        Project root directory (default: .)
        \\  -j, --jobs <N>                 Max parallel task workers (default: CPU count)
        \\      --cache-dir <dir>          CAS cache directory (default: ~/.eldrag/cache)
        \\      --cache-max-bytes <size>   Max cache size (e.g. 512M, 2G)
        \\      --no-cache                 Disable build cache reads
        \\      --rerun-tasks              Force re-execution of all selected tasks
        \\      --offline                  Disable remote repository HTTP requests
        \\      --conflict-strategy <mode> Maven conflict resolution: highest (default) | nearest
        \\      --kotlinc <path>           Explicit kotlinc compiler executable path
        \\      --metrics                  Print detailed build & resource metrics summary
        \\      --metrics-json <path>      Export build metrics report as JSON
        \\      --continue                 Continue building unrelated tasks on failure
        \\      --native-only              Refuse Tier 2/3 ephemeral Gradle bridge fallback
        \\      --ephemeral                Use-and-throw mode (default: 0 persistent cache, 0 intermediates)
        \\      --keep-deps                Retain only raw Maven downloads in CAS, discard intermediates
        \\      --persistent-cache         Enable full persistent CAS action cache
        \\      --abi <csv>                Filter Android ABIs (e.g. arm64-v8a)
        \\  -o, --output <path>            Override output APK/AAB path
        \\      --release                  Build release variant instead of debug
        \\      --minify / --no-minify     Enable/disable R8 code shrinking & optimization
        \\      --shrink-resources / --no-shrink-resources
        \\                                 Enable/disable R8 unused resource shrinking
        \\      --no-obfuscate             Disable identifier obfuscation in R8
        \\      --no-strip                 Disable llvm-strip --strip-unneeded on .so libs
        \\      --no-compress-dex          Store classes*.dex & assets uncompressed
        \\      --proguard-rules <path>    Additional ProGuard/R8 rules file (repeatable)
        \\      --mapping-out <path>       Write R8 obfuscation mapping.txt to path
        \\      --keystore <path>          Signing keystore file path (.jks / .keystore)
        \\      --key-alias <name>         Signing key alias inside keystore
        \\      --ks-pass-env <VAR>        Environment variable holding keystore password
        \\      --key-pass-env <VAR>       Environment variable holding key password
        \\      --native-symbols-out <dir> Export CMake private-symbols debug artifacts
        \\      --build-config-env <Type:NAME=VAR>
        \\                                 Inject BuildConfig field from environment variable
        \\      --use-gradle-bridge        Force ephemeral Gradle bridge instead of native Android
        \\  -v, --verbose                  Show verbose diagnostics and lifecycle tasks
        \\  -q, --quiet                    Suppress normal build output
        \\
    );
}

test "parseCliArgs parses commands, flags, cache subcommands, and run passthrough args" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const argv1 = [_][]const u8{
        "eldrag",
        "-p",
        "/tmp/proj",
        "-j",
        "4",
        "--metrics",
        "--cache-max-bytes",
        "512M",
        "build",
        ":app:jar",
    };
    var c1 = try parseCliArgs(gpa, &argv1);
    defer c1.deinit(gpa);
    try testing.expectEqual(Command.build, c1.command);
    try testing.expectEqualStrings("/tmp/proj", c1.project_dir);
    try testing.expectEqual(@as(usize, 4), c1.jobs);
    try testing.expect(c1.show_metrics);
    try testing.expectEqual(@as(?u64, 512 * 1024 * 1024), c1.cache_max_bytes);
    try testing.expectEqual(@as(usize, 1), c1.positional.items.len);
    try testing.expectEqualStrings(":app:jar", c1.positional.items[0]);

    const argv2 = [_][]const u8{
        "eldrag",
        "run",
        ":app",
        "--",
        "--port",
        "8080",
    };
    var c2 = try parseCliArgs(gpa, &argv2);
    defer c2.deinit(gpa);
    try testing.expectEqual(Command.run_app, c2.command);
    try testing.expectEqualStrings(":app", c2.positional.items[0]);
    try testing.expectEqual(@as(usize, 2), c2.run_args.items.len);
    try testing.expectEqualStrings("8080", c2.run_args.items[1]);

    const argv3 = [_][]const u8{ "eldrag", "cache", "gc", "--max-bytes", "64M", "--native-only" };
    var c3 = try parseCliArgs(gpa, &argv3);
    defer c3.deinit(gpa);
    try testing.expectEqual(Command.cache_cmd, c3.command);
    try testing.expectEqual(CacheSubcommand.gc, c3.cache_sub);
    try testing.expectEqual(@as(?u64, 64 * 1024 * 1024), c3.gc_max_bytes);
    try testing.expect(c3.native_only);

    const argv4 = [_][]const u8{
        "eldrag",
        "--release",
        "--minify",
        "--shrink-resources",
        "--no-obfuscate",
        "--no-strip",
        "--no-compress-dex",
        "--proguard-rules",
        "extra1.pro",
        "--proguard-rules",
        "extra2.pro",
        "--mapping-out",
        "/tmp/map.txt",
        "build",
    };
    var c4 = try parseCliArgs(gpa, &argv4);
    defer c4.deinit(gpa);
    try testing.expect(c4.release_build);
    try testing.expectEqual(@as(?bool, true), c4.minify_enabled);
    try testing.expectEqual(@as(?bool, true), c4.shrink_resources);
    try testing.expect(c4.no_obfuscate);
    try testing.expect(!c4.strip_native_libs);
    try testing.expect(!c4.compress_dex);
    try testing.expectEqualStrings("/tmp/map.txt", c4.mapping_out_path.?);
    try testing.expectEqual(@as(usize, 2), c4.proguard_files.items.len);
    try testing.expectEqualStrings("extra2.pro", c4.proguard_files.items[1]);

    const argv5 = [_][]const u8{
        "eldrag",
        "--keystore",
        "/secure/upload.jks",
        "--key-alias",
        "upload",
        "--ks-pass-env",
        "KS_PASS",
        "--key-pass-env",
        "KEY_PASS",
        "--native-symbols-out",
        "/tmp/syms",
        "--build-config-env",
        "String:API_KEY=ENV_API_KEY",
        "build",
    };
    var c5 = try parseCliArgs(gpa, &argv5);
    defer c5.deinit(gpa);
    try testing.expectEqualStrings("/secure/upload.jks", c5.keystore_path.?);
    try testing.expectEqualStrings("upload", c5.key_alias.?);
    try testing.expectEqualStrings("KS_PASS", c5.ks_pass_env.?);
    try testing.expectEqualStrings("KEY_PASS", c5.key_pass_env.?);
    try testing.expectEqualStrings("/tmp/syms", c5.native_symbols_out_dir.?);
    try testing.expectEqual(@as(usize, 1), c5.build_config_env_specs.items.len);
    try testing.expectEqualStrings("String:API_KEY=ENV_API_KEY", c5.build_config_env_specs.items[0]);
}

const ResolvedBuildConfigEnv = struct {
    field: eldrag.android.manifest_merger.BuildConfigField,
    owned_value_expr: []u8,
};

fn formatJavaStringLiteral(gpa: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '"');
    for (raw) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
    return try out.toOwnedSlice(gpa);
}

fn resolveBuildConfigEnvSpec(
    gpa: Allocator,
    env_map: *const std.process.Environ.Map,
    spec: []const u8,
) !ResolvedBuildConfigEnv {
    const colon_idx = std.mem.indexOfScalar(u8, spec, ':') orelse return error.InvalidBuildConfigEnvSpec;
    const eq_rel = std.mem.indexOfScalar(u8, spec[colon_idx + 1 ..], '=') orelse return error.InvalidBuildConfigEnvSpec;
    const type_name = std.mem.trim(u8, spec[0..colon_idx], " \t");
    const field_name = std.mem.trim(u8, spec[colon_idx + 1 .. colon_idx + 1 + eq_rel], " \t");
    const env_name = std.mem.trim(u8, spec[colon_idx + 1 + eq_rel + 1 ..], " \t");
    if (type_name.len == 0 or field_name.len == 0 or env_name.len == 0) {
        return error.InvalidBuildConfigEnvSpec;
    }

    const raw_val = env_map.get(env_name) orelse return error.MissingEnvVar;
    const owned_expr = if (std.mem.eql(u8, type_name, "String"))
        try formatJavaStringLiteral(gpa, raw_val)
    else
        try gpa.dupe(u8, raw_val);

    return .{
        .field = .{
            .type_name = type_name,
            .name = field_name,
            .value_expr = owned_expr,
        },
        .owned_value_expr = owned_expr,
    };
}

test "resolveBuildConfigEnvSpec formats escaped Java String literals and numeric values" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("SECRET_VAL", "a\"b\\c\nd");
    try env_map.put("FLAG_INT", "42");

    const s1 = try resolveBuildConfigEnvSpec(gpa, &env_map, "String:MY_SECRET=SECRET_VAL");
    defer gpa.free(s1.owned_value_expr);
    try testing.expectEqualStrings("String", s1.field.type_name);
    try testing.expectEqualStrings("MY_SECRET", s1.field.name);
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", s1.field.value_expr);

    const s2 = try resolveBuildConfigEnvSpec(gpa, &env_map, "int:BUILD_NUM=FLAG_INT");
    defer gpa.free(s2.owned_value_expr);
    try testing.expectEqualStrings("int", s2.field.type_name);
    try testing.expectEqualStrings("42", s2.field.value_expr);

    try testing.expectError(error.MissingEnvVar, resolveBuildConfigEnvSpec(gpa, &env_map, "String:X=MISSING_VAR"));
}
