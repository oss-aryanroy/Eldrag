const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Allocator = std.mem.Allocator;

pub const path = Dir.path;
pub const classpath_sep = if (@import("builtin").os.tag == .windows) ";" else ":";

/// Opens a directory, handling both absolute and relative paths.
pub fn openDir(io: Io, dir_path: []const u8, options: Dir.OpenOptions) Dir.OpenError!Dir {
    if (path.isAbsolute(dir_path)) {
        return Dir.openDirAbsolute(io, dir_path, options);
    }
    return Dir.cwd().openDir(io, dir_path, options);
}

/// Creates a directory and any missing parent directories, following symlinks
/// (e.g., `/tmp` -> `/private/tmp` on macOS) instead of failing with `NotDir`.
pub fn createDirPath(io: Io, dir_path: []const u8) Dir.CreateDirPathOpenError!void {
    if (dir_path.len == 0 or std.mem.eql(u8, dir_path, ".")) return;
    if (dirExists(io, dir_path)) return;

    if (path.dirname(dir_path)) |parent| {
        if (parent.len > 0 and !std.mem.eql(u8, parent, dir_path)) {
            try createDirPath(io, parent);
            var pd = openDir(io, parent, .{}) catch {
                try Dir.cwd().createDirPath(io, dir_path);
                return;
            };
            defer pd.close(io);
            const base = path.basename(dir_path);
            if (base.len == 0) return;
            pd.createDir(io, base, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => if (dirExists(io, dir_path)) return else return error.NotDir,
                else => return err,
            };
            return;
        }
    }
    try Dir.cwd().createDirPath(io, dir_path);
}

/// Opens a file for reading/writing, handling both absolute and relative paths.
pub fn openFile(io: Io, file_path: []const u8, options: Dir.OpenFileOptions) File.OpenError!File {
    if (path.isAbsolute(file_path)) {
        return Dir.openFileAbsolute(io, file_path, options);
    }
    return Dir.cwd().openFile(io, file_path, options);
}

/// Reads an entire file into a newly allocated buffer up to `max_bytes`.
pub fn readFileAlloc(gpa: Allocator, io: Io, file_path: []const u8, max_bytes: usize) ![]u8 {
    return Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(max_bytes));
}

/// Atomically writes `data` to `file_path`, creating parent directories as needed.
pub fn writeFileAtomic(gpa: Allocator, io: Io, file_path: []const u8, data: []const u8) !void {
    if (path.dirname(file_path)) |parent| {
        try createDirPath(io, parent);
    }
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const suffix = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(gpa, "{s}.tmp.{s}", .{ file_path, suffix });
    defer gpa.free(tmp_path);

    {
        var file = try Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        errdefer {
            file.close(io);
            Dir.cwd().deleteFile(io, tmp_path) catch {};
        }
        try file.writeStreamingAll(io, data);
        file.close(io);
    }

    try Dir.rename(Dir.cwd(), tmp_path, Dir.cwd(), file_path, io);
}

/// Writes `data` to `file_path` (non-atomic overwrite, creating parents).
pub fn writeFile(io: Io, file_path: []const u8, data: []const u8) !void {
    if (path.dirname(file_path)) |parent| {
        try createDirPath(io, parent);
    }
    try Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = data });
}

/// Stats a file, handling both absolute and relative paths.
pub fn statFile(io: Io, file_path: []const u8) Dir.StatFileError!File.Stat {
    return Dir.cwd().statFile(io, file_path, .{});
}

/// Returns true if `file_path` exists and is a regular file (or symlink to one).
pub fn fileExists(io: Io, file_path: []const u8) bool {
    const st = statFile(io, file_path) catch return false;
    return st.kind == .file;
}

/// Returns true if `dir_path` exists and can be opened as a directory.
pub fn dirExists(io: Io, dir_path: []const u8) bool {
    var d = openDir(io, dir_path, .{}) catch return false;
    d.close(io);
    return true;
}

/// Deletes a file if it exists; ignores FileNotFound.
pub fn deleteFileIfExists(io: Io, file_path: []const u8) !void {
    Dir.cwd().deleteFile(io, file_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}

/// Recursively deletes a directory tree if it exists.
pub fn deleteTreeIfExists(io: Io, dir_path: []const u8) !void {
    try Dir.cwd().deleteTree(io, dir_path);
}

/// Creates a hard link from `src_path` to `dst_path`, falling back to copy if cross-device.
/// Replaces an existing destination file if present. Returns true if hard-linked, false if copied.
pub fn hardLinkOrCopy(io: Io, src_path: []const u8, dst_path: []const u8) !bool {
    if (path.dirname(dst_path)) |parent| {
        try createDirPath(io, parent);
    }
    try deleteFileIfExists(io, dst_path);

    Dir.hardLink(Dir.cwd(), src_path, Dir.cwd(), dst_path, io, .{}) catch |err| switch (err) {
        error.CrossDevice, error.OperationUnsupported, error.AccessDenied => {
            try copyFileCreatingParents(io, src_path, dst_path);
            return false;
        },
        else => return err,
    };
    return true;
}

/// Copies `src_path` to `dst_path`, creating parent directories and replacing destination.
pub fn copyFileCreatingParents(io: Io, src_path: []const u8, dst_path: []const u8) !void {
    if (path.dirname(dst_path)) |parent| {
        try createDirPath(io, parent);
    }
    try Dir.copyFile(Dir.cwd(), src_path, Dir.cwd(), dst_path, io, .{
        .make_path = true,
        .replace = true,
    });
}

/// Resolves a path to its canonical absolute path. Caller owns returned slice.
pub fn realPathAlloc(gpa: Allocator, io: Io, target_path: []const u8) ![]u8 {
    const z = try Dir.cwd().realPathFileAlloc(io, target_path, gpa);
    const out = try gpa.dupe(u8, z);
    gpa.free(z);
    return out;
}

/// Recursively collects regular files inside `root_dir`, optionally matching `ext_filter` (e.g., ".java").
/// Returned relative paths (with `/` separators) are heap-allocated and lexicographically sorted.
/// If `root_dir` does not exist, returns an empty slice.
pub fn collectFilesSorted(
    gpa: Allocator,
    io: Io,
    root_dir: []const u8,
    ext_filter: ?[]const u8,
) ![][]u8 {
    var results: std.ArrayList([]u8) = .empty;
    errdefer {
        for (results.items) |item| gpa.free(item);
        results.deinit(gpa);
    }

    var dir = openDir(io, root_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return try results.toOwnedSlice(gpa),
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (ext_filter) |ext| {
            if (!std.mem.endsWith(u8, entry.basename, ext)) continue;
        }
        const normalized = try gpa.dupe(u8, entry.path);
        if (path.sep != '/') {
            std.mem.replaceScalar(u8, normalized, path.sep, '/');
        }
        try results.append(gpa, normalized);
    }

    std.mem.sort([]u8, results.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    return try results.toOwnedSlice(gpa);
}

/// Recursively collects regular files inside `root_dir`, skipping any directory whose basename
/// appears in `skip_dirs`, and optionally matching `ext_filter` (e.g., ".java").
pub fn collectFilesFilteredSorted(
    gpa: Allocator,
    io: Io,
    root_dir: []const u8,
    ext_filter: ?[]const u8,
    skip_dirs: []const []const u8,
) ![][]u8 {
    var results: std.ArrayList([]u8) = .empty;
    errdefer {
        for (results.items) |item| gpa.free(item);
        results.deinit(gpa);
    }

    var dir = openDir(io, root_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return try results.toOwnedSlice(gpa),
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            var skip = false;
            for (skip_dirs) |sd| {
                if (std.mem.eql(u8, entry.basename, sd)) {
                    skip = true;
                    break;
                }
            }
            if (!skip) {
                try walker.enter(io, entry);
            }
            continue;
        }
        if (entry.kind != .file) continue;
        if (ext_filter) |ext| {
            if (!std.mem.endsWith(u8, entry.basename, ext)) continue;
        }
        const normalized = try gpa.dupe(u8, entry.path);
        if (path.sep != '/') {
            std.mem.replaceScalar(u8, normalized, path.sep, '/');
        }
        try results.append(gpa, normalized);
    }

    std.mem.sort([]u8, results.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    return try results.toOwnedSlice(gpa);
}

/// Frees a list of strings allocated with `gpa`.
pub fn freeStringList(gpa: Allocator, items: [][]u8) void {
    for (items) |item| gpa.free(item);
    gpa.free(items);
}

/// Joins path segments cleanly using `Dir.path.join`.
pub fn joinPath(gpa: Allocator, parts: []const []const u8) ![]u8 {
    return path.join(gpa, parts);
}

/// Resolves `rel_or_abs` against `base_dir`, returning an owned path.
pub fn resolvePath(gpa: Allocator, base_dir: []const u8, rel_or_abs: []const u8) ![]u8 {
    if (path.isAbsolute(rel_or_abs)) {
        return try gpa.dupe(u8, rel_or_abs);
    }
    return try path.join(gpa, &.{ base_dir, rel_or_abs });
}

/// Ant-style match as Gradle's packaging and fileTree patterns use it: `*` and `?` stay inside
/// one path segment, `**` spans any number of them, `{a,b}` is a choice and a leading `/` is ignored.
pub fn antMatch(pattern: []const u8, target_path: []const u8) bool {
    const pat = std.mem.trimStart(u8, pattern, "/");
    const target = std.mem.trimStart(u8, target_path, "/");
    if (std.mem.indexOfScalar(u8, pat, '{')) |open| {
        if (std.mem.indexOfScalarPos(u8, pat, open, '}')) |close| {
            var alts = std.mem.splitScalar(u8, pat[open + 1 .. close], ',');
            while (alts.next()) |alt| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const expanded = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ pat[0..open], alt, pat[close + 1 ..] }) catch continue;
                if (antMatch(expanded, target)) return true;
            }
            return false;
        }
    }
    return matchSegments(pat, target);
}

fn matchSegments(pat: []const u8, target_path: []const u8) bool {
    if (std.mem.startsWith(u8, pat, "**")) {
        const rest = if (pat.len > 2 and pat[2] == '/') pat[3..] else pat[2..];
        if (rest.len == 0) return true;
        var tail = target_path;
        while (true) {
            if (matchSegments(rest, tail)) return true;
            const slash = std.mem.indexOfScalar(u8, tail, '/') orelse return false;
            tail = tail[slash + 1 ..];
        }
    }
    const ps = std.mem.indexOfScalar(u8, pat, '/');
    const ts = std.mem.indexOfScalar(u8, target_path, '/');
    if (!matchSegment(pat[0 .. ps orelse pat.len], target_path[0 .. ts orelse target_path.len])) return false;
    if (ps == null or ts == null) return ps == null and ts == null;
    return matchSegments(pat[ps.? + 1 ..], target_path[ts.? + 1 ..]);
}

fn matchSegment(pat: []const u8, text: []const u8) bool {
    if (pat.len == 0) return text.len == 0;
    return switch (pat[0]) {
        '*' => matchSegment(pat[1..], text) or (text.len > 0 and matchSegment(pat, text[1..])),
        '?' => text.len > 0 and matchSegment(pat[1..], text[1..]),
        else => text.len > 0 and pat[0] == text[0] and matchSegment(pat[1..], text[1..]),
    };
}

test "writeFileAtomic, readFileAlloc, hardLinkOrCopy, collectFilesSorted" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const file_a = try path.join(gpa, &.{ base, "sub", "alpha.java" });
    defer gpa.free(file_a);
    const file_b = try path.join(gpa, &.{ base, "sub", "nested", "beta.java" });
    defer gpa.free(file_b);
    const file_c = try path.join(gpa, &.{ base, "sub", "ignore.txt" });
    defer gpa.free(file_c);

    try writeFileAtomic(gpa, io, file_a, "class Alpha {}\n");
    try writeFileAtomic(gpa, io, file_b, "class Beta {}\n");
    try writeFileAtomic(gpa, io, file_c, "text\n");

    const read_back = try readFileAlloc(gpa, io, file_a, 1024);
    defer gpa.free(read_back);
    try testing.expectEqualStrings("class Alpha {}\n", read_back);

    const link_dst = try path.join(gpa, &.{ base, "links", "alpha_link.java" });
    defer gpa.free(link_dst);
    _ = try hardLinkOrCopy(io, file_a, link_dst);
    const link_content = try readFileAlloc(gpa, io, link_dst, 1024);
    defer gpa.free(link_content);
    try testing.expectEqualStrings("class Alpha {}\n", link_content);

    const sub_dir = try path.join(gpa, &.{ base, "sub" });
    defer gpa.free(sub_dir);
    const collected = try collectFilesSorted(gpa, io, sub_dir, ".java");
    defer freeStringList(gpa, collected);

    try testing.expectEqual(@as(usize, 2), collected.len);
    try testing.expectEqualStrings("alpha.java", collected[0]);
    try testing.expectEqualStrings("nested/beta.java", collected[1]);

    const missing = try collectFilesSorted(gpa, io, "/nonexistent-eldrag-test-dir", ".java");
    defer freeStringList(gpa, missing);
    try testing.expectEqual(@as(usize, 0), missing.len);
}
