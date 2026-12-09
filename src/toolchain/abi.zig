//! A jar's public face: what code compiled against it can see. Compile tasks key on this, so
//! editing a method body does not recompile the modules that depend on it.
//! ponytail: a Kotlin class with an `inline` member counts whole, and a new private Kotlin
//! declaration changes the metadata. Both only cost an extra recompile.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const fs_util = @import("../fs_util.zig");
const Class = @import("../android/hilt.zig").Class;

const acc_private = 0x0002;
const acc_synthetic = 0x1000;

const Entry = struct {
    name: []const u8,
    data: []const u8,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

pub fn hashJar(gpa: Allocator, io: Io, jar_path: []const u8) ![64]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var file = try fs_util.openFile(io, jar_path, .{});
    defer file.close(io);
    var read_buf: [32 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var iter = try std.zip.Iterator.init(&reader);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var entries: std.ArrayList(Entry) = .empty;
    while (try iter.next()) |zip_entry| {
        const name = try zip_entry.getFilename(&reader, &name_buf, .{ .allow_backslashes = true });
        // `.kotlin_module` says where the top-level declarations live.
        if (!std.mem.endsWith(u8, name, ".class") and !std.mem.endsWith(u8, name, ".kotlin_module")) continue;
        const path = try a.dupe(u8, name);
        var bytes: Io.Writer.Allocating = .init(a);
        try zip_entry.extractTo(&reader, &bytes.writer);
        try entries.append(a, .{ .name = path, .data = bytes.written() });
    }
    std.mem.sort(Entry, entries.items, {}, Entry.lessThan);
    return hashEntries(a, entries.items);
}

fn hashEntries(a: Allocator, entries: []const Entry) !([64]u8) {
    // Callers copy the bodies of Kotlin `inline` functions, and the classes those create.
    var copied: std.StringHashMap(void) = .init(a);
    for (entries) |e| {
        if (!std.mem.endsWith(u8, e.name, ".class")) continue;
        const class = Class.parse(a, e.data) catch continue;
        if (declaresInline(a, class) catch true) try copied.put(e.name[0 .. e.name.len - ".class".len], {});
    }

    var h = Sha256.init(.{});
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.name, ".class") and !isUnder(&copied, e.name[0 .. e.name.len - ".class".len])) {
            if (Class.parse(a, e.data)) |class| {
                var surface = h;
                if (hashSurface(&surface, class)) {
                    h = surface;
                    continue;
                } else |_| {}
            } else |_| {}
        }
        put(&h, e.name);
        put(&h, e.data);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// `stem`, or a class it is nested in, is in `set`.
fn isUnder(set: *const std.StringHashMap(void), stem: []const u8) bool {
    if (set.contains(stem)) return true;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, stem, i, '$')) |at| : (i = at + 1) {
        if (set.contains(stem[0..at])) return true;
    }
    return false;
}

fn read16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .big);
}

fn put(h: *Sha256, bytes: []const u8) void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(bytes.len), .big);
    h.update(&len);
    h.update(bytes);
}

/// A constant by value, since a body edit renumbers the pool.
fn constant(h: *Sha256, class: Class, index: u16) !void {
    if (index == 0) return put(h, "");
    const b = class.bytes;
    const off = class.cp[index];
    h.update(b[off..][0..1]);
    switch (b[off]) {
        1 => put(h, class.utf8(index)),
        3, 4 => put(h, b[off + 1 ..][0..4]),
        5, 6 => put(h, b[off + 1 ..][0..8]),
        7, 8, 16 => put(h, class.className(index)),
        else => return error.UnexpectedConstant,
    }
}

fn elementValue(h: *Sha256, class: Class, off: *usize) !void {
    const b = class.bytes;
    const tag = b[off.*];
    h.update(b[off.*..][0..1]);
    off.* += 1;
    switch (tag) {
        'e' => {
            try constant(h, class, read16(b, off.*));
            try constant(h, class, read16(b, off.* + 2));
            off.* += 4;
        },
        '@' => try annotation(h, class, off),
        '[' => {
            const n = read16(b, off.*);
            off.* += 2;
            for (0..n) |_| try elementValue(h, class, off);
        },
        else => {
            try constant(h, class, read16(b, off.*));
            off.* += 2;
        },
    }
}

fn annotation(h: *Sha256, class: Class, off: *usize) anyerror!void {
    try constant(h, class, read16(class.bytes, off.*));
    const pairs = read16(class.bytes, off.* + 2);
    off.* += 4;
    for (0..pairs) |_| {
        try constant(h, class, read16(class.bytes, off.*));
        off.* += 2;
        try elementValue(h, class, off);
    }
}

fn annotations(h: *Sha256, class: Class, off: *usize) !void {
    const n = read16(class.bytes, off.*);
    off.* += 2;
    for (0..n) |_| try annotation(h, class, off);
}

fn attributes(h: *Sha256, class: Class, start: usize) !void {
    const b = class.bytes;
    var at = start + 2;
    for (0..read16(b, start)) |_| {
        const name = class.utf8(read16(b, at));
        var off = at + 6;
        at = off + std.mem.readInt(u32, b[at + 2 ..][0..4], .big);
        // Rare, and their layout is long: keep the whole class.
        if (std.mem.eql(u8, name, "Record") or std.mem.endsWith(u8, name, "TypeAnnotations")) return error.WholeClass;
        if (std.mem.eql(u8, name, "Signature") or std.mem.eql(u8, name, "ConstantValue")) {
            put(h, name);
            try constant(h, class, read16(b, off));
        } else if (std.mem.eql(u8, name, "Exceptions") or std.mem.eql(u8, name, "PermittedSubclasses")) {
            put(h, name);
            for (0..read16(b, off)) |i| try constant(h, class, read16(b, off + 2 + i * 2));
        } else if (std.mem.eql(u8, name, "RuntimeVisibleAnnotations") or std.mem.eql(u8, name, "RuntimeInvisibleAnnotations")) {
            put(h, name);
            try annotations(h, class, &off);
        } else if (std.mem.eql(u8, name, "RuntimeVisibleParameterAnnotations") or std.mem.eql(u8, name, "RuntimeInvisibleParameterAnnotations")) {
            put(h, name);
            const params = b[off];
            off += 1;
            for (0..params) |_| try annotations(h, class, &off);
        } else if (std.mem.eql(u8, name, "AnnotationDefault")) {
            put(h, name);
            try elementValue(h, class, &off);
        } else if (std.mem.eql(u8, name, "MethodParameters")) {
            put(h, name);
            for (0..b[off]) |i| {
                try constant(h, class, read16(b, off + 1 + i * 4));
                h.update(b[off + 3 + i * 4 ..][0..2]);
            }
        } else if (std.mem.eql(u8, name, "Deprecated")) put(h, name);
    }
}

/// The `attributes_count` of the class itself.
fn classAttributes(class: Class) usize {
    const methods = class.methods();
    var off = methods + 2;
    for (0..read16(class.bytes, methods)) |_| off = class.skipAttributes(off + 6);
    return off;
}

fn hashSurface(h: *Sha256, class: Class) !void {
    const b = class.bytes;
    const access = read16(b, class.cp_end);
    const attrs = classAttributes(class);
    // Local, anonymous and synthetic classes cannot be named from outside.
    if (access & acc_synthetic != 0 or class.attribute(attrs, "EnclosingMethod") != null) return;
    const this = class.className(read16(b, class.cp_end + 2));
    h.update(b[class.cp_end..][0..2]);
    put(h, this);
    const super = read16(b, class.cp_end + 4);
    put(h, if (super == 0) "" else class.className(super));
    var off = class.cp_end + 6;
    const interfaces = read16(b, off);
    off += 2;
    for (0..interfaces) |_| {
        put(h, class.className(read16(b, off)));
        off += 2;
    }

    // Fields, then methods.
    for (0..2) |_| {
        const count = read16(b, off);
        off += 2;
        for (0..count) |_| {
            const flags = read16(b, off);
            const name = class.utf8(read16(b, off + 2));
            const table = off + 6;
            const hidden = flags & acc_private != 0 or std.mem.eql(u8, name, "<clinit>") or std.mem.startsWith(u8, name, "access$");
            if (!hidden) {
                h.update(b[off..][0..2]);
                put(h, name);
                put(h, class.utf8(read16(b, off + 4)));
                try attributes(h, class, table);
            }
            off = class.skipAttributes(table);
        }
    }

    try attributes(h, class, attrs);
    // Method bodies add entries for the nested classes they mention: only this class's own count.
    if (class.attribute(attrs, "InnerClasses")) |inner| {
        for (0..read16(b, inner + 6)) |i| {
            const e = inner + 8 + i * 8;
            const nested = class.className(read16(b, e));
            const outer = read16(b, e + 2);
            if (outer == 0 or read16(b, e + 4) == 0 or read16(b, e + 6) & acc_private != 0) continue;
            if (!std.mem.eql(u8, class.className(outer), this) and !std.mem.eql(u8, nested, this)) continue;
            put(h, nested);
            h.update(b[e + 6 ..][0..2]);
        }
    }
}

const Proto = struct {
    b: []const u8,
    off: usize = 0,

    fn varint(self: *Proto) !u64 {
        var out: u64 = 0;
        var shift: u6 = 0;
        while (self.off < self.b.len) {
            const byte = self.b[self.off];
            self.off += 1;
            out |= @as(u64, byte & 0x7f) << shift;
            if (byte < 0x80) return out;
            if (shift > 56) break;
            shift += 7;
        }
        return error.BadProto;
    }

    fn take(self: *Proto, len: u64) ![]const u8 {
        if (len > self.b.len - self.off) return error.BadProto;
        defer self.off += @intCast(len);
        return self.b[self.off..][0..@intCast(len)];
    }

    const Field = struct { number: u64, value: u64 = 0, bytes: []const u8 = "" };

    fn next(self: *Proto) !?Field {
        if (self.off >= self.b.len) return null;
        const key = try self.varint();
        var out: Field = .{ .number = key >> 3 };
        switch (key & 7) {
            0 => out.value = try self.varint(),
            1 => _ = try self.take(8),
            2 => out.bytes = try self.take(try self.varint()),
            5 => _ = try self.take(4),
            else => return error.BadProto,
        }
        return out;
    }
};

/// Whether `@kotlin.Metadata` lists an `inline` function or accessor. Field numbers are those of
/// Kotlin's `metadata.proto`.
fn declaresInline(a: Allocator, class: Class) !bool {
    const b = class.bytes;
    const table = class.attribute(classAttributes(class), "RuntimeVisibleAnnotations") orelse return false;
    var off = table + 8;
    for (0..read16(b, table + 6)) |_| {
        const is_metadata = std.mem.eql(u8, class.utf8(read16(b, off)), "Lkotlin/Metadata;");
        const pairs = read16(b, off + 2);
        off += 4;
        var kind: u32 = 1;
        var d1: std.ArrayList(u8) = .empty;
        for (0..pairs) |_| {
            const name = class.utf8(read16(b, off));
            off += 2;
            if (is_metadata and std.mem.eql(u8, name, "k")) kind = std.mem.readInt(u32, b[class.cp[read16(b, off + 1)] + 1 ..][0..4], .big);
            if (is_metadata and std.mem.eql(u8, name, "d1") and b[off] == '[') {
                // Strings in the constant pool's modified UTF-8, one char per byte of the message.
                var at = off + 3;
                for (0..read16(b, off + 1)) |_| {
                    const s = class.utf8(read16(b, at + 1));
                    var i: usize = 0;
                    while (i < s.len) : (i += 1) {
                        if (s[i] < 0x80) {
                            try d1.append(a, s[i]);
                        } else if (s[i] & 0xe0 == 0xc0 and i + 1 < s.len) {
                            try d1.append(a, @truncate((@as(u16, s[i] & 0x1f) << 6) | (s[i + 1] & 0x3f)));
                            i += 1;
                        } else return error.BadProto;
                    }
                    at += 3;
                }
            }
            var skip: Sha256 = .init(.{});
            try elementValue(&skip, class, &off);
        }
        if (!is_metadata) continue;
        // 1: class, 2: file facade, 5: part of a multi-file class. Others declare nothing.
        const functions: u64, const properties: u64 = switch (kind) {
            1 => .{ 9, 10 },
            2, 5 => .{ 3, 4 },
            else => return false,
        };
        // A leading zero marks the plain encoding; anything else is not read.
        if (d1.items.len == 0 or d1.items[0] != 0) return error.BadProto;
        var message: Proto = .{ .b = d1.items[1..] };
        _ = try message.take(try message.varint()); // the string table
        while (try message.next()) |field| {
            if (field.number != functions and field.number != properties) continue;
            var member: Proto = .{ .b = field.bytes };
            while (try member.next()) |f| {
                if (field.number == functions and f.number == 9 and f.value & (1 << 10) != 0) return true;
                if (field.number == properties and (f.number == 7 or f.number == 8) and f.value & (1 << 8) != 0) return true;
            }
        }
        return false;
    }
    return false;
}

test "a body edit keeps the ABI hash, a signature or constant edit changes it" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    const versions = [_][]const u8{
        "public class Api { public static final int N = 1; public String name() { return \"a\"; } }",
        // Another body, a new private method, a lambda, an anonymous class and a use of a nested class.
        "public class Api { public static final int N = 1; public String name() { Runnable r = () -> help(); " ++
            "Object o = new Object() {}; java.util.Map.Entry<String, String> e = null; return \"bb\" + 7L + o + e; } private void help() {} }",
        "public class Api { public static final int N = 2; public String name() { return \"a\"; } }",
        "public class Api { public static final int N = 1; public String name() { return \"a\"; } public int more() { return 0; } }",
        "public class Api { public static final int N = 1; @Deprecated public String name() { return \"a\"; } }",
    };
    var hashes: [versions.len][64]u8 = undefined;
    for (versions, &hashes, 0..) |source, *out, i| {
        const cwd = try std.fmt.allocPrint(a, "{s}/v{d}", .{ dir, i });
        try fs_util.writeFile(io, try std.fmt.allocPrint(a, "{s}/Api.java", .{cwd}), source);
        const javac = std.process.run(a, io, .{ .argv = &.{ "javac", "-d", ".", "Api.java" }, .cwd = .{ .path = cwd } }) catch return error.SkipZigTest;
        if (!javac.term.success()) return error.SkipZigTest;
        var entries: std.ArrayList(Entry) = .empty;
        for ([_][]const u8{ "Api$1.class", "Api.class" }) |name| {
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ cwd, name });
            const data = fs_util.readFileAlloc(a, io, path, 1 << 20) catch continue;
            try entries.append(a, .{ .name = name, .data = data });
        }
        out.* = try hashEntries(a, entries.items);
    }
    try testing.expectEqualStrings(&hashes[0], &hashes[1]);
    for (hashes[2..]) |other| try testing.expect(!std.mem.eql(u8, &hashes[0], &other));
}
