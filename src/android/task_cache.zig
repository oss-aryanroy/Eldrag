const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const cas_mod = @import("../cache/cas.zig");
const jar_writer = @import("../toolchain/jar_writer.zig");

pub const CachedJarHit = struct {
    jar_path: []u8,
    sha256: [64]u8,

    pub fn deinit(self: *CachedJarHit, gpa: Allocator) void {
        gpa.free(self.jar_path);
    }
};

pub const FileEntry = struct {
    rel_path: []const u8,
    abs_path: []const u8,
};

pub fn hashFileIfPresent(io: Io, h: *hash.Hasher, label: []const u8, abs_path: []const u8) void {
    h.updateStr(label);
    if (hash.sha256FileWithSize(io, abs_path)) |hr| {
        h.updateInt(u64, hr.size);
        h.updateRaw(&hr.hex);
    } else |_| {
        h.updateTag("<missing>");
    }
}

/// Recursively collects regular files under `dir_path`, skipping any directory whose
/// name matches `skip_dirs`, and optionally filtering by extension or exact filename.
pub fn collectFilesFilteredSorted(
    gpa: Allocator,
    io: Io,
    dir_path: []const u8,
    allowed_exts: ?[]const []const u8,
    exact_names: []const []const u8,
    skip_dirs: []const []const u8,
) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }
    if (!fs_util.dirExists(io, dir_path)) return out.toOwnedSlice(gpa);

    try walkFiltered(gpa, io, dir_path, "", allowed_exts, exact_names, skip_dirs, &out);

    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

fn walkFiltered(
    gpa: Allocator,
    io: Io,
    abs_dir: []const u8,
    rel_prefix: []const u8,
    allowed_exts: ?[]const []const u8,
    exact_names: []const []const u8,
    skip_dirs: []const []const u8,
    out: *std.ArrayList([]u8),
) !void {
    var dir = fs_util.openDir(io, abs_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind == .directory) {
            var skip = false;
            for (skip_dirs) |sd| {
                if (std.mem.eql(u8, ent.name, sd)) {
                    skip = true;
                    break;
                }
            }
            if (skip) continue;

            const sub_abs = try fs_util.path.join(gpa, &.{ abs_dir, ent.name });
            defer gpa.free(sub_abs);
            const sub_rel = if (rel_prefix.len == 0)
                try gpa.dupe(u8, ent.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel_prefix, ent.name });
            defer gpa.free(sub_rel);

            try walkFiltered(gpa, io, sub_abs, sub_rel, allowed_exts, exact_names, skip_dirs, out);
        } else if (ent.kind == .file) {
            var matches = allowed_exts == null;
            if (!matches) {
                for (exact_names) |en| {
                    if (std.mem.eql(u8, ent.name, en)) {
                        matches = true;
                        break;
                    }
                }
            }
            if (!matches) {
                if (allowed_exts) |exts| {
                    for (exts) |ext| {
                        if (std.mem.endsWith(u8, ent.name, ext)) {
                            matches = true;
                            break;
                        }
                    }
                }
            }
            if (!matches) continue;

            const rel = if (rel_prefix.len == 0)
                try gpa.dupe(u8, ent.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel_prefix, ent.name });
            try out.append(gpa, rel);
        }
    }
}

pub fn hashDirTreeFiltered(
    gpa: Allocator,
    io: Io,
    h: *hash.Hasher,
    label: []const u8,
    dir_path: []const u8,
    allowed_exts: ?[]const []const u8,
    exact_names: []const []const u8,
    skip_dirs: []const []const u8,
) !void {
    h.updateStr(label);
    const files = try collectFilesFilteredSorted(gpa, io, dir_path, allowed_exts, exact_names, skip_dirs);
    defer fs_util.freeStringList(gpa, files);

    h.updateInt(u64, @intCast(files.len));
    for (files) |rel| {
        const full = try fs_util.path.join(gpa, &.{ dir_path, rel });
        defer gpa.free(full);
        hashFileIfPresent(io, h, rel, full);
    }
}

/// Stores every regular file inside `dir_path` into CAS and records an ActionRecord.
pub fn storeDirAction(
    cas: *cas_mod.CacheStore,
    gpa: Allocator,
    io: Io,
    task_name: []const u8,
    action_key: *const [64]u8,
    dir_path: []const u8,
) !void {
    if (!fs_util.dirExists(io, dir_path)) return;
    const files = try fs_util.collectFilesSorted(gpa, io, dir_path, null);
    defer fs_util.freeStringList(gpa, files);

    var outs: std.ArrayList(cas_mod.ActionOutput) = .empty;
    defer outs.deinit(gpa);

    for (files) |rel| {
        const full = try fs_util.path.join(gpa, &.{ dir_path, rel });
        defer gpa.free(full);
        const put = try cas.putFile(full, .artifact);
        try outs.append(gpa, .{
            .rel_path = rel,
            .sha256 = put.sha256,
            .size = put.size,
        });
    }
    try cas.putAction(task_name, action_key, outs.items);
}

/// Restores a cached directory action into `dir_path` using hardlinks (falling back to copy).
/// Returns true on verified cache hit.
pub fn restoreDirAction(
    cas: *cas_mod.CacheStore,
    gpa: Allocator,
    io: Io,
    action_key: *const [64]u8,
    dir_path: []const u8,
) !bool {
    var act = (try cas.getAction(gpa, action_key)) orelse return false;
    defer act.deinit(gpa);

    try fs_util.deleteTreeIfExists(io, dir_path);
    try fs_util.createDirPath(io, dir_path);

    for (act.outputs) |out| {
        const blob_path = try cas.blobPathAlloc(gpa, &out.sha256);
        defer gpa.free(blob_path);
        const dest_path = try fs_util.resolvePath(gpa, dir_path, out.rel_path);
        defer gpa.free(dest_path);
        _ = try fs_util.hardLinkOrCopy(io, blob_path, dest_path);
    }
    return true;
}

/// Stores an explicit list of named output files into CAS under `action_key`.
pub fn storeFilesAction(
    cas: *cas_mod.CacheStore,
    gpa: Allocator,
    task_name: []const u8,
    action_key: *const [64]u8,
    entries: []const FileEntry,
) !void {
    var outs: std.ArrayList(cas_mod.ActionOutput) = .empty;
    defer outs.deinit(gpa);

    for (entries) |e| {
        const put = try cas.putFile(e.abs_path, .artifact);
        try outs.append(gpa, .{
            .rel_path = e.rel_path,
            .sha256 = put.sha256,
            .size = put.size,
        });
    }
    try cas.putAction(task_name, action_key, outs.items);
}

/// Packs a compiled `.class` directory into a deterministic STORE `.jar`, stores it as a
/// single CAS artifact blob, records an ActionRecord, and returns a hardlinked `.jar` view
/// directly usable on `kotlinc`/`javac`/`d8`/`r8` classpaths.
pub fn storeClassDirAsJar(
    cas: *cas_mod.CacheStore,
    gpa: Allocator,
    io: Io,
    task_name: []const u8,
    action_key: *const [64]u8,
    class_dir: []const u8,
    tmp_jar_path: []const u8,
) !?CachedJarHit {
    if (!fs_util.dirExists(io, class_dir)) return null;
    try jar_writer.writeDeterministicJar(gpa, io, .{
        .input_dirs = &.{class_dir},
        .output_jar_path = tmp_jar_path,
    });
    defer fs_util.deleteFileIfExists(io, tmp_jar_path) catch {};

    const put = try cas.putFile(tmp_jar_path, .artifact);
    try cas.putAction(task_name, action_key, &.{.{
        .rel_path = "classes.jar",
        .sha256 = put.sha256,
        .size = put.size,
    }});

    const view = try cas.ensureJarView(gpa, &put.sha256);
    return .{
        .jar_path = view,
        .sha256 = put.sha256,
    };
}

/// Looks up a cached single-JAR action and returns a hardlinked `.jar` view path + sha256.
pub fn restoreCachedJar(
    cas: *cas_mod.CacheStore,
    gpa: Allocator,
    action_key: *const [64]u8,
) !?CachedJarHit {
    var act = (try cas.getAction(gpa, action_key)) orelse return null;
    defer act.deinit(gpa);

    if (act.outputs.len != 1) return null;
    const out = act.outputs[0];
    const view = try cas.ensureJarView(gpa, &out.sha256);
    return .{
        .jar_path = view,
        .sha256 = out.sha256,
    };
}

test "task_cache round-trips directory actions, class-dir JARs, and filtered tree hashing" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const cas_dir = try fs_util.path.join(gpa, &.{ base, "cas" });
    defer gpa.free(cas_dir);
    var cas = try cas_mod.CacheStore.init(gpa, io, cas_dir, null);
    defer cas.deinit();

    // 1. Filtered directory tree hash ignores skipped dirs and detects edits
    const src_dir = try fs_util.path.join(gpa, &.{ base, "src" });
    defer gpa.free(src_dir);
    const js_file = try fs_util.path.join(gpa, &.{ src_dir, "App.tsx" });
    defer gpa.free(js_file);
    const ignored_file = try fs_util.path.join(gpa, &.{ src_dir, "node_modules", "x.js" });
    defer gpa.free(ignored_file);

    try fs_util.writeFileAtomic(gpa, io, js_file, "export const x = 1;\n");
    try fs_util.writeFileAtomic(gpa, io, ignored_file, "ignored1\n");

    var h1 = hash.Hasher.init();
    try hashDirTreeFiltered(gpa, io, &h1, "src", src_dir, null, &.{}, &.{"node_modules"});
    const k1 = h1.finalHex();

    // Mutating ignored dir must NOT change key
    try fs_util.writeFileAtomic(gpa, io, ignored_file, "ignored2\n");
    var h2 = hash.Hasher.init();
    try hashDirTreeFiltered(gpa, io, &h2, "src", src_dir, null, &.{}, &.{"node_modules"});
    const k2 = h2.finalHex();
    try testing.expectEqualStrings(&k1, &k2);

    // Mutating tracked file MUST change key
    try fs_util.writeFileAtomic(gpa, io, js_file, "export const x = 2;\n");
    var h3 = hash.Hasher.init();
    try hashDirTreeFiltered(gpa, io, &h3, "src", src_dir, null, &.{}, &.{"node_modules"});
    const k3 = h3.finalHex();
    try testing.expect(!std.mem.eql(u8, &k1, &k3));

    // 2. Directory action store + restore
    const out_dir = try fs_util.path.join(gpa, &.{ base, "out" });
    defer gpa.free(out_dir);
    const f1 = try fs_util.path.join(gpa, &.{ out_dir, "arm64-v8a", "libfoo.so" });
    defer gpa.free(f1);
    try fs_util.writeFileAtomic(gpa, io, f1, "ELF-BINARY");

    try storeDirAction(&cas, gpa, io, ":app:ndkCmake", &k1, out_dir);
    const restored_dir = try fs_util.path.join(gpa, &.{ base, "restored" });
    defer gpa.free(restored_dir);
    try testing.expect(try restoreDirAction(&cas, gpa, io, &k1, restored_dir));
    try testing.expect(!(try restoreDirAction(&cas, gpa, io, &k3, restored_dir)));

    const restored_f1 = try fs_util.path.join(gpa, &.{ restored_dir, "arm64-v8a", "libfoo.so" });
    defer gpa.free(restored_f1);
    const content = try fs_util.readFileAlloc(gpa, io, restored_f1, 1024);
    defer gpa.free(content);
    try testing.expectEqualStrings("ELF-BINARY", content);

    // 3. Class dir -> cached JAR view round-trip
    const cls_dir = try fs_util.path.join(gpa, &.{ base, "cls" });
    defer gpa.free(cls_dir);
    const cls_file = try fs_util.path.join(gpa, &.{ cls_dir, "com", "ex", "A.class" });
    defer gpa.free(cls_file);
    try fs_util.writeFileAtomic(gpa, io, cls_file, "CAFEBABE");
    const tmp_jar = try fs_util.path.join(gpa, &.{ base, "tmp.jar" });
    defer gpa.free(tmp_jar);

    var hit1 = (try storeClassDirAsJar(&cas, gpa, io, ":mod:compile", &k2, cls_dir, tmp_jar)).?;
    defer hit1.deinit(gpa);
    try testing.expect(fs_util.fileExists(io, hit1.jar_path));

    var hit2 = (try restoreCachedJar(&cas, gpa, &k2)).?;
    defer hit2.deinit(gpa);
    try testing.expectEqualStrings(&hit1.sha256, &hit2.sha256);
    try testing.expect(fs_util.fileExists(io, hit2.jar_path));
}
