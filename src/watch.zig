//! Polling file-watcher for `--watch` / `--continuous` incremental rebuilds.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("fs_util.zig");
const hash = @import("hash.zig");

pub const default_skip_dirs = [_][]const u8{
    "build",
    ".git",
    ".gradle",
    ".eldrag",
    "node_modules",
    ".cxx",
    ".idea",
    ".vscode",
    ".zig-cache",
    "zig-out",
    "dist",
    ".bsp",
};

pub const FileSig = struct {
    size: u64,
    mtime_ns: i64,
};

pub const Snapshot = struct {
    gpa: Allocator,
    files: std.StringHashMap(FileSig),
    digest: [64]u8,

    pub fn deinit(self: *Snapshot) void {
        var it = self.files.keyIterator();
        while (it.next()) |kp| self.gpa.free(kp.*);
        self.files.deinit();
    }
};

pub fn takeSnapshot(gpa: Allocator, io: Io, root_dir: []const u8) !Snapshot {
    const rels = try fs_util.collectFilesFilteredSorted(gpa, io, root_dir, null, &default_skip_dirs);
    defer fs_util.freeStringList(gpa, rels);

    var files = std.StringHashMap(FileSig).init(gpa);
    errdefer {
        var it = files.keyIterator();
        while (it.next()) |kp| gpa.free(kp.*);
        files.deinit();
    }

    var h = hash.Hasher.init();
    h.updateTag("eldrag:watch:v1");
    h.updateInt(u64, @intCast(rels.len));

    for (rels) |rel| {
        const full = try fs_util.path.join(gpa, &.{ root_dir, rel });
        defer gpa.free(full);
        const st = fs_util.statFile(io, full) catch continue;
        const mtime_ns: i64 = @intCast(std.math.clamp(st.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64)));
        const sig: FileSig = .{ .size = st.size, .mtime_ns = mtime_ns };
        const key = try gpa.dupe(u8, rel);
        errdefer gpa.free(key);
        try files.put(key, sig);

        h.updateStr(rel);
        h.updateInt(u64, sig.size);
        h.updateInt(i64, sig.mtime_ns);
    }

    return .{
        .gpa = gpa,
        .files = files,
        .digest = h.finalHex(),
    };
}

/// Returns up to `max_items` changed, added, or deleted relative paths between `prev` and `curr`.
pub fn diffSnapshots(gpa: Allocator, prev: *const Snapshot, curr: *const Snapshot, max_items: usize) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }

    var cit = curr.files.iterator();
    while (cit.next()) |kv| {
        if (out.items.len >= max_items) break;
        const old = prev.files.get(kv.key_ptr.*) orelse {
            try out.append(gpa, try gpa.dupe(u8, kv.key_ptr.*));
            continue;
        };
        if (old.size != kv.value_ptr.size or old.mtime_ns != kv.value_ptr.mtime_ns) {
            try out.append(gpa, try gpa.dupe(u8, kv.key_ptr.*));
        }
    }

    var pit = prev.files.keyIterator();
    while (pit.next()) |kp| {
        if (out.items.len >= max_items) break;
        if (!curr.files.contains(kp.*)) {
            try out.append(gpa, try gpa.dupe(u8, kp.*));
        }
    }

    return try out.toOwnedSlice(gpa);
}

pub const ChangeEvent = struct {
    snapshot: Snapshot,
    changed: [][]u8,

    pub fn deinit(self: *ChangeEvent, gpa: Allocator) void {
        self.snapshot.deinit();
        fs_util.freeStringList(gpa, self.changed);
    }
};

/// Polls `root_dir` until a file is created, modified, or deleted, then waits `debounce_ms`
/// to coalesce multi-file saves before returning the updated snapshot.
/// Waits for filesystem changes using macOS `kqueue` (`EVFILT_VNODE`) when available,
/// falling back to bounded polling on other platforms or if `kqueue` cannot watch the root.
fn waitForDirEventKqueue(root_dir: []const u8, timeout_ms: u64) bool {
    const builtin = @import("builtin");
    if (builtin.os.tag != .macos) return false;
    const c = std.c;
    const kq = c.kqueue();
    if (kq < 0) return false;
    defer _ = c.close(kq);
    const fd = std.posix.openat(std.posix.AT.FDCWD, root_dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch return false;
    defer _ = c.close(fd);
    const ev_list = [_]c.Kevent{.{
        .ident = @intCast(fd),
        .filter = c.EVFILT.VNODE,
        .flags = c.EV.ADD | c.EV.CLEAR | c.EV.ENABLE,
        .fflags = c.NOTE.WRITE | c.NOTE.RENAME | c.NOTE.DELETE | c.NOTE.EXTEND,
        .data = 0,
        .udata = 0,
    }};
    const ts: c.timespec = .{
        .sec = @intCast(timeout_ms / 1000),
        .nsec = @intCast((timeout_ms % 1000) * 1_000_000),
    };
    var out_ev: [1]c.Kevent = undefined;
    const rc = c.kevent(kq, &ev_list, ev_list.len, &out_ev, out_ev.len, &ts);
    return rc >= 0;
}

/// Waits on `root_dir` until a file is created, modified, or deleted, then waits `debounce_ms`
/// to coalesce multi-file saves before returning the updated snapshot.
pub fn waitForChange(
    gpa: Allocator,
    io: Io,
    root_dir: []const u8,
    prev: *const Snapshot,
    poll_ms: u64,
    debounce_ms: u64,
) !ChangeEvent {
    while (true) {
        if (!waitForDirEventKqueue(root_dir, poll_ms)) {
            try Io.sleep(io, .fromMilliseconds(@intCast(poll_ms)), .awake);
        }
        var snap = try takeSnapshot(gpa, io, root_dir);
        if (!std.mem.eql(u8, &prev.digest, &snap.digest)) {
            snap.deinit();
            if (debounce_ms > 0) {
                try Io.sleep(io, .fromMilliseconds(@intCast(debounce_ms)), .awake);
            }
            var settled = try takeSnapshot(gpa, io, root_dir);
            errdefer settled.deinit();
            const changed = try diffSnapshots(gpa, prev, &settled, 8);
            return .{
                .snapshot = settled,
                .changed = changed,
            };
        }
        snap.deinit();
    }
}

test "takeSnapshot detects edits, additions, deletions, and ignores build/.git dirs" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const src_a = try fs_util.path.join(gpa, &.{ base, "src", "A.java" });
    defer gpa.free(src_a);
    try fs_util.writeFileAtomic(gpa, io, src_a, "class A {}");

    var s1 = try takeSnapshot(gpa, io, base);
    defer s1.deinit();

    // Ignored directories must not alter digest
    const build_f = try fs_util.path.join(gpa, &.{ base, "build", "out.jar" });
    defer gpa.free(build_f);
    const git_f = try fs_util.path.join(gpa, &.{ base, ".git", "HEAD" });
    defer gpa.free(git_f);
    try fs_util.writeFileAtomic(gpa, io, build_f, "ignored");
    try fs_util.writeFileAtomic(gpa, io, git_f, "ref: refs/heads/main");

    var s2 = try takeSnapshot(gpa, io, base);
    defer s2.deinit();
    try testing.expectEqualStrings(&s1.digest, &s2.digest);

    // Edit file content size -> digest changes and diff reports it
    try fs_util.writeFileAtomic(gpa, io, src_a, "class A { int x; }");
    var s3 = try takeSnapshot(gpa, io, base);
    defer s3.deinit();
    try testing.expect(!std.mem.eql(u8, &s1.digest, &s3.digest));
    const d_edit = try diffSnapshots(gpa, &s1, &s3, 8);
    defer fs_util.freeStringList(gpa, d_edit);
    try testing.expectEqual(@as(usize, 1), d_edit.len);
    try testing.expectEqualStrings("src/A.java", d_edit[0]);

    // Add new file
    const src_b = try fs_util.path.join(gpa, &.{ base, "src", "B.java" });
    defer gpa.free(src_b);
    try fs_util.writeFileAtomic(gpa, io, src_b, "class B {}");
    var s4 = try takeSnapshot(gpa, io, base);
    defer s4.deinit();
    const d_add = try diffSnapshots(gpa, &s3, &s4, 8);
    defer fs_util.freeStringList(gpa, d_add);
    try testing.expectEqual(@as(usize, 1), d_add.len);
    try testing.expectEqualStrings("src/B.java", d_add[0]);

    // Delete file
    try fs_util.deleteFileIfExists(io, src_b);
    var s5 = try takeSnapshot(gpa, io, base);
    defer s5.deinit();
    const d_del = try diffSnapshots(gpa, &s4, &s5, 8);
    defer fs_util.freeStringList(gpa, d_del);
    try testing.expectEqual(@as(usize, 1), d_del.len);
    try testing.expectEqualStrings("src/B.java", d_del[0]);
}
