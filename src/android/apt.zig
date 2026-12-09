//! Java annotation processing: `annotationProcessor` goes to javac, `kapt` runs as a Kotlin compiler pass first.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// kapt's `apoptions` value: base64 of what Java's ObjectOutputStream writes for a count and UTF pairs.
pub fn encodeOptions(a: Allocator, options: []const [2][]const u8) ![]const u8 {
    var data: std.ArrayList(u8) = .empty;
    var int: [4]u8 = undefined;
    std.mem.writeInt(u32, &int, @intCast(options.len), .big);
    try data.appendSlice(a, &int);
    for (options) |pair| {
        for (pair) |s| {
            var len: [2]u8 = undefined;
            std.mem.writeInt(u16, &len, @intCast(s.len), .big);
            try data.appendSlice(a, &len);
            try data.appendSlice(a, s);
        }
    }

    var stream: std.ArrayList(u8) = .empty;
    try stream.appendSlice(a, &.{ 0xac, 0xed, 0x00, 0x05 });
    var rest: []const u8 = data.items;
    while (rest.len > 0) {
        const n = @min(rest.len, 1024); // block data comes in chunks of at most 1 KiB
        if (n <= 255) {
            try stream.appendSlice(a, &.{ 0x77, @intCast(n) });
        } else {
            std.mem.writeInt(u32, &int, @intCast(n), .big);
            try stream.append(a, 0x7a);
            try stream.appendSlice(a, &int);
        }
        try stream.appendSlice(a, rest[0..n]);
        rest = rest[n..];
    }

    const out = try a.alloc(u8, std.base64.standard.Encoder.calcSize(stream.items.len));
    return std.base64.standard.Encoder.encode(out, stream.items);
}

test "encodeOptions matches Java's ObjectOutputStream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // oos.writeInt(1); oos.writeUTF("k"); oos.writeUTF("v")
    try std.testing.expectEqualStrings("rO0ABXcKAAAAAQABawABdg==", try encodeOptions(arena.allocator(), &.{.{ "k", "v" }}));
}
