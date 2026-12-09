const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("fs_util.zig");

/// Controls how build inputs, downloads, and intermediates are retained on disk.
pub const StorageMode = enum {
    /// Use-and-throw: 0 bytes written to ~/.eldrag/cache, 0 build/intermediates left behind.
    ephemeral,
    /// Throws away 100% of build intermediates/transforms/APK copies immediately,
    /// retaining only raw downloaded Maven JARs/AARs/POMs in the bounded cache.
    keep_deps,
    /// The default. Task results in the project's build folder, downloads in ~/.eldrag/cache.
    persistent_cas,

    pub fn label(self: StorageMode) []const u8 {
        return switch (self) {
            .ephemeral => "ephemeral",
            .keep_deps => "keep-deps",
            .persistent_cas => "persistent-cas",
        };
    }
};

/// Owns a unique temporary directory under $TMPDIR (or /tmp) that is torn down
/// stage-by-stage during the build and unconditionally deleted on `cleanup()`.
pub const ScratchSpace = struct {
    gpa: Allocator,
    io: Io,
    root_dir: []u8,
    peak_bytes: u64 = 0,
    mutex: Io.Mutex = .init,

    pub fn init(gpa: Allocator, io: Io, env_map: ?*const std.process.Environ.Map) !ScratchSpace {
        const tmp_base_raw = if (env_map) |em|
            (em.get("TMPDIR") orelse "/tmp")
        else
            "/tmp";
        const tmp_base = std.mem.trimEnd(u8, tmp_base_raw, "/");
        const base = if (tmp_base.len > 0) tmp_base else "/tmp";

        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        sweep(gpa, io, base);
        // The process id says whether the folder's owner is still running.
        const dir_name = try std.fmt.allocPrint(gpa, run_prefix ++ "{d}-{s}", .{ processId(), hex });
        defer gpa.free(dir_name);

        const joined = try fs_util.path.join(gpa, &.{ base, dir_name });
        defer gpa.free(joined);
        try fs_util.createDirPath(io, joined);

        const canonical = try fs_util.realPathAlloc(gpa, io, joined);
        return .{
            .gpa = gpa,
            .io = io,
            .root_dir = canonical,
        };
    }

    pub fn subDir(self: *ScratchSpace, name: []const u8) ![]u8 {
        const p = try fs_util.path.join(self.gpa, &.{ self.root_dir, name });
        errdefer self.gpa.free(p);
        try fs_util.createDirPath(self.io, p);
        return p;
    }

    /// Recursively measures current bytes under `root_dir`, updating `peak_bytes`.
    pub fn measureBytes(self: *ScratchSpace) u64 {
        const total = measureTreeBytes(self.gpa, self.io, self.root_dir);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (total > self.peak_bytes) {
            self.peak_bytes = total;
        }
        return total;
    }

    /// Snapshots current peak bytes and immediately deletes `<root_dir>/<name>`.
    pub fn discardSubDir(self: *ScratchSpace, name: []const u8) void {
        _ = self.measureBytes();
        const p = fs_util.path.join(self.gpa, &.{ self.root_dir, name }) catch return;
        defer self.gpa.free(p);
        fs_util.deleteTreeIfExists(self.io, p) catch {};
    }

    /// Unconditionally deletes the entire scratch directory tree and frees memory.
    pub fn cleanup(self: *ScratchSpace) void {
        _ = self.measureBytes();
        fs_util.deleteTreeIfExists(self.io, self.root_dir) catch {};
        self.gpa.free(self.root_dir);
        self.root_dir = &.{};
    }
};

const run_prefix = "eldrag-run-";

fn processId() i64 {
    return if (builtin.os.tag == .windows) 0 else std.posix.system.getpid();
}

/// A build that was interrupted or killed cannot delete its own folder, so the next one does.
fn sweep(gpa: Allocator, io: Io, base: []const u8) void {
    if (builtin.os.tag == .windows) return;
    var dir = fs_util.openDir(io, base, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, run_prefix)) continue;
        const rest = entry.name[run_prefix.len..];
        const dash = std.mem.indexOfScalar(u8, rest, '-') orelse continue;
        const pid = std.fmt.parseInt(std.posix.pid_t, rest[0..dash], 10) catch continue;
        if (pid <= 0) continue;
        // Signal 0 only asks whether the process exists.
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| {
            if (err != error.ProcessNotFound) continue;
            const path = fs_util.path.join(gpa, &.{ base, entry.name }) catch continue;
            defer gpa.free(path);
            fs_util.deleteTreeIfExists(io, path) catch {};
        };
    }
}

pub fn measureTreeBytes(gpa: Allocator, io: Io, dir_path: []const u8) u64 {
    var total: u64 = 0;
    var dir = fs_util.openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var walker = dir.walk(gpa) catch return 0;
    defer walker.deinit();

    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        total += st.size;
    }
    return total;
}

test "ScratchSpace tracks peak bytes, discards stages, and cleans up 100% of files" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    try env.put("TMPDIR", base);

    var root_copy: []u8 = &.{};
    {
        var scratch = try ScratchSpace.init(gpa, io, &env);
        root_copy = try gpa.dupe(u8, scratch.root_dir);
        defer scratch.cleanup();

        const stage1 = try scratch.subDir("stage-aars");
        defer gpa.free(stage1);
        const f1 = try fs_util.path.join(gpa, &.{ stage1, "payload.bin" });
        defer gpa.free(f1);
        try fs_util.writeFileAtomic(gpa, io, f1, "0123456789abcdef");

        const stage2 = try scratch.subDir("stage-dex");
        defer gpa.free(stage2);
        const f2 = try fs_util.path.join(gpa, &.{ stage2, "classes.dex" });
        defer gpa.free(f2);
        try fs_util.writeFileAtomic(gpa, io, f2, "dexdata!");

        const m1 = scratch.measureBytes();
        try testing.expectEqual(@as(u64, 24), m1);

        scratch.discardSubDir("stage-aars");
        try testing.expect(!fs_util.dirExists(io, stage1));
        try testing.expectEqual(@as(u64, 8), scratch.measureBytes());
        try testing.expectEqual(@as(u64, 24), scratch.peak_bytes);
    }
    defer gpa.free(root_copy);

    try testing.expect(!fs_util.dirExists(io, root_copy));
}

test "the next run removes the folder of a dead run, not of a live one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("TMPDIR", base);

    // Beyond any real process id.
    try tmp.dir.createDirPath(io, "eldrag-run-999999999-dead");
    try tmp.dir.createDirPath(io, "eldrag-run-unrelated");
    var live = try ScratchSpace.init(gpa, io, &env);
    defer live.cleanup();
    var second = try ScratchSpace.init(gpa, io, &env);
    defer second.cleanup();

    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "eldrag-run-999999999-dead", .{}));
    try tmp.dir.access(io, "eldrag-run-unrelated", .{});
    try testing.expect(fs_util.dirExists(io, live.root_dir));
}
