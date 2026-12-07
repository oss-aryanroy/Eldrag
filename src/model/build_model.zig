const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostics = @import("../diagnostics.zig");

pub const PluginKind = enum {
    java,
    java_library,
    application,
    kotlin_jvm,
    kotlin_android,
    kotlin_compose,
    ksp,
    groovy,
    android_app,
    android_lib,
    android_test,
    baselineprofile,
    react_native,
    google_services,
    firebase_crashlytics,
    unknown,

    pub fn label(self: PluginKind) []const u8 {
        return switch (self) {
            .java => "java",
            .java_library => "java-library",
            .application => "application",
            .kotlin_jvm => "org.jetbrains.kotlin.jvm",
            .kotlin_android => "org.jetbrains.kotlin.android",
            .kotlin_compose => "org.jetbrains.kotlin.plugin.compose",
            .ksp => "com.google.devtools.ksp",
            .groovy => "groovy",
            .android_app => "com.android.application",
            .android_lib => "com.android.library",
            .android_test => "com.android.test",
            .baselineprofile => "androidx.baselineprofile",
            .react_native => "com.facebook.react",
            .google_services => "com.google.gms.google-services",
            .firebase_crashlytics => "com.google.firebase.crashlytics",
            .unknown => "unknown",
        };
    }

    pub fn fromId(id: []const u8) PluginKind {
        if (std.mem.eql(u8, id, "java")) return .java;
        if (std.mem.eql(u8, id, "java-library")) return .java_library;
        if (std.mem.eql(u8, id, "application")) return .application;
        if (std.mem.eql(u8, id, "groovy")) return .groovy;
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.jvm") or std.mem.eql(u8, id, "kotlin-jvm") or std.mem.eql(u8, id, "kotlin")) {
            return .kotlin_jvm;
        }
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.android") or std.mem.eql(u8, id, "kotlin-android")) {
            return .kotlin_android;
        }
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.plugin.compose")) return .kotlin_compose;
        if (std.mem.eql(u8, id, "com.google.devtools.ksp")) return .ksp;
        if (std.mem.eql(u8, id, "com.android.application")) return .android_app;
        if (std.mem.eql(u8, id, "com.android.library")) return .android_lib;
        if (std.mem.eql(u8, id, "com.android.test")) return .android_test;
        if (std.mem.eql(u8, id, "androidx.baselineprofile")) return .baselineprofile;
        if (std.mem.eql(u8, id, "com.facebook.react") or
            std.mem.eql(u8, id, "com.facebook.react.rootproject") or
            std.mem.eql(u8, id, "com.facebook.react.settings"))
        {
            return .react_native;
        }
        if (std.mem.eql(u8, id, "com.google.gms.google-services")) return .google_services;
        if (std.mem.eql(u8, id, "com.google.firebase.crashlytics")) return .firebase_crashlytics;
        return .unknown;
    }
};

pub const PluginSpec = struct {
    kind: PluginKind,
    id: []const u8,
    version: ?[]const u8 = null,
};

pub const RepoKind = enum {
    maven_central,
    maven_local,
    google,
    maven_url,

    pub fn label(self: RepoKind) []const u8 {
        return switch (self) {
            .maven_central => "mavenCentral",
            .maven_local => "mavenLocal",
            .google => "google",
            .maven_url => "maven",
        };
    }
};

pub const RepoSpec = struct {
    kind: RepoKind,
    url: []const u8,

    pub fn mavenCentral() RepoSpec {
        return .{ .kind = .maven_central, .url = "https://repo1.maven.org/maven2" };
    }

    pub fn google() RepoSpec {
        return .{ .kind = .google, .url = "https://dl.google.com/dl/android/maven2" };
    }

    pub fn mavenLocal() RepoSpec {
        return .{ .kind = .maven_local, .url = "local" };
    }
};

pub const DepScope = enum {
    implementation,
    api,
    compile_only,
    runtime_only,
    debug_implementation,
    release_implementation,
    ksp,
    baseline_profile,
    test_implementation,
    test_compile_only,
    test_runtime_only,

    pub fn label(self: DepScope) []const u8 {
        return switch (self) {
            .implementation => "implementation",
            .api => "api",
            .compile_only => "compileOnly",
            .runtime_only => "runtimeOnly",
            .debug_implementation => "debugImplementation",
            .release_implementation => "releaseImplementation",
            .ksp => "ksp",
            .baseline_profile => "baselineProfile",
            .test_implementation => "testImplementation",
            .test_compile_only => "testCompileOnly",
            .test_runtime_only => "testRuntimeOnly",
        };
    }

    pub fn fromString(s: []const u8) ?DepScope {
        if (std.mem.eql(u8, s, "implementation") or std.mem.eql(u8, s, "compile")) return .implementation;
        if (std.mem.eql(u8, s, "api")) return .api;
        if (std.mem.eql(u8, s, "compileOnly") or std.mem.eql(u8, s, "provided")) return .compile_only;
        if (std.mem.eql(u8, s, "runtimeOnly") or std.mem.eql(u8, s, "runtime")) return .runtime_only;
        if (std.mem.eql(u8, s, "debugImplementation")) return .debug_implementation;
        if (std.mem.eql(u8, s, "releaseImplementation")) return .release_implementation;
        if (std.mem.eql(u8, s, "ksp")) return .ksp;
        if (std.mem.eql(u8, s, "baselineProfile")) return .baseline_profile;
        if (std.mem.eql(u8, s, "testImplementation") or std.mem.eql(u8, s, "testCompile")) return .test_implementation;
        if (std.mem.eql(u8, s, "testCompileOnly")) return .test_compile_only;
        if (std.mem.eql(u8, s, "testRuntimeOnly") or std.mem.eql(u8, s, "testRuntime")) return .test_runtime_only;
        return null;
    }

    pub fn isTest(self: DepScope) bool {
        return switch (self) {
            .test_implementation, .test_compile_only, .test_runtime_only => true,
            else => false,
        };
    }

    pub fn isMainCompile(self: DepScope) bool {
        return switch (self) {
            .implementation, .api, .compile_only => true,
            else => false,
        };
    }

    pub fn isMainRuntime(self: DepScope) bool {
        return switch (self) {
            .implementation, .api, .runtime_only => true,
            else => false,
        };
    }

    pub fn isTestCompile(self: DepScope) bool {
        return switch (self) {
            .implementation, .api, .test_implementation, .test_compile_only => true,
            else => false,
        };
    }

    pub fn isTestRuntime(self: DepScope) bool {
        return switch (self) {
            .implementation, .api, .runtime_only, .test_implementation, .test_runtime_only => true,
            else => false,
        };
    }
};

pub const Exclusion = struct {
    group: ?[]const u8 = null,
    module: ?[]const u8 = null,
};

pub const ExternalDep = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
    classifier: ?[]const u8 = null,
    ext: []const u8 = "jar",
    is_platform: bool = false,
    exclusions: []const Exclusion = &.{},
};

pub const DependencyTarget = union(enum) {
    external: ExternalDep,
    project: []const u8,
};

pub const DependencyDecl = struct {
    scope: DepScope,
    target: DependencyTarget,
};

pub const JavaConfig = struct {
    source_compat: ?[]const u8 = null,
    target_compat: ?[]const u8 = null,
    release: ?u16 = null,
    main_class: ?[]const u8 = null,
    default_jvm_args: []const []const u8 = &.{},
    test_jvm_args: []const []const u8 = &.{},
};

pub const KotlinConfig = struct {
    jvm_target: ?[]const u8 = null,
    jvm_default: ?[]const u8 = null,
    version: ?[]const u8 = null,
};

pub const KeyValPair = struct {
    key: []const u8,
    val: []const u8,
};

pub const BuildConfigEntry = struct {
    type_name: []const u8,
    name: []const u8,
    value_expr: []const u8,
};

/// Where a signing value comes from. It is looked up only when signing.
pub const ValueRef = struct {
    from: enum { literal, gradle_property, env, properties_file },
    /// The literal itself, the property or environment variable name, or the key within `file`.
    key: []const u8,
    file: []const u8 = "",
    file_from_root: bool = false,
};

/// One `signingConfigs` entry. Left out of `inspect --json`, since a script may hold literal passwords.
pub const SigningConfig = struct {
    name: []const u8,
    store_file: ?ValueRef = null,
    store_from_root: bool = false,
    store_password: ?ValueRef = null,
    key_alias: ?ValueRef = null,
    key_password: ?ValueRef = null,
};

pub const AndroidConfig = struct {
    namespace: ?[]const u8 = null,
    application_id: ?[]const u8 = null,
    compile_sdk: ?[]const u8 = null,
    min_sdk: ?[]const u8 = null,
    target_sdk: ?[]const u8 = null,
    version_code: ?u32 = null,
    version_name: ?[]const u8 = null,
    build_tools_version: ?[]const u8 = null,
    ndk_version: ?[]const u8 = null,
    has_release_keystore: bool = false,
    signing_configs: []const SigningConfig = &.{},
    /// The `signingConfigs` name each build type points at.
    release_signing: ?[]const u8 = null,
    debug_signing: ?[]const u8 = null,
    is_react_native: bool = false,
    minify_enabled_release: ?bool = null,
    shrink_resources_release: ?bool = null,
    proguard_files: []const []const u8 = &.{},
    ksp_version: ?[]const u8 = null,
    ksp_args: []const KeyValPair = &.{},
    cmake_path: ?[]const u8 = null,
    abi_filters: []const []const u8 = &.{},
    compose_enabled: bool = false,
    build_config_enabled: bool = false,
    prefab_enabled: bool = false,
    manifest_placeholders: []const KeyValPair = &.{},
    debug_manifest_placeholders: []const KeyValPair = &.{},
    debug_application_id_suffix: ?[]const u8 = null,
    build_config_fields: []const BuildConfigEntry = &.{},
};

pub const CustomTaskSpec = struct {
    name: []const u8,
    depends_on: []const []const u8 = &.{},
    argv: []const []const u8 = &.{},
    inputs: []const []const u8 = &.{},
    outputs: []const []const u8 = &.{},
};

pub const CompatIssue = struct {
    tier: diagnostics.CompatTier,
    code: []const u8,
    message: []const u8,
    file: []const u8,
    line: u32,
    col: u32,
};

pub const ProjectPatch = struct {
    group: ?[]const u8 = null,
    version: ?[]const u8 = null,
    plugins: std.ArrayList(PluginSpec) = .empty,
    repositories: std.ArrayList(RepoSpec) = .empty,
    dependencies: std.ArrayList(DependencyDecl) = .empty,
    java: JavaConfig = .{},
    kotlin: KotlinConfig = .{},
    android: AndroidConfig = .{},
    use_junit_platform: bool = false,

    pub fn addPlugin(self: *ProjectPatch, alloc: Allocator, p: PluginSpec) !void {
        for (self.plugins.items) |*existing| {
            if (std.mem.eql(u8, existing.id, p.id)) {
                if (existing.version == null and p.version != null) {
                    existing.version = p.version;
                }
                return;
            }
        }
        try self.plugins.append(alloc, p);
    }

    pub fn addRepo(self: *ProjectPatch, alloc: Allocator, r: RepoSpec) !void {
        for (self.repositories.items) |existing| {
            if (existing.kind == r.kind and std.mem.eql(u8, existing.url, r.url)) return;
        }
        try self.repositories.append(alloc, r);
    }
};

pub const ProjectConfig = struct {
    path: []const u8,
    name: []const u8,
    dir: []const u8,
    group: []const u8 = "",
    version: []const u8 = "0.1.0",
    has_explicit_version: bool = false,
    plugins: std.ArrayList(PluginSpec) = .empty,
    repositories: std.ArrayList(RepoSpec) = .empty,
    dependencies: std.ArrayList(DependencyDecl) = .empty,
    java: JavaConfig = .{},
    kotlin: KotlinConfig = .{},
    android: AndroidConfig = .{},
    custom_tasks: std.ArrayList(CustomTaskSpec) = .empty,
    use_junit_platform: bool = false,
    source_file: ?[]const u8 = null,
    script_sha256: [64]u8 = @splat('0'),
    compat_issues: std.ArrayList(CompatIssue) = .empty,

    pub fn hasPlugin(self: *const ProjectConfig, kind: PluginKind) bool {
        for (self.plugins.items) |p| {
            if (p.kind == kind) return true;
        }
        return false;
    }

    pub fn isAndroid(self: *const ProjectConfig) bool {
        return self.hasPlugin(.android_app) or self.hasPlugin(.android_lib);
    }

    pub fn hasKotlin(self: *const ProjectConfig) bool {
        return self.hasPlugin(.kotlin_jvm) or
            self.hasPlugin(.kotlin_android) or
            self.hasPlugin(.kotlin_compose) or
            self.hasPlugin(.ksp);
    }

    pub fn hasJava(self: *const ProjectConfig) bool {
        return self.hasPlugin(.java) or
            self.hasPlugin(.java_library) or
            self.hasPlugin(.application) or
            self.hasPlugin(.kotlin_jvm) or
            self.hasPlugin(.groovy);
    }

    pub fn hasApplication(self: *const ProjectConfig) bool {
        return self.hasPlugin(.application) or self.java.main_class != null;
    }

    pub fn addPlugin(self: *ProjectConfig, alloc: Allocator, p: PluginSpec) !void {
        for (self.plugins.items) |*existing| {
            if (std.mem.eql(u8, existing.id, p.id)) {
                if (existing.version == null and p.version != null) {
                    existing.version = p.version;
                }
                return;
            }
        }
        try self.plugins.append(alloc, p);
    }

    pub fn addRepo(self: *ProjectConfig, alloc: Allocator, r: RepoSpec) !void {
        for (self.repositories.items) |existing| {
            if (existing.kind == r.kind and std.mem.eql(u8, existing.url, r.url)) return;
        }
        try self.repositories.append(alloc, r);
    }

    pub fn applyPatch(self: *ProjectConfig, alloc: Allocator, patch: *const ProjectPatch) !void {
        if (self.group.len == 0) {
            if (patch.group) |g| self.group = g;
        }
        if (std.mem.eql(u8, self.version, "0.1.0")) {
            if (patch.version) |v| {
                self.version = v;
                self.has_explicit_version = true;
            }
        }
        for (patch.plugins.items) |p| try self.addPlugin(alloc, p);
        for (patch.repositories.items) |r| try self.addRepo(alloc, r);
        for (patch.dependencies.items) |d| try self.dependencies.append(alloc, d);
        if (self.java.source_compat == null) self.java.source_compat = patch.java.source_compat;
        if (self.java.target_compat == null) self.java.target_compat = patch.java.target_compat;
        if (self.java.release == null) self.java.release = patch.java.release;
        if (self.java.main_class == null) self.java.main_class = patch.java.main_class;
        if (self.java.default_jvm_args.len == 0 and patch.java.default_jvm_args.len > 0) self.java.default_jvm_args = patch.java.default_jvm_args;
        if (self.java.test_jvm_args.len == 0 and patch.java.test_jvm_args.len > 0) self.java.test_jvm_args = patch.java.test_jvm_args;
        if (self.kotlin.jvm_target == null) self.kotlin.jvm_target = patch.kotlin.jvm_target;
        if (self.kotlin.jvm_default == null) self.kotlin.jvm_default = patch.kotlin.jvm_default;
        if (self.kotlin.version == null) self.kotlin.version = patch.kotlin.version;
        if (self.android.namespace == null) self.android.namespace = patch.android.namespace;
        if (self.android.application_id == null) self.android.application_id = patch.android.application_id;
        if (self.android.compile_sdk == null) self.android.compile_sdk = patch.android.compile_sdk;
        if (self.android.min_sdk == null) self.android.min_sdk = patch.android.min_sdk;
        if (self.android.target_sdk == null) self.android.target_sdk = patch.android.target_sdk;
        if (self.android.version_code == null) self.android.version_code = patch.android.version_code;
        if (self.android.version_name == null) self.android.version_name = patch.android.version_name;
        if (self.android.build_tools_version == null) self.android.build_tools_version = patch.android.build_tools_version;
        if (self.android.ndk_version == null) self.android.ndk_version = patch.android.ndk_version;
        if (patch.android.has_release_keystore) self.android.has_release_keystore = true;
        if (patch.android.signing_configs.len > 0) self.android.signing_configs = patch.android.signing_configs;
        if (patch.android.release_signing) |v| self.android.release_signing = v;
        if (patch.android.debug_signing) |v| self.android.debug_signing = v;
        if (patch.android.is_react_native) self.android.is_react_native = true;
        if (self.android.minify_enabled_release == null) self.android.minify_enabled_release = patch.android.minify_enabled_release;
        if (self.android.shrink_resources_release == null) self.android.shrink_resources_release = patch.android.shrink_resources_release;
        if (self.android.ksp_version == null) self.android.ksp_version = patch.android.ksp_version;
        if (self.android.cmake_path == null) self.android.cmake_path = patch.android.cmake_path;
        if (self.android.debug_application_id_suffix == null) self.android.debug_application_id_suffix = patch.android.debug_application_id_suffix;
        if (patch.android.compose_enabled) self.android.compose_enabled = true;
        if (patch.android.build_config_enabled) self.android.build_config_enabled = true;
        if (patch.android.prefab_enabled) self.android.prefab_enabled = true;
        if (patch.android.proguard_files.len > 0) {
            var merged_pg: std.ArrayList([]const u8) = .empty;
            for (self.android.proguard_files) |pf| try merged_pg.append(alloc, pf);
            for (patch.android.proguard_files) |pf| try merged_pg.append(alloc, pf);
            self.android.proguard_files = try merged_pg.toOwnedSlice(alloc);
        }
        if (patch.android.ksp_args.len > 0) {
            var merged: std.ArrayList(KeyValPair) = .empty;
            for (self.android.ksp_args) |x| try merged.append(alloc, x);
            for (patch.android.ksp_args) |x| try merged.append(alloc, x);
            self.android.ksp_args = try merged.toOwnedSlice(alloc);
        }
        if (patch.android.abi_filters.len > 0) {
            var merged: std.ArrayList([]const u8) = .empty;
            for (self.android.abi_filters) |x| try merged.append(alloc, x);
            for (patch.android.abi_filters) |x| try merged.append(alloc, x);
            self.android.abi_filters = try merged.toOwnedSlice(alloc);
        }
        if (patch.android.manifest_placeholders.len > 0) {
            var merged: std.ArrayList(KeyValPair) = .empty;
            for (self.android.manifest_placeholders) |x| try merged.append(alloc, x);
            for (patch.android.manifest_placeholders) |x| try merged.append(alloc, x);
            self.android.manifest_placeholders = try merged.toOwnedSlice(alloc);
        }
        if (patch.android.debug_manifest_placeholders.len > 0) {
            var merged: std.ArrayList(KeyValPair) = .empty;
            for (self.android.debug_manifest_placeholders) |x| try merged.append(alloc, x);
            for (patch.android.debug_manifest_placeholders) |x| try merged.append(alloc, x);
            self.android.debug_manifest_placeholders = try merged.toOwnedSlice(alloc);
        }
        if (patch.android.build_config_fields.len > 0) {
            var merged: std.ArrayList(BuildConfigEntry) = .empty;
            for (self.android.build_config_fields) |x| try merged.append(alloc, x);
            for (patch.android.build_config_fields) |x| try merged.append(alloc, x);
            self.android.build_config_fields = try merged.toOwnedSlice(alloc);
        }
        if (patch.use_junit_platform) self.use_junit_platform = true;
    }

    pub fn kotlinVersion(self: *const ProjectConfig) []const u8 {
        if (self.kotlin.version) |v| return v;
        for (self.plugins.items) |p| {
            if (p.kind == .kotlin_jvm) {
                if (p.version) |v| return v;
            }
        }
        return "2.1.20";
    }
};

pub const SubprojectDecl = struct {
    gradle_path: []const u8, // e.g., ":core" or ":lib:net"
    rel_dir: []const u8, // e.g., "core" or "lib/net"
};

pub const SettingsModel = struct {
    root_name: []const u8 = "app",
    subprojects: std.ArrayList(SubprojectDecl) = .empty,
    shared_repos: std.ArrayList(RepoSpec) = .empty,
    compat_issues: std.ArrayList(CompatIssue) = .empty,
};

pub const WorkspaceConfig = struct {
    gpa: Allocator,
    arena: *std.heap.ArenaAllocator,
    root_name: []const u8,
    root_dir: []const u8,
    rn_root_dir: ?[]const u8 = null,
    settings_file: ?[]const u8 = null,
    settings_sha256: [64]u8 = @splat('0'),
    ext_vars: std.StringHashMap([]const u8),
    projects: std.ArrayList(ProjectConfig) = .empty,

    pub fn init(gpa: Allocator, root_name: []const u8, root_dir: []const u8) !WorkspaceConfig {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();

        const a = arena.allocator();
        return .{
            .gpa = gpa,
            .arena = arena,
            .root_name = try a.dupe(u8, root_name),
            .root_dir = try a.dupe(u8, root_dir),
            .ext_vars = std.StringHashMap([]const u8).init(a),
        };
    }

    pub fn deinit(self: *WorkspaceConfig) void {
        self.arena.deinit();
        self.gpa.destroy(self.arena);
    }

    pub fn alloc(self: *WorkspaceConfig) Allocator {
        return self.arena.allocator();
    }

    pub fn findProjectIndex(self: *const WorkspaceConfig, path_or_name: []const u8) ?usize {
        for (self.projects.items, 0..) |p, idx| {
            if (std.mem.eql(u8, p.path, path_or_name) or std.mem.eql(u8, p.name, path_or_name)) {
                return idx;
            }
        }
        // Try matching with leading ':'
        if (path_or_name.len > 0 and path_or_name[0] != ':') {
            for (self.projects.items, 0..) |p, idx| {
                if (p.path.len == path_or_name.len + 1 and p.path[0] == ':' and
                    std.mem.eql(u8, p.path[1..], path_or_name))
                {
                    return idx;
                }
            }
        }
        return null;
    }

    pub fn findProject(self: *const WorkspaceConfig, path_or_name: []const u8) ?*const ProjectConfig {
        const idx = self.findProjectIndex(path_or_name) orelse return null;
        return &self.projects.items[idx];
    }
};

/// Normalizes a Gradle project path (e.g. "core" -> ":core", ":a:b" -> ":a:b").
pub fn normalizeProjectPath(a: Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ":")) return try a.dupe(u8, ":");
    if (trimmed[0] == ':') return try a.dupe(u8, trimmed);
    return try std.fmt.allocPrint(a, ":{s}", .{trimmed});
}

/// Converts a Gradle path (e.g. ":lib:net") to default relative directory ("lib/net").
pub fn projectPathToRelDir(a: Allocator, gradle_path: []const u8) ![]const u8 {
    const stripped = if (gradle_path.len > 0 and gradle_path[0] == ':') gradle_path[1..] else gradle_path;
    const out = try a.dupe(u8, stripped);
    std.mem.replaceScalar(u8, out, ':', '/');
    return out;
}

/// Parses a Maven coordinate string like "g:a:v" or "g:a:v:classifier@ext".
pub fn parseCoordSpec(a: Allocator, raw: []const u8) !ExternalDep {
    var base = raw;
    var ext: []const u8 = "jar";
    if (std.mem.indexOfScalar(u8, raw, '@')) |at_idx| {
        base = raw[0..at_idx];
        ext = raw[at_idx + 1 ..];
    }

    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, base, ':');
    while (it.next()) |seg| {
        if (count >= 4) return error.InvalidCoordinate;
        parts[count] = seg;
        count += 1;
    }
    if (count < 2) return error.InvalidCoordinate;
    if (parts[0].len == 0 or parts[1].len == 0) return error.InvalidCoordinate;

    return .{
        .group = try a.dupe(u8, parts[0]),
        .artifact = try a.dupe(u8, parts[1]),
        .version = if (count >= 3) try a.dupe(u8, parts[2]) else try a.dupe(u8, ""),
        .classifier = if (count == 4 and parts[3].len > 0) try a.dupe(u8, parts[3]) else null,
        .ext = try a.dupe(u8, ext),
    };
}

test "build_model helpers normalize paths and parse Maven coordinates" {
    const testing = std.testing;
    var ws = try WorkspaceConfig.init(testing.allocator, "demo", "/tmp/demo");
    defer ws.deinit();
    const a = ws.alloc();

    try testing.expectEqualStrings(":core", try normalizeProjectPath(a, "core"));
    try testing.expectEqualStrings(":lib:net", try normalizeProjectPath(a, ":lib:net"));
    try testing.expectEqualStrings("lib/net", try projectPathToRelDir(a, ":lib:net"));

    const dep = try parseCoordSpec(a, "com.google.code.gson:gson:2.11.0");
    try testing.expectEqualStrings("com.google.code.gson", dep.group);
    try testing.expectEqualStrings("gson", dep.artifact);
    try testing.expectEqualStrings("2.11.0", dep.version);
    try testing.expectEqualStrings("jar", dep.ext);

    const dep_cls = try parseCoordSpec(a, "org.example:native:1.2.0:macos@zip");
    try testing.expectEqualStrings("macos", dep_cls.classifier.?);
    try testing.expectEqualStrings("zip", dep_cls.ext);
}
