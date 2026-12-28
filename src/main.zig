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
    dependency_insight,
    init,
    wrapper,
    inspect,
    cache_cmd,
    bsp,
    bsp_init,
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
    project_dir_explicit: bool = false,
    eldrag_home: ?[]const u8 = null,
    cache_dir: ?[]const u8 = null,
    cache_max_bytes: ?u64 = null,
    jobs: usize = 0,
    no_cache: bool = false,
    rerun_tasks: bool = false,
    offline: bool = false,
    dry_run: bool = false,
    refresh_dependencies: bool = false,
    write_locks: bool = false,
    init_type: []const u8 = "java-application",
    watch: bool = false,
    remote_cache_url: ?[]const u8 = null,
    remote_cache_push: bool = false,
    keep_going: bool = false,
    conflict_strategy: resolver_mod.ConflictStrategy = .highest,
    kotlinc_path: ?[]const u8 = null,
    show_metrics: bool = false,
    console: eldrag.progress.Console = .auto,
    metrics_json_path: ?[]const u8 = null,
    verbose: bool = false,
    quiet: bool = false,
    native_only: bool = false,
    storage_mode: eldrag.ephemeral.StorageMode = .persistent_cas,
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
    exclude_tasks: std.ArrayList([]const u8) = .empty,
    project_properties: std.ArrayList(model.KeyValPair) = .empty,
    init_scripts: std.ArrayList([]const u8) = .empty,
    test_filters: std.ArrayList([]const u8) = .empty,
    run_args: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *CliConfig, gpa: Allocator) void {
        self.proguard_files.deinit(gpa);
        self.build_config_env_specs.deinit(gpa);
        self.positional.deinit(gpa);
        self.exclude_tasks.deinit(gpa);
        self.project_properties.deinit(gpa);
        self.init_scripts.deinit(gpa);
        self.test_filters.deinit(gpa);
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
            cfg.project_dir_explicit = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--jobs")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.jobs = try std.fmt.parseInt(usize, args[i], 10);
            continue;
        }
        if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--eldrag-home")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.eldrag_home = args[i];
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
        if (std.mem.eql(u8, arg, "--remote-cache")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.remote_cache_url = std.mem.trimEnd(u8, args[i], "/");
            continue;
        }
        if (std.mem.eql(u8, arg, "--remote-cache-push")) {
            cfg.remote_cache_push = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--offline")) {
            cfg.offline = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-x") or std.mem.eql(u8, arg, "--exclude-task")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            try cfg.exclude_tasks.append(gpa, args[i]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--exclude-task=")) {
            try cfg.exclude_tasks.append(gpa, arg["--exclude-task=".len..]);
            continue;
        }
        if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--dry-run")) {
            cfg.dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--refresh-dependencies")) {
            cfg.refresh_dependencies = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--write-locks")) {
            cfg.write_locks = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--type")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            cfg.init_type = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--type=")) {
            cfg.init_type = arg["--type=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--watch") or std.mem.eql(u8, arg, "--continuous") or std.mem.eql(u8, arg, "-t")) {
            cfg.watch = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-I") or std.mem.eql(u8, arg, "--init-script")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            try cfg.init_scripts.append(gpa, args[i]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--init-script=")) {
            try cfg.init_scripts.append(gpa, arg["--init-script=".len..]);
            continue;
        }
        if (std.mem.eql(u8, arg, "-P")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            const kv = args[i];
            if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
                try cfg.project_properties.append(gpa, .{ .key = kv[0..eq], .val = kv[eq + 1 ..] });
            } else {
                try cfg.project_properties.append(gpa, .{ .key = kv, .val = "" });
            }
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-P") and arg.len > 2) {
            const kv = arg[2..];
            if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
                try cfg.project_properties.append(gpa, .{ .key = kv[0..eq], .val = kv[eq + 1 ..] });
            } else {
                try cfg.project_properties.append(gpa, .{ .key = kv, .val = "" });
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--tests")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            try cfg.test_filters.append(gpa, args[i]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--tests=")) {
            try cfg.test_filters.append(gpa, arg["--tests=".len..]);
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
        if (std.mem.startsWith(u8, arg, "--console")) {
            const mode = if (std.mem.startsWith(u8, arg, "--console=")) arg["--console=".len..] else if (std.mem.eql(u8, arg, "--console") and i + 1 < args.len) blk: {
                i += 1;
                break :blk args[i];
            } else return error.MissingFlagValue;
            cfg.console = std.meta.stringToEnum(eldrag.progress.Console, mode) orelse return error.InvalidArgument;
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
            } else if (std.mem.eql(u8, arg, "dependencyInsight")) {
                cfg.command = .dependency_insight;
                continue;
            } else if (std.mem.eql(u8, arg, "init")) {
                cfg.command = .init;
                continue;
            } else if (std.mem.eql(u8, arg, "wrapper")) {
                cfg.command = .wrapper;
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
            } else if (std.mem.eql(u8, arg, "bsp")) {
                cfg.command = .bsp;
                continue;
            } else if (std.mem.eql(u8, arg, "bsp-init")) {
                cfg.command = .bsp_init;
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

pub const std_options: std.Options = .{ .logFn = logAboveProgress };

fn logAboveProgress(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    eldrag.progress.interrupt();
    std.log.defaultLog(level, scope, format, args);
}

pub fn main(init: std.process.Init) !u8 {
    return runCli(init) catch |err| {
        var err_buf: [2048]u8 = undefined;
        var err_fw: Io.File.Writer = .initStreaming(.stderr(), init.io, &err_buf);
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
    // Streaming, so `> build.log 2>&1` does not let one stream overwrite the other.
    var out_fw: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const stdout = &out_fw.interface;

    var err_buf: [4096]u8 = undefined;
    var err_fw: Io.File.Writer = .initStreaming(.stderr(), io, &err_buf);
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
        .init => {
            const rc = try handleInitCommand(gpa, io, &cfg, stdout, stderr);
            try stdout.flush();
            try stderr.flush();
            return rc;
        },
        .wrapper => {
            const rc = try handleWrapperCommand(gpa, io, &cfg, stdout);
            try stdout.flush();
            return rc;
        },
        else => {},
    }

    var discovered_root: ?[]u8 = null;
    defer if (discovered_root) |dr| gpa.free(dr);
    var launch_cwd: ?[]u8 = null;
    defer if (launch_cwd) |lc| gpa.free(lc);
    if (!cfg.project_dir_explicit and cfg.command != .cache_cmd) {
        if (fs_util.realPathAlloc(gpa, io, cfg.project_dir) catch null) |cwd_abs| {
            launch_cwd = cwd_abs;
            if (try findWorkspaceRootUpward(gpa, io, cwd_abs)) |found_root| {
                discovered_root = found_root;
                cfg.project_dir = found_root;
            }
        }
    }

    setBuildSalt(gpa, io);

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

    if (cfg.command == .bsp_init) {
        const ws_root = try fs_util.realPathAlloc(gpa, io, cfg.project_dir);
        defer gpa.free(ws_root);
        const exe_path = try std.process.executablePathAlloc(io, gpa);
        defer gpa.free(exe_path);
        const conn_path = try eldrag.bsp.writeConnectionFile(gpa, io, ws_root, exe_path, eldrag_version);
        defer gpa.free(conn_path);
        try stdout.print("Wrote BSP 2.1 connection file: {s}\n", .{conn_path});
        try stdout.flush();
        return 0;
    }

    if (cfg.command == .bsp) {
        // Keep stdout strictly reserved for Content-Length JSON-RPC frames.
        eldrag.progress.init(io, init.environ_map, .plain, true, false);
        defer eldrag.progress.deinit();
        var in_buf: [8192]u8 = undefined;
        var in_fr = Io.File.stdin().readerStreaming(io, &in_buf);
        const rc = try eldrag.bsp.serve(gpa, io, &in_fr.interface, stdout, .{
            .project_dir = cfg.project_dir,
            .cache_dir = cache_dir,
            .eldrag_version = eldrag_version,
            .local_m2_dir = local_m2,
            .env_map = init.environ_map,
            .cli_props = cfg.project_properties.items,
            .offline = cfg.offline,
        });
        try stdout.flush();
        return rc;
    }

    if (cfg.watch and cfg.command == .build) {
        var first_rc = try runWorkspaceCommand(init, &cfg, launch_cwd, cache_dir, local_m2, stdout, stderr);
        try stdout.flush();
        try stderr.flush();
        const watch_root = try fs_util.realPathAlloc(gpa, io, cfg.project_dir);
        defer gpa.free(watch_root);
        var snap = try eldrag.watch.takeSnapshot(gpa, io, watch_root);
        defer snap.deinit();
        while (true) {
            if (!cfg.quiet) {
                try stdout.print("\n[eldrag] Watching {s} for changes (Ctrl-C to stop)...\n", .{watch_root});
                try stdout.flush();
            }
            const ev = eldrag.watch.waitForChange(gpa, io, watch_root, &snap, 300, 150) catch break;
            snap.deinit();
            snap = ev.snapshot;
            defer eldrag.fs_util.freeStringList(gpa, ev.changed);
            if (!cfg.quiet and ev.changed.len > 0) {
                try stdout.print("[eldrag] Change detected ({s}", .{ev.changed[0]});
                if (ev.changed.len > 1) try stdout.print(" +{d} more", .{ev.changed.len - 1});
                try stdout.writeAll(") — rebuilding...\n");
                try stdout.flush();
            }
            first_rc = runWorkspaceCommand(init, &cfg, launch_cwd, cache_dir, local_m2, stdout, stderr) catch 1;
            try stdout.flush();
            try stderr.flush();
        }
        return first_rc;
    }

    return runWorkspaceCommand(init, &cfg, launch_cwd, cache_dir, local_m2, stdout, stderr);
}

fn runWorkspaceCommand(
    init: std.process.Init,
    cfg: *const CliConfig,
    launch_cwd: ?[]const u8,
    cache_dir: []const u8,
    local_m2: ?[]const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var build_metrics = metrics.BuildMetrics.init(gpa, io);
    defer build_metrics.deinit();

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();

    var ws = manifest.loadWorkspaceWithOptions(gpa, io, cfg.project_dir, &diags, init.environ_map, cfg.project_properties.items, cfg.init_scripts.items) catch |err| {
        try diags.writeAll(stderr);
        try stderr.flush();
        return if (err == error.NoBuildFileFound) 1 else err;
    };
    defer ws.deinit();

    var auth_arena = std.heap.ArenaAllocator.init(gpa);
    defer auth_arena.deinit();
    defer eldrag.deps.resolver.repo_auth = &.{};
    eldrag.deps.resolver.repo_auth = try repositoryAuth(auth_arena.allocator(), io, init.environ_map, &ws, stderr);
    const remote_cache = try remoteCache(auth_arena.allocator(), io, init.environ_map, &ws, cfg);
    try stderr.flush();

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

    // Standalone Android Library (.aar) build/publish OR explicit :lib:publish / :lib:assemble<V>
    if (cfg.command == .build and !cfg.use_gradle_bridge) {
        const lib_target = try pickAndroidLibraryTask(gpa, &ws, cfg.positional.items, cfg.release_build);
        if (lib_target) |lt| {
            defer gpa.free(lt.flavors);
            var cas_opt: ?cas_mod.CacheStore = if (cfg.storage_mode != .ephemeral) blk: {
                var c = try cas_mod.CacheStore.init(gpa, io, cache_dir, cfg.cache_max_bytes);
                c.setMetrics(&build_metrics);
                break :blk c;
            } else null;
            defer if (cas_opt) |*c| c.deinit();
            const cas_ptr: ?*cas_mod.CacheStore = if (cas_opt) |*c| c else null;
            var toolchains = try iface.ToolchainRegistry.discoverJava(gpa, io, init.environ_map, &build_metrics, cas_ptr);
            defer toolchains.deinit();

            try stdout.flush();
            eldrag.progress.init(io, init.environ_map, cfg.console, cfg.quiet, cfg.verbose);
            defer eldrag.progress.deinit();
            var lres = try eldrag.android.aar_packager.buildAndroidLibraryAar(
                gpa,
                io,
                &ws,
                &ws.projects.items[lt.proj_idx],
                cas_ptr,
                init.environ_map,
                &toolchains,
                &build_metrics,
                stdout,
                .{
                    .storage_mode = cfg.storage_mode,
                    .build_type = lt.build_type,
                    .flavors = lt.flavors,
                    .output_override = cfg.output_path,
                    .publish_remote = lt.publish_remote,
                    .publish_local = lt.publish_local,
                    .kotlinc_override = cfg.kotlinc_path,
                    .local_m2_dir = local_m2,
                    .max_jobs = cfg.jobs,
                    .offline = cfg.offline,
                    .quiet = cfg.quiet,
                },
            );
            defer lres.deinit();
            build_metrics.finish();
            eldrag.progress.stop();
            if (!lres.success) {
                try stderr.print("\n{s}FAILURE:{s} {s}\n", .{ paint(.red), unpaint(), lres.error_msg orelse "Android library build failed" });
                try printBuildFailed(stderr, build_metrics.wallDurationMs());
                try stdout.flush();
                try stderr.flush();
                return 1;
            }
            if (!cfg.quiet and lres.aar_path.len > 0) {
                try stdout.print("  Output: {s} ({d:.2} MiB, sha256:{s}..)\n", .{
                    lres.aar_path,
                    @as(f64, @floatFromInt(lres.aar_size)) / (1024.0 * 1024.0),
                    lres.aar_sha256[0..12],
                });
                try printBuildSuccessful(stdout, build_metrics.wallDurationMs(), "native Android library, {s}", .{cfg.storage_mode.label()});
            }
            try stdout.flush();
            try stderr.flush();
            return 0;
        }
    }

    const is_native_android = (cfg.command == .build) and !cfg.use_gradle_bridge and gradle_bridge.canBuildNativelyAndroid(&ws);
    if (is_native_android) {
        var plan_arena = std.heap.ArenaAllocator.init(gpa);
        defer plan_arena.deinit();
        const app_android = for (ws.projects.items) |*p| {
            if (p.hasPlugin(.android_app)) break p.android;
        } else model.AndroidConfig{};
        const builds = switch (try planAndroidBuilds(plan_arena.allocator(), app_android, cfg.positional.items, cfg.release_build)) {
            .builds => |list| list,
            .unsupported => |task| {
                try stderr.print("eldrag: cannot run '{s}'. For Android apps Eldrag runs build, assemble<Variant>, bundle<Variant>, install<Variant>, lint<Variant>, test<Variant>UnitTest and connected<Variant>AndroidTest; for anything else use --use-gradle-bridge.\n", .{task});
                try stderr.flush();
                return 1;
            },
        };
        if (builds.len > 1 and cfg.output_path != null) {
            try stderr.writeAll("eldrag: -o takes one output, but these tasks build several variants; name one, such as assembleFreeRelease\n");
            try stderr.flush();
            return 1;
        }
        try reportIgnoredSettings(&ws, cfg.quiet, cfg.build_config_env_specs.items, stderr);
        try stderr.flush();

        var cas_opt: ?cas_mod.CacheStore = if (cfg.storage_mode != .ephemeral) blk: {
            var c = try cas_mod.CacheStore.init(gpa, io, cache_dir, cfg.cache_max_bytes);
            c.setMetrics(&build_metrics);
            break :blk c;
        } else null;
        defer if (cas_opt) |*c| c.deinit();

        const cas_ptr: ?*cas_mod.CacheStore = if (cas_opt) |*c| c else null;

        // Task results live with the project, so the dependency cache holds only what other projects can share.
        const app_dir = try planner.appDir(gpa, ws.root_dir);
        defer gpa.free(app_dir);
        var app_cas_opt: ?cas_mod.CacheStore = if (cfg.storage_mode == .persistent_cas) blk: {
            const dir = try fs_util.path.join(gpa, &.{ app_dir, "cache" });
            defer gpa.free(dir);
            var c = try cas_mod.CacheStore.init(gpa, io, dir, cfg.cache_max_bytes);
            c.setMetrics(&build_metrics);
            c.remote = remote_cache;
            break :blk c;
        } else null;
        defer if (app_cas_opt) |*c| c.deinit();
        const app_cas_ptr: ?*cas_mod.CacheStore = if (app_cas_opt) |*c| c else null;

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

        try stdout.flush();
        eldrag.progress.init(io, init.environ_map, cfg.console, cfg.quiet, cfg.verbose);
        defer eldrag.progress.deinit();
        for (builds) |b| {
            if (builds.len > 1 and !cfg.quiet) eldrag.progress.note("\n[eldrag] Variant {s}", .{try b.ref.name(plan_arena.allocator())});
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
                    .app_cas = app_cas_ptr,
                    .build_type = b.ref.build_type,
                    .flavors = b.ref.flavors,
                    .abis = if (abi_list.items.len > 0) abi_list.items else null,
                    .output_apk_override = cfg.output_path,
                    .bundle = b.bundle,
                    .install = b.install,
                    .unit_test = b.unit_test,
                    .test_filters = cfg.test_filters.items,
                    .device_test = b.device_test,
                    .lint = b.lint,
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
                    .use_kotlin_worker = true,
                },
            );
            defer ares.deinit();

            if (!ares.success) {
                build_metrics.finish();
                eldrag.progress.stop();
                try stderr.print("\n{s}FAILURE:{s} {s}\n", .{ paint(.red), unpaint(), ares.error_msg orelse "native Android build failed" });
                try printBuildFailed(stderr, build_metrics.wallDurationMs());
                try stdout.flush();
                try stderr.flush();
                return 1;
            }
            if (!cfg.quiet and ares.apk_path.len > 0) {
                eldrag.progress.note("  Output: {s} ({d:.2} MiB, sha256:{s}..)", .{
                    ares.apk_path,
                    @as(f64, @floatFromInt(ares.apk_size)) / (1024.0 * 1024.0),
                    ares.apk_sha256[0..12],
                });
            }
        }
        eldrag.progress.stop();

        build_metrics.storage_mode = cfg.storage_mode.label();
        build_metrics.persistent_disk_bytes = (if (cas_ptr) |cp| cp.stats().total_bytes else 0) + (if (app_cas_ptr) |ap| ap.stats().total_bytes else 0);
        build_metrics.finish();
        if (!cfg.quiet) {
            try printBuildSuccessful(stdout, build_metrics.wallDurationMs(), "native Android, {s}", .{cfg.storage_mode.label()});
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

    const app_dir = try planner.appDir(gpa, ws.root_dir);
    defer gpa.free(app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, cfg.cache_max_bytes);
    defer app_cas.deinit();
    app_cas.setMetrics(&build_metrics);
    app_cas.remote = remote_cache;

    const stat_path = try fs_util.path.join(gpa, &.{ app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);
    var stat_cache = try fp.StatCache.load(gpa, io, stat_path);
    defer {
        stat_cache.save() catch {};
        stat_cache.deinit();
    }

    var toolchains = try iface.ToolchainRegistry.discoverJava(gpa, io, init.environ_map, &build_metrics, &cas);
    defer toolchains.deinit();

    // Tier 2 / Tier 3 routing for imperative Gradle builds
    var hydrated_ws_opt: ?model.WorkspaceConfig = null;
    defer if (hydrated_ws_opt) |*hw| hw.deinit();

    if (cfg.command == .build and compat_report.overall == .partial_with_bridge and !cfg.use_gradle_bridge and !cfg.native_only) {
        eldrag.progress.init(io, init.environ_map, cfg.console, cfg.quiet, cfg.verbose);
        defer eldrag.progress.deinit();
        if (try gradle_bridge.extractOrLoadCachedModel(
            gpa,
            io,
            &ws,
            &cas,
            init.environ_map,
            cfg.project_properties.items,
            &build_metrics,
            stdout,
            .{
                .selectors = if (cfg.positional.items.len > 0) cfg.positional.items else &.{"build"},
                .no_cache = cfg.no_cache,
                .rerun_tasks = cfg.rerun_tasks,
                .offline = cfg.offline,
                .quiet = cfg.quiet,
                .project_properties = cfg.project_properties.items,
            },
        )) |model_val| {
            var model_res = model_val;
            defer model_res.deinit();
            if (gradle_bridge.canBuildHydratedModelNatively(model_res.contract())) {
                hydrated_ws_opt = try gradle_bridge.hydrateWorkspaceFromModel(gpa, io, &ws, model_res.contract());
            }
        }
    }
    const active_ws: *const model.WorkspaceConfig = if (hydrated_ws_opt) |*hw| hw else &ws;

    // Tier 2 / Tier 3 Ephemeral Bridge routing for React Native or imperative Gradle builds
    if (hydrated_ws_opt == null and cfg.command == .build and (compat_report.overall != .full_native or cfg.use_gradle_bridge)) {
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

        eldrag.progress.init(io, init.environ_map, cfg.console, cfg.quiet, cfg.verbose);
        defer eldrag.progress.deinit();
        var bres = try gradle_bridge.executeEphemeralBridge(
            gpa,
            io,
            &ws,
            &cas,
            init.environ_map,
            &build_metrics,
            stdout,
            .{
                .selectors = selectors,
                .no_cache = cfg.no_cache,
                .rerun_tasks = cfg.rerun_tasks,
                .offline = cfg.offline,
                .quiet = cfg.quiet,
                .project_properties = cfg.project_properties.items,
            },
        );
        defer bres.deinit();

        build_metrics.finish();
        eldrag.progress.stop();

        if (bres.status == .failed) {
            try stderr.print("\n{s}FAILURE in bridge:{s} {s}\n", .{ paint(.red), unpaint(), bres.error_msg orelse "unknown error" });
            try printBuildFailed(stderr, build_metrics.wallDurationMs());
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
            try printBuildSuccessful(stdout, build_metrics.wallDurationMs(), "bridge {s}", .{bres.status.label()});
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

    // Before the compiler is fetched: on a fresh machine that is the first long wait.
    try stdout.flush();
    eldrag.progress.init(io, init.environ_map, cfg.console, cfg.quiet, cfg.verbose);
    defer eldrag.progress.deinit();

    var needs_kotlin = false;
    var kotlin_ver: []const u8 = "2.1.20";
    var require_exact_kotlin = false;
    for (active_ws.projects.items) |p| {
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
        eldrag.progress.step("Preparing the Kotlin compiler");
        defer eldrag.progress.idle();
        try toolchains.ensureKotlin(.{
            .kotlinc_override = cfg.kotlinc_path,
            .kotlin_version = kotlin_ver,
            .offline = cfg.offline,
            .require_exact_version = require_exact_kotlin,
            .embeddable_only = usesCompilerPlugins(active_ws),
        }, &cas);
    }

    var plan = try planner.BuildPlan.create(
        gpa,
        io,
        active_ws,
        &cas,
        &app_cas,
        &stat_cache,
        &toolchains,
        &build_metrics,
        &diags,
        .{
            .no_cache = cfg.no_cache,
            .rerun_tasks = cfg.rerun_tasks,
            .test_filters = cfg.test_filters.items,
            .offline = cfg.offline,
            .dry_run = cfg.dry_run,
            .refresh_dependencies = cfg.refresh_dependencies,
            .write_locks = cfg.write_locks,
            .use_kotlin_worker = true,
            .exclude_tasks = cfg.exclude_tasks.items,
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
        const rc = try handleDepsCommand(gpa, &ws, &plan, cfg, stdout, stderr);
        try stdout.flush();
        try stderr.flush();
        return rc;
    }

    if (cfg.command == .dependency_insight) {
        const rc = try handleDependencyInsightCommand(gpa, &ws, &plan, cfg, stdout, stderr);
        try stdout.flush();
        try stderr.flush();
        return rc;
    }

    if (cfg.command == .run_app) {
        eldrag.progress.terminalOnly();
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

        eldrag.progress.stop();
        if (!sum.success) {
            try printFailures(&sum, stderr);
            try stderr.flush();
            return 1;
        }

        try stdout.flush();
        try stderr.flush();
        const app_res = try plan.runApplication(proj.path, cfg.run_args.items, .inherit);
        return app_res.exit_code;
    }

    // Build / task execution command
    const raw_selectors: []const []const u8 = if (cfg.positional.items.len > 0) cfg.positional.items else &.{"build"};
    var scoped_arena = std.heap.ArenaAllocator.init(gpa);
    defer scoped_arena.deinit();
    const selectors = try scopeSelectorsToLaunchDir(scoped_arena.allocator(), &ws, launch_cwd, raw_selectors);

    if (cfg.dry_run) {
        const selected = plan.graph.selectSubgraphWithExcludes(gpa, selectors, cfg.exclude_tasks.items) catch |err| {
            if (err == error.UnknownTask) {
                try stderr.writeAll("eldrag: unknown task selector. Run 'eldrag tasks' to see available tasks.\n");
                try stderr.flush();
                return 1;
            }
            return err;
        };
        defer gpa.free(selected);
        for (selected) |tid| {
            try stdout.print("{s} SKIPPED (dry-run)\n", .{plan.graph.nodes.items[tid].qualified_name});
        }
        eldrag.progress.stop();
        if (!cfg.quiet) try printBuildSuccessful(stdout, 0, "dry-run: {d} task(s)", .{selected.len});
        try stdout.flush();
        return 0;
    }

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
    eldrag.progress.stop();

    if (!sum.success) {
        try printFailures(&sum, stderr);
        var took: [24]u8 = undefined;
        try stderr.print("\n{s}BUILD FAILED{s} in {s} ({d} failed, {d} skipped, {d} executed)\n", .{
            paint(.red),
            unpaint(),
            eldrag.progress.duration(&took, build_metrics.wallDurationMs()),
            sum.failed,
            sum.skipped,
            sum.executed,
        });
        try stdout.flush();
        try stderr.flush();
        return 1;
    }

    if (!cfg.quiet) {
        try printBuildSuccessful(stdout, build_metrics.wallDurationMs(), "{d} executed, {d} from-cache, {d} up-to-date", .{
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

fn paint(color: eldrag.progress.Color) []const u8 {
    return eldrag.progress.paint(color);
}

fn unpaint() []const u8 {
    return eldrag.progress.unpaint();
}

fn printBuildSuccessful(w: *Io.Writer, ms: i64, comptime fmt: []const u8, args: anytype) !void {
    var took: [24]u8 = undefined;
    try w.print("\n{s}{s}BUILD SUCCESSFUL{s} in {s} (", .{ paint(.bold), paint(.green), unpaint(), eldrag.progress.duration(&took, ms) });
    try w.print(fmt, args);
    try w.writeAll(")\n");
}

fn printBuildFailed(w: *Io.Writer, ms: i64) !void {
    var took: [24]u8 = undefined;
    try w.print("{s}BUILD FAILED{s} in {s}\n", .{ paint(.red), unpaint(), eldrag.progress.duration(&took, ms) });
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

fn findWorkspaceRootUpward(gpa: Allocator, io: Io, start_dir: []const u8) !?[]u8 {
    var cur = try gpa.dupe(u8, start_dir);
    errdefer gpa.free(cur);
    while (true) {
        for ([_][]const u8{ "settings.gradle.kts", "settings.gradle", "eldrag.json" }) |marker| {
            const p = try fs_util.path.join(gpa, &.{ cur, marker });
            defer gpa.free(p);
            if (fs_util.fileExists(io, p)) return cur;
        }
        const parent = fs_util.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        const next = try gpa.dupe(u8, parent);
        gpa.free(cur);
        cur = next;
    }
    gpa.free(cur);
    return null;
}

fn scopeSelectorsToLaunchDir(
    a: Allocator,
    ws: *const model.WorkspaceConfig,
    launch_cwd: ?[]const u8,
    selectors: []const []const u8,
) ![]const []const u8 {
    const cwd = launch_cwd orelse return selectors;
    const sub_path: ?[]const u8 = for (ws.projects.items) |*p| {
        if (!std.mem.eql(u8, p.path, ":") and std.mem.eql(u8, p.dir, cwd)) break p.path;
    } else null;
    const prefix = sub_path orelse return selectors;
    var out: std.ArrayList([]const u8) = .empty;
    for (selectors) |sel| {
        if (std.mem.indexOfScalar(u8, sel, ':') != null) {
            try out.append(a, sel);
        } else {
            try out.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ prefix, sel }));
        }
    }
    return out.items;
}

fn handleInitCommand(
    gpa: Allocator,
    io: Io,
    cfg: *const CliConfig,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    const dir = cfg.project_dir;
    try fs_util.createDirPath(io, dir);
    const base_name = fs_util.path.basename(dir);
    const proj_name = if (base_name.len == 0 or std.mem.eql(u8, base_name, ".")) "demo" else base_name;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    if (std.mem.eql(u8, cfg.init_type, "java-application")) {
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "settings.gradle.kts" }), try std.fmt.allocPrint(a, "rootProject.name = \"{s}\"\n", .{proj_name}));
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "build.gradle.kts" }),
            \\plugins {
            \\    java
            \\    application
            \\}
            \\
            \\application {
            \\    mainClass = "demo.App"
            \\}
            \\
        );
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "src/main/java/demo/App.java" }),
            \\package demo;
            \\
            \\public class App {
            \\    public static void main(String[] args) {
            \\        System.out.println("Hello from Eldrag!");
            \\    }
            \\}
            \\
        );
    } else if (std.mem.eql(u8, cfg.init_type, "java-library")) {
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "settings.gradle.kts" }), try std.fmt.allocPrint(a, "rootProject.name = \"{s}\"\n", .{proj_name}));
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "build.gradle.kts" }),
            \\plugins {
            \\    `java-library`
            \\}
            \\
        );
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "src/main/java/demo/Library.java" }),
            \\package demo;
            \\
            \\public class Library {
            \\    public boolean someLibraryMethod() {
            \\        return true;
            \\    }
            \\}
            \\
        );
    } else if (std.mem.eql(u8, cfg.init_type, "kotlin-application")) {
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "settings.gradle.kts" }), try std.fmt.allocPrint(a, "rootProject.name = \"{s}\"\n", .{proj_name}));
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "build.gradle.kts" }),
            \\plugins {
            \\    kotlin("jvm") version "2.1.20"
            \\    application
            \\}
            \\
            \\application {
            \\    mainClass = "demo.AppKt"
            \\}
            \\
        );
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "src/main/kotlin/demo/App.kt" }),
            \\package demo
            \\
            \\fun main() {
            \\    println("Hello from Eldrag Kotlin!")
            \\}
            \\
        );
    } else if (std.mem.eql(u8, cfg.init_type, "android-app")) {
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "settings.gradle.kts" }), try std.fmt.allocPrint(a, "rootProject.name = \"{s}\"\ninclude(\":app\")\n", .{proj_name}));
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "app/build.gradle.kts" }),
            \\plugins {
            \\    id("com.android.application")
            \\}
            \\
            \\android {
            \\    namespace = "com.example.app"
            \\    compileSdk = 35
            \\    defaultConfig {
            \\        applicationId = "com.example.app"
            \\        minSdk = 24
            \\        targetSdk = 35
            \\        versionCode = 1
            \\        versionName = "1.0"
            \\    }
            \\}
            \\
        );
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "app/src/main/AndroidManifest.xml" }),
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<manifest xmlns:android="http://schemas.android.com/apk/res/android">
            \\    <application android:label="App">
            \\        <activity android:name=".MainActivity" android:exported="true">
            \\            <intent-filter>
            \\                <action android:name="android.intent.action.MAIN" />
            \\                <category android:name="android.intent.category.LAUNCHER" />
            \\            </intent-filter>
            \\        </activity>
            \\    </application>
            \\</manifest>
            \\
        );
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ dir, "app/src/main/java/com/example/app/MainActivity.java" }),
            \\package com.example.app;
            \\
            \\import android.app.Activity;
            \\
            \\public class MainActivity extends Activity {}
            \\
        );
    } else {
        try stderr.print("eldrag: unsupported --type '{s}' (expected java-application, java-library, kotlin-application, or android-app)\n", .{cfg.init_type});
        return 1;
    }

    try stdout.print("Initialized {s} project in {s}\n", .{ cfg.init_type, dir });
    return 0;
}

fn handleWrapperCommand(gpa: Allocator, io: Io, cfg: *const CliConfig, stdout: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = cfg.project_dir;
    const props_p = try fs_util.path.join(a, &.{ dir, "gradle/wrapper/eldrag-wrapper.properties" });
    try fs_util.writeFileAtomic(gpa, io, props_p, try std.fmt.allocPrint(a, "eldragVersion={s}\ndistributionBase=ELDRAG_USER_HOME\n", .{eldrag_version}));
    const script_p = try fs_util.path.join(a, &.{ dir, "eldragw" });
    try fs_util.writeFileAtomic(gpa, io, script_p,
        \\#!/usr/bin/env sh
        \\set -eu
        \\if command -v eldrag >/dev/null 2>&1; then
        \\  exec eldrag "$@"
        \\fi
        \\echo "eldragw: 'eldrag' binary not found on PATH" >&2
        \\exit 127
        \\
    );
    if (@import("builtin").os.tag != .windows) {
        var f = try Io.Dir.cwd().openFile(io, script_p, .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }
    try stdout.print("Generated wrapper: {s} and {s}\n", .{ script_p, props_p });
    return 0;
}

fn handleDependencyInsightCommand(
    gpa: Allocator,
    ws: *const model.WorkspaceConfig,
    plan: *planner.BuildPlan,
    cfg: *const CliConfig,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    if (cfg.positional.items.len == 0) {
        try stderr.writeAll("eldrag: dependencyInsight requires a dependency query substring (e.g. eldrag dependencyInsight guava)\n");
        return 1;
    }
    const query = cfg.positional.items[0];
    var selectors: std.ArrayList([]const u8) = .empty;
    defer {
        for (selectors.items) |s| gpa.free(s);
        selectors.deinit(gpa);
    }
    for (ws.projects.items) |p| {
        try selectors.append(gpa, try planner.qualifyTaskName(gpa, p.path, "resolveDeps"));
    }
    var sum = try plan.execute(selectors.items, .{ .max_jobs = cfg.jobs }, null);
    defer sum.deinit();
    if (!sum.success) {
        try printFailures(&sum, stderr);
        return 1;
    }

    var matches: usize = 0;
    for (ws.projects.items, 0..) |proj, idx| {
        const st = &plan.project_states[idx];
        const buckets = [_]struct { name: []const u8, res: ?*const resolver_mod.ResolveResult }{
            .{ .name = "mainCompileClasspath", .res = if (st.main_compile_deps) |*r| r else null },
            .{ .name = "mainRuntimeClasspath", .res = if (st.main_runtime_deps) |*r| r else null },
            .{ .name = "testCompileClasspath", .res = if (st.test_compile_deps) |*r| r else null },
            .{ .name = "testRuntimeClasspath", .res = if (st.test_runtime_deps) |*r| r else null },
        };
        for (buckets) |b| {
            const res = b.res orelse continue;
            for (res.artifacts) |art| {
                const ga = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ art.coord.group, art.coord.artifact });
                defer gpa.free(ga);
                if (!eldrag.deps.coords.containsIgnoreCase(ga, query)) continue;
                matches += 1;
                try stdout.print("{s}:{s} ({s} / {s})\n", .{ ga, art.coord.version, proj.path, b.name });
                for (res.conflicts) |c| {
                    if (std.mem.eql(u8, c.group_artifact, ga)) {
                        try stdout.print("  conflict ({s}): ", .{c.strategy.label()});
                        for (c.requested_versions, 0..) |rv, ri| {
                            if (ri > 0) try stdout.writeAll(", ");
                            try stdout.writeAll(rv);
                        }
                        try stdout.print(" -> {s}\n", .{c.selected_version});
                    }
                }
                for (proj.dependencies.items) |d| {
                    if (d.target == .external and std.mem.eql(u8, d.target.external.group, art.coord.group) and std.mem.eql(u8, d.target.external.artifact, art.coord.artifact)) {
                        try stdout.print("  direct request [{s}]: {s}\n", .{ d.scope.label(), d.target.external.version });
                    }
                }
            }
        }
    }
    if (matches == 0) try stdout.print("No dependencies matching '{s}' found.\n", .{query});
    return 0;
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
                .local_file => |lf| try stdout.print("  [{s}] files({s})\n", .{ d.scope.label(), lf }),
                .local_file_tree => |ft| try stdout.print("  [{s}] fileTree({s})\n", .{ d.scope.label(), ft.dir }),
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

const AndroidTask = struct {
    verb: enum { build, assemble, bundle, install, unit_test, device_test, lint },
    /// The variant part: `FreeDebug`, `Release`, or empty.
    suffix: []const u8,
};

fn parseAndroidTask(selector: []const u8) ?AndroidTask {
    const task = selector[if (std.mem.lastIndexOfScalar(u8, selector, ':')) |i| i + 1 else 0..];
    if (std.mem.eql(u8, task, "build")) return .{ .verb = .build, .suffix = "" };
    if (std.mem.startsWith(u8, task, "connected") and std.mem.endsWith(u8, task, "AndroidTest")) {
        return .{ .verb = .device_test, .suffix = task["connected".len .. task.len - "AndroidTest".len] };
    }
    // `test`, `testDebugUnitTest`
    if (std.mem.eql(u8, task, "test")) return .{ .verb = .unit_test, .suffix = "" };
    if (std.mem.startsWith(u8, task, "test") and std.mem.endsWith(u8, task, "UnitTest")) {
        return .{ .verb = .unit_test, .suffix = task["test".len .. task.len - "UnitTest".len] };
    }
    inline for (.{ "assemble", "bundle", "install", "lint" }) |verb| {
        if (std.mem.startsWith(u8, task, verb)) {
            const suffix = task[verb.len..];
            if (suffix.len == 0 or std.ascii.isUpper(suffix[0])) return .{ .verb = @field(@FieldType(AndroidTask, "verb"), verb), .suffix = suffix };
        }
    }
    return null;
}

const AndroidBuild = struct {
    ref: eldrag.android.variant.Ref,
    bundle: bool,
    install: bool = false,
    unit_test: bool = false,
    device_test: bool = false,
    lint: bool = false,
};

const AndroidPlan = union(enum) {
    builds: []const AndroidBuild,
    /// A selector this build cannot run.
    unsupported: []const u8,
};

/// Logins for the repositories that declare `credentials {}`. A value that cannot be read is named, never shown.
fn repositoryAuth(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, ws: *const model.WorkspaceConfig, w: *Io.Writer) ![]const eldrag.deps.resolver.RepoAuth {
    const signing = eldrag.android.signing;
    const maven_settings = eldrag.deps.maven_settings;
    const m2_servers = try maven_settings.loadUserSettings(a, io, env);
    var out: std.ArrayList(eldrag.deps.resolver.RepoAuth) = .empty;
    for (ws.projects.items) |*proj| {
        const all = try std.mem.concat(a, model.RepoSpec, &.{ proj.repositories.items, proj.publish.repositories.items });
        next: for (all) |repo| {
            for (out.items) |have| {
                if (std.mem.eql(u8, have.url, repo.url)) continue :next;
            }
            const c = repo.credentials orelse {
                if (maven_settings.matchServer(m2_servers, repo.name, repo.url)) |sc| {
                    const plain = try std.fmt.allocPrint(a, "{s}:{s}", .{ sc.username, sc.password });
                    const encoder = std.base64.standard.Encoder;
                    const encoded = encoder.encode(try a.alloc(u8, encoder.calcSize(plain.len)), plain);
                    try out.append(a, .{ .url = repo.url, .header = .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Basic {s}", .{encoded}) } });
                }
                continue;
            };
            const ctx: signing.Context = .{ .io = io, .env = env, .cli_props = &ws.cli_properties, .root_dir = ws.root_dir, .module_dir = proj.dir };
            if (c.header_name) |name| {
                if (try signing.value(a, ctx, c.header_value)) |v| {
                    try out.append(a, .{ .url = repo.url, .header = .{ .name = name, .value = v } });
                    continue;
                }
            } else if (try signing.value(a, ctx, c.username)) |user| {
                if (try signing.value(a, ctx, c.password)) |password| {
                    const plain = try std.fmt.allocPrint(a, "{s}:{s}", .{ user, password });
                    const encoder = std.base64.standard.Encoder;
                    const encoded = encoder.encode(try a.alloc(u8, encoder.calcSize(plain.len)), plain);
                    try out.append(a, .{ .url = repo.url, .header = .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Basic {s}", .{encoded}) } });
                    continue;
                }
            }
            try w.print("warning: cannot read the credentials for {s}\n", .{repo.url});
        }
    }
    return out.items;
}

/// The remote cache from `--remote-cache` or the settings script, and its login added to
/// `repo_auth`. Without one in the script, ELDRAG_REMOTE_CACHE_USERNAME and _PASSWORD apply.
fn remoteCache(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, ws: *const model.WorkspaceConfig, cfg: *const CliConfig) !?cas_mod.CacheStore.Remote {
    if (cfg.offline) return null;
    const declared = ws.remote_cache;
    const url = cfg.remote_cache_url orelse (if (declared) |d| d.url else return null);
    // A login written for one server is not sent to another named on the command line.
    const own = if (declared) |d| (if (std.mem.eql(u8, d.url, url)) d else null) else null;
    var push = cfg.remote_cache_push;
    if (own) |d| {
        if (d.push) push = true;
        if (d.push_env) |name| {
            if (env) |e| push = push or e.get(name) != null;
        }
    }
    const signing = eldrag.android.signing;
    const ctx: signing.Context = .{ .io = io, .env = env, .cli_props = &ws.cli_properties, .root_dir = ws.root_dir, .module_dir = ws.root_dir };
    const login: ?model.RepoCredentials = if (own) |d| d.credentials else null;
    const user = if (login) |c| try signing.value(a, ctx, c.username) else if (env) |e| e.get("ELDRAG_REMOTE_CACHE_USERNAME") else null;
    const password = if (login) |c| try signing.value(a, ctx, c.password) else if (env) |e| e.get("ELDRAG_REMOTE_CACHE_PASSWORD") else null;
    if (user != null and password != null) {
        const plain = try std.fmt.allocPrint(a, "{s}:{s}", .{ user.?, password.? });
        const encoder = std.base64.standard.Encoder;
        const encoded = encoder.encode(try a.alloc(u8, encoder.calcSize(plain.len)), plain);
        const auth = [_]eldrag.deps.resolver.RepoAuth{.{ .url = url, .header = .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Basic {s}", .{encoded}) } }};
        eldrag.deps.resolver.repo_auth = try std.mem.concat(a, eldrag.deps.resolver.RepoAuth, &.{ eldrag.deps.resolver.repo_auth, &auth });
    }
    return .{ .url = url, .push = push };
}

/// Compiler plugins and kapt need the embeddable compiler.
fn usesCompilerPlugins(ws: *const model.WorkspaceConfig) bool {
    for (ws.projects.items) |*p| {
        for ([_]model.PluginKind{ .kotlin_serialization, .kotlin_allopen, .kotlin_spring, .kotlin_noarg, .kotlin_jpa, .kotlin_kapt }) |kind| {
            if (p.hasPlugin(kind)) return true;
        }
    }
    return false;
}

/// Which variants the selectors ask for. Like Gradle, `assembleDebug` means every flavor's debug.
fn planAndroidBuilds(a: Allocator, android: model.AndroidConfig, selectors: []const []const u8, release_flag: bool) !AndroidPlan {
    const variant = eldrag.android.variant;
    var builds: std.ArrayList(AndroidBuild) = .empty;
    var asked = false;
    for (selectors) |sel| {
        if (std.mem.endsWith(u8, sel, "clean")) continue; // nothing is kept between builds to clean
        const task = parseAndroidTask(sel) orelse return .{ .unsupported = sel };
        asked = true;
        // A bare `build`, `assemble` or `bundle` stays a single debug build per flavor.
        const suffix = if (task.suffix.len > 0) task.suffix else if (release_flag) "Release" else "Debug";
        const refs = try variant.select(a, android, suffix);
        if (refs.len == 0) return .{ .unsupported = sel };
        // As in Gradle, installing names one variant.
        if (task.verb == .install and (task.suffix.len == 0 or refs.len > 1)) return .{ .unsupported = sel };
        next: for (refs) |ref| {
            const bundle = task.verb == .bundle;
            const unit_test = task.verb == .unit_test;
            const device_test = task.verb == .device_test;
            const lint = task.verb == .lint;
            for (builds.items) |*have| {
                if (have.bundle == bundle and have.unit_test == unit_test and have.device_test == device_test and have.lint == lint and std.mem.eql(u8, try have.ref.name(a), try ref.name(a))) {
                    if (task.verb == .install) have.install = true;
                    continue :next;
                }
            }
            try builds.append(a, .{ .ref = ref, .bundle = bundle, .install = task.verb == .install, .unit_test = unit_test, .device_test = device_test, .lint = lint });
        }
    }
    if (!asked) {
        if (selectors.len > 0) return .{ .unsupported = selectors[0] };
        for (try variant.select(a, android, if (release_flag) "Release" else "Debug")) |ref| try builds.append(a, .{ .ref = ref, .bundle = false });
    }
    return .{ .builds = builds.items };
}

/// Prints what the native Android build will not honour.
fn reportIgnoredSettings(ws: anytype, quiet: bool, bc_specs: []const []const u8, w: *std.Io.Writer) !void {
    for (ws.projects.items) |*proj| {
        if (proj.hasPlugin(.android_test)) continue; // test-only modules are never part of the app
        if (!quiet and proj.isAndroid()) {
            for (proj.custom_tasks.items) |task| try w.print("{s}: warning: custom task `{s}` is not run\n", .{ proj.path, task.name });
        }
        issues: for (proj.compat_issues.items) |ci| {
            if (quiet) continue;
            for ([_][]const u8{ "IGNORED_SETTING", "IGNORED_BUILD_CONFIG", "COMPAT_DEP", "COMPAT_DEP_COND", "COMPAT_DSL" }) |code| {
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
            try w.print("{s}:{d}: warning: {s}\n", .{ ci.file, ci.line, ci.message });
        }
    }
}

test "task names pick variants" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain: model.AndroidConfig = .{};
    const flavored: model.AndroidConfig = .{ .flavors = &.{ .{ .name = "free" }, .{ .name = "paid" } }, .build_types = &.{.{ .name = "beta" }} };

    const none = try planAndroidBuilds(a, plain, &.{}, false);
    try testing.expectEqualStrings("debug", none.builds[0].ref.build_type);
    const two = try planAndroidBuilds(a, plain, &.{ "clean", ":app:assembleRelease", "bundleRelease" }, false);
    try testing.expectEqual(@as(usize, 2), two.builds.len);
    try testing.expect(two.builds[1].bundle);
    try testing.expectEqual(@as(usize, 2), (try planAndroidBuilds(a, flavored, &.{"assembleBeta"}, false)).builds.len);
    try testing.expectEqual(@as(usize, 1), (try planAndroidBuilds(a, flavored, &.{"assemblePaidBeta"}, false)).builds.len);
    try testing.expectEqualStrings("assembleBeta", (try planAndroidBuilds(a, plain, &.{"assembleBeta"}, false)).unsupported);
    try testing.expectEqualStrings("clean", (try planAndroidBuilds(a, plain, &.{"clean"}, false)).unsupported);
    const installed = try planAndroidBuilds(a, plain, &.{ "assembleDebug", "installDebug" }, false);
    try testing.expectEqual(@as(usize, 1), installed.builds.len);
    try testing.expect(installed.builds[0].install);
    try testing.expectEqualStrings("installDebug", (try planAndroidBuilds(a, flavored, &.{"installDebug"}, false)).unsupported);
    try testing.expectEqualStrings(":app:publish", (try planAndroidBuilds(a, plain, &.{":app:publish"}, false)).unsupported);
}

/// Eldrag's user directory, the counterpart of ~/.gradle: dependency cache, downloaded tools, the installed binary.
fn resolveEldragHome(gpa: Allocator, cfg: *const CliConfig, env_map: *const std.process.Environ.Map) ![]u8 {
    if (cfg.eldrag_home) |h| return gpa.dupe(u8, h);
    if (env_map.get("ELDRAG_HOME")) |h| return gpa.dupe(u8, h);
    if (env_map.get("HOME")) |home| return fs_util.path.join(gpa, &.{ home, ".eldrag" });
    return gpa.dupe(u8, ".eldrag-home");
}

fn resolveCacheDir(gpa: Allocator, cfg: *const CliConfig, env_map: *const std.process.Environ.Map) ![]u8 {
    if (cfg.cache_dir) |cd| return gpa.dupe(u8, cd);
    if (env_map.get("ELDRAG_CACHE_DIR")) |ecd| return gpa.dupe(u8, ecd);
    const home = try resolveEldragHome(gpa, cfg, env_map);
    defer gpa.free(home);
    return fs_util.path.join(gpa, &.{ home, "cache" });
}

/// Cached results depend on the Eldrag that produced them, so the running binary is part of every key.
fn setBuildSalt(gpa: Allocator, io: Io) void {
    const exe = std.process.executablePathAlloc(io, gpa) catch return;
    defer gpa.free(exe);
    eldrag.hash.Hasher.build_salt = eldrag.hash.sha256File(io, exe) catch return;
}

fn resolveLocalM2Dir(gpa: Allocator, env_map: *const std.process.Environ.Map) !?[]u8 {
    if (env_map.get("HOME")) |home| {
        const p = try fs_util.path.join(gpa, &.{ home, ".m2", "repository" });
        return p;
    }
    return null;
}

const AndroidLibTask = struct {
    proj_idx: usize,
    build_type: []const u8,
    flavors: []const []const u8,
    publish_remote: bool = false,
    publish_local: bool = false,
};

fn pickAndroidLibraryTask(
    gpa: Allocator,
    ws: *const model.WorkspaceConfig,
    selectors: []const []const u8,
    release_flag: bool,
) !?AndroidLibTask {
    const standalone = gradle_bridge.canBuildNativelyAndroidLibrary(ws);
    if (!standalone) {
        // In a multi-module Android app workspace, only intercept explicit `:lib:publish*` / `:lib:assemble*` targeting an android_lib.
        if (selectors.len != 1) return null;
        const sel = selectors[0];
        if (!std.mem.startsWith(u8, sel, ":")) return null;
        const colon = std.mem.lastIndexOfScalar(u8, sel, ':') orelse return null;
        if (colon == 0) return null;
        const proj_path = sel[0..colon];
        const task_name = sel[colon + 1 ..];
        const idx = ws.findProjectIndex(proj_path) orelse return null;
        const proj = &ws.projects.items[idx];
        if (!proj.hasPlugin(.android_lib)) return null;
        const pub_local = std.mem.eql(u8, task_name, "publishToMavenLocal");
        const pub_remote = std.mem.eql(u8, task_name, "publish");
        const is_asm = std.mem.startsWith(u8, task_name, "assemble");
        if (!pub_local and !pub_remote and !is_asm) return null;
        const bt: []const u8 = if (std.mem.indexOf(u8, task_name, "Debug") != null) "debug" else if (std.mem.indexOf(u8, task_name, "Release") != null) "release" else if (release_flag or pub_local or pub_remote) "release" else "debug";
        return .{ .proj_idx = idx, .build_type = bt, .flavors = try gpa.alloc([]const u8, 0), .publish_remote = pub_remote, .publish_local = pub_local };
    }
    var lib_idx: ?usize = null;
    for (ws.projects.items, 0..) |p, idx| {
        if (p.hasPlugin(.android_lib)) {
            lib_idx = idx;
            break;
        }
    }
    const idx = lib_idx orelse return null;
    var pub_remote = false;
    var pub_local = false;
    var bt: []const u8 = if (release_flag) "release" else "debug";
    for (selectors) |sel| {
        const tn = sel[if (std.mem.lastIndexOfScalar(u8, sel, ':')) |c| c + 1 else 0..];
        if (std.mem.eql(u8, tn, "publish")) {
            pub_remote = true;
            bt = "release";
        } else if (std.mem.eql(u8, tn, "publishToMavenLocal")) {
            pub_local = true;
            bt = "release";
        } else if (std.mem.indexOf(u8, tn, "Release") != null) {
            bt = "release";
        } else if (std.mem.indexOf(u8, tn, "Debug") != null) {
            bt = "debug";
        }
    }
    return .{ .proj_idx = idx, .build_type = bt, .flavors = try gpa.alloc([]const u8, 0), .publish_remote = pub_remote, .publish_local = pub_local };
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
        \\                         JVM libraries with maven-publish: publish, publishToMavenLocal
        \\                         Android (<V> = variant): assemble<V>, bundle<V> (.aab),
        \\                         install<V>, test<V>UnitTest, connected<V>AndroidTest, lint<V>
        \\  run [project] [-- ...] Run application mainClass for project
        \\  tasks                  List all discovered projects and tasks
        \\  deps [project]         Resolve and display dependency graph & conflicts
        \\  dependencyInsight <q>  Explain why a dependency version was selected
        \\  init [--type <t>]      Scaffold a new project (java-application, java-library,
        \\                         kotlin-application, android-app)
        \\  wrapper                Generate eldragw wrapper script and properties
        \\  inspect [--json|--graph|--compat]
        \\                         Inspect workspace IR, task DAG, or Gradle compatibility
        \\  cache <stats|list|gc|verify|clean>
        \\                         Manage bounded content-addressable artifact cache
        \\  bsp                    Run Build Server Protocol (BSP 2.1) server over stdio
        \\  bsp-init               Generate .bsp/eldrag.json for IDE auto-discovery
        \\  version                Show version information
        \\  help                   Show this help message
        \\
        \\OPTIONS:
        \\  -p, --project-dir <dir>        Project root directory (default: .)
        \\  -P <key=val>                   Set Gradle project property (repeatable; also -Pkey=val)
        \\  -j, --jobs <N>                 Max parallel task workers (default: CPU count)
        \\  -g, --eldrag-home <dir>        Eldrag user directory (default: ~/.eldrag, or $ELDRAG_HOME)
        \\      --cache-dir <dir>          Dependency cache directory (default: <eldrag-home>/cache)
        \\      --cache-max-bytes <size>   Max cache size (e.g. 512M, 2G)
        \\      --no-cache                 Disable build cache reads
        \\      --rerun-tasks              Force re-execution of all selected tasks
        \\  -x, --exclude-task <task>      Exclude task from execution graph (repeatable)
        \\  -m, --dry-run                  Print selected tasks without running them
        \\      --refresh-dependencies     Bypass lockfiles and re-resolve dependencies
        \\      --write-locks              Force rewriting resolved dependency lockfiles
        \\  -I, --init-script <path>       Load Gradle init script (repeatable)
        \\      --type <template>          Project template for `eldrag init`
        \\      --offline                  Disable remote repository HTTP requests
        \\  -t, --watch, --continuous      Rebuild automatically when workspace files change
        \\      --conflict-strategy <mode> Maven conflict resolution: highest (default) | nearest
        \\      --kotlinc <path>           Explicit kotlinc compiler executable path
        \\      --console <mode>           Progress display: auto (live on a terminal), plain or rich
        \\      --metrics                  Print detailed build & resource metrics summary
        \\      --metrics-json <path>      Export build metrics report as JSON
        \\      --continue                 Continue building unrelated tasks on failure
        \\      --native-only              Refuse Tier 2/3 ephemeral Gradle bridge fallback
        \\      --ephemeral                Keep nothing between runs: no cache, no intermediates
        \\      --keep-deps                Keep only downloaded dependencies, discard task results
        \\      --persistent-cache         Keep task results in <project>/build/eldrag (the default)
        \\      --remote-cache <url>       Share action results over HTTP (also read from settings buildCache)
        \\      --remote-cache-push        Upload results to the remote cache, not just read them
        \\      --tests <pattern>          Run only matching test classes or methods (repeatable)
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

test "task results are kept unless --ephemeral is given" {
    const gpa = std.testing.allocator;
    var plain = try parseCliArgs(gpa, &.{ "eldrag", "assembleDebug" });
    defer plain.deinit(gpa);
    try std.testing.expectEqual(eldrag.ephemeral.StorageMode.persistent_cas, plain.storage_mode);
    var off = try parseCliArgs(gpa, &.{ "eldrag", "--ephemeral", "assembleDebug" });
    defer off.deinit(gpa);
    try std.testing.expectEqual(eldrag.ephemeral.StorageMode.ephemeral, off.storage_mode);
}

test "the dependency cache lives in the Eldrag home unless told otherwise" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    var cfg: CliConfig = .{};

    const Case = struct {
        fn check(c: *const CliConfig, e: *const std.process.Environ.Map, want: []const u8) !void {
            const got = try resolveCacheDir(std.testing.allocator, c, e);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(want, got);
        }
    };
    try Case.check(&cfg, &env, "/home/u/.eldrag/cache");
    try env.put("ELDRAG_HOME", "/opt/eh");
    try Case.check(&cfg, &env, "/opt/eh/cache");
    cfg.eldrag_home = "/flag-home";
    try Case.check(&cfg, &env, "/flag-home/cache");
    try env.put("ELDRAG_CACHE_DIR", "/env-cache");
    try Case.check(&cfg, &env, "/env-cache");
    cfg.cache_dir = "/flag-cache";
    try Case.check(&cfg, &env, "/flag-cache");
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

test "parseCliArgs parses Wave 5 flags and subcommands" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var cfg = try parseCliArgs(gpa, &.{ "eldrag", "-x", "test", "-m", "--refresh-dependencies", "--write-locks", "-I", "init.gradle", "build" });
    defer cfg.deinit(gpa);
    try testing.expectEqual(Command.build, cfg.command);
    try testing.expect(cfg.dry_run);
    try testing.expect(cfg.refresh_dependencies);
    try testing.expect(cfg.write_locks);
    try testing.expectEqual(@as(usize, 1), cfg.exclude_tasks.items.len);
    try testing.expectEqualStrings("test", cfg.exclude_tasks.items[0]);
    try testing.expectEqual(@as(usize, 1), cfg.init_scripts.items.len);

    var init_cfg = try parseCliArgs(gpa, &.{ "eldrag", "init", "--type", "android-app" });
    defer init_cfg.deinit(gpa);
    try testing.expectEqual(Command.init, init_cfg.command);
    try testing.expectEqualStrings("android-app", init_cfg.init_type);
}

test "findWorkspaceRootUpward locates root from nested subproject dir" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const settings_p = try fs_util.path.join(gpa, &.{ root, "settings.gradle.kts" });
    defer gpa.free(settings_p);
    try fs_util.writeFileAtomic(gpa, io, settings_p, "rootProject.name = \"multi\"\ninclude(\":app\")\n");
    const sub_dir = try fs_util.path.join(gpa, &.{ root, "app/src/main" });
    defer gpa.free(sub_dir);
    try fs_util.createDirPath(io, sub_dir);

    const found = (try findWorkspaceRootUpward(gpa, io, sub_dir)).?;
    defer gpa.free(found);
    try testing.expectEqualStrings(root, found);
}
