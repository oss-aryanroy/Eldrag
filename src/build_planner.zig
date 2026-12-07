const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("fs_util.zig");
const hash = @import("hash.zig");
const diagnostics = @import("diagnostics.zig");
const metrics = @import("metrics.zig");
const cas_mod = @import("cache/cas.zig");
const fp = @import("cache/fingerprint.zig");
const model = @import("model/build_model.zig");
const resolver_mod = @import("deps/resolver.zig");
const lockfile = @import("deps/lockfile.zig");
const dag = @import("engine/dag.zig");
const scheduler = @import("engine/scheduler.zig");
const iface = @import("toolchain/interface.zig");
const java_tc = @import("toolchain/java.zig");
const kotlin_tc = @import("toolchain/kotlin.zig");
const jar_writer = @import("toolchain/jar_writer.zig");

pub const PlanOptions = struct {
    no_cache: bool = false,
    rerun_tasks: bool = false,
    offline: bool = false,
    conflict_strategy: resolver_mod.ConflictStrategy = .highest,
    local_m2_dir: ?[]const u8 = null,
    verbose: bool = false,
};

const TaskBinding = struct {
    project_idx: usize,
    kind: dag.TaskKind,
    custom_task_idx: ?usize = null,
};

pub const ProjectRuntimeState = struct {
    project_idx: usize,
    sanitized_name: []u8,
    build_dir: []u8,
    jar_path: []u8,
    mutex: Io.Mutex = .init,
    main_compile_deps: ?resolver_mod.ResolveResult = null,
    main_runtime_deps: ?resolver_mod.ResolveResult = null,
    test_compile_deps: ?resolver_mod.ResolveResult = null,
    test_runtime_deps: ?resolver_mod.ResolveResult = null,
    jar_sha256: ?[64]u8 = null,
    deps_resolved: bool = false,

    pub fn deinit(self: *ProjectRuntimeState, gpa: Allocator) void {
        if (self.main_compile_deps) |*r| r.deinit();
        if (self.main_runtime_deps) |*r| r.deinit();
        if (self.test_compile_deps) |*r| r.deinit();
        if (self.test_runtime_deps) |*r| r.deinit();
        gpa.free(self.sanitized_name);
        gpa.free(self.build_dir);
        gpa.free(self.jar_path);
    }
};

pub const BuildPlan = struct {
    gpa: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    cas: *cas_mod.CacheStore,
    stat_cache: *fp.StatCache,
    toolchains: *iface.ToolchainRegistry,
    build_metrics: ?*metrics.BuildMetrics,
    options: PlanOptions,
    graph: dag.TaskGraph,
    bindings: std.ArrayList(TaskBinding) = .empty,
    project_states: []ProjectRuntimeState,
    eldrag_dir: []u8,

    pub fn create(
        gpa: Allocator,
        io: Io,
        ws: *const model.WorkspaceConfig,
        cas: *cas_mod.CacheStore,
        stat_cache: *fp.StatCache,
        toolchains: *iface.ToolchainRegistry,
        build_metrics: ?*metrics.BuildMetrics,
        diags: *diagnostics.DiagnosticBag,
        options: PlanOptions,
    ) !BuildPlan {
        const eldrag_dir = try fs_util.path.join(gpa, &.{ ws.root_dir, ".eldrag" });
        errdefer gpa.free(eldrag_dir);

        var states = try gpa.alloc(ProjectRuntimeState, ws.projects.items.len);
        var initialized_states: usize = 0;
        errdefer {
            for (states[0..initialized_states]) |*s| s.deinit(gpa);
            gpa.free(states);
        }

        for (ws.projects.items, 0..) |proj, idx| {
            const san = try sanitizeProjectName(gpa, proj.path);
            errdefer gpa.free(san);
            const build_dir = try fs_util.path.join(gpa, &.{ proj.dir, "build" });
            errdefer gpa.free(build_dir);
            const jar_name = if (proj.has_explicit_version)
                try std.fmt.allocPrint(gpa, "{s}-{s}.jar", .{ proj.name, proj.version })
            else
                try std.fmt.allocPrint(gpa, "{s}.jar", .{proj.name});
            defer gpa.free(jar_name);
            const jar_path = try fs_util.path.join(gpa, &.{ build_dir, "libs", jar_name });

            states[idx] = .{
                .project_idx = idx,
                .sanitized_name = san,
                .build_dir = build_dir,
                .jar_path = jar_path,
            };
            initialized_states += 1;
        }

        var graph = dag.TaskGraph.init(gpa);
        errdefer graph.deinit();
        var bindings: std.ArrayList(TaskBinding) = .empty;
        errdefer bindings.deinit(gpa);

        const PerProjIds = struct {
            resolve_deps: dag.TaskId,
            process_resources: dag.TaskId,
            compile_kotlin: dag.TaskId,
            compile_java: dag.TaskId,
            classes: dag.TaskId,
            jar: dag.TaskId,
            install_dist: dag.TaskId,
            compile_test_kotlin: dag.TaskId,
            compile_test_java: dag.TaskId,
            test_run: dag.TaskId,
            assemble: dag.TaskId,
            build: dag.TaskId,
            clean: dag.TaskId,
        };

        var ids = try gpa.alloc(PerProjIds, ws.projects.items.len);
        defer gpa.free(ids);

        const AddHelper = struct {
            fn add(
                g: *dag.TaskGraph,
                b: *std.ArrayList(TaskBinding),
                alloc: Allocator,
                p_idx: usize,
                p_path: []const u8,
                t_name: []const u8,
                kind: dag.TaskKind,
                desc: []const u8,
                custom_idx: ?usize,
            ) !dag.TaskId {
                const q = try qualifyTaskName(alloc, p_path, t_name);
                defer alloc.free(q);
                const id = try g.addTask(p_idx, q, t_name, kind, desc);
                if (id == b.items.len) {
                    try b.append(alloc, .{
                        .project_idx = p_idx,
                        .kind = kind,
                        .custom_task_idx = custom_idx,
                    });
                }
                return id;
            }
        };

        for (ws.projects.items, 0..) |proj, idx| {
            const p = proj.path;
            ids[idx] = .{
                .resolve_deps = try AddHelper.add(&graph, &bindings, gpa, idx, p, "resolveDeps", .resolve_deps, "Resolves external Maven dependencies", null),
                .process_resources = try AddHelper.add(&graph, &bindings, gpa, idx, p, "processResources", .process_resources, "Copies main resources", null),
                .compile_kotlin = try AddHelper.add(&graph, &bindings, gpa, idx, p, "compileKotlin", .compile_kotlin, "Compiles Kotlin main sources", null),
                .compile_java = try AddHelper.add(&graph, &bindings, gpa, idx, p, "compileJava", .compile_java, "Compiles Java main sources", null),
                .classes = try AddHelper.add(&graph, &bindings, gpa, idx, p, "classes", .classes, "Assembles main classes", null),
                .jar = try AddHelper.add(&graph, &bindings, gpa, idx, p, "jar", .jar, "Packages deterministic JAR archive", null),
                .install_dist = try AddHelper.add(&graph, &bindings, gpa, idx, p, "installDist", .install_dist, "Installs application scripts and runtime libs", null),
                .compile_test_kotlin = try AddHelper.add(&graph, &bindings, gpa, idx, p, "compileTestKotlin", .compile_test_kotlin, "Compiles Kotlin test sources", null),
                .compile_test_java = try AddHelper.add(&graph, &bindings, gpa, idx, p, "compileTestJava", .compile_test_java, "Compiles Java test sources", null),
                .test_run = try AddHelper.add(&graph, &bindings, gpa, idx, p, "test", .test_run, "Runs unit tests", null),
                .assemble = try AddHelper.add(&graph, &bindings, gpa, idx, p, "assemble", .assemble, "Assembles project outputs", null),
                .build = try AddHelper.add(&graph, &bindings, gpa, idx, p, "build", .build, "Assembles and tests this project", null),
                .clean = try AddHelper.add(&graph, &bindings, gpa, idx, p, "clean", .clean, "Deletes project build outputs", null),
            };

            const t = ids[idx];
            try graph.addDependency(t.compile_kotlin, t.resolve_deps);
            try graph.addDependency(t.compile_java, t.resolve_deps);
            try graph.addDependency(t.compile_java, t.compile_kotlin);
            try graph.addDependency(t.classes, t.compile_kotlin);
            try graph.addDependency(t.classes, t.compile_java);
            try graph.addDependency(t.classes, t.process_resources);
            try graph.addDependency(t.jar, t.classes);
            try graph.addDependency(t.install_dist, t.jar);
            try graph.addDependency(t.install_dist, t.resolve_deps);
            try graph.addDependency(t.compile_test_kotlin, t.classes);
            try graph.addDependency(t.compile_test_kotlin, t.resolve_deps);
            try graph.addDependency(t.compile_test_java, t.classes);
            try graph.addDependency(t.compile_test_java, t.compile_test_kotlin);
            try graph.addDependency(t.compile_test_java, t.resolve_deps);
            try graph.addDependency(t.test_run, t.compile_test_kotlin);
            try graph.addDependency(t.test_run, t.compile_test_java);
            try graph.addDependency(t.test_run, t.classes);
            try graph.addDependency(t.assemble, t.jar);
            try graph.addDependency(t.build, t.assemble);
            try graph.addDependency(t.build, t.test_run);

            for (proj.custom_tasks.items, 0..) |ct, c_idx| {
                const cid = try AddHelper.add(&graph, &bindings, gpa, idx, p, ct.name, .custom_exec, "Custom project task", c_idx);
                for (ct.depends_on) |dep_name| {
                    const dq = if (std.mem.startsWith(u8, dep_name, ":"))
                        try gpa.dupe(u8, dep_name)
                    else
                        try qualifyTaskName(gpa, p, dep_name);
                    defer gpa.free(dq);
                    if (graph.findByQualifiedName(dq)) |dep_tid| {
                        try graph.addDependency(cid, dep_tid);
                    }
                }
            }
        }

        // Cross-project dependencies (implementation/api/testImplementation(project(":other")))
        for (ws.projects.items, 0..) |proj, idx| {
            for (proj.dependencies.items) |dep| {
                if (dep.target != .project) continue;
                const target_path = dep.target.project;
                const up_idx = ws.findProjectIndex(target_path) orelse {
                    try diags.addFormatted(
                        .@"error",
                        "UNKNOWN_PROJECT_DEP",
                        if (proj.source_file) |sf| .{ .file = sf } else null,
                        "verify project path in settings.gradle(.kts)",
                        null,
                        "project '{s}' depends on unknown project '{s}'",
                        .{ proj.path, target_path },
                    );
                    return error.UnknownProjectDependency;
                };

                try graph.addDependency(ids[idx].resolve_deps, ids[up_idx].resolve_deps);
                if (dep.scope.isMainCompile() or dep.scope.isMainRuntime()) {
                    try graph.addDependency(ids[idx].compile_kotlin, ids[up_idx].jar);
                    try graph.addDependency(ids[idx].compile_java, ids[up_idx].jar);
                }
                if (dep.scope.isTestCompile() or dep.scope.isTestRuntime()) {
                    try graph.addDependency(ids[idx].compile_test_kotlin, ids[up_idx].jar);
                    try graph.addDependency(ids[idx].compile_test_java, ids[up_idx].jar);
                    try graph.addDependency(ids[idx].test_run, ids[up_idx].jar);
                }
            }
        }

        try graph.validateAcyclic(diags);

        return .{
            .gpa = gpa,
            .io = io,
            .ws = ws,
            .cas = cas,
            .stat_cache = stat_cache,
            .toolchains = toolchains,
            .build_metrics = build_metrics,
            .options = options,
            .graph = graph,
            .bindings = bindings,
            .project_states = states,
            .eldrag_dir = eldrag_dir,
        };
    }

    pub fn deinit(self: *BuildPlan) void {
        self.graph.deinit();
        self.bindings.deinit(self.gpa);
        for (self.project_states) |*s| s.deinit(self.gpa);
        self.gpa.free(self.project_states);
        self.gpa.free(self.eldrag_dir);
    }

    pub fn execute(
        self: *BuildPlan,
        selectors: []const []const u8,
        sched_opts: scheduler.ScheduleOptions,
        done_cb: ?scheduler.TaskDoneCallbackFn,
    ) !scheduler.ScheduleSummary {
        const selected = try self.graph.selectSubgraph(self.gpa, selectors);
        defer self.gpa.free(selected);

        const Runner = struct {
            fn invoke(raw: *anyopaque, tid: dag.TaskId) scheduler.TaskExecResult {
                const plan: *BuildPlan = @ptrCast(@alignCast(raw));
                return plan.runTaskSafe(tid);
            }
        };

        return scheduler.run(
            self.gpa,
            self.io,
            &self.graph,
            selected,
            self,
            Runner.invoke,
            done_cb,
            self.build_metrics,
            sched_opts,
        );
    }

    fn runTaskSafe(self: *BuildPlan, tid: dag.TaskId) scheduler.TaskExecResult {
        return self.runTask(tid) catch |err| {
            const msg = std.fmt.allocPrint(self.gpa, "task failed: {s}", .{@errorName(err)}) catch null;
            return .{ .status = .failed, .error_msg = msg };
        };
    }

    fn runTask(self: *BuildPlan, tid: dag.TaskId) !scheduler.TaskExecResult {
        const binding = self.bindings.items[tid];
        const proj = &self.ws.projects.items[binding.project_idx];
        const st = &self.project_states[binding.project_idx];
        const qname = self.graph.nodes.items[tid].qualified_name;

        return switch (binding.kind) {
            .resolve_deps => self.execResolveDeps(proj, st),
            .process_resources => self.execProcessResources(proj, st, qname, false),
            .compile_kotlin => self.execCompileKotlin(proj, st, qname, false),
            .compile_java => self.execCompileJava(proj, st, qname, false),
            .classes => .{ .status = .up_to_date },
            .jar => self.execJar(proj, st, qname),
            .install_dist => self.execInstallDist(proj, st, qname),
            .compile_test_kotlin => self.execCompileKotlin(proj, st, qname, true),
            .compile_test_java => self.execCompileJava(proj, st, qname, true),
            .test_run => self.execTestRun(proj, st, qname),
            .assemble, .build => .{ .status = .up_to_date },
            .clean => self.execClean(st),
            .custom_exec => self.execCustom(proj, st, qname, binding.custom_task_idx.?),
        };
    }

    fn taskStatePathAlloc(self: *const BuildPlan, st: *const ProjectRuntimeState, task_short: []const u8) ![]u8 {
        const fname = try std.fmt.allocPrint(self.gpa, "{s}_{s}.json", .{ st.sanitized_name, task_short });
        defer self.gpa.free(fname);
        return fs_util.path.join(self.gpa, &.{ self.eldrag_dir, "state", fname });
    }

    fn lockPathAlloc(self: *const BuildPlan, st: *const ProjectRuntimeState, bucket: []const u8) ![]u8 {
        const fname = try std.fmt.allocPrint(self.gpa, "{s}_{s}.json", .{ st.sanitized_name, bucket });
        defer self.gpa.free(fname);
        return fs_util.path.join(self.gpa, &.{ self.eldrag_dir, "locks", fname });
    }

    /// Collects external dependencies for a project bucket, including transitive `api` external deps
    /// exported by upstream `project(":dep")` dependencies.
    fn collectExternalDepsForBucket(
        self: *const BuildPlan,
        project_idx: usize,
        bucket: enum { main_compile, main_runtime, test_compile, test_runtime },
    ) ![]model.ExternalDep {
        var list: std.ArrayList(model.ExternalDep) = .empty;
        errdefer list.deinit(self.gpa);

        const root_proj = &self.ws.projects.items[project_idx];
        var upstream_q: std.ArrayList(usize) = .empty;
        defer upstream_q.deinit(self.gpa);
        var visited_proj = try self.gpa.alloc(bool, self.ws.projects.items.len);
        defer self.gpa.free(visited_proj);
        @memset(visited_proj, false);
        visited_proj[project_idx] = true;

        for (root_proj.dependencies.items) |d| {
            const include = switch (bucket) {
                .main_compile => d.scope.isMainCompile(),
                .main_runtime => d.scope.isMainRuntime(),
                .test_compile => d.scope.isTestCompile(),
                .test_runtime => d.scope.isTestRuntime(),
            };
            if (!include) continue;

            switch (d.target) {
                .external => |ex| try list.append(self.gpa, ex),
                .project => |pp| {
                    if (self.ws.findProjectIndex(pp)) |uidx| {
                        if (!visited_proj[uidx]) {
                            visited_proj[uidx] = true;
                            try upstream_q.append(self.gpa, uidx);
                        }
                    }
                },
            }
        }

        // Propagate `api` (and for runtime buckets, `implementation`/`runtimeOnly`) dependencies from upstream projects
        var q_i: usize = 0;
        while (q_i < upstream_q.items.len) : (q_i += 1) {
            const uidx = upstream_q.items[q_i];
            const uproj = &self.ws.projects.items[uidx];
            for (uproj.dependencies.items) |ud| {
                const export_dep = switch (bucket) {
                    .main_compile, .test_compile => ud.scope == .api,
                    .main_runtime, .test_runtime => ud.scope == .api or ud.scope == .implementation or ud.scope == .runtime_only,
                };
                if (!export_dep) continue;

                switch (ud.target) {
                    .external => |ex| try list.append(self.gpa, ex),
                    .project => |upp| {
                        if (self.ws.findProjectIndex(upp)) |nidx| {
                            if (!visited_proj[nidx]) {
                                visited_proj[nidx] = true;
                                try upstream_q.append(self.gpa, nidx);
                            }
                        }
                    },
                }
            }
        }

        // Normalize versionless BOM-managed deps (e.g. junit-platform-launcher), ensure kotlin-stdlib
        // matches the project's Kotlin version, and add junit-platform-console for JUnit 5 test runs.
        var jupiter_ver: ?[]const u8 = null;
        var has_kotlin_stdlib = false;
        var has_junit_console = false;
        for (list.items) |dep| {
            if (std.mem.eql(u8, dep.group, "org.junit.jupiter") and dep.version.len > 0) {
                jupiter_ver = dep.version;
            }
            if (std.mem.eql(u8, dep.group, "org.jetbrains.kotlin") and std.mem.eql(u8, dep.artifact, "kotlin-stdlib")) {
                has_kotlin_stdlib = true;
            }
            if (std.mem.eql(u8, dep.group, "org.junit.platform") and
                (std.mem.eql(u8, dep.artifact, "junit-platform-console") or
                    std.mem.eql(u8, dep.artifact, "junit-platform-console-standalone")))
            {
                has_junit_console = true;
            }
        }
        const platform_ver = junitPlatformVersionForJupiter(jupiter_ver);

        var filtered: std.ArrayList(model.ExternalDep) = .empty;
        errdefer filtered.deinit(self.gpa);
        for (list.items) |dep| {
            var fixed = dep;
            if (fixed.version.len == 0) {
                if (std.mem.eql(u8, fixed.group, "org.junit.platform")) {
                    fixed.version = platform_ver;
                } else {
                    continue;
                }
            }
            try filtered.append(self.gpa, fixed);
        }
        list.deinit(self.gpa);
        list = filtered;

        const has_repos = root_proj.repositories.items.len > 0 and !self.options.offline;
        if (has_repos and list.items.len > 0 and root_proj.hasKotlin() and !has_kotlin_stdlib) {
            try list.append(self.gpa, .{
                .group = "org.jetbrains.kotlin",
                .artifact = "kotlin-stdlib",
                .version = root_proj.kotlinVersion(),
            });
        }
        if (has_repos and bucket == .test_runtime and (root_proj.use_junit_platform or jupiter_ver != null) and !has_junit_console) {
            try list.append(self.gpa, .{
                .group = "org.junit.platform",
                .artifact = "junit-platform-console",
                .version = platform_ver,
            });
        }

        return try list.toOwnedSlice(self.gpa);
    }

    fn junitPlatformVersionForJupiter(jupiter_ver: ?[]const u8) []const u8 {
        const jv = jupiter_ver orelse return "1.11.4";
        if (std.mem.eql(u8, jv, "5.11.4")) return "1.11.4";
        if (std.mem.eql(u8, jv, "5.11.3")) return "1.11.3";
        if (std.mem.eql(u8, jv, "5.11.2")) return "1.11.2";
        if (std.mem.eql(u8, jv, "5.11.1")) return "1.11.1";
        if (std.mem.eql(u8, jv, "5.11.0")) return "1.11.0";
        if (std.mem.eql(u8, jv, "5.10.3")) return "1.10.3";
        if (std.mem.eql(u8, jv, "5.10.2")) return "1.10.2";
        if (std.mem.eql(u8, jv, "5.10.1")) return "1.10.1";
        if (std.mem.eql(u8, jv, "5.10.0")) return "1.10.0";
        if (std.mem.eql(u8, jv, "5.12.0")) return "1.12.0";
        if (std.mem.eql(u8, jv, "5.12.1")) return "1.12.1";
        if (std.mem.eql(u8, jv, "5.12.2")) return "1.12.2";
        return "1.11.4";
    }

    /// Collects all transitive upstream project indices visible to `project_idx` for compile/runtime.
    fn collectUpstreamProjects(
        self: *const BuildPlan,
        project_idx: usize,
        is_test: bool,
        is_runtime: bool,
    ) ![]usize {
        var result: std.ArrayList(usize) = .empty;
        errdefer result.deinit(self.gpa);

        var visited = try self.gpa.alloc(bool, self.ws.projects.items.len);
        defer self.gpa.free(visited);
        @memset(visited, false);
        visited[project_idx] = true;

        const root_proj = &self.ws.projects.items[project_idx];
        for (root_proj.dependencies.items) |d| {
            if (d.target != .project) continue;
            const inc = if (is_test)
                (if (is_runtime) d.scope.isTestRuntime() else d.scope.isTestCompile())
            else
                (if (is_runtime) d.scope.isMainRuntime() else d.scope.isMainCompile());
            if (!inc) continue;
            if (self.ws.findProjectIndex(d.target.project)) |uidx| {
                if (!visited[uidx]) {
                    visited[uidx] = true;
                    try result.append(self.gpa, uidx);
                }
            }
        }

        var i: usize = 0;
        while (i < result.items.len) : (i += 1) {
            const uidx = result.items[i];
            const up = &self.ws.projects.items[uidx];
            for (up.dependencies.items) |ud| {
                if (ud.target != .project) continue;
                const export_edge = if (is_runtime)
                    (ud.scope == .api or ud.scope == .implementation or ud.scope == .runtime_only)
                else
                    (ud.scope == .api);
                if (!export_edge) continue;
                if (self.ws.findProjectIndex(ud.target.project)) |nidx| {
                    if (!visited[nidx]) {
                        visited[nidx] = true;
                        try result.append(self.gpa, nidx);
                    }
                }
            }
        }

        return try result.toOwnedSlice(self.gpa);
    }

    fn execResolveDeps(self: *BuildPlan, proj: *const model.ProjectConfig, st: *ProjectRuntimeState) !scheduler.TaskExecResult {
        const mc_deps = try self.collectExternalDepsForBucket(st.project_idx, .main_compile);
        defer self.gpa.free(mc_deps);
        const mr_deps = try self.collectExternalDepsForBucket(st.project_idx, .main_runtime);
        defer self.gpa.free(mr_deps);
        const tc_deps = try self.collectExternalDepsForBucket(st.project_idx, .test_compile);
        defer self.gpa.free(tc_deps);
        const tr_deps = try self.collectExternalDepsForBucket(st.project_idx, .test_runtime);
        defer self.gpa.free(tr_deps);

        var any_network = false;
        const mc_res = try self.resolveBucket(proj, st, "main_compile", mc_deps, &any_network);
        errdefer {
            var tmp = mc_res;
            tmp.deinit();
        }

        const mr_key = try lockfile.computeLockKey(self.gpa, mr_deps, proj.repositories.items, self.options.conflict_strategy);
        const mc_key = try lockfile.computeLockKey(self.gpa, mc_deps, proj.repositories.items, self.options.conflict_strategy);
        const mr_res = if (std.mem.eql(u8, &mr_key, &mc_key))
            null
        else
            try self.resolveBucket(proj, st, "main_runtime", mr_deps, &any_network);

        const tc_key = try lockfile.computeLockKey(self.gpa, tc_deps, proj.repositories.items, self.options.conflict_strategy);
        const tc_res = if (std.mem.eql(u8, &tc_key, &mc_key))
            null
        else
            try self.resolveBucket(proj, st, "test_compile", tc_deps, &any_network);

        const tr_key = try lockfile.computeLockKey(self.gpa, tr_deps, proj.repositories.items, self.options.conflict_strategy);
        const tr_res = if (std.mem.eql(u8, &tr_key, &tc_key) or std.mem.eql(u8, &tr_key, &mr_key))
            null
        else
            try self.resolveBucket(proj, st, "test_runtime", tr_deps, &any_network);

        st.mutex.lockUncancelable(self.io);
        defer st.mutex.unlock(self.io);
        st.main_compile_deps = mc_res;
        st.main_runtime_deps = mr_res;
        st.test_compile_deps = tc_res;
        st.test_runtime_deps = tr_res;
        st.deps_resolved = true;

        return .{
            .status = if (any_network) .executed else .up_to_date,
            .action_key = mc_key,
        };
    }

    fn resolveBucket(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *const ProjectRuntimeState,
        bucket: []const u8,
        deps: []const model.ExternalDep,
        any_network: *bool,
    ) !resolver_mod.ResolveResult {
        const lock_key = try lockfile.computeLockKey(self.gpa, deps, proj.repositories.items, self.options.conflict_strategy);
        const lp = try self.lockPathAlloc(st, bucket);
        defer self.gpa.free(lp);

        if (!self.options.rerun_tasks) {
            if (try lockfile.tryLoad(self.gpa, self.io, self.cas, lp, &lock_key)) |hit| {
                if (self.build_metrics) |m| {
                    m.mutex.lockUncancelable(self.io);
                    m.deps_resolved_count += hit.artifacts.len;
                    m.deps_from_cache_count += hit.artifacts.len;
                    m.mutex.unlock(self.io);
                }
                return hit;
            }
        }

        if (deps.len == 0) {
            const arena = try self.gpa.create(std.heap.ArenaAllocator);
            arena.* = std.heap.ArenaAllocator.init(self.gpa);
            return .{
                .gpa = self.gpa,
                .arena = arena,
                .artifacts = &.{},
                .conflicts = &.{},
                .downloaded_count = 0,
                .cache_hits = 0,
            };
        }

        var res = resolver_mod.Resolver.init(self.gpa, self.io, self.cas, .{
            .offline = self.options.offline,
            .strategy = self.options.conflict_strategy,
            .local_m2_dir = self.options.local_m2_dir,
        });
        defer res.deinit();
        if (self.build_metrics) |m| res.setMetrics(m);

        var out = try res.resolve(deps, proj.repositories.items);
        if (out.downloaded_count > 0) any_network.* = true;
        try lockfile.save(self.gpa, self.io, lp, &lock_key, &out);
        return out;
    }

    fn getBucketDeps(st: *ProjectRuntimeState, is_test: bool, is_runtime: bool) ?*const resolver_mod.ResolveResult {
        if (!is_test and !is_runtime) {
            return if (st.main_compile_deps) |*r| r else null;
        }
        if (!is_test and is_runtime) {
            if (st.main_runtime_deps) |*r| return r;
            return if (st.main_compile_deps) |*r| r else null;
        }
        if (is_test and !is_runtime) {
            if (st.test_compile_deps) |*r| return r;
            return if (st.main_compile_deps) |*r| r else null;
        }
        if (st.test_runtime_deps) |*r| return r;
        if (st.test_compile_deps) |*r| return r;
        if (st.main_runtime_deps) |*r| return r;
        return if (st.main_compile_deps) |*r| r else null;
    }

    fn execProcessResources(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *const ProjectRuntimeState,
        qname: []const u8,
        is_test: bool,
    ) !scheduler.TaskExecResult {
        const res_dir = try fs_util.path.join(self.gpa, &.{ proj.dir, "src", if (is_test) "test" else "main", "resources" });
        defer self.gpa.free(res_dir);
        const out_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "resources", if (is_test) "test" else "main" });
        defer self.gpa.free(out_dir);

        const files = try fs_util.collectFilesSorted(self.gpa, self.io, res_dir, null);
        defer fs_util.freeStringList(self.gpa, files);
        if (files.len == 0) {
            try fs_util.deleteTreeIfExists(self.io, out_dir);
            return .{ .status = .up_to_date };
        }

        const inputs = try self.gpa.alloc(fp.InputFileRef, files.len);
        defer {
            for (inputs) |in| self.gpa.free(in.abs_path);
            self.gpa.free(inputs);
        }
        for (files, 0..) |rel, i| {
            inputs[i] = .{
                .rel_path = rel,
                .abs_path = try fs_util.resolvePath(self.gpa, res_dir, rel),
            };
        }

        const ak = try fp.computeActionKey(self.gpa, self.stat_cache, .{
            .task_name = qname,
            .tool_version = "eldrag-resources-v1",
            .script_hashes = &.{ proj.script_sha256, self.ws.settings_sha256 },
            .input_files = inputs,
        });

        const state_p = try self.taskStatePathAlloc(st, if (is_test) "processTestResources" else "processResources");
        defer self.gpa.free(state_p);

        if (!self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, out_dir)) {
            return .{ .status = .up_to_date, .action_key = ak };
        }

        if (!self.options.no_cache and !self.options.rerun_tasks) {
            if (try self.cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                try self.cas.materializeAction(self.gpa, &act, out_dir);
                try self.saveActOutputsToState(state_p, qname, &ak, act.outputs);
                return .{ .status = .from_cache, .action_key = ak };
            }
        }

        try fs_util.deleteTreeIfExists(self.io, out_dir);
        try fs_util.createDirPath(self.io, out_dir);
        for (inputs) |in| {
            const dst = try fs_util.resolvePath(self.gpa, out_dir, in.rel_path);
            defer self.gpa.free(dst);
            try fs_util.copyFileCreatingParents(self.io, in.abs_path, dst);
        }

        try self.storeOutputsInCasAndState(qname, &ak, out_dir, state_p);
        return .{ .status = .executed, .action_key = ak };
    }

    fn execCompileKotlin(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *ProjectRuntimeState,
        qname: []const u8,
        is_test: bool,
    ) !scheduler.TaskExecResult {
        const sub_set = if (is_test) "test" else "main";
        const kt_dir = try fs_util.path.join(self.gpa, &.{ proj.dir, "src", sub_set, "kotlin" });
        defer self.gpa.free(kt_dir);
        const out_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "kotlin", sub_set });
        defer self.gpa.free(out_dir);

        const kt_rel = try fs_util.collectFilesSorted(self.gpa, self.io, kt_dir, ".kt");
        defer fs_util.freeStringList(self.gpa, kt_rel);

        if (kt_rel.len == 0) {
            try fs_util.deleteTreeIfExists(self.io, out_dir);
            return .{ .status = .up_to_date };
        }

        const java_dir = try fs_util.path.join(self.gpa, &.{ proj.dir, "src", sub_set, "java" });
        defer self.gpa.free(java_dir);
        const java_rel = try fs_util.collectFilesSorted(self.gpa, self.io, java_dir, ".java");
        defer fs_util.freeStringList(self.gpa, java_rel);

        // Collect all inputs for action key
        var in_refs: std.ArrayList(fp.InputFileRef) = .empty;
        defer {
            for (in_refs.items) |r| {
                self.gpa.free(r.rel_path);
                self.gpa.free(r.abs_path);
            }
            in_refs.deinit(self.gpa);
        }

        var kt_abs = try self.gpa.alloc([]u8, kt_rel.len);
        defer {
            for (kt_abs) |p| self.gpa.free(p);
            self.gpa.free(kt_abs);
        }
        for (kt_rel, 0..) |rel, i| {
            kt_abs[i] = try fs_util.resolvePath(self.gpa, kt_dir, rel);
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "kt/{s}", .{rel}),
                .abs_path = try self.gpa.dupe(u8, kt_abs[i]),
            });
        }

        var java_abs = try self.gpa.alloc([]u8, java_rel.len);
        defer {
            for (java_abs) |p| self.gpa.free(p);
            self.gpa.free(java_abs);
        }
        for (java_rel, 0..) |rel, i| {
            java_abs[i] = try fs_util.resolvePath(self.gpa, java_dir, rel);
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "java/{s}", .{rel}),
                .abs_path = try self.gpa.dupe(u8, java_abs[i]),
            });
        }

        // Build classpath & dep hashes
        var cp: std.ArrayList([]const u8) = .empty;
        defer cp.deinit(self.gpa);
        var dep_hashes: std.ArrayList([64]u8) = .empty;
        defer dep_hashes.deinit(self.gpa);

        // Include main classes when compiling tests
        const main_kt_out = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "kotlin", "main" });
        defer self.gpa.free(main_kt_out);
        const main_java_out = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "java", "main" });
        defer self.gpa.free(main_java_out);
        if (is_test) {
            if (fs_util.dirExists(self.io, main_kt_out)) {
                try cp.append(self.gpa, main_kt_out);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, main_kt_out, "main-kt", &in_refs);
            }
            if (fs_util.dirExists(self.io, main_java_out)) {
                try cp.append(self.gpa, main_java_out);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, main_java_out, "main-java", &in_refs);
            }
        }

        const up_indices = try self.collectUpstreamProjects(st.project_idx, is_test, false);
        defer self.gpa.free(up_indices);
        for (up_indices) |uidx| {
            const ust = &self.project_states[uidx];
            try cp.append(self.gpa, ust.jar_path);
            if (ust.jar_sha256) |jsha| try dep_hashes.append(self.gpa, jsha);
        }

        if (getBucketDeps(st, is_test, false)) |res| {
            for (res.artifacts) |art| {
                try cp.append(self.gpa, art.jar_path);
                try dep_hashes.append(self.gpa, art.sha256);
            }
        }
        if (self.toolchains.kotlin.stdlib_sha256) |ssha| {
            try dep_hashes.append(self.gpa, ssha);
        }

        const jvm_tgt = proj.kotlin.jvm_target orelse (if (proj.java.release) |r| blk: {
            break :blk try std.fmt.allocPrint(self.gpa, "{d}", .{r});
        } else null);
        defer if (proj.kotlin.jvm_target == null and jvm_tgt != null) self.gpa.free(jvm_tgt.?);

        var flag_list: std.ArrayList([]const u8) = .empty;
        defer flag_list.deinit(self.gpa);
        if (jvm_tgt) |jt| try flag_list.append(self.gpa, jt);
        if (proj.kotlin.jvm_default) |jd| try flag_list.append(self.gpa, jd);

        const ak = try fp.computeActionKey(self.gpa, self.stat_cache, .{
            .task_name = qname,
            .tool_version = self.toolchains.kotlin.version,
            .flags = flag_list.items,
            .script_hashes = &.{ proj.script_sha256, self.ws.settings_sha256 },
            .input_files = in_refs.items,
            .dep_hashes = dep_hashes.items,
        });

        const state_p = try self.taskStatePathAlloc(st, if (is_test) "compileTestKotlin" else "compileKotlin");
        defer self.gpa.free(state_p);

        if (!self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, out_dir)) {
            return .{ .status = .up_to_date, .action_key = ak };
        }

        if (!self.options.no_cache and !self.options.rerun_tasks) {
            if (try self.cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                try self.cas.materializeAction(self.gpa, &act, out_dir);
                try self.saveActOutputsToState(state_p, qname, &ak, act.outputs);
                return .{ .status = .from_cache, .action_key = ak };
            }
        }

        try fs_util.deleteTreeIfExists(self.io, out_dir);
        const argfile = try fs_util.path.join(self.gpa, &.{
            st.build_dir,
            "tmp",
            if (is_test) "kotlinc-test.args" else "kotlinc-main.args",
        });
        defer self.gpa.free(argfile);

        const mod_name = try std.fmt.allocPrint(self.gpa, "{s}_{s}", .{ st.sanitized_name, sub_set });
        defer self.gpa.free(mod_name);

        const friend_slice: []const []const u8 = if (is_test and fs_util.dirExists(self.io, main_kt_out))
            &.{main_kt_out}
        else
            &.{};

        const cres = try kotlin_tc.compileKotlin(self.gpa, self.io, &self.toolchains.java, &self.toolchains.kotlin, .{
            .module_name = mod_name,
            .kt_sources = kt_abs,
            .java_sources = java_abs,
            .output_dir = out_dir,
            .argfile_path = argfile,
            .classpath = cp.items,
            .jvm_target = jvm_tgt,
            .jvm_default = proj.kotlin.jvm_default,
            .friend_paths = friend_slice,
            .cwd = proj.dir,
        }, self.build_metrics);

        if (!cres.success) {
            return .{ .status = .failed, .error_msg = cres.output, .action_key = ak };
        }
        self.gpa.free(cres.output);

        try self.storeOutputsInCasAndState(qname, &ak, out_dir, state_p);
        return .{ .status = .executed, .action_key = ak };
    }

    fn execCompileJava(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *ProjectRuntimeState,
        qname: []const u8,
        is_test: bool,
    ) !scheduler.TaskExecResult {
        const sub_set = if (is_test) "test" else "main";
        const java_dir = try fs_util.path.join(self.gpa, &.{ proj.dir, "src", sub_set, "java" });
        defer self.gpa.free(java_dir);
        const out_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "java", sub_set });
        defer self.gpa.free(out_dir);

        const java_rel = try fs_util.collectFilesSorted(self.gpa, self.io, java_dir, ".java");
        defer fs_util.freeStringList(self.gpa, java_rel);

        if (java_rel.len == 0) {
            try fs_util.deleteTreeIfExists(self.io, out_dir);
            return .{ .status = .up_to_date };
        }

        var in_refs: std.ArrayList(fp.InputFileRef) = .empty;
        defer {
            for (in_refs.items) |r| {
                self.gpa.free(r.rel_path);
                self.gpa.free(r.abs_path);
            }
            in_refs.deinit(self.gpa);
        }

        var java_abs = try self.gpa.alloc([]u8, java_rel.len);
        defer {
            for (java_abs) |p| self.gpa.free(p);
            self.gpa.free(java_abs);
        }
        for (java_rel, 0..) |rel, i| {
            java_abs[i] = try fs_util.resolvePath(self.gpa, java_dir, rel);
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "java/{s}", .{rel}),
                .abs_path = try self.gpa.dupe(u8, java_abs[i]),
            });
        }

        var cp: std.ArrayList([]const u8) = .empty;
        defer cp.deinit(self.gpa);
        var dep_hashes: std.ArrayList([64]u8) = .empty;
        defer dep_hashes.deinit(self.gpa);

        // Include sibling Kotlin output classes + main classes when compiling tests
        const kt_out = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "kotlin", sub_set });
        defer self.gpa.free(kt_out);
        if (fs_util.dirExists(self.io, kt_out)) {
            try cp.append(self.gpa, kt_out);
            try appendDirFileHashes(self.gpa, self.io, self.stat_cache, kt_out, "sibling-kt", &in_refs);
        }

        const main_kt_out = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "kotlin", "main" });
        defer self.gpa.free(main_kt_out);
        const main_java_out = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "java", "main" });
        defer self.gpa.free(main_java_out);
        if (is_test) {
            if (fs_util.dirExists(self.io, main_kt_out)) {
                try cp.append(self.gpa, main_kt_out);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, main_kt_out, "main-kt", &in_refs);
            }
            if (fs_util.dirExists(self.io, main_java_out)) {
                try cp.append(self.gpa, main_java_out);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, main_java_out, "main-java", &in_refs);
            }
        }

        const up_indices = try self.collectUpstreamProjects(st.project_idx, is_test, false);
        defer self.gpa.free(up_indices);
        for (up_indices) |uidx| {
            const ust = &self.project_states[uidx];
            try cp.append(self.gpa, ust.jar_path);
            if (ust.jar_sha256) |jsha| try dep_hashes.append(self.gpa, jsha);
        }

        if (getBucketDeps(st, is_test, false)) |res| {
            for (res.artifacts) |art| {
                try cp.append(self.gpa, art.jar_path);
                try dep_hashes.append(self.gpa, art.sha256);
            }
        }
        if (proj.hasKotlin()) {
            if (self.toolchains.kotlin.stdlib_jar) |sj| try cp.append(self.gpa, sj);
            if (self.toolchains.kotlin.stdlib_sha256) |ssha| try dep_hashes.append(self.gpa, ssha);
        }

        var flags: std.ArrayList([]const u8) = .empty;
        defer flags.deinit(self.gpa);
        var rel_buf: ?[]u8 = null;
        defer if (rel_buf) |rb| self.gpa.free(rb);
        if (proj.java.release) |r| {
            rel_buf = try std.fmt.allocPrint(self.gpa, "--release={d}", .{r});
            try flags.append(self.gpa, rel_buf.?);
        } else {
            if (proj.java.source_compat) |sc| try flags.append(self.gpa, sc);
            if (proj.java.target_compat) |tc_v| try flags.append(self.gpa, tc_v);
        }

        const ak = try fp.computeActionKey(self.gpa, self.stat_cache, .{
            .task_name = qname,
            .tool_version = self.toolchains.java.version,
            .flags = flags.items,
            .script_hashes = &.{ proj.script_sha256, self.ws.settings_sha256 },
            .input_files = in_refs.items,
            .dep_hashes = dep_hashes.items,
        });

        const state_p = try self.taskStatePathAlloc(st, if (is_test) "compileTestJava" else "compileJava");
        defer self.gpa.free(state_p);

        if (!self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, out_dir)) {
            return .{ .status = .up_to_date, .action_key = ak };
        }

        if (!self.options.no_cache and !self.options.rerun_tasks) {
            if (try self.cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                try self.cas.materializeAction(self.gpa, &act, out_dir);
                try self.saveActOutputsToState(state_p, qname, &ak, act.outputs);
                return .{ .status = .from_cache, .action_key = ak };
            }
        }

        try fs_util.deleteTreeIfExists(self.io, out_dir);
        const argfile = try fs_util.path.join(self.gpa, &.{
            st.build_dir,
            "tmp",
            if (is_test) "javac-test.args" else "javac-main.args",
        });
        defer self.gpa.free(argfile);

        const cres = try java_tc.compileJava(self.gpa, self.io, &self.toolchains.java, .{
            .source_files = java_abs,
            .output_dir = out_dir,
            .argfile_path = argfile,
            .classpath = cp.items,
            .release = proj.java.release,
            .source_compat = proj.java.source_compat,
            .target_compat = proj.java.target_compat,
            .cwd = proj.dir,
        }, self.build_metrics);

        if (!cres.success) {
            return .{ .status = .failed, .error_msg = cres.output, .action_key = ak };
        }
        self.gpa.free(cres.output);

        try self.storeOutputsInCasAndState(qname, &ak, out_dir, state_p);
        return .{ .status = .executed, .action_key = ak };
    }

    fn execJar(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *ProjectRuntimeState,
        qname: []const u8,
    ) !scheduler.TaskExecResult {
        const kt_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "kotlin", "main" });
        defer self.gpa.free(kt_dir);
        const java_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "java", "main" });
        defer self.gpa.free(java_dir);
        const res_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "resources", "main" });
        defer self.gpa.free(res_dir);

        var in_dirs: std.ArrayList([]const u8) = .empty;
        defer in_dirs.deinit(self.gpa);
        var in_refs: std.ArrayList(fp.InputFileRef) = .empty;
        defer {
            for (in_refs.items) |r| {
                self.gpa.free(r.rel_path);
                self.gpa.free(r.abs_path);
            }
            in_refs.deinit(self.gpa);
        }

        if (fs_util.dirExists(self.io, kt_dir)) {
            try in_dirs.append(self.gpa, kt_dir);
            try appendDirFileHashes(self.gpa, self.io, self.stat_cache, kt_dir, "kt", &in_refs);
        }
        if (fs_util.dirExists(self.io, java_dir)) {
            try in_dirs.append(self.gpa, java_dir);
            try appendDirFileHashes(self.gpa, self.io, self.stat_cache, java_dir, "java", &in_refs);
        }
        if (fs_util.dirExists(self.io, res_dir)) {
            try in_dirs.append(self.gpa, res_dir);
            try appendDirFileHashes(self.gpa, self.io, self.stat_cache, res_dir, "res", &in_refs);
        }

        const ak = try fp.computeActionKey(self.gpa, self.stat_cache, .{
            .task_name = qname,
            .tool_version = "eldrag-jar-v1",
            .flags = if (proj.java.main_class) |mc| &.{ mc, proj.version } else &.{proj.version},
            .script_hashes = &.{ proj.script_sha256, self.ws.settings_sha256 },
            .input_files = in_refs.items,
        });

        const state_p = try self.taskStatePathAlloc(st, "jar");
        defer self.gpa.free(state_p);

        if (!self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, null)) {
            st.jar_sha256 = try self.stat_cache.hashFile(st.jar_path);
            return .{ .status = .up_to_date, .action_key = ak };
        }

        if (!self.options.no_cache and !self.options.rerun_tasks) {
            if (try self.cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                if (act.outputs.len == 1) {
                    const bp = try self.cas.blobPathAlloc(self.gpa, &act.outputs[0].sha256);
                    defer self.gpa.free(bp);
                    try fs_util.copyFileCreatingParents(self.io, bp, st.jar_path);
                    st.jar_sha256 = act.outputs[0].sha256;
                    const rec = [_]fp.OutputFileRecord{.{
                        .rel_path = st.jar_path,
                        .sha256 = act.outputs[0].sha256,
                        .size = act.outputs[0].size,
                    }};
                    try fp.saveTaskState(self.gpa, self.io, state_p, qname, &ak, &rec);
                    return .{ .status = .from_cache, .action_key = ak };
                }
            }
        }

        try jar_writer.writeDeterministicJar(self.gpa, self.io, .{
            .main_class = proj.java.main_class,
            .input_dirs = in_dirs.items,
            .output_jar_path = st.jar_path,
        });

        const put_res = try self.cas.putFile(st.jar_path, .artifact);
        st.jar_sha256 = put_res.sha256;

        try self.cas.putAction(qname, &ak, &.{.{
            .rel_path = fs_util.path.basename(st.jar_path),
            .sha256 = put_res.sha256,
            .size = put_res.size,
        }});
        try fp.saveTaskState(self.gpa, self.io, state_p, qname, &ak, &.{.{
            .rel_path = st.jar_path,
            .sha256 = put_res.sha256,
            .size = put_res.size,
        }});

        return .{ .status = .executed, .action_key = ak };
    }

    fn execInstallDist(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *ProjectRuntimeState,
        qname: []const u8,
    ) !scheduler.TaskExecResult {
        const main_class = proj.java.main_class orelse return .{ .status = .up_to_date };

        const install_root = try fs_util.path.join(self.gpa, &.{ st.build_dir, "install", proj.name });
        defer self.gpa.free(install_root);

        var dep_hashes: std.ArrayList([64]u8) = .empty;
        defer dep_hashes.deinit(self.gpa);
        if (st.jar_sha256) |jsha| {
            try dep_hashes.append(self.gpa, jsha);
        } else if (fs_util.fileExists(self.io, st.jar_path)) {
            try dep_hashes.append(self.gpa, try self.stat_cache.hashFile(st.jar_path));
        }

        const up_indices = try self.collectUpstreamProjects(st.project_idx, false, true);
        defer self.gpa.free(up_indices);
        for (up_indices) |uidx| {
            const ust = &self.project_states[uidx];
            if (ust.jar_sha256) |jsha| {
                try dep_hashes.append(self.gpa, jsha);
            } else if (fs_util.fileExists(self.io, ust.jar_path)) {
                try dep_hashes.append(self.gpa, try self.stat_cache.hashFile(ust.jar_path));
            }
        }
        if (getBucketDeps(st, false, true)) |res| {
            for (res.artifacts) |art| {
                if (!std.mem.endsWith(u8, art.jar_path, ".jar")) continue;
                try dep_hashes.append(self.gpa, art.sha256);
            }
        }
        if (proj.hasKotlin()) {
            if (self.toolchains.kotlin.stdlib_sha256) |ssha| try dep_hashes.append(self.gpa, ssha);
        }

        var flag_list: std.ArrayList([]const u8) = .empty;
        defer flag_list.deinit(self.gpa);
        try flag_list.append(self.gpa, main_class);
        for (proj.java.default_jvm_args) |arg| try flag_list.append(self.gpa, arg);

        const ak = try fp.computeActionKey(self.gpa, self.stat_cache, .{
            .task_name = qname,
            .tool_version = "eldrag-installdist-v1",
            .flags = flag_list.items,
            .script_hashes = &.{ proj.script_sha256, self.ws.settings_sha256 },
            .dep_hashes = dep_hashes.items,
        });

        const state_p = try self.taskStatePathAlloc(st, "installDist");
        defer self.gpa.free(state_p);
        if (!self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, install_root)) {
            return .{ .status = .up_to_date, .action_key = ak };
        }

        const bin_dir = try fs_util.path.join(self.gpa, &.{ install_root, "bin" });
        defer self.gpa.free(bin_dir);
        const lib_dir = try fs_util.path.join(self.gpa, &.{ install_root, "lib" });
        defer self.gpa.free(lib_dir);

        try fs_util.deleteTreeIfExists(self.io, install_root);
        try fs_util.createDirPath(self.io, bin_dir);
        try fs_util.createDirPath(self.io, lib_dir);

        var cp_names: std.ArrayList([]u8) = .empty;
        defer {
            for (cp_names.items) |n| self.gpa.free(n);
            cp_names.deinit(self.gpa);
        }
        var seen = std.StringHashMap(void).init(self.gpa);
        defer seen.deinit();

        const CopyHelper = struct {
            fn stageJarAs(
                gpa: Allocator,
                io: Io,
                dst_lib_dir: []const u8,
                src_jar: []const u8,
                dst_name: []const u8,
                seen_map: *std.StringHashMap(void),
                names: *std.ArrayList([]u8),
            ) !void {
                if (!fs_util.fileExists(io, src_jar)) return;
                if (seen_map.contains(dst_name)) return;
                const dst = try fs_util.path.join(gpa, &.{ dst_lib_dir, dst_name });
                defer gpa.free(dst);
                try fs_util.copyFileCreatingParents(io, src_jar, dst);
                const owned = try gpa.dupe(u8, dst_name);
                errdefer gpa.free(owned);
                try seen_map.put(owned, {});
                try names.append(gpa, owned);
            }
        };

        try CopyHelper.stageJarAs(self.gpa, self.io, lib_dir, st.jar_path, fs_util.path.basename(st.jar_path), &seen, &cp_names);

        for (up_indices) |uidx| {
            const up_jar = self.project_states[uidx].jar_path;
            try CopyHelper.stageJarAs(self.gpa, self.io, lib_dir, up_jar, fs_util.path.basename(up_jar), &seen, &cp_names);
        }

        var has_stdlib = false;
        if (getBucketDeps(st, false, true)) |res| {
            for (res.artifacts) |art| {
                if (!std.mem.endsWith(u8, art.jar_path, ".jar")) continue;
                const nice_name = if (art.coord.classifier) |cls|
                    try std.fmt.allocPrint(self.gpa, "{s}-{s}-{s}.jar", .{ art.coord.artifact, art.coord.version, cls })
                else
                    try std.fmt.allocPrint(self.gpa, "{s}-{s}.jar", .{ art.coord.artifact, art.coord.version });
                defer self.gpa.free(nice_name);
                try CopyHelper.stageJarAs(self.gpa, self.io, lib_dir, art.jar_path, nice_name, &seen, &cp_names);
                if (std.mem.eql(u8, art.coord.artifact, "kotlin-stdlib")) {
                    has_stdlib = true;
                }
            }
        }
        if (proj.hasKotlin() and !has_stdlib) {
            if (self.toolchains.kotlin.stdlib_jar) |sj| {
                const std_name = try std.fmt.allocPrint(self.gpa, "kotlin-stdlib-{s}.jar", .{proj.kotlinVersion()});
                defer self.gpa.free(std_name);
                try CopyHelper.stageJarAs(self.gpa, self.io, lib_dir, sj, std_name, &seen, &cp_names);
            }
        }

        // Derive <APP_NAME>_OPTS environment variable name (e.g. yomi-host -> YOMI_HOST_OPTS)
        var env_var_buf: std.ArrayList(u8) = .empty;
        defer env_var_buf.deinit(self.gpa);
        for (proj.name) |ch| {
            if (std.ascii.isAlphanumeric(ch)) {
                try env_var_buf.append(self.gpa, std.ascii.toUpper(ch));
            } else {
                try env_var_buf.append(self.gpa, '_');
            }
        }
        try env_var_buf.appendSlice(self.gpa, "_OPTS");

        // Build POSIX launcher script matching Gradle's installDist conventions
        var sh: std.ArrayList(u8) = .empty;
        defer sh.deinit(self.gpa);
        try sh.appendSlice(self.gpa, "#!/bin/sh\nset -e\n");
        try sh.appendSlice(self.gpa, "PRG=\"$0\"\n");
        try sh.appendSlice(self.gpa, "while [ -h \"$PRG\" ]; do\n");
        try sh.appendSlice(self.gpa, "  ls=$(ls -ld \"$PRG\")\n");
        try sh.appendSlice(self.gpa, "  link=$(expr \"$ls\" : '.*-> \\(.*\\)$')\n");
        try sh.appendSlice(self.gpa, "  if expr \"$link\" : '/.*' >/dev/null; then PRG=\"$link\"; else PRG=\"$(dirname \"$PRG\")/$link\"; fi\n");
        try sh.appendSlice(self.gpa, "done\n");
        try sh.appendSlice(self.gpa, "APP_HOME=\"$(cd \"$(dirname \"$PRG\")/..\" && pwd -P)\"\n");
        try sh.appendSlice(self.gpa, "if [ -n \"$JAVA_HOME\" ]; then JAVACMD=\"$JAVA_HOME/bin/java\"; else JAVACMD=\"java\"; fi\n");
        try sh.appendSlice(self.gpa, "CLASSPATH=");
        for (cp_names.items, 0..) |name, idx| {
            if (idx > 0) try sh.append(self.gpa, ':');
            try sh.appendSlice(self.gpa, "\"$APP_HOME/lib/");
            try sh.appendSlice(self.gpa, name);
            try sh.append(self.gpa, '"');
        }
        try sh.append(self.gpa, '\n');
        try sh.appendSlice(self.gpa, "exec \"$JAVACMD\"");
        for (proj.java.default_jvm_args) |arg| {
            try sh.appendSlice(self.gpa, " \"");
            try sh.appendSlice(self.gpa, arg);
            try sh.append(self.gpa, '"');
        }
        try sh.appendSlice(self.gpa, " $JAVA_OPTS $");
        try sh.appendSlice(self.gpa, env_var_buf.items);
        try sh.appendSlice(self.gpa, " -classpath \"$CLASSPATH\" \"");
        try sh.appendSlice(self.gpa, main_class);
        try sh.appendSlice(self.gpa, "\" \"$@\"\n");

        const sh_path = try fs_util.path.join(self.gpa, &.{ bin_dir, proj.name });
        defer self.gpa.free(sh_path);
        try fs_util.writeFileAtomic(self.gpa, self.io, sh_path, sh.items);

        if (@import("builtin").os.tag != .windows) {
            const ch_res = try std.process.run(self.gpa, self.io, .{
                .argv = &.{ "chmod", "+x", sh_path },
                .stdout_limit = .limited(64 * 1024),
                .stderr_limit = .limited(64 * 1024),
            });
            self.gpa.free(ch_res.stdout);
            self.gpa.free(ch_res.stderr);
        }

        // Also write Windows .bat launcher
        var bat: std.ArrayList(u8) = .empty;
        defer bat.deinit(self.gpa);
        try bat.appendSlice(self.gpa, "@echo off\r\nsetlocal\r\nset APP_HOME=%~dp0..\r\n");
        try bat.appendSlice(self.gpa, "if defined JAVA_HOME (set JAVACMD=\"%JAVA_HOME%\\bin\\java.exe\") else (set JAVACMD=java.exe)\r\n");
        try bat.appendSlice(self.gpa, "set CLASSPATH=");
        for (cp_names.items, 0..) |name, idx| {
            if (idx > 0) try bat.append(self.gpa, ';');
            try bat.appendSlice(self.gpa, "%APP_HOME%\\lib\\");
            try bat.appendSlice(self.gpa, name);
        }
        try bat.appendSlice(self.gpa, "\r\n%JAVACMD%");
        for (proj.java.default_jvm_args) |arg| {
            try bat.append(self.gpa, ' ');
            try bat.appendSlice(self.gpa, arg);
        }
        try bat.appendSlice(self.gpa, " %JAVA_OPTS% %");
        try bat.appendSlice(self.gpa, env_var_buf.items);
        try bat.appendSlice(self.gpa, "% -classpath \"%CLASSPATH%\" ");
        try bat.appendSlice(self.gpa, main_class);
        try bat.appendSlice(self.gpa, " %*\r\n");

        const bat_name = try std.fmt.allocPrint(self.gpa, "{s}.bat", .{proj.name});
        defer self.gpa.free(bat_name);
        const bat_path = try fs_util.path.join(self.gpa, &.{ bin_dir, bat_name });
        defer self.gpa.free(bat_path);
        try fs_util.writeFileAtomic(self.gpa, self.io, bat_path, bat.items);

        var out_recs: std.ArrayList(fp.OutputFileRecord) = .empty;
        defer {
            for (out_recs.items) |r| self.gpa.free(r.rel_path);
            out_recs.deinit(self.gpa);
        }
        const out_files = try fs_util.collectFilesSorted(self.gpa, self.io, install_root, null);
        defer fs_util.freeStringList(self.gpa, out_files);
        for (out_files) |rel| {
            const full = try fs_util.path.join(self.gpa, &.{ install_root, rel });
            defer self.gpa.free(full);
            const fsha = try self.stat_cache.hashFile(full);
            const fst = try fs_util.statFile(self.io, full);
            try out_recs.append(self.gpa, .{
                .rel_path = try self.gpa.dupe(u8, rel),
                .sha256 = fsha,
                .size = fst.size,
            });
        }
        try fp.saveTaskState(self.gpa, self.io, state_p, qname, &ak, out_recs.items);

        return .{ .status = .executed, .action_key = ak };
    }

    fn execTestRun(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *ProjectRuntimeState,
        qname: []const u8,
    ) !scheduler.TaskExecResult {
        const test_java_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "java", "test" });
        defer self.gpa.free(test_java_dir);
        const test_kt_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "kotlin", "test" });
        defer self.gpa.free(test_kt_dir);
        const test_res_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "resources", "test" });
        defer self.gpa.free(test_res_dir);

        var test_dirs: std.ArrayList([]const u8) = .empty;
        defer test_dirs.deinit(self.gpa);
        if (fs_util.dirExists(self.io, test_java_dir)) try test_dirs.append(self.gpa, test_java_dir);
        if (fs_util.dirExists(self.io, test_kt_dir)) try test_dirs.append(self.gpa, test_kt_dir);
        if (test_dirs.items.len == 0) {
            return .{ .status = .up_to_date };
        }

        // Build full test runtime classpath + action key
        var cp: std.ArrayList([]const u8) = .empty;
        defer cp.deinit(self.gpa);
        var in_refs: std.ArrayList(fp.InputFileRef) = .empty;
        defer {
            for (in_refs.items) |r| {
                self.gpa.free(r.rel_path);
                self.gpa.free(r.abs_path);
            }
            in_refs.deinit(self.gpa);
        }
        var dep_hashes: std.ArrayList([64]u8) = .empty;
        defer dep_hashes.deinit(self.gpa);

        const main_kt_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "kotlin", "main" });
        defer self.gpa.free(main_kt_dir);
        const main_java_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "classes", "java", "main" });
        defer self.gpa.free(main_java_dir);
        const main_res_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "resources", "main" });
        defer self.gpa.free(main_res_dir);

        for ([_]struct { p: []const u8, tag: []const u8 }{
            .{ .p = test_kt_dir, .tag = "test-kt" },
            .{ .p = test_java_dir, .tag = "test-java" },
            .{ .p = test_res_dir, .tag = "test-res" },
            .{ .p = main_kt_dir, .tag = "main-kt" },
            .{ .p = main_java_dir, .tag = "main-java" },
            .{ .p = main_res_dir, .tag = "main-res" },
        }) |entry| {
            if (fs_util.dirExists(self.io, entry.p)) {
                try cp.append(self.gpa, entry.p);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, entry.p, entry.tag, &in_refs);
            }
        }

        const up_indices = try self.collectUpstreamProjects(st.project_idx, true, true);
        defer self.gpa.free(up_indices);
        for (up_indices) |uidx| {
            const ust = &self.project_states[uidx];
            try cp.append(self.gpa, ust.jar_path);
            if (ust.jar_sha256) |jsha| try dep_hashes.append(self.gpa, jsha);
        }

        var runner_kind: java_tc.TestRunnerKind = .auto;
        if (getBucketDeps(st, true, true)) |res| {
            for (res.artifacts) |art| {
                try cp.append(self.gpa, art.jar_path);
                try dep_hashes.append(self.gpa, art.sha256);
                if (std.mem.eql(u8, art.coord.group, "org.junit.platform") and
                    (std.mem.eql(u8, art.coord.artifact, "junit-platform-console-standalone") or
                        std.mem.eql(u8, art.coord.artifact, "junit-platform-console")))
                {
                    runner_kind = .junit5;
                } else if (std.mem.eql(u8, art.coord.group, "junit") and std.mem.eql(u8, art.coord.artifact, "junit")) {
                    if (runner_kind != .junit5) runner_kind = .junit4;
                }
            }
        }
        if (proj.hasKotlin()) {
            if (self.toolchains.kotlin.stdlib_jar) |sj| try cp.append(self.gpa, sj);
            if (self.toolchains.kotlin.stdlib_sha256) |ssha| try dep_hashes.append(self.gpa, ssha);
        }

        const ak = try fp.computeActionKey(self.gpa, self.stat_cache, .{
            .task_name = qname,
            .tool_version = self.toolchains.java.version,
            .flags = if (proj.use_junit_platform) &.{"junit5"} else &.{"default"},
            .script_hashes = &.{ proj.script_sha256, self.ws.settings_sha256 },
            .input_files = in_refs.items,
            .dep_hashes = dep_hashes.items,
        });

        const state_p = try self.taskStatePathAlloc(st, "test");
        defer self.gpa.free(state_p);

        if (!self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, null)) {
            return .{ .status = .up_to_date, .action_key = ak };
        }

        const tres = try java_tc.runTests(self.gpa, self.io, &self.toolchains.java, .{
            .test_class_dirs = test_dirs.items,
            .classpath = cp.items,
            .jvm_args = proj.java.test_jvm_args,
            .cwd = proj.dir,
            .runner = runner_kind,
        }, self.build_metrics);

        if (!tres.success) {
            return .{ .status = .failed, .error_msg = tres.output, .action_key = ak };
        }
        self.gpa.free(tres.output);

        try fp.saveTaskState(self.gpa, self.io, state_p, qname, &ak, &.{});
        return .{ .status = .executed, .action_key = ak };
    }

    fn execClean(self: *BuildPlan, st: *ProjectRuntimeState) !scheduler.TaskExecResult {
        try fs_util.deleteTreeIfExists(self.io, st.build_dir);
        for ([_][]const u8{
            "processResources",
            "processTestResources",
            "compileKotlin",
            "compileJava",
            "jar",
            "compileTestKotlin",
            "compileTestJava",
            "test",
        }) |tname| {
            const sp = try self.taskStatePathAlloc(st, tname);
            defer self.gpa.free(sp);
            fs_util.deleteFileIfExists(self.io, sp) catch {};
        }
        return .{ .status = .executed };
    }

    fn execCustom(
        self: *BuildPlan,
        proj: *const model.ProjectConfig,
        st: *ProjectRuntimeState,
        qname: []const u8,
        c_idx: usize,
    ) !scheduler.TaskExecResult {
        const ct = proj.custom_tasks.items[c_idx];
        if (ct.argv.len == 0) return .{ .status = .up_to_date };

        if (self.build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(self.gpa, self.io, .{
            .argv = ct.argv,
            .cwd = .{ .path = proj.dir },
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
        defer {
            self.gpa.free(res.stdout);
            self.gpa.free(res.stderr);
        }
        _ = st;
        _ = qname;
        if (!res.term.success()) {
            const out = try java_tc.joinOutput(self.gpa, res.stdout, res.stderr);
            return .{ .status = .failed, .error_msg = out };
        }
        return .{ .status = .executed };
    }

    fn storeOutputsInCasAndState(
        self: *BuildPlan,
        qname: []const u8,
        ak: *const [64]u8,
        out_dir: []const u8,
        state_path: []const u8,
    ) !void {
        const snap = try fp.collectOutputsSnapshot(self.gpa, self.io, out_dir);
        defer fp.freeOutputSnapshot(self.gpa, snap);

        var act_outs = try self.gpa.alloc(cas_mod.ActionOutput, snap.len);
        defer self.gpa.free(act_outs);
        var state_outs = try self.gpa.alloc(fp.OutputFileRecord, snap.len);
        defer self.gpa.free(state_outs);

        for (snap, 0..) |s, i| {
            const abs = try fs_util.resolvePath(self.gpa, out_dir, s.rel_path);
            defer self.gpa.free(abs);
            const pr = try self.cas.putFile(abs, .artifact);
            act_outs[i] = .{ .rel_path = s.rel_path, .sha256 = pr.sha256, .size = pr.size };
            state_outs[i] = .{ .rel_path = s.rel_path, .sha256 = pr.sha256, .size = pr.size };
        }

        try self.cas.putAction(qname, ak, act_outs);
        try fp.saveTaskState(self.gpa, self.io, state_path, qname, ak, state_outs);
    }

    fn saveActOutputsToState(
        self: *BuildPlan,
        state_path: []const u8,
        qname: []const u8,
        ak: *const [64]u8,
        outputs: []const cas_mod.OwnedActionOutput,
    ) !void {
        const recs = try self.gpa.alloc(fp.OutputFileRecord, outputs.len);
        defer self.gpa.free(recs);
        for (outputs, 0..) |o, i| {
            recs[i] = .{ .rel_path = o.rel_path, .sha256 = o.sha256, .size = o.size };
        }
        try fp.saveTaskState(self.gpa, self.io, state_path, qname, ak, recs);
    }

    /// Runs the application target project using `java -cp ... <mainClass> <args...>`.
    pub fn runApplication(
        self: *BuildPlan,
        project_selector: ?[]const u8,
        app_args: []const []const u8,
    ) !struct { success: bool, stdout: []u8, stderr: []u8, exit_code: u8 } {
        const target_idx: usize = blk: {
            if (project_selector) |ps| {
                break :blk self.ws.findProjectIndex(ps) orelse return error.UnknownProject;
            }
            for (self.ws.projects.items, 0..) |p, idx| {
                if (p.java.main_class != null) break :blk idx;
            }
            return error.NoMainClassConfigured;
        };

        const proj = &self.ws.projects.items[target_idx];
        const main_cls = proj.java.main_class orelse return error.NoMainClassConfigured;
        const st = &self.project_states[target_idx];

        var cp: std.ArrayList([]const u8) = .empty;
        defer cp.deinit(self.gpa);
        try cp.append(self.gpa, st.jar_path);

        const up_indices = try self.collectUpstreamProjects(target_idx, false, true);
        defer self.gpa.free(up_indices);
        for (up_indices) |uidx| {
            try cp.append(self.gpa, self.project_states[uidx].jar_path);
        }
        if (getBucketDeps(st, false, true)) |res| {
            for (res.artifacts) |art| try cp.append(self.gpa, art.jar_path);
        }
        if (proj.hasKotlin()) {
            if (self.toolchains.kotlin.stdlib_jar) |sj| try cp.append(self.gpa, sj);
        } else {
            // If an upstream project uses Kotlin, include kotlin-stdlib on runtime classpath
            for (up_indices) |uidx| {
                if (self.ws.projects.items[uidx].hasKotlin()) {
                    if (self.toolchains.kotlin.stdlib_jar) |sj| try cp.append(self.gpa, sj);
                    break;
                }
            }
        }

        const cp_str = try std.mem.join(self.gpa, ":", cp.items);
        defer self.gpa.free(cp_str);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.appendSlice(self.gpa, &.{ self.toolchains.java.java_path, "-cp", cp_str, main_cls });
        try argv.appendSlice(self.gpa, app_args);

        if (self.build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(self.gpa, self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = proj.dir },
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(16 * 1024 * 1024),
        });

        const code: u8 = switch (res.term) {
            .exited => |c| c,
            else => 1,
        };
        return .{
            .success = res.term.success(),
            .stdout = res.stdout,
            .stderr = res.stderr,
            .exit_code = code,
        };
    }
};

fn appendDirFileHashes(
    gpa: Allocator,
    io: Io,
    stat_cache: *fp.StatCache,
    dir_path: []const u8,
    prefix: []const u8,
    out: *std.ArrayList(fp.InputFileRef),
) !void {
    _ = stat_cache;
    const files = try fs_util.collectFilesSorted(gpa, io, dir_path, null);
    defer fs_util.freeStringList(gpa, files);
    for (files) |rel| {
        try out.append(gpa, .{
            .rel_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, rel }),
            .abs_path = try fs_util.resolvePath(gpa, dir_path, rel),
        });
    }
}

pub fn qualifyTaskName(gpa: Allocator, project_path: []const u8, task_name: []const u8) ![]u8 {
    if (std.mem.eql(u8, project_path, ":")) {
        return std.fmt.allocPrint(gpa, ":{s}", .{task_name});
    }
    return std.fmt.allocPrint(gpa, "{s}:{s}", .{ project_path, task_name });
}

fn sanitizeProjectName(gpa: Allocator, project_path: []const u8) ![]u8 {
    if (std.mem.eql(u8, project_path, ":")) return gpa.dupe(u8, "root");
    const stripped = if (project_path.len > 0 and project_path[0] == ':') project_path[1..] else project_path;
    const out = try gpa.dupe(u8, stripped);
    std.mem.replaceScalar(u8, out, ':', '_');
    std.mem.replaceScalar(u8, out, '/', '_');
    return out;
}

test "BuildPlan executes multi-module Java + Kotlin build, incremental no-op, and CAS FROM-CACHE restore" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const manifest = @import("model/manifest.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const has_kotlinc = fs_util.fileExists(io, "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc");

    // Create 2-module workspace: :core (Java) and :app (Java or Kotlin+Java)
    const settings_p = try fs_util.path.join(gpa, &.{ base, "settings.gradle.kts" });
    defer gpa.free(settings_p);
    try fs_util.writeFileAtomic(gpa, io, settings_p,
        \\rootProject.name = "e2e-test"
        \\include(":core", ":app")
    );

    const core_gradle = try fs_util.path.join(gpa, &.{ base, "core", "build.gradle.kts" });
    defer gpa.free(core_gradle);
    try fs_util.writeFileAtomic(gpa, io, core_gradle,
        \\plugins { `java-library` }
        \\group = "demo"
        \\version = "1.0.0"
    );

    const core_src = try fs_util.path.join(gpa, &.{ base, "core", "src", "main", "java", "demo", "CoreMath.java" });
    defer gpa.free(core_src);
    try fs_util.writeFileAtomic(gpa, io, core_src,
        \\package demo;
        \\public class CoreMath {
        \\    public static int doubleIt(int x) { return x * 2; }
        \\}
    );

    const app_gradle = try fs_util.path.join(gpa, &.{ base, "app", "build.gradle.kts" });
    defer gpa.free(app_gradle);
    if (has_kotlinc) {
        try fs_util.writeFileAtomic(gpa, io, app_gradle,
            \\plugins {
            \\    application
            \\    kotlin("jvm") version "2.3.10"
            \\}
            \\dependencies { implementation(project(":core")) }
            \\application { mainClass.set("demo.AppKt") }
        );
        const app_kt = try fs_util.path.join(gpa, &.{ base, "app", "src", "main", "kotlin", "demo", "App.kt" });
        defer gpa.free(app_kt);
        try fs_util.writeFileAtomic(gpa, io, app_kt,
            \\package demo
            \\fun main() {
            \\    println("RESULT=" + CoreMath.doubleIt(21))
            \\}
        );
    } else {
        try fs_util.writeFileAtomic(gpa, io, app_gradle,
            \\plugins { application }
            \\dependencies { implementation(project(":core")) }
            \\application { mainClass.set("demo.App") }
        );
        const app_java = try fs_util.path.join(gpa, &.{ base, "app", "src", "main", "java", "demo", "App.java" });
        defer gpa.free(app_java);
        try fs_util.writeFileAtomic(gpa, io, app_java,
            \\package demo;
            \\public class App {
            \\    public static void main(String[] args) {
            \\        System.out.println("RESULT=" + CoreMath.doubleIt(21));
            \\    }
            \\}
        );
    }

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ base, ".eldrag", "stat-cache.json" });
    defer gpa.free(stat_path);

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags);
    defer ws.deinit();

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 64 * 1024 * 1024);
    defer cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();
    if (has_kotlinc) try reg.ensureKotlin(.{}, &cas);

    // 1. Cold build
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
        defer sum.deinit();
        try testing.expect(sum.success);
        try testing.expect(sum.executed >= 3);

        const run_res = try plan.runApplication(":app", &.{});
        defer {
            gpa.free(run_res.stdout);
            gpa.free(run_res.stderr);
        }
        try testing.expect(run_res.success);
        try testing.expect(std.mem.indexOf(u8, run_res.stdout, "RESULT=42") != null);
    }

    // 2. No-op build -> 0 executed, all up-to-date
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
        defer sum.deinit();
        try testing.expect(sum.success);
        try testing.expectEqual(@as(usize, 0), sum.executed);
        try testing.expectEqual(@as(usize, 0), sum.from_cache);
    }

    // 3. Clean + rebuild -> restored FROM-CACHE!
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var clean_sum = try plan.execute(&.{"clean"}, .{ .max_jobs = 1 }, null);
        defer clean_sum.deinit();
        try testing.expect(clean_sum.success);
    }
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
        defer sum.deinit();
        try testing.expect(sum.success);
        try testing.expectEqual(@as(usize, 0), sum.executed);
        try testing.expect(sum.from_cache >= 3);
    }
}
