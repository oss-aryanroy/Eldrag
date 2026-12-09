//! Runs the SDK's command line `lint` over what the build already knows, via a project descriptor.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");

pub const Job = struct {
    sdk_root: []const u8,
    java_path: []const u8,
    compile_sdk: u32,
    manifest: []const u8,
    merged_manifest: []const u8,
    source_dirs: []const []const u8,
    test_dirs: []const []const u8,
    /// Sources the build wrote, so resources used only from them do not look unused.
    generated_dirs: []const []const u8,
    resource_dirs: []const []const u8,
    /// Class directories and jars, own and dependencies.
    classpath: []const []const u8,
    config: ?[]const u8 = null,
    baseline: ?[]const u8 = null,
    disable: []const []const u8 = &.{},
    warnings_as_errors: bool = false,
    html_report: []const u8,
    work_dir: []const u8,
    env: ?*const std.process.Environ.Map,
};

/// The JDK's real directory: `java` is often a shim such as macOS's /usr/bin/java.
fn javaHome(a: Allocator, io: Io, java_path: []const u8) !?[]const u8 {
    const res = try std.process.run(a, io, .{ .argv = &.{ java_path, "-XshowSettings:properties", "-version" } });
    var lines = std.mem.splitScalar(u8, res.stderr, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " "), "java.home")) return std.mem.trim(u8, line[eq + 1 ..], " \r");
    }
    return null;
}

pub const Outcome = struct {
    /// False when lint found errors, or could not run.
    clean: bool,
    output: []const u8,
};

fn element(a: Allocator, io: Io, out: *std.ArrayList(u8), tag: []const u8, attr: []const u8, path: []const u8) !void {
    if (!fs_util.dirExists(io, path) and !fs_util.fileExists(io, path)) return;
    var escaped = try std.mem.replaceOwned(u8, a, path, "&", "&amp;");
    escaped = try std.mem.replaceOwned(u8, a, escaped, "\"", "&quot;");
    try out.print(a, "    <{s} {s}=\"{s}\" />\n", .{ tag, attr, escaped });
}

/// Lint wants every source file listed, not its directory.
fn sources(a: Allocator, gpa: Allocator, io: Io, out: *std.ArrayList(u8), dirs: []const []const u8, attrs: []const u8) !void {
    for (dirs) |dir| {
        if (!fs_util.dirExists(io, dir)) continue;
        const files = try fs_util.collectFilesSorted(gpa, io, dir, null);
        defer fs_util.freeStringList(gpa, files);
        for (files) |rel| {
            if (!std.mem.endsWith(u8, rel, ".java") and !std.mem.endsWith(u8, rel, ".kt")) continue;
            var path = try std.mem.replaceOwned(u8, a, try fs_util.path.join(a, &.{ dir, rel }), "&", "&amp;");
            path = try std.mem.replaceOwned(u8, a, path, "\"", "&quot;");
            try out.print(a, "    <src file=\"{s}\"{s} />\n", .{ path, attrs });
        }
    }
}

pub fn run(a: Allocator, gpa: Allocator, io: Io, job: Job) !Outcome {
    var xml: std.ArrayList(u8) = .empty;
    try xml.print(a, "<project>\n  <module name=\"app\" android=\"true\" library=\"false\" compile-sdk-version=\"{d}\">\n", .{job.compile_sdk});
    try element(a, io, &xml, "manifest", "file", job.manifest);
    try element(a, io, &xml, "merged-manifest", "file", job.merged_manifest);
    try sources(a, gpa, io, &xml, job.source_dirs, "");
    try sources(a, gpa, io, &xml, job.test_dirs, " test=\"true\"");
    try sources(a, gpa, io, &xml, job.generated_dirs, " generated=\"true\"");
    for (job.resource_dirs) |d| try element(a, io, &xml, "resource", "file", d);
    for (job.classpath) |c| {
        if (std.mem.endsWith(u8, c, ".jar")) try element(a, io, &xml, "classpath", "jar", c) else try element(a, io, &xml, "classes", "dir", c);
    }
    try xml.appendSlice(a, "  </module>\n</project>\n");

    try fs_util.createDirPath(io, job.work_dir);
    const descriptor = try fs_util.path.join(a, &.{ job.work_dir, "project.xml" });
    try fs_util.writeFileAtomic(gpa, io, descriptor, xml.items);
    try fs_util.createDirPath(io, fs_util.path.dirname(job.html_report) orelse ".");

    const lint = try fs_util.path.join(a, &.{ job.sdk_root, "cmdline-tools", "latest", "bin", "lint" });
    if (!fs_util.fileExists(io, lint)) return .{ .clean = false, .output = try std.fmt.allocPrint(a, "{s} not found; install the SDK command-line tools", .{lint}) };
    const jdk_home = (try javaHome(a, io, job.java_path)) orelse return .{ .clean = false, .output = "cannot find the JDK directory" };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ lint, "--exitcode", "--sdk-home", job.sdk_root, "--jdk-home", jdk_home, "--project", descriptor, "--text", "stdout", "--html", job.html_report });
    if (job.config) |c| try argv.appendSlice(a, &.{ "--config", c });
    if (job.warnings_as_errors) try argv.append(a, "-Werror");
    if (job.baseline) |b| try argv.appendSlice(a, &.{ "--baseline", b });
    // The version comes from the build script, which lint cannot see here.
    try argv.appendSlice(a, &.{ "--disable", try std.mem.join(a, ",", try std.mem.concat(a, []const u8, &.{ &.{"MissingVersion"}, job.disable })) });

    var env = if (job.env) |e| try e.clone(a) else std.process.Environ.Map.init(a);
    try env.put("JAVA_HOME", jdk_home);
    const res = try std.process.run(a, io, .{ .argv = argv.items, .environ_map = &env });
    return .{ .clean = res.term.success(), .output = try std.mem.concat(a, u8, &.{ res.stdout, res.stderr }) };
}
