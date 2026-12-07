const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");

pub const ExtractedAar = struct {
    gpa: Allocator,
    name: []u8,
    extract_dir: []u8,
    package_name: ?[]u8 = null,
    classes_jars: [][]u8 = &.{},
    res_dir: ?[]u8 = null,
    assets_dir: ?[]u8 = null,
    manifest_path: ?[]u8 = null,
    r_txt_path: ?[]u8 = null,
    jni_dir: ?[]u8 = null,
    prefab_dir: ?[]u8 = null,
    proguard_path: ?[]u8 = null,

    pub fn deinit(self: *ExtractedAar) void {
        self.gpa.free(self.name);
        self.gpa.free(self.extract_dir);
        if (self.package_name) |p| self.gpa.free(p);
        fs_util.freeStringList(self.gpa, self.classes_jars);
        if (self.res_dir) |p| self.gpa.free(p);
        if (self.assets_dir) |p| self.gpa.free(p);
        if (self.manifest_path) |p| self.gpa.free(p);
        if (self.r_txt_path) |p| self.gpa.free(p);
        if (self.jni_dir) |p| self.gpa.free(p);
        if (self.prefab_dir) |p| self.gpa.free(p);
        if (self.proguard_path) |p| self.gpa.free(p);
    }
};

pub const AarInput = struct {
    name: []const u8,
    aar_path: []const u8,
    /// Content hash of the `.aar`; enables reuse when a `cache_root` is given.
    sha256: ?[64]u8 = null,
};

fn unzipInto(io: Io, aar_path: []const u8, dest_dir: []const u8) !void {
    try fs_util.createDirPath(io, dest_dir);
    var dest = try fs_util.openDir(io, dest_dir, .{ .iterate = true });
    defer dest.close(io);

    var file = try fs_util.openFile(io, aar_path, .{});
    defer file.close(io);
    var read_buf: [16384]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    try std.zip.extract(dest, &reader, .{ .allow_backslashes = true });
}

/// Unzips once per content hash. Extracts to a sibling temp dir and renames, so an
/// interrupted or concurrent build never sees a half-written tree.
fn unzipOnce(gpa: Allocator, io: Io, aar_path: []const u8, dest_dir: []const u8) !void {
    const marker = try fs_util.path.join(gpa, &.{ dest_dir, ".eldrag-ok" });
    defer gpa.free(marker);
    if (fs_util.fileExists(io, marker)) return;

    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp-{d}", .{ dest_dir, std.Thread.getCurrentId() });
    defer gpa.free(tmp);
    try fs_util.deleteTreeIfExists(io, tmp);
    defer fs_util.deleteTreeIfExists(io, tmp) catch {};

    try unzipInto(io, aar_path, tmp);
    const tmp_marker = try fs_util.path.join(gpa, &.{ tmp, ".eldrag-ok" });
    defer gpa.free(tmp_marker);
    try fs_util.writeFile(io, tmp_marker, "");

    Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), dest_dir, io) catch |err| {
        // Lost the race to another worker or process: its tree is complete.
        if (!fs_util.fileExists(io, marker)) return err;
    };
}

pub fn extractAar(
    gpa: Allocator,
    io: Io,
    aar_path: []const u8,
    dest_dir: []const u8,
    name: []const u8,
    reuse: bool,
) !ExtractedAar {
    if (reuse) try unzipOnce(gpa, io, aar_path, dest_dir) else try unzipInto(io, aar_path, dest_dir);

    var out: ExtractedAar = .{
        .gpa = gpa,
        .name = try gpa.dupe(u8, name),
        .extract_dir = try gpa.dupe(u8, dest_dir),
    };
    errdefer out.deinit();

    // Classes jars: classes.jar + libs/*.jar
    var jars: std.ArrayList([]u8) = .empty;
    errdefer {
        for (jars.items) |j| gpa.free(j);
        jars.deinit(gpa);
    }
    const main_cls_jar = try fs_util.path.join(gpa, &.{ dest_dir, "classes.jar" });
    if (fs_util.fileExists(io, main_cls_jar)) {
        try jars.append(gpa, main_cls_jar);
    } else {
        gpa.free(main_cls_jar);
    }

    const libs_dir = try fs_util.path.join(gpa, &.{ dest_dir, "libs" });
    defer gpa.free(libs_dir);
    if (fs_util.dirExists(io, libs_dir)) {
        const sub_jars = try fs_util.collectFilesSorted(gpa, io, libs_dir, ".jar");
        defer fs_util.freeStringList(gpa, sub_jars);
        for (sub_jars) |rel| {
            try jars.append(gpa, try fs_util.path.join(gpa, &.{ libs_dir, rel }));
        }
    }
    out.classes_jars = try jars.toOwnedSlice(gpa);

    // AndroidManifest.xml + package attribute
    const mf = try fs_util.path.join(gpa, &.{ dest_dir, "AndroidManifest.xml" });
    if (fs_util.fileExists(io, mf)) {
        out.manifest_path = mf;
        if (fs_util.readFileAlloc(gpa, io, mf, 2 * 1024 * 1024) catch null) |xml| {
            defer gpa.free(xml);
            if (parseManifestPackage(xml)) |pkg| {
                out.package_name = try gpa.dupe(u8, pkg);
            }
        }
    } else {
        gpa.free(mf);
    }

    // res/, assets/, R.txt, jni/, prefab/
    const res_p = try fs_util.path.join(gpa, &.{ dest_dir, "res" });
    if (dirHasAnyFile(gpa, io, res_p)) {
        out.res_dir = res_p;
    } else {
        gpa.free(res_p);
    }

    const assets_p = try fs_util.path.join(gpa, &.{ dest_dir, "assets" });
    if (dirHasAnyFile(gpa, io, assets_p)) {
        out.assets_dir = assets_p;
    } else {
        gpa.free(assets_p);
    }

    const r_p = try fs_util.path.join(gpa, &.{ dest_dir, "R.txt" });
    if (fs_util.fileExists(io, r_p)) {
        out.r_txt_path = r_p;
    } else {
        gpa.free(r_p);
    }

    const jni_p = try fs_util.path.join(gpa, &.{ dest_dir, "jni" });
    if (dirHasAnyFile(gpa, io, jni_p)) {
        out.jni_dir = jni_p;
    } else {
        gpa.free(jni_p);
    }

    const prefab_p = try fs_util.path.join(gpa, &.{ dest_dir, "prefab" });
    if (fs_util.dirExists(io, prefab_p)) {
        out.prefab_dir = prefab_p;
    } else {
        gpa.free(prefab_p);
    }

    const pg_p = try fs_util.path.join(gpa, &.{ dest_dir, "proguard.txt" });
    if (fs_util.fileExists(io, pg_p)) {
        out.proguard_path = pg_p;
    } else {
        gpa.free(pg_p);
    }

    return out;
}

pub fn extractAarsParallel(
    gpa: Allocator,
    io: Io,
    inputs: []const AarInput,
    dest_root: []const u8,
    max_jobs: usize,
    // ponytail: trees under cache_root are outside the CAS size limit and LRU; only
    // `cache clean` removes them. Index them if disk growth becomes a problem.
    cache_root: ?[]const u8,
) ![]ExtractedAar {
    if (inputs.len == 0) return try gpa.alloc(ExtractedAar, 0);

    try fs_util.createDirPath(io, dest_root);
    const results = try gpa.alloc(?ExtractedAar, inputs.len);
    const errors = try gpa.alloc(?anyerror, inputs.len);
    @memset(results, null);
    @memset(errors, null);
    defer gpa.free(errors);
    defer {
        for (results) |*r| {
            if (r.*) |*ex| ex.deinit();
        }
        gpa.free(results);
    }

    var next_idx = std.atomic.Value(usize).init(0);
    const Ctx = struct {
        gpa: Allocator,
        io: Io,
        inputs: []const AarInput,
        dest_root: []const u8,
        cache_root: ?[]const u8,
        results: []?ExtractedAar,
        errors: []?anyerror,
        next_idx: *std.atomic.Value(usize),

        fn run(ctx: *@This()) void {
            while (true) {
                const idx = ctx.next_idx.fetchAdd(1, .monotonic);
                if (idx >= ctx.inputs.len) break;
                const inp = ctx.inputs[idx];

                const folder = sanitizeName(ctx.gpa, inp.name, idx) catch |err| {
                    ctx.errors[idx] = err;
                    continue;
                };
                defer ctx.gpa.free(folder);

                const reuse = ctx.cache_root != null and inp.sha256 != null;
                const dest_dir = (if (reuse)
                    fs_util.path.join(ctx.gpa, &.{ ctx.cache_root.?, &inp.sha256.? })
                else
                    fs_util.path.join(ctx.gpa, &.{ ctx.dest_root, folder })) catch |err| {
                    ctx.errors[idx] = err;
                    continue;
                };
                defer ctx.gpa.free(dest_dir);

                ctx.results[idx] = extractAar(ctx.gpa, ctx.io, inp.aar_path, dest_dir, inp.name, reuse) catch |err| {
                    ctx.errors[idx] = err;
                    continue;
                };
            }
        }
    };

    var ctx: Ctx = .{
        .gpa = gpa,
        .io = io,
        .inputs = inputs,
        .dest_root = dest_root,
        .cache_root = cache_root,
        .results = results,
        .errors = errors,
        .next_idx = &next_idx,
    };

    const cpu = std.Thread.getCpuCount() catch 4;
    const workers = @min(if (max_jobs > 0) max_jobs else cpu, inputs.len);
    if (workers <= 1) {
        ctx.run();
    } else {
        var threads = try gpa.alloc(std.Thread, workers);
        defer gpa.free(threads);
        var spawned: usize = 0;
        errdefer for (threads[0..spawned]) |t| t.join();
        while (spawned < workers) : (spawned += 1) {
            threads[spawned] = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
        }
        for (threads[0..spawned]) |t| t.join();
    }

    for (errors) |me| {
        if (me) |err| return err;
    }

    var out = try gpa.alloc(ExtractedAar, inputs.len);
    for (results, 0..) |*slot, i| {
        out[i] = slot.*.?;
        slot.* = null;
    }
    return out;
}

pub fn freeExtractedAars(gpa: Allocator, items: []ExtractedAar) void {
    for (items) |*item| item.deinit();
    gpa.free(items);
}

pub fn parseManifestPackage(xml: []const u8) ?[]const u8 {
    const m_pos = std.mem.indexOf(u8, xml, "<manifest") orelse return null;
    const end_tag = std.mem.indexOfScalarPos(u8, xml, m_pos, '>') orelse return null;
    const header = xml[m_pos..end_tag];

    for ([_][]const u8{ "package=\"", "package='" }) |needle| {
        if (std.mem.indexOf(u8, header, needle)) |idx| {
            const quote = needle[needle.len - 1];
            const start = idx + needle.len;
            const close = std.mem.indexOfScalarPos(u8, header, start, quote) orelse continue;
            return std.mem.trim(u8, header[start..close], " \t\r\n");
        }
    }
    return null;
}

pub fn dirHasAnyFile(gpa: Allocator, io: Io, dir_path: []const u8) bool {
    var d = fs_util.openDir(io, dir_path, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var walker = d.walk(gpa) catch return false;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind == .file) return true;
    }
    return false;
}

fn sanitizeName(gpa: Allocator, name: []const u8, idx: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const pfx = try std.fmt.allocPrint(gpa, "{d}_", .{idx});
    defer gpa.free(pfx);
    try out.appendSlice(gpa, pfx);
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') {
            try out.append(gpa, c);
        } else {
            try out.append(gpa, '_');
        }
    }
    return out.toOwnedSlice(gpa);
}

test "extractAarsParallel extracts AAR manifest, classes.jar, and res" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const jar_writer = @import("../toolchain/jar_writer.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const stage = try fs_util.path.join(gpa, &.{ base, "aar_src" });
    defer gpa.free(stage);
    const mf_p = try fs_util.path.join(gpa, &.{ stage, "AndroidManifest.xml" });
    defer gpa.free(mf_p);
    try fs_util.writeFileAtomic(gpa, io, mf_p, "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\" package=\"com.ex.widget\"/>");

    const res_p = try fs_util.path.join(gpa, &.{ stage, "res", "values", "strings.xml" });
    defer gpa.free(res_p);
    try fs_util.writeFileAtomic(gpa, io, res_p, "<resources><string name=\"w\">hi</string></resources>");

    const cls_p = try fs_util.path.join(gpa, &.{ stage, "classes.jar" });
    defer gpa.free(cls_p);
    try fs_util.writeFileAtomic(gpa, io, cls_p, "PK-dummy-jar");

    const aar_path = try fs_util.path.join(gpa, &.{ base, "widget.aar" });
    defer gpa.free(aar_path);
    try jar_writer.writeDeterministicJar(gpa, io, .{
        .input_dirs = &.{stage},
        .output_jar_path = aar_path,
    });

    const out_dir = try fs_util.path.join(gpa, &.{ base, "extracted" });
    defer gpa.free(out_dir);

    const items = try extractAarsParallel(gpa, io, &.{
        .{ .name = "com.ex:widget:1.0", .aar_path = aar_path },
    }, out_dir, 2, null);
    defer freeExtractedAars(gpa, items);

    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("com.ex.widget", items[0].package_name.?);
    try testing.expectEqual(@as(usize, 1), items[0].classes_jars.len);
    try testing.expect(items[0].res_dir != null);
    try testing.expect(items[0].manifest_path != null);

    // With a cache root, the second pass must not need the .aar at all.
    const cache_root = try fs_util.path.join(gpa, &.{ base, "aar-cache" });
    defer gpa.free(cache_root);
    const inputs = [_]AarInput{.{ .name = "w", .aar_path = aar_path, .sha256 = @splat('a') }};
    const first = try extractAarsParallel(gpa, io, &inputs, out_dir, 1, cache_root);
    defer freeExtractedAars(gpa, first);
    try fs_util.deleteFileIfExists(io, aar_path);
    const second = try extractAarsParallel(gpa, io, &inputs, out_dir, 1, cache_root);
    defer freeExtractedAars(gpa, second);
    try testing.expectEqualStrings("com.ex.widget", second[0].package_name.?);
    try testing.expectEqualStrings(first[0].extract_dir, second[0].extract_dir);
}
