//! Baseline profiles: the ART profiles an app and its libraries ship, compiled into
//! `assets/dexopt/baseline.prof{,m}` as AGP does for release builds.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const jar_writer = @import("../toolchain/jar_writer.zig");

/// Appends one profile file, or every `.txt` of a profile directory.
fn append(a: Allocator, gpa: Allocator, io: Io, out: *std.ArrayList(u8), path: []const u8) !void {
    if (fs_util.readFileAlloc(a, io, path, 32 * 1024 * 1024) catch null) |text| {
        try out.appendSlice(a, text);
        try out.append(a, '\n');
        return;
    }
    if (!fs_util.dirExists(io, path)) return;
    const files = try fs_util.collectFilesSorted(gpa, io, path, ".txt");
    defer fs_util.freeStringList(gpa, files);
    for (files) |rel| try append(a, gpa, io, out, try fs_util.path.join(a, &.{ path, rel }));
}

pub const Sources = struct {
    app_dir: []const u8,
    /// The variant's source sets, and its name for generated profiles.
    source_sets: []const []const u8,
    variant: []const u8,
    library_dirs: []const []const u8,
    aar_dirs: []const []const u8,
};

/// Writes every profile into `out_path`; false when there is none.
pub fn merge(a: Allocator, gpa: Allocator, io: Io, s: Sources, out_path: []const u8) !bool {
    var out: std.ArrayList(u8) = .empty;
    for (s.aar_dirs) |dir| try append(a, gpa, io, &out, try fs_util.path.join(a, &.{ dir, "baseline-prof.txt" }));
    for (s.library_dirs) |dir| try append(a, gpa, io, &out, try fs_util.path.join(a, &.{ dir, "src", "main", "baseline-prof.txt" }));
    var sets: std.ArrayList([]const u8) = .empty;
    try sets.append(a, "main");
    try sets.appendSlice(a, s.source_sets);
    // The baselineprofile plugin writes under the variant's name, which is not always a source set.
    for (sets.items) |set| {
        if (std.mem.eql(u8, set, s.variant)) break;
    } else try sets.append(a, s.variant);
    for (sets.items) |set| {
        for ([_][]const u8{ "baseline-prof.txt", "baselineProfiles", "generated/baselineProfiles" }) |name| {
            try append(a, gpa, io, &out, try fs_util.path.join(a, &.{ s.app_dir, "src", set, name }));
        }
    }
    if (std.mem.trim(u8, out.items, " \r\n").len == 0) return false;
    try fs_util.writeFile(io, out_path, out.items);
    return true;
}

/// `profgen` comes with the SDK's command-line tools.
pub fn findProfgen(a: Allocator, io: Io, sdk_root: []const u8) !?[]const u8 {
    const root = try fs_util.path.join(a, &.{ sdk_root, "cmdline-tools" });
    var dir = fs_util.openDir(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var found: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const bin = try fs_util.path.join(a, &.{ root, entry.name, "bin", "profgen" });
        if (!fs_util.fileExists(io, bin)) continue;
        if (std.mem.eql(u8, entry.name, "latest")) return bin;
        found = bin;
    }
    return found;
}

/// Compiles `profile` against the dex files into `<out_dir>/dexopt/`. Returns the tool's output on failure.
pub fn compile(a: Allocator, gpa: Allocator, io: Io, profgen: []const u8, profile: []const u8, dex_files: []const []const u8, out_dir: []const u8, env: ?*const std.process.Environ.Map) !?[]const u8 {
    // profgen reads dex from an APK, which does not exist yet.
    var entries: std.ArrayList(jar_writer.Entry) = .empty;
    for (dex_files) |path| {
        const data = try fs_util.readFileAlloc(a, io, path, 256 * 1024 * 1024);
        try entries.append(a, .{ .archive_path = try a.dupe(u8, fs_util.path.basename(path)), .data = data, .crc32 = std.hash.Crc32.hash(data) });
    }
    const dex_zip = try std.mem.concat(a, u8, &.{ profile, ".dex.zip" });
    try jar_writer.writeEntries(gpa, io, entries.items, dex_zip);
    defer fs_util.deleteFileIfExists(io, dex_zip) catch {};

    const dexopt = try fs_util.path.join(a, &.{ out_dir, "dexopt" });
    try fs_util.createDirPath(io, dexopt);
    const run = try std.process.run(a, io, .{
        .argv = &.{ profgen, "bin", profile, "--apk", dex_zip, "--output", try fs_util.path.join(a, &.{ dexopt, "baseline.prof" }), "--output-meta", try fs_util.path.join(a, &.{ dexopt, "baseline.profm" }) },
        .environ_map = env,
    });
    if (!run.term.success()) return try std.mem.concat(a, u8, &.{ run.stdout, run.stderr });
    return null;
}

test "profiles from libraries, the app and the plugin's output are merged" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const out = try fs_util.path.join(a, &.{ dir, "merged.txt" });
    const sources: Sources = .{
        .app_dir = try fs_util.path.join(a, &.{ dir, "app" }),
        .source_sets = &.{"release"},
        .variant = "freeRelease",
        .library_dirs = &.{},
        .aar_dirs = &.{try fs_util.path.join(a, &.{ dir, "aar" })},
    };
    try testing.expect(!try merge(a, testing.allocator, io, sources, out));
    try fs_util.writeFile(io, try fs_util.path.join(a, &.{ dir, "aar", "baseline-prof.txt" }), "Lfrom/aar;");
    try fs_util.writeFile(io, try fs_util.path.join(a, &.{ dir, "app", "src", "main", "baseline-prof.txt" }), "Lfrom/main;");
    try fs_util.writeFile(io, try fs_util.path.join(a, &.{ dir, "app", "src", "freeRelease", "generated", "baselineProfiles", "startup-prof.txt" }), "Lfrom/plugin;");
    try testing.expect(try merge(a, testing.allocator, io, sources, out));
    try testing.expectEqualStrings("Lfrom/aar;\nLfrom/main;\nLfrom/plugin;\n", try fs_util.readFileAlloc(a, io, out, 4096));
}
