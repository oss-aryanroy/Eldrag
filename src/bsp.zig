//! Build Server Protocol (BSP) 2.1 JSON-RPC 2.0 server over Content-Length framed streams.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("fs_util.zig");
const diagnostics = @import("diagnostics.zig");
const cas_mod = @import("cache/cas.zig");
const fp = @import("cache/fingerprint.zig");
const model = @import("model/build_model.zig");
const manifest = @import("model/manifest.zig");
const iface = @import("toolchain/interface.zig");
const planner = @import("build_planner.zig");

pub const bsp_version = "2.1.0";
const max_frame_bytes: usize = 64 * 1024 * 1024;

pub const ServeOptions = struct {
    project_dir: []const u8,
    cache_dir: []const u8,
    eldrag_version: []const u8 = "0.1.0",
    local_m2_dir: ?[]const u8 = null,
    env_map: ?*const std.process.Environ.Map = null,
    cli_props: []const model.KeyValPair = &.{},
    offline: bool = false,
};

pub const ParsedDiagnostic = struct {
    file_path: []const u8,
    line: u32, // 0-indexed for BSP
    col: u32, // 0-indexed for BSP
    severity: u8, // 1=Error, 2=Warning
    message: []const u8,
};

/// Reads one Content-Length framed JSON-RPC message. Returns `null` on clean EOF before headers.
pub fn readMessage(gpa: Allocator, reader: *Io.Reader) !?[]u8 {
    var content_len: ?usize = null;
    var header_buf: std.ArrayList(u8) = .empty;
    defer header_buf.deinit(gpa);
    var saw_any_byte = false;

    while (true) {
        header_buf.clearRetainingCapacity();
        while (true) {
            const b = reader.takeByte() catch |err| switch (err) {
                error.EndOfStream => {
                    if (!saw_any_byte and header_buf.items.len == 0) return null;
                    return error.UnexpectedEndOfStream;
                },
                else => return err,
            };
            saw_any_byte = true;
            if (b == '\n') break;
            if (b != '\r') {
                if (header_buf.items.len >= 16 * 1024) return error.HeaderTooLong;
                try header_buf.append(gpa, b);
            }
        }
        if (header_buf.items.len == 0) break;
        if (std.mem.indexOfScalar(u8, header_buf.items, ':')) |colon| {
            const key = std.mem.trim(u8, header_buf.items[0..colon], " \t");
            const val = std.mem.trim(u8, header_buf.items[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(key, "content-length")) {
                const parsed = std.fmt.parseInt(usize, val, 10) catch return error.InvalidContentLength;
                if (parsed > max_frame_bytes) return error.MessageTooLarge;
                content_len = parsed;
            }
        }
    }

    const len = content_len orelse return error.MissingContentLength;
    const body = try gpa.alloc(u8, len);
    errdefer gpa.free(body);
    try reader.readSliceAll(body);
    return body;
}

pub fn writeMessage(writer: *Io.Writer, json_body: []const u8) !void {
    try writer.print("Content-Length: {d}\r\n\r\n{s}", .{ json_body.len, json_body });
    try writer.flush();
}

pub fn pathToFileUri(a: Allocator, abs_path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "file://");
    for (abs_path) |c| {
        switch (c) {
            ' ' => try out.appendSlice(a, "%20"),
            '#' => try out.appendSlice(a, "%23"),
            '?' => try out.appendSlice(a, "%3F"),
            '%' => try out.appendSlice(a, "%25"),
            else => try out.append(a, c),
        }
    }
    return out.items;
}

pub fn fileUriToPath(a: Allocator, uri: []const u8) ![]const u8 {
    const rest = if (std.mem.startsWith(u8, uri, "file://")) uri["file://".len..] else uri;
    const end = std.mem.indexOfScalar(u8, rest, '?') orelse rest.len;
    const raw = rest[0..end];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |byte| {
                try out.append(a, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(a, raw[i]);
        i += 1;
    }
    return out.items;
}

/// Writes `<ws_root_dir>/.bsp/eldrag.json` conforming to the BSP 2.1 Connection Details schema.
pub fn writeConnectionFile(
    gpa: Allocator,
    io: Io,
    ws_root_dir: []const u8,
    eldrag_exe_path: []const u8,
    version: []const u8,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Details = struct {
        name: []const u8,
        version: []const u8,
        bspVersion: []const u8,
        languages: []const []const u8,
        argv: []const []const u8,
    };
    const payload: Details = .{
        .name = "Eldrag",
        .version = version,
        .bspVersion = bsp_version,
        .languages = &.{ "java", "kotlin", "groovy" },
        .argv = &.{ eldrag_exe_path, "bsp", "-p", ws_root_dir },
    };
    const json = try std.json.Stringify.valueAlloc(a, payload, .{ .whitespace = .indent_2 });
    const out_path = try fs_util.path.join(gpa, &.{ ws_root_dir, ".bsp", "eldrag.json" });
    errdefer gpa.free(out_path);
    try fs_util.writeFileAtomic(gpa, io, out_path, json);
    return out_path;
}

/// Parses `javac` (`<path>:<line>: error: <msg>`) and `kotlinc` (`e: file://<path>:<line>:<col> <msg>`)
/// error/warning lines into 0-indexed BSP diagnostics.
pub fn parseCompilerDiagnostics(a: Allocator, output: []const u8) ![]const ParsedDiagnostic {
    var out: std.ArrayList(ParsedDiagnostic) = .empty;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, "\r");
        if (line.len == 0) continue;

        // kotlinc format: "e: file:///path/File.kt:12:5 message" or "w: file://..."
        if ((std.mem.startsWith(u8, line, "e: ") or std.mem.startsWith(u8, line, "w: ")) and
            std.mem.startsWith(u8, line[3..], "file://"))
        {
            const sev: u8 = if (line[0] == 'e') 1 else 2;
            const body = line[3..];
            const sp = std.mem.indexOfScalar(u8, body, ' ') orelse continue;
            const loc = body[0..sp];
            const msg = std.mem.trim(u8, body[sp + 1 ..], " ");
            const c2 = std.mem.lastIndexOfScalar(u8, loc, ':') orelse continue;
            const c1 = std.mem.lastIndexOfScalar(u8, loc[0..c2], ':') orelse continue;
            const line_num = std.fmt.parseInt(u32, loc[c1 + 1 .. c2], 10) catch continue;
            const col_num = std.fmt.parseInt(u32, loc[c2 + 1 ..], 10) catch 1;
            const fp_str = try fileUriToPath(a, loc[0..c1]);
            try out.append(a, .{
                .file_path = fp_str,
                .line = if (line_num > 0) line_num - 1 else 0,
                .col = if (col_num > 0) col_num - 1 else 0,
                .severity = sev,
                .message = try a.dupe(u8, msg),
            });
            continue;
        }

        // javac format: "/path/File.java:12: error: message"
        for ([_]struct { tag: []const u8, sev: u8 }{
            .{ .tag = ": error: ", .sev = 1 },
            .{ .tag = ": warning: ", .sev = 2 },
        }) |marker| {
            const idx = std.mem.indexOf(u8, line, marker.tag) orelse continue;
            const prefix = line[0..idx];
            const colon = std.mem.lastIndexOfScalar(u8, prefix, ':') orelse continue;
            const line_num = std.fmt.parseInt(u32, prefix[colon + 1 ..], 10) catch continue;
            const fp_str = try a.dupe(u8, prefix[0..colon]);
            const msg = try a.dupe(u8, line[idx + marker.tag.len ..]);
            try out.append(a, .{
                .file_path = fp_str,
                .line = if (line_num > 0) line_num - 1 else 0,
                .col = 0,
                .severity = marker.sev,
                .message = msg,
            });
            break;
        }
    }
    return out.items;
}

const TargetEntry = struct {
    uri: []const u8,
    proj_idx: usize,
    is_test: bool,
};

const Server = struct {
    gpa: Allocator,
    io: Io,
    opts: ServeOptions,
    cas: cas_mod.CacheStore,
    app_cas: cas_mod.CacheStore,
    stat_cache: fp.StatCache,
    toolchains: iface.ToolchainRegistry,
    diags: diagnostics.DiagnosticBag,
    ws: model.WorkspaceConfig,
    plan: planner.BuildPlan,
    target_arena: std.heap.ArenaAllocator,
    targets: []TargetEntry = &.{},
    initialized: bool = false,
    shutdown_requested: bool = false,

    fn create(gpa: Allocator, io: Io, opts: ServeOptions) !*Server {
        var cas = try cas_mod.CacheStore.init(gpa, io, opts.cache_dir, null);
        errdefer cas.deinit();

        var diags = diagnostics.DiagnosticBag.init(gpa);
        errdefer diags.deinit();

        var ws = try manifest.loadWorkspaceWithProps(gpa, io, opts.project_dir, &diags, opts.env_map, opts.cli_props);
        errdefer ws.deinit();

        const app_dir = try planner.appDir(gpa, ws.root_dir);
        defer gpa.free(app_dir);
        const app_cache_dir = try fs_util.path.join(gpa, &.{ app_dir, "cache" });
        defer gpa.free(app_cache_dir);
        var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, null);
        errdefer app_cas.deinit();

        const stat_path = try fs_util.path.join(gpa, &.{ app_dir, "stat-cache.json" });
        defer gpa.free(stat_path);
        var stat_cache = try fp.StatCache.load(gpa, io, stat_path);
        errdefer stat_cache.deinit();

        var toolchains = try iface.ToolchainRegistry.discoverJava(gpa, io, opts.env_map, null, &cas);
        errdefer toolchains.deinit();

        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .opts = opts,
            .cas = cas,
            .app_cas = app_cas,
            .stat_cache = stat_cache,
            .toolchains = toolchains,
            .diags = diags,
            .ws = ws,
            .plan = undefined,
            .target_arena = std.heap.ArenaAllocator.init(gpa),
        };
        errdefer self.target_arena.deinit();

        self.plan = try planner.BuildPlan.create(
            gpa,
            io,
            &self.ws,
            &self.cas,
            &self.app_cas,
            &self.stat_cache,
            &self.toolchains,
            null,
            &self.diags,
            .{
                .offline = opts.offline,
                .local_m2_dir = opts.local_m2_dir,
            },
        );
        errdefer self.plan.deinit();

        try self.rebuildTargets();
        return self;
    }

    fn destroy(self: *Server) void {
        const gpa = self.gpa;
        self.plan.deinit();
        self.target_arena.deinit();
        self.ws.deinit();
        self.diags.deinit();
        self.toolchains.deinit();
        self.stat_cache.save() catch {};
        self.stat_cache.deinit();
        self.app_cas.deinit();
        self.cas.deinit();
        gpa.destroy(self);
    }

    fn reload(self: *Server) !void {
        var new_diags = diagnostics.DiagnosticBag.init(self.gpa);
        errdefer new_diags.deinit();
        var new_ws = try manifest.loadWorkspaceWithProps(self.gpa, self.io, self.opts.project_dir, &new_diags, self.opts.env_map, self.opts.cli_props);
        errdefer new_ws.deinit();

        self.plan.deinit();
        self.ws.deinit();
        self.diags.deinit();
        self.diags = new_diags;
        self.ws = new_ws;
        self.plan = try planner.BuildPlan.create(
            self.gpa,
            self.io,
            &self.ws,
            &self.cas,
            &self.app_cas,
            &self.stat_cache,
            &self.toolchains,
            null,
            &self.diags,
            .{
                .offline = self.opts.offline,
                .local_m2_dir = self.opts.local_m2_dir,
            },
        );
        try self.rebuildTargets();
    }

    fn rebuildTargets(self: *Server) !void {
        _ = self.target_arena.reset(.retain_capacity);
        const a = self.target_arena.allocator();
        var list: std.ArrayList(TargetEntry) = .empty;
        for (self.ws.projects.items, 0..) |proj, idx| {
            const base_uri = try pathToFileUri(a, proj.dir);
            try list.append(a, .{
                .uri = try std.fmt.allocPrint(a, "{s}?id={s}", .{ base_uri, proj.path }),
                .proj_idx = idx,
                .is_test = false,
            });
            try list.append(a, .{
                .uri = try std.fmt.allocPrint(a, "{s}?id={s}:test", .{ base_uri, proj.path }),
                .proj_idx = idx,
                .is_test = true,
            });
        }
        self.targets = list.items;
    }

    fn findTarget(self: *const Server, uri: []const u8) ?TargetEntry {
        for (self.targets) |t| {
            if (std.mem.eql(u8, t.uri, uri)) return t;
        }
        return null;
    }

    fn mainTargetUri(self: *const Server, a: Allocator, proj_idx: usize) ![]const u8 {
        const proj = &self.ws.projects.items[proj_idx];
        const base = try pathToFileUri(a, proj.dir);
        return std.fmt.allocPrint(a, "{s}?id={s}", .{ base, proj.path });
    }

    fn ensureDepsResolved(self: *Server, proj_idx: usize) void {
        const st = &self.plan.project_states[proj_idx];
        if (st.deps_resolved) return;
        const proj = &self.ws.projects.items[proj_idx];
        const q = planner.qualifyTaskName(self.gpa, proj.path, "resolveDeps") catch return;
        defer self.gpa.free(q);
        var sum = self.plan.execute(&.{q}, .{}, null) catch return;
        sum.deinit();
    }

    fn handleMessage(self: *Server, writer: *Io.Writer, raw: []const u8) !bool {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
            try sendError(a, writer, null, -32700, "Parse error");
            return true;
        };
        if (parsed.value != .object) {
            try sendError(a, writer, null, -32600, "Invalid Request");
            return true;
        }
        const obj = parsed.value.object;
        const id_val = obj.get("id");
        const method_val = obj.get("method") orelse {
            if (id_val != null) try sendError(a, writer, id_val, -32600, "Missing method");
            return true;
        };
        if (method_val != .string) {
            if (id_val != null) try sendError(a, writer, id_val, -32600, "Invalid method");
            return true;
        }
        const method = method_val.string;
        const params = if (obj.get("params")) |pv| (if (pv == .object) pv.object else null) else null;

        if (std.mem.eql(u8, method, "build/initialize")) {
            self.initialized = true;
            const res = try std.fmt.allocPrint(a,
                \\{{"displayName":"Eldrag","version":"{s}","bspVersion":"{s}","capabilities":{{"compileProvider":{{"languageIds":["java","kotlin","groovy"]}},"testProvider":{{"languageIds":["java","kotlin","groovy"]}},"runProvider":{{"languageIds":["java","kotlin","groovy"]}},"dependencySourcesProvider":true,"dependencyModulesProvider":true,"inverseSourcesProvider":true,"resourcesProvider":true,"jvmRunEnvironmentProvider":true,"jvmTestEnvironmentProvider":true,"canReload":true}}}}
            , .{ self.opts.eldrag_version, bsp_version });
            try sendResultRaw(a, writer, id_val, res);
            return true;
        }
        if (std.mem.eql(u8, method, "build/initialized")) return true;
        if (std.mem.eql(u8, method, "build/shutdown")) {
            self.shutdown_requested = true;
            try sendResultRaw(a, writer, id_val, "null");
            return true;
        }
        if (std.mem.eql(u8, method, "build/exit")) return false;
        if (std.mem.eql(u8, method, "workspace/reload")) {
            try self.reload();
            try sendBuildTargetDidChange(a, writer, self.targets);
            try sendResultRaw(a, writer, id_val, "null");
            return true;
        }
        if (std.mem.eql(u8, method, "workspace/buildTargets")) {
            try self.handleBuildTargets(a, writer, id_val);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/sources")) {
            try self.handleSources(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/resources")) {
            try self.handleResources(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/inverseSources")) {
            try self.handleInverseSources(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/dependencySources")) {
            try self.handleDependencySources(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/dependencyModules")) {
            try self.handleDependencyModules(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/javacOptions")) {
            try self.handleJavacOptions(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/jvmCompileClasspath")) {
            try self.handleJvmCompileClasspath(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/jvmRunEnvironment")) {
            try self.handleJvmEnv(a, writer, id_val, params, false);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/jvmTestEnvironment")) {
            try self.handleJvmEnv(a, writer, id_val, params, true);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/compile")) {
            try self.handleCompile(a, writer, id_val, params);
            return true;
        }
        if (std.mem.eql(u8, method, "buildTarget/test")) {
            try self.handleTest(a, writer, id_val, params);
            return true;
        }

        if (id_val != null) {
            try sendError(a, writer, id_val, -32601, "Method not found");
        }
        return true;
    }

    fn handleBuildTargets(self: *const Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value) !void {
        const TargetData = struct {
            javaHome: ?[]const u8 = null,
            javaVersion: ?[]const u8 = null,
            namespace: ?[]const u8 = null,
            applicationId: ?[]const u8 = null,
            compileSdk: ?[]const u8 = null,
            minSdk: ?[]const u8 = null,
            targetSdk: ?[]const u8 = null,
        };
        const IdObj = struct { uri: []const u8 };
        const Caps = struct {
            canCompile: bool = true,
            canTest: bool = false,
            canRun: bool = false,
        };
        const TargetObj = struct {
            id: IdObj,
            displayName: []const u8,
            baseDirectory: []const u8,
            tags: []const []const u8,
            languageIds: []const []const u8,
            dependencies: []const IdObj,
            capabilities: Caps,
            dataKind: []const u8 = "jvm",
            data: TargetData,
        };

        var items: std.ArrayList(TargetObj) = .empty;
        const java_home = fs_util.path.dirname(fs_util.path.dirname(self.toolchains.java.java_path) orelse "") orelse "";

        for (self.targets) |t| {
            const proj = &self.ws.projects.items[t.proj_idx];
            var langs: std.ArrayList([]const u8) = .empty;
            try langs.append(a, "java");
            if (proj.hasKotlin()) try langs.append(a, "kotlin");
            if (proj.hasPlugin(.groovy)) try langs.append(a, "groovy");

            var deps: std.ArrayList(IdObj) = .empty;
            if (t.is_test) {
                try deps.append(a, .{ .uri = try self.mainTargetUri(a, t.proj_idx) });
            }
            for (proj.dependencies.items) |d| {
                if (d.target != .project) continue;
                if (!t.is_test and d.scope.isTest()) continue;
                if (self.ws.findProjectIndex(d.target.project)) |uidx| {
                    try deps.append(a, .{ .uri = try self.mainTargetUri(a, uidx) });
                }
            }

            const tags: []const []const u8 = if (t.is_test)
                &.{"test"}
            else if (proj.hasApplication())
                &.{"application"}
            else
                &.{"library"};

            const is_android = proj.isAndroid();
            try items.append(a, .{
                .id = .{ .uri = t.uri },
                .displayName = if (t.is_test) try std.fmt.allocPrint(a, "{s} (test)", .{proj.path}) else proj.path,
                .baseDirectory = try pathToFileUri(a, proj.dir),
                .tags = tags,
                .languageIds = langs.items,
                .dependencies = deps.items,
                .capabilities = .{
                    .canCompile = true,
                    .canTest = t.is_test,
                    .canRun = !t.is_test and proj.hasApplication(),
                },
                .dataKind = if (is_android) "android" else "jvm",
                .data = .{
                    .javaHome = try pathToFileUri(a, java_home),
                    .javaVersion = self.toolchains.java.version,
                    .namespace = if (is_android) proj.android.namespace else null,
                    .applicationId = if (is_android) proj.android.application_id else null,
                    .compileSdk = if (is_android) proj.android.compile_sdk else null,
                    .minSdk = if (is_android) proj.android.min_sdk else null,
                    .targetSdk = if (is_android) proj.android.target_sdk else null,
                },
            });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .targets = items.items }, .{ .emit_null_optional_fields = false });
        try sendResultRaw(a, writer, id_val, json);
    }

    fn collectTargetUris(self: *const Server, a: Allocator, params: ?std.json.ObjectMap) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (params) |p| {
            if (p.get("targets")) |tv| {
                if (tv == .array) {
                    for (tv.array.items) |it| {
                        if (it == .object) {
                            if (it.object.get("uri")) |uv| {
                                if (uv == .string) try out.append(a, uv.string);
                            }
                        }
                    }
                    return out.items;
                }
            }
        }
        for (self.targets) |t| try out.append(a, t.uri);
        return out.items;
    }

    fn handleSources(self: *const Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const SrcItem = struct { uri: []const u8, kind: u8 = 2, generated: bool = false };
        const IdObj = struct { uri: []const u8 };
        const Item = struct { target: IdObj, sources: []const SrcItem };

        var items: std.ArrayList(Item) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            const proj = &self.ws.projects.items[t.proj_idx];
            const set = if (t.is_test) "test" else "main";
            var srcs: std.ArrayList(SrcItem) = .empty;
            for ([_][]const u8{ "java", "kotlin", "groovy" }) |lang| {
                const dir = try fs_util.path.join(a, &.{ proj.dir, "src", set, lang });
                if (fs_util.dirExists(self.io, dir)) {
                    try srcs.append(a, .{ .uri = try pathToFileUri(a, dir) });
                }
            }
            if (!t.is_test) {
                const gen_dir = try fs_util.path.join(a, &.{ proj.dir, "build", "generated" });
                if (fs_util.dirExists(self.io, gen_dir)) {
                    try srcs.append(a, .{ .uri = try pathToFileUri(a, gen_dir), .generated = true });
                }
            }
            try items.append(a, .{ .target = .{ .uri = t.uri }, .sources = srcs.items });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .items = items.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleResources(self: *const Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const IdObj = struct { uri: []const u8 };
        const Item = struct { target: IdObj, resources: []const []const u8 };

        var items: std.ArrayList(Item) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            const proj = &self.ws.projects.items[t.proj_idx];
            const set = if (t.is_test) "test" else "main";
            var res: std.ArrayList([]const u8) = .empty;
            const dir = try fs_util.path.join(a, &.{ proj.dir, "src", set, "resources" });
            if (fs_util.dirExists(self.io, dir)) try res.append(a, try pathToFileUri(a, dir));
            const android_res = try fs_util.path.join(a, &.{ proj.dir, "src", set, "res" });
            if (fs_util.dirExists(self.io, android_res)) try res.append(a, try pathToFileUri(a, android_res));
            try items.append(a, .{ .target = .{ .uri = t.uri }, .resources = res.items });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .items = items.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleInverseSources(self: *const Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const IdObj = struct { uri: []const u8 };
        var matches: std.ArrayList(IdObj) = .empty;
        const doc_uri = blk: {
            const p = params orelse break :blk null;
            const td = p.get("textDocument") orelse break :blk null;
            if (td != .object) break :blk null;
            const uv = td.object.get("uri") orelse break :blk null;
            break :blk if (uv == .string) uv.string else null;
        };
        if (doc_uri) |du| {
            const doc_path = try fileUriToPath(a, du);
            for (self.targets) |t| {
                const proj = &self.ws.projects.items[t.proj_idx];
                const set = if (t.is_test) "test" else "main";
                for ([_][]const u8{ "java", "kotlin", "groovy" }) |lang| {
                    const root = try fs_util.path.join(a, &.{ proj.dir, "src", set, lang });
                    if (std.mem.startsWith(u8, doc_path, root)) {
                        try matches.append(a, .{ .uri = t.uri });
                        break;
                    }
                }
            }
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .targets = matches.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn compileClasspathUris(self: *Server, a: Allocator, t: TargetEntry) ![]const []const u8 {
        self.ensureDepsResolved(t.proj_idx);
        const proj = &self.ws.projects.items[t.proj_idx];
        const st = &self.plan.project_states[t.proj_idx];
        var out: std.ArrayList([]const u8) = .empty;
        if (t.is_test) {
            for ([_][]const u8{ "kotlin", "java" }) |lang| {
                const dir = try fs_util.path.join(a, &.{ st.build_dir, "classes", lang, "main" });
                try out.append(a, try pathToFileUri(a, dir));
            }
        }
        for (proj.dependencies.items) |d| {
            if (d.target != .project) continue;
            if (!t.is_test and !d.scope.isMainCompile()) continue;
            if (t.is_test and !d.scope.isTestCompile()) continue;
            if (self.ws.findProjectIndex(d.target.project)) |uidx| {
                try out.append(a, try pathToFileUri(a, self.plan.project_states[uidx].jar_path));
            }
        }
        const bucket = if (t.is_test)
            (if (st.test_compile_deps) |*r| r else if (st.main_compile_deps) |*r| r else null)
        else
            (if (st.main_compile_deps) |*r| r else null);
        if (bucket) |res| {
            for (res.artifacts) |art| try out.append(a, try pathToFileUri(a, art.jar_path));
        }
        if (proj.hasKotlin()) {
            if (self.toolchains.kotlin.stdlib_jar) |sj| try out.append(a, try pathToFileUri(a, sj));
        }
        return out.items;
    }

    fn handleDependencySources(self: *Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const IdObj = struct { uri: []const u8 };
        const Item = struct { target: IdObj, sources: []const []const u8 };
        var items: std.ArrayList(Item) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            self.ensureDepsResolved(t.proj_idx);
            const st = &self.plan.project_states[t.proj_idx];
            var srcs: std.ArrayList([]const u8) = .empty;
            const bucket = if (t.is_test)
                (if (st.test_compile_deps) |*r| r else if (st.main_compile_deps) |*r| r else null)
            else
                (if (st.main_compile_deps) |*r| r else null);
            if (bucket) |res| {
                for (res.artifacts) |art| {
                    if (std.mem.endsWith(u8, art.jar_path, ".jar")) {
                        const sib = try std.fmt.allocPrint(a, "{s}-sources.jar", .{art.jar_path[0 .. art.jar_path.len - 4]});
                        if (fs_util.fileExists(self.io, sib)) {
                            try srcs.append(a, try pathToFileUri(a, sib));
                        } else {
                            try srcs.append(a, try pathToFileUri(a, art.jar_path));
                        }
                    }
                }
            }
            try items.append(a, .{ .target = .{ .uri = t.uri }, .sources = srcs.items });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .items = items.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleDependencyModules(self: *Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const Art = struct { uri: []const u8 };
        const MavenData = struct { organization: []const u8, name: []const u8, version: []const u8, artifacts: []const Art };
        const Mod = struct { name: []const u8, version: []const u8, dataKind: []const u8 = "maven", data: MavenData };
        const IdObj = struct { uri: []const u8 };
        const Item = struct { target: IdObj, modules: []const Mod };

        var items: std.ArrayList(Item) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            self.ensureDepsResolved(t.proj_idx);
            const st = &self.plan.project_states[t.proj_idx];
            var mods: std.ArrayList(Mod) = .empty;
            const bucket = if (t.is_test)
                (if (st.test_runtime_deps) |*r| r else if (st.main_runtime_deps) |*r| r else if (st.main_compile_deps) |*r| r else null)
            else
                (if (st.main_compile_deps) |*r| r else null);
            if (bucket) |res| {
                for (res.artifacts) |art| {
                    const arts = try a.dupe(Art, &.{.{ .uri = try pathToFileUri(a, art.jar_path) }});
                    try mods.append(a, .{
                        .name = art.coord.artifact,
                        .version = art.coord.version,
                        .data = .{
                            .organization = art.coord.group,
                            .name = art.coord.artifact,
                            .version = art.coord.version,
                            .artifacts = arts,
                        },
                    });
                }
            }
            try items.append(a, .{ .target = .{ .uri = t.uri }, .modules = mods.items });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .items = items.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleJavacOptions(self: *Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const IdObj = struct { uri: []const u8 };
        const Item = struct {
            target: IdObj,
            options: []const []const u8,
            classpath: []const []const u8,
            classDirectory: []const u8,
        };
        var items: std.ArrayList(Item) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            const proj = &self.ws.projects.items[t.proj_idx];
            const st = &self.plan.project_states[t.proj_idx];
            var opts: std.ArrayList([]const u8) = .empty;
            if (proj.java.release) |r| {
                try opts.append(a, "--release");
                try opts.append(a, try std.fmt.allocPrint(a, "{d}", .{r}));
            } else {
                if (proj.java.source_compat) |sc| try opts.appendSlice(a, &.{ "-source", sc });
                if (proj.java.target_compat) |tc| try opts.appendSlice(a, &.{ "-target", tc });
            }
            const cls_dir = try fs_util.path.join(a, &.{ st.build_dir, "classes", "java", if (t.is_test) "test" else "main" });
            try items.append(a, .{
                .target = .{ .uri = t.uri },
                .options = opts.items,
                .classpath = try self.compileClasspathUris(a, t),
                .classDirectory = try pathToFileUri(a, cls_dir),
            });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .items = items.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleJvmCompileClasspath(self: *Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const IdObj = struct { uri: []const u8 };
        const Item = struct { target: IdObj, classpath: []const []const u8 };
        var items: std.ArrayList(Item) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            try items.append(a, .{
                .target = .{ .uri = t.uri },
                .classpath = try self.compileClasspathUris(a, t),
            });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .items = items.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleJvmEnv(self: *Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap, is_test_env: bool) !void {
        const IdObj = struct { uri: []const u8 };
        const MainClass = struct { class: []const u8, arguments: []const []const u8 = &.{} };
        const Item = struct {
            target: IdObj,
            classpath: []const []const u8,
            jvmOptions: []const []const u8,
            workingDirectory: []const u8,
            environmentVariables: std.json.Value,
            mainClasses: []const MainClass,
        };
        var items: std.ArrayList(Item) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            const proj = &self.ws.projects.items[t.proj_idx];
            var env_obj: std.json.ObjectMap = .empty;
            if (is_test_env) {
                for (proj.java.test_environment) |kv| try env_obj.put(a, kv.key, .{ .string = kv.val });
            }
            const main_classes: []const MainClass = if (!is_test_env and proj.java.main_class != null)
                try a.dupe(MainClass, &.{.{ .class = proj.java.main_class.? }})
            else
                &.{};
            try items.append(a, .{
                .target = .{ .uri = t.uri },
                .classpath = try self.compileClasspathUris(a, t),
                .jvmOptions = if (is_test_env) proj.java.test_jvm_args else proj.java.default_jvm_args,
                .workingDirectory = try pathToFileUri(a, proj.dir),
                .environmentVariables = .{ .object = env_obj },
                .mainClasses = main_classes,
            });
        }
        const json = try std.json.Stringify.valueAlloc(a, .{ .items = items.items }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleCompile(self: *Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const origin_id = if (params) |p| (if (p.get("originId")) |ov| (if (ov == .string) ov.string else null) else null) else null;
        var selectors: std.ArrayList([]const u8) = .empty;
        var first_target_uri: ?[]const u8 = null;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            if (first_target_uri == null) first_target_uri = t.uri;
            const proj = &self.ws.projects.items[t.proj_idx];
            if (t.is_test) {
                try selectors.append(a, try planner.qualifyTaskName(a, proj.path, "compileTestKotlin"));
                try selectors.append(a, try planner.qualifyTaskName(a, proj.path, "compileTestJava"));
            } else {
                try selectors.append(a, try planner.qualifyTaskName(a, proj.path, "classes"));
            }
        }
        if (selectors.items.len == 0) {
            const json = try std.json.Stringify.valueAlloc(a, .{ .originId = origin_id, .statusCode = @as(u8, 1) }, .{});
            try sendResultRaw(a, writer, id_val, json);
            return;
        }
        var sum = try self.plan.execute(selectors.items, .{}, null);
        defer sum.deinit();

        if (!sum.success) {
            for (sum.errors) |err| {
                const parsed_diags = try parseCompilerDiagnostics(a, err.message);
                for (parsed_diags) |pd| {
                    const Pos = struct { line: u32, character: u32 };
                    const Range = struct { start: Pos, end: Pos };
                    const Diag = struct { range: Range, severity: u8, message: []const u8, source: []const u8 = "eldrag" };
                    const note = try std.json.Stringify.valueAlloc(a, .{
                        .jsonrpc = "2.0",
                        .method = "build/publishDiagnostics",
                        .params = .{
                            .textDocument = .{ .uri = try pathToFileUri(a, pd.file_path) },
                            .buildTarget = .{ .uri = first_target_uri orelse "" },
                            .originId = origin_id,
                            .diagnostics = &[_]Diag{.{
                                .range = .{
                                    .start = .{ .line = pd.line, .character = pd.col },
                                    .end = .{ .line = pd.line, .character = pd.col },
                                },
                                .severity = pd.severity,
                                .message = pd.message,
                            }},
                            .reset = false,
                        },
                    }, .{});
                    try writeMessage(writer, note);
                }
            }
        }

        const status: u8 = if (sum.success) 1 else 2;
        const json = try std.json.Stringify.valueAlloc(a, .{ .originId = origin_id, .statusCode = status }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }

    fn handleTest(self: *Server, a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const origin_id = if (params) |p| (if (p.get("originId")) |ov| (if (ov == .string) ov.string else null) else null) else null;
        var selectors: std.ArrayList([]const u8) = .empty;
        for (try self.collectTargetUris(a, params)) |uri| {
            const t = self.findTarget(uri) orelse continue;
            const proj = &self.ws.projects.items[t.proj_idx];
            try selectors.append(a, try planner.qualifyTaskName(a, proj.path, "test"));
        }
        if (selectors.items.len == 0) {
            const json = try std.json.Stringify.valueAlloc(a, .{ .originId = origin_id, .statusCode = @as(u8, 1) }, .{});
            try sendResultRaw(a, writer, id_val, json);
            return;
        }
        var sum = try self.plan.execute(selectors.items, .{}, null);
        defer sum.deinit();
        const status: u8 = if (sum.success) 1 else 2;
        const json = try std.json.Stringify.valueAlloc(a, .{ .originId = origin_id, .statusCode = status }, .{});
        try sendResultRaw(a, writer, id_val, json);
    }
};

fn sendBuildTargetDidChange(a: Allocator, writer: *Io.Writer, targets: []const TargetEntry) !void {
    const IdObj = struct { uri: []const u8 };
    const ChangeObj = struct { target: IdObj, kind: u8 = 2 };
    var changes: std.ArrayList(ChangeObj) = .empty;
    for (targets) |t| try changes.append(a, .{ .target = .{ .uri = t.uri } });
    const params_json = try std.json.Stringify.valueAlloc(a, .{ .changes = changes.items }, .{});
    const msg = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":\"buildTarget/didChange\",\"params\":{s}}}", .{params_json});
    try writeMessage(writer, msg);
}

fn sendResultRaw(a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, result_json: []const u8) !void {
    const id_json = if (id_val) |iv| try std.json.Stringify.valueAlloc(a, iv, .{}) else "null";
    const msg = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_json, result_json });
    try writeMessage(writer, msg);
}

fn sendError(a: Allocator, writer: *Io.Writer, id_val: ?std.json.Value, code: i32, message: []const u8) !void {
    const id_json = if (id_val) |iv| try std.json.Stringify.valueAlloc(a, iv, .{}) else "null";
    const msg_json = try std.json.Stringify.valueAlloc(a, message, .{});
    const msg = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}", .{ id_json, code, msg_json });
    try writeMessage(writer, msg);
}

/// Runs the BSP 2.1 JSON-RPC loop on `reader`/`writer`. Returns 0 only after `build/shutdown` + `build/exit`.
pub fn serve(gpa: Allocator, io: Io, reader: *Io.Reader, writer: *Io.Writer, opts: ServeOptions) !u8 {
    const server = try Server.create(gpa, io, opts);
    defer server.destroy();

    while (true) {
        const msg = (try readMessage(gpa, reader)) orelse break;
        defer gpa.free(msg);
        if (!try server.handleMessage(writer, msg)) break;
    }
    return if (server.shutdown_requested) 0 else 1;
}

test "BSP framing, URI encoding, and compiler diagnostic parsing" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Framing round-trip with multi-message stream and lowercase content-length
    var stream_buf: Io.Writer.Allocating = .init(gpa);
    defer stream_buf.deinit();
    try writeMessage(&stream_buf.writer, "{\"a\":1}");
    try stream_buf.writer.writeAll("content-length: 7\r\n\r\n{\"b\":2}");
    var r = Io.Reader.fixed(stream_buf.written());
    const m1 = (try readMessage(gpa, &r)).?;
    defer gpa.free(m1);
    try testing.expectEqualStrings("{\"a\":1}", m1);
    const m2 = (try readMessage(gpa, &r)).?;
    defer gpa.free(m2);
    try testing.expectEqualStrings("{\"b\":2}", m2);
    try testing.expect((try readMessage(gpa, &r)) == null);

    // URI encoding/decoding
    const uri = try pathToFileUri(a, "/tmp/my project/src#1");
    try testing.expectEqualStrings("file:///tmp/my%20project/src%231", uri);
    try testing.expectEqualStrings("/tmp/my project/src#1", try fileUriToPath(a, uri));

    // Diagnostic parser
    const ds = try parseCompilerDiagnostics(a,
        \\/tmp/App.java:14: error: cannot find symbol
        \\e: file:///tmp/Main.kt:7:3 Unresolved reference: foo
    );
    try testing.expectEqual(@as(usize, 2), ds.len);
    try testing.expectEqualStrings("/tmp/App.java", ds[0].file_path);
    try testing.expectEqual(@as(u32, 13), ds[0].line);
    try testing.expectEqual(@as(u8, 1), ds[0].severity);
    try testing.expectEqualStrings("/tmp/Main.kt", ds[1].file_path);
    try testing.expectEqual(@as(u32, 6), ds[1].line);
    try testing.expectEqual(@as(u32, 2), ds[1].col);
}

test "BSP writeConnectionFile and full end-to-end protocol session on multi-module Java workspace" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"bsp-demo\"\ninclude(\":core\", \":app\")\n" },
        .{ "core/build.gradle.kts", "plugins { `java-library` }\n" },
        .{ "core/src/main/java/demo/Core.java", "package demo; public class Core { public static int v() { return 7; } }\n" },
        .{ "app/build.gradle.kts", "plugins { application }\ndependencies { implementation(project(\":core\")) }\napplication { mainClass.set(\"demo.App\") }\n" },
        .{ "app/src/main/java/demo/App.java", "package demo; public class App { public static void main(String[] a) { System.out.println(Core.v()); } }\n" },
        .{ "app/src/test/java/demo/AppTest.java", "package demo; public class AppTest { public static void main(String[] a) { assert Core.v() == 7; } }\n" },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    const conn_p = try writeConnectionFile(gpa, io, base, "/usr/local/bin/eldrag", "0.1.0");
    defer gpa.free(conn_p);
    const conn_raw = try fs_util.readFileAlloc(gpa, io, conn_p, 8192);
    defer gpa.free(conn_raw);
    try testing.expect(std.mem.indexOf(u8, conn_raw, "\"bspVersion\": \"2.1.0\"") != null);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const core_uri = try std.fmt.allocPrint(a, "{s}?id=:core", .{try pathToFileUri(a, try fs_util.path.join(a, &.{ base, "core" }))});
    const app_uri = try std.fmt.allocPrint(a, "{s}?id=:app", .{try pathToFileUri(a, try fs_util.path.join(a, &.{ base, "app" }))});
    const app_file_uri = try pathToFileUri(a, try fs_util.path.join(a, &.{ base, "app/src/main/java/demo/App.java" }));

    var req_buf: Io.Writer.Allocating = .init(gpa);
    defer req_buf.deinit();
    const reqs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"build/initialize\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"build/initialized\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"workspace/buildTargets\"}",
        try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"buildTarget/sources\",\"params\":{{\"targets\":[{{\"uri\":\"{s}\"}}]}}}}", .{app_uri}),
        try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"buildTarget/inverseSources\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}}}}}", .{app_file_uri}),
        try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"buildTarget/javacOptions\",\"params\":{{\"targets\":[{{\"uri\":\"{s}\"}}]}}}}", .{core_uri}),
        try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"buildTarget/compile\",\"params\":{{\"targets\":[{{\"uri\":\"{s}\"}}]}}}}", .{app_uri}),
        try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"buildTarget/test\",\"params\":{{\"targets\":[{{\"uri\":\"{s}\"}}]}}}}", .{app_uri}),
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"workspace/reload\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"build/shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"build/exit\"}",
    };
    for (reqs) |q| try writeMessage(&req_buf.writer, q);

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    var resp_buf: Io.Writer.Allocating = .init(gpa);
    defer resp_buf.deinit();
    var reader = Io.Reader.fixed(req_buf.written());

    const rc = try serve(gpa, io, &reader, &resp_buf.writer, .{
        .project_dir = base,
        .cache_dir = cache_dir,
        .offline = true,
    });
    try testing.expectEqual(@as(u8, 0), rc);

    const resp = resp_buf.written();
    try testing.expect(std.mem.indexOf(u8, resp, "\"bspVersion\":\"2.1.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"displayName\":\":app\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"buildTarget/didChange\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"statusCode\":1") != null);
    try testing.expect(fs_util.fileExists(io, try fs_util.path.join(a, &.{ base, "app/build/classes/java/main/demo/App.class" })));
}
