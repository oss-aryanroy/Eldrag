const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const iface = @import("interface.zig");
const java_tc = @import("java.zig");
const model = @import("../model/build_model.zig");
const resolver_mod = @import("../deps/resolver.zig");
const cas_mod = @import("../cache/cas.zig");

pub const PluginSet = struct {
    /// Artifacts under `org.jetbrains.kotlin`, published at the compiler's own version.
    artifacts: []const []const u8 = &.{},
    /// `-P` options.
    options: []const []const u8 = &.{},
};

/// The compiler plugins a project's Gradle plugins stand for.
pub fn compilerPlugins(a: Allocator, p: *const model.ProjectConfig) !PluginSet {
    var artifacts: std.ArrayList([]const u8) = .empty;
    var options: std.ArrayList([]const u8) = .empty;
    if (p.hasPlugin(.kotlin_compose) or p.android.compose_enabled) try artifacts.append(a, "kotlin-compose-compiler-plugin-embeddable");
    if (p.hasPlugin(.kotlin_serialization)) try artifacts.append(a, "kotlin-serialization-compiler-plugin-embeddable");
    if (p.hasPlugin(.kotlin_parcelize)) try artifacts.append(a, "kotlin-parcelize-compiler");

    const spring = p.hasPlugin(.kotlin_spring);
    if (spring or p.hasPlugin(.kotlin_allopen)) {
        try artifacts.append(a, "kotlin-allopen-compiler-plugin-embeddable");
        if (spring) try options.append(a, "plugin:org.jetbrains.kotlin.allopen:preset=spring");
        for (p.kotlin.all_open_annotations) |name| try options.append(a, try std.fmt.allocPrint(a, "plugin:org.jetbrains.kotlin.allopen:annotation={s}", .{name}));
    }
    const jpa = p.hasPlugin(.kotlin_jpa);
    if (jpa or p.hasPlugin(.kotlin_noarg)) {
        try artifacts.append(a, "kotlin-noarg-compiler-plugin-embeddable");
        if (jpa) try options.append(a, "plugin:org.jetbrains.kotlin.noarg:preset=jpa");
        for (p.kotlin.no_arg_annotations) |name| try options.append(a, try std.fmt.allocPrint(a, "plugin:org.jetbrains.kotlin.noarg:annotation={s}", .{name}));
    }
    return .{ .artifacts = artifacts.items, .options = options.items };
}

/// The plugin jars alone: whatever else they depend on is already on the compiler's own classpath.
pub fn resolvePluginJars(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    cas: ?*cas_mod.CacheStore,
    resolver_options: resolver_mod.ResolveOptions,
    repos: []const model.RepoSpec,
    artifacts: []const []const u8,
    version: []const u8,
) ![]const []const u8 {
    if (artifacts.len == 0) return &.{};
    var client = resolver_mod.Resolver.init(gpa, io, cas, resolver_options);
    defer client.deinit();
    const deps = try a.alloc(model.ExternalDep, artifacts.len);
    for (artifacts, deps) |name, *dep| dep.* = .{ .group = "org.jetbrains.kotlin", .artifact = name, .version = version };
    var result = try client.resolve(deps, repos);
    defer result.deinit();
    const jars = try a.alloc([]const u8, artifacts.len);
    next: for (artifacts, jars) |name, *jar| {
        for (result.artifacts) |art| {
            if (std.mem.eql(u8, art.coord.artifact, name)) {
                jar.* = try a.dupe(u8, art.jar_path);
                continue :next;
            }
        }
        return error.CompilerPluginNotFound;
    }
    return jars;
}

pub const CompileKotlinOptions = struct {
    module_name: []const u8,
    kt_sources: []const []const u8,
    java_sources: []const []const u8 = &.{}, // passed for joint Java+Kotlin symbol visibility
    output_dir: []const u8,
    argfile_path: []const u8,
    classpath: []const []const u8 = &.{},
    jvm_target: ?[]const u8 = null,
    jvm_default: ?[]const u8 = null,
    friend_paths: []const []const u8 = &.{},
    plugin_jars: []const []const u8 = &.{},
    plugin_options: []const []const u8 = &.{},
    cwd: []const u8,
};

pub fn compileKotlin(
    gpa: Allocator,
    io: Io,
    java_info: *const iface.JavaToolchain,
    kotlin_info: *const iface.KotlinToolchain,
    opts: CompileKotlinOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !java_tc.CompileOutcome {
    try fs_util.createDirPath(io, opts.output_dir);
    if (opts.kt_sources.len == 0) {
        return .{ .success = true, .output = try gpa.dupe(u8, "") };
    }
    if (kotlin_info.mode == .none) {
        return .{
            .success = false,
            .output = try gpa.dupe(u8, "Kotlin toolchain is not initialized"),
        };
    }

    var arg_buf: std.ArrayList(u8) = .empty;
    defer arg_buf.deinit(gpa);

    try java_tc.appendQuotedArg(&arg_buf, gpa, "-d");
    try java_tc.appendQuotedArg(&arg_buf, gpa, opts.output_dir);
    try java_tc.appendQuotedArg(&arg_buf, gpa, "-module-name");
    try java_tc.appendQuotedArg(&arg_buf, gpa, opts.module_name);

    if (opts.jvm_target) |jt| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-jvm-target");
        try java_tc.appendQuotedArg(&arg_buf, gpa, jt);
    }
    if (opts.jvm_default) |jd| {
        const jd_flag = try std.fmt.allocPrint(gpa, "-jvm-default={s}", .{jd});
        defer gpa.free(jd_flag);
        try java_tc.appendQuotedArg(&arg_buf, gpa, jd_flag);
    }
    if (opts.friend_paths.len > 0) {
        const joined_friends = try std.mem.join(gpa, ",", opts.friend_paths);
        defer gpa.free(joined_friends);
        const fp_flag = try std.fmt.allocPrint(gpa, "-Xfriend-paths={s}", .{joined_friends});
        defer gpa.free(fp_flag);
        try java_tc.appendQuotedArg(&arg_buf, gpa, fp_flag);
    }

    // Build classpath; include kotlin-stdlib if not already explicitly provided
    var cp_list: std.ArrayList([]const u8) = .empty;
    defer cp_list.deinit(gpa);
    var has_stdlib = false;
    for (opts.classpath) |entry| {
        try cp_list.append(gpa, entry);
        if (std.mem.indexOf(u8, entry, "kotlin-stdlib") != null) has_stdlib = true;
    }
    if (!has_stdlib) {
        if (kotlin_info.stdlib_jar) |sj| {
            try cp_list.append(gpa, sj);
            has_stdlib = true;
        }
    }

    if (has_stdlib) {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-no-stdlib");
    }
    if (cp_list.items.len > 0) {
        const cp = try std.mem.join(gpa, ":", cp_list.items);
        defer gpa.free(cp);
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-classpath");
        try java_tc.appendQuotedArg(&arg_buf, gpa, cp);
    }

    for (opts.plugin_jars) |pj| {
        const xp = try std.fmt.allocPrint(gpa, "-Xplugin={s}", .{pj});
        defer gpa.free(xp);
        try java_tc.appendQuotedArg(&arg_buf, gpa, xp);
    }
    for (opts.plugin_options) |po| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-P");
        try java_tc.appendQuotedArg(&arg_buf, gpa, po);
    }

    for (opts.kt_sources) |sf| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, sf);
    }
    // Pass joint Java sources so Kotlin code can resolve symbols declared in sibling .java files
    for (opts.java_sources) |jf| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, jf);
    }

    try fs_util.writeFileAtomic(gpa, io, opts.argfile_path, arg_buf.items);
    const at_arg = try std.fmt.allocPrint(gpa, "@{s}", .{opts.argfile_path});
    defer gpa.free(at_arg);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var joined_compiler_cp: ?[]u8 = null;
    defer if (joined_compiler_cp) |jc| gpa.free(jc);

    switch (kotlin_info.mode) {
        .cli_kotlinc => {
            try argv.appendSlice(gpa, &.{ kotlin_info.kotlinc_path.?, at_arg });
        },
        .maven_embeddable => {
            joined_compiler_cp = try std.mem.join(gpa, ":", kotlin_info.compiler_cp);
            try argv.appendSlice(gpa, &.{
                java_info.java_path,
                "-Xmx2048m",
                "-cp",
                joined_compiler_cp.?,
                "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler",
                at_arg,
            });
        },
        .none => unreachable,
    }

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = opts.cwd },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }

    return .{
        .success = res.term.success(),
        .output = try java_tc.joinOutput(gpa, res.stdout, res.stderr),
    };
}

test "compileKotlin compiles Kotlin source when local kotlinc is available" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const bundled = "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc";
    if (!fs_util.fileExists(io, bundled)) return;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const kt_src = try fs_util.path.join(gpa, &.{ base, "src", "Greet.kt" });
    defer gpa.free(kt_src);
    try fs_util.writeFileAtomic(gpa, io, kt_src,
        \\package demo
        \\fun greet(who: String): String = "Hello, $who!"
    );

    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();
    try reg.ensureKotlin(.{}, null);

    const out_dir = try fs_util.path.join(gpa, &.{ base, "classes" });
    defer gpa.free(out_dir);
    const argfile = try fs_util.path.join(gpa, &.{ base, "kotlinc.args" });
    defer gpa.free(argfile);

    const cres = try compileKotlin(gpa, io, &reg.java, &reg.kotlin, .{
        .module_name = "demo",
        .kt_sources = &.{kt_src},
        .output_dir = out_dir,
        .argfile_path = argfile,
        .jvm_target = "21",
        .cwd = base,
    }, null);
    defer gpa.free(cres.output);
    try testing.expect(cres.success);

    const class_file = try fs_util.path.join(gpa, &.{ out_dir, "demo", "GreetKt.class" });
    defer gpa.free(class_file);
    try testing.expect(fs_util.fileExists(io, class_file));
}
