//! Data binding, with Google's own tools: the layout step runs before aapt2, then the binding
//! compiler runs as an annotation processor with the app or library's sources.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const model = @import("../model/build_model.zig");

/// Matches the data binding runtime of AGP 8.7.
const version = "8.7.3";

fn dep(artifact: []const u8, ext: []const u8) model.ExternalDep {
    return .{ .group = "androidx.databinding", .artifact = artifact, .version = version, .ext = ext };
}

/// What AGP adds to the app when data binding is on.
pub const runtime = [_]model.ExternalDep{
    dep("databinding-runtime", "aar"),
    dep("databinding-adapters", "aar"),
    dep("databinding-common", "jar"),
    dep("viewbinding", "aar"),
};

pub const compiler = [_]model.ExternalDep{dep("databinding-compiler", "jar")};

/// Strips `<layout>` from the XML, records what it said, and writes the abstract `*Binding` classes.
const layout_step =
    \\import android.databinding.tool.BaseDataBinder;
    \\import android.databinding.tool.DataBindingBuilder;
    \\import android.databinding.tool.LayoutXmlProcessor;
    \\import android.databinding.tool.processing.Scope;
    \\import android.databinding.tool.store.LayoutInfoInput;
    \\import java.io.File;
    \\import java.util.ArrayList;
    \\import java.util.Arrays;
    \\
    \\public class EldragDataBinding {
    \\    public static void main(String[] args) throws Exception {
    \\        String pkg = args[0];
    \\        File work = new File(args[1]);
    \\        boolean isLib = Boolean.parseBoolean(args[2]);
    \\        File info = new File(work, "info"), log = new File(work, "log"), artifacts = new File(work, "artifacts");
    \\        for (File dir : new File[] {info, log, artifacts}) dir.mkdirs();
    \\        var writer = new DataBindingBuilder().createJavaFileWriter(new File(work, "java"));
    \\        for (int i = 3; i < args.length; i += 2) {
    \\            var processor = new LayoutXmlProcessor(pkg, writer, file -> file, true);
    \\            processor.processResources(new LayoutXmlProcessor.ResourceInput(false, new File(args[i]), new File(args[i + 1])), false, true);
    \\            processor.writeLayoutInfoFiles(info);
    \\        }
    \\        var input = new LayoutInfoInput(new LayoutInfoInput.Args(new ArrayList<>(Arrays.asList(info.listFiles())), new ArrayList<>(),
    \\            info, new ArrayList<>(), artifacts, log, pkg, isLib, null, true, false, true));
    \\        new BaseDataBinder(input, (p, name) -> pkg).generateAll(writer);
    \\        Scope.assertNoError();
    \\    }
    \\}
    \\
;

pub const Result = struct {
    /// The processed copy of each resource directory, in the same order.
    res_dirs: []const []const u8,
    java_dir: []const u8,
    /// What the layouts declared; the compiled app depends on it.
    info_dir: []const u8,
    /// For library modules, where the compiler writes `data-binding/` artifacts consumed by the app.
    aar_out_dir: []const u8,
    args: []const model.KeyValPair,
};

pub const Options = struct {
    java_path: []const u8,
    /// The binding compiler and everything it needs.
    tool_jars: []const []const u8,
    package: []const u8,
    min_sdk: u32,
    is_library: bool = false,
    res_dirs: []const []const u8,
    aar_dirs: []const []const u8,
    /// Local library modules' `aar_out_dir`s carrying generated data-binding artifacts.
    extra_dep_artifact_dirs: []const []const u8 = &.{},
    work_dir: []const u8,
};

/// Returns the tool's output on failure.
pub fn process(a: Allocator, gpa: Allocator, io: Io, opts: Options) !union(enum) { ok: Result, failed: []const u8 } {
    const work = opts.work_dir;
    try fs_util.createDirPath(io, work);
    const source = try fs_util.path.join(a, &.{ work, "EldragDataBinding.java" });
    try fs_util.writeFile(io, source, layout_step);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ opts.java_path, "-cp", try std.mem.join(a, ":", opts.tool_jars), source, opts.package, work, if (opts.is_library) "true" else "false" });
    const res_out = try a.alloc([]const u8, opts.res_dirs.len);
    for (opts.res_dirs, res_out, 0..) |dir, *out, i| {
        out.* = try std.fmt.allocPrint(a, "{s}/res-{d}", .{ work, i });
        try fs_util.createDirPath(io, out.*);
        try argv.appendSlice(a, &.{ dir, out.* });
    }
    const run = try std.process.run(a, io, .{ .argv = argv.items });
    if (!run.term.success()) return .{ .failed = try std.mem.concat(a, u8, &.{ run.stdout, run.stderr }) };

    // What data binding libraries tell the compiler about their own adapters and fields.
    const deps_dir = try fs_util.path.join(a, &.{ work, "deps" });
    try fs_util.createDirPath(io, deps_dir);
    for (opts.aar_dirs) |aar| {
        const from = try fs_util.path.join(a, &.{ aar, "data-binding" });
        if (!fs_util.dirExists(io, from)) continue;
        const files = try fs_util.collectFilesSorted(gpa, io, from, null);
        defer fs_util.freeStringList(gpa, files);
        for (files) |rel| try fs_util.copyFileCreatingParents(io, try fs_util.path.join(a, &.{ from, rel }), try fs_util.path.join(a, &.{ deps_dir, rel }));
    }
    for (opts.extra_dep_artifact_dirs) |from| {
        if (!fs_util.dirExists(io, from)) continue;
        const files = try fs_util.collectFilesSorted(gpa, io, from, null);
        defer fs_util.freeStringList(gpa, files);
        for (files) |rel| try fs_util.copyFileCreatingParents(io, try fs_util.path.join(a, &.{ from, rel }), try fs_util.path.join(a, &.{ deps_dir, rel }));
    }

    const java_dir = try fs_util.path.join(a, &.{ work, "java" });
    // The binding compiler starts from this marker.
    try fs_util.writeFile(io, try fs_util.path.join(a, &.{ java_dir, "android", "databinding", "EldragTrigger.java" }),
        \\package android.databinding;
        \\
        \\@androidx.databinding.BindingBuildInfo
        \\public class EldragTrigger {}
        \\
    );

    const info_dir = try fs_util.path.join(a, &.{ work, "info" });
    const aar_out_dir = try fs_util.path.join(a, &.{ work, "aar" });
    try fs_util.createDirPath(io, aar_out_dir);
    var args: std.ArrayList(model.KeyValPair) = .empty;
    for ([_][2][]const u8{
        .{ "artifactType", if (opts.is_library) "LIBRARY" else "APPLICATION" },
        .{ "modulePackage", opts.package },
        .{ "minApi", try std.fmt.allocPrint(a, "{d}", .{opts.min_sdk}) },
        .{ "dependencyArtifactsDir", deps_dir },
        .{ "layoutInfoDir", info_dir },
        // Where the layout step left `<package>-binding_classes.json`, which fills the app's mapper.
        .{ "classLogDir", try fs_util.path.join(a, &.{ work, "artifacts" }) },
        .{ "aarOutDir", aar_out_dir },
        .{ "enableDebugLogs", "0" },
        .{ "printEncodedErrorLogs", "0" },
        .{ "isTestVariant", "0" },
        .{ "enableForTests", "0" },
        .{ "enableV2", "1" },
    }) |kv| {
        try args.append(a, .{ .key = try std.fmt.allocPrint(a, "android.databinding.{s}", .{kv[0]}), .val = kv[1] });
    }
    return .{ .ok = .{ .res_dirs = res_out, .java_dir = java_dir, .info_dir = info_dir, .aar_out_dir = aar_out_dir, .args = args.items } };
}
