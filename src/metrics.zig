const std = @import("std");
const progress = @import("progress.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const TaskStatus = enum {
    executed,
    up_to_date,
    from_cache,
    failed,
    skipped,

    pub fn label(self: TaskStatus) []const u8 {
        return switch (self) {
            .executed => "EXECUTED",
            .up_to_date => "UP-TO-DATE",
            .from_cache => "FROM-CACHE",
            .failed => "FAILED",
            .skipped => "SKIPPED",
        };
    }
};

pub const TaskMetric = struct {
    task_name: []const u8,
    status: TaskStatus,
    duration_ms: i64,
    cache_hit: bool,
    action_key: ?[64]u8 = null,
};

pub const RusageSnapshot = struct {
    self_peak_rss_bytes: u64 = 0,
    children_peak_rss_bytes: u64 = 0,
    self_user_ms: i64 = 0,
    self_sys_ms: i64 = 0,
    children_user_ms: i64 = 0,
    children_sys_ms: i64 = 0,
    inblock: i64 = 0,
    oublock: i64 = 0,

    pub fn capture() RusageSnapshot {
        if (builtin.os.tag != .macos and builtin.os.tag != .linux) {
            return .{};
        }
        const ru_self = std.posix.getrusage(std.posix.rusage.SELF);
        const ru_child = std.posix.getrusage(std.posix.rusage.CHILDREN);
        // On Darwin/macOS ru_maxrss is in bytes; on Linux it is in KiB.
        const rss_scale: u64 = if (builtin.os.tag == .linux) 1024 else 1;
        return .{
            .self_peak_rss_bytes = @as(u64, @intCast(@max(0, ru_self.maxrss))) * rss_scale,
            .children_peak_rss_bytes = @as(u64, @intCast(@max(0, ru_child.maxrss))) * rss_scale,
            .self_user_ms = timevalToMs(ru_self.utime),
            .self_sys_ms = timevalToMs(ru_self.stime),
            .children_user_ms = timevalToMs(ru_child.utime),
            .children_sys_ms = timevalToMs(ru_child.stime),
            .inblock = @as(i64, @intCast(ru_self.inblock + ru_child.inblock)),
            .oublock = @as(i64, @intCast(ru_self.oublock + ru_child.oublock)),
        };
    }
};

fn timevalToMs(tv: anytype) i64 {
    return @as(i64, @intCast(tv.sec)) * 1000 + @divTrunc(@as(i64, @intCast(tv.usec)), 1000);
}

pub const BuildMetrics = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    start_ts: Io.Timestamp,
    end_ts: ?Io.Timestamp = null,
    tasks: std.ArrayList(TaskMetric) = .empty,
    owned_names: std.ArrayList([]u8) = .empty,

    cache_hits: usize = 0,
    cache_misses: usize = 0,
    up_to_date_count: usize = 0,
    executed_count: usize = 0,
    failed_count: usize = 0,
    skipped_count: usize = 0,
    blobs_deduplicated: usize = 0,
    bytes_dedup_saved: u64 = 0,
    bytes_downloaded: u64 = 0,
    bytes_written_cache: u64 = 0,
    peak_scratch_bytes: u64 = 0,
    persistent_disk_bytes: u64 = 0,
    storage_mode: []const u8 = "persistent-cas",
    processes_spawned: usize = 0,
    deps_resolved_count: usize = 0,
    deps_from_cache_count: usize = 0,
    rusage: RusageSnapshot = .{},

    pub fn init(gpa: Allocator, io: Io) BuildMetrics {
        return .{
            .gpa = gpa,
            .io = io,
            .start_ts = Io.Clock.awake.now(io),
        };
    }

    pub fn deinit(self: *BuildMetrics) void {
        for (self.owned_names.items) |n| self.gpa.free(n);
        self.owned_names.deinit(self.gpa);
        self.tasks.deinit(self.gpa);
    }

    pub fn recordTask(
        self: *BuildMetrics,
        task_name: []const u8,
        status: TaskStatus,
        duration_ms: i64,
        action_key: ?[64]u8,
    ) !void {
        progress.finished(task_name, status, duration_ms);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const name_copy = try self.gpa.dupe(u8, task_name);
        errdefer self.gpa.free(name_copy);
        try self.owned_names.append(self.gpa, name_copy);

        const is_cache_hit = status == .from_cache;
        try self.tasks.append(self.gpa, .{
            .task_name = name_copy,
            .status = status,
            .duration_ms = duration_ms,
            .cache_hit = is_cache_hit,
            .action_key = action_key,
        });

        switch (status) {
            .executed => {
                self.executed_count += 1;
                self.cache_misses += 1;
            },
            .up_to_date => self.up_to_date_count += 1,
            .from_cache => {
                self.cache_hits += 1;
            },
            .failed => self.failed_count += 1,
            .skipped => self.skipped_count += 1,
        }
    }

    pub fn recordProcessSpawn(self: *BuildMetrics) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.processes_spawned += 1;
    }

    pub fn recordDownload(self: *BuildMetrics, bytes: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.bytes_downloaded += bytes;
    }

    pub fn recordDeduplication(self: *BuildMetrics, bytes_saved: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.blobs_deduplicated += 1;
        self.bytes_dedup_saved += bytes_saved;
    }

    pub fn recordCacheWrite(self: *BuildMetrics, bytes: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.bytes_written_cache += bytes;
    }

    pub fn recordScratchBytes(self: *BuildMetrics, bytes: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (bytes > self.peak_scratch_bytes) {
            self.peak_scratch_bytes = bytes;
        }
    }

    pub fn finish(self: *BuildMetrics) void {
        self.end_ts = Io.Clock.awake.now(self.io);
        self.rusage = RusageSnapshot.capture();
    }

    pub fn wallDurationMs(self: *const BuildMetrics) i64 {
        const end = self.end_ts orelse Io.Clock.awake.now(self.io);
        return self.start_ts.durationTo(end).toMilliseconds();
    }

    pub fn writeSummary(self: *const BuildMetrics, w: *Io.Writer) !void {
        const wall_ms = self.wallDurationMs();
        const self_rss_mb = @as(f64, @floatFromInt(self.rusage.self_peak_rss_bytes)) / (1024.0 * 1024.0);
        const child_rss_mb = @as(f64, @floatFromInt(self.rusage.children_peak_rss_bytes)) / (1024.0 * 1024.0);
        const cpu_self_ms = self.rusage.self_user_ms + self.rusage.self_sys_ms;
        const cpu_child_ms = self.rusage.children_user_ms + self.rusage.children_sys_ms;

        try w.writeAll("\n=== Eldrag Build Metrics ===\n");
        try w.print("Wall time         : {d} ms\n", .{wall_ms});
        try w.print(
            "Tasks             : {d} total ({d} executed, {d} from-cache, {d} up-to-date, {d} failed, {d} skipped)\n",
            .{
                self.tasks.items.len,
                self.executed_count,
                self.cache_hits,
                self.up_to_date_count,
                self.failed_count,
                self.skipped_count,
            },
        );
        try w.print("Processes spawned : {d}\n", .{self.processes_spawned});
        try w.print("Eldrag Peak RSS   : {d:.2} MiB\n", .{self_rss_mb});
        try w.print("Child Peak RSS    : {d:.2} MiB\n", .{child_rss_mb});
        try w.print("CPU time (self)   : {d} ms (user {d} ms, sys {d} ms)\n", .{
            cpu_self_ms,
            self.rusage.self_user_ms,
            self.rusage.self_sys_ms,
        });
        try w.print("CPU time (child)  : {d} ms (user {d} ms, sys {d} ms)\n", .{
            cpu_child_ms,
            self.rusage.children_user_ms,
            self.rusage.children_sys_ms,
        });
        try w.print("Downloaded        : {d} bytes\n", .{self.bytes_downloaded});
        try w.print("Cache written     : {d} bytes ({d} dedup hits, {d} bytes saved)\n", .{
            self.bytes_written_cache,
            self.blobs_deduplicated,
            self.bytes_dedup_saved,
        });
        try w.print("Storage mode      : {s} (peak scratch {d:.2} MiB, persistent disk {d} bytes)\n", .{
            self.storage_mode,
            @as(f64, @floatFromInt(self.peak_scratch_bytes)) / (1024.0 * 1024.0),
            self.persistent_disk_bytes,
        });
        try w.print("Dependencies      : {d} resolved ({d} from CAS)\n", .{
            self.deps_resolved_count,
            self.deps_from_cache_count,
        });
    }

    pub const JsonTask = struct {
        name: []const u8,
        status: []const u8,
        duration_ms: i64,
        cache_hit: bool,
    };

    pub const JsonReport = struct {
        wall_duration_ms: i64,
        executed: usize,
        from_cache: usize,
        up_to_date: usize,
        failed: usize,
        skipped: usize,
        processes_spawned: usize,
        self_peak_rss_bytes: u64,
        children_peak_rss_bytes: u64,
        self_user_ms: i64,
        self_sys_ms: i64,
        children_user_ms: i64,
        children_sys_ms: i64,
        inblock: i64,
        oublock: i64,
        bytes_downloaded: u64,
        bytes_written_cache: u64,
        peak_scratch_bytes: u64,
        persistent_disk_bytes: u64,
        storage_mode: []const u8,
        blobs_deduplicated: usize,
        bytes_dedup_saved: u64,
        deps_resolved: usize,
        deps_from_cache: usize,
        tasks: []const JsonTask,
    };

    pub fn toJsonAlloc(self: *const BuildMetrics, gpa: Allocator) ![]u8 {
        var json_tasks = try gpa.alloc(JsonTask, self.tasks.items.len);
        defer gpa.free(json_tasks);
        for (self.tasks.items, 0..) |t, i| {
            json_tasks[i] = .{
                .name = t.task_name,
                .status = t.status.label(),
                .duration_ms = t.duration_ms,
                .cache_hit = t.cache_hit,
            };
        }
        const report: JsonReport = .{
            .wall_duration_ms = self.wallDurationMs(),
            .executed = self.executed_count,
            .from_cache = self.cache_hits,
            .up_to_date = self.up_to_date_count,
            .failed = self.failed_count,
            .skipped = self.skipped_count,
            .processes_spawned = self.processes_spawned,
            .self_peak_rss_bytes = self.rusage.self_peak_rss_bytes,
            .children_peak_rss_bytes = self.rusage.children_peak_rss_bytes,
            .self_user_ms = self.rusage.self_user_ms,
            .self_sys_ms = self.rusage.self_sys_ms,
            .children_user_ms = self.rusage.children_user_ms,
            .children_sys_ms = self.rusage.children_sys_ms,
            .inblock = self.rusage.inblock,
            .oublock = self.rusage.oublock,
            .bytes_downloaded = self.bytes_downloaded,
            .bytes_written_cache = self.bytes_written_cache,
            .peak_scratch_bytes = self.peak_scratch_bytes,
            .persistent_disk_bytes = self.persistent_disk_bytes,
            .storage_mode = self.storage_mode,
            .blobs_deduplicated = self.blobs_deduplicated,
            .bytes_dedup_saved = self.bytes_dedup_saved,
            .deps_resolved = self.deps_resolved_count,
            .deps_from_cache = self.deps_from_cache_count,
            .tasks = json_tasks,
        };
        return std.json.Stringify.valueAlloc(gpa, report, .{ .whitespace = .indent_2 });
    }
};

test "BuildMetrics records task stats and serializes JSON" {
    const testing = std.testing;
    var m = BuildMetrics.init(testing.allocator, testing.io);
    defer m.deinit();

    try m.recordTask(":app:compileJava", .executed, 42, null);
    try m.recordTask(":app:jar", .from_cache, 2, null);
    m.finish();

    try testing.expectEqual(@as(usize, 1), m.executed_count);
    try testing.expectEqual(@as(usize, 1), m.cache_hits);

    const json = try m.toJsonAlloc(testing.allocator);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\":app:compileJava\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"FROM-CACHE\"") != null);
}
