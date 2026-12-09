//! What the Hilt Gradle plugin does to bytecode: a class annotated `@AndroidEntryPoint` or
//! `@HiltAndroidApp` extends the generated `Hilt_` class instead of the one its source names.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");

const receiver_desc = "(Landroid/content/Context;Landroid/content/Intent;)V";
/// `aload_0 aload_1 aload_2 invokespecial #n nop nop`: eight bytes, so switch padding stays aligned.
const call_len = 8;

fn read16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .big);
}

fn read32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .big);
}

pub const Class = struct {
    bytes: []const u8,
    /// Offset of each constant's tag byte; 0 for the unused slots.
    cp: []const usize,
    cp_end: usize,

    pub fn parse(a: Allocator, bytes: []const u8) !Class {
        if (bytes.len < 10 or read32(bytes, 0) != 0xCAFEBABE) return error.NotAClassFile;
        const cp = try a.alloc(usize, read16(bytes, 8));
        @memset(cp, 0);
        var off: usize = 10;
        var i: usize = 1;
        while (i < cp.len) : (i += 1) {
            cp[i] = off;
            switch (bytes[off]) {
                1 => off += 3 + @as(usize, read16(bytes, off + 1)),
                3, 4, 9, 10, 11, 12, 17, 18 => off += 5,
                5, 6 => {
                    off += 9;
                    i += 1;
                },
                7, 8, 16, 19, 20 => off += 3,
                15 => off += 4,
                else => return error.NotAClassFile,
            }
        }
        return .{ .bytes = bytes, .cp = cp, .cp_end = off };
    }

    pub fn utf8(self: Class, index: u16) []const u8 {
        const off = self.cp[index];
        return self.bytes[off + 3 ..][0..read16(self.bytes, off + 1)];
    }

    pub fn className(self: Class, index: u16) []const u8 {
        return self.utf8(read16(self.bytes, self.cp[index] + 1));
    }

    fn thisName(self: Class) []const u8 {
        return self.className(read16(self.bytes, self.cp_end + 2));
    }

    fn superIndex(self: Class) u16 {
        return read16(self.bytes, self.cp_end + 4);
    }

    /// Offset of `methods_count`.
    pub fn methods(self: Class) usize {
        var off = self.cp_end + 8 + 2 * @as(usize, read16(self.bytes, self.cp_end + 6));
        off = self.skipMembers(off);
        return off;
    }

    fn skipMembers(self: Class, start: usize) usize {
        var off = start + 2;
        for (0..read16(self.bytes, start)) |_| off = self.skipAttributes(off + 6);
        return off;
    }

    pub fn skipAttributes(self: Class, start: usize) usize {
        var off = start + 2;
        for (0..read16(self.bytes, start)) |_| off += 6 + read32(self.bytes, off + 2);
        return off;
    }

    /// Offset of the `attribute_info` named `name` in the table starting at `start`.
    pub fn attribute(self: Class, start: usize, name: []const u8) ?usize {
        var off = start + 2;
        for (0..read16(self.bytes, start)) |_| {
            if (std.mem.eql(u8, self.utf8(read16(self.bytes, off)), name)) return off;
            off += 6 + read32(self.bytes, off + 2);
        }
        return null;
    }

    /// Offset of the method's `access_flags`.
    fn method(self: Class, name: []const u8, desc: []const u8) ?usize {
        const start = self.methods();
        var off = start + 2;
        for (0..read16(self.bytes, start)) |_| {
            if (std.mem.eql(u8, self.utf8(read16(self.bytes, off + 2)), name) and
                std.mem.eql(u8, self.utf8(read16(self.bytes, off + 4)), desc)) return off;
            off = self.skipAttributes(off + 6);
        }
        return null;
    }

    fn skipElementValue(self: Class, start: usize) usize {
        const off = start + 1;
        switch (self.bytes[start]) {
            'e' => return off + 4,
            '@' => return self.skipAnnotation(off),
            '[' => {
                var next = off + 2;
                for (0..read16(self.bytes, off)) |_| next = self.skipElementValue(next);
                return next;
            },
            else => return off + 2,
        }
    }

    fn skipAnnotation(self: Class, start: usize) usize {
        var off = start + 4;
        for (0..read16(self.bytes, start + 2)) |_| off = self.skipElementValue(off + 2);
        return off;
    }

    /// Annotated, and without a `value` naming the base class (then the source already extends `Hilt_`).
    fn isEntryPoint(self: Class) bool {
        const class_attributes = self.skipMembers(self.methods());
        for ([_][]const u8{ "RuntimeInvisibleAnnotations", "RuntimeVisibleAnnotations" }) |name| {
            const at = self.attribute(class_attributes, name) orelse continue;
            var off = at + 8;
            for (0..read16(self.bytes, at + 6)) |_| {
                const kind = self.utf8(read16(self.bytes, off));
                if (std.mem.eql(u8, kind, "Ldagger/hilt/android/AndroidEntryPoint;") or
                    std.mem.eql(u8, kind, "Ldagger/hilt/android/HiltAndroidApp;")) return true;
                off = self.skipAnnotation(off);
            }
        }
        return false;
    }

    fn callsOnSuper(self: Class, super_index: u16, name: []const u8) bool {
        for (self.cp) |off| {
            if (off == 0 or self.bytes[off] != 10 or read16(self.bytes, off + 1) != super_index) continue;
            const name_and_type = self.cp[read16(self.bytes, off + 3)];
            if (std.mem.eql(u8, self.utf8(read16(self.bytes, name_and_type + 1)), name)) return true;
        }
        return false;
    }
};

/// `p/Outer$Inner` -> `p/Hilt_Outer_Inner`.
fn generatedName(a: Allocator, name: []const u8) ![]u8 {
    const slash = if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| i + 1 else 0;
    const out = try std.fmt.allocPrint(a, "{s}Hilt_{s}", .{ name[0..slash], name[slash..] });
    std.mem.replaceScalar(u8, out[slash..], '$', '_');
    return out;
}

/// The class that must exist for `bytes` to be rewritten, or null when there is nothing to do.
pub fn neededSuperclass(a: Allocator, bytes: []const u8) !?[]const u8 {
    const class = try Class.parse(a, bytes);
    if (!class.isEntryPoint()) return null;
    const wanted = try generatedName(a, class.thisName());
    if (std.mem.eql(u8, class.className(class.superIndex()), wanted)) return null;
    return wanted;
}

fn put16(a: Allocator, out: *std.ArrayList(u8), v: u16) !void {
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
}

fn put32(a: Allocator, out: *std.ArrayList(u8), v: u32) !void {
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
}

fn putUtf8(a: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(a, 1);
    try put16(a, out, @intCast(text.len));
    try out.appendSlice(a, text);
}

fn putRef(a: Allocator, out: *std.ArrayList(u8), tag: u8, first: u16, second: ?u16) !void {
    try out.append(a, tag);
    try put16(a, out, first);
    if (second) |s| try put16(a, out, s);
}

/// Rewrites an entry point to extend `generated`, whose own bytes are `generated_bytes`.
pub fn transform(a: Allocator, bytes: []const u8, generated: []const u8, generated_bytes: []const u8) ![]u8 {
    const class = try Class.parse(a, bytes);
    const old_super = class.superIndex();
    const base = try Class.parse(a, generated_bytes);

    // A receiver's source cannot call the abstract `onReceive` it replaces, so the call is added here.
    var receive: ?usize = null;
    if (base.method("onReceive", receiver_desc) != null and !class.callsOnSuper(old_super, "onReceive")) {
        receive = class.method("onReceive", receiver_desc);
    }

    var count: u16 = @intCast(class.cp.len);
    var added: std.ArrayList(u8) = .empty;
    try putUtf8(a, &added, generated);
    const name_index = count;
    try putRef(a, &added, 7, name_index, null);
    const super_index = count + 1;
    count += 2;
    var call_index: u16 = 0;
    if (receive != null) {
        try putUtf8(a, &added, "onReceive");
        try putUtf8(a, &added, receiver_desc);
        try putRef(a, &added, 12, count, count + 1);
        try putRef(a, &added, 10, super_index, count + 2);
        call_index = count + 3;
        count += 4;
    }

    const head = try a.dupe(u8, bytes[0..class.cp_end]);
    std.mem.writeInt(u16, head[8..10], count, .big);
    // ponytail: every method reference on the old superclass moves, as `new OldSuper()` inside the
    // class would too; tell `super.x()` from `new` by decoding instructions if that ever happens.
    for (class.cp) |off| {
        if (off != 0 and head[off] == 10 and read16(head, off + 1) == old_super) {
            std.mem.writeInt(u16, head[off + 1 ..][0..2], super_index, .big);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, head);
    try out.appendSlice(a, added.items);
    const rest = out.items.len;
    if (receive) |at| {
        const code = class.attribute(at + 6, "Code") orelse return error.NotAClassFile;
        try out.appendSlice(a, bytes[class.cp_end..code]);
        try prependCall(a, &out, class, code, call_index);
        try out.appendSlice(a, bytes[code + 6 + read32(bytes, code + 2) ..]);
    } else {
        try out.appendSlice(a, bytes[class.cp_end..]);
    }
    std.mem.writeInt(u16, out.items[rest + 4 ..][0..2], super_index, .big);
    return out.items;
}

/// Copies the `Code` attribute at `code` with a call to the superclass's `onReceive` in front.
fn prependCall(a: Allocator, out: *std.ArrayList(u8), class: Class, code: usize, call_index: u16) !void {
    const b = class.bytes;
    var body: std.ArrayList(u8) = .empty;
    try put16(a, &body, @max(read16(b, code + 6), 3));
    try put16(a, &body, read16(b, code + 8));
    const code_len = read32(b, code + 10);
    try put32(a, &body, code_len + call_len);
    try body.appendSlice(a, &.{ 0x2a, 0x2b, 0x2c, 0xb7 });
    try put16(a, &body, call_index);
    try body.appendSlice(a, &.{ 0, 0 });
    var off = code + 14;
    try body.appendSlice(a, b[off..][0..code_len]);
    off += code_len;

    const handlers = read16(b, off);
    try put16(a, &body, handlers);
    off += 2;
    for (0..handlers) |_| {
        for (0..3) |i| try put16(a, &body, read16(b, off + 2 * i) + call_len);
        try put16(a, &body, read16(b, off + 6));
        off += 8;
    }

    const attributes = read16(b, off);
    try put16(a, &body, attributes);
    off += 2;
    for (0..attributes) |_| {
        const name = class.utf8(read16(b, off));
        const len = read32(b, off + 2);
        const data = b[off + 6 ..][0..len];
        var patched: std.ArrayList(u8) = .empty;
        if (std.mem.eql(u8, name, "StackMapTable")) {
            try shiftStackMap(a, &patched, data);
        } else {
            try patched.appendSlice(a, data);
            const p = patched.items;
            if (std.mem.eql(u8, name, "LineNumberTable")) {
                var i: usize = 2;
                while (i < p.len) : (i += 4) std.mem.writeInt(u16, p[i..][0..2], read16(p, i) + call_len, .big);
            } else if (std.mem.startsWith(u8, name, "LocalVariable")) {
                var i: usize = 2;
                while (i < p.len) : (i += 10) {
                    // Parameters live from offset 0 and stay there, now for longer.
                    const field: usize = if (read16(p, i) == 0) i + 2 else i;
                    std.mem.writeInt(u16, p[field..][0..2], read16(p, field) + call_len, .big);
                }
            }
        }
        try put16(a, &body, read16(b, off));
        try put32(a, &body, @intCast(patched.items.len));
        try body.appendSlice(a, patched.items);
        off += 6 + len;
    }

    try put16(a, out, read16(b, code));
    try put32(a, out, @intCast(body.items.len));
    try out.appendSlice(a, body.items);
}

/// Frames are relative to one another, so only the first moves; `Uninitialized` types hold absolute offsets.
fn shiftStackMap(a: Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    const frames = read16(data, 0);
    try put16(a, out, frames);
    var off: usize = 2;
    for (0..frames) |i| {
        const kind = data[off];
        off += 1;
        const shift: u16 = if (i == 0) call_len else 0;
        var locals: usize = 0;
        var stack: usize = 0;
        if (kind < 128) {
            const delta = (kind & 63) + shift;
            const with_item = kind >= 64;
            if (delta < 64) {
                try out.append(a, @intCast(delta + @as(u16, if (with_item) 64 else 0)));
            } else {
                try out.append(a, if (with_item) 247 else 251);
                try put16(a, out, delta);
            }
            stack = @intFromBool(with_item);
        } else {
            try out.append(a, kind);
            try put16(a, out, read16(data, off) + shift);
            off += 2;
            if (kind == 247) stack = 1;
            if (kind >= 252 and kind <= 254) locals = kind - 251;
            if (kind == 255) {
                locals = read16(data, off);
                try put16(a, out, @intCast(locals));
                off += 2;
            }
        }
        off = try shiftTypes(a, out, data, off, locals);
        if (kind == 255) {
            stack = read16(data, off);
            try put16(a, out, @intCast(stack));
            off += 2;
        }
        off = try shiftTypes(a, out, data, off, stack);
    }
}

fn shiftTypes(a: Allocator, out: *std.ArrayList(u8), data: []const u8, start: usize, n: usize) !usize {
    var off = start;
    for (0..n) |_| {
        const tag = data[off];
        try out.append(a, tag);
        off += 1;
        if (tag == 7 or tag == 8) {
            try put16(a, out, read16(data, off) + @as(u16, if (tag == 8) call_len else 0));
            off += 2;
        }
    }
    return off;
}

/// Rewrites every entry point under `classes_dir`. Returns the missing `Hilt_` class, if one is.
pub fn transformDir(a: Allocator, gpa: Allocator, io: Io, classes_dir: []const u8) !?[]const u8 {
    if (!fs_util.dirExists(io, classes_dir)) return null;
    const files = try fs_util.collectFilesSorted(gpa, io, classes_dir, null);
    defer fs_util.freeStringList(gpa, files);
    for (files) |rel| {
        if (!std.mem.endsWith(u8, rel, ".class")) continue;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const s = arena.allocator();
        const path = try fs_util.path.join(s, &.{ classes_dir, rel });
        const bytes = try fs_util.readFileAlloc(s, io, path, 16 * 1024 * 1024);
        const wanted = (try neededSuperclass(s, bytes)) orelse continue;
        const base_path = try fs_util.path.join(s, &.{ classes_dir, try std.fmt.allocPrint(s, "{s}.class", .{wanted}) });
        const base = fs_util.readFileAlloc(s, io, base_path, 16 * 1024 * 1024) catch return try a.dupe(u8, wanted);
        try fs_util.writeFileAtomic(gpa, io, path, try transform(s, bytes, wanted, base));
    }
    return null;
}

test "entry points extend the generated class and receivers call it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);

    const sources = [_][2][]const u8{
        .{ "dagger/hilt/android/AndroidEntryPoint.java", "package dagger.hilt.android; public @interface AndroidEntryPoint {}" },
        .{ "android/content/Context.java", "package android.content; public class Context {}" },
        .{ "android/content/Intent.java", "package android.content; public class Intent {}" },
        .{ "android/content/BroadcastReceiver.java", "package android.content; public abstract class BroadcastReceiver { public abstract void onReceive(Context c, Intent i); }" },
        .{ "p/Base.java", "package p; public class Base { public String who() { return \"base\"; } }" },
        .{ "p/Hilt_Screen.java", "package p; public class Hilt_Screen extends Base { public String who() { return \"hilt+\" + super.who(); } }" },
        .{ "p/Screen.java", "package p; @dagger.hilt.android.AndroidEntryPoint public class Screen extends Base { public String who() { return super.who(); } }" },
        .{ "p/Hilt_Ping.java", "package p; public abstract class Hilt_Ping extends android.content.BroadcastReceiver { public static String log = \"\"; public void onReceive(android.content.Context c, android.content.Intent i) { log += \"inject,\"; } }" },
        // The loop and the `new` give the method stack map frames with offsets that must move.
        .{
            "p/Ping.java",
            \\package p;
            \\@dagger.hilt.android.AndroidEntryPoint
            \\public class Ping extends android.content.BroadcastReceiver {
            \\    public void onReceive(android.content.Context c, android.content.Intent i) {
            \\        for (int n = 0; n < 2; n++) Hilt_Ping.log += new StringBuilder(n > 0 ? "b" : "a").toString();
            \\    }
            \\}
        },
        .{ "p/Main.java", "package p; public class Main { public static void main(String[] x) { new Ping().onReceive(null, null); System.out.println(new Screen().who() + \" \" + Hilt_Ping.log); } }" },
    };
    var argv: std.ArrayList([]const u8) = .empty;
    const out_dir = try fs_util.path.join(a, &.{ base, "out" });
    try argv.appendSlice(a, &.{ "javac", "-g", "-d", out_dir });
    for (sources) |src| {
        const path = try fs_util.path.join(a, &.{ base, "src", src[0] });
        try fs_util.createDirPath(io, fs_util.path.dirname(path).?);
        try fs_util.writeFileAtomic(gpa, io, path, src[1]);
        try argv.append(a, path);
    }
    const compiled = std.process.run(a, io, .{ .argv = argv.items }) catch return; // no JDK on PATH
    if (!compiled.term.success()) return;

    try testing.expect((try transformDir(a, gpa, io, out_dir)) == null);
    const ran = try std.process.run(a, io, .{ .argv = &.{ "java", "-Xverify:all", "-cp", out_dir, "p.Main" } });
    try testing.expectEqualStrings("hilt+base inject,ab\n", ran.stdout);
}
