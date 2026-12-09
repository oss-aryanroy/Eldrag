//! The `android.jar` unit tests run against, as AGP's mockable jar: nothing is `final`, and with
//! `returnDefaultValues` the methods that only threw "Stub!" return zero or null.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const jar_writer = @import("../toolchain/jar_writer.zig");
const Class = @import("hilt.zig").Class;

fn read16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .big);
}

fn clearFinal(bytes: []u8, at: usize) void {
    std.mem.writeInt(u16, bytes[at..][0..2], read16(bytes, at) & ~@as(u16, 0x0010), .big);
}

/// Where `throw new RuntimeException("Stub!")` begins in a method that ends with it.
fn stubStart(class: Class, code: []const u8) ?usize {
    // With `ldc` and with `ldc_w`.
    for ([_]usize{ 10, 11 }) |len| {
        if (code.len < len) continue;
        const tail = code[code.len - len ..];
        const ldc: u8 = if (len == 10) 0x12 else 0x13;
        if (tail[0] != 0xbb or tail[3] != 0x59 or tail[4] != ldc or tail[len - 4] != 0xb7 or tail[len - 1] != 0xbf) continue;
        if (std.mem.eql(u8, class.className(read16(tail, 1)), "java/lang/RuntimeException")) return code.len - len;
    }
    return null;
}

pub fn transform(a: Allocator, bytes: []const u8, return_defaults: bool) ![]u8 {
    const class = try Class.parse(a, bytes);
    var out: std.ArrayList(u8) = .empty;
    const methods = class.methods();
    try out.appendSlice(a, bytes[0 .. methods + 2]);
    clearFinal(out.items, class.cp_end);

    var off = methods + 2;
    for (0..read16(bytes, methods)) |_| {
        const header = out.items.len;
        try out.appendSlice(a, bytes[off..][0..8]);
        clearFinal(out.items, header);
        const desc = class.utf8(read16(bytes, off + 4));
        const attributes = read16(bytes, off + 6);
        off += 8;
        for (0..attributes) |_| {
            const attr = bytes[off..][0 .. 6 + std.mem.readInt(u32, bytes[off + 2 ..][0..4], .big)];
            off += attr.len;
            if (return_defaults and std.mem.eql(u8, class.utf8(read16(attr, 0)), "Code")) {
                // name, length, max_stack, max_locals, code_length, code
                const code = attr[14..][0..std.mem.readInt(u32, attr[10..14], .big)];
                if (stubStart(class, code)) |keep| {
                    const ret: []const u8 = switch (desc[std.mem.indexOfScalar(u8, desc, ')').? + 1]) {
                        'V' => &.{0xb1},
                        'Z', 'B', 'C', 'S', 'I' => &.{ 0x03, 0xac },
                        'J' => &.{ 0x09, 0xad },
                        'F' => &.{ 0x0b, 0xae },
                        'D' => &.{ 0x0e, 0xaf },
                        else => &.{ 0x01, 0xb0 },
                    };
                    const code_len: u32 = @intCast(keep + ret.len);
                    var head: [14]u8 = undefined;
                    @memcpy(head[0..2], attr[0..2]);
                    std.mem.writeInt(u32, head[2..6], 12 + code_len, .big);
                    std.mem.writeInt(u16, head[6..8], @max(read16(attr, 6), 2), .big);
                    @memcpy(head[8..10], attr[8..10]);
                    std.mem.writeInt(u32, head[10..14], code_len, .big);
                    try out.appendSlice(a, &head);
                    try out.appendSlice(a, code[0..keep]);
                    try out.appendSlice(a, ret);
                    // No handlers and no attributes: a straight line needs neither.
                    try out.appendSlice(a, &.{ 0, 0, 0, 0 });
                    continue;
                }
            }
            try out.appendSlice(a, attr);
        }
    }

    const tail = out.items.len;
    try out.appendSlice(a, bytes[off..]);
    // Nested classes keep their own modifiers in InnerClasses.
    if (class.attribute(off, "InnerClasses")) |inner| {
        for (0..read16(bytes, inner + 6)) |i| clearFinal(out.items, tail + (inner - off) + 8 + i * 8 + 6);
    }
    return out.items;
}

pub fn write(gpa: Allocator, io: Io, android_jar: []const u8, out_path: []const u8, return_defaults: bool) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var file = try fs_util.openFile(io, android_jar, .{});
    defer file.close(io);
    var read_buf: [32 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var iter = try std.zip.Iterator.init(&reader);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var entries: std.ArrayList(jar_writer.Entry) = .empty;
    while (try iter.next()) |entry| {
        const name = try entry.getFilename(&reader, &name_buf, .{ .allow_backslashes = true });
        if (!std.mem.endsWith(u8, name, ".class")) continue;
        const path = try a.dupe(u8, name);
        var bytes: Io.Writer.Allocating = .init(a);
        try entry.extractTo(&reader, &bytes.writer);
        const data = try transform(a, bytes.written(), return_defaults);
        try entries.append(a, .{ .archive_path = path, .data = data, .crc32 = std.hash.Crc32.hash(data) });
    }
    try jar_writer.writeEntries(gpa, io, entries.items, out_path);
}

test "a mockable class returns defaults and is not final" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    const stub =
        \\public final class Stub {
        \\    public Stub(String s) { throw new RuntimeException("Stub!"); }
        \\    public final int count(long a, double b) { throw new RuntimeException("Stub!"); }
        \\    public static String name() { throw new RuntimeException("Stub!"); }
        \\    public static final class Inner {}
        \\}
        \\
    ;
    const main =
        \\import java.lang.reflect.Modifier;
        \\public class Main {
        \\    public static void main(String[] args) {
        \\        Stub s = new Stub("x");
        \\        System.out.println(s.count(1, 2) + " " + Stub.name() + " "
        \\            + Modifier.isFinal(Stub.class.getModifiers()) + " " + Modifier.isFinal(Stub.Inner.class.getModifiers()));
        \\    }
        \\}
        \\
    ;
    try fs_util.writeFile(io, try std.fmt.allocPrint(a, "{s}/Stub.java", .{dir}), stub);
    try fs_util.writeFile(io, try std.fmt.allocPrint(a, "{s}/Main.java", .{dir}), main);
    const javac = std.process.run(a, io, .{ .argv = &.{ "javac", "-d", ".", "Stub.java", "Main.java" }, .cwd = .{ .path = dir } }) catch return error.SkipZigTest;
    if (!javac.term.success()) return error.SkipZigTest;
    for ([_][]const u8{ "Stub.class", "Stub$Inner.class" }) |name| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
        const bytes = try fs_util.readFileAlloc(a, io, path, 1 << 20);
        try fs_util.writeFile(io, path, try transform(a, bytes, true));
    }
    const run = try std.process.run(a, io, .{ .argv = &.{ "java", "-Xverify:all", "-cp", ".", "Main" }, .cwd = .{ .path = dir } });
    try testing.expectEqualStrings("0 null false false\n", run.stdout);
}
