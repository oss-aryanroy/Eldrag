const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");

/// Files modified within this window are always re-hashed to avoid coarse filesystem mtime collisions.
pub const mtime_quantum_ns: i96 = 2 * std.time.ns_per_s;

pub const StatEntry = struct {
    size: u64,
    mtime_ns: i64,
    sha256: [64]u8,
};

const JsonStatEntry = struct {
    path: []const u8,
    size: u64,
    mtime_ns: i64,
    sha256: []const u8,
};

const JsonStatFile = struct {
    version: u32 = 1,
    entries: []const JsonStatEntry,
};

pub const StatCache = struct {
    gpa: Allocator,
    io: Io,
    file_path: []u8,
    mutex: Io.Mutex = .init,
    entries: std.StringHashMap(StatEntry),
    dirty: bool = false,

    pub fn load(gpa: Allocator, io: Io, file_path: []const u8) !StatCache {
        var sc: StatCache = .{
            .gpa = gpa,
            .io = io,
            .file_path = try gpa.dupe(u8, file_path),
            .entries = std.StringHashMap(StatEntry).init(gpa),
        };
        errdefer sc.deinit();

        const raw = fs_util.readFileAlloc(gpa, io, file_path, 32 * 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return sc,
            else => return err,
        };
        defer gpa.free(raw);

        const parsed = std.json.parseFromSlice(JsonStatFile, gpa, raw, .{
            .ignore_unknown_fields = true,
        }) catch return sc;
        defer parsed.deinit();

        for (parsed.value.entries) |e| {
            if (e.sha256.len != 64) continue;
            var sha: [64]u8 = undefined;
            @memcpy(&sha, e.sha256);
            const k = try gpa.dupe(u8, e.path);
            errdefer gpa.free(k);
            try sc.entries.put(k, .{
                .size = e.size,
                .mtime_ns = e.mtime_ns,
                .sha256 = sha,
            });
        }
        return sc;
    }

    pub fn deinit(self: *StatCache) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.entries.deinit();
        self.gpa.free(self.file_path);
    }

    pub fn save(self: *StatCache) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.dirty) return;

        var list = try self.gpa.alloc(JsonStatEntry, self.entries.count());
        defer self.gpa.free(list);

        var i: usize = 0;
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            list[i] = .{
                .path = kv.key_ptr.*,
                .size = kv.value_ptr.size,
                .mtime_ns = kv.value_ptr.mtime_ns,
                .sha256 = &kv.value_ptr.sha256,
            };
            i += 1;
        }

        const payload: JsonStatFile = .{ .entries = list };
        const bytes = try std.json.Stringify.valueAlloc(self.gpa, payload, .{ .whitespace = .indent_2 });
        defer self.gpa.free(bytes);
        try fs_util.writeFileAtomic(self.gpa, self.io, self.file_path, bytes);
        self.dirty = false;
    }

    pub fn hashFile(self: *StatCache, abs_path: []const u8) ![64]u8 {
        const st = try fs_util.statFile(self.io, abs_path);
        const mtime_ns_raw = st.mtime.toNanoseconds();
        const mtime_ns: i64 = @intCast(std.math.clamp(mtime_ns_raw, std.math.minInt(i64), std.math.maxInt(i64)));
        const now_ns = Io.Clock.real.now(self.io).toNanoseconds();

        const within_quantum = (now_ns - mtime_ns_raw) < mtime_quantum_ns;

        if (!within_quantum) {
            self.mutex.lockUncancelable(self.io);
            const cached = self.entries.get(abs_path);
            self.mutex.unlock(self.io);

            if (cached) |c| {
                if (c.size == st.size and c.mtime_ns == mtime_ns) {
                    return c.sha256;
                }
            }
        }

        const digest = try hash.sha256File(self.io, abs_path);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.entries.getPtr(abs_path)) |existing| {
            existing.* = .{
                .size = st.size,
                .mtime_ns = mtime_ns,
                .sha256 = digest,
            };
        } else {
            const k = try self.gpa.dupe(u8, abs_path);
            errdefer self.gpa.free(k);
            try self.entries.put(k, .{
                .size = st.size,
                .mtime_ns = mtime_ns,
                .sha256 = digest,
            });
        }
        self.dirty = true;
        return digest;
    }
};

pub const InputFileRef = struct {
    rel_path: []const u8,
    abs_path: []const u8,
};

pub const ActionKeyInputs = struct {
    task_name: []const u8,
    tool_version: []const u8,
    flags: []const []const u8 = &.{},
    script_hashes: []const [64]u8 = &.{},
    input_files: []const InputFileRef = &.{},
    dep_hashes: []const [64]u8 = &.{},
    extra_strings: []const []const u8 = &.{},
};

/// Computes a deterministic SHA-256 action key over all task inputs, configuration,
/// tool versions, build script digests, and upstream artifact digests.
pub fn computeActionKey(
    gpa: Allocator,
    stat_cache: *StatCache,
    inputs: ActionKeyInputs,
) ![64]u8 {
    var h = hash.Hasher.init();
    h.updateTag("eldrag-action-v1");
    h.updateStr(inputs.task_name);
    h.updateStr(inputs.tool_version);

    h.updateInt(u64, inputs.flags.len);
    for (inputs.flags) |flag| h.updateStr(flag);

    h.updateInt(u64, inputs.script_hashes.len);
    for (inputs.script_hashes) |sh| h.updateRaw(&sh);

    // Sort input files canonically by rel_path
    const sorted = try gpa.dupe(InputFileRef, inputs.input_files);
    defer gpa.free(sorted);
    std.mem.sort(InputFileRef, sorted, {}, struct {
        fn lessThan(_: void, a: InputFileRef, b: InputFileRef) bool {
            return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
        }
    }.lessThan);

    h.updateInt(u64, sorted.len);
    for (sorted) |ref| {
        const digest = try stat_cache.hashFile(ref.abs_path);
        h.updateFileHash(ref.rel_path, &digest);
    }

    h.updateInt(u64, inputs.dep_hashes.len);
    for (inputs.dep_hashes) |dh| h.updateRaw(&dh);

    h.updateInt(u64, inputs.extra_strings.len);
    for (inputs.extra_strings) |es| h.updateStr(es);

    return h.finalHex();
}

pub const OutputFileRecord = struct {
    rel_path: []const u8,
    sha256: [64]u8,
    size: u64,
};

pub const OwnedOutputRecord = struct {
    rel_path: []u8,
    sha256: [64]u8,
    size: u64,
};

const JsonTaskOutput = struct {
    rel_path: []const u8,
    sha256: []const u8,
    size: u64,
};

const JsonTaskState = struct {
    task_name: []const u8,
    action_key: []const u8,
    outputs: []const JsonTaskOutput,
};

/// Collects all files under `output_root` (sorted) along with their sizes and SHA-256 digests.
pub fn collectOutputsSnapshot(
    gpa: Allocator,
    io: Io,
    output_root: []const u8,
) ![]OwnedOutputRecord {
    const rel_files = try fs_util.collectFilesSorted(gpa, io, output_root, null);
    defer fs_util.freeStringList(gpa, rel_files);

    var recs = try gpa.alloc(OwnedOutputRecord, rel_files.len);
    var filled: usize = 0;
    errdefer {
        for (recs[0..filled]) |r| gpa.free(r.rel_path);
        gpa.free(recs);
    }

    for (rel_files, 0..) |rel, i| {
        const abs = try fs_util.resolvePath(gpa, output_root, rel);
        defer gpa.free(abs);
        const hr = try hash.sha256FileWithSize(io, abs);
        recs[i] = .{
            .rel_path = try gpa.dupe(u8, rel),
            .sha256 = hr.hex,
            .size = hr.size,
        };
        filled += 1;
    }
    return recs;
}

pub fn freeOutputSnapshot(gpa: Allocator, recs: []OwnedOutputRecord) void {
    for (recs) |r| gpa.free(r.rel_path);
    gpa.free(recs);
}

pub fn saveTaskState(
    gpa: Allocator,
    io: Io,
    state_path: []const u8,
    task_name: []const u8,
    action_key_hex: *const [64]u8,
    outputs: []const OutputFileRecord,
) !void {
    var json_outs = try gpa.alloc(JsonTaskOutput, outputs.len);
    defer gpa.free(json_outs);
    for (outputs, 0..) |*o, i| {
        json_outs[i] = .{
            .rel_path = o.rel_path,
            .sha256 = &o.sha256,
            .size = o.size,
        };
    }

    const payload: JsonTaskState = .{
        .task_name = task_name,
        .action_key = action_key_hex,
        .outputs = json_outs,
    };
    const bytes = try std.json.Stringify.valueAlloc(gpa, payload, .{ .whitespace = .indent_2 });
    defer gpa.free(bytes);
    try fs_util.writeFileAtomic(gpa, io, state_path, bytes);
}

/// Checks if a task's saved action key matches AND all recorded output files exist on disk
/// with identical size and SHA-256 hash. If `output_root` is null, `rel_path` is checked directly.
pub fn isTaskUpToDate(
    gpa: Allocator,
    io: Io,
    stat_cache: *StatCache,
    state_path: []const u8,
    expected_action_key: *const [64]u8,
    output_root: ?[]const u8,
) !bool {
    const raw = fs_util.readFileAlloc(gpa, io, state_path, 16 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer gpa.free(raw);

    const parsed = std.json.parseFromSlice(JsonTaskState, gpa, raw, .{
        .ignore_unknown_fields = true,
    }) catch return false;
    defer parsed.deinit();

    if (parsed.value.action_key.len != 64) return false;
    if (!std.mem.eql(u8, parsed.value.action_key, expected_action_key)) return false;

    for (parsed.value.outputs) |o| {
        if (o.sha256.len != 64) return false;
        const abs = if (output_root) |root|
            try fs_util.resolvePath(gpa, root, o.rel_path)
        else
            try gpa.dupe(u8, o.rel_path);
        defer gpa.free(abs);

        const st = fs_util.statFile(io, abs) catch return false;
        if (st.kind != .file or st.size != o.size) return false;

        const actual_sha = stat_cache.hashFile(abs) catch return false;
        if (!std.mem.eql(u8, &actual_sha, o.sha256)) return false;
    }

    return true;
}

test "StatCache mtime-quantum safety re-hashes recently modified files" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const stat_path = try fs_util.path.join(gpa, &.{ base, "stat-cache.json" });
    defer gpa.free(stat_path);
    const src_path = try fs_util.path.join(gpa, &.{ base, "Main.java" });
    defer gpa.free(src_path);

    var sc = try StatCache.load(gpa, io, stat_path);
    defer sc.deinit();

    try fs_util.writeFileAtomic(gpa, io, src_path, "class Main { int x = 1; }\n");
    const k1 = try computeActionKey(gpa, &sc, .{
        .task_name = ":app:compileJava",
        .tool_version = "javac 21",
        .input_files = &.{.{ .rel_path = "Main.java", .abs_path = src_path }},
    });

    // Immediate overwrite (same length, sub-second mtime quantum) MUST invalidate action key
    try fs_util.writeFileAtomic(gpa, io, src_path, "class Main { int x = 2; }\n");
    const k2 = try computeActionKey(gpa, &sc, .{
        .task_name = ":app:compileJava",
        .tool_version = "javac 21",
        .input_files = &.{.{ .rel_path = "Main.java", .abs_path = src_path }},
    });

    try testing.expect(!std.mem.eql(u8, &k1, &k2));
}

test "isTaskUpToDate detects output deletion and validates matching state" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const stat_path = try fs_util.path.join(gpa, &.{ base, "stat.json" });
    defer gpa.free(stat_path);
    const state_path = try fs_util.path.join(gpa, &.{ base, "state.json" });
    defer gpa.free(state_path);
    const out_root = try fs_util.path.join(gpa, &.{ base, "out" });
    defer gpa.free(out_root);
    const out_file = try fs_util.path.join(gpa, &.{ out_root, "Main.class" });
    defer gpa.free(out_file);

    var sc = try StatCache.load(gpa, io, stat_path);
    defer sc.deinit();

    try fs_util.writeFileAtomic(gpa, io, out_file, "CLASSBYTES");
    const snap = try collectOutputsSnapshot(gpa, io, out_root);
    defer freeOutputSnapshot(gpa, snap);

    var out_recs = try gpa.alloc(OutputFileRecord, snap.len);
    defer gpa.free(out_recs);
    for (snap, 0..) |s, i| {
        out_recs[i] = .{ .rel_path = s.rel_path, .sha256 = s.sha256, .size = s.size };
    }

    const ak = hash.sha256Bytes("key-1");
    try saveTaskState(gpa, io, state_path, ":app:compileJava", &ak, out_recs);

    try testing.expect(try isTaskUpToDate(gpa, io, &sc, state_path, &ak, out_root));

    // Delete output -> no longer up-to-date!
    try fs_util.deleteFileIfExists(io, out_file);
    try testing.expect(!try isTaskUpToDate(gpa, io, &sc, state_path, &ak, out_root));
}
