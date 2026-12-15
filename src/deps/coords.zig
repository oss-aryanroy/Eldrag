const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Coord = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
    classifier: ?[]const u8 = null,
    ext: []const u8 = "jar",
    file_url_override: ?[]const u8 = null,

    pub fn groupArtifactKey(self: Coord, alloc: Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}:{s}", .{ self.group, self.artifact });
    }

    pub fn fullKey(self: Coord, alloc: Allocator) ![]u8 {
        if (self.classifier) |cls| {
            return std.fmt.allocPrint(alloc, "{s}:{s}:{s}:{s}@{s}", .{
                self.group, self.artifact, self.version, cls, self.ext,
            });
        }
        return std.fmt.allocPrint(alloc, "{s}:{s}:{s}@{s}", .{
            self.group, self.artifact, self.version, self.ext,
        });
    }

    pub fn repoRelativePath(self: Coord, alloc: Allocator, ext_override: ?[]const u8) ![]u8 {
        const group_slash = try alloc.dupe(u8, self.group);
        defer alloc.free(group_slash);
        std.mem.replaceScalar(u8, group_slash, '.', '/');

        if (ext_override == null) {
            if (self.file_url_override) |fu| {
                return std.fmt.allocPrint(alloc, "{s}/{s}/{s}/{s}", .{
                    group_slash, self.artifact, self.version, fu,
                });
            }
        }
        const ext = ext_override orelse self.ext;
        if (ext_override == null) {
            if (self.classifier) |cls| {
                return std.fmt.allocPrint(alloc, "{s}/{s}/{s}/{s}-{s}-{s}.{s}", .{
                    group_slash, self.artifact, self.version, self.artifact, self.version, cls, ext,
                });
            }
        }
        return std.fmt.allocPrint(alloc, "{s}/{s}/{s}/{s}-{s}.{s}", .{
            group_slash, self.artifact, self.version, self.artifact, self.version, ext,
        });
    }

    pub fn metadataRelativePath(self: Coord, alloc: Allocator) ![]u8 {
        const group_slash = try alloc.dupe(u8, self.group);
        defer alloc.free(group_slash);
        std.mem.replaceScalar(u8, group_slash, '.', '/');
        return std.fmt.allocPrint(alloc, "{s}/{s}/maven-metadata.xml", .{ group_slash, self.artifact });
    }
};

pub fn parse(alloc: Allocator, raw: []const u8) !Coord {
    var base = raw;
    var ext: []const u8 = "jar";
    if (std.mem.indexOfScalar(u8, raw, '@')) |at_idx| {
        base = raw[0..at_idx];
        ext = raw[at_idx + 1 ..];
    }

    var parts: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, base, ':');
    while (it.next()) |seg| {
        if (n >= 4) return error.InvalidCoordinate;
        parts[n] = seg;
        n += 1;
    }
    if (n < 3) return error.InvalidCoordinate;

    return .{
        .group = try alloc.dupe(u8, parts[0]),
        .artifact = try alloc.dupe(u8, parts[1]),
        .version = try alloc.dupe(u8, parts[2]),
        .classifier = if (n == 4 and parts[3].len > 0) try alloc.dupe(u8, parts[3]) else null,
        .ext = try alloc.dupe(u8, ext),
    };
}

const VersionToken = union(enum) {
    num: u64,
    qual: struct {
        rank: u8,
        raw: []const u8,
    },
};

fn qualifierRank(q: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(q, "alpha") or std.ascii.eqlIgnoreCase(q, "a")) return 1;
    if (std.ascii.eqlIgnoreCase(q, "beta") or std.ascii.eqlIgnoreCase(q, "b")) return 2;
    if (std.ascii.eqlIgnoreCase(q, "milestone") or std.ascii.eqlIgnoreCase(q, "m")) return 3;
    if (std.ascii.eqlIgnoreCase(q, "rc") or std.ascii.eqlIgnoreCase(q, "cr")) return 4;
    if (std.ascii.eqlIgnoreCase(q, "snapshot")) return 5;
    if (q.len == 0 or std.ascii.eqlIgnoreCase(q, "ga") or std.ascii.eqlIgnoreCase(q, "final") or std.ascii.eqlIgnoreCase(q, "release")) return 6;
    if (std.ascii.eqlIgnoreCase(q, "sp")) return 7;
    return 8;
}

fn isNullToken(tok: VersionToken) bool {
    return switch (tok) {
        .num => |n| n == 0,
        .qual => |q| q.rank == 6,
    };
}

fn nextVersionToken(ver: []const u8, idx: *usize) ?VersionToken {
    while (idx.* < ver.len and (ver[idx.*] == '.' or ver[idx.*] == '-' or ver[idx.*] == '_')) {
        idx.* += 1;
    }
    if (idx.* >= ver.len) return null;

    const start = idx.*;
    if (std.ascii.isDigit(ver[start])) {
        while (idx.* < ver.len and std.ascii.isDigit(ver[idx.*])) : (idx.* += 1) {}
        const val = std.fmt.parseInt(u64, ver[start..idx.*], 10) catch 0;
        return .{ .num = val };
    }

    while (idx.* < ver.len and ver[idx.*] != '.' and ver[idx.*] != '-' and ver[idx.*] != '_' and !std.ascii.isDigit(ver[idx.*])) {
        idx.* += 1;
    }
    const slice = ver[start..idx.*];
    return .{ .qual = .{ .rank = qualifierRank(slice), .raw = slice } };
}

fn compareTokens(a: VersionToken, b: VersionToken) std.math.Order {
    return switch (a) {
        .num => |na| switch (b) {
            .num => |nb| std.math.order(na, nb),
            .qual => .gt, // numeric > qualifier (e.g. 1.0 > 1.0-rc1, 1.0.1 > 1.0-sp)
        },
        .qual => |qa| switch (b) {
            .num => .lt,
            .qual => |qb| {
                const r_ord = std.math.order(qa.rank, qb.rank);
                if (r_ord != .eq) return r_ord;
                if (qa.rank == 8) return std.ascii.orderIgnoreCase(qa.raw, qb.raw);
                return .eq;
            },
        },
    };
}

/// Compares two Maven version strings according to Maven ComparableVersion ordering.
pub fn compareMavenVersion(a: []const u8, b: []const u8) std.math.Order {
    var ia: usize = 0;
    var ib: usize = 0;

    while (true) {
        const ta = nextVersionToken(a, &ia);
        const tb = nextVersionToken(b, &ib);

        if (ta == null and tb == null) return .eq;

        const va = ta orelse VersionToken{ .qual = .{ .rank = 6, .raw = "" } };
        const vb = tb orelse VersionToken{ .qual = .{ .rank = 6, .raw = "" } };

        if (ta == null) {
            if (isNullToken(vb)) continue;
            // 1.0 vs 1.0.1 => 1.0 < 1.0.1; 1.0 vs 1.0-rc1 => 1.0 > 1.0-rc1
            return switch (vb) {
                .num => .lt,
                .qual => |qb| if (qb.rank < 6) .gt else .lt,
            };
        }
        if (tb == null) {
            if (isNullToken(va)) continue;
            return switch (va) {
                .num => .gt,
                .qual => |qa| if (qa.rank < 6) .lt else .gt,
            };
        }

        const ord = compareTokens(va, vb);
        if (ord != .eq) return ord;
    }
}

/// Checks if `ver` satisfies a Maven version range like `[1.0,2.0)` or `[1.2.3]`.
/// Returns null if `spec` is not a range (plain concrete version).
pub fn parseSimpleConcreteFromRange(spec: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, spec, " \t");
    if (trimmed.len < 2) return null;
    if (trimmed[0] != '[' and trimmed[0] != '(') return null;
    const inner = trimmed[1 .. trimmed.len - 1];
    if (std.mem.indexOfScalar(u8, inner, ',')) |comma| {
        const lo = std.mem.trim(u8, inner[0..comma], " \t");
        const hi = std.mem.trim(u8, inner[comma + 1 ..], " \t");
        if (lo.len > 0 and trimmed[0] == '[') return lo;
        if (hi.len > 0 and trimmed[trimmed.len - 1] == ']') return hi;
        if (lo.len > 0) return lo;
        if (hi.len > 0) return hi;
        return null;
    }
    return std.mem.trim(u8, inner, " \t");
}

pub fn isDynamicVersion(spec: []const u8) bool {
    const trimmed = std.mem.trim(u8, spec, " \t");
    if (trimmed.len == 0) return false;
    return trimmed[0] == '[' or
        trimmed[0] == '(' or
        std.mem.indexOfScalar(u8, trimmed, '+') != null or
        std.mem.eql(u8, trimmed, "latest.release") or
        std.mem.eql(u8, trimmed, "latest.integration");
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isPrereleaseOrSnapshot(ver: []const u8) bool {
    return containsIgnoreCase(ver, "-snapshot") or
        containsIgnoreCase(ver, "-alpha") or
        containsIgnoreCase(ver, "-beta") or
        containsIgnoreCase(ver, "-rc") or
        containsIgnoreCase(ver, "-m");
}

pub fn versionSatisfiesRange(ver: []const u8, range_spec: []const u8) bool {
    const trimmed = std.mem.trim(u8, range_spec, " \t");
    if (std.mem.eql(u8, trimmed, "latest.integration")) return true;
    if (std.mem.eql(u8, trimmed, "latest.release")) return !isPrereleaseOrSnapshot(ver);
    if (std.mem.indexOfScalar(u8, trimmed, '+')) |pi| {
        const prefix = trimmed[0..pi];
        return std.mem.startsWith(u8, ver, prefix) and !isPrereleaseOrSnapshot(ver);
    }
    if (trimmed.len < 2 or (trimmed[0] != '[' and trimmed[0] != '(')) {
        return std.mem.eql(u8, ver, trimmed);
    }
    const inc_lo = trimmed[0] == '[';
    const inc_hi = trimmed[trimmed.len - 1] == ']';
    const inner = trimmed[1 .. trimmed.len - 1];
    if (std.mem.indexOfScalar(u8, inner, ',')) |comma| {
        const lo = std.mem.trim(u8, inner[0..comma], " \t");
        const hi = std.mem.trim(u8, inner[comma + 1 ..], " \t");
        if (lo.len > 0) {
            const ord = compareMavenVersion(ver, lo);
            if (if (inc_lo) ord == .lt else ord != .gt) return false;
        }
        if (hi.len > 0) {
            const ord = compareMavenVersion(ver, hi);
            if (if (inc_hi) ord == .gt else ord != .lt) return false;
        }
        return true;
    }
    return std.mem.eql(u8, ver, std.mem.trim(u8, inner, " \t"));
}

pub fn pickBestVersionFromList(versions: []const []const u8, spec: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (versions) |v| {
        if (!versionSatisfiesRange(v, spec)) continue;
        if (best == null or compareMavenVersion(v, best.?) == .gt) {
            best = v;
        }
    }
    return best;
}

test "compareMavenVersion handles qualifiers, numeric segments, and ranges" {
    const testing = std.testing;
    try testing.expectEqual(std.math.Order.lt, compareMavenVersion("1.0-alpha", "1.0-beta"));
    try testing.expectEqual(std.math.Order.lt, compareMavenVersion("1.0-beta", "1.0-rc1"));
    try testing.expectEqual(std.math.Order.lt, compareMavenVersion("1.0-rc1", "1.0"));
    try testing.expectEqual(std.math.Order.eq, compareMavenVersion("1.0", "1.0.0"));
    try testing.expectEqual(std.math.Order.lt, compareMavenVersion("1.0", "1.0.1"));
    try testing.expectEqual(std.math.Order.gt, compareMavenVersion("1.10.0", "1.2.9"));
    try testing.expectEqual(std.math.Order.gt, compareMavenVersion("2.11.0", "2.8.9"));

    try testing.expect(versionSatisfiesRange("1.5.0", "[1.0,2.0)"));
    try testing.expect(!versionSatisfiesRange("2.0", "[1.0,2.0)"));
    try testing.expectEqualStrings("2.11.0", parseSimpleConcreteFromRange("[2.11.0]").?);
    try testing.expect(isDynamicVersion("1.+"));
    try testing.expect(isDynamicVersion("latest.release"));
    try testing.expect(!isDynamicVersion("1.2.3"));
    const cand = [_][]const u8{ "1.0.0", "1.4.2", "1.5.0-SNAPSHOT", "1.5.0-alpha1", "2.0.0" };
    try testing.expectEqualStrings("1.4.2", pickBestVersionFromList(&cand, "1.+").?);
    try testing.expectEqualStrings("2.0.0", pickBestVersionFromList(&cand, "latest.release").?);
    try testing.expectEqualStrings("1.5.0-SNAPSHOT", pickBestVersionFromList(&cand, "[1.0,2.0)").?);
    const stable_cand = [_][]const u8{ "1.0.0", "1.4.2", "2.0.0" };
    try testing.expectEqualStrings("1.4.2", pickBestVersionFromList(&stable_cand, "[1.0,2.0)").?);
}
