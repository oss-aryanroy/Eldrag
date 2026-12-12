const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const diagnostics = @import("../diagnostics.zig");
const model = @import("build_model.zig");
const version_catalog = @import("version_catalog.zig");
const gradle_parser = @import("gradle_parser.zig");
const signing = @import("../android/signing.zig");

const JsonCustomTask = struct {
    name: []const u8,
    depends_on: []const []const u8 = &.{},
    argv: []const []const u8 = &.{},
    inputs: []const []const u8 = &.{},
    outputs: []const []const u8 = &.{},
};

const JsonDep = struct {
    scope: []const u8 = "implementation",
    coord: ?[]const u8 = null,
    project: ?[]const u8 = null,
};

const JsonModule = struct {
    name: []const u8,
    path: ?[]const u8 = null,
    dir: ?[]const u8 = null,
    group: ?[]const u8 = null,
    version: ?[]const u8 = null,
    plugins: []const []const u8 = &.{},
    repositories: []const []const u8 = &.{},
    dependencies: []const JsonDep = &.{},
    java_release: ?u16 = null,
    kotlin_version: ?[]const u8 = null,
    kotlin_jvm_target: ?[]const u8 = null,
    main_class: ?[]const u8 = null,
    custom_tasks: []const JsonCustomTask = &.{},
};

const JsonManifest = struct {
    name: []const u8 = "app",
    group: []const u8 = "",
    version: []const u8 = "0.1.0",
    repositories: []const []const u8 = &.{},
    modules: []const JsonModule = &.{},
};

/// Discovers and loads a Gradle (`settings.gradle[.kts]` / `build.gradle[.kts]`)
/// or native `eldrag.json` workspace from `project_dir`.
/// `env` is where `if (System.getenv(...))` and `ORG_GRADLE_PROJECT_*` conditions around dependencies look.
pub fn loadWorkspace(
    gpa: Allocator,
    io: Io,
    project_dir: []const u8,
    diags: *diagnostics.DiagnosticBag,
    env: ?*const std.process.Environ.Map,
) !model.WorkspaceConfig {
    return loadWorkspaceWithProps(gpa, io, project_dir, diags, env, &.{});
}

pub fn loadWorkspaceWithProps(
    gpa: Allocator,
    io: Io,
    project_dir: []const u8,
    diags: *diagnostics.DiagnosticBag,
    env: ?*const std.process.Environ.Map,
    cli_props: []const model.KeyValPair,
) !model.WorkspaceConfig {
    return loadWorkspaceWithOptions(gpa, io, project_dir, diags, env, cli_props, &.{});
}

pub fn loadWorkspaceWithOptions(
    gpa: Allocator,
    io: Io,
    project_dir: []const u8,
    diags: *diagnostics.DiagnosticBag,
    env: ?*const std.process.Environ.Map,
    cli_props: []const model.KeyValPair,
    init_scripts: []const []const u8,
) !model.WorkspaceConfig {
    var visited_roots = std.StringHashMap(void).init(gpa);
    defer {
        var kit = visited_roots.keyIterator();
        while (kit.next()) |kp| gpa.free(kp.*);
        visited_roots.deinit();
    }
    return loadWorkspaceWithPropsInternal(gpa, io, project_dir, diags, env, cli_props, init_scripts, &visited_roots, 0);
}

fn loadWorkspaceWithPropsInternal(
    gpa: Allocator,
    io: Io,
    project_dir: []const u8,
    diags: *diagnostics.DiagnosticBag,
    env: ?*const std.process.Environ.Map,
    cli_props: []const model.KeyValPair,
    init_scripts: []const []const u8,
    visited_roots: *std.StringHashMap(void),
    composite_depth: u8,
) !model.WorkspaceConfig {
    var ws = try loadWorkspaceUnconditioned(gpa, io, project_dir, diags, env, cli_props, init_scripts, visited_roots, composite_depth);
    errdefer ws.deinit();
    const a = ws.arena.allocator();
    for (ws.projects.items) |*proj| {
        const ctx: signing.Context = .{
            .io = io,
            .env = env,
            .cli_props = &ws.cli_properties,
            .root_dir = ws.root_dir,
            .module_dir = proj.dir,
        };
        var kept: usize = 0;
        for (proj.dependencies.items) |dep| {
            if (dep.condition) |c| if (!try signing.holds(a, ctx, c)) continue;
            var d = dep;
            if (d.target == .external) {
                const ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ d.target.external.group, d.target.external.artifact });
                for (proj.resolution_strategy.substitutions) |sub| {
                    if (std.mem.eql(u8, sub.from_ga, ga)) {
                        if (sub.to_project) |tp| {
                            d.target = .{ .project = tp };
                            break;
                        }
                    }
                }
            }
            proj.dependencies.items[kept] = d;
            kept += 1;
        }
        proj.dependencies.shrinkRetainingCapacity(kept);
    }
    return ws;
}

fn populateBaseVars(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    root_dir: []const u8,
    project_dir: []const u8,
    env: ?*const std.process.Environ.Map,
    cli_props: []const model.KeyValPair,
    out: *std.StringHashMap([]const u8),
) !void {
    try out.put("rootDir", try a.dupe(u8, root_dir));
    try out.put("projectDir", try a.dupe(u8, project_dir));
    try out.put("buildDir", try fs_util.path.join(a, &.{ project_dir, "build" }));

    // Lowest -> highest precedence: root gradle.properties, user gradle.properties, ORG_GRADLE_PROJECT_*, -P cli_props
    const root_gp = try fs_util.path.join(gpa, &.{ root_dir, "gradle.properties" });
    defer gpa.free(root_gp);
    loadPropsIntoMap(a, gpa, io, root_gp, out);

    if (env) |em| {
        const user_home = em.get("GRADLE_USER_HOME") orelse
            if (em.get("HOME")) |home| try fs_util.path.join(a, &.{ home, ".gradle" }) else null;
        if (user_home) |uh| {
            const ugp = try fs_util.path.join(gpa, &.{ uh, "gradle.properties" });
            defer gpa.free(ugp);
            loadPropsIntoMap(a, gpa, io, ugp, out);
        }
        var eit = em.iterator();
        while (eit.next()) |kv| {
            if (std.mem.startsWith(u8, kv.key_ptr.*, "ORG_GRADLE_PROJECT_")) {
                const k = kv.key_ptr.*["ORG_GRADLE_PROJECT_".len..];
                if (k.len > 0) try out.put(try a.dupe(u8, k), try a.dupe(u8, kv.value_ptr.*));
            }
        }
    }

    for (cli_props) |cp| {
        try out.put(try a.dupe(u8, cp.key), try a.dupe(u8, cp.val));
    }
}

fn decodePropertiesEscapes(a: Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return try a.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            switch (raw[i]) {
                'n' => try out.append(a, '\n'),
                'r' => try out.append(a, '\r'),
                't' => try out.append(a, '\t'),
                '\\' => try out.append(a, '\\'),
                ':' => try out.append(a, ':'),
                '=' => try out.append(a, '='),
                'u' => {
                    if (i + 4 < raw.len) {
                        if (std.fmt.parseInt(u21, raw[i + 1 .. i + 5], 16)) |cp| {
                            var utf8: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(cp, &utf8) catch 0;
                            try out.appendSlice(a, utf8[0..len]);
                            i += 4;
                            continue;
                        } else |_| {}
                    }
                    try out.append(a, 'u');
                },
                else => try out.append(a, raw[i]),
            }
        } else {
            try out.append(a, raw[i]);
        }
    }
    return out.items;
}

fn loadPropsIntoMap(a: Allocator, gpa: Allocator, io: Io, path: []const u8, out: *std.StringHashMap([]const u8)) void {
    const raw = fs_util.readFileAlloc(gpa, io, path, 1024 * 1024) catch return;
    defer gpa.free(raw);
    var logical: std.ArrayList(u8) = .empty;
    defer logical.deinit(gpa);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const trimmed_end = std.mem.trimEnd(u8, line_raw, "\r");
        const active = if (logical.items.len > 0) std.mem.trimStart(u8, trimmed_end, " \t") else std.mem.trimStart(u8, trimmed_end, " \t");
        if (logical.items.len == 0 and (active.len == 0 or active[0] == '#' or active[0] == '!')) continue;

        // Check if line ends with an odd number of backslashes (continuation)
        var bs_count: usize = 0;
        var idx = active.len;
        while (idx > 0 and active[idx - 1] == '\\') : (idx -= 1) bs_count += 1;
        if (bs_count % 2 == 1) {
            logical.appendSlice(gpa, active[0 .. active.len - 1]) catch return;
            continue;
        }
        logical.appendSlice(gpa, active) catch return;
        defer logical.clearRetainingCapacity();
        const full = std.mem.trim(u8, logical.items, " \t");
        if (full.len == 0 or full[0] == '#' or full[0] == '!') continue;

        const eq = std.mem.indexOfAny(u8, full, "=:") orelse continue;
        const k = std.mem.trim(u8, full[0..eq], " \t");
        const v_raw = std.mem.trim(u8, full[eq + 1 ..], " \t");
        if (k.len > 0) {
            const kd = decodePropertiesEscapes(a, k) catch return;
            const vd = decodePropertiesEscapes(a, v_raw) catch return;
            out.put(kd, vd) catch return;
        }
    }
}

fn mixScriptHash(base: [64]u8, extra: [64]u8) [64]u8 {
    var h = hash.Hasher.init();
    h.updateRaw(&base);
    h.updateRaw(&extra);
    return h.finalHex();
}

fn mergePatchInto(a: Allocator, dst: *model.ProjectPatch, src: *const model.ProjectPatch) !void {
    if (dst.group == null) dst.group = src.group;
    if (dst.version == null) dst.version = src.version;
    for (src.plugins.items) |pl| try dst.addPlugin(a, pl);
    for (src.repositories.items) |r| try dst.addRepo(a, r);
    try dst.dependencies.appendSlice(a, src.dependencies.items);
    try dst.custom_tasks.appendSlice(a, src.custom_tasks.items);
    try dst.plugin_patches.appendSlice(a, src.plugin_patches.items);
    if (dst.java.source_compat == null) dst.java.source_compat = src.java.source_compat;
    if (dst.java.target_compat == null) dst.java.target_compat = src.java.target_compat;
    if (dst.java.release == null) dst.java.release = src.java.release;
    if (dst.java.toolchain_version == null) dst.java.toolchain_version = src.java.toolchain_version;
    if (dst.java.main_class == null) dst.java.main_class = src.java.main_class;
    if (src.java.sources_jar) dst.java.sources_jar = true;
    if (src.java.javadoc_jar) dst.java.javadoc_jar = true;
    if (dst.kotlin.version == null) dst.kotlin.version = src.kotlin.version;
    if (dst.kotlin.jvm_target == null) dst.kotlin.jvm_target = src.kotlin.jvm_target;
    if (dst.kotlin.jvm_default == null) dst.kotlin.jvm_default = src.kotlin.jvm_default;
    if (src.kotlin.opt_in.len > 0) {
        dst.kotlin.opt_in = try std.mem.concat(a, []const u8, &.{ dst.kotlin.opt_in, src.kotlin.opt_in });
    }
    if (src.kotlin.free_compiler_args.len > 0) {
        dst.kotlin.free_compiler_args = try std.mem.concat(a, []const u8, &.{ dst.kotlin.free_compiler_args, src.kotlin.free_compiler_args });
    }
    if (src.use_junit_platform) dst.use_junit_platform = true;
    if (dst.android.namespace == null) dst.android.namespace = src.android.namespace;
    if (dst.android.compile_sdk == null) dst.android.compile_sdk = src.android.compile_sdk;
    if (dst.android.min_sdk == null) dst.android.min_sdk = src.android.min_sdk;
    if (dst.android.target_sdk == null) dst.android.target_sdk = src.android.target_sdk;
    if (dst.android.build_tools_version == null) dst.android.build_tools_version = src.android.build_tools_version;
    if (dst.android.ndk_version == null) dst.android.ndk_version = src.android.ndk_version;
    if (src.android.core_library_desugaring_enabled) dst.android.core_library_desugaring_enabled = true;
    if (src.android.unit_tests_include_resources) dst.android.unit_tests_include_resources = true;
    if (dst.android.sqldelight_version == null) dst.android.sqldelight_version = src.android.sqldelight_version;
    if (src.android.sqldelight_databases.len > 0) {
        dst.android.sqldelight_databases = try std.mem.concat(a, model.SqlDelightDatabaseSpec, &.{ dst.android.sqldelight_databases, src.android.sqldelight_databases });
    }
    if (src.android.build_config_fields.len > 0) {
        dst.android.build_config_fields = try std.mem.concat(a, model.BuildConfigEntry, &.{ dst.android.build_config_fields, src.android.build_config_fields });
    }
    if (src.android.manifest_placeholders.len > 0) {
        dst.android.manifest_placeholders = try std.mem.concat(a, model.KeyValPair, &.{ dst.android.manifest_placeholders, src.android.manifest_placeholders });
    }
}

fn expandPathTokens(a: Allocator, raw: []const u8, root_dir: []const u8, project_dir: []const u8) ![]const u8 {
    var out = try std.mem.replaceOwned(u8, a, raw, "${rootDir}", root_dir);
    out = try std.mem.replaceOwned(u8, a, out, "$rootDir", root_dir);
    out = try std.mem.replaceOwned(u8, a, out, "${projectDir}", project_dir);
    out = try std.mem.replaceOwned(u8, a, out, "$projectDir", project_dir);
    return out;
}

fn applyIncludedScripts(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    parsed: *gradle_parser.ParsedBuildScript,
    script_sha: *[64]u8,
    script_path: []const u8,
    root_dir: []const u8,
    project_dir: []const u8,
    cat_ptr: ?*const version_catalog.VersionCatalog,
    vars: *std.StringHashMap([]const u8),
    diags: *diagnostics.DiagnosticBag,
    visited: *std.StringHashMap(void),
    depth: u8,
) anyerror!void {
    if (depth >= 8 or parsed.applied_scripts.items.len == 0) return;
    const base_dir = fs_util.path.dirname(script_path) orelse project_dir;
    const initial_count = parsed.applied_scripts.items.len;
    for (0..initial_count) |idx| {
        const raw_rel = parsed.applied_scripts.items[idx];
        const expanded = try expandPathTokens(a, raw_rel, root_dir, project_dir);
        const target = try fs_util.resolvePath(gpa, base_dir, expanded);
        defer gpa.free(target);
        if (!fs_util.fileExists(io, target)) {
            const msg = try std.fmt.allocPrint(a, "applied script '{s}' not found", .{raw_rel});
            try parsed.compat_issues.append(a, .{
                .tier = .tier2_tooling_bridge,
                .code = "COMPAT_APPLY",
                .message = msg,
                .file = try a.dupe(u8, script_path),
                .line = 1,
                .col = 1,
            });
            continue;
        }
        const canon = fs_util.realPathAlloc(gpa, io, target) catch try gpa.dupe(u8, target);
        defer gpa.free(canon);
        if (visited.contains(canon)) continue;
        try visited.put(try a.dupe(u8, canon), {});

        const raw = try fs_util.readFileAlloc(gpa, io, canon, 16 * 1024 * 1024);
        defer gpa.free(raw);
        script_sha.* = mixScriptHash(script_sha.*, hash.sha256Bytes(raw));

        var inc = try gradle_parser.parseBuildScriptWithContext(a, raw, canon, cat_ptr, vars, diags);
        var eit = inc.ext_vars.iterator();
        while (eit.next()) |kv| {
            if (!vars.contains(kv.key_ptr.*)) try vars.put(kv.key_ptr.*, kv.value_ptr.*);
            if (!parsed.ext_vars.contains(kv.key_ptr.*)) try parsed.ext_vars.put(kv.key_ptr.*, kv.value_ptr.*);
        }
        try applyIncludedScripts(a, gpa, io, &inc, script_sha, canon, root_dir, project_dir, cat_ptr, vars, diags, visited, depth + 1);
        try mergePatchInto(a, &parsed.project_patch, &inc.project_patch);
        try mergePatchInto(a, &parsed.allprojects_patch, &inc.allprojects_patch);
        try mergePatchInto(a, &parsed.subprojects_patch, &inc.subprojects_patch);
        try parsed.compat_issues.appendSlice(a, inc.compat_issues.items);
    }
}

fn isConventionPluginWorkspace(inc_ws: *const model.WorkspaceConfig) bool {
    for (inc_ws.projects.items) |p| {
        for (p.plugins.items) |pl| {
            if (std.mem.eql(u8, pl.id, "java-gradle-plugin") or
                std.mem.eql(u8, pl.id, "kotlin-dsl") or
                std.mem.eql(u8, pl.id, "org.gradle.kotlin.kotlin-dsl") or
                std.mem.eql(u8, pl.id, "groovy-gradle-plugin") or
                std.mem.eql(u8, pl.id, "java-gradle-plugin.gradle.plugin"))
            {
                return true;
            }
        }
    }
    return false;
}

fn loadCompositeBuilds(
    ws: *model.WorkspaceConfig,
    gpa: Allocator,
    io: Io,
    included_builds: []const []const u8,
    diags: *diagnostics.DiagnosticBag,
    env: ?*const std.process.Environ.Map,
    cli_props: []const model.KeyValPair,
    visited_roots: *std.StringHashMap(void),
    composite_depth: u8,
) !void {
    if (composite_depth >= 4 or included_builds.len == 0) return;
    const a = ws.alloc();
    var substituted = std.StringHashMap([]const u8).init(a);

    for (included_builds) |inc_rel| {
        const inc_abs_raw = try fs_util.resolvePath(gpa, ws.root_dir, inc_rel);
        defer gpa.free(inc_abs_raw);
        if (!fs_util.dirExists(io, inc_abs_raw)) continue;
        const inc_canon = fs_util.realPathAlloc(gpa, io, inc_abs_raw) catch continue;
        defer gpa.free(inc_canon);
        if (visited_roots.contains(inc_canon)) continue;

        var inc_diags = diagnostics.DiagnosticBag.init(gpa);
        defer inc_diags.deinit();
        var inc_ws = loadWorkspaceWithPropsInternal(gpa, io, inc_canon, &inc_diags, env, cli_props, &.{}, visited_roots, composite_depth + 1) catch continue;
        defer inc_ws.deinit();

        if (isConventionPluginWorkspace(&inc_ws)) continue;

        // Re-home included build projects under collision-free :<inc_root_name>[:<sub...>] paths
        var path_remap = std.StringHashMap([]const u8).init(a);
        for (inc_ws.projects.items) |ip| {
            const new_path = if (std.mem.eql(u8, ip.path, ":"))
                try std.fmt.allocPrint(a, ":{s}", .{inc_ws.root_name})
            else
                try std.fmt.allocPrint(a, ":{s}{s}", .{ inc_ws.root_name, ip.path });
            try path_remap.put(try a.dupe(u8, ip.path), new_path);
        }

        for (inc_ws.projects.items) |ip| {
            const new_path = path_remap.get(ip.path).?;
            var copy: model.ProjectConfig = .{
                .path = new_path,
                .name = try a.dupe(u8, ip.name),
                .dir = try a.dupe(u8, ip.dir),
                .group = try a.dupe(u8, ip.group),
                .version = try a.dupe(u8, ip.version),
                .has_explicit_version = ip.has_explicit_version,
                .java = ip.java,
                .kotlin = ip.kotlin,
                .android = ip.android,
                .use_junit_platform = ip.use_junit_platform,
                .source_file = if (ip.source_file) |sf| try a.dupe(u8, sf) else null,
                .script_sha256 = ip.script_sha256,
            };
            if (ip.java.main_class) |mc| copy.java.main_class = try a.dupe(u8, mc);
            if (ip.java.source_compat) |sc| copy.java.source_compat = try a.dupe(u8, sc);
            if (ip.java.target_compat) |tc| copy.java.target_compat = try a.dupe(u8, tc);
            if (ip.kotlin.version) |kv| copy.kotlin.version = try a.dupe(u8, kv);
            if (ip.kotlin.jvm_target) |kt| copy.kotlin.jvm_target = try a.dupe(u8, kt);
            if (ip.kotlin.jvm_default) |kd| copy.kotlin.jvm_default = try a.dupe(u8, kd);
            for (ip.plugins.items) |pl| {
                try copy.plugins.append(a, .{
                    .kind = pl.kind,
                    .id = try a.dupe(u8, pl.id),
                    .version = if (pl.version) |v| try a.dupe(u8, v) else null,
                });
            }
            for (ip.repositories.items) |r| {
                try copy.repositories.append(a, .{
                    .kind = r.kind,
                    .url = try a.dupe(u8, r.url),
                    .name = if (r.name) |n| try a.dupe(u8, n) else null,
                });
            }
            for (ip.dependencies.items) |d| {
                const target: model.DependencyTarget = switch (d.target) {
                    .project => |pr| .{ .project = path_remap.get(pr) orelse try a.dupe(u8, pr) },
                    .external => |ex| .{ .external = .{
                        .group = try a.dupe(u8, ex.group),
                        .artifact = try a.dupe(u8, ex.artifact),
                        .version = try a.dupe(u8, ex.version),
                        .classifier = if (ex.classifier) |c| try a.dupe(u8, c) else null,
                        .ext = try a.dupe(u8, ex.ext),
                        .is_platform = ex.is_platform,
                        .is_enforced_platform = ex.is_enforced_platform,
                        .strict_version = if (ex.strict_version) |sv| try a.dupe(u8, sv) else null,
                    } },
                    .local_file => |lf| .{ .local_file = try a.dupe(u8, lf) },
                    .local_file_tree => |ft| blk: {
                        const incs = try a.alloc([]const u8, ft.includes.len);
                        for (ft.includes, 0..) |s, i| incs[i] = try a.dupe(u8, s);
                        const excs = try a.alloc([]const u8, ft.excludes.len);
                        for (ft.excludes, 0..) |s, i| excs[i] = try a.dupe(u8, s);
                        break :blk .{ .local_file_tree = .{
                            .dir = try a.dupe(u8, ft.dir),
                            .includes = incs,
                            .excludes = excs,
                        } };
                    },
                };
                try copy.dependencies.append(a, .{
                    .scope = d.scope,
                    .target = target,
                    .variant = if (d.variant) |v| try a.dupe(u8, v) else null,
                });
            }
            for (ip.custom_tasks.items) |ct| {
                const argv = try a.alloc([]const u8, ct.argv.len);
                for (ct.argv, 0..) |s, i| argv[i] = try a.dupe(u8, s);
                const deps = try a.alloc([]const u8, ct.depends_on.len);
                for (ct.depends_on, 0..) |s, i| deps[i] = try a.dupe(u8, s);
                try copy.custom_tasks.append(a, .{
                    .name = try a.dupe(u8, ct.name),
                    .kind = ct.kind,
                    .argv = argv,
                    .depends_on = deps,
                    .copy_from = if (ct.copy_from) |cf| try a.dupe(u8, cf) else null,
                    .copy_into = if (ct.copy_into) |ci| try a.dupe(u8, ci) else null,
                    .working_dir = if (ct.working_dir) |wd| try a.dupe(u8, wd) else null,
                });
            }
            try ws.projects.append(a, copy);
            if (copy.group.len > 0) {
                const ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ copy.group, copy.name });
                try substituted.put(ga, new_path);
            }
        }
        _ = diags;
    }

    if (substituted.count() == 0) return;
    for (ws.projects.items) |*proj| {
        for (proj.dependencies.items) |*dep| {
            if (dep.target != .external) continue;
            const ex = dep.target.external;
            const ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ ex.group, ex.artifact });
            if (substituted.get(ga)) |local_path| {
                dep.target = .{ .project = local_path };
            }
        }
    }
}

fn loadWorkspaceUnconditioned(
    gpa: Allocator,
    io: Io,
    project_dir: []const u8,
    diags: *diagnostics.DiagnosticBag,
    env: ?*const std.process.Environ.Map,
    cli_props: []const model.KeyValPair,
    init_scripts: []const []const u8,
    visited_roots: *std.StringHashMap(void),
    composite_depth: u8,
) anyerror!model.WorkspaceConfig {
    const abs_input = try fs_util.realPathAlloc(gpa, io, project_dir);
    defer gpa.free(abs_input);

    // Support React Native / hybrid workspaces where Gradle files reside under `<root>/android/`
    var rn_root_copy: ?[]u8 = null;
    defer if (rn_root_copy) |rc| gpa.free(rc);

    const has_root_build = blk: {
        for ([_][]const u8{ "eldrag.json", "settings.gradle.kts", "settings.gradle", "build.gradle.kts", "build.gradle" }) |cand| {
            const p = try fs_util.path.join(gpa, &.{ abs_input, cand });
            defer gpa.free(p);
            if (fs_util.fileExists(io, p)) break :blk true;
        }
        break :blk false;
    };

    var abs_root_buf: ?[]u8 = null;
    defer if (abs_root_buf) |b| gpa.free(b);
    const abs_root: []const u8 = if (has_root_build) abs_input else blk: {
        const android_sub = try fs_util.path.join(gpa, &.{ abs_input, "android" });
        defer gpa.free(android_sub);
        for ([_][]const u8{ "settings.gradle.kts", "settings.gradle", "build.gradle.kts", "build.gradle" }) |cand| {
            const p = try fs_util.path.join(gpa, &.{ android_sub, cand });
            defer gpa.free(p);
            if (fs_util.fileExists(io, p)) {
                abs_root_buf = try fs_util.realPathAlloc(gpa, io, android_sub);
                const pkg_json = try fs_util.path.join(gpa, &.{ abs_input, "package.json" });
                defer gpa.free(pkg_json);
                if (fs_util.fileExists(io, pkg_json)) {
                    rn_root_copy = try gpa.dupe(u8, abs_input);
                }
                break :blk abs_root_buf.?;
            }
        }
        break :blk abs_input;
    };

    const root_basename = fs_util.path.basename(abs_root);
    if (rn_root_copy == null and std.mem.eql(u8, root_basename, "android")) {
        if (fs_util.path.dirname(abs_root)) |parent_dir| {
            const parent_pkg = try fs_util.path.join(gpa, &.{ parent_dir, "package.json" });
            defer gpa.free(parent_pkg);
            if (fs_util.fileExists(io, parent_pkg)) {
                const rn_nm = try fs_util.path.join(gpa, &.{ parent_dir, "node_modules", "react-native" });
                defer gpa.free(rn_nm);
                const is_rn_parent = if (fs_util.dirExists(io, rn_nm)) true else blk: {
                    const pkg_raw = fs_util.readFileAlloc(gpa, io, parent_pkg, 2 * 1024 * 1024) catch break :blk false;
                    defer gpa.free(pkg_raw);
                    break :blk std.mem.indexOf(u8, pkg_raw, "\"react-native\"") != null;
                };
                if (is_rn_parent) {
                    rn_root_copy = try gpa.dupe(u8, parent_dir);
                }
            }
        }
    }
    var ws = try model.WorkspaceConfig.init(gpa, root_basename, abs_root);
    errdefer ws.deinit();
    const a = ws.alloc();
    if (!visited_roots.contains(abs_root)) {
        try visited_roots.put(try gpa.dupe(u8, abs_root), {});
    }
    if (env) |em| {
        var eit = em.iterator();
        while (eit.next()) |kv| {
            if (std.mem.startsWith(u8, kv.key_ptr.*, "ORG_GRADLE_PROJECT_")) {
                const k = kv.key_ptr.*["ORG_GRADLE_PROJECT_".len..];
                if (k.len > 0) try ws.cli_properties.put(try a.dupe(u8, k), try a.dupe(u8, kv.value_ptr.*));
            }
        }
    }
    for (cli_props) |cp| {
        try ws.cli_properties.put(try a.dupe(u8, cp.key), try a.dupe(u8, cp.val));
    }
    if (rn_root_copy) |rc| {
        ws.rn_root_dir = try a.dupe(u8, rc);
    }

    const json_path = try fs_util.path.join(gpa, &.{ abs_root, "eldrag.json" });
    defer gpa.free(json_path);
    if (fs_util.fileExists(io, json_path)) {
        try loadEldragJson(&ws, io, json_path, diags);
        return ws;
    }

    const settings_path = try findFirstExisting(gpa, io, abs_root, &.{ "settings.gradle.kts", "settings.gradle" });
    defer if (settings_path) |sp| gpa.free(sp);

    var settings_model: model.SettingsModel = .{ .root_name = try a.dupe(u8, root_basename) };
    if (settings_path) |sp| {
        ws.settings_file = try a.dupe(u8, sp);
        const raw = try fs_util.readFileAlloc(gpa, io, sp, 16 * 1024 * 1024);
        defer gpa.free(raw);
        ws.settings_sha256 = hash.sha256Bytes(raw);
        settings_model = try gradle_parser.parseSettings(a, raw, sp, diags);
        ws.remote_cache = settings_model.remote_cache;
        ws.root_name = settings_model.root_name;
    }

    var catalogs_map = std.StringHashMap(*const version_catalog.VersionCatalog).init(a);
    const gradle_dir = try fs_util.path.join(gpa, &.{ abs_root, "gradle" });
    defer gpa.free(gradle_dir);
    if (fs_util.dirExists(io, gradle_dir)) {
        const tomls = try fs_util.collectFilesSorted(gpa, io, gradle_dir, ".versions.toml");
        defer fs_util.freeStringList(gpa, tomls);
        for (tomls) |rel| {
            if (std.mem.indexOfScalar(u8, rel, '/') != null) continue;
            const cname = rel[0 .. rel.len - ".versions.toml".len];
            const full = try fs_util.path.join(a, &.{ gradle_dir, rel });
            if (fs_util.readFileAlloc(gpa, io, full, 4 * 1024 * 1024) catch null) |toml_raw| {
                defer gpa.free(toml_raw);
                const cptr = try a.create(version_catalog.VersionCatalog);
                cptr.* = try version_catalog.parse(a, toml_raw);
                try catalogs_map.put(try a.dupe(u8, cname), cptr);
            }
        }
    }
    for (settings_model.version_catalogs.items) |vc_entry| {
        const full = try fs_util.resolvePath(a, abs_root, vc_entry.val);
        if (fs_util.readFileAlloc(gpa, io, full, 4 * 1024 * 1024) catch null) |toml_raw| {
            defer gpa.free(toml_raw);
            const cptr = try a.create(version_catalog.VersionCatalog);
            cptr.* = try version_catalog.parse(a, toml_raw);
            try catalogs_map.put(try a.dupe(u8, vc_entry.key), cptr);
        }
    }
    const cat_ptr: ?*const version_catalog.VersionCatalog = catalogs_map.get("libs");
    const cats_ptr: ?*const std.StringHashMap(*const version_catalog.VersionCatalog) = if (catalogs_map.count() > 0) &catalogs_map else null;

    const root_build_path = try findFirstExisting(gpa, io, abs_root, &.{ "build.gradle.kts", "build.gradle" });
    defer if (root_build_path) |bp| gpa.free(bp);

    var base_vars = std.StringHashMap([]const u8).init(a);
    try populateBaseVars(a, gpa, io, abs_root, abs_root, env, cli_props, &base_vars);

    var root_parsed = gradle_parser.ParsedBuildScript.init(a);
    var root_sha: [64]u8 = @splat('0');

    // Load init scripts from ~/.gradle/init.d/*.gradle(.kts) and CLI -I / --init-script
    var all_init_paths: std.ArrayList([]const u8) = .empty;
    if (env) |em| {
        const uh = em.get("GRADLE_USER_HOME") orelse (if (em.get("HOME")) |h| try fs_util.path.join(a, &.{ h, ".gradle" }) else null);
        if (uh) |user_home| {
            const init_d = try fs_util.path.join(a, &.{ user_home, "init.d" });
            if (fs_util.dirExists(io, init_d)) {
                const ifs = try fs_util.collectFilesSorted(gpa, io, init_d, null);
                defer fs_util.freeStringList(gpa, ifs);
                for (ifs) |rel| {
                    if (std.mem.endsWith(u8, rel, ".gradle") or std.mem.endsWith(u8, rel, ".gradle.kts")) {
                        try all_init_paths.append(a, try fs_util.path.join(a, &.{ init_d, rel }));
                    }
                }
            }
        }
    }
    for (init_scripts) |ip| {
        try all_init_paths.append(a, try fs_util.resolvePath(a, abs_root, ip));
    }
    for (all_init_paths.items) |ip| {
        if (!fs_util.fileExists(io, ip)) continue;
        const iraw = fs_util.readFileAlloc(gpa, io, ip, 4 * 1024 * 1024) catch continue;
        defer gpa.free(iraw);
        var iparsed = try gradle_parser.parseBuildScriptWithCatalogs(a, iraw, ip, cat_ptr, cats_ptr, &base_vars, diags);
        var eit = iparsed.ext_vars.iterator();
        while (eit.next()) |kv| try base_vars.put(kv.key_ptr.*, kv.value_ptr.*);
        try mergePatchInto(a, &root_parsed.allprojects_patch, &iparsed.allprojects_patch);
        try mergePatchInto(a, &root_parsed.allprojects_patch, &iparsed.project_patch);
    }

    if (root_build_path) |bp| {
        const raw = try fs_util.readFileAlloc(gpa, io, bp, 16 * 1024 * 1024);
        defer gpa.free(raw);
        root_sha = hash.sha256Bytes(raw);
        var main_parsed = try gradle_parser.parseBuildScriptWithCatalogs(a, raw, bp, cat_ptr, cats_ptr, &base_vars, diags);
        var script_visited = std.StringHashMap(void).init(a);
        const bp_canon = fs_util.realPathAlloc(a, io, bp) catch try a.dupe(u8, bp);
        try script_visited.put(bp_canon, {});
        try applyIncludedScripts(a, gpa, io, &main_parsed, &root_sha, bp, abs_root, abs_root, cat_ptr, &base_vars, diags, &script_visited, 0);
        try mergePatchInto(a, &main_parsed.allprojects_patch, &root_parsed.allprojects_patch);
        var meit = root_parsed.ext_vars.iterator();
        while (meit.next()) |kv| {
            if (!main_parsed.ext_vars.contains(kv.key_ptr.*)) try main_parsed.ext_vars.put(kv.key_ptr.*, kv.value_ptr.*);
        }
        root_parsed = main_parsed;
    }

    var ext_it = root_parsed.ext_vars.iterator();
    while (ext_it.next()) |kv| {
        try ws.ext_vars.put(kv.key_ptr.*, kv.value_ptr.*);
    }
    // Keep -P CLI properties winning over script ext defaults for subproject interpolation.
    for (cli_props) |cp| {
        try ws.ext_vars.put(try a.dupe(u8, cp.key), try a.dupe(u8, cp.val));
    }

    // Versions the root script declares for its modules.
    var root_kotlin = root_parsed.project_patch.kotlin.version;
    if (root_kotlin == null) {
        if (root_build_path) |bp| {
            const raw = try fs_util.readFileAlloc(gpa, io, bp, 16 * 1024 * 1024);
            defer gpa.free(raw);
            if (classpathKotlinVersion(raw)) |v| root_kotlin = try a.dupe(u8, v);
        }
    }
    if (root_kotlin) |v| {
        if (!ws.ext_vars.contains("kotlinVersion")) try ws.ext_vars.put("kotlinVersion", v);
    }
    if (root_parsed.project_patch.android.ksp_version) |v| try ws.ext_vars.put("eldrag.kspVersion", v);
    if (root_parsed.project_patch.android.sqldelight_version) |v| try ws.ext_vars.put("eldrag.sqldelightVersion", v);

    const release_store_prop = try readReleaseKeystoreProp(gpa, io, abs_root);
    defer if (release_store_prop) |rsp| gpa.free(rsp);

    if (settings_model.subprojects.items.len == 0) {
        // Single-project workspace
        if (root_build_path == null) {
            try diags.add(
                .@"error",
                "NO_BUILD_FILE",
                "no settings.gradle(.kts), build.gradle(.kts), or eldrag.json found",
                .{ .file = abs_root },
                "run inside a Gradle or Eldrag project directory",
                null,
            );
            return error.NoBuildFileFound;
        }

        var proj: model.ProjectConfig = .{
            .path = ":",
            .name = ws.root_name,
            .dir = ws.root_dir,
            .source_file = try a.dupe(u8, root_build_path.?),
            .script_sha256 = root_sha,
        };
        try proj.applyPatch(a, &root_parsed.allprojects_patch);
        try proj.applyPatch(a, &root_parsed.project_patch);
        try applyMatchingPluginPatches(a, &proj, root_parsed.allprojects_patch.plugin_patches.items);
        try applyMatchingPluginPatches(a, &proj, root_parsed.project_patch.plugin_patches.items);
        for (settings_model.shared_repos.items) |r| try proj.addRepo(a, r);
        for (root_parsed.compat_issues.items) |ci| try proj.compat_issues.append(a, ci);
        for (settings_model.compat_issues.items) |ci| try proj.compat_issues.append(a, ci);

        resolveAndroidMetadata(gpa, io, &ws, &proj, release_store_prop, cat_ptr);
        try finalizeProjectDefaults(a, &proj);
        try ws.projects.append(a, proj);
        try loadCompositeBuilds(&ws, gpa, io, settings_model.included_builds.items, diags, env, cli_props, visited_roots, composite_depth);
        return ws;
    }

    // Multi-module workspace
    // Include root project if root build script declares plugins or deps directly
    if (root_parsed.project_patch.plugins.items.len > 0 or root_parsed.project_patch.dependencies.items.len > 0) {
        var root_proj: model.ProjectConfig = .{
            .path = ":",
            .name = ws.root_name,
            .dir = ws.root_dir,
            .source_file = if (root_build_path) |bp| try a.dupe(u8, bp) else null,
            .script_sha256 = root_sha,
        };
        try root_proj.applyPatch(a, &root_parsed.allprojects_patch);
        try root_proj.applyPatch(a, &root_parsed.project_patch);
        try applyMatchingPluginPatches(a, &root_proj, root_parsed.allprojects_patch.plugin_patches.items);
        try applyMatchingPluginPatches(a, &root_proj, root_parsed.project_patch.plugin_patches.items);
        for (settings_model.shared_repos.items) |r| try root_proj.addRepo(a, r);
        for (root_parsed.compat_issues.items) |ci| try root_proj.compat_issues.append(a, ci);
        for (settings_model.compat_issues.items) |ci| try root_proj.compat_issues.append(a, ci);
        resolveAndroidMetadata(gpa, io, &ws, &root_proj, release_store_prop, cat_ptr);
        try finalizeProjectDefaults(a, &root_proj);
        try ws.projects.append(a, root_proj);
    }

    for (settings_model.subprojects.items) |sp| {
        const sub_dir = try fs_util.resolvePath(gpa, abs_root, sp.rel_dir);
        defer gpa.free(sub_dir);

        const sub_dir_a = try a.dupe(u8, sub_dir);
        const leaf_name = lastSegment(sp.gradle_path);

        const sub_build = try findFirstExisting(gpa, io, sub_dir_a, &.{ "build.gradle.kts", "build.gradle" });
        defer if (sub_build) |sb| gpa.free(sb);

        var proj: model.ProjectConfig = .{
            .path = sp.gradle_path,
            .name = leaf_name,
            .dir = sub_dir_a,
            .source_file = if (sub_build) |sb| try a.dupe(u8, sb) else null,
        };

        try proj.applyPatch(a, &root_parsed.allprojects_patch);
        try proj.applyPatch(a, &root_parsed.subprojects_patch);
        for (settings_model.shared_repos.items) |r| try proj.addRepo(a, r);
        if (root_parsed.project_patch.group) |g| {
            if (proj.group.len == 0) proj.group = g;
        }
        if (root_parsed.project_patch.version) |v| {
            if (std.mem.eql(u8, proj.version, "0.1.0")) proj.version = v;
        }

        if (sub_build) |sb| {
            const raw = try fs_util.readFileAlloc(gpa, io, sb, 16 * 1024 * 1024);
            defer gpa.free(raw);
            proj.script_sha256 = hash.sha256Bytes(raw);
            var sub_vars = std.StringHashMap([]const u8).init(a);
            try populateBaseVars(a, gpa, io, abs_root, sub_dir_a, env, cli_props, &sub_vars);
            var wit = ws.ext_vars.iterator();
            while (wit.next()) |kv| {
                if (!ws.cli_properties.contains(kv.key_ptr.*)) {
                    try sub_vars.put(kv.key_ptr.*, kv.value_ptr.*);
                }
            }
            var sub_parsed = try gradle_parser.parseBuildScriptWithCatalogs(a, raw, sb, cat_ptr, cats_ptr, &sub_vars, diags);
            var sub_visited = std.StringHashMap(void).init(a);
            const sb_canon = fs_util.realPathAlloc(a, io, sb) catch try a.dupe(u8, sb);
            try sub_visited.put(sb_canon, {});
            try applyIncludedScripts(a, gpa, io, &sub_parsed, &proj.script_sha256, sb, abs_root, sub_dir_a, cat_ptr, &sub_vars, diags, &sub_visited, 0);
            try proj.applyPatch(a, &sub_parsed.project_patch);
            try applyMatchingPluginPatches(a, &proj, root_parsed.allprojects_patch.plugin_patches.items);
            try applyMatchingPluginPatches(a, &proj, root_parsed.subprojects_patch.plugin_patches.items);
            try applyMatchingPluginPatches(a, &proj, sub_parsed.project_patch.plugin_patches.items);
            for (sub_parsed.compat_issues.items) |ci| try proj.compat_issues.append(a, ci);
        } else {
            try diags.addFormatted(
                .warning,
                "MISSING_SUBPROJECT_BUILD",
                .{ .file = sub_dir_a },
                "add build.gradle.kts or build.gradle in subproject directory",
                null,
                "subproject {s} has no build script; defaulting to Java conventions",
                .{sp.gradle_path},
            );
        }

        if (ws.rn_root_dir != null and proj.hasPlugin(.react_native)) {
            proj.android.is_react_native = true;
        }
        resolveAndroidMetadata(gpa, io, &ws, &proj, release_store_prop, cat_ptr);
        try finalizeProjectDefaults(a, &proj);
        try ws.projects.append(a, proj);
    }

    resolveProjectAccessors(&ws, settings_model.subprojects.items);
    try loadCompositeBuilds(&ws, gpa, io, settings_model.included_builds.items, diags, env, cli_props, visited_roots, composite_depth);
    return ws;
}

/// The pre-`plugins {}` spelling: `classpath "org.jetbrains.kotlin:kotlin-gradle-plugin:2.0.21"`.
fn classpathKotlinVersion(raw: []const u8) ?[]const u8 {
    const marker = "org.jetbrains.kotlin:kotlin-gradle-plugin:";
    const at = (std.mem.indexOf(u8, raw, marker) orelse return null) + marker.len;
    const end = std.mem.indexOfAnyPos(u8, raw, at, "\"'") orelse return null;
    const v = raw[at..end];
    return if (v.len == 0 or v[0] == '$') null else v;
}

test "type-safe project accessors match project paths" {
    try std.testing.expect(accessorMatches(":core:data-store", "core.dataStore"));
    try std.testing.expect(accessorMatches(":model", "model"));
    try std.testing.expect(!accessorMatches(":core:data", "core"));
    try std.testing.expect(!accessorMatches(":core", "core.data"));
}

test "root script Kotlin and KSP versions reach modules" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "include(\":app\")\n" },
        .{ "build.gradle.kts", "plugins {\n  id(\"org.jetbrains.kotlin.android\") version \"2.0.21\" apply false\n  id(\"com.google.devtools.ksp\") version \"2.0.21-1.0.28\" apply false\n}\n" },
        .{ "app/build.gradle.kts", "plugins {\n  id(\"com.android.application\")\n  id(\"org.jetbrains.kotlin.android\")\n  id(\"com.google.devtools.ksp\")\n}\n" },
    };
    for (files) |f| {
        const path = try fs_util.path.join(testing.allocator, &.{ base, f[0] });
        defer testing.allocator.free(path);
        try fs_util.writeFileAtomic(testing.allocator, testing.io, path, f[1]);
    }
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    var ws = try loadWorkspace(testing.allocator, testing.io, base, &diags, null);
    defer ws.deinit();
    const app = &ws.projects.items[ws.projects.items.len - 1];
    try testing.expectEqualStrings("2.0.21", app.kotlinVersion());
    try testing.expectEqualStrings("2.0.21-1.0.28", app.android.ksp_version.?);
    try testing.expectEqualStrings("1.9.24", classpathKotlinVersion("classpath 'org.jetbrains.kotlin:kotlin-gradle-plugin:1.9.24'").?);
}

fn applyMatchingPluginPatches(a: Allocator, proj: *model.ProjectConfig, patches: []const model.PluginConditionalPatch) !void {
    for (patches) |pp| {
        const want_kind = model.PluginKind.fromId(pp.plugin_id);
        var matched = false;
        for (proj.plugins.items) |pl| {
            if (std.mem.eql(u8, pl.id, pp.plugin_id) or (want_kind != .unknown and pl.kind == want_kind)) {
                matched = true;
                break;
            }
        }
        if (matched) try proj.applyPatch(a, pp.patch);
    }
}

fn resolveExtRef(ws: *const model.WorkspaceConfig, raw_opt: ?[]const u8) ?[]const u8 {
    const raw = raw_opt orelse return null;
    const prefixes = [_][]const u8{ "rootProject.ext.", "project.ext.", "ext." };
    for (prefixes) |pref| {
        if (std.mem.startsWith(u8, raw, pref)) {
            const key = raw[pref.len..];
            if (ws.ext_vars.get(key)) |val| return val;
        }
    }
    return raw;
}

fn resolveAndroidMetadata(
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    proj: *model.ProjectConfig,
    release_store_prop: ?[]const u8,
    catalog: ?*const version_catalog.VersionCatalog,
) void {
    proj.android.compile_sdk = resolveExtRef(ws, proj.android.compile_sdk);
    proj.android.min_sdk = resolveExtRef(ws, proj.android.min_sdk);
    proj.android.target_sdk = resolveExtRef(ws, proj.android.target_sdk);
    proj.android.build_tools_version = resolveExtRef(ws, proj.android.build_tools_version);
    proj.android.ndk_version = resolveExtRef(ws, proj.android.ndk_version);
    if (proj.kotlin.version == null) {
        if (ws.ext_vars.get("kotlinVersion")) |kv| proj.kotlin.version = kv;
    }
    if (proj.kotlin.version == null and proj.hasKotlin()) {
        if (catalog) |cat| {
            if (cat.versions.get("kotlin")) |kv| proj.kotlin.version = kv;
        }
    }
    if (proj.android.ksp_version == null and proj.hasPlugin(.ksp)) {
        proj.android.ksp_version = ws.ext_vars.get("eldrag.kspVersion");
    }
    if (proj.android.ksp_version == null and proj.hasPlugin(.ksp)) {
        if (catalog) |cat| {
            if (cat.versions.get("ksp")) |kv| proj.android.ksp_version = kv;
        }
    }
    if (proj.android.sqldelight_version == null and (proj.hasPlugin(.sqldelight) or proj.android.sqldelight_databases.len > 0)) {
        for (proj.plugins.items) |pl| {
            if (pl.kind == .sqldelight) {
                if (pl.version) |pv| {
                    proj.android.sqldelight_version = pv;
                    break;
                }
            }
        }
    }
    if (proj.android.sqldelight_version == null and (proj.hasPlugin(.sqldelight) or proj.android.sqldelight_databases.len > 0)) {
        proj.android.sqldelight_version = ws.ext_vars.get("eldrag.sqldelightVersion");
    }
    if (proj.android.sqldelight_version == null and (proj.hasPlugin(.sqldelight) or proj.android.sqldelight_databases.len > 0)) {
        if (catalog) |cat| {
            if (cat.versions.get("sqldelight")) |sv| proj.android.sqldelight_version = sv;
        }
    }
    if (release_store_prop) |store_name| {
        const ks_path = fs_util.resolvePath(gpa, proj.dir, store_name) catch return;
        defer gpa.free(ks_path);
        if (fs_util.fileExists(io, ks_path)) {
            proj.android.has_release_keystore = true;
        }
    }
    const ctx: signing.Context = .{
        .io = io,
        .env = null,
        .cli_props = &ws.cli_properties,
        .root_dir = ws.root_dir,
        .module_dir = proj.dir,
    };
    if (proj.android.non_transitive_r_class == null) {
        if (signing.value(ws.arena.allocator(), ctx, .{ .from = .gradle_property, .key = "android.nonTransitiveRClass" }) catch null) |v| {
            proj.android.non_transitive_r_class = std.ascii.eqlIgnoreCase(std.mem.trim(u8, v, " \t\r"), "true");
        }
    }
    if (proj.android.non_final_res_ids == null) {
        if (signing.value(ws.arena.allocator(), ctx, .{ .from = .gradle_property, .key = "android.nonFinalResIds" }) catch null) |v| {
            proj.android.non_final_res_ids = std.ascii.eqlIgnoreCase(std.mem.trim(u8, v, " \t\r"), "true");
        }
    }
}

/// Resolves `.local_file`, `.local_file_tree`, and `flatDir` `.external` dependencies to absolute paths on disk.
pub fn collectLocalDepFiles(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    base_dir: []const u8,
    target: model.DependencyTarget,
    repos: []const model.RepoSpec,
    out: *std.ArrayList([]const u8),
) !void {
    switch (target) {
        .local_file => |lf| {
            const full = try fs_util.resolvePath(a, base_dir, lf);
            if (fs_util.fileExists(io, full)) try out.append(a, full);
        },
        .local_file_tree => |ft| {
            const dir = try fs_util.resolvePath(a, base_dir, ft.dir);
            if (!fs_util.dirExists(io, dir)) return;
            const rels = try fs_util.collectFilesSorted(gpa, io, dir, null);
            defer fs_util.freeStringList(gpa, rels);
            for (rels) |rel| {
                const ok_inc = if (ft.includes.len == 0) true else blk: {
                    for (ft.includes) |pat| {
                        if (fs_util.antMatch(pat, rel) or fs_util.antMatch(pat, fs_util.path.basename(rel))) break :blk true;
                    }
                    break :blk false;
                };
                if (!ok_inc) continue;
                var excluded = false;
                for (ft.excludes) |pat| {
                    if (fs_util.antMatch(pat, rel) or fs_util.antMatch(pat, fs_util.path.basename(rel))) {
                        excluded = true;
                        break;
                    }
                }
                if (excluded) continue;
                try out.append(a, try fs_util.path.join(a, &.{ dir, rel }));
            }
        },
        .external => |ex| {
            for (repos) |r| {
                if (r.kind != .flat_dir) continue;
                const dir = try fs_util.resolvePath(a, base_dir, r.url);
                if (!fs_util.dirExists(io, dir)) continue;
                const candidates = [_][]const u8{
                    if (ex.version.len > 0) try std.fmt.allocPrint(a, "{s}-{s}.{s}", .{ ex.artifact, ex.version, ex.ext }) else "",
                    if (ex.version.len > 0) try std.fmt.allocPrint(a, "{s}-{s}.aar", .{ ex.artifact, ex.version }) else "",
                    if (ex.version.len > 0) try std.fmt.allocPrint(a, "{s}-{s}.jar", .{ ex.artifact, ex.version }) else "",
                    try std.fmt.allocPrint(a, "{s}.{s}", .{ ex.artifact, ex.ext }),
                    try std.fmt.allocPrint(a, "{s}.aar", .{ex.artifact}),
                    try std.fmt.allocPrint(a, "{s}.jar", .{ex.artifact}),
                };
                for (candidates) |cand| {
                    if (cand.len == 0) continue;
                    const full = try fs_util.path.join(a, &.{ dir, cand });
                    if (fs_util.fileExists(io, full)) {
                        try out.append(a, full);
                        return;
                    }
                }
            }
        },
        .project => {},
    }
}

fn readReleaseKeystoreProp(gpa: Allocator, io: Io, android_root: []const u8) !?[]u8 {
    const gp_path = try fs_util.path.join(gpa, &.{ android_root, "gradle.properties" });
    defer gpa.free(gp_path);
    const raw = fs_util.readFileAlloc(gpa, io, gp_path, 1024 * 1024) catch return null;
    defer gpa.free(raw);

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "MYAPP_UPLOAD_STORE_FILE=")) {
            const val = std.mem.trim(u8, line["MYAPP_UPLOAD_STORE_FILE=".len..], " \t\r");
            if (val.len > 0) return try gpa.dupe(u8, val);
        }
    }
    return null;
}

/// `projects.core.dataStore` -> `:core:data-store`.
fn resolveProjectAccessors(ws: *model.WorkspaceConfig, subprojects: []const model.SubprojectDecl) void {
    for (ws.projects.items) |*proj| {
        for (proj.dependencies.items) |*dep| {
            if (dep.target != .project or !std.mem.startsWith(u8, dep.target.project, "projects.")) continue;
            const wanted = dep.target.project["projects.".len..];
            for (subprojects) |sp| {
                if (accessorMatches(sp.gradle_path, wanted)) dep.target = .{ .project = sp.gradle_path };
            }
        }
    }
}

fn accessorMatches(gradle_path: []const u8, accessor: []const u8) bool {
    var i: usize = 0;
    for (std.mem.trim(u8, gradle_path, ":")) |c| {
        if (c == '-' or c == '_') continue;
        if (i >= accessor.len) return false;
        const want: u8 = if (c == ':') '.' else std.ascii.toLower(c);
        if (std.ascii.toLower(accessor[i]) != want) return false;
        i += 1;
    }
    return i == accessor.len;
}

fn finalizeProjectDefaults(a: Allocator, proj: *model.ProjectConfig) !void {
    for (proj.dependencies.items) |*dep| {
        if (dep.target != .external) continue;
        const ext = &dep.target.external;
        if (ext.version.len == 0 and std.mem.eql(u8, ext.group, "org.jetbrains.kotlin")) ext.version = proj.kotlinVersion();
    }
    // What these Gradle plugins add to a build without being asked.
    if (proj.hasPlugin(.kotlin_parcelize)) {
        try proj.dependencies.append(a, .{ .scope = .implementation, .target = .{ .external = .{
            .group = "org.jetbrains.kotlin",
            .artifact = "kotlin-parcelize-runtime",
            .version = proj.kotlinVersion(),
        } } });
    }
    if (proj.hasPlugin(.hilt)) {
        proj.android.ksp_args = try std.mem.concat(a, model.KeyValPair, &.{ proj.android.ksp_args, &.{
            .{ .key = "dagger.hilt.android.internal.disableAndroidSuperclassValidation", .val = "true" },
        } });
    }
    if (proj.plugins.items.len == 0) {
        try proj.addPlugin(a, .{ .kind = .java, .id = "java" });
    }
    if (proj.repositories.items.len == 0) {
        try proj.addRepo(a, model.RepoSpec.mavenCentral());
    }
}

fn loadEldragJson(
    ws: *model.WorkspaceConfig,
    io: Io,
    json_path: []const u8,
    diags: *diagnostics.DiagnosticBag,
) !void {
    const a = ws.alloc();
    const raw = try fs_util.readFileAlloc(ws.gpa, io, json_path, 16 * 1024 * 1024);
    defer ws.gpa.free(raw);

    const parsed = try std.json.parseFromSlice(JsonManifest, ws.gpa, raw, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    ws.root_name = try a.dupe(u8, parsed.value.name);
    ws.settings_file = try a.dupe(u8, json_path);
    ws.settings_sha256 = hash.sha256Bytes(raw);

    for (parsed.value.modules) |m| {
        const gpath = if (m.path) |mp|
            try model.normalizeProjectPath(a, mp)
        else if (parsed.value.modules.len == 1)
            try a.dupe(u8, ":")
        else
            try model.normalizeProjectPath(a, m.name);

        const mod_dir = if (m.dir) |md|
            try fs_util.resolvePath(a, ws.root_dir, md)
        else if (std.mem.eql(u8, gpath, ":"))
            ws.root_dir
        else blk: {
            const rel = try model.projectPathToRelDir(a, gpath);
            break :blk try fs_util.resolvePath(a, ws.root_dir, rel);
        };

        var proj: model.ProjectConfig = .{
            .path = gpath,
            .name = try a.dupe(u8, m.name),
            .dir = mod_dir,
            .group = try a.dupe(u8, m.group orelse parsed.value.group),
            .version = try a.dupe(u8, m.version orelse parsed.value.version),
            .source_file = ws.settings_file,
            .script_sha256 = ws.settings_sha256,
        };

        for (m.plugins) |pid| {
            try proj.addPlugin(a, .{
                .kind = model.PluginKind.fromId(pid),
                .id = try a.dupe(u8, pid),
                .version = if (m.kotlin_version) |kv| try a.dupe(u8, kv) else null,
            });
        }
        for (parsed.value.repositories) |ru| try addRepoFromString(a, &proj, ru);
        for (m.repositories) |ru| try addRepoFromString(a, &proj, ru);

        for (m.dependencies) |d| {
            const scope = model.DepScope.fromString(d.scope) orelse blk: {
                try diags.addFormatted(.warning, "MANIFEST_SCOPE", .{ .file = json_path }, null, null, "unknown dependency scope '{s}', defaulting to implementation", .{d.scope});
                break :blk .implementation;
            };
            if (d.project) |pr| {
                try proj.dependencies.append(a, .{
                    .scope = scope,
                    .target = .{ .project = try model.normalizeProjectPath(a, pr) },
                });
            } else if (d.coord) |c| {
                const ext = try model.parseCoordSpec(a, c);
                try proj.dependencies.append(a, .{
                    .scope = scope,
                    .target = .{ .external = ext },
                });
            }
        }

        if (m.java_release) |jr| proj.java.release = jr;
        if (m.kotlin_version) |kv| proj.kotlin.version = try a.dupe(u8, kv);
        if (m.kotlin_jvm_target) |kt| proj.kotlin.jvm_target = try a.dupe(u8, kt);
        if (m.main_class) |mc| proj.java.main_class = try a.dupe(u8, mc);

        for (m.custom_tasks) |ct| {
            const deps = try a.alloc([]const u8, ct.depends_on.len);
            for (ct.depends_on, 0..) |s, i| deps[i] = try a.dupe(u8, s);
            const argv = try a.alloc([]const u8, ct.argv.len);
            for (ct.argv, 0..) |s, i| argv[i] = try a.dupe(u8, s);
            const ins = try a.alloc([]const u8, ct.inputs.len);
            for (ct.inputs, 0..) |s, i| ins[i] = try a.dupe(u8, s);
            const outs = try a.alloc([]const u8, ct.outputs.len);
            for (ct.outputs, 0..) |s, i| outs[i] = try a.dupe(u8, s);

            try proj.custom_tasks.append(a, .{
                .name = try a.dupe(u8, ct.name),
                .depends_on = deps,
                .argv = argv,
                .inputs = ins,
                .outputs = outs,
            });
        }

        try finalizeProjectDefaults(a, &proj);
        try ws.projects.append(a, proj);
    }
}

fn addRepoFromString(a: Allocator, proj: *model.ProjectConfig, raw: []const u8) !void {
    if (std.mem.eql(u8, raw, "mavenCentral")) {
        try proj.addRepo(a, model.RepoSpec.mavenCentral());
    } else if (std.mem.eql(u8, raw, "mavenLocal")) {
        try proj.addRepo(a, model.RepoSpec.mavenLocal());
    } else if (std.mem.eql(u8, raw, "google")) {
        try proj.addRepo(a, model.RepoSpec.google());
    } else {
        try proj.addRepo(a, .{ .kind = .maven_url, .url = try a.dupe(u8, std.mem.trimEnd(u8, raw, "/")) });
    }
}

fn findFirstExisting(gpa: Allocator, io: Io, dir_path: []const u8, candidates: []const []const u8) !?[]u8 {
    for (candidates) |name| {
        const p = try fs_util.path.join(gpa, &.{ dir_path, name });
        if (fs_util.fileExists(io, p)) return p;
        gpa.free(p);
    }
    return null;
}

fn lastSegment(gradle_path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, gradle_path, ':')) |idx| {
        const tail = gradle_path[idx + 1 ..];
        if (tail.len > 0) return tail;
    }
    return gradle_path;
}

const JsonInspectAndroid = struct {
    namespace: ?[]const u8 = null,
    application_id: ?[]const u8 = null,
    compile_sdk: ?[]const u8 = null,
    min_sdk: ?[]const u8 = null,
    target_sdk: ?[]const u8 = null,
    build_tools_version: ?[]const u8 = null,
    ndk_version: ?[]const u8 = null,
    is_react_native: bool = false,
    has_release_keystore: bool = false,
};

const JsonInspectProject = struct {
    path: []const u8,
    name: []const u8,
    dir: []const u8,
    group: []const u8,
    version: []const u8,
    plugins: []const []const u8,
    repositories: []const []const u8,
    dependencies: []const []const u8,
    main_class: ?[]const u8,
    android: ?JsonInspectAndroid = null,
    compat_issues_count: usize,
};

const JsonInspectWorkspace = struct {
    root_name: []const u8,
    root_dir: []const u8,
    rn_root_dir: ?[]const u8 = null,
    settings_file: ?[]const u8,
    projects: []const JsonInspectProject,
};

pub fn serializeWorkspaceJson(gpa: Allocator, ws: *const model.WorkspaceConfig) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var jprojs = try a.alloc(JsonInspectProject, ws.projects.items.len);
    for (ws.projects.items, 0..) |p, i| {
        const plugins = try a.alloc([]const u8, p.plugins.items.len);
        for (p.plugins.items, 0..) |pl, j| plugins[j] = pl.id;

        const repos = try a.alloc([]const u8, p.repositories.items.len);
        for (p.repositories.items, 0..) |r, j| repos[j] = r.url;

        const deps = try a.alloc([]const u8, p.dependencies.items.len);
        for (p.dependencies.items, 0..) |d, j| {
            deps[j] = switch (d.target) {
                .project => |pr| try std.fmt.allocPrint(a, "{s} project({s})", .{ d.scope.label(), pr }),
                .external => |ex| try std.fmt.allocPrint(a, "{s} {s}:{s}:{s}", .{ d.scope.label(), ex.group, ex.artifact, ex.version }),
                .local_file => |lf| try std.fmt.allocPrint(a, "{s} files({s})", .{ d.scope.label(), lf }),
                .local_file_tree => |ft| try std.fmt.allocPrint(a, "{s} fileTree({s})", .{ d.scope.label(), ft.dir }),
            };
        }

        jprojs[i] = .{
            .path = p.path,
            .name = p.name,
            .dir = p.dir,
            .group = p.group,
            .version = p.version,
            .plugins = plugins,
            .repositories = repos,
            .dependencies = deps,
            .main_class = p.java.main_class,
            .android = if (p.isAndroid() or p.android.is_react_native) .{
                .namespace = p.android.namespace,
                .application_id = p.android.application_id,
                .compile_sdk = p.android.compile_sdk,
                .min_sdk = p.android.min_sdk,
                .target_sdk = p.android.target_sdk,
                .build_tools_version = p.android.build_tools_version,
                .ndk_version = p.android.ndk_version,
                .is_react_native = p.android.is_react_native,
                .has_release_keystore = p.android.has_release_keystore,
            } else null,
            .compat_issues_count = p.compat_issues.items.len,
        };
    }

    const payload: JsonInspectWorkspace = .{
        .root_name = ws.root_name,
        .root_dir = ws.root_dir,
        .rn_root_dir = ws.rn_root_dir,
        .settings_file = ws.settings_file,
        .projects = jprojs,
    };

    return std.json.Stringify.valueAlloc(gpa, payload, .{ .whitespace = .indent_2 });
}

test "loadWorkspace loads multi-module Gradle workspace and propagates subprojects blocks" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const settings_p = try fs_util.path.join(gpa, &.{ base, "settings.gradle.kts" });
    defer gpa.free(settings_p);
    try fs_util.writeFileAtomic(gpa, io, settings_p,
        \\rootProject.name = "multi-demo"
        \\include(":core", ":app")
    );

    const root_build = try fs_util.path.join(gpa, &.{ base, "build.gradle.kts" });
    defer gpa.free(root_build);
    try fs_util.writeFileAtomic(gpa, io, root_build,
        \\subprojects {
        \\    group = "dev.eldrag"
        \\    version = "0.5.0"
        \\    repositories { mavenCentral() }
        \\}
    );

    const core_build = try fs_util.path.join(gpa, &.{ base, "core", "build.gradle.kts" });
    defer gpa.free(core_build);
    try fs_util.writeFileAtomic(gpa, io, core_build,
        \\plugins { `java-library` }
    );

    const app_build = try fs_util.path.join(gpa, &.{ base, "app", "build.gradle.kts" });
    defer gpa.free(app_build);
    try fs_util.writeFileAtomic(gpa, io, app_build,
        \\plugins {
        \\    application
        \\    kotlin("jvm") version "2.1.20"
        \\}
        \\dependencies {
        \\    implementation(project(":core"))
        \\}
        \\application {
        \\    mainClass.set("dev.eldrag.AppKt")
        \\}
    );

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();

    var ws = try loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    try testing.expectEqualStrings("multi-demo", ws.root_name);
    try testing.expectEqual(@as(usize, 2), ws.projects.items.len);

    const core = ws.findProject(":core").?;
    try testing.expectEqualStrings("dev.eldrag", core.group);
    try testing.expectEqualStrings("0.5.0", core.version);
    try testing.expect(core.hasPlugin(.java_library));

    const app = ws.findProject("app").?;
    try testing.expect(app.hasKotlin());
    try testing.expectEqualStrings("dev.eldrag.AppKt", app.java.main_class.?);

    const json = try serializeWorkspaceJson(gpa, &ws);
    defer gpa.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"multi-demo\"") != null);
}

test "loadWorkspace discovers React Native android/ subdirectory and resolves rootProject.ext" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const pkg_p = try fs_util.path.join(gpa, &.{ base, "package.json" });
    defer gpa.free(pkg_p);
    try fs_util.writeFileAtomic(gpa, io, pkg_p, "{\"name\": \"RnApp\", \"dependencies\": {\"react-native\": \"0.80.0\"}}\n");

    const settings_p = try fs_util.path.join(gpa, &.{ base, "android", "settings.gradle" });
    defer gpa.free(settings_p);
    try fs_util.writeFileAtomic(gpa, io, settings_p,
        \\rootProject.name = 'RnApp'
        \\include ':app'
    );

    const root_b = try fs_util.path.join(gpa, &.{ base, "android", "build.gradle" });
    defer gpa.free(root_b);
    try fs_util.writeFileAtomic(gpa, io, root_b,
        \\buildscript {
        \\    ext {
        \\        compileSdkVersion = 36
        \\        minSdkVersion = 24
        \\        ndkVersion = "27.1.12297006"
        \\    }
        \\}
        \\apply plugin: "com.facebook.react.rootproject"
    );

    const app_b = try fs_util.path.join(gpa, &.{ base, "android", "app", "build.gradle" });
    defer gpa.free(app_b);
    try fs_util.writeFileAtomic(gpa, io, app_b,
        \\apply plugin: "com.android.application"
        \\apply plugin: "org.jetbrains.kotlin.android"
        \\apply plugin: "com.facebook.react"
        \\react { autolinkLibrariesWithApp() }
        \\android {
        \\    compileSdk rootProject.ext.compileSdkVersion
        \\    ndkVersion rootProject.ext.ndkVersion
        \\    namespace "com.demo.rn"
        \\    defaultConfig {
        \\        applicationId "com.demo.rn"
        \\        minSdkVersion rootProject.ext.minSdkVersion
        \\    }
        \\}
    );

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();

    var ws = try loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    try testing.expect(ws.rn_root_dir != null);
    const app = ws.findProject(":app").?;
    try testing.expect(app.isAndroid());
    try testing.expect(app.android.is_react_native);
    try testing.expectEqualStrings("36", app.android.compile_sdk.?);
    try testing.expectEqualStrings("24", app.android.min_sdk.?);
    try testing.expectEqualStrings("27.1.12297006", app.android.ndk_version.?);
    try testing.expect(!app.android.has_release_keystore);

    const android_dir = try fs_util.path.join(gpa, &.{ base, "android" });
    defer gpa.free(android_dir);
    var diags_sub = diagnostics.DiagnosticBag.init(gpa);
    defer diags_sub.deinit();
    var ws_sub = try loadWorkspace(gpa, io, android_dir, &diags_sub, null);
    defer ws_sub.deinit();
    try testing.expect(ws_sub.rn_root_dir != null);
    try testing.expectEqualStrings(base, ws_sub.rn_root_dir.?);
}

test "dependencies under an if keep only the branch that gradle.properties selects" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const script =
        \\plugins { id 'java' }
        \\dependencies {
        \\    if (hermesEnabled.toBoolean()) {
        \\        implementation "org.example:hermes:1.0"
        \\    } else {
        \\        implementation "org.example:jsc:1.0"
        \\    }
        \\    if (project.hasProperty("unset")) {
        \\        implementation "org.example:unset:1.0"
        \\    }
        \\}
    ;
    const path = try fs_util.path.join(testing.allocator, &.{ base, "build.gradle" });
    defer testing.allocator.free(path);
    try fs_util.writeFileAtomic(testing.allocator, testing.io, path, script);
    const props = try fs_util.path.join(testing.allocator, &.{ base, "gradle.properties" });
    defer testing.allocator.free(props);

    for ([_]struct { value: []const u8, want: []const u8 }{
        .{ .value = "true", .want = "hermes" },
        .{ .value = "false", .want = "jsc" },
    }) |case| {
        const text = try std.fmt.allocPrint(testing.allocator, "hermesEnabled={s}\n", .{case.value});
        defer testing.allocator.free(text);
        try fs_util.writeFileAtomic(testing.allocator, testing.io, props, text);
        var diags = diagnostics.DiagnosticBag.init(testing.allocator);
        defer diags.deinit();
        var ws = try loadWorkspace(testing.allocator, testing.io, base, &diags, null);
        defer ws.deinit();
        const deps = ws.projects.items[0].dependencies.items;
        try testing.expectEqual(@as(usize, 1), deps.len);
        try testing.expectEqualStrings(case.want, deps[0].target.external.artifact);
    }
}

test "loadWorkspaceWithProps supports -P overrides, apply from, ext propagation, and includeBuild substitution" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_][2][]const u8{
        .{ "gradle.properties", "libVer=1.0.0\nuseAlt=false\n" },
        .{ "settings.gradle.kts", "rootProject.name = \"root-app\"\ninclude(\":app\")\nincludeBuild(\"shared-comp\")\n" },
        .{ "gradle/common.gradle.kts", "dependencies {\n  implementation(\"org.example:from-applied:$libVer\")\n}\n" },
        .{ "build.gradle.kts", "ext {\n  sharedTag = \"v2\"\n}\n" },
        .{ "app/build.gradle.kts",
            \\plugins { application }
            \\apply(from = "$rootDir/gradle/common.gradle.kts")
            \\dependencies {
            \\    implementation("dev.comp:helper:0.1.0")
            \\    if (useAlt.toBoolean()) {
            \\        implementation("org.example:alt:$sharedTag")
            \\    }
            \\}
        },
        .{ "shared-comp/settings.gradle.kts", "rootProject.name = \"helper\"\n" },
        .{ "shared-comp/build.gradle.kts", "plugins { `java-library` }\ngroup = \"dev.comp\"\nversion = \"0.1.0\"\n" },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    const props = [_]model.KeyValPair{
        .{ .key = "libVer", .val = "9.9.9" },
        .{ .key = "useAlt", .val = "true" },
    };
    var ws = try loadWorkspaceWithProps(gpa, io, base, &diags, null, &props);
    defer ws.deinit();

    const app = ws.findProject(":app").?;
    try testing.expectEqual(@as(usize, 3), app.dependencies.items.len);
    // 1. Substituted from includeBuild("shared-comp")
    try testing.expect(app.dependencies.items[0].target == .project);
    try testing.expectEqualStrings(":helper", app.dependencies.items[0].target.project);
    // 2. Conditional dep enabled via -P useAlt=true and interpolated with root ext
    try testing.expectEqualStrings("alt", app.dependencies.items[1].target.external.artifact);
    try testing.expectEqualStrings("v2", app.dependencies.items[1].target.external.version);
    // 3. From applied script with -P override (merged after main script body)
    try testing.expectEqualStrings("from-applied", app.dependencies.items[2].target.external.artifact);
    try testing.expectEqualStrings("9.9.9", app.dependencies.items[2].target.external.version);

    // Changing applied script must change app script_sha256
    const sha_before = app.script_sha256;
    const common_p = try fs_util.path.join(gpa, &.{ base, "gradle/common.gradle.kts" });
    defer gpa.free(common_p);
    try fs_util.writeFileAtomic(gpa, io, common_p, "dependencies {\n  implementation(\"org.example:changed:$libVer\")\n}\n");
    var ws2 = try loadWorkspaceWithProps(gpa, io, base, &diags, null, &props);
    defer ws2.deinit();
    try testing.expect(!std.mem.eql(u8, &sha_before, &ws2.findProject(":app").?.script_sha256));
}

test "Wave 4 .properties continuations/escapes, multi-catalog bundles, init scripts, and project substitutions" {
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

    const props_p = try fs_util.path.join(a, &.{ base, "test.properties" });
    try fs_util.writeFileAtomic(gpa, io, props_p, "greeting=hello \\\n  world\\!\nuni=\\u0041B\n");
    var pmap = std.StringHashMap([]const u8).init(a);
    loadPropsIntoMap(a, gpa, io, props_p, &pmap);
    try testing.expectEqualStrings("hello world!", pmap.get("greeting").?);
    try testing.expectEqualStrings("AB", pmap.get("uni").?);

    const ws_files = [_]struct { []const u8, []const u8 }{
        .{ "settings.gradle.kts", "rootProject.name = \"w4-ws\"\ninclude(\":app\", \":real\")\n" },
        .{ "gradle/testLibs.versions.toml",
            \\[libraries]
            \\a = "org.ex:a:1.0"
            \\b = "org.ex:b:1.0"
            \\[bundles]
            \\pair = ["a", "b"]
        },
        .{ "init.gradle.kts", "allprojects { repositories { mavenLocal() } }\n" },
        .{ "real/build.gradle.kts", "plugins { java }\n" },
        .{ "app/build.gradle.kts",
            \\plugins { java }
            \\configurations.all {
            \\  resolutionStrategy {
            \\    dependencySubstitution {
            \\      substitute(module("org.ex:a")).using(project(":real"))
            \\    }
            \\  }
            \\}
            \\dependencies {
            \\  implementation(testLibs.bundles.pair)
            \\}
        },
    };
    for (ws_files) |f| {
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ base, f[0] }), f[1]);
    }
    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try loadWorkspaceWithOptions(gpa, io, base, &diags, null, &.{}, &.{"init.gradle.kts"});
    defer ws.deinit();
    const app = ws.findProject(":app").?;
    try testing.expectEqual(@as(usize, 2), app.dependencies.items.len);
    try testing.expect(app.dependencies.items[0].target == .project);
    try testing.expectEqualStrings(":real", app.dependencies.items[0].target.project);
    try testing.expectEqual(model.RepoKind.maven_local, app.repositories.items[0].kind);
}

test "loadWorkspace applies root subprojects Action plugin patches and sqldelight version" {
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

    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"nano\"\ninclude(\":data\", \":app\")\n" },
        .{ "gradle/libs.versions.toml",
            \\[versions]
            \\sqldelight = "2.4.1"
            \\[libraries]
            \\android-desugar = "com.android.tools:desugar_jdk_libs:2.1.5"
            \\[plugins]
            \\android-application = { id = "com.android.application", version = "9.5.3" }
            \\android-library = { id = "com.android.library", version = "9.5.3" }
            \\sqldelight = { id = "app.cash.sqldelight", version.ref = "sqldelight" }
        },
        .{ "build.gradle.kts",
            \\plugins {
            \\    alias(libs.plugins.android.application) apply false
            \\    alias(libs.plugins.android.library) apply false
            \\    alias(libs.plugins.sqldelight) apply false
            \\}
            \\subprojects {
            \\    val setup = Action<Plugin<*>> {
            \\        extensions.configure<CommonExtension> {
            \\            compileSdk { version = release(37) { minorApiLevel = 2 } }
            \\            defaultConfig.minSdk = 26
            \\        }
            \\        dependencies.add("coreLibraryDesugaring", rootProject.libs.android.desugar)
            \\    }
            \\    plugins.withId("com.android.library", setup)
            \\    plugins.withId("com.android.application", setup)
            \\}
        },
        .{ "data/build.gradle.kts",
            \\plugins {
            \\    alias(libs.plugins.android.library)
            \\    alias(libs.plugins.sqldelight)
            \\}
            \\android { namespace = "app.nano.data" }
            \\sqldelight {
            \\    databases {
            \\        create("Database") { packageName = "app.nano.data.db" }
            \\    }
            \\}
        },
        .{ "app/build.gradle.kts",
            \\plugins { alias(libs.plugins.android.application) }
            \\android {
            \\    namespace = "app.nano"
            \\    defaultConfig { targetSdk = 36 }
            \\}
        },
    };
    for (files) |f| {
        try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ base, f[0] }), f[1]);
    }
    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    const data_p = ws.findProject(":data").?;
    try testing.expectEqualStrings("37.2", data_p.android.compile_sdk.?);
    try testing.expectEqualStrings("26", data_p.android.min_sdk.?);
    try testing.expectEqualStrings("2.4.1", data_p.android.sqldelight_version.?);
    try testing.expectEqual(@as(usize, 1), data_p.android.sqldelight_databases.len);
    const app_p = ws.findProject(":app").?;
    try testing.expectEqualStrings("37.2", app_p.android.compile_sdk.?);
    try testing.expectEqualStrings("26", app_p.android.min_sdk.?);
    try testing.expectEqualStrings("36", app_p.android.target_sdk.?);
}
