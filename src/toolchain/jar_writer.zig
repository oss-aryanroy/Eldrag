const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");

pub const Entry = struct {
    archive_path: []u8,
    data: []u8,
    crc32: u32,
    local_header_offset: u32 = 0,
};

pub const JarOptions = struct {
    main_class: ?[]const u8 = null,
    input_dirs: []const []const u8,
    output_jar_path: []const u8,
    write_manifest: bool = true,
};

fn writeU16(buf: *std.ArrayList(u8), gpa: Allocator, v: u16) !void {
    var le: [2]u8 = undefined;
    std.mem.writeInt(u16, &le, v, .little);
    try buf.appendSlice(gpa, &le);
}

fn writeU32(buf: *std.ArrayList(u8), gpa: Allocator, v: u32) !void {
    var le: [4]u8 = undefined;
    std.mem.writeInt(u32, &le, v, .little);
    try buf.appendSlice(gpa, &le);
}

/// Packages input directories into a byte-for-byte deterministic JAR (uncompressed ZIP STORE)
/// completely natively in Zig without spawning any `jar` JVM process.
pub fn writeDeterministicJar(gpa: Allocator, io: Io, opts: JarOptions) !void {
    var seen = std.StringHashMap(void).init(gpa);
    defer seen.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| {
            gpa.free(e.archive_path);
            gpa.free(e.data);
        }
        entries.deinit(gpa);
    }

    // Collect entries across all input directories (earlier directories win on collision)
    for (opts.input_dirs) |dir_path| {
        const rels = try fs_util.collectFilesSorted(gpa, io, dir_path, null);
        defer fs_util.freeStringList(gpa, rels);

        for (rels) |rel| {
            if (std.mem.eql(u8, rel, "META-INF/MANIFEST.MF")) continue;
            const is_service = std.mem.startsWith(u8, rel, "META-INF/services/");
            if (seen.contains(rel) and !is_service) continue;

            const abs = try fs_util.resolvePath(gpa, dir_path, rel);
            defer gpa.free(abs);
            const data = try fs_util.readFileAlloc(gpa, io, abs, 256 * 1024 * 1024);
            errdefer gpa.free(data);

            if (seen.contains(rel)) {
                for (entries.items) |*e| {
                    if (!std.mem.eql(u8, e.archive_path, rel)) continue;
                    const merged = try std.mem.concat(gpa, u8, &.{ e.data, "\n", data });
                    gpa.free(e.data);
                    gpa.free(data);
                    e.data = merged;
                    e.crc32 = std.hash.Crc32.hash(merged);
                    break;
                }
                continue;
            }

            const arc_path = try gpa.dupe(u8, rel);
            errdefer gpa.free(arc_path);

            try seen.put(arc_path, {});
            try entries.append(gpa, .{
                .archive_path = arc_path,
                .data = data,
                .crc32 = std.hash.Crc32.hash(data),
            });
        }
    }

    // Sort all non-manifest entries lexicographically for 100% deterministic output
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.order(u8, a.archive_path, b.archive_path) == .lt;
        }
    }.lessThan);

    if (opts.write_manifest) {
        // Build META-INF/MANIFEST.MF
        var manifest_buf: std.ArrayList(u8) = .empty;
        defer manifest_buf.deinit(gpa);
        try manifest_buf.appendSlice(gpa, "Manifest-Version: 1.0\r\nCreated-By: Eldrag\r\n");
        if (opts.main_class) |mc| {
            try manifest_buf.appendSlice(gpa, "Main-Class: ");
            try manifest_buf.appendSlice(gpa, mc);
            try manifest_buf.appendSlice(gpa, "\r\n");
        }
        const manifest_data = try manifest_buf.toOwnedSlice(gpa);
        const manifest_path = try gpa.dupe(u8, "META-INF/MANIFEST.MF");

        // Prepend manifest at index 0
        try entries.insert(gpa, 0, .{
            .archive_path = manifest_path,
            .data = manifest_data,
            .crc32 = std.hash.Crc32.hash(manifest_data),
        });
    }

    try writeEntries(gpa, io, entries.items, opts.output_jar_path);
}

/// An uncompressed zip of `entries`, in the order given.
pub fn writeEntries(gpa: Allocator, io: Io, entries: []Entry, output_path: []const u8) !void {
    // Normalized DOS epoch timestamp (1980-01-01 00:00:00) for reproducible JARs
    const dos_time: u16 = 0;
    const dos_date: u16 = 0x0021;
    const utf8_flag: u16 = 0x0800;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    // 1. Local File Headers + payloads
    for (entries) |*e| {
        e.local_header_offset = @intCast(out.items.len);
        const name_len: u16 = @intCast(e.archive_path.len);
        const size32: u32 = @intCast(e.data.len);

        try writeU32(&out, gpa, 0x04034b50); // Local file header signature
        try writeU16(&out, gpa, 20); // Version needed (2.0)
        try writeU16(&out, gpa, utf8_flag);
        try writeU16(&out, gpa, 0); // Compression method: STORE
        try writeU16(&out, gpa, dos_time);
        try writeU16(&out, gpa, dos_date);
        try writeU32(&out, gpa, e.crc32);
        try writeU32(&out, gpa, size32);
        try writeU32(&out, gpa, size32);
        try writeU16(&out, gpa, name_len);
        try writeU16(&out, gpa, 0); // Extra field len
        try out.appendSlice(gpa, e.archive_path);
        try out.appendSlice(gpa, e.data);
    }

    // 2. Central Directory
    const cd_offset: u32 = @intCast(out.items.len);
    for (entries) |e| {
        const name_len: u16 = @intCast(e.archive_path.len);
        const size32: u32 = @intCast(e.data.len);

        try writeU32(&out, gpa, 0x02014b50); // Central directory file header signature
        try writeU16(&out, gpa, 0x0314); // Version made by (Unix, 2.0)
        try writeU16(&out, gpa, 20); // Version needed
        try writeU16(&out, gpa, utf8_flag);
        try writeU16(&out, gpa, 0); // STORE
        try writeU16(&out, gpa, dos_time);
        try writeU16(&out, gpa, dos_date);
        try writeU32(&out, gpa, e.crc32);
        try writeU32(&out, gpa, size32);
        try writeU32(&out, gpa, size32);
        try writeU16(&out, gpa, name_len);
        try writeU16(&out, gpa, 0); // Extra len
        try writeU16(&out, gpa, 0); // Comment len
        try writeU16(&out, gpa, 0); // Disk number start
        try writeU16(&out, gpa, 0); // Internal attrs
        try writeU32(&out, gpa, 0o100644 << 16); // External attrs (regular file 0644)
        try writeU32(&out, gpa, e.local_header_offset);
        try out.appendSlice(gpa, e.archive_path);
    }
    const cd_size: u32 = @intCast(out.items.len - cd_offset);

    // 3. End of Central Directory (EOCD)
    const entry_count: u16 = @intCast(entries.len);
    try writeU32(&out, gpa, 0x06054b50);
    try writeU16(&out, gpa, 0); // Disk number
    try writeU16(&out, gpa, 0); // CD start disk
    try writeU16(&out, gpa, entry_count);
    try writeU16(&out, gpa, entry_count);
    try writeU32(&out, gpa, cd_size);
    try writeU32(&out, gpa, cd_offset);
    try writeU16(&out, gpa, 0); // Comment len

    try fs_util.writeFileAtomic(gpa, io, output_path, out.items);
}

test "writeDeterministicJar produces reproducible JDK-valid JAR archives" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const cls_dir = try fs_util.path.join(gpa, &.{ base, "classes" });
    defer gpa.free(cls_dir);
    const res_dir = try fs_util.path.join(gpa, &.{ base, "resources" });
    defer gpa.free(res_dir);

    const f1 = try fs_util.path.join(gpa, &.{ cls_dir, "demo", "Hello.txt" });
    defer gpa.free(f1);
    const f2 = try fs_util.path.join(gpa, &.{ res_dir, "app.properties" });
    defer gpa.free(f2);
    try fs_util.writeFileAtomic(gpa, io, f1, "hello-class-bytes");
    try fs_util.writeFileAtomic(gpa, io, f2, "name=eldrag\n");

    const jar1 = try fs_util.path.join(gpa, &.{ base, "out1.jar" });
    defer gpa.free(jar1);
    const jar2 = try fs_util.path.join(gpa, &.{ base, "out2.jar" });
    defer gpa.free(jar2);

    try writeDeterministicJar(gpa, io, .{
        .main_class = "demo.Main",
        .input_dirs = &.{ cls_dir, res_dir },
        .output_jar_path = jar1,
    });
    try writeDeterministicJar(gpa, io, .{
        .main_class = "demo.Main",
        .input_dirs = &.{ cls_dir, res_dir },
        .output_jar_path = jar2,
    });

    const b1 = try fs_util.readFileAlloc(gpa, io, jar1, 1024 * 1024);
    defer gpa.free(b1);
    const b2 = try fs_util.readFileAlloc(gpa, io, jar2, 1024 * 1024);
    defer gpa.free(b2);
    try testing.expectEqualSlices(u8, b1, b2);

    // Verify with real JDK `jar tf` if available
    if (fs_util.fileExists(io, "/usr/bin/jar")) {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ "/usr/bin/jar", "tf", jar1 },
        });
        defer {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        }
        try testing.expect(res.term.success());
        try testing.expect(std.mem.indexOf(u8, res.stdout, "META-INF/MANIFEST.MF") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "demo/Hello.txt") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "app.properties") != null);
    }
}
