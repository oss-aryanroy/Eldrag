const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const metrics = @import("../metrics.zig");
const progress = @import("../progress.zig");
const dag = @import("dag.zig");

pub const TaskExecResult = struct {
    status: metrics.TaskStatus,
    error_msg: ?[]u8 = null,
    action_key: ?[64]u8 = null,
};

pub const TaskErrorRecord = struct {
    task_name: []u8,
    message: []u8,
};

pub const TaskRunnerFn = *const fn (ctx: *anyopaque, task_id: dag.TaskId) TaskExecResult;
pub const TaskDoneCallbackFn = *const fn (ctx: *anyopaque, task_id: dag.TaskId, status: metrics.TaskStatus, duration_ms: i64, err_msg: ?[]const u8) void;

pub const ScheduleOptions = struct {
    max_jobs: usize = 0, // 0 = auto CPU count
    keep_going: bool = false,
};

pub const ScheduleSummary = struct {
    gpa: Allocator,
    executed: usize = 0,
    up_to_date: usize = 0,
    from_cache: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    success: bool = true,
    errors: []TaskErrorRecord = &.{},

    pub fn deinit(self: *ScheduleSummary) void {
        for (self.errors) |e| {
            self.gpa.free(e.task_name);
            self.gpa.free(e.message);
        }
        self.gpa.free(self.errors);
    }
};

const NodeState = enum {
    outside,
    pending,
    running,
    done,
    skipped,
};

const SharedState = struct {
    gpa: Allocator,
    io: Io,
    graph: *const dag.TaskGraph,
    build_metrics: ?*metrics.BuildMetrics,
    runner_ctx: *anyopaque,
    runner_fn: TaskRunnerFn,
    done_cb: ?TaskDoneCallbackFn,
    keep_going: bool,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,

    node_state: []NodeState,
    in_degree: []usize,
    dependents: []std.ArrayList(dag.TaskId),
    ready_queue: std.ArrayList(dag.TaskId) = .empty,

    remaining: usize,
    in_flight: usize = 0,
    stop_scheduling: bool = false,

    summary_executed: usize = 0,
    summary_up_to_date: usize = 0,
    summary_from_cache: usize = 0,
    summary_failed: usize = 0,
    summary_skipped: usize = 0,
    errors: std.ArrayList(TaskErrorRecord) = .empty,

    fn markTaskSkippedLocked(self: *SharedState, tid: dag.TaskId) void {
        if (self.node_state[tid] != .pending) return;
        self.node_state[tid] = .skipped;
        self.remaining -= 1;
        self.summary_skipped += 1;
        const name = self.graph.nodes.items[tid].qualified_name;
        if (self.build_metrics) |m| {
            m.recordTask(name, .skipped, 0, null) catch {};
        }
        if (self.done_cb) |cb| {
            cb(self.runner_ctx, tid, .skipped, 0, null);
        }
    }

    fn skipTransitiveDependentsLocked(self: *SharedState, failed_tid: dag.TaskId) void {
        var q: std.ArrayList(dag.TaskId) = .empty;
        defer q.deinit(self.gpa);
        q.appendSlice(self.gpa, self.dependents[failed_tid].items) catch return;

        var idx: usize = 0;
        while (idx < q.items.len) : (idx += 1) {
            const dep_tid = q.items[idx];
            if (self.node_state[dep_tid] == .pending) {
                self.markTaskSkippedLocked(dep_tid);
                q.appendSlice(self.gpa, self.dependents[dep_tid].items) catch {};
            }
        }
    }

    fn skipAllPendingLocked(self: *SharedState) void {
        self.ready_queue.clearRetainingCapacity();
        for (self.node_state, 0..) |st, i| {
            if (st == .pending) {
                self.markTaskSkippedLocked(@intCast(i));
            }
        }
    }

    fn workerLoop(self: *SharedState) void {
        while (true) {
            var next_tid: ?dag.TaskId = null;

            self.mutex.lockUncancelable(self.io);
            while (true) {
                if (self.ready_queue.items.len > 0 and !self.stop_scheduling) {
                    const tid = self.ready_queue.orderedRemove(0);
                    if (self.node_state[tid] == .pending) {
                        self.node_state[tid] = .running;
                        self.in_flight += 1;
                        next_tid = tid;
                        break;
                    }
                    continue;
                }
                if (self.remaining == 0 or (self.stop_scheduling and self.ready_queue.items.len == 0)) {
                    break;
                }
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            self.mutex.unlock(self.io);

            const tid = next_tid orelse return;
            progress.started(self.graph.nodes.items[tid].qualified_name);
            const t0 = Io.Clock.awake.now(self.io);
            const res = self.runner_fn(self.runner_ctx, tid);
            const dur_ms = t0.untilNow(self.io, .awake).toMilliseconds();

            const task_name = self.graph.nodes.items[tid].qualified_name;
            if (self.build_metrics) |m| {
                m.recordTask(task_name, res.status, dur_ms, res.action_key) catch {};
            }

            self.mutex.lockUncancelable(self.io);
            self.in_flight -= 1;
            self.node_state[tid] = .done;
            self.remaining -= 1;

            switch (res.status) {
                .executed => self.summary_executed += 1,
                .up_to_date => self.summary_up_to_date += 1,
                .from_cache => self.summary_from_cache += 1,
                .skipped => self.summary_skipped += 1,
                .failed => self.summary_failed += 1,
            }

            if (self.done_cb) |cb| {
                cb(self.runner_ctx, tid, res.status, dur_ms, res.error_msg);
            }

            if (res.status == .failed) {
                const msg = res.error_msg orelse (self.gpa.dupe(u8, "task failed") catch @constCast("task failed"));
                const name_copy = self.gpa.dupe(u8, task_name) catch null;
                if (name_copy) |nc| {
                    self.errors.append(self.gpa, .{ .task_name = nc, .message = msg }) catch {
                        self.gpa.free(nc);
                        if (res.error_msg != null) self.gpa.free(msg);
                    };
                } else if (res.error_msg != null) {
                    self.gpa.free(msg);
                }

                if (self.keep_going) {
                    self.skipTransitiveDependentsLocked(tid);
                } else {
                    self.stop_scheduling = true;
                    self.skipAllPendingLocked();
                }
            } else {
                if (res.error_msg) |em| self.gpa.free(em);
                if (!self.stop_scheduling) {
                    for (self.dependents[tid].items) |dep_tid| {
                        if (self.node_state[dep_tid] != .pending) continue;
                        self.in_degree[dep_tid] -= 1;
                        if (self.in_degree[dep_tid] == 0) {
                            self.ready_queue.append(self.gpa, dep_tid) catch {};
                        }
                    }
                }
            }

            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }
};

pub fn run(
    gpa: Allocator,
    io: Io,
    graph: *const dag.TaskGraph,
    selected: []const dag.TaskId,
    runner_ctx: *anyopaque,
    runner_fn: TaskRunnerFn,
    done_cb: ?TaskDoneCallbackFn,
    build_metrics: ?*metrics.BuildMetrics,
    options: ScheduleOptions,
) !ScheduleSummary {
    const n = graph.nodes.items.len;
    const node_state = try gpa.alloc(NodeState, n);
    defer gpa.free(node_state);
    @memset(node_state, .outside);

    const in_degree = try gpa.alloc(usize, n);
    defer gpa.free(in_degree);
    @memset(in_degree, 0);

    const dependents = try gpa.alloc(std.ArrayList(dag.TaskId), n);
    for (dependents) |*list| list.* = .empty;
    defer {
        for (dependents) |*list| list.deinit(gpa);
        gpa.free(dependents);
    }

    for (selected) |tid| {
        node_state[tid] = .pending;
    }

    for (selected) |tid| {
        const node = graph.nodes.items[tid];
        for (node.deps.items) |dep_id| {
            if (node_state[dep_id] != .outside) {
                in_degree[tid] += 1;
                try dependents[dep_id].append(gpa, tid);
            }
        }
    }

    var state: SharedState = .{
        .gpa = gpa,
        .io = io,
        .graph = graph,
        .build_metrics = build_metrics,
        .runner_ctx = runner_ctx,
        .runner_fn = runner_fn,
        .done_cb = done_cb,
        .keep_going = options.keep_going,
        .node_state = node_state,
        .in_degree = in_degree,
        .dependents = dependents,
        .remaining = selected.len,
    };
    defer state.ready_queue.deinit(gpa);

    for (selected) |tid| {
        if (in_degree[tid] == 0) {
            try state.ready_queue.append(gpa, tid);
        }
    }

    const cpu_count = std.Thread.getCpuCount() catch 4;
    const desired = if (options.max_jobs > 0) options.max_jobs else cpu_count;
    const workers_to_spawn = @min(desired, selected.len);

    if (workers_to_spawn <= 1) {
        state.workerLoop();
    } else {
        var threads = try gpa.alloc(std.Thread, workers_to_spawn);
        defer gpa.free(threads);

        var spawned: usize = 0;
        errdefer {
            for (threads[0..spawned]) |t| t.join();
        }
        while (spawned < workers_to_spawn) : (spawned += 1) {
            threads[spawned] = try std.Thread.spawn(.{}, SharedState.workerLoop, .{&state});
        }
        for (threads[0..spawned]) |t| t.join();
    }

    return .{
        .gpa = gpa,
        .executed = state.summary_executed,
        .up_to_date = state.summary_up_to_date,
        .from_cache = state.summary_from_cache,
        .failed = state.summary_failed,
        .skipped = state.summary_skipped,
        .success = state.summary_failed == 0,
        .errors = try state.errors.toOwnedSlice(gpa),
    };
}

test "Scheduler executes independent tasks in parallel, enforces order, and propagates failures" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var g = dag.TaskGraph.init(gpa);
    defer g.deinit();

    const a = try g.addTask(0, ":a:build", "build", .build, "");
    const b = try g.addTask(1, ":b:build", "build", .build, "");
    const c = try g.addTask(2, ":c:build", "build", .build, ""); // depends on a and b
    try g.addDependency(c, a);
    try g.addDependency(c, b);

    const Ctx = struct {
        gpa: Allocator,
        fail_task: ?dag.TaskId = null,
        ran: [3]std.atomic.Value(bool) = .{
            std.atomic.Value(bool).init(false),
            std.atomic.Value(bool).init(false),
            std.atomic.Value(bool).init(false),
        },
        seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        c_order: u32 = 0,

        fn runTask(raw: *anyopaque, tid: dag.TaskId) TaskExecResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail_task != null and self.fail_task.? == tid) {
                return .{
                    .status = .failed,
                    .error_msg = self.gpa.dupe(u8, "intentional failure") catch null,
                };
            }
            self.ran[tid].store(true, .seq_cst);
            const s = self.seq.fetchAdd(1, .seq_cst);
            if (tid == 2) self.c_order = s;
            return .{ .status = .executed };
        }
    };

    // 1. Success case
    {
        var ctx: Ctx = .{ .gpa = gpa };
        const sel = try g.selectSubgraph(gpa, &.{"build"});
        defer gpa.free(sel);

        var sum = try run(gpa, io, &g, sel, &ctx, Ctx.runTask, null, null, .{ .max_jobs = 4 });
        defer sum.deinit();

        try testing.expect(sum.success);
        try testing.expectEqual(@as(usize, 3), sum.executed);
        try testing.expect(ctx.ran[0].load(.seq_cst));
        try testing.expect(ctx.ran[1].load(.seq_cst));
        try testing.expect(ctx.ran[2].load(.seq_cst));
        try testing.expectEqual(@as(u32, 2), ctx.c_order);
    }

    // 2. Failure propagation with keep_going: a fails -> c skipped, b runs!
    {
        var ctx: Ctx = .{ .gpa = gpa, .fail_task = a };
        const sel = try g.selectSubgraph(gpa, &.{"build"});
        defer gpa.free(sel);

        var sum = try run(gpa, io, &g, sel, &ctx, Ctx.runTask, null, null, .{
            .max_jobs = 2,
            .keep_going = true,
        });
        defer sum.deinit();

        try testing.expect(!sum.success);
        try testing.expectEqual(@as(usize, 1), sum.failed);
        try testing.expectEqual(@as(usize, 1), sum.skipped);
        try testing.expectEqual(@as(usize, 1), sum.executed);
        try testing.expect(!ctx.ran[c].load(.seq_cst));
        try testing.expect(ctx.ran[b].load(.seq_cst));
    }
}
