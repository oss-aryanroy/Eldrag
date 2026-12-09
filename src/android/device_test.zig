//! Instrumented tests: a test APK holding the `src/androidTest` classes, run against the installed app.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const apk_packager = @import("apk_packager.zig");

pub const Dex = struct {
    java_path: []const u8,
    d8_jar: []const u8,
    android_jar: []const u8,
    min_sdk: u32,
    classes_dir: []const u8,
    classpath: []const []const u8,
    out_dir: []const u8,
};

/// D8 over the test classes only. Returns the dex files, or the compiler output.
pub fn dexClasses(a: Allocator, gpa: Allocator, io: Io, job: Dex) !union(enum) { ok: []const []const u8, failed: []const u8 } {
    try fs_util.createDirPath(io, job.out_dir);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ job.java_path, "-cp", job.d8_jar, "com.android.tools.r8.D8", "--debug", "--lib", job.android_jar, "--min-api" });
    try argv.append(a, try std.fmt.allocPrint(a, "{d}", .{job.min_sdk}));
    for (job.classpath) |c| {
        if (fs_util.dirExists(io, c) or fs_util.fileExists(io, c)) try argv.appendSlice(a, &.{ "--classpath", c });
    }
    try argv.appendSlice(a, &.{ "--output", job.out_dir });
    const classes = try fs_util.collectFilesSorted(gpa, io, job.classes_dir, ".class");
    defer fs_util.freeStringList(gpa, classes);
    for (classes) |rel| try argv.append(a, try fs_util.path.join(a, &.{ job.classes_dir, rel }));

    const res = try std.process.run(a, io, .{ .argv = argv.items });
    if (!res.term.success()) return .{ .failed = res.stderr };
    var dex: std.ArrayList([]const u8) = .empty;
    const out = try fs_util.collectFilesSorted(gpa, io, job.out_dir, ".dex");
    defer fs_util.freeStringList(gpa, out);
    for (out) |rel| try dex.append(a, try fs_util.path.join(a, &.{ job.out_dir, rel }));
    return .{ .ok = dex.items };
}

pub const Run = struct {
    aapt2: []const u8,
    adb: []const u8,
    /// How to sign the test APK; the same key as the app.
    sign: apk_packager.SignApkOptions,
    android_jar: []const u8,
    application_id: []const u8,
    runner: []const u8,
    target_sdk: u32,
    dex_files: []const []const u8,
    app_apk: []const u8,
    work_dir: []const u8,
    env: ?*const std.process.Environ.Map,
};

pub const Outcome = struct {
    passed: bool,
    output: []const u8,
};

/// Packages the test APK, installs it beside the app and runs the instrumentation.
pub fn run(a: Allocator, gpa: Allocator, io: Io, job: Run) !Outcome {
    try fs_util.createDirPath(io, job.work_dir);
    const test_id = try std.fmt.allocPrint(a, "{s}.test", .{job.application_id});
    const manifest = try fs_util.path.join(a, &.{ job.work_dir, "AndroidManifest.xml" });
    try fs_util.writeFileAtomic(gpa, io, manifest, try std.fmt.allocPrint(a,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{s}">
        \\    <uses-sdk android:minSdkVersion="{d}" android:targetSdkVersion="{d}" />
        \\    <application android:debuggable="true">
        \\        <uses-library android:name="android.test.runner" android:required="false" />
        \\    </application>
        \\    <instrumentation android:name="{s}" android:targetPackage="{s}" />
        \\</manifest>
        \\
    , .{ test_id, job.sign.min_sdk, job.target_sdk, job.runner, job.application_id }));

    const resources_ap = try fs_util.path.join(a, &.{ job.work_dir, "test.ap_" });
    const linked = try std.process.run(a, io, .{ .argv = &.{ job.aapt2, "link", "-I", job.android_jar, "--manifest", manifest, "-o", resources_ap } });
    if (!linked.term.success()) return .{ .passed = false, .output = linked.stderr };

    const unsigned = try fs_util.path.join(a, &.{ job.work_dir, "test-unsigned.apk" });
    try apk_packager.packageAlignedApk(gpa, io, .{
        .ap_path = resources_ap,
        .dex_files = job.dex_files,
        .native_libs = &.{},
        .output_unsigned_apk_path = unsigned,
    });
    var sign = job.sign;
    sign.unsigned_apk_path = unsigned;
    sign.final_apk_path = try fs_util.path.join(a, &.{ job.work_dir, "test.apk" });
    sign.jarsigner_path = null;
    const signed = try apk_packager.signApk(gpa, io, sign, null);
    defer gpa.free(signed.output);
    if (!signed.success) return .{ .passed = false, .output = try a.dupe(u8, signed.output) };

    for ([_][]const u8{ job.app_apk, sign.final_apk_path }) |apk| {
        const installed = try std.process.run(a, io, .{ .argv = &.{ job.adb, "install", "-r", "-t", apk }, .environ_map = job.env });
        if (!installed.term.success()) return .{ .passed = false, .output = try std.mem.concat(a, u8, &.{ "adb install failed:\n", installed.stdout, installed.stderr }) };
    }
    const ran = try std.process.run(a, io, .{
        .argv = &.{ job.adb, "shell", "am", "instrument", "-w", try std.fmt.allocPrint(a, "{s}/{s}", .{ test_id, job.runner }) },
        .environ_map = job.env,
    });
    const output = try std.mem.concat(a, u8, &.{ ran.stdout, ran.stderr });
    return .{ .passed = ran.term.success() and passed(output), .output = output };
}

/// `am instrument` exits 0 whatever happens, so the report decides.
fn passed(output: []const u8) bool {
    return std.mem.indexOf(u8, output, "\nOK (") != null and std.mem.indexOf(u8, output, "FAILURES!!!") == null;
}

test "only an OK report counts as passing" {
    try std.testing.expect(passed("com.x.Test:..\n\nTime: 0.1\n\nOK (2 tests)\n"));
    try std.testing.expect(!passed("\nFAILURES!!!\nTests run: 2,  Failures: 1\n"));
    try std.testing.expect(!passed("INSTRUMENTATION_RESULT: shortMsg=Process crashed.\n"));
}
