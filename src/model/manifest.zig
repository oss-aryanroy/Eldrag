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
    var ws = try loadWorkspaceUnconditioned(gpa, io, project_dir, diags);
    errdefer ws.deinit();
    const a = ws.arena.allocator();
    for (ws.projects.items) |*proj| {
        const ctx: signing.Context = .{ .io = io, .env = env, .root_dir = ws.root_dir, .module_dir = proj.dir };
        var kept: usize = 0;
        for (proj.dependencies.items) |dep| {
            if (dep.condition) |c| if (!try signing.holds(a, ctx, c)) continue;
            proj.dependencies.items[kept] = dep;
            kept += 1;
        }
        proj.dependencies.shrinkRetainingCapacity(kept);
    }
    return ws;
}

fn loadWorkspaceUnconditioned(
    gpa: Allocator,
    io: Io,
    project_dir: []const u8,
    diags: *diagnostics.DiagnosticBag,
) !model.WorkspaceConfig {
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
    var ws = try model.WorkspaceConfig.init(gpa, root_basename, abs_root);
    errdefer ws.deinit();
    const a = ws.alloc();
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

    const toml_path = try fs_util.path.join(gpa, &.{ abs_root, "gradle", "libs.versions.toml" });
    defer gpa.free(toml_path);
    var catalog_opt: ?version_catalog.VersionCatalog = null;
    if (fs_util.readFileAlloc(gpa, io, toml_path, 4 * 1024 * 1024) catch null) |toml_raw| {
        defer gpa.free(toml_raw);
        catalog_opt = try version_catalog.parse(a, toml_raw);
    }
    const cat_ptr: ?*const version_catalog.VersionCatalog = if (catalog_opt) |*c| c else null;

    const root_build_path = try findFirstExisting(gpa, io, abs_root, &.{ "build.gradle.kts", "build.gradle" });
    defer if (root_build_path) |bp| gpa.free(bp);

    var root_parsed = gradle_parser.ParsedBuildScript.init(a);
    var root_sha: [64]u8 = @splat('0');
    if (root_build_path) |bp| {
        const raw = try fs_util.readFileAlloc(gpa, io, bp, 16 * 1024 * 1024);
        defer gpa.free(raw);
        root_sha = hash.sha256Bytes(raw);
        root_parsed = try gradle_parser.parseBuildScriptWithCatalog(a, raw, bp, cat_ptr, diags);
    }

    var ext_it = root_parsed.ext_vars.iterator();
    while (ext_it.next()) |kv| {
        try ws.ext_vars.put(kv.key_ptr.*, kv.value_ptr.*);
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
        for (settings_model.shared_repos.items) |r| try proj.addRepo(a, r);
        for (root_parsed.compat_issues.items) |ci| try proj.compat_issues.append(a, ci);
        for (settings_model.compat_issues.items) |ci| try proj.compat_issues.append(a, ci);

        resolveAndroidMetadata(gpa, io, &ws, &proj, release_store_prop, cat_ptr);
        try finalizeProjectDefaults(a, &proj);
        try ws.projects.append(a, proj);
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
            const sub_parsed = try gradle_parser.parseBuildScriptWithCatalog(a, raw, sb, cat_ptr, diags);
            try proj.applyPatch(a, &sub_parsed.project_patch);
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
    if (release_store_prop) |store_name| {
        const ks_path = fs_util.resolvePath(gpa, proj.dir, store_name) catch return;
        defer gpa.free(ks_path);
        if (fs_util.fileExists(io, ks_path)) {
            proj.android.has_release_keystore = true;
        }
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
    try fs_util.writeFileAtomic(gpa, io, pkg_p, "{\"name\": \"RnApp\"}\n");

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
