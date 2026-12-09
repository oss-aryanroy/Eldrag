const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const fs_util = @import("fs_util.zig");

pub const Digest = [32]u8;
pub const HexDigest = [64]u8;

/// Computes lowercase hex SHA-256 of an in-memory byte slice.
pub fn sha256Bytes(bytes: []const u8) HexDigest {
    var hasher = Sha256.init(.{});
    hasher.update(bytes);
    var digest: Digest = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Computes lowercase hex SHA-256 of a file using a fixed streaming buffer.
pub fn sha256File(io: Io, file_path: []const u8) !HexDigest {
    const result = try sha256FileWithSize(io, file_path);
    return result.hex;
}

pub const FileHashResult = struct {
    hex: HexDigest,
    size: u64,
};

/// Computes lowercase hex SHA-256 and exact byte count of a file via streaming I/O.
pub fn sha256FileWithSize(io: Io, file_path: []const u8) !FileHashResult {
    var file = try fs_util.openFile(io, file_path, .{});
    defer file.close(io);

    var hasher = Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var total_size: u64 = 0;

    while (true) {
        var iovecs = [_][]u8{&buf};
        const n = file.readStreaming(io, &iovecs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
        total_size += n;
    }

    var digest: Digest = undefined;
    hasher.final(&digest);
    return .{
        .hex = std.fmt.bytesToHex(digest, .lower),
        .size = total_size,
    };
}

/// Domain-separated canonical SHA-256 hasher that length-prefixes variable strings
/// to prevent concatenation ambiguity (e.g. `("ab", "c")` vs `("a", "bc")`).
pub const Hasher = struct {
    inner: Sha256,

    /// Identifies the running Eldrag build. Set once at startup, before any thread starts, and
    /// folded into every key, so results cached by another build are never reused after an upgrade.
    pub var build_salt: ?HexDigest = null;

    pub fn init() Hasher {
        var h: Hasher = .{ .inner = Sha256.init(.{}) };
        if (build_salt) |s| h.inner.update(&s);
        return h;
    }

    pub fn updateRaw(self: *Hasher, bytes: []const u8) void {
        self.inner.update(bytes);
    }

    pub fn updateInt(self: *Hasher, comptime T: type, value: T) void {
        var le: [(@bitSizeOf(T) + 7) / 8]u8 = undefined;
        std.mem.writeInt(T, &le, value, .little);
        self.inner.update(&le);
    }

    pub fn updateStr(self: *Hasher, s: []const u8) void {
        self.updateInt(u64, @intCast(s.len));
        self.inner.update(s);
    }

    pub fn updateTag(self: *Hasher, tag: []const u8) void {
        self.updateStr(tag);
    }

    pub fn updateFileHash(self: *Hasher, rel_path: []const u8, file_hex: *const HexDigest) void {
        self.updateStr(rel_path);
        self.inner.update(file_hex);
    }

    pub fn updateFile(self: *Hasher, io: Io, rel_path: []const u8, abs_path: []const u8) !void {
        const file_hex = try sha256File(io, abs_path);
        self.updateFileHash(rel_path, &file_hex);
    }

    pub fn finalHex(self: *Hasher) HexDigest {
        var digest: Digest = undefined;
        self.inner.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }
};

test "the build salt changes every key" {
    var a = Hasher.init();
    a.updateTag("x");
    const unsalted = a.finalHex();
    Hasher.build_salt = sha256Bytes("another build");
    defer Hasher.build_salt = null;
    var b = Hasher.init();
    b.updateTag("x");
    try std.testing.expect(!std.mem.eql(u8, &unsalted, &b.finalHex()));
}

test "sha256Bytes matches known test vector" {
    const empty_hex = sha256Bytes("");
    try std.testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &empty_hex,
    );

    const abc_hex = sha256Bytes("abc");
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &abc_hex,
    );
}

test "Hasher prevents length-collision ambiguity and hashes files streamingly" {
    const testing = std.testing;
    var h1 = Hasher.init();
    h1.updateStr("ab");
    h1.updateStr("c");

    var h2 = Hasher.init();
    h2.updateStr("a");
    h2.updateStr("bc");

    try testing.expect(!std.mem.eql(u8, &h1.finalHex(), &h2.finalHex()));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(base);

    const p = try fs_util.path.join(testing.allocator, &.{ base, "sample.bin" });
    defer testing.allocator.free(p);
    try fs_util.writeFileAtomic(testing.allocator, testing.io, p, "abc");

    const file_res = try sha256FileWithSize(testing.io, p);
    try testing.expectEqual(@as(u64, 3), file_res.size);
    try testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &file_res.hex,
    );
}
