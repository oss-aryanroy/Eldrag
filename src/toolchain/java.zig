const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const iface = @import("interface.zig");

pub const CompileJavaOptions = struct {
    source_files: []const []const u8,
    output_dir: []const u8,
    argfile_path: []const u8,
    classpath: []const []const u8 = &.{},
    release: ?u16 = null,
    source_compat: ?[]const u8 = null,
    target_compat: ?[]const u8 = null,
    cwd: []const u8,
};

pub const CompileOutcome = struct {
    success: bool,
    output: []u8,
};

pub fn compileJava(
    gpa: Allocator,
    io: Io,
    tc: *const iface.JavaToolchain,
    opts: CompileJavaOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !CompileOutcome {
    try fs_util.createDirPath(io, opts.output_dir);
    if (opts.source_files.len == 0) {
        return .{ .success = true, .output = try gpa.dupe(u8, "") };
    }

    var arg_buf: std.ArrayList(u8) = .empty;
    defer arg_buf.deinit(gpa);

    try appendQuotedArg(&arg_buf, gpa, "-encoding");
    try appendQuotedArg(&arg_buf, gpa, "UTF-8");
    try appendQuotedArg(&arg_buf, gpa, "-d");
    try appendQuotedArg(&arg_buf, gpa, opts.output_dir);

    if (opts.release) |rel| {
        const rel_str = try std.fmt.allocPrint(gpa, "{d}", .{rel});
        defer gpa.free(rel_str);
        try appendQuotedArg(&arg_buf, gpa, "--release");
        try appendQuotedArg(&arg_buf, gpa, rel_str);
    } else {
        if (opts.source_compat) |sc| {
            try appendQuotedArg(&arg_buf, gpa, "-source");
            try appendQuotedArg(&arg_buf, gpa, sc);
        }
        if (opts.target_compat) |tc_ver| {
            try appendQuotedArg(&arg_buf, gpa, "-target");
            try appendQuotedArg(&arg_buf, gpa, tc_ver);
        }
    }

    if (opts.classpath.len > 0) {
        const cp = try std.mem.join(gpa, ":", opts.classpath);
        defer gpa.free(cp);
        try appendQuotedArg(&arg_buf, gpa, "-cp");
        try appendQuotedArg(&arg_buf, gpa, cp);
    }

    for (opts.source_files) |sf| {
        try appendQuotedArg(&arg_buf, gpa, sf);
    }

    try fs_util.writeFileAtomic(gpa, io, opts.argfile_path, arg_buf.items);
    const at_arg = try std.fmt.allocPrint(gpa, "@{s}", .{opts.argfile_path});
    defer gpa.free(at_arg);

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ tc.javac_path, at_arg },
        .cwd = .{ .path = opts.cwd },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }

    const combined = try joinOutput(gpa, res.stdout, res.stderr);
    return .{
        .success = res.term.success(),
        .output = combined,
    };
}

pub const TestRunnerKind = enum {
    auto,
    junit4,
    junit5,
    main_method,
};

pub const RunTestsOptions = struct {
    test_class_dirs: []const []const u8,
    classpath: []const []const u8,
    jvm_args: []const []const u8 = &.{},
    cwd: []const u8,
    runner: TestRunnerKind = .auto,
};

/// Discovers compiled `*Test.class` / `*Tests.class` files and executes them via
/// JUnit 5 ConsoleLauncher, JUnit 4 JUnitCore, or direct `java` main invocation.
pub fn runTests(
    gpa: Allocator,
    io: Io,
    tc: *const iface.JavaToolchain,
    opts: RunTestsOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !CompileOutcome {
    var test_classes: std.ArrayList([]u8) = .empty;
    defer {
        for (test_classes.items) |c| gpa.free(c);
        test_classes.deinit(gpa);
    }

    for (opts.test_class_dirs) |dir_p| {
        const files = try fs_util.collectFilesSorted(gpa, io, dir_p, ".class");
        defer fs_util.freeStringList(gpa, files);

        for (files) |rel| {
            // Skip inner classes like FooTest$1.class
            if (std.mem.indexOfScalar(u8, rel, '$') != null) continue;
            const no_ext = rel[0 .. rel.len - ".class".len];
            if (!std.mem.endsWith(u8, no_ext, "Test") and !std.mem.endsWith(u8, no_ext, "Tests")) continue;
            const fqcn = try gpa.dupe(u8, no_ext);
            std.mem.replaceScalar(u8, fqcn, '/', '.');
            try test_classes.append(gpa, fqcn);
        }
    }

    if (test_classes.items.len == 0) {
        return .{ .success = true, .output = try gpa.dupe(u8, "no test classes found") };
    }

    const cp = try std.mem.join(gpa, ":", opts.classpath);
    defer gpa.free(cp);

    var has_junit5 = opts.runner == .junit5;
    var has_junit4 = opts.runner == .junit4;
    if (opts.runner == .auto) {
        for (opts.classpath) |entry| {
            if (std.mem.indexOf(u8, entry, "junit-platform-console") != null or
                std.mem.indexOf(u8, entry, "junit-platform-launcher") != null or
                std.mem.indexOf(u8, entry, "junit-jupiter-engine") != null)
            {
                has_junit5 = true;
            }
            if (std.mem.indexOf(u8, entry, "junit-4.") != null or std.mem.indexOf(u8, entry, "/junit/") != null) {
                has_junit4 = true;
            }
        }
    }

    if (has_junit5) {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, tc.java_path);
        for (opts.jvm_args) |ja| try argv.append(gpa, ja);
        try argv.appendSlice(gpa, &.{ "-cp", cp, "org.junit.platform.console.ConsoleLauncher", "execute", "--disable-banner" });
        for (test_classes.items) |tc_name| {
            try argv.append(gpa, "--select-class");
            try argv.append(gpa, tc_name);
        }
        if (build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(gpa, io, .{
            .argv = argv.items,
            .cwd = .{ .path = opts.cwd },
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
        defer {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        }
        if (res.term.success()) {
            return .{ .success = true, .output = try joinOutput(gpa, res.stdout, res.stderr) };
        }
        // If ConsoleLauncher wasn't on classpath (only jupiter-api/engine was), fall through only if missing class
        if (std.mem.indexOf(u8, res.stderr, "ClassNotFoundException: org.junit.platform.console.ConsoleLauncher") == null) {
            return .{ .success = false, .output = try joinOutput(gpa, res.stdout, res.stderr) };
        }
    }

    if (has_junit4) {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, tc.java_path);
        for (opts.jvm_args) |ja| try argv.append(gpa, ja);
        try argv.appendSlice(gpa, &.{ "-cp", cp, "org.junit.runner.JUnitCore" });
        for (test_classes.items) |tc_name| try argv.append(gpa, tc_name);
        if (build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(gpa, io, .{
            .argv = argv.items,
            .cwd = .{ .path = opts.cwd },
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
        defer {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        }
        return .{ .success = res.term.success(), .output = try joinOutput(gpa, res.stdout, res.stderr) };
    }

    // Direct main-method fallback for zero-dependency test suites
    var all_out: std.ArrayList(u8) = .empty;
    defer all_out.deinit(gpa);
    for (test_classes.items) |tc_name| {
        if (build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ tc.java_path, "-ea", "-cp", cp, tc_name },
            .cwd = .{ .path = opts.cwd },
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
        defer {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        }
        const combined = try joinOutput(gpa, res.stdout, res.stderr);
        defer gpa.free(combined);
        if (combined.len > 0) {
            try all_out.appendSlice(gpa, combined);
            try all_out.append(gpa, '\n');
        }
        if (!res.term.success()) {
            return .{ .success = false, .output = try all_out.toOwnedSlice(gpa) };
        }
    }
    return .{ .success = true, .output = try all_out.toOwnedSlice(gpa) };
}

pub fn appendQuotedArg(buf: *std.ArrayList(u8), gpa: Allocator, arg: []const u8) !void {
    try buf.append(gpa, '"');
    for (arg) |ch| {
        if (ch == '"' or ch == '\\') try buf.append(gpa, '\\');
        try buf.append(gpa, ch);
    }
    try buf.appendSlice(gpa, "\"\n");
}

pub fn joinOutput(gpa: Allocator, stdout: []const u8, stderr: []const u8) ![]u8 {
    const a = std.mem.trim(u8, stdout, " \t\r\n");
    const b = std.mem.trim(u8, stderr, " \t\r\n");
    if (a.len > 0 and b.len > 0) return std.fmt.allocPrint(gpa, "{s}\n{s}", .{ a, b });
    if (a.len > 0) return gpa.dupe(u8, a);
    return gpa.dupe(u8, b);
}

test "compileJava compiles Java source and executes main test class" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const src = try fs_util.path.join(gpa, &.{ base, "src", "HelloTest.java" });
    defer gpa.free(src);
    try fs_util.writeFileAtomic(gpa, io, src,
        \\public class HelloTest {
        \\    public static void main(String[] args) {
        \\        assert 2 + 2 == 4;
        \\        System.out.println("JAVA_OK");
        \\    }
        \\}
    );

    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    const out_dir = try fs_util.path.join(gpa, &.{ base, "classes" });
    defer gpa.free(out_dir);
    const argfile = try fs_util.path.join(gpa, &.{ base, "javac.args" });
    defer gpa.free(argfile);

    const cres = try compileJava(gpa, io, &reg.java, .{
        .source_files = &.{src},
        .output_dir = out_dir,
        .argfile_path = argfile,
        .cwd = base,
    }, null);
    defer gpa.free(cres.output);
    try testing.expect(cres.success);

    const tres = try runTests(gpa, io, &reg.java, .{
        .test_class_dirs = &.{out_dir},
        .classpath = &.{out_dir},
        .cwd = base,
    }, null);
    defer gpa.free(tres.output);
    try testing.expect(tres.success);
    try testing.expect(std.mem.indexOf(u8, tres.output, "JAVA_OK") != null);
}
