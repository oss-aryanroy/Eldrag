const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostics = @import("../diagnostics.zig");

pub const TaskId = u32;

pub const TaskKind = enum {
    resolve_deps,
    process_resources,
    compile_kotlin,
    compile_java,
    classes,
    jar,
    install_dist,
    compile_test_kotlin,
    compile_test_java,
    test_run,
    assemble,
    build,
    clean,
    custom_exec,
    publish,
    publish_local,
};

pub const TaskNode = struct {
    id: TaskId,
    qualified_name: []u8,
    project_idx: usize,
    name: []u8,
    kind: TaskKind,
    deps: std.ArrayList(TaskId) = .empty,
    description: []u8,
};

pub const TaskGraph = struct {
    gpa: Allocator,
    nodes: std.ArrayList(TaskNode) = .empty,
    by_name: std.StringHashMap(TaskId),

    pub fn init(gpa: Allocator) TaskGraph {
        return .{
            .gpa = gpa,
            .by_name = std.StringHashMap(TaskId).init(gpa),
        };
    }

    pub fn deinit(self: *TaskGraph) void {
        for (self.nodes.items) |*n| {
            self.gpa.free(n.qualified_name);
            self.gpa.free(n.name);
            self.gpa.free(n.description);
            n.deps.deinit(self.gpa);
        }
        self.nodes.deinit(self.gpa);
        self.by_name.deinit();
    }

    pub fn addTask(
        self: *TaskGraph,
        project_idx: usize,
        qualified_name: []const u8,
        name: []const u8,
        kind: TaskKind,
        description: []const u8,
    ) !TaskId {
        if (self.by_name.get(qualified_name)) |existing| return existing;

        const id: TaskId = @intCast(self.nodes.items.len);
        const q_copy = try self.gpa.dupe(u8, qualified_name);
        errdefer self.gpa.free(q_copy);
        const n_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(n_copy);
        const d_copy = try self.gpa.dupe(u8, description);
        errdefer self.gpa.free(d_copy);

        try self.nodes.append(self.gpa, .{
            .id = id,
            .qualified_name = q_copy,
            .project_idx = project_idx,
            .name = n_copy,
            .kind = kind,
            .description = d_copy,
        });
        try self.by_name.put(q_copy, id);
        return id;
    }

    pub fn addDependency(self: *TaskGraph, task_id: TaskId, depends_on_id: TaskId) !void {
        if (task_id == depends_on_id) return error.SelfDependency;
        const node = &self.nodes.items[task_id];
        for (node.deps.items) |d| {
            if (d == depends_on_id) return;
        }
        try node.deps.append(self.gpa, depends_on_id);
    }

    pub fn findByQualifiedName(self: *const TaskGraph, qname: []const u8) ?TaskId {
        return self.by_name.get(qname);
    }

    pub fn validateAcyclic(self: *const TaskGraph, diags: ?*diagnostics.DiagnosticBag) !void {
        const Color = enum { white, gray, black };
        const n = self.nodes.items.len;
        const colors = try self.gpa.alloc(Color, n);
        defer self.gpa.free(colors);
        @memset(colors, .white);

        var stack: std.ArrayList(TaskId) = .empty;
        defer stack.deinit(self.gpa);

        const Helper = struct {
            fn dfs(
                g: *const TaskGraph,
                u: TaskId,
                col: []Color,
                stk: *std.ArrayList(TaskId),
                dbag: ?*diagnostics.DiagnosticBag,
            ) !void {
                col[u] = .gray;
                try stk.append(g.gpa, u);

                for (g.nodes.items[u].deps.items) |v| {
                    switch (col[v]) {
                        .gray => {
                            if (dbag) |bag| {
                                var msg: std.ArrayList(u8) = .empty;
                                defer msg.deinit(g.gpa);
                                try msg.appendSlice(g.gpa, "circular task dependency detected: ");
                                var start: usize = 0;
                                for (stk.items, 0..) |item, idx| {
                                    if (item == v) {
                                        start = idx;
                                        break;
                                    }
                                }
                                for (stk.items[start..], 0..) |item, idx| {
                                    if (idx > 0) try msg.appendSlice(g.gpa, " -> ");
                                    try msg.appendSlice(g.gpa, g.nodes.items[item].qualified_name);
                                }
                                try msg.appendSlice(g.gpa, " -> ");
                                try msg.appendSlice(g.gpa, g.nodes.items[v].qualified_name);
                                try bag.add(.@"error", "DAG_CYCLE", msg.items, null, "break the circular project or task dependency", null);
                            }
                            return error.CyclicTaskDependency;
                        },
                        .white => try dfs(g, v, col, stk, dbag),
                        .black => {},
                    }
                }

                _ = stk.pop();
                col[u] = .black;
            }
        };

        for (0..n) |i| {
            if (colors[i] == .white) {
                try Helper.dfs(self, @intCast(i), colors, &stack, diags);
            }
        }
    }

    /// Matches Gradle camelCase task abbreviations (e.g. `cJ` -> `compileJava`, `aR` -> `assembleRelease`).
    pub fn matchesCamelAbbrev(abbrev: []const u8, full: []const u8) bool {
        if (abbrev.len == 0 or abbrev.len > full.len) return false;
        if (abbrev[0] != full[0]) return false;
        var ai: usize = 0;
        var fi: usize = 0;
        while (ai < abbrev.len and fi < full.len) {
            if (abbrev[ai] == full[fi]) {
                ai += 1;
                fi += 1;
            } else {
                // Advance to next word boundary (uppercase letter) or stay inside current word.
                fi += 1;
                while (fi < full.len and std.ascii.isLower(full[fi])) : (fi += 1) {}
            }
        }
        return ai == abbrev.len;
    }

    fn matchesSelector(sel: []const u8, node: *const TaskNode) bool {
        if (sel.len > 0 and sel[0] == ':') return std.mem.eql(u8, node.qualified_name, sel);
        if (std.mem.eql(u8, node.name, sel) or std.mem.eql(u8, node.qualified_name, sel)) return true;
        return matchesCamelAbbrev(sel, node.name);
    }

    /// Selects target tasks and their full transitive dependency closure.
    /// Supports qualified names (e.g. ":app:jar") and unqualified names (e.g. "build" across all projects).
    pub fn selectSubgraph(self: *const TaskGraph, gpa: Allocator, selectors: []const []const u8) ![]TaskId {
        return self.selectSubgraphWithExcludes(gpa, selectors, &.{});
    }

    pub fn selectSubgraphWithExcludes(
        self: *const TaskGraph,
        gpa: Allocator,
        selectors: []const []const u8,
        excludes: []const []const u8,
    ) ![]TaskId {
        const eff_selectors = if (selectors.len == 0) &[_][]const u8{"build"} else selectors;
        const n = self.nodes.items.len;
        const visited = try gpa.alloc(bool, n);
        defer gpa.free(visited);
        @memset(visited, false);

        const excluded = try gpa.alloc(bool, n);
        defer gpa.free(excluded);
        @memset(excluded, false);
        for (self.nodes.items, 0..) |*node, i| {
            for (excludes) |ex| {
                if (matchesSelector(ex, node)) {
                    excluded[i] = true;
                    break;
                }
            }
        }

        var queue: std.ArrayList(TaskId) = .empty;
        defer queue.deinit(gpa);

        for (eff_selectors) |sel| {
            var matched = false;
            if (sel.len > 0 and sel[0] == ':') {
                if (self.by_name.get(sel)) |tid| {
                    if (!excluded[tid] and !visited[tid]) {
                        visited[tid] = true;
                        try queue.append(gpa, tid);
                    }
                    matched = true;
                }
            } else {
                // First pass: exact name match
                for (self.nodes.items) |*node| {
                    if (std.mem.eql(u8, node.name, sel) or std.mem.eql(u8, node.qualified_name, sel)) {
                        if (!excluded[node.id] and !visited[node.id]) {
                            visited[node.id] = true;
                            try queue.append(gpa, node.id);
                        }
                        matched = true;
                    }
                }
                // Second pass: camelCase abbreviation fallback
                if (!matched) {
                    for (self.nodes.items) |*node| {
                        if (matchesCamelAbbrev(sel, node.name)) {
                            if (!excluded[node.id] and !visited[node.id]) {
                                visited[node.id] = true;
                                try queue.append(gpa, node.id);
                            }
                            matched = true;
                        }
                    }
                }
            }
            if (!matched) return error.UnknownTask;
        }

        // BFS backwards along dependency edges
        var q_idx: usize = 0;
        while (q_idx < queue.items.len) : (q_idx += 1) {
            const tid = queue.items[q_idx];
            for (self.nodes.items[tid].deps.items) |dep_id| {
                if (!excluded[dep_id] and !visited[dep_id]) {
                    visited[dep_id] = true;
                    try queue.append(gpa, dep_id);
                }
            }
        }

        std.mem.sort(TaskId, queue.items, {}, std.sort.asc(TaskId));
        return try queue.toOwnedSlice(gpa);
    }
};

test "TaskGraph detects cycles and selects transitive subgraphs" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var g = TaskGraph.init(gpa);
    defer g.deinit();

    const a = try g.addTask(0, ":core:compileJava", "compileJava", .compile_java, "");
    const b = try g.addTask(0, ":core:jar", "jar", .jar, "");
    const c = try g.addTask(1, ":app:compileJava", "compileJava", .compile_java, "");
    const d = try g.addTask(1, ":app:jar", "jar", .jar, "");

    try g.addDependency(b, a);
    try g.addDependency(c, b);
    try g.addDependency(d, c);

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    try g.validateAcyclic(&diags);

    const sub_core = try g.selectSubgraph(gpa, &.{":core:jar"});
    defer gpa.free(sub_core);
    try testing.expectEqualSlices(TaskId, &.{ a, b }, sub_core);

    const sub_all_compile = try g.selectSubgraph(gpa, &.{"compileJava"});
    defer gpa.free(sub_all_compile);
    try testing.expectEqualSlices(TaskId, &.{ a, b, c }, sub_all_compile);

    try testing.expect(TaskGraph.matchesCamelAbbrev("cJ", "compileJava"));
    try testing.expect(TaskGraph.matchesCamelAbbrev("compJ", "compileJava"));
    try testing.expect(!TaskGraph.matchesCamelAbbrev("xJ", "compileJava"));

    const sub_excl = try g.selectSubgraphWithExcludes(gpa, &.{"cJ"}, &.{":core:compileJava"});
    defer gpa.free(sub_excl);
    try testing.expectEqualSlices(TaskId, &.{ b, c }, sub_excl);

    try testing.expectError(error.UnknownTask, g.selectSubgraph(gpa, &.{":missing:task"}));

    // Introduce cycle a -> d -> c -> b -> a
    try g.addDependency(a, d);
    try testing.expectError(error.CyclicTaskDependency, g.validateAcyclic(&diags));
    try testing.expect(diags.hasErrors());
}
