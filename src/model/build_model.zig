const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostics = @import("../diagnostics.zig");

pub const PluginKind = enum {
    java,
    java_library,
    application,
    kotlin_jvm,
    kotlin_android,
    kotlin_multiplatform,
    kotlin_compose,
    kotlin_kapt,
    kotlin_serialization,
    kotlin_parcelize,
    kotlin_allopen,
    kotlin_spring,
    kotlin_noarg,
    kotlin_jpa,
    hilt,
    room,
    ksp,
    groovy,
    android_app,
    android_lib,
    android_dynamic_feature,
    android_asset_pack,
    android_asset_pack_bundle,
    android_fused_library,
    android_test,
    java_test_fixtures,
    baselineprofile,
    react_native,
    maven_publish,
    google_services,
    firebase_crashlytics,
    nav_safeargs,
    protobuf,
    secrets_gradle,
    oss_licenses,
    expo,
    sqldelight,
    unknown,

    pub fn label(self: PluginKind) []const u8 {
        return switch (self) {
            .java => "java",
            .java_library => "java-library",
            .application => "application",
            .kotlin_jvm => "org.jetbrains.kotlin.jvm",
            .kotlin_android => "org.jetbrains.kotlin.android",
            .kotlin_multiplatform => "org.jetbrains.kotlin.multiplatform",
            .kotlin_compose => "org.jetbrains.kotlin.plugin.compose",
            .kotlin_kapt => "org.jetbrains.kotlin.kapt",
            .kotlin_serialization => "org.jetbrains.kotlin.plugin.serialization",
            .kotlin_parcelize => "org.jetbrains.kotlin.plugin.parcelize",
            .kotlin_allopen => "org.jetbrains.kotlin.plugin.allopen",
            .kotlin_spring => "org.jetbrains.kotlin.plugin.spring",
            .kotlin_noarg => "org.jetbrains.kotlin.plugin.noarg",
            .kotlin_jpa => "org.jetbrains.kotlin.plugin.jpa",
            .hilt => "com.google.dagger.hilt.android",
            .room => "androidx.room",
            .ksp => "com.google.devtools.ksp",
            .groovy => "groovy",
            .maven_publish => "maven-publish",
            .android_app => "com.android.application",
            .android_lib => "com.android.library",
            .android_dynamic_feature => "com.android.dynamic-feature",
            .android_asset_pack => "com.android.asset-pack",
            .android_asset_pack_bundle => "com.android.asset-pack-bundle",
            .android_fused_library => "com.android.fused-library",
            .android_test => "com.android.test",
            .java_test_fixtures => "java-test-fixtures",
            .baselineprofile => "androidx.baselineprofile",
            .react_native => "com.facebook.react",
            .google_services => "com.google.gms.google-services",
            .firebase_crashlytics => "com.google.firebase.crashlytics",
            .nav_safeargs => "androidx.navigation.safeargs",
            .protobuf => "com.google.protobuf",
            .secrets_gradle => "com.google.android.libraries.mapsplatform.secrets-gradle-plugin",
            .oss_licenses => "com.google.android.gms.oss-licenses-plugin",
            .expo => "expo-module-gradle-plugin",
            .sqldelight => "app.cash.sqldelight",
            .unknown => "unknown",
        };
    }

    pub fn fromId(id: []const u8) PluginKind {
        if (std.mem.eql(u8, id, "java")) return .java;
        if (std.mem.eql(u8, id, "java-library")) return .java_library;
        if (std.mem.eql(u8, id, "application")) return .application;
        if (std.mem.eql(u8, id, "groovy")) return .groovy;
        if (std.mem.eql(u8, id, "maven-publish")) return .maven_publish;
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.jvm") or std.mem.eql(u8, id, "kotlin-jvm") or std.mem.eql(u8, id, "kotlin")) {
            return .kotlin_jvm;
        }
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.android") or std.mem.eql(u8, id, "kotlin-android")) {
            return .kotlin_android;
        }
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.multiplatform") or std.mem.eql(u8, id, "kotlin-multiplatform")) {
            return .kotlin_multiplatform;
        }
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.plugin.compose")) return .kotlin_compose;
        if (std.mem.eql(u8, id, "org.jetbrains.kotlin.kapt") or std.mem.eql(u8, id, "kotlin-kapt")) return .kotlin_kapt;
        if (std.mem.eql(u8, id, "com.google.devtools.ksp")) return .ksp;
        const aliases = [_]struct { []const u8, PluginKind }{
            .{ "org.jetbrains.kotlin.plugin.serialization", .kotlin_serialization },
            .{ "kotlinx-serialization", .kotlin_serialization },
            .{ "kotlin-serialization", .kotlin_serialization },
            .{ "org.jetbrains.kotlin.plugin.parcelize", .kotlin_parcelize },
            .{ "kotlin-parcelize", .kotlin_parcelize },
            .{ "org.jetbrains.kotlin.plugin.allopen", .kotlin_allopen },
            .{ "kotlin-allopen", .kotlin_allopen },
            .{ "org.jetbrains.kotlin.plugin.spring", .kotlin_spring },
            .{ "kotlin-spring", .kotlin_spring },
            .{ "org.jetbrains.kotlin.plugin.noarg", .kotlin_noarg },
            .{ "kotlin-noarg", .kotlin_noarg },
            .{ "org.jetbrains.kotlin.plugin.jpa", .kotlin_jpa },
            .{ "kotlin-jpa", .kotlin_jpa },
            .{ "com.google.dagger.hilt.android", .hilt },
            .{ "dagger.hilt.android.plugin", .hilt },
            .{ "androidx.room", .room },
        };
        for (aliases) |alias| {
            if (std.mem.eql(u8, id, alias[0])) return alias[1];
        }
        if (std.mem.eql(u8, id, "com.android.application")) return .android_app;
        if (std.mem.eql(u8, id, "com.android.library")) return .android_lib;
        if (std.mem.eql(u8, id, "com.android.dynamic-feature")) return .android_dynamic_feature;
        if (std.mem.eql(u8, id, "com.android.asset-pack")) return .android_asset_pack;
        if (std.mem.eql(u8, id, "com.android.asset-pack-bundle")) return .android_asset_pack_bundle;
        if (std.mem.eql(u8, id, "com.android.fused-library")) return .android_fused_library;
        if (std.mem.eql(u8, id, "com.android.test")) return .android_test;
        if (std.mem.eql(u8, id, "java-test-fixtures")) return .java_test_fixtures;
        if (std.mem.eql(u8, id, "androidx.baselineprofile")) return .baselineprofile;
        if (std.mem.eql(u8, id, "com.facebook.react") or
            std.mem.eql(u8, id, "com.facebook.react.rootproject") or
            std.mem.eql(u8, id, "com.facebook.react.settings"))
        {
            return .react_native;
        }
        if (std.mem.eql(u8, id, "com.google.gms.google-services")) return .google_services;
        if (std.mem.eql(u8, id, "com.google.firebase.crashlytics")) return .firebase_crashlytics;
        if (std.mem.eql(u8, id, "androidx.navigation.safeargs") or std.mem.eql(u8, id, "androidx.navigation.safeargs.kotlin")) return .nav_safeargs;
        if (std.mem.eql(u8, id, "com.google.protobuf")) return .protobuf;
        if (std.mem.eql(u8, id, "com.google.android.libraries.mapsplatform.secrets-gradle-plugin")) return .secrets_gradle;
        if (std.mem.eql(u8, id, "com.google.android.gms.oss-licenses-plugin")) return .oss_licenses;
        if (std.mem.eql(u8, id, "expo-module-gradle-plugin")) return .expo;
        if (std.mem.eql(u8, id, "app.cash.sqldelight")) return .sqldelight;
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
    ivy,
    flat_dir,

    pub fn label(self: RepoKind) []const u8 {
        return switch (self) {
            .maven_central => "mavenCentral",
            .maven_local => "mavenLocal",
            .google => "google",
            .maven_url => "maven",
            .ivy => "ivy",
            .flat_dir => "flatDir",
        };
    }
};

pub const RepoContentFilter = struct {
    include_groups: []const []const u8 = &.{},
    exclude_groups: []const []const u8 = &.{},
    include_group_by_regex: []const []const u8 = &.{},
    include_modules: []const []const u8 = &.{},
    exclude_modules: []const []const u8 = &.{},
    releases_only: bool = false,
    snapshots_only: bool = false,
};

/// Where a repository's login comes from. Values are only read when the build runs.
pub const RepoCredentials = struct {
    username: ?ValueRef = null,
    password: ?ValueRef = null,
    /// `HttpHeaderCredentials`: a header of this name instead of basic auth.
    header_name: ?[]const u8 = null,
    header_value: ?ValueRef = null,
};

pub const RepoSpec = struct {
    kind: RepoKind,
    url: []const u8,
    name: ?[]const u8 = null,
    credentials: ?RepoCredentials = null,
    content: ?RepoContentFilter = null,
    ivy_pattern: ?[]const u8 = null,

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
    compile_only_api,
    runtime_only,
    debug_implementation,
    release_implementation,
    core_library_desugaring,
    ksp,
    ksp_test,
    ksp_android_test,
    kotlin_compiler_plugin_classpath,
    kapt,
    kapt_test,
    kapt_android_test,
    annotation_processor,
    baseline_profile,
    lint_checks,
    lint_publish,
    test_implementation,
    test_compile_only,
    test_runtime_only,
    test_fixtures_implementation,
    test_fixtures_api,
    test_fixtures_compile_only,
    test_fixtures_runtime_only,
    android_test_implementation,
    android_test_util,
    android_test_compile_only,
    android_test_runtime_only,
    android_test_annotation_processor,
    test_annotation_processor,

    pub fn label(self: DepScope) []const u8 {
        return switch (self) {
            .implementation => "implementation",
            .api => "api",
            .compile_only => "compileOnly",
            .compile_only_api => "compileOnlyApi",
            .runtime_only => "runtimeOnly",
            .debug_implementation => "debugImplementation",
            .release_implementation => "releaseImplementation",
            .core_library_desugaring => "coreLibraryDesugaring",
            .ksp => "ksp",
            .ksp_test => "kspTest",
            .ksp_android_test => "kspAndroidTest",
            .kotlin_compiler_plugin_classpath => "kotlinCompilerPluginClasspath",
            .kapt => "kapt",
            .kapt_test => "kaptTest",
            .kapt_android_test => "kaptAndroidTest",
            .annotation_processor => "annotationProcessor",
            .baseline_profile => "baselineProfile",
            .lint_checks => "lintChecks",
            .lint_publish => "lintPublish",
            .test_implementation => "testImplementation",
            .test_compile_only => "testCompileOnly",
            .test_runtime_only => "testRuntimeOnly",
            .test_fixtures_implementation => "testFixturesImplementation",
            .test_fixtures_api => "testFixturesApi",
            .test_fixtures_compile_only => "testFixturesCompileOnly",
            .test_fixtures_runtime_only => "testFixturesRuntimeOnly",
            .android_test_implementation => "androidTestImplementation",
            .android_test_util => "androidTestUtil",
            .android_test_compile_only => "androidTestCompileOnly",
            .android_test_runtime_only => "androidTestRuntimeOnly",
            .android_test_annotation_processor => "androidTestAnnotationProcessor",
            .test_annotation_processor => "testAnnotationProcessor",
        };
    }

    pub fn fromString(s: []const u8) ?DepScope {
        if (std.mem.eql(u8, s, "implementation") or std.mem.eql(u8, s, "compile")) return .implementation;
        if (std.mem.eql(u8, s, "api")) return .api;
        if (std.mem.eql(u8, s, "compileOnly") or std.mem.eql(u8, s, "provided")) return .compile_only;
        if (std.mem.eql(u8, s, "compileOnlyApi")) return .compile_only_api;
        if (std.mem.eql(u8, s, "runtimeOnly") or std.mem.eql(u8, s, "runtime")) return .runtime_only;
        if (std.mem.eql(u8, s, "debugImplementation")) return .debug_implementation;
        if (std.mem.eql(u8, s, "releaseImplementation")) return .release_implementation;
        if (std.mem.eql(u8, s, "coreLibraryDesugaring")) return .core_library_desugaring;
        if (std.mem.eql(u8, s, "ksp")) return .ksp;
        if (std.mem.eql(u8, s, "kspTest")) return .ksp_test;
        if (std.mem.eql(u8, s, "kspAndroidTest")) return .ksp_android_test;
        if (std.mem.eql(u8, s, "kotlinCompilerPluginClasspath")) return .kotlin_compiler_plugin_classpath;
        if (std.mem.eql(u8, s, "kapt")) return .kapt;
        if (std.mem.eql(u8, s, "kaptTest")) return .kapt_test;
        if (std.mem.eql(u8, s, "kaptAndroidTest")) return .kapt_android_test;
        if (std.mem.eql(u8, s, "annotationProcessor")) return .annotation_processor;
        if (std.mem.eql(u8, s, "baselineProfile")) return .baseline_profile;
        if (std.mem.eql(u8, s, "lintChecks")) return .lint_checks;
        if (std.mem.eql(u8, s, "lintPublish")) return .lint_publish;
        if (std.mem.eql(u8, s, "testImplementation") or std.mem.eql(u8, s, "testCompile")) return .test_implementation;
        if (std.mem.eql(u8, s, "testCompileOnly")) return .test_compile_only;
        if (std.mem.eql(u8, s, "testRuntimeOnly") or std.mem.eql(u8, s, "testRuntime")) return .test_runtime_only;
        if (std.mem.eql(u8, s, "testFixturesImplementation")) return .test_fixtures_implementation;
        if (std.mem.eql(u8, s, "testFixturesApi")) return .test_fixtures_api;
        if (std.mem.eql(u8, s, "testFixturesCompileOnly")) return .test_fixtures_compile_only;
        if (std.mem.eql(u8, s, "testFixturesRuntimeOnly")) return .test_fixtures_runtime_only;
        if (std.mem.eql(u8, s, "androidTestImplementation")) return .android_test_implementation;
        if (std.mem.eql(u8, s, "androidTestUtil")) return .android_test_util;
        if (std.mem.eql(u8, s, "androidTestCompileOnly")) return .android_test_compile_only;
        if (std.mem.eql(u8, s, "androidTestRuntimeOnly")) return .android_test_runtime_only;
        if (std.mem.eql(u8, s, "androidTestAnnotationProcessor")) return .android_test_annotation_processor;
        if (std.mem.eql(u8, s, "testAnnotationProcessor")) return .test_annotation_processor;
        return null;
    }

    pub fn isTest(self: DepScope) bool {
        return switch (self) {
            .test_implementation,
            .test_compile_only,
            .test_runtime_only,
            .test_fixtures_implementation,
            .test_fixtures_api,
            .test_fixtures_compile_only,
            .test_fixtures_runtime_only,
            .android_test_implementation,
            .android_test_util,
            .android_test_compile_only,
            .android_test_runtime_only,
            .android_test_annotation_processor,
            .test_annotation_processor,
            .ksp_test,
            .ksp_android_test,
            .kapt_test,
            .kapt_android_test,
            => true,
            else => false,
        };
    }

    pub fn isMainCompile(self: DepScope) bool {
        return switch (self) {
            .implementation, .api, .compile_only, .compile_only_api => true,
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
            .implementation, .api, .compile_only_api, .test_implementation, .test_compile_only, .test_fixtures_api, .test_fixtures_implementation, .test_fixtures_compile_only => true,
            else => false,
        };
    }

    pub fn isTestRuntime(self: DepScope) bool {
        return switch (self) {
            .implementation, .api, .runtime_only, .test_implementation, .test_runtime_only, .test_fixtures_api, .test_fixtures_implementation, .test_fixtures_runtime_only => true,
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
    is_enforced_platform: bool = false,
    strict_version: ?[]const u8 = null,
    rejected_versions: []const []const u8 = &.{},
    exclusions: []const Exclusion = &.{},
};

pub const LocalFileTreeSpec = struct {
    dir: []const u8,
    includes: []const []const u8 = &.{},
    excludes: []const []const u8 = &.{},
};

pub const DependencyTarget = union(enum) {
    external: ExternalDep,
    project: []const u8,
    local_file: []const u8,
    local_file_tree: LocalFileTreeSpec,
};

pub const DependencyDecl = struct {
    scope: DepScope,
    target: DependencyTarget,
    /// `free` in `freeImplementation`: only variants with that flavor or build type get it.
    variant: ?[]const u8 = null,
    /// True when wrapped in `testFixtures(project(":lib"))`.
    is_test_fixtures: bool = false,
    /// Declared inside `if (...) { }`: only used while the condition holds.
    condition: ?*const Condition = null,
};

pub const JavaConfig = struct {
    source_compat: ?[]const u8 = null,
    target_compat: ?[]const u8 = null,
    release: ?u16 = null,
    toolchain_version: ?u16 = null,
    main_class: ?[]const u8 = null,
    compiler_args: []const []const u8 = &.{},
    default_jvm_args: []const []const u8 = &.{},
    test_jvm_args: []const []const u8 = &.{},
    test_system_properties: []const KeyValPair = &.{},
    test_environment: []const KeyValPair = &.{},
    test_include_tags: []const []const u8 = &.{},
    test_exclude_tags: []const []const u8 = &.{},
    jacoco_agent_jar: ?[]const u8 = null,
    sources_jar: bool = false,
    javadoc_jar: bool = false,
};

/// `publishing {}`: what `maven-publish` uploads, and where.
pub const PublishConfig = struct {
    group: ?[]const u8 = null,
    artifact: ?[]const u8 = null,
    version: ?[]const u8 = null,
    /// The elements of the publication's `pom {}` block, as XML.
    pom: []const u8 = "",
    /// A url may start with `$buildDir`, `$rootBuildDir` or `$rootDir`; "" is one the parser cannot read.
    repositories: std.ArrayList(RepoSpec) = .empty,
};

pub const KotlinConfig = struct {
    jvm_target: ?[]const u8 = null,
    jvm_default: ?[]const u8 = null,
    version: ?[]const u8 = null,
    all_open_annotations: []const []const u8 = &.{},
    no_arg_annotations: []const []const u8 = &.{},
    free_compiler_args: []const []const u8 = &.{},
    language_version: ?[]const u8 = null,
    api_version: ?[]const u8 = null,
    all_warnings_as_errors: bool = false,
    explicit_api_mode: ?[]const u8 = null,
    opt_in: []const []const u8 = &.{},
    compose_stability_config_files: []const []const u8 = &.{},
    compose_metrics_dir: ?[]const u8 = null,
    compose_reports_dir: ?[]const u8 = null,
    is_multiplatform: bool = false,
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
    /// The right side of `?:`.
    fallback: ?*const ValueRef = null,
};

/// An `if (...)` around dependencies. It is evaluated once the workspace is loaded; its only inputs are
/// Gradle properties and the environment, so anything else in a condition is left unsupported at parse time.
pub const Condition = union(enum) {
    always: bool,
    /// Groovy truth of a string: set and not empty.
    truthy: ValueRef,
    /// `String.toBoolean()`.
    to_bool: ValueRef,
    /// `hasProperty("k")`.
    has_property: []const u8,
    /// `x != null`.
    present: ValueRef,
    equals: [2]ValueRef,
    not: *const Condition,
    both: [2]*const Condition,
    either: [2]*const Condition,
};

pub const ResValueEntry = struct {
    res_type: []const u8,
    name: []const u8,
    value: []const u8,
};

pub const SourceSetOverride = struct {
    name: []const u8,
    java_dirs: []const []const u8 = &.{},
    kotlin_dirs: []const []const u8 = &.{},
    res_dirs: []const []const u8 = &.{},
    assets_dirs: []const []const u8 = &.{},
    jni_libs_dirs: []const []const u8 = &.{},
    aidl_dirs: []const []const u8 = &.{},
    manifest_file: ?[]const u8 = null,
};

pub const AndroidResourcesConfig = struct {
    no_compress: []const []const u8 = &.{},
    ignore_assets_pattern: ?[]const u8 = null,
    additional_parameters: []const []const u8 = &.{},
    cruncher_enabled: ?bool = null,
    locale_filters: []const []const u8 = &.{},
    generate_locale_config: bool = false,
};

pub const VectorDrawablesConfig = struct {
    use_support_library: bool = false,
    generated_densities: []const []const u8 = &.{},
};

pub const DensitySplits = struct {
    densities: []const []const u8 = &.{},
    universal: bool = false,
};

pub const PackagingConfig = struct {
    merges: []const []const u8 = &.{},
    pick_firsts: []const []const u8 = &.{},
    do_not_strip: []const []const u8 = &.{},
    jni_use_legacy_packaging: ?bool = null,
    dex_use_legacy_packaging: ?bool = null,
};

pub const BundleConfig = struct {
    language_split: ?bool = null,
    density_split: ?bool = null,
    abi_split: ?bool = null,
    texture_split: ?bool = null,
    device_tier_split: ?bool = null,
    country_set_split: ?bool = null,
    store_archive: ?bool = null,
};

pub const NativeBuildFlags = struct {
    arguments: []const []const u8 = &.{},
    c_flags: []const []const u8 = &.{},
    cpp_flags: []const []const u8 = &.{},
    targets: []const []const u8 = &.{},
    abi_filters: []const []const u8 = &.{},

    pub fn merge(self: NativeBuildFlags, a: Allocator, over: NativeBuildFlags) !NativeBuildFlags {
        return .{
            .arguments = if (over.arguments.len > 0) try std.mem.concat(a, []const u8, &.{ self.arguments, over.arguments }) else self.arguments,
            .c_flags = if (over.c_flags.len > 0) try std.mem.concat(a, []const u8, &.{ self.c_flags, over.c_flags }) else self.c_flags,
            .cpp_flags = if (over.cpp_flags.len > 0) try std.mem.concat(a, []const u8, &.{ self.cpp_flags, over.cpp_flags }) else self.cpp_flags,
            .targets = if (over.targets.len > 0) try std.mem.concat(a, []const u8, &.{ self.targets, over.targets }) else self.targets,
            .abi_filters = if (over.abi_filters.len > 0) try std.mem.concat(a, []const u8, &.{ self.abi_filters, over.abi_filters }) else self.abi_filters,
        };
    }
};

pub const PrefabModuleSpec = struct {
    name: []const u8,
    headers: ?[]const u8 = null,
    library_name: ?[]const u8 = null,
};

pub const ReactConfig = struct {
    root: ?[]const u8 = null,
    entry_file: ?[]const u8 = null,
    bundle_asset_name: ?[]const u8 = null,
    bundle_command: ?[]const u8 = null,
    hermes_enabled: ?bool = null,
    extra_packager_args: []const []const u8 = &.{},
    hermes_flags: []const []const u8 = &.{},
    debuggable_variants: []const []const u8 = &.{},
    autolink_libraries_with_app: bool = true,
};

pub const AndroidPublishingConfig = struct {
    single_variant: ?[]const u8 = null,
    with_sources_jar: bool = false,
    with_javadoc_jar: bool = false,
    all_variants: bool = false,
};

/// One `signingConfigs` entry. Left out of `inspect --json`, since a script may hold literal passwords.
pub const SigningConfig = struct {
    name: []const u8,
    store_file: ?ValueRef = null,
    store_from_root: bool = false,
    store_password: ?ValueRef = null,
    key_alias: ?ValueRef = null,
    key_password: ?ValueRef = null,
    enable_v1: ?bool = null,
    enable_v2: ?bool = null,
    enable_v3: ?bool = null,
    enable_v4: ?bool = null,
};

/// One `buildTypes` or `productFlavors` entry: whatever it overrides.
pub const Overlay = struct {
    name: []const u8,
    dimension: ?[]const u8 = null,
    init_with: ?[]const u8 = null,
    matching_fallback: ?[]const u8 = null,
    debuggable: ?bool = null,
    minify: ?bool = null,
    shrink_resources: ?bool = null,
    application_id: ?[]const u8 = null,
    application_id_suffix: ?[]const u8 = null,
    version_code: ?u32 = null,
    version_name: ?[]const u8 = null,
    version_name_suffix: ?[]const u8 = null,
    min_sdk: ?[]const u8 = null,
    target_sdk: ?[]const u8 = null,
    signing: ?[]const u8 = null,
    proguard_files: []const []const u8 = &.{},
    consumer_proguard_files: []const []const u8 = &.{},
    manifest_placeholders: []const KeyValPair = &.{},
    build_config_fields: []const BuildConfigEntry = &.{},
    res_values: []const ResValueEntry = &.{},
    /// `missingDimensionStrategy`: dimension and the library flavor to take, in order of preference.
    missing_dimensions: []const KeyValPair = &.{},
    /// `firebaseCrashlytics { mappingFileUploadEnabled / nativeSymbolUploadEnabled }`
    crashlytics_mapping_upload: ?bool = null,
    crashlytics_native_symbols: ?bool = null,
    cmake_flags: NativeBuildFlags = .{},
    ndk_build_flags: NativeBuildFlags = .{},

    /// `over` wins; lists are appended.
    pub fn merge(self: Overlay, a: Allocator, over: Overlay) !Overlay {
        var out = self;
        const info = @typeInfo(Overlay).@"struct";
        inline for (info.field_names, info.field_types) |field, T| {
            const v = @field(over, field);
            switch (@typeInfo(T)) {
                .optional => if (v != null) {
                    @field(out, field) = v;
                },
                .pointer => |ptr| if (comptime !std.mem.eql(u8, field, "name")) {
                    if (v.len > 0) @field(out, field) = try std.mem.concat(a, ptr.child, &.{ @field(self, field), v });
                },
                .@"struct" => {
                    @field(out, field) = try @field(self, field).merge(a, v);
                },
                else => @compileError("Overlay fields are optionals, slices, or mergeable structs"),
            }
        }
        if (over.name.len > 0) out.name = over.name;
        return out;
    }
};

/// Merges entries into `list` by name.
pub fn mergeOverlays(a: Allocator, list: []const Overlay, more: []const Overlay) ![]const Overlay {
    var out: std.ArrayList(Overlay) = .empty;
    try out.appendSlice(a, list);
    next: for (more) |m| {
        for (out.items) |*have| {
            if (std.mem.eql(u8, have.name, m.name)) {
                have.* = try have.merge(a, m);
                continue :next;
            }
        }
        try out.append(a, m);
    }
    return out.items;
}

/// `splits { abi { } }`: one APK per ABI, plus a universal one when asked for.
pub const AbiSplits = struct {
    abis: []const []const u8,
    universal: bool = false,
};

pub const SqlDelightDatabaseSpec = struct {
    name: []const u8,
    package_name: []const u8,
    dialect: ?[]const u8 = null,
    src_dirs: []const []const u8 = &.{},
    schema_output_dir: ?[]const u8 = null,
    derive_schema_from_migrations: bool = false,
    generate_async: bool = false,
    treat_null_as_unknown_for_equality: bool = false,
    expand_select_star: bool = true,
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
    build_types: []const Overlay = &.{},
    flavors: []const Overlay = &.{},
    flavor_dimensions: []const []const u8 = &.{},
    is_react_native: bool = false,
    ksp_version: ?[]const u8 = null,
    ksp_args: []const KeyValPair = &.{},
    cmake_path: ?[]const u8 = null,
    cmake_version: ?[]const u8 = null,
    cmake_build_staging_dir: ?[]const u8 = null,
    cmake_flags: NativeBuildFlags = .{},
    ndk_build_path: ?[]const u8 = null,
    ndk_build_staging_dir: ?[]const u8 = null,
    ndk_build_flags: NativeBuildFlags = .{},
    prefab_publishing_enabled: bool = false,
    prefab_modules: []const PrefabModuleSpec = &.{},
    secrets_props_file: ?[]const u8 = null,
    secrets_default_file: ?[]const u8 = null,
    secrets_ignore_list: []const []const u8 = &.{},
    protobuf_protoc_artifact: ?[]const u8 = null,
    protobuf_lite: bool = true,
    protobuf_kotlin: bool = false,
    react: ReactConfig = .{},
    abi_filters: []const []const u8 = &.{},
    abi_splits: ?AbiSplits = null,
    crashlytics_mapping_upload: ?bool = null,
    crashlytics_native_symbols: ?bool = null,
    /// `packaging { jniLibs.excludes / resources.excludes }`: globs over archive paths.
    packaging_excludes: []const []const u8 = &.{},
    compose_enabled: bool = false,
    build_config_enabled: bool = false,
    prefab_enabled: bool = false,
    aidl_enabled: bool = false,
    view_binding_enabled: bool = false,
    test_runner: ?[]const u8 = null,
    lint_abort_on_error: bool = true,
    lint_warnings_as_errors: bool = false,
    lint_disable: []const []const u8 = &.{},
    lint_baseline: ?[]const u8 = null,
    lint_config: ?[]const u8 = null,
    lint_check_only: []const []const u8 = &.{},
    lint_enable: []const []const u8 = &.{},
    lint_error: []const []const u8 = &.{},
    lint_warning: []const []const u8 = &.{},
    lint_fatal: []const []const u8 = &.{},
    lint_sarif_report: bool = false,
    lint_xml_report: bool = false,
    data_binding_enabled: bool = false,
    /// `testOptions.unitTests`
    unit_tests_return_defaults: bool = false,
    unit_tests_include_resources: bool = false,
    manifest_placeholders: []const KeyValPair = &.{},
    build_config_fields: []const BuildConfigEntry = &.{},
    res_values: []const ResValueEntry = &.{},
    consumer_proguard_files: []const []const u8 = &.{},
    source_sets: []const SourceSetOverride = &.{},
    android_resources: AndroidResourcesConfig = .{},
    vector_drawables: VectorDrawablesConfig = .{},
    density_splits: ?DensitySplits = null,
    packaging: PackagingConfig = .{},
    bundle: BundleConfig = .{},
    publishing: AndroidPublishingConfig = .{},
    dynamic_features: []const []const u8 = &.{},
    asset_packs: []const []const u8 = &.{},
    target_project_path: ?[]const u8 = null,
    test_fixtures_enabled: bool = false,
    asset_pack_name: ?[]const u8 = null,
    asset_pack_delivery: []const u8 = "install-time",
    core_library_desugaring_enabled: bool = false,
    non_transitive_r_class: ?bool = null,
    non_final_res_ids: ?bool = null,
    missing_dimensions: []const KeyValPair = &.{},
    sqldelight_version: ?[]const u8 = null,
    sqldelight_databases: []const SqlDelightDatabaseSpec = &.{},
};

pub const DepSubstitution = struct {
    from_ga: []const u8,
    to_external: ?ExternalDep = null,
    to_project: ?[]const u8 = null,
};

pub const EachDepRule = struct {
    match_group: ?[]const u8 = null,
    match_name: ?[]const u8 = null,
    use_version: ?[]const u8 = null,
    use_target: ?[]const u8 = null,
};

pub const ResolutionStrategy = struct {
    forced_versions: []const ExternalDep = &.{},
    fail_on_version_conflict: bool = false,
    substitutions: []const DepSubstitution = &.{},
    each_dep_rules: []const EachDepRule = &.{},

    pub fn merge(self: ResolutionStrategy, a: Allocator, over: ResolutionStrategy) !ResolutionStrategy {
        return .{
            .forced_versions = if (over.forced_versions.len > 0) try std.mem.concat(a, ExternalDep, &.{ self.forced_versions, over.forced_versions }) else self.forced_versions,
            .fail_on_version_conflict = self.fail_on_version_conflict or over.fail_on_version_conflict,
            .substitutions = if (over.substitutions.len > 0) try std.mem.concat(a, DepSubstitution, &.{ self.substitutions, over.substitutions }) else self.substitutions,
            .each_dep_rules = if (over.each_dep_rules.len > 0) try std.mem.concat(a, EachDepRule, &.{ self.each_dep_rules, over.each_dep_rules }) else self.each_dep_rules,
        };
    }
};

pub const CustomTaskSpec = struct {
    name: []const u8,
    kind: enum { exec, copy, sync, delete, zip, tar, jar, process_resources, java_exec, write_properties } = .exec,
    depends_on: []const []const u8 = &.{},
    argv: []const []const u8 = &.{},
    inputs: []const []const u8 = &.{},
    outputs: []const []const u8 = &.{},
    copy_from: ?[]const u8 = null,
    copy_into: ?[]const u8 = null,
    working_dir: ?[]const u8 = null,
    main_class: ?[]const u8 = null,
    classpath_project: ?[]const u8 = null,
    archive_path: ?[]const u8 = null,
    properties: []const KeyValPair = &.{},
    delete_targets: []const []const u8 = &.{},
};

pub const PrebuiltClasspaths = struct {
    compile_jars: []const []const u8 = &.{},
    runtime_jars: []const []const u8 = &.{},
    test_compile_jars: []const []const u8 = &.{},
    test_runtime_jars: []const []const u8 = &.{},
};

pub const CompatIssue = struct {
    tier: diagnostics.CompatTier,
    code: []const u8,
    message: []const u8,
    file: []const u8,
    line: u32,
    col: u32,
};

pub const PluginConditionalPatch = struct {
    plugin_id: []const u8,
    patch: *const ProjectPatch,
};

pub const ProjectPatch = struct {
    group: ?[]const u8 = null,
    version: ?[]const u8 = null,
    plugins: std.ArrayList(PluginSpec) = .empty,
    repositories: std.ArrayList(RepoSpec) = .empty,
    dependencies: std.ArrayList(DependencyDecl) = .empty,
    resolution_strategy: ResolutionStrategy = .{},
    java: JavaConfig = .{},
    kotlin: KotlinConfig = .{},
    android: AndroidConfig = .{},
    custom_tasks: std.ArrayList(CustomTaskSpec) = .empty,
    plugin_patches: std.ArrayList(PluginConditionalPatch) = .empty,
    use_junit_platform: bool = false,
    publish: PublishConfig = .{},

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
    resolution_strategy: ResolutionStrategy = .{},
    java: JavaConfig = .{},
    kotlin: KotlinConfig = .{},
    android: AndroidConfig = .{},
    custom_tasks: std.ArrayList(CustomTaskSpec) = .empty,
    prebuilt_classpaths: ?PrebuiltClasspaths = null,
    use_junit_platform: bool = false,
    publish: PublishConfig = .{},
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
        return self.hasPlugin(.android_app) or
            self.hasPlugin(.android_lib) or
            self.hasPlugin(.android_dynamic_feature) or
            self.hasPlugin(.android_asset_pack) or
            self.hasPlugin(.android_fused_library) or
            self.hasPlugin(.android_test);
    }

    pub fn hasKotlin(self: *const ProjectConfig) bool {
        return self.hasPlugin(.kotlin_jvm) or
            self.hasPlugin(.kotlin_android) or
            self.hasPlugin(.kotlin_multiplatform) or
            self.hasPlugin(.kotlin_compose) or
            self.hasPlugin(.kotlin_kapt) or
            self.hasPlugin(.kotlin_serialization) or
            self.hasPlugin(.kotlin_parcelize) or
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
        self.resolution_strategy = try self.resolution_strategy.merge(alloc, patch.resolution_strategy);
        if (self.publish.group == null) self.publish.group = patch.publish.group;
        if (self.publish.artifact == null) self.publish.artifact = patch.publish.artifact;
        if (self.publish.version == null) self.publish.version = patch.publish.version;
        if (self.publish.pom.len == 0) self.publish.pom = patch.publish.pom;
        try self.publish.repositories.appendSlice(alloc, patch.publish.repositories.items);
        if (patch.java.sources_jar) self.java.sources_jar = true;
        if (patch.java.javadoc_jar) self.java.javadoc_jar = true;
        if (self.java.source_compat == null) self.java.source_compat = patch.java.source_compat;
        if (self.java.target_compat == null) self.java.target_compat = patch.java.target_compat;
        if (self.java.release == null) self.java.release = patch.java.release;
        if (self.java.toolchain_version == null) self.java.toolchain_version = patch.java.toolchain_version;
        if (self.java.main_class == null) self.java.main_class = patch.java.main_class;
        if (patch.java.compiler_args.len > 0) {
            self.java.compiler_args = try std.mem.concat(alloc, []const u8, &.{ self.java.compiler_args, patch.java.compiler_args });
        }
        if (self.java.default_jvm_args.len == 0 and patch.java.default_jvm_args.len > 0) self.java.default_jvm_args = patch.java.default_jvm_args;
        if (self.java.test_jvm_args.len == 0 and patch.java.test_jvm_args.len > 0) self.java.test_jvm_args = patch.java.test_jvm_args;
        if (self.kotlin.jvm_target == null) self.kotlin.jvm_target = patch.kotlin.jvm_target;
        if (self.kotlin.jvm_default == null) self.kotlin.jvm_default = patch.kotlin.jvm_default;
        if (self.kotlin.version == null) self.kotlin.version = patch.kotlin.version;
        if (patch.kotlin.free_compiler_args.len > 0) {
            self.kotlin.free_compiler_args = try std.mem.concat(alloc, []const u8, &.{ self.kotlin.free_compiler_args, patch.kotlin.free_compiler_args });
        }
        if (self.kotlin.language_version == null) self.kotlin.language_version = patch.kotlin.language_version;
        if (self.kotlin.api_version == null) self.kotlin.api_version = patch.kotlin.api_version;
        if (patch.kotlin.all_warnings_as_errors) self.kotlin.all_warnings_as_errors = true;
        if (self.kotlin.explicit_api_mode == null) self.kotlin.explicit_api_mode = patch.kotlin.explicit_api_mode;
        if (patch.kotlin.opt_in.len > 0) {
            self.kotlin.opt_in = try std.mem.concat(alloc, []const u8, &.{ self.kotlin.opt_in, patch.kotlin.opt_in });
        }
        if (patch.kotlin.compose_stability_config_files.len > 0) {
            self.kotlin.compose_stability_config_files = try std.mem.concat(alloc, []const u8, &.{ self.kotlin.compose_stability_config_files, patch.kotlin.compose_stability_config_files });
        }
        if (self.kotlin.compose_metrics_dir == null) self.kotlin.compose_metrics_dir = patch.kotlin.compose_metrics_dir;
        if (self.kotlin.compose_reports_dir == null) self.kotlin.compose_reports_dir = patch.kotlin.compose_reports_dir;
        if (patch.kotlin.is_multiplatform) self.kotlin.is_multiplatform = true;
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
        if (patch.android.build_types.len > 0) self.android.build_types = try mergeOverlays(alloc, self.android.build_types, patch.android.build_types);
        if (patch.android.missing_dimensions.len > 0) self.android.missing_dimensions = patch.android.missing_dimensions;
        if (patch.android.flavors.len > 0) self.android.flavors = try mergeOverlays(alloc, self.android.flavors, patch.android.flavors);
        if (patch.android.flavor_dimensions.len > 0) self.android.flavor_dimensions = patch.android.flavor_dimensions;
        if (patch.android.is_react_native) self.android.is_react_native = true;
        if (self.android.ksp_version == null) self.android.ksp_version = patch.android.ksp_version;
        if (self.android.cmake_path == null) self.android.cmake_path = patch.android.cmake_path;
        if (self.android.cmake_version == null) self.android.cmake_version = patch.android.cmake_version;
        if (self.android.cmake_build_staging_dir == null) self.android.cmake_build_staging_dir = patch.android.cmake_build_staging_dir;
        self.android.cmake_flags = try self.android.cmake_flags.merge(alloc, patch.android.cmake_flags);
        if (self.android.ndk_build_path == null) self.android.ndk_build_path = patch.android.ndk_build_path;
        if (self.android.ndk_build_staging_dir == null) self.android.ndk_build_staging_dir = patch.android.ndk_build_staging_dir;
        self.android.ndk_build_flags = try self.android.ndk_build_flags.merge(alloc, patch.android.ndk_build_flags);
        if (patch.android.prefab_publishing_enabled) self.android.prefab_publishing_enabled = true;
        if (patch.android.prefab_modules.len > 0) {
            self.android.prefab_modules = try std.mem.concat(alloc, PrefabModuleSpec, &.{ self.android.prefab_modules, patch.android.prefab_modules });
        }
        if (self.android.secrets_props_file == null) self.android.secrets_props_file = patch.android.secrets_props_file;
        if (self.android.secrets_default_file == null) self.android.secrets_default_file = patch.android.secrets_default_file;
        if (patch.android.secrets_ignore_list.len > 0) {
            self.android.secrets_ignore_list = try std.mem.concat(alloc, []const u8, &.{ self.android.secrets_ignore_list, patch.android.secrets_ignore_list });
        }
        if (self.android.protobuf_protoc_artifact == null) self.android.protobuf_protoc_artifact = patch.android.protobuf_protoc_artifact;
        if (!patch.android.protobuf_lite) self.android.protobuf_lite = false;
        if (patch.android.protobuf_kotlin) self.android.protobuf_kotlin = true;
        if (self.android.react.root == null) self.android.react.root = patch.android.react.root;
        if (self.android.react.entry_file == null) self.android.react.entry_file = patch.android.react.entry_file;
        if (self.android.react.bundle_asset_name == null) self.android.react.bundle_asset_name = patch.android.react.bundle_asset_name;
        if (self.android.react.bundle_command == null) self.android.react.bundle_command = patch.android.react.bundle_command;
        if (patch.android.react.hermes_enabled) |b| self.android.react.hermes_enabled = b;
        if (patch.android.react.extra_packager_args.len > 0) {
            self.android.react.extra_packager_args = try std.mem.concat(alloc, []const u8, &.{ self.android.react.extra_packager_args, patch.android.react.extra_packager_args });
        }
        if (patch.android.react.hermes_flags.len > 0) {
            self.android.react.hermes_flags = try std.mem.concat(alloc, []const u8, &.{ self.android.react.hermes_flags, patch.android.react.hermes_flags });
        }
        if (patch.android.react.debuggable_variants.len > 0) {
            self.android.react.debuggable_variants = try std.mem.concat(alloc, []const u8, &.{ self.android.react.debuggable_variants, patch.android.react.debuggable_variants });
        }
        if (!patch.android.react.autolink_libraries_with_app) self.android.react.autolink_libraries_with_app = false;
        if (patch.android.compose_enabled) self.android.compose_enabled = true;
        if (patch.android.build_config_enabled) self.android.build_config_enabled = true;
        if (patch.android.prefab_enabled) self.android.prefab_enabled = true;
        if (patch.android.aidl_enabled) self.android.aidl_enabled = true;
        if (patch.android.view_binding_enabled) self.android.view_binding_enabled = true;
        if (self.android.test_runner == null) self.android.test_runner = patch.android.test_runner;
        if (!patch.android.lint_abort_on_error) self.android.lint_abort_on_error = false;
        if (patch.android.lint_warnings_as_errors) self.android.lint_warnings_as_errors = true;
        if (patch.android.lint_disable.len > 0) self.android.lint_disable = patch.android.lint_disable;
        if (self.android.lint_baseline == null) self.android.lint_baseline = patch.android.lint_baseline;
        if (self.android.lint_config == null) self.android.lint_config = patch.android.lint_config;
        if (patch.android.lint_check_only.len > 0) self.android.lint_check_only = try std.mem.concat(alloc, []const u8, &.{ self.android.lint_check_only, patch.android.lint_check_only });
        if (patch.android.lint_enable.len > 0) self.android.lint_enable = try std.mem.concat(alloc, []const u8, &.{ self.android.lint_enable, patch.android.lint_enable });
        if (patch.android.lint_error.len > 0) self.android.lint_error = try std.mem.concat(alloc, []const u8, &.{ self.android.lint_error, patch.android.lint_error });
        if (patch.android.lint_warning.len > 0) self.android.lint_warning = try std.mem.concat(alloc, []const u8, &.{ self.android.lint_warning, patch.android.lint_warning });
        if (patch.android.lint_fatal.len > 0) self.android.lint_fatal = try std.mem.concat(alloc, []const u8, &.{ self.android.lint_fatal, patch.android.lint_fatal });
        if (patch.android.lint_sarif_report) self.android.lint_sarif_report = true;
        if (patch.android.lint_xml_report) self.android.lint_xml_report = true;
        if (patch.android.data_binding_enabled) self.android.data_binding_enabled = true;
        if (patch.android.unit_tests_return_defaults) self.android.unit_tests_return_defaults = true;
        if (patch.android.unit_tests_include_resources) self.android.unit_tests_include_resources = true;
        if (self.java.test_system_properties.len == 0) self.java.test_system_properties = patch.java.test_system_properties;
        if (self.java.test_environment.len == 0) self.java.test_environment = patch.java.test_environment;
        if (patch.java.test_include_tags.len > 0) self.java.test_include_tags = try std.mem.concat(alloc, []const u8, &.{ self.java.test_include_tags, patch.java.test_include_tags });
        if (patch.java.test_exclude_tags.len > 0) self.java.test_exclude_tags = try std.mem.concat(alloc, []const u8, &.{ self.java.test_exclude_tags, patch.java.test_exclude_tags });
        if (self.java.jacoco_agent_jar == null) self.java.jacoco_agent_jar = patch.java.jacoco_agent_jar;
        if (patch.kotlin.all_open_annotations.len > 0) {
            self.kotlin.all_open_annotations = try std.mem.concat(alloc, []const u8, &.{ self.kotlin.all_open_annotations, patch.kotlin.all_open_annotations });
        }
        if (patch.kotlin.no_arg_annotations.len > 0) {
            self.kotlin.no_arg_annotations = try std.mem.concat(alloc, []const u8, &.{ self.kotlin.no_arg_annotations, patch.kotlin.no_arg_annotations });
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
        if (patch.android.abi_splits) |s| self.android.abi_splits = s;
        if (patch.android.density_splits) |s| self.android.density_splits = s;
        if (patch.android.crashlytics_mapping_upload) |b| self.android.crashlytics_mapping_upload = b;
        if (patch.android.crashlytics_native_symbols) |b| self.android.crashlytics_native_symbols = b;
        if (patch.android.core_library_desugaring_enabled) self.android.core_library_desugaring_enabled = true;
        if (patch.android.non_transitive_r_class) |b| self.android.non_transitive_r_class = b;
        if (patch.android.non_final_res_ids) |b| self.android.non_final_res_ids = b;
        if (patch.android.packaging_excludes.len > 0) {
            self.android.packaging_excludes = try std.mem.concat(alloc, []const u8, &.{ self.android.packaging_excludes, patch.android.packaging_excludes });
        }
        if (patch.android.packaging.merges.len > 0) {
            self.android.packaging.merges = try std.mem.concat(alloc, []const u8, &.{ self.android.packaging.merges, patch.android.packaging.merges });
        }
        if (patch.android.packaging.pick_firsts.len > 0) {
            self.android.packaging.pick_firsts = try std.mem.concat(alloc, []const u8, &.{ self.android.packaging.pick_firsts, patch.android.packaging.pick_firsts });
        }
        if (patch.android.packaging.do_not_strip.len > 0) {
            self.android.packaging.do_not_strip = try std.mem.concat(alloc, []const u8, &.{ self.android.packaging.do_not_strip, patch.android.packaging.do_not_strip });
        }
        if (patch.android.packaging.jni_use_legacy_packaging) |b| self.android.packaging.jni_use_legacy_packaging = b;
        if (patch.android.packaging.dex_use_legacy_packaging) |b| self.android.packaging.dex_use_legacy_packaging = b;
        if (patch.android.bundle.language_split) |b| self.android.bundle.language_split = b;
        if (patch.android.bundle.density_split) |b| self.android.bundle.density_split = b;
        if (patch.android.bundle.abi_split) |b| self.android.bundle.abi_split = b;
        if (patch.android.bundle.texture_split) |b| self.android.bundle.texture_split = b;
        if (patch.android.bundle.device_tier_split) |b| self.android.bundle.device_tier_split = b;
        if (patch.android.bundle.country_set_split) |b| self.android.bundle.country_set_split = b;
        if (patch.android.bundle.store_archive) |b| self.android.bundle.store_archive = b;
        if (patch.android.publishing.single_variant) |sv| self.android.publishing.single_variant = sv;
        if (patch.android.publishing.with_sources_jar) self.android.publishing.with_sources_jar = true;
        if (patch.android.publishing.with_javadoc_jar) self.android.publishing.with_javadoc_jar = true;
        if (patch.android.publishing.all_variants) self.android.publishing.all_variants = true;
        if (patch.android.dynamic_features.len > 0) {
            self.android.dynamic_features = try std.mem.concat(alloc, []const u8, &.{ self.android.dynamic_features, patch.android.dynamic_features });
        }
        if (patch.android.asset_packs.len > 0) {
            self.android.asset_packs = try std.mem.concat(alloc, []const u8, &.{ self.android.asset_packs, patch.android.asset_packs });
        }
        if (patch.android.target_project_path) |tp| self.android.target_project_path = tp;
        if (patch.android.test_fixtures_enabled) self.android.test_fixtures_enabled = true;
        if (patch.android.asset_pack_name) |apn| self.android.asset_pack_name = apn;
        if (!std.mem.eql(u8, patch.android.asset_pack_delivery, "install-time")) self.android.asset_pack_delivery = patch.android.asset_pack_delivery;
        if (patch.android.android_resources.no_compress.len > 0) {
            self.android.android_resources.no_compress = try std.mem.concat(alloc, []const u8, &.{ self.android.android_resources.no_compress, patch.android.android_resources.no_compress });
        }
        if (patch.android.android_resources.ignore_assets_pattern) |s| self.android.android_resources.ignore_assets_pattern = s;
        if (patch.android.android_resources.additional_parameters.len > 0) {
            self.android.android_resources.additional_parameters = try std.mem.concat(alloc, []const u8, &.{ self.android.android_resources.additional_parameters, patch.android.android_resources.additional_parameters });
        }
        if (patch.android.android_resources.cruncher_enabled) |b| self.android.android_resources.cruncher_enabled = b;
        if (patch.android.android_resources.locale_filters.len > 0) {
            self.android.android_resources.locale_filters = try std.mem.concat(alloc, []const u8, &.{ self.android.android_resources.locale_filters, patch.android.android_resources.locale_filters });
        }
        if (patch.android.android_resources.generate_locale_config) self.android.android_resources.generate_locale_config = true;
        if (patch.android.vector_drawables.use_support_library) self.android.vector_drawables.use_support_library = true;
        if (patch.android.vector_drawables.generated_densities.len > 0) {
            self.android.vector_drawables.generated_densities = try std.mem.concat(alloc, []const u8, &.{ self.android.vector_drawables.generated_densities, patch.android.vector_drawables.generated_densities });
        }
        if (patch.android.res_values.len > 0) {
            self.android.res_values = try std.mem.concat(alloc, ResValueEntry, &.{ self.android.res_values, patch.android.res_values });
        }
        if (patch.android.consumer_proguard_files.len > 0) {
            self.android.consumer_proguard_files = try std.mem.concat(alloc, []const u8, &.{ self.android.consumer_proguard_files, patch.android.consumer_proguard_files });
        }
        if (patch.android.source_sets.len > 0) {
            self.android.source_sets = try std.mem.concat(alloc, SourceSetOverride, &.{ self.android.source_sets, patch.android.source_sets });
        }
        if (patch.android.manifest_placeholders.len > 0) {
            var merged: std.ArrayList(KeyValPair) = .empty;
            for (self.android.manifest_placeholders) |x| try merged.append(alloc, x);
            for (patch.android.manifest_placeholders) |x| try merged.append(alloc, x);
            self.android.manifest_placeholders = try merged.toOwnedSlice(alloc);
        }
        if (patch.android.build_config_fields.len > 0) {
            var merged: std.ArrayList(BuildConfigEntry) = .empty;
            for (self.android.build_config_fields) |x| try merged.append(alloc, x);
            for (patch.android.build_config_fields) |x| try merged.append(alloc, x);
            self.android.build_config_fields = try merged.toOwnedSlice(alloc);
        }
        if (self.android.sqldelight_version == null) self.android.sqldelight_version = patch.android.sqldelight_version;
        if (patch.android.sqldelight_databases.len > 0) {
            self.android.sqldelight_databases = try std.mem.concat(alloc, SqlDelightDatabaseSpec, &.{ self.android.sqldelight_databases, patch.android.sqldelight_databases });
        }
        if (patch.use_junit_platform) self.use_junit_platform = true;
        try self.custom_tasks.appendSlice(alloc, patch.custom_tasks.items);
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

/// `buildCache { remote(HttpBuildCache) {} }`, or `--remote-cache`.
pub const RemoteCache = struct {
    url: []const u8,
    push: bool = false,
    /// `push = System.getenv("CI") != null`
    push_env: ?[]const u8 = null,
    credentials: ?RepoCredentials = null,
};

pub const SettingsModel = struct {
    root_name: []const u8 = "app",
    subprojects: std.ArrayList(SubprojectDecl) = .empty,
    included_builds: std.ArrayList([]const u8) = .empty,
    shared_repos: std.ArrayList(RepoSpec) = .empty,
    version_catalogs: std.ArrayList(KeyValPair) = .empty,
    remote_cache: ?RemoteCache = null,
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
    remote_cache: ?RemoteCache = null,
    cli_properties: std.StringHashMap([]const u8),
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
            .cli_properties = std.StringHashMap([]const u8).init(a),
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
