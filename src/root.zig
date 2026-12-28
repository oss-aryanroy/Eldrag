pub const fs_util = @import("fs_util.zig");
pub const ephemeral = @import("ephemeral.zig");
pub const hash = @import("hash.zig");
pub const diagnostics = @import("diagnostics.zig");
pub const metrics = @import("metrics.zig");
pub const progress = @import("progress.zig");
pub const watch = @import("watch.zig");

pub const cache = struct {
    pub const index = @import("cache/index.zig");
    pub const cas = @import("cache/cas.zig");
    pub const fingerprint = @import("cache/fingerprint.zig");
};

pub const model = struct {
    pub const build_model = @import("model/build_model.zig");
    pub const version_catalog = @import("model/version_catalog.zig");
    pub const gradle_parser = @import("model/gradle_parser.zig");
    pub const manifest = @import("model/manifest.zig");
};

pub const deps = struct {
    pub const coords = @import("deps/coords.zig");
    pub const pom = @import("deps/pom.zig");
    pub const gradle_module = @import("deps/gradle_module.zig");
    pub const resolver = @import("deps/resolver.zig");
    pub const lockfile = @import("deps/lockfile.zig");
    pub const maven_settings = @import("deps/maven_settings.zig");
};

pub const engine = struct {
    pub const dag = @import("engine/dag.zig");
    pub const scheduler = @import("engine/scheduler.zig");
};

pub const toolchain = struct {
    pub const jar_writer = @import("toolchain/jar_writer.zig");
    pub const abi = @import("toolchain/abi.zig");
    pub const interface = @import("toolchain/interface.zig");
    pub const java = @import("toolchain/java.zig");
    pub const kotlin = @import("toolchain/kotlin.zig");
    pub const kotlin_worker = @import("toolchain/kotlin_worker.zig");
    pub const gradle_bridge = @import("toolchain/gradle_bridge.zig");
};

pub const android = struct {
    pub const sdk = @import("android/sdk.zig");
    pub const aar = @import("android/aar.zig");
    pub const aar_packager = @import("android/aar_packager.zig");
    pub const signing = @import("android/signing.zig");
    pub const variant = @import("android/variant.zig");
    pub const codegen = @import("android/codegen.zig");
    pub const apt = @import("android/apt.zig");
    pub const hilt = @import("android/hilt.zig");
    pub const mockable = @import("android/mockable.zig");
    pub const baseline = @import("android/baseline.zig");
    pub const databinding = @import("android/databinding.zig");
    pub const device_test = @import("android/device_test.zig");
    pub const lint = @import("android/lint.zig");
    pub const task_cache = @import("android/task_cache.zig");
    pub const manifest_merger = @import("android/manifest_merger.zig");
    pub const resources = @import("android/resources.zig");
    pub const prefab = @import("android/prefab.zig");
    pub const ndk_cmake = @import("android/ndk_cmake.zig");
    pub const plugins = @import("android/plugins.zig");
    pub const sqldelight = @import("android/sqldelight.zig");
    pub const ksp = @import("android/ksp.zig");
    pub const react_native = @import("android/react_native.zig");
    pub const dex = @import("android/dex.zig");
    pub const apk_packager = @import("android/apk_packager.zig");
    pub const crashlytics = @import("android/crashlytics.zig");
    pub const pipeline = @import("android/pipeline.zig");
};

pub const build_planner = @import("build_planner.zig");
pub const publish = @import("publish.zig");
pub const bsp = @import("bsp.zig");

test {
    _ = fs_util;
    _ = ephemeral;
    _ = hash;
    _ = diagnostics;
    _ = metrics;
    _ = progress;
    _ = watch;
    _ = cache.index;
    _ = cache.cas;
    _ = cache.fingerprint;
    _ = model.build_model;
    _ = model.version_catalog;
    _ = model.gradle_parser;
    _ = model.manifest;
    _ = deps.coords;
    _ = deps.pom;
    _ = deps.gradle_module;
    _ = deps.resolver;
    _ = deps.lockfile;
    _ = deps.maven_settings;
    _ = engine.dag;
    _ = engine.scheduler;
    _ = toolchain.jar_writer;
    _ = toolchain.abi;
    _ = toolchain.interface;
    _ = toolchain.java;
    _ = toolchain.kotlin;
    _ = toolchain.kotlin_worker;
    _ = toolchain.gradle_bridge;
    _ = android.sdk;
    _ = android.aar;
    _ = android.aar_packager;
    _ = android.signing;
    _ = android.variant;
    _ = android.codegen;
    _ = android.apt;
    _ = android.hilt;
    _ = android.mockable;
    _ = android.baseline;
    _ = android.databinding;
    _ = android.device_test;
    _ = android.lint;
    _ = android.task_cache;
    _ = android.manifest_merger;
    _ = android.resources;
    _ = android.plugins;
    _ = android.sqldelight;
    _ = android.prefab;
    _ = android.ndk_cmake;
    _ = android.ksp;
    _ = android.react_native;
    _ = android.dex;
    _ = android.apk_packager;
    _ = android.crashlytics;
    _ = android.pipeline;
    _ = build_planner;
    _ = publish;
    _ = bsp;
}
