const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const iface = @import("interface.zig");
const model = @import("../model/build_model.zig");

pub const CompileJavaOptions = struct {
    source_files: []const []const u8,
    output_dir: []const u8,
    argfile_path: []const u8,
    classpath: []const []const u8 = &.{},
    release: ?u16 = null,
    source_compat: ?[]const u8 = null,
    target_compat: ?[]const u8 = null,
    /// `annotationProcessor` jars; what they generate lands in `generated_dir`.
    processor_path: []const []const u8 = &.{},
    generated_dir: ?[]const u8 = null,
    no_processing: bool = false,
    processor_args: []const model.KeyValPair = &.{},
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

    if (opts.no_processing) {
        try appendQuotedArg(&arg_buf, gpa, "-proc:none");
    } else if (opts.processor_path.len > 0) {
        const pp = try std.mem.join(gpa, ":", opts.processor_path);
        defer gpa.free(pp);
        try appendQuotedArg(&arg_buf, gpa, "-processorpath");
        try appendQuotedArg(&arg_buf, gpa, pp);
    }
    for (opts.processor_args) |kv| {
        const flag = try std.fmt.allocPrint(gpa, "-A{s}={s}", .{ kv.key, kv.val });
        defer gpa.free(flag);
        try appendQuotedArg(&arg_buf, gpa, flag);
    }
    if (opts.generated_dir) |gd| {
        try fs_util.createDirPath(io, gd);
        try appendQuotedArg(&arg_buf, gpa, "-s");
        try appendQuotedArg(&arg_buf, gpa, gd);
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
    system_properties: []const model.KeyValPair = &.{},
    environment: []const model.KeyValPair = &.{},
    /// `--tests` patterns; empty runs everything.
    filters: []const []const u8 = &.{},
    /// Where the runner for single JUnit 4 methods is written.
    work_dir: []const u8 = "",
};

/// `*` matches any run of characters.
fn glob(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;
    if (pattern[0] == '*') return glob(pattern[1..], text) or (text.len > 0 and glob(pattern, text[1..]));
    return text.len > 0 and pattern[0] == text[0] and glob(pattern[1..], text[1..]);
}

fn matchesClass(pattern: []const u8, fqcn: []const u8) bool {
    const simple = fqcn[if (std.mem.lastIndexOfScalar(u8, fqcn, '.')) |dot| dot + 1 else 0..];
    return glob(pattern, fqcn) or glob(pattern, simple);
}

/// Gradle's `--tests`: a class by simple or full name, or either followed by `.method`.
/// Appends `Class`, or one `Class#method` per method asked for.
fn select(a: Allocator, filters: []const []const u8, fqcn: []const u8, out: *std.ArrayList([]const u8)) !void {
    if (filters.len == 0) return out.append(a, fqcn);
    for (filters) |f| {
        if (matchesClass(f, fqcn)) return out.append(a, fqcn);
    }
    const first = out.items.len;
    for (filters) |f| {
        const dot = std.mem.lastIndexOfScalar(u8, f, '.') orelse continue;
        if (!matchesClass(f[0..dot], fqcn)) continue;
        const method = f[dot + 1 ..];
        // ponytail: a wildcard in the method runs the whole class.
        if (std.mem.indexOfScalar(u8, method, '*') != null) {
            out.shrinkRetainingCapacity(first);
            return out.append(a, fqcn);
        }
        try out.append(a, try std.fmt.allocPrint(a, "{s}#{s}", .{ fqcn, method }));
    }
}

const junit4_methods =
    \\import org.junit.runner.JUnitCore;
    \\import org.junit.runner.Request;
    \\public class EldragRun {
    \\    public static void main(String[] args) throws Exception {
    \\        boolean ok = true;
    \\        for (String arg : args) {
    \\            int at = arg.indexOf('#');
    \\            Class<?> type = Class.forName(at < 0 ? arg : arg.substring(0, at));
    \\            var result = new JUnitCore().run(at < 0 ? Request.aClass(type) : Request.method(type, arg.substring(at + 1)));
    \\            for (var failure : result.getFailures()) System.out.println(failure + "\n" + failure.getTrace());
    \\            System.out.println(arg + ": " + result.getRunCount() + " run, " + result.getFailureCount() + " failed");
    \\            ok &= result.wasSuccessful();
    \\        }
    \\        System.exit(ok ? 0 : 1);
    \\    }
    \\}
    \\
;

test "--tests patterns pick classes and methods" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{}, "a.b.FooTest" },
        .{ &.{"FooTest"}, "a.b.FooTest" },
        .{ &.{"a.*"}, "a.b.FooTest" },
        .{ &.{ "FooTest.adds", "a.b.FooTest.subtracts" }, "a.b.FooTest#adds a.b.FooTest#subtracts" },
        .{ &.{ "FooTest.adds", "FooTest.sub*" }, "a.b.FooTest" },
        .{ &.{"BarTest"}, "" },
    };
    for (cases) |case| {
        var out: std.ArrayList([]const u8) = .empty;
        try select(a, case[0], "a.b.FooTest", &out);
        try std.testing.expectEqualStrings(case[1], try std.mem.join(a, " ", out.items));
    }
}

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
            if (!std.mem.endsWith(u8, no_ext, "Test") and !std.mem.endsWith(u8, no_ext, "Tests")) {
                // Any other name still counts if the class uses a JUnit @Test.
                const path = try fs_util.path.join(gpa, &.{ dir_p, rel });
                defer gpa.free(path);
                const bytes = try fs_util.readFileAlloc(gpa, io, path, 4 * 1024 * 1024);
                defer gpa.free(bytes);
                // A Spock specification is marked rather than named.
                if (std.mem.indexOf(u8, bytes, "Lorg/junit/Test;") == null and std.mem.indexOf(u8, bytes, "Lorg/junit/jupiter/api/Test;") == null and std.mem.indexOf(u8, bytes, "Lorg/spockframework/runtime/model/SpecMetadata;") == null) continue;
            }
            const fqcn = try gpa.dupe(u8, no_ext);
            std.mem.replaceScalar(u8, fqcn, '/', '.');
            try test_classes.append(gpa, fqcn);
        }
    }

    if (test_classes.items.len == 0) {
        return .{ .success = true, .output = try gpa.dupe(u8, "no test classes found") };
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // `Class` or `Class#method`, as `--tests` asks.
    var picked: std.ArrayList([]const u8) = .empty;
    for (test_classes.items) |name| try select(a, opts.filters, name, &picked);
    const one_method = for (picked.items) |name| {
        if (std.mem.indexOfScalar(u8, name, '#') != null) break true;
    } else false;
    if (picked.items.len == 0) {
        return .{ .success = false, .output = try std.fmt.allocPrint(gpa, "no tests found for {s}", .{try std.mem.join(a, ", ", opts.filters)}) };
    }

    // `env K=V java -Dk=v <jvm args>`: what every runner below starts with.
    var launch: std.ArrayList([]const u8) = .empty;
    if (opts.environment.len > 0) {
        try launch.append(a, "/usr/bin/env");
        for (opts.environment) |e| try launch.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ e.key, e.val }));
    }
    try launch.append(a, tc.java_path);
    for (opts.system_properties) |s| try launch.append(a, try std.fmt.allocPrint(a, "-D{s}={s}", .{ s.key, s.val }));
    try launch.appendSlice(a, opts.jvm_args);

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
        try argv.appendSlice(gpa, launch.items);
        try argv.appendSlice(gpa, &.{ "-cp", cp, "org.junit.platform.console.ConsoleLauncher", "execute", "--disable-banner" });
        for (picked.items) |name| {
            try argv.append(gpa, if (std.mem.indexOfScalar(u8, name, '#') != null) "--select-method" else "--select-class");
            try argv.append(gpa, name);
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
        try argv.appendSlice(gpa, launch.items);
        if (one_method) {
            const source = try fs_util.path.join(a, &.{ opts.work_dir, "EldragRun.java" });
            try fs_util.writeFile(io, source, junit4_methods);
            try argv.appendSlice(gpa, &.{ "-cp", cp, source });
        } else {
            try argv.appendSlice(gpa, &.{ "-cp", cp, "org.junit.runner.JUnitCore" });
        }
        try argv.appendSlice(gpa, picked.items);
        if (build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(gpa, io, .{
            .argv = argv.items,
            .cwd = .{ .path = opts.cwd },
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
    for (picked.items) |tc_name| {
        if (build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(gpa, io, .{
            .argv = try std.mem.concat(a, []const u8, &.{ launch.items, &.{ "-ea", "-cp", cp, tc_name } }),
            .cwd = .{ .path = opts.cwd },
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
