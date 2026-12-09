const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const java_tc = @import("../toolchain/java.zig");
const jar_writer = @import("../toolchain/jar_writer.zig");
const sdk_mod = @import("sdk.zig");

pub const DexOptions = struct {
    java_path: []const u8,
    sdk: *const sdk_mod.AndroidSdk,
    min_sdk: u32,
    debug: bool = true,
    intermediate: bool = false,
    /// Paths to `.jar` files or compiled class directories (dirs are packed into an ephemeral STORE jar).
    input_jars_and_dirs: []const []const u8,
    /// Extra classpath `.jar`s passed via `--classpath` for desugaring when dexing a subset of inputs.
    classpath_jars: []const []const u8 = &.{},
    output_dex_dir: []const u8,
    /// Optional `.zip` output path instead of writing `classes*.dex` into `output_dex_dir`.
    output_zip_path: ?[]const u8 = null,
    scratch_dir: []const u8,
    cwd: []const u8,
};

pub const R8Options = struct {
    java_path: []const u8,
    sdk: *const sdk_mod.AndroidSdk,
    min_sdk: u32,
    debug: bool = false,
    pg_compat: bool = true,
    obfuscate: bool = true,
    input_jars_and_dirs: []const []const u8,
    proguard_files: []const []const u8 = &.{},
    android_resources_in: ?[]const u8 = null,
    android_resources_out: ?[]const u8 = null,
    pg_map_output: ?[]const u8 = null,
    /// A human-readable ART profile, and where R8 writes it renamed to match its output.
    art_profile: ?[2][]const u8 = null,
    thread_count: usize = 0,
    output_dex_dir: []const u8,
    scratch_dir: []const u8,
    cwd: []const u8,
};

pub const DexOutcome = struct {
    success: bool,
    output: []u8,
    dex_files: [][]u8 = &.{},

    pub fn deinit(self: *DexOutcome, gpa: Allocator) void {
        gpa.free(self.output);
        fs_util.freeStringList(gpa, self.dex_files);
    }
};

const StagedDexInputs = struct {
    jar_inputs: std.ArrayList([]u8),

    fn deinit(self: *StagedDexInputs, gpa: Allocator) void {
        for (self.jar_inputs.items) |p| gpa.free(p);
        self.jar_inputs.deinit(gpa);
    }
};

fn stageDexInputs(
    gpa: Allocator,
    io: Io,
    input_jars_and_dirs: []const []const u8,
    scratch_dir: []const u8,
) !StagedDexInputs {
    var jar_inputs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (jar_inputs.items) |p| gpa.free(p);
        jar_inputs.deinit(gpa);
    }
    var class_dirs: std.ArrayList([]const u8) = .empty;
    defer class_dirs.deinit(gpa);

    for (input_jars_and_dirs) |item| {
        if (fs_util.fileExists(io, item)) {
            try jar_inputs.append(gpa, try gpa.dupe(u8, item));
        } else if (fs_util.dirExists(io, item)) {
            try class_dirs.append(gpa, item);
        }
    }

    if (class_dirs.items.len > 0) {
        const out_jar = try fs_util.path.join(gpa, &.{ scratch_dir, "compiled_classes.jar" });
        errdefer gpa.free(out_jar);
        try jar_writer.writeDeterministicJar(gpa, io, .{
            .input_dirs = class_dirs.items,
            .output_jar_path = out_jar,
        });
        // First, so the app's own resources win over a dependency's in R8.
        try jar_inputs.insert(gpa, 0, out_jar);
    }

    return .{ .jar_inputs = jar_inputs };
}

pub fn collectDexFiles(gpa: Allocator, io: Io, output_dex_dir: []const u8) ![][]u8 {
    const dex_rels = try fs_util.collectFilesSorted(gpa, io, output_dex_dir, ".dex");
    defer fs_util.freeStringList(gpa, dex_rels);

    var dex_abs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (dex_abs.items) |p| gpa.free(p);
        dex_abs.deinit(gpa);
    }
    for (dex_rels) |rel| {
        // R8 writes Java resources here too; only the top level holds its DEX.
        if (std.mem.indexOfScalar(u8, rel, '/') != null) continue;
        try dex_abs.append(gpa, try fs_util.path.join(gpa, &.{ output_dex_dir, rel }));
    }
    return dex_abs.toOwnedSlice(gpa);
}

pub fn compileToDex(
    gpa: Allocator,
    io: Io,
    opts: DexOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !DexOutcome {
    try fs_util.createDirPath(io, opts.output_dex_dir);
    try fs_util.createDirPath(io, opts.scratch_dir);

    var staged = try stageDexInputs(gpa, io, opts.input_jars_and_dirs, opts.scratch_dir);
    defer staged.deinit(gpa);

    if (staged.jar_inputs.items.len == 0) {
        return .{
            .success = false,
            .output = try gpa.dupe(u8, "no class or jar inputs provided to D8"),
        };
    }

    var arg_buf: std.ArrayList(u8) = .empty;
    defer arg_buf.deinit(gpa);

    // D8 @argfile uses one literal unquoted argument per line.
    try appendRawLineArg(&arg_buf, gpa, if (opts.debug) "--debug" else "--release");
    if (opts.intermediate) {
        try appendRawLineArg(&arg_buf, gpa, "--intermediate");
    }
    const min_s = try std.fmt.allocPrint(gpa, "{d}", .{opts.min_sdk});
    defer gpa.free(min_s);
    try appendRawLineArg(&arg_buf, gpa, "--min-api");
    try appendRawLineArg(&arg_buf, gpa, min_s);
    try appendRawLineArg(&arg_buf, gpa, "--lib");
    try appendRawLineArg(&arg_buf, gpa, opts.sdk.android_jar);
    for (opts.classpath_jars) |cp_j| {
        if (fs_util.fileExists(io, cp_j)) {
            try appendRawLineArg(&arg_buf, gpa, "--classpath");
            try appendRawLineArg(&arg_buf, gpa, cp_j);
        }
    }
    try appendRawLineArg(&arg_buf, gpa, "--output");
    try appendRawLineArg(&arg_buf, gpa, opts.output_zip_path orelse opts.output_dex_dir);

    for (staged.jar_inputs.items) |ji| {
        try appendRawLineArg(&arg_buf, gpa, ji);
    }

    const argfile_path = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "d8.args" });
    defer gpa.free(argfile_path);
    try fs_util.writeFileAtomic(gpa, io, argfile_path, arg_buf.items);

    const at_arg = try std.fmt.allocPrint(gpa, "@{s}", .{argfile_path});
    defer gpa.free(at_arg);

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{
            opts.java_path,
            "-Xmx2048m",
            "-cp",
            opts.sdk.d8_jar_path,
            "com.android.tools.r8.D8",
            at_arg,
        },
        .cwd = .{ .path = opts.cwd },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }

    // Use-and-throw D8 staging jar immediately
    fs_util.deleteTreeIfExists(io, opts.scratch_dir) catch {};

    const combined = try java_tc.joinOutput(gpa, res.stdout, res.stderr);
    if (!res.term.success()) {
        return .{
            .success = false,
            .output = combined,
        };
    }

    if (opts.output_zip_path != null) {
        return .{
            .success = true,
            .output = combined,
            .dex_files = &.{},
        };
    }
    const dex_abs = try collectDexFiles(gpa, io, opts.output_dex_dir);
    return .{
        .success = true,
        .output = combined,
        .dex_files = dex_abs,
    };
}

pub const default_android_proguard_rules =
    \\-dontusemixedcaseclassnames
    \\-dontskipnonpubliclibraryclasses
    \\-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod,SourceFile,LineNumberTable
    \\-renamesourcefileattribute SourceFile
    \\-keepclassmembers,allowobfuscation class * {
    \\    @androidx.annotation.Keep *;
    \\    @android.support.annotation.Keep *;
    \\    <init>(android.content.Context, android.util.AttributeSet);
    \\    <init>(android.content.Context, android.util.AttributeSet, int);
    \\    <init>(android.content.Context, android.util.AttributeSet, int, int);
    \\    void *(android.view.View);
    \\}
    \\-keep @androidx.annotation.Keep class * { *; }
    \\-keep @android.support.annotation.Keep class * { *; }
    \\-keepclasseswithmembernames,includedescriptorclasses class * {
    \\    native <methods>;
    \\}
    \\-keepclassmembers class * extends android.app.Activity {
    \\    public void *(android.view.View);
    \\}
    \\-keep public class * extends android.app.Activity
    \\-keep public class * extends android.app.Application
    \\-keep public class * extends android.app.Service
    \\-keep public class * extends android.content.BroadcastReceiver
    \\-keep public class * extends android.content.ContentProvider
    \\-keep public class * extends android.app.backup.BackupAgent
    \\-keep public class * extends android.app.Fragment
    \\-keep public class * extends androidx.fragment.app.Fragment
    \\-keepclassmembers class * extends android.content.Context {
    \\    public void *(android.view.View);
    \\    public void *(android.view.MenuItem);
    \\}
    \\-keepclassmembers enum * {
    \\    public static **[] values();
    \\    public static ** valueOf(java.lang.String);
    \\}
    \\-keepclassmembers class * implements android.os.Parcelable {
    \\    public static final ** CREATOR;
    \\}
    \\-keepclassmembers class * implements java.io.Serializable {
    \\    static final long serialVersionUID;
    \\    private static final java.io.ObjectStreamField[] serialPersistentFields;
    \\    !static !transient <fields>;
    \\    private void writeObject(java.io.ObjectOutputStream);
    \\    private void readObject(java.io.ObjectInputStream);
    \\    java.lang.Object writeReplace();
    \\    java.lang.Object readResolve();
    \\}
    \\-keepclasseswithmembers class * {
    \\    public <init>(android.content.Context, android.util.AttributeSet);
    \\}
    \\-keepclasseswithmembers class * {
    \\    public <init>(android.content.Context, android.util.AttributeSet, int);
    \\}
    \\-keepclassmembers class **.R$* {
    \\    public static <fields>;
    \\}
    \\-keep @com.facebook.proguard.annotations.DoNotStrip class * { *; }
    \\-keep @com.facebook.proguard.annotations.DoNotStripAny class * { *; }
    \\-keepclassmembers class * {
    \\    @com.facebook.proguard.annotations.DoNotStrip *;
    \\}
    \\-dontwarn javax.annotation.**
    \\-dontwarn org.checkerframework.**
    \\-dontwarn com.google.errorprone.**
    \\-dontwarn com.google.j2objc.**
    \\-dontwarn org.codehaus.mojo.animal_sniffer.**
    \\-dontwarn org.jspecify.**
    \\-dontwarn org.jetbrains.annotations.**
    \\-dontwarn kotlin.annotations.jvm.**
    \\-dontwarn org.conscrypt.**
    \\-dontwarn org.bouncycastle.**
    \\-dontwarn org.openjsse.**
    \\-dontwarn java.lang.instrument.**
    \\-dontwarn sun.misc.Unsafe
    \\-dontwarn dalvik.system.**
    \\-dontwarn android.os.SystemProperties
    \\-dontwarn com.facebook.proguard.annotations.**
    \\-dontwarn androidx.window.extensions.**
    \\-dontwarn androidx.window.sidecar.**
    \\
;

fn isJarProguardRulePath(fname: []const u8) bool {
    if (fname.len == 0 or std.mem.endsWith(u8, fname, "/")) return false;
    if (std.mem.startsWith(u8, fname, "META-INF/proguard/")) return true;
    if (std.mem.startsWith(u8, fname, "META-INF/com.android.tools/r8/")) return true;
    const from_pref = "META-INF/com.android.tools/r8-from-";
    if (std.mem.startsWith(u8, fname, from_pref)) {
        const rest = fname[from_pref.len..];
        const sep = std.mem.indexOfAny(u8, rest, "./") orelse return false;
        const maj = std.fmt.parseInt(u32, rest[0..sep], 10) catch return false;
        return maj <= 8;
    }
    return false;
}

/// Extracts `META-INF/proguard/*` and R8 rule files bundled inside input JARs.
/// Caller frees returned paths via `fs_util.freeStringList`.
pub fn extractJarProguardRules(
    gpa: Allocator,
    io: Io,
    jar_paths: []const []const u8,
    out_dir: []const u8,
) ![][]u8 {
    try fs_util.createDirPath(io, out_dir);
    var extracted_paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (extracted_paths.items) |p| gpa.free(p);
        extracted_paths.deinit(gpa);
    }

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var read_buf: [16 * 1024]u8 = undefined;

    for (jar_paths, 0..) |jar_p, jar_idx| {
        if (!fs_util.fileExists(io, jar_p)) continue;
        var f = fs_util.openFile(io, jar_p, .{}) catch continue;
        defer f.close(io);

        var rdr = f.reader(io, &read_buf);
        var iter = std.zip.Iterator.init(&rdr) catch continue;
        var entry_idx: usize = 0;
        while (try iter.next()) |ent| {
            entry_idx += 1;
            const fname = ent.getFilename(&rdr, &name_buf, .{ .allow_backslashes = true }) catch continue;
            if (!isJarProguardRulePath(fname)) continue;

            var buf_w: Io.Writer.Allocating = .init(gpa);
            defer buf_w.deinit();
            ent.extractTo(&rdr, &buf_w.writer) catch continue;
            const trimmed = std.mem.trim(u8, buf_w.written(), " \t\r\n");
            if (trimmed.len == 0) continue;

            const out_p = try std.fmt.allocPrint(gpa, "{s}/jar_{d}_{d}.pro", .{ out_dir, jar_idx, entry_idx });
            errdefer gpa.free(out_p);
            try fs_util.writeFileAtomic(gpa, io, out_p, buf_w.written());
            try extracted_paths.append(gpa, out_p);
        }
    }

    return extracted_paths.toOwnedSlice(gpa);
}

pub fn formatR8Argfile(
    gpa: Allocator,
    opts: R8Options,
    default_rules_path: []const u8,
    extra_pg_rules: []const []const u8,
    jar_inputs: []const []const u8,
) ![]u8 {
    var arg_buf: std.ArrayList(u8) = .empty;
    errdefer arg_buf.deinit(gpa);

    try appendRawLineArg(&arg_buf, gpa, if (opts.debug) "--debug" else "--release");
    try appendRawLineArg(&arg_buf, gpa, "--dex");
    if (opts.pg_compat) {
        try appendRawLineArg(&arg_buf, gpa, "--pg-compat");
    }
    if (!opts.obfuscate) {
        try appendRawLineArg(&arg_buf, gpa, "--no-minification");
    }

    const min_s = try std.fmt.allocPrint(gpa, "{d}", .{opts.min_sdk});
    defer gpa.free(min_s);
    try appendRawLineArg(&arg_buf, gpa, "--min-api");
    try appendRawLineArg(&arg_buf, gpa, min_s);

    try appendRawLineArg(&arg_buf, gpa, "--lib");
    try appendRawLineArg(&arg_buf, gpa, opts.sdk.android_jar);

    try appendRawLineArg(&arg_buf, gpa, "--output");
    try appendRawLineArg(&arg_buf, gpa, opts.output_dex_dir);

    if (opts.thread_count > 0) {
        const tc_s = try std.fmt.allocPrint(gpa, "{d}", .{opts.thread_count});
        defer gpa.free(tc_s);
        try appendRawLineArg(&arg_buf, gpa, "--thread-count");
        try appendRawLineArg(&arg_buf, gpa, tc_s);
    }

    if (opts.art_profile) |profile| {
        try appendRawLineArg(&arg_buf, gpa, "--art-profile");
        try appendRawLineArg(&arg_buf, gpa, profile[0]);
        try appendRawLineArg(&arg_buf, gpa, profile[1]);
    }

    if (opts.pg_map_output) |map_p| {
        try appendRawLineArg(&arg_buf, gpa, "--pg-map-output");
        try appendRawLineArg(&arg_buf, gpa, map_p);
    }

    if (opts.android_resources_in) |res_in| {
        if (opts.android_resources_out) |res_out| {
            try appendRawLineArg(&arg_buf, gpa, "--android-resources");
            try appendRawLineArg(&arg_buf, gpa, res_in);
            try appendRawLineArg(&arg_buf, gpa, res_out);
        }
    }

    try appendRawLineArg(&arg_buf, gpa, "--pg-conf");
    try appendRawLineArg(&arg_buf, gpa, default_rules_path);

    for (extra_pg_rules) |pg| {
        try appendRawLineArg(&arg_buf, gpa, "--pg-conf");
        try appendRawLineArg(&arg_buf, gpa, pg);
    }

    for (jar_inputs) |ji| {
        try appendRawLineArg(&arg_buf, gpa, ji);
    }

    return arg_buf.toOwnedSlice(gpa);
}

pub fn shrinkAndCompileToDex(
    gpa: Allocator,
    io: Io,
    opts: R8Options,
    build_metrics: ?*metrics.BuildMetrics,
) !DexOutcome {
    try fs_util.createDirPath(io, opts.output_dex_dir);
    try fs_util.createDirPath(io, opts.scratch_dir);

    var staged = try stageDexInputs(gpa, io, opts.input_jars_and_dirs, opts.scratch_dir);
    defer staged.deinit(gpa);

    if (staged.jar_inputs.items.len == 0) {
        return .{
            .success = false,
            .output = try gpa.dupe(u8, "no class or jar inputs provided to R8"),
        };
    }

    if (opts.pg_map_output) |map_p| {
        if (fs_util.path.dirname(map_p)) |mp| try fs_util.createDirPath(io, mp);
    }
    if (opts.android_resources_out) |ro| {
        if (fs_util.path.dirname(ro)) |rp| try fs_util.createDirPath(io, rp);
    }

    const default_rules_path = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "eldrag-default-android.pro" });
    defer gpa.free(default_rules_path);
    try fs_util.writeFileAtomic(gpa, io, default_rules_path, default_android_proguard_rules);

    const jar_rules_dir = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "jar-proguard" });
    defer gpa.free(jar_rules_dir);
    const jar_rules = try extractJarProguardRules(gpa, io, staged.jar_inputs.items, jar_rules_dir);
    defer fs_util.freeStringList(gpa, jar_rules);

    var all_rules: std.ArrayList([]const u8) = .empty;
    defer all_rules.deinit(gpa);
    var seen_rules = std.StringHashMap(void).init(gpa);
    defer seen_rules.deinit();

    for (jar_rules) |jr| {
        if (!seen_rules.contains(jr)) {
            try seen_rules.put(jr, {});
            try all_rules.append(gpa, jr);
        }
    }
    for (opts.proguard_files) |pf| {
        if (!fs_util.fileExists(io, pf)) continue;
        if (!seen_rules.contains(pf)) {
            try seen_rules.put(pf, {});
            try all_rules.append(gpa, pf);
        }
    }

    const owned_jars = try gpa.alloc([]const u8, staged.jar_inputs.items.len);
    defer gpa.free(owned_jars);
    for (staged.jar_inputs.items, 0..) |ji, i| owned_jars[i] = ji;

    const arg_bytes = try formatR8Argfile(gpa, opts, default_rules_path, all_rules.items, owned_jars);
    defer gpa.free(arg_bytes);

    const argfile_path = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "r8.args" });
    defer gpa.free(argfile_path);
    try fs_util.writeFileAtomic(gpa, io, argfile_path, arg_bytes);

    const at_arg = try std.fmt.allocPrint(gpa, "@{s}", .{argfile_path});
    defer gpa.free(at_arg);

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{
            opts.java_path,
            "-Xmx3072m",
            "-cp",
            opts.sdk.d8_jar_path,
            "com.android.tools.r8.R8",
            at_arg,
        },
        .cwd = .{ .path = opts.cwd },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }

    // Use-and-throw R8 staging jar & extracted ProGuard dir immediately
    fs_util.deleteTreeIfExists(io, opts.scratch_dir) catch {};

    const combined = try java_tc.joinOutput(gpa, res.stdout, res.stderr);
    if (!res.term.success()) {
        return .{
            .success = false,
            .output = combined,
        };
    }

    const dex_abs = try collectDexFiles(gpa, io, opts.output_dex_dir);
    return .{
        .success = true,
        .output = combined,
        .dex_files = dex_abs,
    };
}

fn appendRawLineArg(buf: *std.ArrayList(u8), gpa: Allocator, arg: []const u8) !void {
    try buf.appendSlice(gpa, arg);
    try buf.append(gpa, '\n');
}

test "extractJarProguardRules extracts META-INF/proguard rules and formatR8Argfile formats R8 flags" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const jar_src_dir = try fs_util.path.join(gpa, &.{ base, "jar_in" });
    defer gpa.free(jar_src_dir);
    const pg_entry = try fs_util.path.join(gpa, &.{ jar_src_dir, "META-INF", "proguard", "lib.pro" });
    defer gpa.free(pg_entry);
    try fs_util.writeFileAtomic(gpa, io, pg_entry, "-keep class com.ex.Foo { *; }\n");

    const jar_p = try fs_util.path.join(gpa, &.{ base, "sample-lib.jar" });
    defer gpa.free(jar_p);
    try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{jar_src_dir}, .output_jar_path = jar_p });

    const out_rules_dir = try fs_util.path.join(gpa, &.{ base, "rules_out" });
    defer gpa.free(out_rules_dir);
    const extracted = try extractJarProguardRules(gpa, io, &.{jar_p}, out_rules_dir);
    defer fs_util.freeStringList(gpa, extracted);

    try testing.expectEqual(@as(usize, 1), extracted.len);
    const rule_text = try fs_util.readFileAlloc(gpa, io, extracted[0], 4096);
    defer gpa.free(rule_text);
    try testing.expect(std.mem.indexOf(u8, rule_text, "-keep class com.ex.Foo") != null);

    var fake_sdk: sdk_mod.AndroidSdk = .{
        .gpa = gpa,
        .sdk_root = try gpa.dupe(u8, "/sdk"),
        .build_tools_version = try gpa.dupe(u8, "36.0.0"),
        .build_tools_dir = try gpa.dupe(u8, "/sdk/build-tools/36.0.0"),
        .compile_sdk = 36,
        .android_jar = try gpa.dupe(u8, "/sdk/platforms/android-36/android.jar"),
        .aapt2_path = try gpa.dupe(u8, "/sdk/build-tools/36.0.0/aapt2"),
        .d8_jar_path = try gpa.dupe(u8, "/sdk/build-tools/36.0.0/lib/d8.jar"),
        .apksigner_jar_path = try gpa.dupe(u8, "/sdk/build-tools/36.0.0/lib/apksigner.jar"),
        .zipalign_path = try gpa.dupe(u8, "/sdk/build-tools/36.0.0/zipalign"),
    };
    defer fake_sdk.deinit();

    const args_text = try formatR8Argfile(gpa, .{
        .java_path = "/usr/bin/java",
        .sdk = &fake_sdk,
        .min_sdk = 24,
        .debug = false,
        .pg_compat = true,
        .obfuscate = false,
        .input_jars_and_dirs = &.{jar_p},
        .android_resources_in = "/tmp/proto.ap_",
        .android_resources_out = "/tmp/shrunk.proto.ap_",
        .pg_map_output = "/tmp/mapping.txt",
        .thread_count = 4,
        .output_dex_dir = "/tmp/dex",
        .scratch_dir = "/tmp/r8_scratch",
        .cwd = "/tmp",
    }, "/tmp/default.pro", &.{extracted[0]}, &.{jar_p});
    defer gpa.free(args_text);

    try testing.expect(std.mem.indexOf(u8, args_text, "--release\n--dex\n--pg-compat\n--no-minification\n") != null);
    try testing.expect(std.mem.indexOf(u8, args_text, "--thread-count\n4\n") != null);
    try testing.expect(std.mem.indexOf(u8, args_text, "--pg-map-output\n/tmp/mapping.txt\n") != null);
    try testing.expect(std.mem.indexOf(u8, args_text, "--android-resources\n/tmp/proto.ap_\n/tmp/shrunk.proto.ap_\n") != null);
    try testing.expect(std.mem.indexOf(u8, args_text, "--pg-conf\n/tmp/default.pro\n") != null);
}
