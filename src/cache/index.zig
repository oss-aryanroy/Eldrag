const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");

pub const default_max_bytes: u64 = 2 * 1024 * 1024 * 1024; // 2 GiB

pub const BlobKind = enum {
    dep,
    pom,
    artifact,

    pub fn label(self: BlobKind) []const u8 {
        return switch (self) {
            .dep => "dep",
            .pom => "pom",
            .artifact => "artifact",
        };
    }

    pub fn fromLabel(s: []const u8) BlobKind {
        if (std.mem.eql(u8, s, "dep")) return .dep;
        if (std.mem.eql(u8, s, "pom")) return .pom;
        return .artifact;
    }
};

pub const BlobMeta = struct {
    size: u64,
    last_access_s: i64,
    hits: u64,
    kind: BlobKind,
};

pub const KindBreakdown = struct {
    count: usize = 0,
    bytes: u64 = 0,
};

pub const CacheStats = struct {
    max_bytes: u64,
    total_bytes: u64,
    logical_bytes: u64,
    entry_count: usize,
    dedup_hits: u64,
    dedup_bytes_saved: u64,
    utilization_pct: f64,
    deps: KindBreakdown = .{},
    poms: KindBreakdown = .{},
    artifacts: KindBreakdown = .{},
};

const JsonEntry = struct {
    sha256: []const u8,
    size: u64,
    last_access_s: i64,
    hits: u64,
    kind: []const u8,
};

const JsonIndex = struct {
    version: u32 = 1,
    max_bytes: u64,
    dedup_hits: u64 = 0,
    dedup_bytes_saved: u64 = 0,
    entries: []const JsonEntry,
};

pub const CacheIndex = struct {
    gpa: Allocator,
    version: u32 = 1,
    max_bytes: u64,
    total_bytes: u64 = 0,
    dedup_hits: u64 = 0,
    dedup_bytes_saved: u64 = 0,
    entries: std.StringHashMap(BlobMeta),

    pub fn init(gpa: Allocator, max_bytes: u64) CacheIndex {
        return .{
            .gpa = gpa,
            .max_bytes = max_bytes,
            .entries = std.StringHashMap(BlobMeta).init(gpa),
        };
    }

    pub fn deinit(self: *CacheIndex) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| {
            self.gpa.free(k.*);
        }
        self.entries.deinit();
    }

    pub fn clear(self: *CacheIndex) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| {
            self.gpa.free(k.*);
        }
        self.entries.clearRetainingCapacity();
        self.total_bytes = 0;
        self.dedup_hits = 0;
        self.dedup_bytes_saved = 0;
    }

    pub fn loadFromFile(gpa: Allocator, io: Io, path: []const u8, max_bytes_override: ?u64) !CacheIndex {
        var idx = CacheIndex.init(gpa, max_bytes_override orelse default_max_bytes);
        errdefer idx.deinit();

        const raw = fs_util.readFileAlloc(gpa, io, path, 64 * 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return idx,
            else => return err,
        };
        defer gpa.free(raw);

        const parsed = std.json.parseFromSlice(JsonIndex, gpa, raw, .{
            .ignore_unknown_fields = true,
        }) catch return idx;
        defer parsed.deinit();

        idx.version = parsed.value.version;
        idx.max_bytes = max_bytes_override orelse parsed.value.max_bytes;
        idx.dedup_hits = parsed.value.dedup_hits;
        idx.dedup_bytes_saved = parsed.value.dedup_bytes_saved;

        for (parsed.value.entries) |e| {
            if (e.sha256.len != 64) continue;
            try idx.putEntry(e.sha256, .{
                .size = e.size,
                .last_access_s = e.last_access_s,
                .hits = e.hits,
                .kind = BlobKind.fromLabel(e.kind),
            });
        }
        return idx;
    }

    pub fn saveToFile(self: *const CacheIndex, gpa: Allocator, io: Io, path: []const u8) !void {
        var list = try gpa.alloc(JsonEntry, self.entries.count());
        defer gpa.free(list);

        var i: usize = 0;
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            list[i] = .{
                .sha256 = kv.key_ptr.*,
                .size = kv.value_ptr.size,
                .last_access_s = kv.value_ptr.last_access_s,
                .hits = kv.value_ptr.hits,
                .kind = kv.value_ptr.kind.label(),
            };
            i += 1;
        }

        std.mem.sort(JsonEntry, list, {}, struct {
            fn lessThan(_: void, a: JsonEntry, b: JsonEntry) bool {
                return std.mem.order(u8, a.sha256, b.sha256) == .lt;
            }
        }.lessThan);

        const payload: JsonIndex = .{
            .version = self.version,
            .max_bytes = self.max_bytes,
            .dedup_hits = self.dedup_hits,
            .dedup_bytes_saved = self.dedup_bytes_saved,
            .entries = list,
        };

        const json_bytes = try std.json.Stringify.valueAlloc(gpa, payload, .{ .whitespace = .indent_2 });
        defer gpa.free(json_bytes);
        try fs_util.writeFileAtomic(gpa, io, path, json_bytes);
    }

    pub fn putEntry(self: *CacheIndex, sha256_hex: []const u8, meta: BlobMeta) !void {
        if (self.entries.getPtr(sha256_hex)) |existing| {
            self.total_bytes = self.total_bytes - existing.size + meta.size;
            existing.* = meta;
            return;
        }
        const key_copy = try self.gpa.dupe(u8, sha256_hex);
        errdefer self.gpa.free(key_copy);
        try self.entries.put(key_copy, meta);
        self.total_bytes += meta.size;
    }

    pub fn recordHit(self: *CacheIndex, sha256_hex: []const u8, now_s: i64, count_dedup: bool) void {
        if (self.entries.getPtr(sha256_hex)) |meta| {
            meta.last_access_s = now_s;
            meta.hits += 1;
            if (count_dedup) {
                self.dedup_hits += 1;
                self.dedup_bytes_saved += meta.size;
            }
        }
    }

    pub fn removeEntry(self: *CacheIndex, sha256_hex: []const u8) ?BlobMeta {
        if (self.entries.fetchRemove(sha256_hex)) |kv| {
            self.gpa.free(kv.key);
            self.total_bytes -|= kv.value.size;
            return kv.value;
        }
        return null;
    }

    pub fn stats(self: *const CacheIndex) CacheStats {
        var out: CacheStats = .{
            .max_bytes = self.max_bytes,
            .total_bytes = self.total_bytes,
            .logical_bytes = self.total_bytes + self.dedup_bytes_saved,
            .entry_count = self.entries.count(),
            .dedup_hits = self.dedup_hits,
            .dedup_bytes_saved = self.dedup_bytes_saved,
            .utilization_pct = if (self.max_bytes > 0)
                (@as(f64, @floatFromInt(self.total_bytes)) * 100.0) / @as(f64, @floatFromInt(self.max_bytes))
            else
                0.0,
        };

        var it = self.entries.valueIterator();
        while (it.next()) |m| {
            switch (m.kind) {
                .dep => {
                    out.deps.count += 1;
                    out.deps.bytes += m.size;
                },
                .pom => {
                    out.poms.count += 1;
                    out.poms.bytes += m.size;
                },
                .artifact => {
                    out.artifacts.count += 1;
                    out.artifacts.bytes += m.size;
                },
            }
        }
        return out;
    }
};

/// Parses byte size expressions like "512M", "2G", "1024K", "1048576", "2GiB".
pub fn parseByteSize(raw: []const u8) !u64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return error.InvalidSize;

    var split: usize = 0;
    while (split < s.len and std.ascii.isDigit(s[split])) : (split += 1) {}
    if (split == 0) return error.InvalidSize;

    const base = try std.fmt.parseInt(u64, s[0..split], 10);
    const suffix = std.mem.trim(u8, s[split..], " \t");
    if (suffix.len == 0 or std.ascii.eqlIgnoreCase(suffix, "B")) return base;
    if (std.ascii.eqlIgnoreCase(suffix, "K") or std.ascii.eqlIgnoreCase(suffix, "KB") or std.ascii.eqlIgnoreCase(suffix, "KIB")) {
        return base * 1024;
    }
    if (std.ascii.eqlIgnoreCase(suffix, "M") or std.ascii.eqlIgnoreCase(suffix, "MB") or std.ascii.eqlIgnoreCase(suffix, "MIB")) {
        return base * 1024 * 1024;
    }
    if (std.ascii.eqlIgnoreCase(suffix, "G") or std.ascii.eqlIgnoreCase(suffix, "GB") or std.ascii.eqlIgnoreCase(suffix, "GIB")) {
        return base * 1024 * 1024 * 1024;
    }
    return error.InvalidSize;
}

test "CacheIndex persists, deduplicates, and parses byte sizes" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    try testing.expectEqual(@as(u64, 512 * 1024 * 1024), try parseByteSize("512M"));
    try testing.expectEqual(@as(u64, 2 * 1024 * 1024 * 1024), try parseByteSize("2GiB"));
    try testing.expectEqual(@as(u64, 4096), try parseByteSize("4096"));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const idx_path = try fs_util.path.join(gpa, &.{ base, "index.json" });
    defer gpa.free(idx_path);

    var fake_hash: [64]u8 = undefined;
    @memset(&fake_hash, 'a');
    {
        var idx = CacheIndex.init(gpa, 1024 * 1024);
        defer idx.deinit();
        try idx.putEntry(&fake_hash, .{ .size = 250, .last_access_s = 100, .hits = 1, .kind = .dep });
        idx.recordHit(&fake_hash, 105, true);
        try idx.saveToFile(gpa, io, idx_path);
    }

    var loaded = try CacheIndex.loadFromFile(gpa, io, idx_path, null);
    defer loaded.deinit();
    const st = loaded.stats();
    try testing.expectEqual(@as(usize, 1), st.entry_count);
    try testing.expectEqual(@as(u64, 250), st.total_bytes);
    try testing.expectEqual(@as(u64, 500), st.logical_bytes);
    try testing.expectEqual(@as(u64, 1), st.dedup_hits);
}
