const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const resolver = @import("../deps/resolver.zig");
const metrics = @import("../metrics.zig");
const index = @import("index.zig");

pub const BlobKind = index.BlobKind;
pub const BlobMeta = index.BlobMeta;
pub const CacheIndex = index.CacheIndex;
pub const CacheStats = index.CacheStats;

pub const PutResult = struct {
    sha256: [64]u8,
    size: u64,
    deduplicated: bool,
};

pub const CoordRef = struct {
    coord_key: []u8,
    sha256: [64]u8,
    size: u64,
    source_url: []u8,

    pub fn deinit(self: *CoordRef, gpa: Allocator) void {
        gpa.free(self.coord_key);
        gpa.free(self.source_url);
    }
};

const JsonCoordRef = struct {
    coord_key: []const u8,
    sha256: []const u8,
    size: u64,
    source_url: []const u8,
};

fn isSha(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}

/// A relative path that cannot leave the folder it is joined to.
fn isInside(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

pub const ActionOutput = struct {
    rel_path: []const u8,
    sha256: [64]u8,
    size: u64,
};

pub const OwnedActionOutput = struct {
    rel_path: []u8,
    sha256: [64]u8,
    size: u64,
};

pub const ActionRecord = struct {
    task_name: []u8,
    action_key: [64]u8,
    outputs: []OwnedActionOutput,
    created_at_s: i64,

    pub fn deinit(self: *ActionRecord, gpa: Allocator) void {
        gpa.free(self.task_name);
        for (self.outputs) |o| gpa.free(o.rel_path);
        gpa.free(self.outputs);
    }
};

const JsonActionOutput = struct {
    rel_path: []const u8,
    sha256: []const u8,
    size: u64,
};

const JsonAction = struct {
    task_name: []const u8,
    action_key: []const u8,
    created_at_s: i64,
    outputs: []const JsonActionOutput,
};

pub const ListedBlob = struct {
    sha256: [64]u8,
    meta: BlobMeta,
    pinned: bool,
};

pub const EvictResult = struct {
    evicted_count: usize,
    bytes_freed: u64,
    remaining_bytes: u64,
    dangling_actions_removed: usize,
};

pub const VerifyReport = struct {
    checked_blobs: usize = 0,
    corrupted_blobs: usize = 0,
    missing_blobs: usize = 0,
    orphaned_blobs: usize = 0,
    repaired_entries: usize = 0,
    total_valid_bytes: u64 = 0,
};

pub const CacheStore = struct {
    gpa: Allocator,
    io: Io,
    root_dir: []u8,
    index_path: []u8,
    mutex: Io.Mutex = .init,
    idx: CacheIndex,
    pinned: std.StringHashMap(void),
    build_metrics: ?*metrics.BuildMetrics = null,
    /// A second place to look for finished actions: plain HTTP GET and PUT of `<url>/<sha256>`.
    remote: ?Remote = null,
    remote_down: std.atomic.Value(bool) = .init(false),

    pub const Remote = struct { url: []const u8, push: bool };

    /// Any failure turns the remote off for the rest of the build; it never fails one.
    fn dropRemote(self: *CacheStore, err: anyerror) void {
        if (!self.remote_down.swap(true, .monotonic)) std.log.warn("remote cache: {s}; not using it for the rest of this build", .{@errorName(err)});
    }

    fn fetchRemote(self: *CacheStore, remote: Remote, key: *const [64]u8, act_path: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const raw = (try resolver.httpFetch(a, self.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ remote.url, key }))) orelse return;
        const record = std.json.parseFromSliceLeaky(JsonAction, a, raw, .{ .ignore_unknown_fields = true }) catch return;
        if (!std.mem.eql(u8, record.action_key, key)) return;
        // Someone else wrote this record: its paths must stay inside the output folder.
        for (record.outputs) |o| {
            if (!isSha(o.sha256) or !isInside(o.rel_path)) return;
        }
        for (record.outputs) |o| {
            if (self.hasValidBlob(o.sha256)) continue;
            const bytes = (try resolver.httpFetch(a, self.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ remote.url, o.sha256 }))) orelse return;
            const stored = try self.putBytes(bytes, .artifact);
            if (!std.mem.eql(u8, &stored.sha256, o.sha256)) return;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try fs_util.writeFileAtomic(self.gpa, self.io, act_path, raw);
    }

    fn pushRemote(self: *CacheStore, remote: Remote, key: *const [64]u8, record: []const u8, outputs: []const ActionOutput) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (outputs) |o| {
            const bytes = try self.readBlobAlloc(a, &o.sha256, 1 << 30);
            try resolver.httpPut(a, self.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ remote.url, o.sha256 }), bytes);
        }
        // Last, so a reader never sees a record whose outputs are missing.
        try resolver.httpPut(a, self.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ remote.url, key }), record);
    }

    pub fn init(gpa: Allocator, io: Io, root_dir: []const u8, max_bytes: ?u64) !CacheStore {
        try fs_util.createDirPath(io, root_dir);
        const abs_root = try fs_util.realPathAlloc(gpa, io, root_dir);
        errdefer gpa.free(abs_root);

        const idx_path = try fs_util.path.join(gpa, &.{ abs_root, "index.json" });
        errdefer gpa.free(idx_path);

        var idx = try CacheIndex.loadFromFile(gpa, io, idx_path, max_bytes);
        errdefer idx.deinit();

        return .{
            .gpa = gpa,
            .io = io,
            .root_dir = abs_root,
            .index_path = idx_path,
            .idx = idx,
            .pinned = std.StringHashMap(void).init(gpa),
        };
    }

    pub fn deinit(self: *CacheStore) void {
        self.saveIndexLocked() catch {};
        var it = self.pinned.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.pinned.deinit();
        self.idx.deinit();
        self.gpa.free(self.index_path);
        self.gpa.free(self.root_dir);
    }

    pub fn setMetrics(self: *CacheStore, m: *metrics.BuildMetrics) void {
        self.build_metrics = m;
    }

    pub fn blobPathAlloc(self: *const CacheStore, gpa: Allocator, sha256_hex: []const u8) ![]u8 {
        const prefix = sha256_hex[0..2];
        return fs_util.path.join(gpa, &.{ self.root_dir, "blobs", "sha256", prefix, sha256_hex });
    }

    pub fn jarViewPathAlloc(self: *const CacheStore, gpa: Allocator, sha256_hex: []const u8) ![]u8 {
        return self.artifactViewPathAlloc(gpa, sha256_hex, "jar");
    }

    pub fn artifactViewPathAlloc(self: *const CacheStore, gpa: Allocator, sha256_hex: []const u8, ext: []const u8) ![]u8 {
        const prefix = sha256_hex[0..2];
        const sub = if (std.mem.eql(u8, ext, "jar")) "jars" else "artifacts";
        const file_name = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ sha256_hex, ext });
        defer gpa.free(file_name);
        return fs_util.path.join(gpa, &.{ self.root_dir, sub, prefix, file_name });
    }

    fn coordRefPathAlloc(self: *const CacheStore, gpa: Allocator, coord_key: []const u8) ![]u8 {
        const key_hash = hash.sha256Bytes(coord_key);
        const file_name = try std.fmt.allocPrint(gpa, "{s}.json", .{key_hash});
        defer gpa.free(file_name);
        return fs_util.path.join(gpa, &.{ self.root_dir, "coords", file_name });
    }

    fn actionPathAlloc(self: *const CacheStore, gpa: Allocator, action_key_hex: []const u8) ![]u8 {
        const file_name = try std.fmt.allocPrint(gpa, "{s}.json", .{action_key_hex});
        defer gpa.free(file_name);
        return fs_util.path.join(gpa, &.{ self.root_dir, "actions", file_name });
    }

    fn pinLocked(self: *CacheStore, sha256_hex: []const u8) !void {
        if (self.pinned.contains(sha256_hex)) return;
        const copy = try self.gpa.dupe(u8, sha256_hex);
        errdefer self.gpa.free(copy);
        try self.pinned.put(copy, {});
    }

    fn saveIndexLocked(self: *const CacheStore) !void {
        try self.idx.saveToFile(self.gpa, self.io, self.index_path);
    }

    fn nowSeconds(self: *const CacheStore) i64 {
        return Io.Clock.real.now(self.io).toSeconds();
    }

    pub fn putBytes(self: *CacheStore, bytes: []const u8, kind: BlobKind) !PutResult {
        const sha = hash.sha256Bytes(bytes);
        const blob_path = try self.blobPathAlloc(self.gpa, &sha);
        defer self.gpa.free(blob_path);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.pinLocked(&sha);
        const now_s = self.nowSeconds();

        if (self.idx.entries.get(&sha)) |existing| {
            if (existing.size == bytes.len and fs_util.fileExists(self.io, blob_path)) {
                self.idx.recordHit(&sha, now_s, true);
                if (self.build_metrics) |m| m.recordDeduplication(bytes.len);
                try self.saveIndexLocked();
                return .{ .sha256 = sha, .size = bytes.len, .deduplicated = true };
            }
        }

        // Also check on-disk existence in case blob survived outside index
        const existed_on_disk = if (fs_util.statFile(self.io, blob_path)) |st|
            st.kind == .file and st.size == bytes.len
        else |_|
            false;

        if (!existed_on_disk) {
            try fs_util.writeFileAtomic(self.gpa, self.io, blob_path, bytes);
            if (self.build_metrics) |m| m.recordCacheWrite(bytes.len);
        } else if (self.build_metrics) |m| {
            m.recordDeduplication(bytes.len);
        }

        try self.idx.putEntry(&sha, .{
            .size = bytes.len,
            .last_access_s = now_s,
            .hits = 1,
            .kind = kind,
        });
        if (existed_on_disk) {
            self.idx.dedup_hits += 1;
            self.idx.dedup_bytes_saved += bytes.len;
        }
        _ = try self.evictLocked(self.idx.max_bytes);
        try self.saveIndexLocked();

        return .{ .sha256 = sha, .size = bytes.len, .deduplicated = existed_on_disk };
    }

    pub fn putFile(self: *CacheStore, src_path: []const u8, kind: BlobKind) !PutResult {
        const hr = try hash.sha256FileWithSize(self.io, src_path);
        const blob_path = try self.blobPathAlloc(self.gpa, &hr.hex);
        defer self.gpa.free(blob_path);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.pinLocked(&hr.hex);
        const now_s = self.nowSeconds();

        if (self.idx.entries.get(&hr.hex)) |existing| {
            if (existing.size == hr.size and fs_util.fileExists(self.io, blob_path)) {
                self.idx.recordHit(&hr.hex, now_s, true);
                if (self.build_metrics) |m| m.recordDeduplication(hr.size);
                try self.saveIndexLocked();
                return .{ .sha256 = hr.hex, .size = hr.size, .deduplicated = true };
            }
        }

        const existed_on_disk = if (fs_util.statFile(self.io, blob_path)) |st|
            st.kind == .file and st.size == hr.size
        else |_|
            false;

        if (!existed_on_disk) {
            try fs_util.copyFileCreatingParents(self.io, src_path, blob_path);
            if (self.build_metrics) |m| m.recordCacheWrite(hr.size);
        } else if (self.build_metrics) |m| {
            m.recordDeduplication(hr.size);
        }

        try self.idx.putEntry(&hr.hex, .{
            .size = hr.size,
            .last_access_s = now_s,
            .hits = 1,
            .kind = kind,
        });
        if (existed_on_disk) {
            self.idx.dedup_hits += 1;
            self.idx.dedup_bytes_saved += hr.size;
        }
        _ = try self.evictLocked(self.idx.max_bytes);
        try self.saveIndexLocked();

        return .{ .sha256 = hr.hex, .size = hr.size, .deduplicated = existed_on_disk };
    }

    pub fn ensureJarView(self: *CacheStore, gpa: Allocator, sha256_hex: []const u8) ![]u8 {
        return self.ensureArtifactView(gpa, sha256_hex, "jar");
    }

    pub fn ensureArtifactView(self: *CacheStore, gpa: Allocator, sha256_hex: []const u8, ext: []const u8) ![]u8 {
        const blob_path = try self.blobPathAlloc(gpa, sha256_hex);
        defer gpa.free(blob_path);
        const view_path = try self.artifactViewPathAlloc(gpa, sha256_hex, ext);
        errdefer gpa.free(view_path);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.pinLocked(sha256_hex);
        self.idx.recordHit(sha256_hex, self.nowSeconds(), false);

        if (!fs_util.fileExists(self.io, blob_path)) {
            return error.BlobMissing;
        }
        if (!fs_util.fileExists(self.io, view_path)) {
            _ = try fs_util.hardLinkOrCopy(self.io, blob_path, view_path);
        }
        return view_path;
    }

    pub fn hasValidBlob(self: *CacheStore, sha256_hex: []const u8) bool {
        const blob_path = self.blobPathAlloc(self.gpa, sha256_hex) catch return false;
        defer self.gpa.free(blob_path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.idx.entries.contains(sha256_hex)) return false;
        return fs_util.fileExists(self.io, blob_path);
    }

    pub fn putCoordRef(
        self: *CacheStore,
        coord_key: []const u8,
        sha256_hex: []const u8,
        size: u64,
        source_url: []const u8,
    ) !void {
        const ref_path = try self.coordRefPathAlloc(self.gpa, coord_key);
        defer self.gpa.free(ref_path);

        const payload: JsonCoordRef = .{
            .coord_key = coord_key,
            .sha256 = sha256_hex,
            .size = size,
            .source_url = source_url,
        };
        const json_bytes = try std.json.Stringify.valueAlloc(self.gpa, payload, .{ .whitespace = .indent_2 });
        defer self.gpa.free(json_bytes);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try fs_util.writeFileAtomic(self.gpa, self.io, ref_path, json_bytes);
    }

    pub fn getCoordRef(self: *CacheStore, gpa: Allocator, coord_key: []const u8) !?CoordRef {
        const ref_path = try self.coordRefPathAlloc(gpa, coord_key);
        defer gpa.free(ref_path);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const raw = fs_util.readFileAlloc(gpa, self.io, ref_path, 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer gpa.free(raw);

        const parsed = std.json.parseFromSlice(JsonCoordRef, gpa, raw, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();

        if (parsed.value.sha256.len != 64) return null;
        var sha: [64]u8 = undefined;
        @memcpy(&sha, parsed.value.sha256);

        const blob_path = try self.blobPathAlloc(gpa, &sha);
        defer gpa.free(blob_path);
        const st = fs_util.statFile(self.io, blob_path) catch {
            fs_util.deleteFileIfExists(self.io, ref_path) catch {};
            return null;
        };
        if (st.kind != .file or st.size != parsed.value.size) {
            fs_util.deleteFileIfExists(self.io, ref_path) catch {};
            return null;
        }

        try self.pinLocked(&sha);
        self.idx.recordHit(&sha, self.nowSeconds(), false);

        return .{
            .coord_key = try gpa.dupe(u8, parsed.value.coord_key),
            .sha256 = sha,
            .size = parsed.value.size,
            .source_url = try gpa.dupe(u8, parsed.value.source_url),
        };
    }

    pub fn readBlobAlloc(self: *CacheStore, gpa: Allocator, sha256_hex: []const u8, max_bytes: usize) ![]u8 {
        const blob_path = try self.blobPathAlloc(gpa, sha256_hex);
        defer gpa.free(blob_path);
        self.mutex.lockUncancelable(self.io);
        try self.pinLocked(sha256_hex);
        self.idx.recordHit(sha256_hex, self.nowSeconds(), false);
        self.mutex.unlock(self.io);
        return fs_util.readFileAlloc(gpa, self.io, blob_path, max_bytes);
    }

    pub fn putAction(
        self: *CacheStore,
        task_name: []const u8,
        action_key_hex: *const [64]u8,
        outputs: []const ActionOutput,
    ) !void {
        const act_path = try self.actionPathAlloc(self.gpa, action_key_hex);
        defer self.gpa.free(act_path);

        var json_outputs = try self.gpa.alloc(JsonActionOutput, outputs.len);
        defer self.gpa.free(json_outputs);
        for (outputs, 0..) |*o, i| {
            json_outputs[i] = .{
                .rel_path = o.rel_path,
                .sha256 = &o.sha256,
                .size = o.size,
            };
        }

        const payload: JsonAction = .{
            .task_name = task_name,
            .action_key = action_key_hex,
            .created_at_s = self.nowSeconds(),
            .outputs = json_outputs,
        };
        const json_bytes = try std.json.Stringify.valueAlloc(self.gpa, payload, .{ .whitespace = .indent_2 });
        defer self.gpa.free(json_bytes);

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            try fs_util.writeFileAtomic(self.gpa, self.io, act_path, json_bytes);
        }
        if (self.remote) |remote| {
            if (remote.push and !self.remote_down.load(.monotonic)) self.pushRemote(remote, action_key_hex, json_bytes, outputs) catch |err| self.dropRemote(err);
        }
    }

    pub fn getAction(self: *CacheStore, gpa: Allocator, action_key_hex: *const [64]u8) !?ActionRecord {
        const act_path = try self.actionPathAlloc(gpa, action_key_hex);
        defer gpa.free(act_path);

        if (self.remote) |remote| {
            if (!self.remote_down.load(.monotonic) and !fs_util.fileExists(self.io, act_path)) {
                self.fetchRemote(remote, action_key_hex, act_path) catch |err| self.dropRemote(err);
            }
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const raw = fs_util.readFileAlloc(gpa, self.io, act_path, 16 * 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer gpa.free(raw);

        const parsed = std.json.parseFromSlice(JsonAction, gpa, raw, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();

        if (parsed.value.action_key.len != 64) return null;

        // Verify ALL output blobs exist before accepting cache hit
        for (parsed.value.outputs) |o| {
            if (o.sha256.len != 64) {
                fs_util.deleteFileIfExists(self.io, act_path) catch {};
                return null;
            }
            const bp = try self.blobPathAlloc(gpa, o.sha256);
            defer gpa.free(bp);
            const st = fs_util.statFile(self.io, bp) catch {
                fs_util.deleteFileIfExists(self.io, act_path) catch {};
                return null;
            };
            if (st.kind != .file or st.size != o.size) {
                fs_util.deleteFileIfExists(self.io, act_path) catch {};
                return null;
            }
        }

        const out_list = try gpa.alloc(OwnedActionOutput, parsed.value.outputs.len);
        var filled: usize = 0;
        errdefer {
            for (out_list[0..filled]) |item| gpa.free(item.rel_path);
            gpa.free(out_list);
        }

        const now_s = self.nowSeconds();
        for (parsed.value.outputs, 0..) |o, i| {
            var sha: [64]u8 = undefined;
            @memcpy(&sha, o.sha256);
            try self.pinLocked(&sha);
            self.idx.recordHit(&sha, now_s, false);
            out_list[i] = .{
                .rel_path = try gpa.dupe(u8, o.rel_path),
                .sha256 = sha,
                .size = o.size,
            };
            filled += 1;
        }

        var ak: [64]u8 = undefined;
        @memcpy(&ak, parsed.value.action_key);
        return .{
            .task_name = try gpa.dupe(u8, parsed.value.task_name),
            .action_key = ak,
            .outputs = out_list,
            .created_at_s = parsed.value.created_at_s,
        };
    }

    /// Materializes a verified ActionRecord's outputs into `output_root` cleanly.
    pub fn materializeAction(self: *CacheStore, gpa: Allocator, action: *const ActionRecord, output_root: []const u8) !void {
        try fs_util.deleteTreeIfExists(self.io, output_root);
        try fs_util.createDirPath(self.io, output_root);

        for (action.outputs) |out| {
            const blob_path = try self.blobPathAlloc(gpa, &out.sha256);
            defer gpa.free(blob_path);
            const dest_path = try fs_util.resolvePath(gpa, output_root, out.rel_path);
            defer gpa.free(dest_path);
            try fs_util.copyFileCreatingParents(self.io, blob_path, dest_path);
        }
    }

    pub fn stats(self: *CacheStore) CacheStats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.idx.stats();
    }

    pub fn setMaxBytes(self: *CacheStore, max_bytes: u64) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.idx.max_bytes = max_bytes;
        try self.saveIndexLocked();
    }

    pub fn listBlobs(self: *CacheStore, gpa: Allocator) ![]ListedBlob {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var items = try gpa.alloc(ListedBlob, self.idx.entries.count());
        var i: usize = 0;
        var it = self.idx.entries.iterator();
        while (it.next()) |kv| {
            var sha: [64]u8 = undefined;
            @memcpy(&sha, kv.key_ptr.*[0..64]);
            items[i] = .{
                .sha256 = sha,
                .meta = kv.value_ptr.*,
                .pinned = self.pinned.contains(kv.key_ptr.*),
            };
            i += 1;
        }
        std.mem.sort(ListedBlob, items, {}, struct {
            fn lessThan(_: void, a: ListedBlob, b: ListedBlob) bool {
                if (a.meta.last_access_s != b.meta.last_access_s) {
                    return a.meta.last_access_s < b.meta.last_access_s;
                }
                return std.mem.order(u8, &a.sha256, &b.sha256) == .lt;
            }
        }.lessThan);
        return items;
    }

    pub fn evictToLimit(self: *CacheStore, target_bytes: u64) !EvictResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const res = try self.evictLocked(target_bytes);
        try self.saveIndexLocked();
        return res;
    }

    fn evictLocked(self: *CacheStore, target_bytes: u64) !EvictResult {
        if (self.idx.total_bytes <= target_bytes) {
            return .{
                .evicted_count = 0,
                .bytes_freed = 0,
                .remaining_bytes = self.idx.total_bytes,
                .dangling_actions_removed = 0,
            };
        }

        const Candidate = struct {
            key: []const u8,
            size: u64,
            last_access_s: i64,
            hits: u64,
        };

        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(self.gpa);

        var it = self.idx.entries.iterator();
        while (it.next()) |kv| {
            if (self.pinned.contains(kv.key_ptr.*)) continue;
            try candidates.append(self.gpa, .{
                .key = kv.key_ptr.*,
                .size = kv.value_ptr.size,
                .last_access_s = kv.value_ptr.last_access_s,
                .hits = kv.value_ptr.hits,
            });
        }

        std.mem.sort(Candidate, candidates.items, {}, struct {
            fn lessThan(_: void, a: Candidate, b: Candidate) bool {
                if (a.last_access_s != b.last_access_s) return a.last_access_s < b.last_access_s;
                if (a.hits != b.hits) return a.hits < b.hits;
                return std.mem.order(u8, a.key, b.key) == .lt;
            }
        }.lessThan);

        // Copy keys first because removeEntry frees the key inside idx
        var to_evict: std.ArrayList([]u8) = .empty;
        defer {
            for (to_evict.items) |k| self.gpa.free(k);
            to_evict.deinit(self.gpa);
        }

        var projected_bytes = self.idx.total_bytes;
        for (candidates.items) |c| {
            if (projected_bytes <= target_bytes) break;
            try to_evict.append(self.gpa, try self.gpa.dupe(u8, c.key));
            projected_bytes -|= c.size;
        }

        var evicted_count: usize = 0;
        var bytes_freed: u64 = 0;
        for (to_evict.items) |key| {
            const bp = try self.blobPathAlloc(self.gpa, key);
            defer self.gpa.free(bp);
            const jp = try self.jarViewPathAlloc(self.gpa, key);
            defer self.gpa.free(jp);

            fs_util.deleteFileIfExists(self.io, bp) catch {};
            fs_util.deleteFileIfExists(self.io, jp) catch {};

            if (self.idx.removeEntry(key)) |removed| {
                evicted_count += 1;
                bytes_freed += removed.size;
            }
        }

        const dangling = if (evicted_count > 0) try self.pruneDanglingActionsLocked() else 0;

        return .{
            .evicted_count = evicted_count,
            .bytes_freed = bytes_freed,
            .remaining_bytes = self.idx.total_bytes,
            .dangling_actions_removed = dangling,
        };
    }

    fn pruneDanglingActionsLocked(self: *CacheStore) !usize {
        const actions_dir = try fs_util.path.join(self.gpa, &.{ self.root_dir, "actions" });
        defer self.gpa.free(actions_dir);

        const files = try fs_util.collectFilesSorted(self.gpa, self.io, actions_dir, ".json");
        defer fs_util.freeStringList(self.gpa, files);

        var removed_count: usize = 0;
        for (files) |rel| {
            const full = try fs_util.path.join(self.gpa, &.{ actions_dir, rel });
            defer self.gpa.free(full);

            const raw = fs_util.readFileAlloc(self.gpa, self.io, full, 16 * 1024 * 1024) catch continue;
            defer self.gpa.free(raw);

            const parsed = std.json.parseFromSlice(JsonAction, self.gpa, raw, .{
                .ignore_unknown_fields = true,
            }) catch {
                fs_util.deleteFileIfExists(self.io, full) catch {};
                removed_count += 1;
                continue;
            };
            defer parsed.deinit();

            var valid = true;
            for (parsed.value.outputs) |o| {
                if (o.sha256.len != 64 or !self.idx.entries.contains(o.sha256)) {
                    valid = false;
                    break;
                }
            }
            if (!valid) {
                fs_util.deleteFileIfExists(self.io, full) catch {};
                removed_count += 1;
            }
        }
        return removed_count;
    }

    pub fn verify(self: *CacheStore, repair: bool) !VerifyReport {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var report: VerifyReport = .{};
        const blobs_root = try fs_util.path.join(self.gpa, &.{ self.root_dir, "blobs", "sha256" });
        defer self.gpa.free(blobs_root);

        const disk_files = try fs_util.collectFilesSorted(self.gpa, self.io, blobs_root, null);
        defer fs_util.freeStringList(self.gpa, disk_files);

        var valid_disk = std.StringHashMap(u64).init(self.gpa);
        defer {
            var vit = valid_disk.keyIterator();
            while (vit.next()) |k| self.gpa.free(k.*);
            valid_disk.deinit();
        }

        for (disk_files) |rel| {
            // Skip stray temp files
            if (std.mem.indexOf(u8, rel, ".tmp.") != null) {
                if (repair) {
                    const tmp_full = try fs_util.path.join(self.gpa, &.{ blobs_root, rel });
                    defer self.gpa.free(tmp_full);
                    fs_util.deleteFileIfExists(self.io, tmp_full) catch {};
                }
                continue;
            }

            const base = fs_util.path.basename(rel);
            const full = try fs_util.path.join(self.gpa, &.{ blobs_root, rel });
            defer self.gpa.free(full);

            report.checked_blobs += 1;
            const hr = hash.sha256FileWithSize(self.io, full) catch {
                report.corrupted_blobs += 1;
                if (repair) {
                    fs_util.deleteFileIfExists(self.io, full) catch {};
                    report.repaired_entries += 1;
                }
                continue;
            };

            if (base.len != 64 or !std.mem.eql(u8, base, &hr.hex)) {
                report.corrupted_blobs += 1;
                if (repair) {
                    fs_util.deleteFileIfExists(self.io, full) catch {};
                    if (base.len == 64) {
                        const jp = try self.jarViewPathAlloc(self.gpa, base);
                        defer self.gpa.free(jp);
                        fs_util.deleteFileIfExists(self.io, jp) catch {};
                        _ = self.idx.removeEntry(base);
                    }
                    report.repaired_entries += 1;
                }
                continue;
            }

            if (self.idx.entries.get(base)) |meta| {
                if (meta.size != hr.size) {
                    report.corrupted_blobs += 1;
                    if (repair) {
                        try self.idx.putEntry(base, .{
                            .size = hr.size,
                            .last_access_s = meta.last_access_s,
                            .hits = meta.hits,
                            .kind = meta.kind,
                        });
                        report.repaired_entries += 1;
                    }
                    continue;
                }
                report.total_valid_bytes += hr.size;
            } else {
                report.orphaned_blobs += 1;
                if (repair) {
                    try self.idx.putEntry(base, .{
                        .size = hr.size,
                        .last_access_s = self.nowSeconds(),
                        .hits = 1,
                        .kind = .artifact,
                    });
                    report.repaired_entries += 1;
                }
                report.total_valid_bytes += hr.size;
            }

            const kcopy = try self.gpa.dupe(u8, base);
            errdefer self.gpa.free(kcopy);
            try valid_disk.put(kcopy, hr.size);
        }

        // Check for missing blobs that are in index but missing on disk
        var missing_keys: std.ArrayList([]u8) = .empty;
        defer {
            for (missing_keys.items) |k| self.gpa.free(k);
            missing_keys.deinit(self.gpa);
        }

        var it = self.idx.entries.keyIterator();
        while (it.next()) |k| {
            if (!valid_disk.contains(k.*)) {
                report.missing_blobs += 1;
                if (repair) {
                    try missing_keys.append(self.gpa, try self.gpa.dupe(u8, k.*));
                }
            }
        }

        if (repair) {
            for (missing_keys.items) |k| {
                const jp = try self.jarViewPathAlloc(self.gpa, k);
                defer self.gpa.free(jp);
                fs_util.deleteFileIfExists(self.io, jp) catch {};
                _ = self.idx.removeEntry(k);
                report.repaired_entries += 1;
            }
            _ = try self.pruneDanglingActionsLocked();
            try self.saveIndexLocked();
        }

        return report;
    }

    pub fn clean(self: *CacheStore) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for ([_][]const u8{ "blobs", "jars", "coords", "actions", "tool-cache" }) |sub| {
            const p = try fs_util.path.join(self.gpa, &.{ self.root_dir, sub });
            defer self.gpa.free(p);
            try fs_util.deleteTreeIfExists(self.io, p);
        }
        try fs_util.deleteFileIfExists(self.io, self.index_path);
        self.idx.clear();
        var pit = self.pinned.keyIterator();
        while (pit.next()) |k| self.gpa.free(k.*);
        self.pinned.clearRetainingCapacity();
    }
};

test "CacheStore deduplicates identical artifacts and serves zero-copy jar view" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const cache_dir = try fs_util.path.join(gpa, &.{ base, "cas" });
    defer gpa.free(cache_dir);

    var cas = try CacheStore.init(gpa, io, cache_dir, 1024 * 1024);
    defer cas.deinit();

    const r1 = try cas.putBytes("PK\x03\x04dummy-jar-payload", .dep);
    try testing.expect(!r1.deduplicated);

    const r2 = try cas.putBytes("PK\x03\x04dummy-jar-payload", .dep);
    try testing.expect(r2.deduplicated);
    try testing.expectEqualStrings(&r1.sha256, &r2.sha256);

    const jar_view = try cas.ensureJarView(gpa, &r1.sha256);
    defer gpa.free(jar_view);
    try testing.expect(std.mem.endsWith(u8, jar_view, ".jar"));
    try testing.expect(fs_util.fileExists(io, jar_view));

    const st = cas.stats();
    try testing.expectEqual(@as(usize, 1), st.entry_count);
    try testing.expectEqual(@as(u64, 1), st.dedup_hits);
    try testing.expectEqual(@as(u64, r1.size), st.total_bytes);
    try testing.expectEqual(@as(u64, r1.size * 2), st.logical_bytes);
}

test "CacheStore bounded eviction protects pinned blobs and invalidates dangling actions" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const cache_dir = try fs_util.path.join(gpa, &.{ base, "cas" });
    defer gpa.free(cache_dir);

    const ak = hash.sha256Bytes("action-one");
    var blob_a_sha: [64]u8 = undefined;

    var payload_a: [200]u8 = undefined;
    @memset(&payload_a, 'A');
    var payload_b: [200]u8 = undefined;
    @memset(&payload_b, 'B');

    // Session 1: write blob A and action referencing A
    {
        var cas = try CacheStore.init(gpa, io, cache_dir, 1024 * 1024);
        defer cas.deinit();

        const ra = try cas.putBytes(&payload_a, .artifact);
        blob_a_sha = ra.sha256;
        try cas.putAction(":app:compile", &ak, &.{.{
            .rel_path = "Main.class",
            .sha256 = ra.sha256,
            .size = ra.size,
        }});
    }

    // Session 2: pin blob B while evicting down to 250 bytes -> A must be evicted and action invalidated!
    {
        var cas = try CacheStore.init(gpa, io, cache_dir, 250);
        defer cas.deinit();

        const rb = try cas.putBytes(&payload_b, .artifact);
        try testing.expect(cas.hasValidBlob(&rb.sha256));
        try testing.expect(!cas.hasValidBlob(&blob_a_sha));

        const act = try cas.getAction(gpa, &ak);
        try testing.expect(act == null);
    }
}

test "CacheStore verify detects corruption and repairs index" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const cache_dir = try fs_util.path.join(gpa, &.{ base, "cas" });
    defer gpa.free(cache_dir);

    var cas = try CacheStore.init(gpa, io, cache_dir, 1024 * 1024);
    defer cas.deinit();

    const r = try cas.putBytes("authentic-content", .artifact);
    const bp = try cas.blobPathAlloc(gpa, &r.sha256);
    defer gpa.free(bp);

    // Corrupt blob on disk
    try fs_util.writeFileAtomic(gpa, io, bp, "tampered-content!");

    const rep1 = try cas.verify(false);
    try testing.expectEqual(@as(usize, 1), rep1.corrupted_blobs);

    const rep2 = try cas.verify(true);
    try testing.expectEqual(@as(usize, 1), rep2.corrupted_blobs);
    try testing.expect(rep2.repaired_entries >= 1);
    try testing.expect(!cas.hasValidBlob(&r.sha256));
}

test "a remote record cannot write outside its output folder" {
    try std.testing.expect(isInside("classes/a/B.class"));
    for ([_][]const u8{ "", "/etc/passwd", "../x", "a/../../x", "a\\b" }) |bad| try std.testing.expect(!isInside(bad));
}
