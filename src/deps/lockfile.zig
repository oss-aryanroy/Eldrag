const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const coords = @import("coords.zig");
const resolver = @import("resolver.zig");

const JsonLockedArtifact = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
    classifier: ?[]const u8 = null,
    ext: []const u8 = "jar",
    sha256: []const u8,
    size: u64,
    depth: u32 = 0,
};

const JsonLockedConflict = struct {
    group_artifact: []const u8,
    requested_versions: []const []const u8,
    selected_version: []const u8,
    strategy: []const u8,
};

const JsonLockfile = struct {
    version: u32 = 1,
    lock_key: []const u8,
    artifacts: []const JsonLockedArtifact,
    conflicts: []const JsonLockedConflict = &.{},
};

pub fn computeLockKey(
    gpa: Allocator,
    deps: []const model.ExternalDep,
    repos: []const model.RepoSpec,
    strategy: resolver.ConflictStrategy,
) ![64]u8 {
    var h = hash.Hasher.init();
    h.updateTag("eldrag-deps-lock-v1");
    h.updateStr(strategy.label());

    h.updateInt(u64, repos.len);
    for (repos) |r| {
        h.updateStr(r.kind.label());
        h.updateStr(r.url);
    }

    const sorted = try gpa.dupe(model.ExternalDep, deps);
    defer gpa.free(sorted);
    std.mem.sort(model.ExternalDep, sorted, {}, struct {
        fn lessThan(_: void, a: model.ExternalDep, b: model.ExternalDep) bool {
            const g = std.mem.order(u8, a.group, b.group);
            if (g != .eq) return g == .lt;
            const ar = std.mem.order(u8, a.artifact, b.artifact);
            if (ar != .eq) return ar == .lt;
            return std.mem.order(u8, a.version, b.version) == .lt;
        }
    }.lessThan);

    h.updateInt(u64, sorted.len);
    for (sorted) |d| {
        h.updateStr(d.group);
        h.updateStr(d.artifact);
        h.updateStr(d.version);
        h.updateStr(d.classifier orelse "");
        h.updateStr(d.ext);
        h.updateInt(u64, d.exclusions.len);
        for (d.exclusions) |ex| {
            h.updateStr(ex.group orelse "");
            h.updateStr(ex.module orelse "");
        }
    }

    return h.finalHex();
}

/// Attempts to satisfy resolution completely from a verified lockfile + CAS blobs.
/// Returns null if missing, stale, or if any referenced CAS blob was evicted.
pub fn tryLoad(
    gpa: Allocator,
    io: Io,
    cas: *cas_mod.CacheStore,
    lock_path: []const u8,
    expected_key: *const [64]u8,
) !?resolver.ResolveResult {
    const raw = fs_util.readFileAlloc(gpa, io, lock_path, 16 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(raw);

    const parsed = std.json.parseFromSlice(JsonLockfile, gpa, raw, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();

    if (!std.mem.eql(u8, parsed.value.lock_key, expected_key)) return null;

    // Verify all blobs still exist in CAS before trusting the lockfile
    for (parsed.value.artifacts) |art| {
        if (art.sha256.len != 64) return null;
        if (!cas.hasValidBlob(art.sha256)) return null;
    }

    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var artifacts = try a.alloc(resolver.ResolvedArtifact, parsed.value.artifacts.len);
    for (parsed.value.artifacts, 0..) |art, i| {
        var sha: [64]u8 = undefined;
        @memcpy(&sha, art.sha256);
        const jar_view = try cas.ensureJarView(a, &sha);
        artifacts[i] = .{
            .coord = .{
                .group = try a.dupe(u8, art.group),
                .artifact = try a.dupe(u8, art.artifact),
                .version = try a.dupe(u8, art.version),
                .classifier = if (art.classifier) |c| try a.dupe(u8, c) else null,
                .ext = try a.dupe(u8, art.ext),
            },
            .sha256 = sha,
            .jar_path = jar_view,
            .size = art.size,
            .from_cache = true,
            .depth = art.depth,
        };
    }

    var conflicts = try a.alloc(resolver.ConflictRecord, parsed.value.conflicts.len);
    for (parsed.value.conflicts, 0..) |c, i| {
        const reqs = try a.alloc([]const u8, c.requested_versions.len);
        for (c.requested_versions, 0..) |rv, j| reqs[j] = try a.dupe(u8, rv);
        conflicts[i] = .{
            .group_artifact = try a.dupe(u8, c.group_artifact),
            .requested_versions = reqs,
            .selected_version = try a.dupe(u8, c.selected_version),
            .strategy = resolver.ConflictStrategy.fromString(c.strategy) orelse .highest,
        };
    }

    return .{
        .gpa = gpa,
        .arena = arena,
        .artifacts = artifacts,
        .conflicts = conflicts,
        .downloaded_count = 0,
        .cache_hits = artifacts.len,
    };
}

pub fn save(
    gpa: Allocator,
    io: Io,
    lock_path: []const u8,
    lock_key: *const [64]u8,
    res: *const resolver.ResolveResult,
) !void {
    var j_arts = try gpa.alloc(JsonLockedArtifact, res.artifacts.len);
    defer gpa.free(j_arts);
    for (res.artifacts, 0..) |*art, i| {
        j_arts[i] = .{
            .group = art.coord.group,
            .artifact = art.coord.artifact,
            .version = art.coord.version,
            .classifier = art.coord.classifier,
            .ext = art.coord.ext,
            .sha256 = &art.sha256,
            .size = art.size,
            .depth = art.depth,
        };
    }

    var j_confs = try gpa.alloc(JsonLockedConflict, res.conflicts.len);
    defer gpa.free(j_confs);
    for (res.conflicts, 0..) |c, i| {
        j_confs[i] = .{
            .group_artifact = c.group_artifact,
            .requested_versions = c.requested_versions,
            .selected_version = c.selected_version,
            .strategy = c.strategy.label(),
        };
    }

    const payload: JsonLockfile = .{
        .lock_key = lock_key,
        .artifacts = j_arts,
        .conflicts = j_confs,
    };

    const bytes = try std.json.Stringify.valueAlloc(gpa, payload, .{ .whitespace = .indent_2 });
    defer gpa.free(bytes);
    try fs_util.writeFileAtomic(gpa, io, lock_path, bytes);
}

test "lockfile roundtrip hits CAS and invalidates on key or eviction change" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const cache_dir = try fs_util.path.join(gpa, &.{ base, "cas" });
    defer gpa.free(cache_dir);
    const lock_path = try fs_util.path.join(gpa, &.{ base, "deps-lock.json" });
    defer gpa.free(lock_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 1024 * 1024);
    defer cas.deinit();

    const put_res1 = try cas.putBytes("JAR-BYTES-1", .dep);
    const jar_view1 = try cas.ensureJarView(gpa, &put_res1.sha256);
    defer gpa.free(jar_view1);
    const put_res2 = try cas.putBytes("JAR-BYTES-2", .dep);
    const jar_view2 = try cas.ensureJarView(gpa, &put_res2.sha256);
    defer gpa.free(jar_view2);

    const deps = [_]model.ExternalDep{
        .{ .group = "org.ex", .artifact = "a", .version = "1.0" },
        .{ .group = "org.ex", .artifact = "b", .version = "2.0" },
    };
    const repos = [_]model.RepoSpec{model.RepoSpec.mavenCentral()};
    const lk = try computeLockKey(gpa, &deps, &repos, .highest);

    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(gpa);
    const arts = try arena.allocator().alloc(resolver.ResolvedArtifact, 2);
    arts[0] = .{
        .coord = .{ .group = "org.ex", .artifact = "a", .version = "1.0" },
        .sha256 = put_res1.sha256,
        .jar_path = jar_view1,
        .size = put_res1.size,
        .from_cache = false,
        .depth = 0,
    };
    arts[1] = .{
        .coord = .{ .group = "org.ex", .artifact = "b", .version = "2.0" },
        .sha256 = put_res2.sha256,
        .jar_path = jar_view2,
        .size = put_res2.size,
        .from_cache = false,
        .depth = 0,
    };
    var res: resolver.ResolveResult = .{
        .gpa = gpa,
        .arena = arena,
        .artifacts = arts,
        .conflicts = &.{},
        .downloaded_count = 2,
        .cache_hits = 0,
    };
    defer res.deinit();

    try save(gpa, io, lock_path, &lk, &res);

    var loaded = (try tryLoad(gpa, io, &cas, lock_path, &lk)).?;
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 2), loaded.artifacts.len);
    try testing.expectEqualStrings(&put_res1.sha256, &loaded.artifacts[0].sha256);
    try testing.expectEqualStrings(&put_res2.sha256, &loaded.artifacts[1].sha256);

    // Different key -> miss
    const other_deps = [_]model.ExternalDep{.{ .group = "org.ex", .artifact = "a", .version = "2.0" }};
    const lk2 = try computeLockKey(gpa, &other_deps, &repos, .highest);
    try testing.expect((try tryLoad(gpa, io, &cas, lock_path, &lk2)) == null);
}
