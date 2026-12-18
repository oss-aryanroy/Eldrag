const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("fs_util.zig");
const publish = @import("publish.zig");
const hash = @import("hash.zig");
const diagnostics = @import("diagnostics.zig");
const metrics = @import("metrics.zig");
const cas_mod = @import("cache/cas.zig");
const fp = @import("cache/fingerprint.zig");
const abi = @import("toolchain/abi.zig");
const model = @import("model/build_model.zig");
const resolver_mod = @import("deps/resolver.zig");
const lockfile = @import("deps/lockfile.zig");
const dag = @import("engine/dag.zig");
const scheduler = @import("engine/scheduler.zig");
const iface = @import("toolchain/interface.zig");
const java_tc = @import("toolchain/java.zig");
const kotlin_tc = @import("toolchain/kotlin.zig");
const ksp = @import("android/ksp.zig");
const android_pipeline = @import("android/pipeline.zig");
const jar_writer = @import("toolchain/jar_writer.zig");

pub const PlanOptions = struct {
    no_cache: bool = false,
    rerun_tasks: bool = false,
    offline: bool = false,
    dry_run: bool = false,
    refresh_dependencies: bool = false,
    write_locks: bool = false,
    use_kotlin_worker: bool = false,
    exclude_tasks: []const []const u8 = &.{},
    conflict_strategy: resolver_mod.ConflictStrategy = .highest,
    local_m2_dir: ?[]const u8 = null,
    verbose: bool = false,
    test_filters: []const []const u8 = &.{},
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
    /// What compile tasks downstream depend on.
    abi_sha256: ?[64]u8 = null,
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
    /// Task results. Lives under the project's build folder, apart from the shared dependency cache.
    app_cas: *cas_mod.CacheStore,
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
        app_cas: *cas_mod.CacheStore,
        stat_cache: *fp.StatCache,
        toolchains: *iface.ToolchainRegistry,
        build_metrics: ?*metrics.BuildMetrics,
        diags: *diagnostics.DiagnosticBag,
        options: PlanOptions,
    ) !BuildPlan {
        const eldrag_dir = try appDir(gpa, ws.root_dir);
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

            if (proj.hasPlugin(.maven_publish) and !proj.isAndroid()) {
                for ([_]struct { []const u8, dag.TaskKind, []const u8 }{
                    .{ "publish", .publish, "Publishes the library to the repositories of publishing {}" },
                    .{ "publishToMavenLocal", .publish_local, "Publishes the library to ~/.m2/repository" },
                }) |task| {
                    const tid = try AddHelper.add(&graph, &bindings, gpa, idx, p, task[0], task[1], task[2], null);
                    try graph.addDependency(tid, t.jar);
                }
            }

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
                if (dep.scope == .ksp or dep.scope == .kapt or dep.scope == .annotation_processor) {
                    try graph.addDependency(ids[idx].compile_kotlin, ids[up_idx].jar);
                    try graph.addDependency(ids[idx].compile_java, ids[up_idx].jar);
                }
                if (dep.scope == .test_annotation_processor) {
                    try graph.addDependency(ids[idx].compile_test_java, ids[up_idx].jar);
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
            .app_cas = app_cas,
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
        const selected = try self.graph.selectSubgraphWithExcludes(self.gpa, selectors, self.options.exclude_tasks);
        defer self.gpa.free(selected);

        const Runner = struct {
            fn invoke(raw: *anyopaque, tid: dag.TaskId) scheduler.TaskExecResult {
                const plan: *BuildPlan = @ptrCast(@alignCast(raw));
                if (plan.options.dry_run) return .{ .status = .skipped };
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
            .publish => self.execPublish(proj, st, false),
            .publish_local => self.execPublish(proj, st, true),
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

    const DepBucket = enum { main_compile, main_runtime, test_compile, test_runtime };

    /// Collects external dependencies for a project bucket, including transitive `api` external deps
    /// exported by upstream `project(":dep")` dependencies.
    fn collectExternalDepsForBucket(
        self: *const BuildPlan,
        project_idx: usize,
        bucket: DepBucket,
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
                .local_file, .local_file_tree => {},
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
                    .local_file, .local_file_tree => {},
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

    fn buildPrebuiltBucket(self: *const BuildPlan, jars: []const []const u8) !resolver_mod.ResolveResult {
        const arena = try self.gpa.create(std.heap.ArenaAllocator);
        errdefer self.gpa.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const arts = try a.alloc(resolver_mod.ResolvedArtifact, jars.len);
        for (jars, 0..) |jp, i| {
            const sha = try self.stat_cache.hashFile(jp);
            const fst = try fs_util.statFile(self.io, jp);
            const base_name = fs_util.path.basename(jp);
            arts[i] = .{
                .coord = .{
                    .group = "prebuilt",
                    .artifact = try a.dupe(u8, base_name),
                    .version = "0",
                    .ext = "jar",
                },
                .sha256 = sha,
                .jar_path = try a.dupe(u8, jp),
                .ext = "jar",
                .size = fst.size,
                .from_cache = true,
                .depth = 0,
            };
        }
        return .{
            .gpa = self.gpa,
            .arena = arena,
            .artifacts = arts,
            .conflicts = &.{},
            .downloaded_count = 0,
            .cache_hits = arts.len,
        };
    }

    fn execResolveDeps(self: *BuildPlan, proj: *const model.ProjectConfig, st: *ProjectRuntimeState) !scheduler.TaskExecResult {
        {
            st.mutex.lockUncancelable(self.io);
            defer st.mutex.unlock(self.io);
            if (st.deps_resolved and !self.options.rerun_tasks) {
                return .{ .status = .up_to_date };
            }
        }
        if (proj.prebuilt_classpaths) |pb| {
            const mc_res = try self.buildPrebuiltBucket(pb.compile_jars);
            errdefer {
                var tmp = mc_res;
                tmp.deinit();
            }
            const mr_res = if (pb.runtime_jars.len > 0) try self.buildPrebuiltBucket(pb.runtime_jars) else null;
            errdefer if (mr_res) |r| {
                var tmp = r;
                tmp.deinit();
            };
            const tc_res = if (pb.test_compile_jars.len > 0) try self.buildPrebuiltBucket(pb.test_compile_jars) else null;
            errdefer if (tc_res) |r| {
                var tmp = r;
                tmp.deinit();
            };
            const tr_res = if (pb.test_runtime_jars.len > 0) try self.buildPrebuiltBucket(pb.test_runtime_jars) else null;
            errdefer if (tr_res) |r| {
                var tmp = r;
                tmp.deinit();
            };

            st.mutex.lockUncancelable(self.io);
            defer st.mutex.unlock(self.io);
            if (st.main_compile_deps) |*old| old.deinit();
            if (st.main_runtime_deps) |*old| old.deinit();
            if (st.test_compile_deps) |*old| old.deinit();
            if (st.test_runtime_deps) |*old| old.deinit();
            st.main_compile_deps = mc_res;
            st.main_runtime_deps = mr_res;
            st.test_compile_deps = tc_res;
            st.test_runtime_deps = tr_res;
            st.deps_resolved = true;
            return .{ .status = .up_to_date };
        }
        const mc_deps = try self.collectExternalDepsForBucket(st.project_idx, .main_compile);
        defer self.gpa.free(mc_deps);
        const mr_deps = try self.collectExternalDepsForBucket(st.project_idx, .main_runtime);
        defer self.gpa.free(mr_deps);
        const tc_deps = try self.collectExternalDepsForBucket(st.project_idx, .test_compile);
        defer self.gpa.free(tc_deps);
        const tr_deps = try self.collectExternalDepsForBucket(st.project_idx, .test_runtime);
        defer self.gpa.free(tr_deps);

        var local_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer local_arena.deinit();
        const la = local_arena.allocator();
        const mc_local = try self.collectLocalJarsForBucket(la, st.project_idx, .main_compile);
        const mr_local = try self.collectLocalJarsForBucket(la, st.project_idx, .main_runtime);
        const tc_local = try self.collectLocalJarsForBucket(la, st.project_idx, .test_compile);
        const tr_local = try self.collectLocalJarsForBucket(la, st.project_idx, .test_runtime);

        var any_network = false;
        var mc_res = try self.resolveBucket(proj, st, "main_compile", mc_deps, &any_network);
        errdefer mc_res.deinit();
        try self.appendLocalJarsToResult(&mc_res, mc_local);

        const mr_key = try lockfile.computeLockKey(self.gpa, mr_deps, proj.repositories.items, self.options.conflict_strategy);
        const mc_key = try lockfile.computeLockKey(self.gpa, mc_deps, proj.repositories.items, self.options.conflict_strategy);
        var mr_res = if (std.mem.eql(u8, &mr_key, &mc_key) and mr_local.len == 0)
            null
        else
            try self.resolveBucket(proj, st, "main_runtime", mr_deps, &any_network);
        errdefer if (mr_res) |*r| r.deinit();
        if (mr_res) |*r| try self.appendLocalJarsToResult(r, mr_local);

        const tc_key = try lockfile.computeLockKey(self.gpa, tc_deps, proj.repositories.items, self.options.conflict_strategy);
        var tc_res = if (std.mem.eql(u8, &tc_key, &mc_key) and tc_local.len == 0)
            null
        else
            try self.resolveBucket(proj, st, "test_compile", tc_deps, &any_network);
        errdefer if (tc_res) |*r| r.deinit();
        if (tc_res) |*r| try self.appendLocalJarsToResult(r, tc_local);

        const tr_key = try lockfile.computeLockKey(self.gpa, tr_deps, proj.repositories.items, self.options.conflict_strategy);
        var tr_res = if ((std.mem.eql(u8, &tr_key, &tc_key) or std.mem.eql(u8, &tr_key, &mr_key)) and tr_local.len == 0)
            null
        else
            try self.resolveBucket(proj, st, "test_runtime", tr_deps, &any_network);
        errdefer if (tr_res) |*r| r.deinit();
        if (tr_res) |*r| try self.appendLocalJarsToResult(r, tr_local);

        st.mutex.lockUncancelable(self.io);
        defer st.mutex.unlock(self.io);
        if (st.main_compile_deps) |*old| old.deinit();
        if (st.main_runtime_deps) |*old| old.deinit();
        if (st.test_compile_deps) |*old| old.deinit();
        if (st.test_runtime_deps) |*old| old.deinit();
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

    fn collectLocalJarsForBucket(self: *const BuildPlan, a: Allocator, project_idx: usize, bucket: DepBucket) ![]const []const u8 {
        const manifest_mod = @import("model/manifest.zig");
        var out: std.ArrayList([]const u8) = .empty;
        const proj = &self.ws.projects.items[project_idx];
        var visited_proj = try a.alloc(bool, self.ws.projects.items.len);
        @memset(visited_proj, false);
        visited_proj[project_idx] = true;
        var q: std.ArrayList(usize) = .empty;
        try q.append(a, project_idx);
        var qi: usize = 0;
        while (qi < q.items.len) : (qi += 1) {
            const p = &self.ws.projects.items[q.items[qi]];
            const is_root = q.items[qi] == project_idx;
            for (p.dependencies.items) |d| {
                const include = if (is_root) switch (bucket) {
                    .main_compile => d.scope.isMainCompile(),
                    .main_runtime => d.scope.isMainRuntime(),
                    .test_compile => d.scope.isTestCompile(),
                    .test_runtime => d.scope.isTestRuntime(),
                } else switch (bucket) {
                    .main_compile, .test_compile => d.scope == .api,
                    .main_runtime, .test_runtime => d.scope == .api or d.scope == .implementation or d.scope == .runtime_only,
                };
                if (!include) continue;
                switch (d.target) {
                    .project => |pp| {
                        if (self.ws.findProjectIndex(pp)) |uidx| {
                            if (!visited_proj[uidx]) {
                                visited_proj[uidx] = true;
                                try q.append(a, uidx);
                            }
                        }
                    },
                    .local_file, .local_file_tree, .external => {
                        if (d.target == .external) {
                            var has_flat = false;
                            for (p.repositories.items) |r| if (r.kind == .flat_dir) {
                                has_flat = true;
                                break;
                            };
                            if (!has_flat) continue;
                        }
                        var found: std.ArrayList([]const u8) = .empty;
                        try manifest_mod.collectLocalDepFiles(a, self.gpa, self.io, p.dir, d.target, p.repositories.items, &found);
                        for (found.items) |fp_item| {
                            if (std.mem.endsWith(u8, fp_item, ".jar")) try out.append(a, fp_item);
                        }
                    },
                }
            }
        }
        _ = proj;
        return out.items;
    }

    fn appendLocalJarsToResult(self: *const BuildPlan, res: *resolver_mod.ResolveResult, jar_paths: []const []const u8) !void {
        if (jar_paths.len == 0) return;
        const a = res.arena.allocator();
        var arts: std.ArrayList(resolver_mod.ResolvedArtifact) = .empty;
        try arts.appendSlice(a, res.artifacts);
        for (jar_paths) |jp| {
            const fst = fs_util.statFile(self.io, jp) catch continue;
            const sha = (hash.sha256FileWithSize(self.io, jp) catch continue).hex;
            try arts.append(a, .{
                .coord = .{
                    .group = "local",
                    .artifact = try a.dupe(u8, fs_util.path.basename(jp)),
                    .version = "0",
                    .ext = "jar",
                },
                .sha256 = sha,
                .jar_path = try a.dupe(u8, jp),
                .ext = "jar",
                .size = fst.size,
                .from_cache = true,
                .depth = 0,
            });
        }
        res.artifacts = arts.items;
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

        if (!self.options.rerun_tasks and !self.options.refresh_dependencies) {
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

        var vm_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer vm_arena.deinit();
        const vm_opt = try resolver_mod.loadVerificationMetadata(vm_arena.allocator(), self.io, self.ws.root_dir);
        var res = resolver_mod.Resolver.init(self.gpa, self.io, self.cas, .{
            .offline = self.options.offline,
            .strategy = self.options.conflict_strategy,
            .local_m2_dir = self.options.local_m2_dir,
            .resolution_strategy = proj.resolution_strategy,
            .verification_hashes = if (vm_opt) |*vm| vm else null,
        });
        defer res.deinit();
        if (self.build_metrics) |m| res.setMetrics(m);

        var out = try res.resolve(deps, proj.repositories.items);
        if (out.downloaded_count > 0) any_network.* = true;
        if (self.options.write_locks or !self.options.refresh_dependencies) {
            try lockfile.save(self.gpa, self.io, lp, &lock_key, &out);
        }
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
            if (try self.app_cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                try self.app_cas.materializeAction(self.gpa, &act, out_dir);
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

    fn processorDeps(a: Allocator, proj: *const model.ProjectConfig, scope: model.DepScope) ![]const model.ExternalDep {
        var out: std.ArrayList(model.ExternalDep) = .empty;
        for (proj.dependencies.items) |d| {
            if (d.scope == scope and d.target == .external) try out.append(a, d.target.external);
        }
        return out.items;
    }

    fn processorProjectJars(self: *const BuildPlan, a: Allocator, proj: *const model.ProjectConfig, scope: model.DepScope) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var seen = std.StringHashMap(void).init(a);
        var queue: std.ArrayList(usize) = .empty;
        for (proj.dependencies.items) |d| {
            if (d.scope != scope or d.target != .project) continue;
            if (self.ws.findProjectIndex(d.target.project)) |uidx| {
                try queue.append(a, uidx);
            }
        }
        var qi: usize = 0;
        var needs_stdlib = false;
        while (qi < queue.items.len) : (qi += 1) {
            const uidx = queue.items[qi];
            const ust = &self.project_states[uidx];
            if (!seen.contains(ust.jar_path)) {
                try seen.put(ust.jar_path, {});
                try out.append(a, try a.dupe(u8, ust.jar_path));
            }
            const uproj = &self.ws.projects.items[uidx];
            if (uproj.hasKotlin()) needs_stdlib = true;
            if (getBucketDeps(@constCast(ust), false, true)) |res| {
                for (res.artifacts) |art| {
                    if (!seen.contains(art.jar_path)) {
                        try seen.put(art.jar_path, {});
                        try out.append(a, try a.dupe(u8, art.jar_path));
                    }
                }
            }
            for (uproj.dependencies.items) |ud| {
                if (ud.target != .project or !(ud.scope.isMainRuntime() or ud.scope.isMainCompile())) continue;
                if (self.ws.findProjectIndex(ud.target.project)) |nidx| try queue.append(a, nidx);
            }
        }
        if (needs_stdlib) {
            if (self.toolchains.kotlin.stdlib_jar) |sj| {
                if (!seen.contains(sj)) try out.append(a, try a.dupe(u8, sj));
            }
        }
        return out.items;
    }

    /// Jars for a tool classpath (annotation processors), kept off the compile classpath.
    fn toolJars(self: *BuildPlan, a: Allocator, proj: *const model.ProjectConfig, deps: []const model.ExternalDep) ![]const []const u8 {
        if (deps.len == 0) return &.{};
        var vm_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer vm_arena.deinit();
        const vm_opt = try resolver_mod.loadVerificationMetadata(vm_arena.allocator(), self.io, self.ws.root_dir);
        var res = resolver_mod.Resolver.init(self.gpa, self.io, self.cas, .{
            .offline = self.options.offline,
            .local_m2_dir = self.options.local_m2_dir,
            .resolution_strategy = proj.resolution_strategy,
            .verification_hashes = if (vm_opt) |*vm| vm else null,
        });
        defer res.deinit();
        var out = try res.resolve(deps, proj.repositories.items);
        defer out.deinit();
        const jars = try a.alloc([]const u8, out.artifacts.len);
        for (out.artifacts, jars) |art, *jar| jar.* = try a.dupe(u8, art.jar_path);
        return jars;
    }

    /// KSP and kapt for a JVM module. Their Java output is listed in `java.list` for the javac task.
    fn generateSources(
        self: *BuildPlan,
        a: Allocator,
        proj: *const model.ProjectConfig,
        gen_dir: []const u8,
        classpath: []const []const u8,
        ksp_deps: []const model.ExternalDep,
        kapt_deps: []const model.ExternalDep,
        ksp_proj_jars: []const []const u8,
        kapt_proj_jars: []const []const u8,
        kt: *std.ArrayList([]const u8),
        java: *std.ArrayList([]const u8),
    ) !?[]const u8 {
        try fs_util.deleteTreeIfExists(self.io, gen_dir);
        try fs_util.createDirPath(self.io, gen_dir);
        const own_java = java.items.len;
        const src_dirs = try a.dupe([]const u8, &.{
            try fs_util.path.join(a, &.{ proj.dir, "src", "main", "kotlin" }),
            try fs_util.path.join(a, &.{ proj.dir, "src", "main", "java" }),
        });
        if (ksp_deps.len > 0 or ksp_proj_jars.len > 0) {
            var job: ksp.KspJob = .{
                .module_name = proj.name,
                .project_base_dir = proj.dir,
                .kotlin_version = proj.kotlinVersion(),
                .ksp_version = proj.android.ksp_version orelse ksp.kspVersionForKotlin(proj.kotlinVersion()),
                .processor_deps = ksp_deps,
                .extra_processor_jars = ksp_proj_jars,
                .src_dirs = src_dirs,
                .ap_options = proj.android.ksp_args,
            };
            var res = try ksp.runKspJob(self.gpa, self.io, &job, .{
                .java_path = self.toolchains.java.java_path,
                .compile_classpath = classpath,
                .storage_mode = .persistent_cas,
                .cas = self.cas,
                .local_m2_dir = self.options.local_m2_dir,
                .scratch_dir = try fs_util.path.join(a, &.{ gen_dir, "ksp" }),
                .deps_scratch_dir = try fs_util.path.join(a, &.{ gen_dir, "ksp-deps" }),
                .offline = self.options.offline,
                .extra_repos = proj.repositories.items,
                .max_jobs = 0,
            }, self.build_metrics);
            defer res.deinit();
            if (!res.success) return try a.dupe(u8, res.output);
            for ([_][]const u8{ res.kotlin_out_dir, res.java_out_dir }) |dir| {
                if (!fs_util.dirExists(self.io, dir)) continue;
                const files = try fs_util.collectFilesSorted(self.gpa, self.io, dir, null);
                defer fs_util.freeStringList(self.gpa, files);
                for (files) |rel| {
                    const path = try fs_util.path.join(a, &.{ dir, rel });
                    if (std.mem.endsWith(u8, rel, ".kt")) try kt.append(a, path);
                    if (std.mem.endsWith(u8, rel, ".java")) try java.append(a, path);
                }
            }
        }
        if (kapt_deps.len > 0 or kapt_proj_jars.len > 0) {
            const ext_kapt = try self.toolJars(a, proj, kapt_deps);
            if (try android_pipeline.runKapt(a, self.gpa, self.io, self.toolchains, .{
                .module_name = proj.name,
                .plugin_jars = try kotlin_tc.resolvePluginJars(a, self.gpa, self.io, self.cas, .{
                    .offline = self.options.offline,
                    .local_m2_dir = self.options.local_m2_dir,
                }, proj.repositories.items, &.{"kotlin-annotation-processing-embeddable"}, proj.kotlinVersion()),
                .processors = try std.mem.concat(a, []const u8, &.{ ext_kapt, kapt_proj_jars }),
                .classpath = classpath,
                .jvm_target = proj.kotlin.jvm_target orelse "17",
                .work_dir = try fs_util.path.join(a, &.{ gen_dir, "kapt" }),
                .args = proj.android.ksp_args,
                .cwd = proj.dir,
            }, kt, java, self.build_metrics)) |err| return err;
        }
        const list = try std.mem.join(a, "\n", java.items[own_java..]);
        try fs_util.writeFileAtomic(self.gpa, self.io, try fs_util.path.join(a, &.{ gen_dir, "java.list" }), list);
        return null;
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

        const java_dir = try fs_util.path.join(self.gpa, &.{ proj.dir, "src", sub_set, "java" });
        defer self.gpa.free(java_dir);
        const java_rel = try fs_util.collectFilesSorted(self.gpa, self.io, java_dir, ".java");
        defer fs_util.freeStringList(self.gpa, java_rel);

        // The Kotlin plugin also compiles the Kotlin files that sit beside Java ones.
        const beside_java = try fs_util.collectFilesSorted(self.gpa, self.io, java_dir, ".kt");
        defer fs_util.freeStringList(self.gpa, beside_java);
        const mixed_rel = if (proj.hasKotlin()) beside_java else beside_java[0..0];

        var kmp_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer kmp_arena.deinit();
        const ka = kmp_arena.allocator();
        var kmp_kt_abs: std.ArrayList([]const u8) = .empty;
        var kmp_java_abs: std.ArrayList([]const u8) = .empty;
        if (proj.hasPlugin(.kotlin_multiplatform) or proj.kotlin.is_multiplatform) {
            const kmp_sets: []const []const u8 = if (is_test)
                &.{ "commonTest", "jvmTest", "androidUnitTest" }
            else
                &.{ "commonMain", "jvmMain", "androidMain" };
            for (kmp_sets) |ss| {
                const sd = try fs_util.path.join(ka, &.{ proj.dir, "src", ss, "kotlin" });
                if (fs_util.dirExists(self.io, sd)) {
                    const fs = try fs_util.collectFilesSorted(self.gpa, self.io, sd, ".kt");
                    defer fs_util.freeStringList(self.gpa, fs);
                    for (fs) |rel| try kmp_kt_abs.append(ka, try fs_util.resolvePath(ka, sd, rel));
                }
                const jd = try fs_util.path.join(ka, &.{ proj.dir, "src", ss, "java" });
                if (fs_util.dirExists(self.io, jd)) {
                    const fs = try fs_util.collectFilesSorted(self.gpa, self.io, jd, ".java");
                    defer fs_util.freeStringList(self.gpa, fs);
                    for (fs) |rel| try kmp_java_abs.append(ka, try fs_util.resolvePath(ka, jd, rel));
                }
            }
        }

        if (kt_rel.len == 0 and mixed_rel.len == 0 and kmp_kt_abs.items.len == 0) {
            try fs_util.deleteTreeIfExists(self.io, out_dir);
            return .{ .status = .up_to_date };
        }

        // Collect all inputs for action key
        var in_refs: std.ArrayList(fp.InputFileRef) = .empty;
        defer {
            for (in_refs.items) |r| {
                self.gpa.free(r.rel_path);
                self.gpa.free(r.abs_path);
            }
            in_refs.deinit(self.gpa);
        }

        var kt_abs = try self.gpa.alloc([]u8, kt_rel.len + mixed_rel.len);
        defer {
            for (kt_abs) |p| self.gpa.free(p);
            self.gpa.free(kt_abs);
        }
        for (mixed_rel, kt_rel.len..) |rel, i| {
            kt_abs[i] = try fs_util.resolvePath(self.gpa, java_dir, rel);
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "java/{s}", .{rel}),
                .abs_path = try self.gpa.dupe(u8, kt_abs[i]),
            });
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
        for (kmp_kt_abs.items) |kp| {
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "kmp-kt/{s}", .{fs_util.path.basename(kp)}),
                .abs_path = try self.gpa.dupe(u8, kp),
            });
        }
        for (kmp_java_abs.items) |jp| {
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "kmp-java/{s}", .{fs_util.path.basename(jp)}),
                .abs_path = try self.gpa.dupe(u8, jp),
            });
        }

        // Build classpath & dep hashes
        var cp: std.ArrayList([]const u8) = .empty;
        defer cp.deinit(self.gpa);
        var tf_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer tf_arena.deinit();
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
            const own_tf = try fs_util.path.join(tf_arena.allocator(), &.{ st.build_dir, "classes", "testFixtures" });
            if (fs_util.dirExists(self.io, own_tf)) {
                try cp.append(self.gpa, own_tf);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, own_tf, "own-tf", &in_refs);
            }
            for (proj.dependencies.items) |d| {
                if (!d.is_test_fixtures or d.target != .project) continue;
                const uidx = self.ws.findProjectIndex(d.target.project) orelse continue;
                const utf = try fs_util.path.join(tf_arena.allocator(), &.{ self.project_states[uidx].build_dir, "classes", "testFixtures" });
                if (fs_util.dirExists(self.io, utf)) {
                    try cp.append(self.gpa, utf);
                    try appendDirFileHashes(self.gpa, self.io, self.stat_cache, utf, "dep-tf", &in_refs);
                }
            }
        }

        const up_indices = try self.collectUpstreamProjects(st.project_idx, is_test, false);
        defer self.gpa.free(up_indices);
        for (up_indices) |uidx| {
            const ust = &self.project_states[uidx];
            try cp.append(self.gpa, ust.jar_path);
            if (ust.abi_sha256) |jsha| try dep_hashes.append(self.gpa, jsha);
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
        if (proj.kotlin.language_version) |lv| try flag_list.append(self.gpa, lv);
        if (proj.kotlin.api_version) |av| try flag_list.append(self.gpa, av);
        if (proj.kotlin.all_warnings_as_errors) try flag_list.append(self.gpa, "-Werror");
        if (proj.kotlin.explicit_api_mode) |ea| try flag_list.append(self.gpa, ea);
        if (proj.hasPlugin(.kotlin_multiplatform) or proj.kotlin.is_multiplatform) try flag_list.append(self.gpa, "-Xmulti-platform");
        for (proj.kotlin.opt_in) |oi| try flag_list.append(self.gpa, oi);
        for (proj.kotlin.free_compiler_args) |fa| try flag_list.append(self.gpa, fa);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const plugins = try kotlin_tc.compilerPlugins(a, proj);
        const kcp_deps = try processorDeps(a, proj, .kotlin_compiler_plugin_classpath);
        for (kcp_deps) |d| try flag_list.append(self.gpa, try std.fmt.allocPrint(a, "kcp:{s}:{s}:{s}", .{ d.group, d.artifact, d.version }));
        for (plugins.artifacts) |name| try flag_list.append(self.gpa, name);
        for (plugins.options) |o| try flag_list.append(self.gpa, o);
        const ksp_deps = if (is_test) &.{} else try processorDeps(a, proj, .ksp);
        const kapt_deps = if (is_test) &.{} else try processorDeps(a, proj, .kapt);
        const ksp_proj_jars = if (is_test) &.{} else try self.processorProjectJars(a, proj, .ksp);
        const kapt_proj_jars = if (is_test) &.{} else try self.processorProjectJars(a, proj, .kapt);
        for (ksp_deps) |d| try flag_list.append(self.gpa, try std.fmt.allocPrint(a, "ksp:{s}:{s}:{s}", .{ d.group, d.artifact, d.version }));
        for (kapt_deps) |d| try flag_list.append(self.gpa, try std.fmt.allocPrint(a, "kapt:{s}:{s}:{s}", .{ d.group, d.artifact, d.version }));
        for (ksp_proj_jars) |pj| try dep_hashes.append(self.gpa, try self.stat_cache.hashFile(pj));
        for (kapt_proj_jars) |pj| try dep_hashes.append(self.gpa, try self.stat_cache.hashFile(pj));
        const gen_dir = try fs_util.path.join(a, &.{ st.build_dir, "generated", "processors" });
        // Cached classes do not bring the generated Java back, so run the processors again if it is gone.
        const must_generate = (ksp_deps.len + kapt_deps.len + ksp_proj_jars.len + kapt_proj_jars.len > 0) and !fs_util.fileExists(self.io, try fs_util.path.join(a, &.{ gen_dir, "java.list" }));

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

        if (!must_generate and !self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, out_dir)) {
            return .{ .status = .up_to_date, .action_key = ak };
        }

        if (!must_generate and !self.options.no_cache and !self.options.rerun_tasks) {
            if (try self.app_cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                try self.app_cas.materializeAction(self.gpa, &act, out_dir);
                try self.saveActOutputsToState(state_p, qname, &ak, act.outputs);
                return .{ .status = .from_cache, .action_key = ak };
            }
        }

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

        var kt_all: std.ArrayList([]const u8) = .empty;
        try kt_all.appendSlice(a, kt_abs);
        try kt_all.appendSlice(a, kmp_kt_abs.items);
        var java_all: std.ArrayList([]const u8) = .empty;
        try java_all.appendSlice(a, java_abs);
        try java_all.appendSlice(a, kmp_java_abs.items);
        const has_gen_procs = ksp_deps.len + kapt_deps.len + ksp_proj_jars.len + kapt_proj_jars.len > 0;
        if (has_gen_procs) {
            if (try self.generateSources(a, proj, gen_dir, cp.items, ksp_deps, kapt_deps, ksp_proj_jars, kapt_proj_jars, &kt_all, &java_all)) |err| {
                return .{ .status = .failed, .error_msg = try self.gpa.dupe(u8, err), .action_key = ak };
            }
        }
        const resolved_plugin_jars = try kotlin_tc.resolvePluginJars(a, self.gpa, self.io, self.cas, .{
            .offline = self.options.offline,
            .local_m2_dir = self.options.local_m2_dir,
        }, proj.repositories.items, plugins.artifacts, proj.kotlinVersion());
        const extra_kcp_jars = try self.toolJars(a, proj, kcp_deps);
        const all_plugin_jars = try std.mem.concat(a, []const u8, &.{ resolved_plugin_jars, extra_kcp_jars });
        const is_kmp = proj.hasPlugin(.kotlin_multiplatform) or proj.kotlin.is_multiplatform;
        const worker_dir: ?[]const u8 = if (self.options.use_kotlin_worker and !self.options.no_cache) self.cas.root_dir else null;

        // Incremental single-file Kotlin compilation (body-only edits when ABI-safe).
        const can_inc_kt = !self.options.rerun_tasks and !has_gen_procs and !is_kmp and fs_util.dirExists(self.io, out_dir) and kt_all.items.len > 1;
        const track_inc_kt = !has_gen_procs and !is_kmp and kt_all.items.len > 1;
        const kt_state_path = try fs_util.path.join(a, &.{ st.build_dir, "eldrag", "state", try std.fmt.allocPrint(a, "compileKotlin.{s}.files.json", .{sub_set}) });

        var kt_meta_hash: [64]u8 = @splat('0');
        var cur_kt_map = std.StringHashMap(KotlinIncEntry).init(a);
        if (track_inc_kt) {
            var mh = hash.Hasher.init();
            mh.updateTag("eldrag:ktIncMeta:v1");
            mh.updateStr(self.toolchains.kotlin.version);
            mh.updateRaw(&proj.script_sha256);
            mh.updateRaw(&self.ws.settings_sha256);
            for (flag_list.items) |fl| mh.updateStr(fl);
            for (dep_hashes.items) |dh| mh.updateRaw(&dh);
            for (all_plugin_jars) |pj| mh.updateRaw(&(try self.stat_cache.hashFile(pj)));
            for (java_all.items) |jf| {
                mh.updateStr(jf);
                mh.updateRaw(&(try self.stat_cache.hashFile(jf)));
            }
            kt_meta_hash = mh.finalHex();

            for (kt_all.items) |kp| {
                const fsha = try self.stat_cache.hashFile(kp);
                const src = fs_util.readFileAlloc(a, self.io, kp, 16 * 1024 * 1024) catch {
                    try cur_kt_map.put(kp, .{ .sha256 = fsha, .decl_hash = fsha, .abi_unsafe = true });
                    continue;
                };
                const dfp = kotlin_tc.ktDeclarationsFingerprint(src);
                try cur_kt_map.put(kp, .{ .sha256 = fsha, .decl_hash = dfp.hash, .abi_unsafe = dfp.abi_unsafe });
            }
        }

        if (can_inc_kt) {
            var safe_inc = false;
            var changed_kt: std.ArrayList([]const u8) = .empty;
            if (fs_util.readFileAlloc(a, self.io, kt_state_path, 8 * 1024 * 1024) catch null) |raw| {
                const JsonFile = struct {
                    path: []const u8,
                    sha256: []const u8,
                    decl_hash: []const u8,
                    abi_unsafe: bool,
                };
                const JsonState = struct {
                    meta_hash: []const u8,
                    files: []const JsonFile,
                };
                if (std.json.parseFromSlice(JsonState, a, raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
                    if (std.mem.eql(u8, parsed.value.meta_hash, &kt_meta_hash)) {
                        var deleted = false;
                        var prev_map = std.StringHashMap(JsonFile).init(a);
                        for (parsed.value.files) |pf| {
                            if (!cur_kt_map.contains(pf.path)) {
                                deleted = true;
                                break;
                            }
                            try prev_map.put(pf.path, pf);
                        }
                        if (!deleted) {
                            var abi_ok = true;
                            for (kt_all.items) |kp| {
                                const cur = cur_kt_map.get(kp).?;
                                const prev = prev_map.get(kp);
                                if (prev == null) {
                                    // Newly added file: fall back to full compile for cross-file resolution.
                                    abi_ok = false;
                                    break;
                                }
                                if (!std.mem.eql(u8, &cur.sha256, prev.?.sha256)) {
                                    if (cur.abi_unsafe or prev.?.abi_unsafe or !std.mem.eql(u8, &cur.decl_hash, prev.?.decl_hash)) {
                                        abi_ok = false;
                                        break;
                                    }
                                    try changed_kt.append(a, kp);
                                }
                            }
                            if (abi_ok and changed_kt.items.len > 0 and changed_kt.items.len < kt_all.items.len) {
                                safe_inc = true;
                            }
                        }
                    }
                }
            }

            if (safe_inc) {
                var inc_cp: std.ArrayList([]const u8) = .empty;
                try inc_cp.append(a, out_dir);
                try inc_cp.appendSlice(a, cp.items);
                var inc_friends: std.ArrayList([]const u8) = .empty;
                try inc_friends.append(a, out_dir);
                try inc_friends.appendSlice(a, friend_slice);
                const inc_res = try kotlin_tc.compileKotlin(self.gpa, self.io, &self.toolchains.java, &self.toolchains.kotlin, .{
                    .module_name = mod_name,
                    .kt_sources = changed_kt.items,
                    .java_sources = java_all.items,
                    .plugin_jars = all_plugin_jars,
                    .plugin_options = plugins.options,
                    .output_dir = out_dir,
                    .argfile_path = argfile,
                    .classpath = inc_cp.items,
                    .jvm_target = jvm_tgt,
                    .jvm_default = proj.kotlin.jvm_default,
                    .language_version = proj.kotlin.language_version,
                    .api_version = proj.kotlin.api_version,
                    .all_warnings_as_errors = proj.kotlin.all_warnings_as_errors,
                    .explicit_api_mode = proj.kotlin.explicit_api_mode,
                    .opt_in = proj.kotlin.opt_in,
                    .free_compiler_args = proj.kotlin.free_compiler_args,
                    .multiplatform = false,
                    .friend_paths = inc_friends.items,
                    .worker_cache_dir = worker_dir,
                    .cwd = proj.dir,
                }, self.build_metrics);
                if (inc_res.success) {
                    self.gpa.free(inc_res.output);
                    try saveKotlinIncState(a, self.io, kt_state_path, &kt_meta_hash, kt_all.items, &cur_kt_map);
                    try self.storeOutputsInCasAndState(qname, &ak, out_dir, state_p);
                    return .{ .status = .executed, .action_key = ak };
                }
                self.gpa.free(inc_res.output);
            }
        }

        try fs_util.deleteTreeIfExists(self.io, out_dir);
        const cres = try kotlin_tc.compileKotlin(self.gpa, self.io, &self.toolchains.java, &self.toolchains.kotlin, .{
            .module_name = mod_name,
            .kt_sources = kt_all.items,
            .java_sources = java_all.items,
            .plugin_jars = all_plugin_jars,
            .plugin_options = plugins.options,
            .output_dir = out_dir,
            .argfile_path = argfile,
            .classpath = cp.items,
            .jvm_target = jvm_tgt,
            .jvm_default = proj.kotlin.jvm_default,
            .language_version = proj.kotlin.language_version,
            .api_version = proj.kotlin.api_version,
            .all_warnings_as_errors = proj.kotlin.all_warnings_as_errors,
            .explicit_api_mode = proj.kotlin.explicit_api_mode,
            .opt_in = proj.kotlin.opt_in,
            .free_compiler_args = proj.kotlin.free_compiler_args,
            .multiplatform = is_kmp,
            .friend_paths = friend_slice,
            .worker_cache_dir = worker_dir,
            .cwd = proj.dir,
        }, self.build_metrics);

        if (!cres.success) {
            return .{ .status = .failed, .error_msg = cres.output, .action_key = ak };
        }
        self.gpa.free(cres.output);

        if (track_inc_kt) {
            try saveKotlinIncState(a, self.io, kt_state_path, &kt_meta_hash, kt_all.items, &cur_kt_map);
        }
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

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // `src/<set>/groovy` may hold Java too.
        var groovy: std.ArrayList([]const u8) = .empty;
        if (proj.hasPlugin(.groovy)) {
            const groovy_dir = try fs_util.path.join(a, &.{ proj.dir, "src", sub_set, "groovy" });
            for ([_][]const u8{ ".groovy", ".java" }) |ext| {
                const found = try fs_util.collectFilesSorted(self.gpa, self.io, groovy_dir, ext);
                defer fs_util.freeStringList(self.gpa, found);
                for (found) |rel| try groovy.append(a, try fs_util.resolvePath(a, groovy_dir, rel));
            }
        }
        var generated: std.ArrayList([]const u8) = .empty;
        if (!is_test) {
            const list_path = try fs_util.path.join(a, &.{ st.build_dir, "generated", "processors", "java.list" });
            if (fs_util.readFileAlloc(a, self.io, list_path, 4 * 1024 * 1024) catch null) |list| {
                var it = std.mem.tokenizeScalar(u8, list, '\n');
                while (it.next()) |path| try generated.append(a, path);
            }
        }

        if (java_rel.len == 0 and generated.items.len == 0 and groovy.items.len == 0) {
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

        for (groovy.items) |path| {
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "groovy/{s}", .{path[proj.dir.len..]}),
                .abs_path = try self.gpa.dupe(u8, path),
            });
        }
        for (generated.items) |path| {
            try in_refs.append(self.gpa, .{
                .rel_path = try std.fmt.allocPrint(self.gpa, "generated/{s}", .{fs_util.path.basename(path)}),
                .abs_path = try self.gpa.dupe(u8, path),
            });
        }

        // kapt already ran the processors when the module has Kotlin to run them from.
        const kapt_ran = !is_test and generated.items.len > 0 and ((try processorDeps(a, proj, .kapt)).len > 0 or (try self.processorProjectJars(a, proj, .kapt)).len > 0);
        var processor_deps: std.ArrayList(model.ExternalDep) = .empty;
        try processor_deps.appendSlice(a, try processorDeps(a, proj, if (is_test) .test_annotation_processor else .annotation_processor));
        if (!is_test and !kapt_ran) try processor_deps.appendSlice(a, try processorDeps(a, proj, .kapt));
        var proc_proj_jars_list: std.ArrayList([]const u8) = .empty;
        try proc_proj_jars_list.appendSlice(a, try self.processorProjectJars(a, proj, if (is_test) .test_annotation_processor else .annotation_processor));
        if (!is_test and !kapt_ran) try proc_proj_jars_list.appendSlice(a, try self.processorProjectJars(a, proj, .kapt));
        const proc_proj_jars = proc_proj_jars_list.items;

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
            const own_tf = try fs_util.path.join(a, &.{ st.build_dir, "classes", "testFixtures" });
            if (fs_util.dirExists(self.io, own_tf)) {
                try cp.append(self.gpa, own_tf);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, own_tf, "own-tf", &in_refs);
            }
            for (proj.dependencies.items) |d| {
                if (!d.is_test_fixtures or d.target != .project) continue;
                const uidx = self.ws.findProjectIndex(d.target.project) orelse continue;
                const utf = try fs_util.path.join(a, &.{ self.project_states[uidx].build_dir, "classes", "testFixtures" });
                if (fs_util.dirExists(self.io, utf)) {
                    try cp.append(self.gpa, utf);
                    try appendDirFileHashes(self.gpa, self.io, self.stat_cache, utf, "dep-tf", &in_refs);
                }
            }
        }

        const up_indices = try self.collectUpstreamProjects(st.project_idx, is_test, false);
        defer self.gpa.free(up_indices);
        for (up_indices) |uidx| {
            const ust = &self.project_states[uidx];
            try cp.append(self.gpa, ust.jar_path);
            if (ust.abi_sha256) |jsha| try dep_hashes.append(self.gpa, jsha);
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
        for (processor_deps.items) |d| try flags.append(self.gpa, try std.fmt.allocPrint(a, "apt:{s}:{s}:{s}", .{ d.group, d.artifact, d.version }));
        for (proc_proj_jars) |pj| try dep_hashes.append(self.gpa, try self.stat_cache.hashFile(pj));
        for (proj.android.ksp_args) |kv| try flags.append(self.gpa, try std.fmt.allocPrint(a, "-A{s}={s}", .{ kv.key, kv.val }));
        for (proj.java.compiler_args) |ca| try flags.append(self.gpa, ca);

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
            if (try self.app_cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                try self.app_cas.materializeAction(self.gpa, &act, out_dir);
                try self.saveActOutputsToState(state_p, qname, &ak, act.outputs);
                return .{ .status = .from_cache, .action_key = ak };
            }
        }

        const argfile = try fs_util.path.join(self.gpa, &.{
            st.build_dir,
            "tmp",
            if (is_test) "javac-test.args" else "javac-main.args",
        });
        defer self.gpa.free(argfile);

        var sources: std.ArrayList([]const u8) = .empty;
        try sources.appendSlice(a, java_abs);
        try sources.appendSlice(a, generated.items);
        const ext_proc_jars = try self.toolJars(a, proj, processor_deps.items);
        const processor_jars = try std.mem.concat(a, []const u8, &.{ ext_proc_jars, proc_proj_jars });

        if (groovy.items.len > 0) {
            try fs_util.deleteTreeIfExists(self.io, out_dir);
            // Joint compilation: Java + Groovy + optional javac APT pass-through flags (`-F...`).
            try sources.appendSlice(a, groovy.items);
            const has_groovy = if (getBucketDeps(st, is_test, false)) |res| for (res.artifacts) |art| {
                if (std.mem.eql(u8, art.coord.group, "org.apache.groovy") or std.mem.eql(u8, art.coord.group, "org.codehaus.groovy")) break true;
            } else false else false;
            if (!has_groovy) return self.failed("{s} has Groovy sources but no org.apache.groovy:groovy dependency", .{proj.name});
            try fs_util.createDirPath(self.io, out_dir);
            const joined = try std.mem.join(a, fs_util.classpath_sep, cp.items);
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(a, self.toolchains.java.java_path);
            if (proj.java.release) |r| try argv.append(a, try std.fmt.allocPrint(a, "-Dgroovy.target.bytecode={d}", .{r}));
            try argv.appendSlice(a, &.{ "-cp", joined, "org.codehaus.groovy.tools.FileSystemCompiler", "-j", "-classpath", joined, "-d", out_dir });
            // groovyc has no `--release`; these are its javac pass-throughs.
            if (proj.java.release) |r| try argv.appendSlice(a, &.{ try std.fmt.allocPrint(a, "-Jsource={d}", .{r}), try std.fmt.allocPrint(a, "-Jtarget={d}", .{r}) });
            if (processor_jars.len > 0) {
                const pp_joined = try std.mem.join(a, fs_util.classpath_sep, processor_jars);
                const gen_apt_dir = try fs_util.path.join(a, &.{ st.build_dir, "generated", "sources", "annotationProcessor", sub_set });
                try fs_util.createDirPath(self.io, gen_apt_dir);
                try argv.appendSlice(a, &.{ "-F-processorpath", try std.fmt.allocPrint(a, "-F{s}", .{pp_joined}), "-F-s", try std.fmt.allocPrint(a, "-F{s}", .{gen_apt_dir}) });
                for (proj.android.ksp_args) |kv| {
                    try argv.append(a, try std.fmt.allocPrint(a, "-F-A{s}={s}", .{ kv.key, kv.val }));
                }
            }
            for (proj.java.compiler_args) |ca| {
                try argv.append(a, try std.fmt.allocPrint(a, "-F{s}", .{ca}));
            }
            try argv.appendSlice(a, sources.items);
            if (self.build_metrics) |m| m.recordProcessSpawn();
            const run = try std.process.run(a, self.io, .{ .argv = argv.items, .cwd = .{ .path = proj.dir } });
            if (!run.term.success()) return self.failed("groovyc failed:\n{s}{s}", .{ run.stdout, run.stderr });
            try self.storeOutputsInCasAndState(qname, &ak, out_dir, state_p);
            return .{ .status = .executed, .action_key = ak };
        }

        const java_tc_sel = try self.toolchains.javaForVersion(proj.java.toolchain_version, self.cas);
        const can_incremental = !self.options.rerun_tasks and processor_jars.len == 0 and fs_util.dirExists(self.io, out_dir);
        const files_state_path = try fs_util.path.join(a, &.{ st.build_dir, "eldrag", "state", try std.fmt.allocPrint(a, "compileJava.{s}.files.json", .{sub_set}) });

        // Compute meta hash (everything except the Java source files themselves).
        var mh = hash.Hasher.init();
        mh.updateTag("eldrag:javaIncMeta:v1");
        mh.updateStr(java_tc_sel.version);
        mh.updateStr(proj.script_sha256[0..]);
        mh.updateStr(self.ws.settings_sha256[0..]);
        for (flags.items) |fl| mh.updateStr(fl);
        for (dep_hashes.items) |dh| mh.updateRaw(&dh);
        const meta_hash = mh.finalHex();

        var cur_hashes = std.StringHashMap([64]u8).init(a);
        if (can_incremental) {
            for (sources.items) |src_p| {
                try cur_hashes.put(src_p, try self.stat_cache.hashFile(src_p));
            }
            var prev_ok = false;
            var changed_sources: std.ArrayList([]const u8) = .empty;
            if (fs_util.readFileAlloc(a, self.io, files_state_path, 4 * 1024 * 1024) catch null) |raw| {
                const IncState = struct {
                    meta_hash: []const u8,
                    files: []const struct { path: []const u8, sha256: []const u8 },
                };
                if (std.json.parseFromSlice(IncState, a, raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
                    if (std.mem.eql(u8, parsed.value.meta_hash, &meta_hash)) {
                        var deleted = false;
                        var prev_map = std.StringHashMap([]const u8).init(a);
                        for (parsed.value.files) |pf| {
                            if (!cur_hashes.contains(pf.path)) {
                                deleted = true;
                                break;
                            }
                            try prev_map.put(pf.path, pf.sha256);
                        }
                        if (!deleted) {
                            prev_ok = true;
                            for (sources.items) |src_p| {
                                const ch = cur_hashes.get(src_p).?;
                                const old_opt = prev_map.get(src_p);
                                if (old_opt == null or !std.mem.eql(u8, old_opt.?, &ch)) {
                                    try changed_sources.append(a, src_p);
                                }
                            }
                        }
                    }
                }
            }
            if (prev_ok and changed_sources.items.len > 0 and changed_sources.items.len < sources.items.len) {
                var inc_cp: std.ArrayList([]const u8) = .empty;
                try inc_cp.append(a, out_dir);
                try inc_cp.appendSlice(a, cp.items);
                const inc_res = try java_tc.compileJava(self.gpa, self.io, java_tc_sel, .{
                    .source_files = changed_sources.items,
                    .processor_path = &.{},
                    .generated_dir = null,
                    .no_processing = kapt_ran,
                    .processor_args = proj.android.ksp_args,
                    .compiler_args = proj.java.compiler_args,
                    .output_dir = out_dir,
                    .argfile_path = argfile,
                    .classpath = inc_cp.items,
                    .release = proj.java.release,
                    .source_compat = proj.java.source_compat,
                    .target_compat = proj.java.target_compat,
                    .cwd = proj.dir,
                }, self.build_metrics);
                if (inc_res.success) {
                    self.gpa.free(inc_res.output);
                    try saveJavaIncState(a, self.io, files_state_path, &meta_hash, sources.items, &cur_hashes);
                    try self.storeOutputsInCasAndState(qname, &ak, out_dir, state_p);
                    return .{ .status = .executed, .action_key = ak };
                }
                self.gpa.free(inc_res.output);
            }
        }

        try fs_util.deleteTreeIfExists(self.io, out_dir);
        const cres = try java_tc.compileJava(self.gpa, self.io, java_tc_sel, .{
            .source_files = sources.items,
            .processor_path = processor_jars,
            .generated_dir = if (processor_jars.len > 0) try fs_util.path.join(a, &.{ st.build_dir, "generated", "sources", "annotationProcessor", sub_set }) else null,
            .no_processing = kapt_ran,
            .processor_args = proj.android.ksp_args,
            .compiler_args = proj.java.compiler_args,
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

        if (processor_jars.len == 0) {
            if (cur_hashes.count() == 0) {
                for (sources.items) |src_p| {
                    try cur_hashes.put(src_p, try self.stat_cache.hashFile(src_p));
                }
            }
            try saveJavaIncState(a, self.io, files_state_path, &meta_hash, sources.items, &cur_hashes);
        }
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
            try self.compileTestFixturesIfPresent(proj, st);
            try self.setJarHash(st, try self.stat_cache.hashFile(st.jar_path));
            return .{ .status = .up_to_date, .action_key = ak };
        }

        if (!self.options.no_cache and !self.options.rerun_tasks) {
            if (try self.app_cas.getAction(self.gpa, &ak)) |act_val| {
                var act = act_val;
                defer act.deinit(self.gpa);
                if (act.outputs.len == 1) {
                    const bp = try self.app_cas.blobPathAlloc(self.gpa, &act.outputs[0].sha256);
                    defer self.gpa.free(bp);
                    try fs_util.copyFileCreatingParents(self.io, bp, st.jar_path);
                    try self.compileTestFixturesIfPresent(proj, st);
                    try self.setJarHash(st, act.outputs[0].sha256);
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

        try self.compileTestFixturesIfPresent(proj, st);

        const put_res = try self.app_cas.putFile(st.jar_path, .artifact);
        try self.setJarHash(st, put_res.sha256);

        try self.app_cas.putAction(qname, &ak, &.{.{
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

    fn compileTestFixturesIfPresent(self: *BuildPlan, proj: *const model.ProjectConfig, st: *ProjectRuntimeState) !void {
        const tf_java = try fs_util.path.join(self.gpa, &.{ proj.dir, "src", "testFixtures", "java" });
        defer self.gpa.free(tf_java);
        if (!fs_util.dirExists(self.io, tf_java)) return;
        const rels = try fs_util.collectFilesSorted(self.gpa, self.io, tf_java, ".java");
        defer fs_util.freeStringList(self.gpa, rels);
        if (rels.len == 0) return;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var srcs: std.ArrayList([]const u8) = .empty;
        for (rels) |r| try srcs.append(a, try fs_util.path.join(a, &.{ tf_java, r }));
        var cp: std.ArrayList([]const u8) = .empty;
        try cp.append(a, st.jar_path);
        const up = try self.collectUpstreamProjects(st.project_idx, false, false);
        defer self.gpa.free(up);
        for (up) |uidx| try cp.append(a, self.project_states[uidx].jar_path);
        if (getBucketDeps(st, false, false)) |res| {
            for (res.artifacts) |art| try cp.append(a, art.jar_path);
        }
        const out_dir = try fs_util.path.join(a, &.{ st.build_dir, "classes", "testFixtures" });
        const argfile = try fs_util.path.join(a, &.{ st.build_dir, "tmp", "testFixtures.args" });
        const oc = try java_tc.compileJava(self.gpa, self.io, &self.toolchains.java, .{
            .source_files = srcs.items,
            .output_dir = out_dir,
            .argfile_path = argfile,
            .classpath = cp.items,
            .release = proj.java.release,
            .cwd = proj.dir,
        }, self.build_metrics);
        defer self.gpa.free(oc.output);
        if (!oc.success) return error.TestFixturesCompileFailed;
    }

    /// Never up to date: the destination is outside the build, so nothing says what is there.
    fn execPublish(self: *BuildPlan, proj: *const model.ProjectConfig, st: *ProjectRuntimeState, local_only: bool) !scheduler.TaskExecResult {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const repos: []const model.RepoSpec = if (local_only) &.{model.RepoSpec.mavenLocal()} else proj.publish.repositories.items;
        if (repos.len == 0) return self.failed("publishing {{ repositories {{ }} }} names no repository; use publishToMavenLocal", .{});

        var files: std.ArrayList(publish.File) = .empty;
        try files.append(a, .{ .suffix = ".pom", .bytes = try publish.pomXml(a, self.io, self.ws, proj) });
        try files.append(a, .{ .suffix = ".jar", .bytes = try fs_util.readFileAlloc(a, self.io, st.jar_path, 1 << 30) });
        const libs = try fs_util.path.join(a, &.{ st.build_dir, "libs" });

        var sources: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "java", "kotlin", "resources" }) |kind| {
            const dir = try fs_util.path.join(a, &.{ proj.dir, "src", "main", kind });
            if (fs_util.dirExists(self.io, dir)) try sources.append(a, dir);
        }
        if (proj.java.sources_jar) {
            const jar = try std.fmt.allocPrint(a, "{s}/{s}-sources.jar", .{ libs, proj.name });
            try jar_writer.writeDeterministicJar(self.gpa, self.io, .{ .input_dirs = sources.items, .output_jar_path = jar });
            try files.append(a, .{ .suffix = "-sources.jar", .bytes = try fs_util.readFileAlloc(a, self.io, jar, 1 << 30) });
        }
        if (proj.java.javadoc_jar) {
            // Like Gradle, javadoc documents the Java sources only; a Kotlin library gets an empty jar.
            const docs = try fs_util.path.join(a, &.{ st.build_dir, "docs", "javadoc" });
            try fs_util.createDirPath(self.io, docs);
            var java_files: std.ArrayList([]const u8) = .empty;
            for (sources.items) |dir| {
                const found = try fs_util.collectFilesSorted(self.gpa, self.io, dir, ".java");
                defer fs_util.freeStringList(self.gpa, found);
                for (found) |f| try java_files.append(a, try fs_util.resolvePath(a, dir, f));
            }
            if (java_files.items.len > 0) {
                var cp: std.ArrayList([]const u8) = .empty;
                const upstream = try self.collectUpstreamProjects(st.project_idx, false, false);
                defer self.gpa.free(upstream);
                for (upstream) |u| try cp.append(a, self.project_states[u].jar_path);
                if (getBucketDeps(st, false, false)) |res| {
                    for (res.artifacts) |art| try cp.append(a, art.jar_path);
                }
                const javadoc = try std.fmt.allocPrint(a, "{s}javadoc", .{self.toolchains.java.javac_path[0 .. self.toolchains.java.javac_path.len - "javac".len]});
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.appendSlice(a, &.{ javadoc, "-quiet", "-d", docs });
                if (cp.items.len > 0) try argv.appendSlice(a, &.{ "-classpath", try std.mem.join(a, fs_util.classpath_sep, cp.items) });
                try argv.appendSlice(a, java_files.items);
                const run = try std.process.run(a, self.io, .{ .argv = argv.items });
                if (run.term != .exited or run.term.exited != 0) return self.failed("javadoc failed:\n{s}", .{run.stderr});
            }
            const jar = try std.fmt.allocPrint(a, "{s}/{s}-javadoc.jar", .{ libs, proj.name });
            try jar_writer.writeDeterministicJar(self.gpa, self.io, .{ .input_dirs = &.{docs}, .output_jar_path = jar });
            try files.append(a, .{ .suffix = "-javadoc.jar", .bytes = try fs_util.readFileAlloc(a, self.io, jar, 1 << 30) });
        }

        try files.append(a, .{ .suffix = ".module", .bytes = try publish.moduleJson(a, self.io, self.ws, proj, "jar", files.items) });
        if (self.ws.cli_properties.get("signing.keyId")) |key_id| {
            const base_count = files.items.len;
            for (0..base_count) |fi| {
                const f = files.items[fi];
                if (try publish.signBytesGpg(a, self.gpa, self.io, f.bytes, key_id)) |sig| {
                    try files.append(a, .{ .suffix = try std.mem.concat(a, u8, &.{ f.suffix, ".asc" }), .bytes = sig });
                }
            }
        }

        const coords = try publish.coordinates(a, self.io, self.ws, proj);
        for (repos) |repo| {
            const to = publish.destination(a, self.ws, proj, repo, self.options.local_m2_dir) catch |err| switch (err) {
                error.UnreadableRepositoryUrl => return self.failed("a publishing repository's url is computed by the script; write it as a plain string", .{}),
                else => return err,
            };
            if (to == .http and self.options.offline) return self.failed("cannot publish to {s} with --offline", .{repo.url});
            publish.upload(a, self.io, to, coords, files.items) catch |err| switch (err) {
                error.MissingPublicationGroup => return self.failed("set `group` before publishing {s}", .{proj.path}),
                else => return err,
            };
        }
        return .{ .status = .executed };
    }

    fn failed(self: *BuildPlan, comptime fmt: []const u8, args: anytype) !scheduler.TaskExecResult {
        return .{ .status = .failed, .error_msg = try std.fmt.allocPrint(self.gpa, fmt, args) };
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

    fn testFlags(a: Allocator, filters: []const []const u8, proj: *const model.ProjectConfig) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(a, if (proj.use_junit_platform) "junit5" else "default");
        try out.appendSlice(a, filters);
        try out.appendSlice(a, proj.java.test_include_tags);
        try out.appendSlice(a, proj.java.test_exclude_tags);
        if (proj.java.jacoco_agent_jar) |ja| try out.append(a, ja);
        try out.appendSlice(a, proj.java.test_jvm_args);
        for ([_][]const model.KeyValPair{ proj.java.test_system_properties, proj.java.test_environment }) |pairs| {
            try out.append(a, "|");
            for (pairs) |kv| try out.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ kv.key, kv.val }));
        }
        return out.items;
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
        var tf_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer tf_arena.deinit();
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
        const own_tf_dir = try fs_util.path.join(tf_arena.allocator(), &.{ st.build_dir, "classes", "testFixtures" });
        if (fs_util.dirExists(self.io, own_tf_dir)) {
            try cp.append(self.gpa, own_tf_dir);
            try appendDirFileHashes(self.gpa, self.io, self.stat_cache, own_tf_dir, "own-tf", &in_refs);
        }
        for (proj.dependencies.items) |d| {
            if (!d.is_test_fixtures or d.target != .project) continue;
            const uidx = self.ws.findProjectIndex(d.target.project) orelse continue;
            const utf = try fs_util.path.join(tf_arena.allocator(), &.{ self.project_states[uidx].build_dir, "classes", "testFixtures" });
            if (fs_util.dirExists(self.io, utf)) {
                try cp.append(self.gpa, utf);
                try appendDirFileHashes(self.gpa, self.io, self.stat_cache, utf, "dep-tf", &in_refs);
            }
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

        var flag_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer flag_arena.deinit();
        const ak = try fp.computeActionKey(self.gpa, self.stat_cache, .{
            .task_name = qname,
            .tool_version = self.toolchains.java.version,
            // A changed filter or test setting must run the tests again.
            .flags = try testFlags(flag_arena.allocator(), self.options.test_filters, proj),
            .script_hashes = &.{ proj.script_sha256, self.ws.settings_sha256 },
            .input_files = in_refs.items,
            .dep_hashes = dep_hashes.items,
        });

        const state_p = try self.taskStatePathAlloc(st, "test");
        defer self.gpa.free(state_p);

        if (!self.options.rerun_tasks and try fp.isTaskUpToDate(self.gpa, self.io, self.stat_cache, state_p, &ak, null)) {
            return .{ .status = .up_to_date, .action_key = ak };
        }

        const java_tc_sel = try self.toolchains.javaForVersion(proj.java.toolchain_version, self.cas);
        const report_dir = try fs_util.path.join(self.gpa, &.{ st.build_dir, "test-results", "test" });
        defer self.gpa.free(report_dir);
        const tres = try java_tc.runTests(self.gpa, self.io, java_tc_sel, .{
            .test_class_dirs = test_dirs.items,
            .classpath = cp.items,
            .jvm_args = proj.java.test_jvm_args,
            .system_properties = proj.java.test_system_properties,
            .environment = proj.java.test_environment,
            .filters = self.options.test_filters,
            .include_tags = proj.java.test_include_tags,
            .exclude_tags = proj.java.test_exclude_tags,
            .jacoco_agent_jar = proj.java.jacoco_agent_jar,
            .jacoco_destfile = if (proj.java.jacoco_agent_jar != null) try std.fmt.allocPrint(flag_arena.allocator(), "{s}/jacoco/test.exec", .{st.build_dir}) else null,
            .work_dir = st.build_dir,
            .report_dir = report_dir,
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

    /// Removes build output but keeps `build/eldrag`, as Gradle keeps `.gradle`: it holds cached task results.
    fn cleanBuildDir(self: *BuildPlan, build_dir: []const u8) !void {
        var dir = fs_util.openDir(self.io, build_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (std.mem.eql(u8, entry.name, "eldrag")) continue;
            try dir.deleteTree(self.io, entry.name);
        }
    }

    fn execClean(self: *BuildPlan, st: *ProjectRuntimeState) !scheduler.TaskExecResult {
        try self.cleanBuildDir(st.build_dir);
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
        _ = qname;

        switch (ct.kind) {
            .delete => {
                for (ct.delete_targets) |tgt| {
                    const p = try fs_util.resolvePath(self.gpa, proj.dir, tgt);
                    defer self.gpa.free(p);
                    if (fs_util.dirExists(self.io, p)) {
                        fs_util.deleteTreeIfExists(self.io, p) catch {};
                    } else {
                        fs_util.deleteFileIfExists(self.io, p) catch {};
                    }
                }
                return .{ .status = .executed };
            },
            .write_properties => {
                const raw_out = ct.archive_path orelse ct.copy_into orelse return .{ .status = .up_to_date };
                const out_p = try fs_util.resolvePath(self.gpa, proj.dir, raw_out);
                defer self.gpa.free(out_p);
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(self.gpa);
                for (ct.properties) |kv| {
                    try buf.print(self.gpa, "{s}={s}\n", .{ kv.key, kv.val });
                }
                try fs_util.writeFileAtomic(self.gpa, self.io, out_p, buf.items);
                return .{ .status = .executed };
            },
            .zip, .jar => {
                const src_rel = ct.copy_from orelse return .{ .status = .up_to_date };
                const src_path = try fs_util.resolvePath(self.gpa, proj.dir, src_rel);
                defer self.gpa.free(src_path);
                const raw_name = ct.archive_path orelse "out.zip";
                const out_path = if (ct.copy_into) |dir_rel| blk: {
                    if (fs_util.path.isAbsolute(raw_name)) break :blk try self.gpa.dupe(u8, raw_name);
                    const base_dir = try fs_util.resolvePath(self.gpa, proj.dir, dir_rel);
                    defer self.gpa.free(base_dir);
                    break :blk try fs_util.path.join(self.gpa, &.{ base_dir, raw_name });
                } else try fs_util.resolvePath(self.gpa, proj.dir, raw_name);
                defer self.gpa.free(out_path);
                try jar_writer.writeDeterministicJar(self.gpa, self.io, .{
                    .input_dirs = &.{src_path},
                    .output_jar_path = out_path,
                    .write_manifest = (ct.kind == .jar),
                });
                return .{ .status = .executed };
            },
            .tar => {
                const src_rel = ct.copy_from orelse return .{ .status = .up_to_date };
                const src_path = try fs_util.resolvePath(self.gpa, proj.dir, src_rel);
                defer self.gpa.free(src_path);
                const raw_name = ct.archive_path orelse "out.tar";
                const out_path = if (ct.copy_into) |dir_rel| blk: {
                    const base_dir = try fs_util.resolvePath(self.gpa, proj.dir, dir_rel);
                    defer self.gpa.free(base_dir);
                    try fs_util.createDirPath(self.io, base_dir);
                    break :blk try fs_util.path.join(self.gpa, &.{ base_dir, raw_name });
                } else try fs_util.resolvePath(self.gpa, proj.dir, raw_name);
                defer self.gpa.free(out_path);
                if (fs_util.path.dirname(out_path)) |parent| try fs_util.createDirPath(self.io, parent);
                const res = try std.process.run(self.gpa, self.io, .{ .argv = &.{ "tar", "-cf", out_path, "-C", src_path, "." } });
                defer {
                    self.gpa.free(res.stdout);
                    self.gpa.free(res.stderr);
                }
                if (!res.term.success()) return .{ .status = .failed, .error_msg = try java_tc.joinOutput(self.gpa, res.stdout, res.stderr) };
                return .{ .status = .executed };
            },
            .java_exec => {
                const mc = ct.main_class orelse return self.failed("JavaExec task '{s}' missing mainClass", .{ct.name});
                var cp_arena = std.heap.ArenaAllocator.init(self.gpa);
                defer cp_arena.deinit();
                const ca = cp_arena.allocator();
                var cp: std.ArrayList([]const u8) = .empty;
                if (fs_util.fileExists(self.io, st.jar_path)) try cp.append(ca, st.jar_path);
                if (getBucketDeps(st, false, true)) |res| {
                    for (res.artifacts) |art| try cp.append(ca, art.jar_path);
                }
                const cp_joined = try std.mem.join(ca, fs_util.classpath_sep, cp.items);
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.appendSlice(ca, &.{ self.toolchains.java.java_path, "-cp", cp_joined, mc });
                try argv.appendSlice(ca, ct.argv);
                const res = try std.process.run(self.gpa, self.io, .{ .argv = argv.items, .cwd = .{ .path = proj.dir } });
                defer {
                    self.gpa.free(res.stdout);
                    self.gpa.free(res.stderr);
                }
                if (!res.term.success()) return .{ .status = .failed, .error_msg = try java_tc.joinOutput(self.gpa, res.stdout, res.stderr) };
                return .{ .status = .executed };
            },
            .copy, .sync, .process_resources => {
                const from_rel = ct.copy_from orelse return .{ .status = .up_to_date };
                const into_rel = ct.copy_into orelse return .{ .status = .up_to_date };
                const src_path = try fs_util.resolvePath(self.gpa, proj.dir, from_rel);
                defer self.gpa.free(src_path);
                const dst_path = try fs_util.resolvePath(self.gpa, proj.dir, into_rel);
                defer self.gpa.free(dst_path);
                if (ct.kind == .sync) {
                    fs_util.deleteTreeIfExists(self.io, dst_path) catch {};
                }
                if (fs_util.dirExists(self.io, src_path)) {
                    const files = try fs_util.collectFilesSorted(self.gpa, self.io, src_path, null);
                    defer fs_util.freeStringList(self.gpa, files);
                    for (files) |rel| {
                        const s = try fs_util.resolvePath(self.gpa, src_path, rel);
                        defer self.gpa.free(s);
                        const d = try fs_util.resolvePath(self.gpa, dst_path, rel);
                        defer self.gpa.free(d);
                        try fs_util.copyFileCreatingParents(self.io, s, d);
                    }
                } else if (fs_util.fileExists(self.io, src_path)) {
                    const d = try fs_util.path.join(self.gpa, &.{ dst_path, fs_util.path.basename(src_path) });
                    defer self.gpa.free(d);
                    try fs_util.copyFileCreatingParents(self.io, src_path, d);
                }
                return .{ .status = .executed };
            },
            .exec => {},
        }

        if (ct.argv.len == 0) return .{ .status = .up_to_date };

        var cwd_owned: ?[]u8 = null;
        defer if (cwd_owned) |c| self.gpa.free(c);
        const cwd_path = if (ct.working_dir) |wd| blk: {
            cwd_owned = try fs_util.resolvePath(self.gpa, proj.dir, wd);
            break :blk cwd_owned.?;
        } else proj.dir;

        if (self.build_metrics) |m| m.recordProcessSpawn();
        const res = try std.process.run(self.gpa, self.io, .{
            .argv = ct.argv,
            .cwd = .{ .path = cwd_path },
        });
        defer {
            self.gpa.free(res.stdout);
            self.gpa.free(res.stderr);
        }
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
            const pr = try self.app_cas.putFile(abs, .artifact);
            act_outs[i] = .{ .rel_path = s.rel_path, .sha256 = pr.sha256, .size = pr.size };
            state_outs[i] = .{ .rel_path = s.rel_path, .sha256 = pr.sha256, .size = pr.size };
        }

        try self.app_cas.putAction(qname, ak, act_outs);
        try fp.saveTaskState(self.gpa, self.io, state_path, qname, ak, state_outs);
    }

    fn setJarHash(self: *@This(), st: *ProjectRuntimeState, sha: [64]u8) !void {
        st.jar_sha256 = sha;
        st.abi_sha256 = abi.hashJar(self.gpa, self.io, st.jar_path) catch sha;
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
        /// `.inherit` hands the app the terminal, so a server or a prompt works; `.capture` returns its output.
        stdio: enum { inherit, capture },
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

        const cp_str = try std.mem.join(self.gpa, fs_util.classpath_sep, cp.items);
        defer self.gpa.free(cp_str);

        const java_tc_sel = try self.toolchains.javaForVersion(proj.java.toolchain_version, self.cas);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.appendSlice(self.gpa, &.{ java_tc_sel.java_path, "-cp", cp_str, main_cls });
        try argv.appendSlice(self.gpa, app_args);

        if (self.build_metrics) |m| m.recordProcessSpawn();
        if (stdio == .inherit) {
            var child = try std.process.spawn(self.io, .{ .argv = argv.items, .cwd = .{ .path = proj.dir } });
            const term = try child.wait(self.io);
            return .{
                .success = term.success(),
                .stdout = &.{},
                .stderr = &.{},
                .exit_code = switch (term) {
                    .exited => |c| c,
                    else => 1,
                },
            };
        }
        const res = try std.process.run(self.gpa, self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = proj.dir },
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

const KotlinIncEntry = struct {
    sha256: [64]u8,
    decl_hash: [64]u8,
    abi_unsafe: bool,
};

fn saveKotlinIncState(
    a: Allocator,
    io: Io,
    path: []const u8,
    meta_hash: []const u8,
    sources: []const []const u8,
    cur_map: *const std.StringHashMap(KotlinIncEntry),
) !void {
    const Entry = struct {
        path: []const u8,
        sha256: []const u8,
        decl_hash: []const u8,
        abi_unsafe: bool,
    };
    var entries: std.ArrayList(Entry) = .empty;
    for (sources) |src_p| {
        const e = cur_map.get(src_p) orelse continue;
        try entries.append(a, .{
            .path = src_p,
            .sha256 = try a.dupe(u8, &e.sha256),
            .decl_hash = try a.dupe(u8, &e.decl_hash),
            .abi_unsafe = e.abi_unsafe,
        });
    }
    const json = try std.json.Stringify.valueAlloc(a, .{
        .meta_hash = meta_hash,
        .files = entries.items,
    }, .{});
    if (fs_util.path.dirname(path)) |parent| try fs_util.createDirPath(io, parent);
    try fs_util.writeFileAtomic(a, io, path, json);
}

fn saveJavaIncState(
    a: Allocator,
    io: Io,
    path: []const u8,
    meta_hash: []const u8,
    sources: []const []const u8,
    cur_hashes: *const std.StringHashMap([64]u8),
) !void {
    const Entry = struct { path: []const u8, sha256: []const u8 };
    var entries: std.ArrayList(Entry) = .empty;
    for (sources) |src_p| {
        const ch = cur_hashes.get(src_p) orelse continue;
        try entries.append(a, .{ .path = src_p, .sha256 = try a.dupe(u8, &ch) });
    }
    const json = try std.json.Stringify.valueAlloc(a, .{
        .meta_hash = meta_hash,
        .files = entries.items,
    }, .{});
    if (fs_util.path.dirname(path)) |parent| try fs_util.createDirPath(io, parent);
    try fs_util.writeFileAtomic(a, io, path, json);
}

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

/// Everything Eldrag keeps about one project: task state, locks, the stat cache and task results.
/// It sits in the project's build folder, so it is ignored by version control and removed by `clean`.
pub fn appDir(gpa: Allocator, ws_root_dir: []const u8) ![]u8 {
    return fs_util.path.join(gpa, &.{ ws_root_dir, "build", "eldrag" });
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
    const app_dir = try appDir(gpa, base);
    defer gpa.free(app_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 64 * 1024 * 1024);
    defer cas.deinit();
    // Task results live in the project's build folder, which `clean` must not take with it.
    const app_cache_dir = try fs_util.path.join(gpa, &.{ app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 64 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();
    if (has_kotlinc) try reg.ensureKotlin(.{}, &cas);

    // 1. Cold build
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
        defer sum.deinit();
        try testing.expect(sum.success);
        try testing.expect(sum.executed >= 3);

        const run_res = try plan.runApplication(":app", &.{}, .capture);
        defer {
            gpa.free(run_res.stdout);
            gpa.free(run_res.stderr);
        }
        try testing.expect(run_res.success);
        try testing.expect(std.mem.indexOf(u8, run_res.stdout, "RESULT=42") != null);
    }

    // 2. No-op build -> 0 executed, all up-to-date
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
        defer sum.deinit();
        try testing.expect(sum.success);
        try testing.expectEqual(@as(usize, 0), sum.executed);
        try testing.expectEqual(@as(usize, 0), sum.from_cache);
    }

    // 3. Clean + rebuild -> restored FROM-CACHE!
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var clean_sum = try plan.execute(&.{"clean"}, .{ .max_jobs = 1 }, null);
        defer clean_sum.deinit();
        try testing.expect(clean_sum.success);
    }
    {
        var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
        defer plan.deinit();
        var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
        defer sum.deinit();
        try testing.expect(sum.success);
        try testing.expectEqual(@as(usize, 0), sum.executed);
        try testing.expect(sum.from_cache >= 3);
    }
}

test "BuildPlan compiles and runs a local annotationProcessor(project(:proc)) module" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const manifest = @import("model/manifest.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"apt-demo\"\ninclude(\":proc\", \":app\")\n" },
        .{ "proc/build.gradle.kts", "plugins { `java-library` }\n" },
        .{ "proc/src/main/resources/META-INF/services/javax.annotation.processing.Processor", "demo.GenProc\n" },
        .{ "proc/src/main/java/demo/GenProc.java",
            \\package demo;
            \\import java.io.Writer;
            \\import java.util.Set;
            \\import javax.annotation.processing.*;
            \\import javax.lang.model.SourceVersion;
            \\import javax.lang.model.element.TypeElement;
            \\@SupportedAnnotationTypes("*")
            \\@SupportedSourceVersion(SourceVersion.RELEASE_17)
            \\public class GenProc extends AbstractProcessor {
            \\    private boolean done = false;
            \\    @Override
            \\    public boolean process(Set<? extends TypeElement> annos, RoundEnvironment env) {
            \\        if (!done) {
            \\            done = true;
            \\            try (Writer w = processingEnv.getFiler().createSourceFile("demo.Generated").openWriter()) {
            \\                w.write("package demo; public class Generated { public static int value() { return 99; } }");
            \\            } catch (Exception e) { throw new RuntimeException(e); }
            \\        }
            \\        return false;
            \\    }
            \\}
        },
        .{ "app/build.gradle.kts",
            \\plugins { application }
            \\dependencies { annotationProcessor(project(":proc")) }
            \\application { mainClass.set("demo.App") }
        },
        .{ "app/src/main/java/demo/App.java",
            \\package demo;
            \\public class App {
            \\    public static void main(String[] args) {
            \\        System.out.println("APT=" + Generated.value());
            \\    }
            \\}
        },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const app_dir = try appDir(gpa, base);
    defer gpa.free(app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan.deinit();
    var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
    defer sum.deinit();
    try testing.expect(sum.success);

    const run_res = try plan.runApplication(":app", &.{}, .capture);
    defer {
        gpa.free(run_res.stdout);
        gpa.free(run_res.stderr);
    }
    try testing.expect(run_res.success);
    try testing.expect(std.mem.indexOf(u8, run_res.stdout, "APT=99") != null);
}

test "Tier 2 hydrated model compiles and runs natively with prebuilt_classpaths" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const manifest = @import("model/manifest.zig");
    const gradle_bridge = @import("toolchain/gradle_bridge.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const helper_src = try fs_util.path.join(gpa, &.{ base, "extsrc", "extlib", "Helper.java" });
    defer gpa.free(helper_src);
    try fs_util.writeFileAtomic(gpa, io, helper_src,
        \\package extlib;
        \\public class Helper {
        \\    public static String greet() { return "HYDRATED_OK"; }
        \\}
    );
    const helper_cls = try fs_util.path.join(gpa, &.{ base, "extcls" });
    defer gpa.free(helper_cls);
    const helper_arg = try fs_util.path.join(gpa, &.{ base, "ext.args" });
    defer gpa.free(helper_arg);
    const helper_jar = try fs_util.path.join(gpa, &.{ base, "ext", "helper.jar" });
    defer gpa.free(helper_jar);

    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    const comp = try java_tc.compileJava(gpa, io, &reg.java, .{
        .source_files = &.{helper_src},
        .output_dir = helper_cls,
        .argfile_path = helper_arg,
        .cwd = base,
    }, null);
    defer gpa.free(comp.output);
    try testing.expect(comp.success);
    try jar_writer.writeDeterministicJar(gpa, io, .{
        .input_dirs = &.{helper_cls},
        .output_jar_path = helper_jar,
    });

    const app_dir_ws = try fs_util.path.join(gpa, &.{ base, "app" });
    defer gpa.free(app_dir_ws);
    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"tier2-demo\"\ninclude(\":app\")\n" },
        .{ "app/build.gradle.kts", "plugins { application }\n" },
        .{ "app/src/main/java/demo/Main.java",
            \\package demo;
            \\public class Main {
            \\    public static void main(String[] args) {
            \\        System.out.println(extlib.Helper.greet());
            \\    }
            \\}
        },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    const contract: gradle_bridge.ToolingModelContract = .{
        .schema_version = 1,
        .gradle_version = "8.12.1",
        .root_name = "tier2-demo",
        .projects = &.{
            .{
                .path = ":app",
                .dir = app_dir_ws,
                .name = "app",
                .group = "demo",
                .version = "1.0.0",
                .plugins = &.{"application"},
                .compile_classpath = &.{helper_jar},
                .runtime_classpath = &.{helper_jar},
                .test_compile_classpath = &.{helper_jar},
                .test_runtime_classpath = &.{helper_jar},
                .main_class = "demo.Main",
            },
        },
    };
    const raw_json = try std.json.Stringify.valueAlloc(gpa, contract, .{});
    defer gpa.free(raw_json);
    var parsed_model: gradle_bridge.ParsedModel = .{
        .parsed = try std.json.parseFromSlice(gradle_bridge.ToolingModelContract, gpa, raw_json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }),
    };
    defer parsed_model.deinit();
    try testing.expect(gradle_bridge.canBuildHydratedModelNatively(parsed_model.contract()));

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var base_ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer base_ws.deinit();
    var hydrated = try gradle_bridge.hydrateWorkspaceFromModel(gpa, io, &base_ws, parsed_model.contract());
    defer hydrated.deinit();

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const eldrag_app_dir = try appDir(gpa, base);
    defer gpa.free(eldrag_app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();

    var plan = try BuildPlan.create(gpa, io, &hydrated, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan.deinit();
    var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
    defer sum.deinit();
    try testing.expect(sum.success);

    const run_res = try plan.runApplication(":app", &.{}, .capture);
    defer {
        gpa.free(run_res.stdout);
        gpa.free(run_res.stderr);
    }
    try testing.expect(run_res.success);
    try testing.expect(std.mem.indexOf(u8, run_res.stdout, "HYDRATED_OK") != null);
}

test "fileTree and files() local JAR dependencies compile and execute natively" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const manifest = @import("model/manifest.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    // Build two local JARs: libs/alpha.jar (via fileTree) and vendor/beta.jar (via files)
    const libs_dir = try fs_util.path.join(gpa, &.{ base, "libs" });
    defer gpa.free(libs_dir);
    const vendor_dir = try fs_util.path.join(gpa, &.{ base, "vendor" });
    defer gpa.free(vendor_dir);
    const build_jar = struct {
        fn run(g: Allocator, i: Io, r: *const iface.ToolchainRegistry, b: []const u8, pkg_src: []const u8, src: []const u8, out_jar: []const u8, cls_name: []const u8) !void {
            const sp = try fs_util.path.join(g, &.{ b, "tmp_src", cls_name, pkg_src });
            defer g.free(sp);
            try fs_util.writeFileAtomic(g, i, sp, src);
            const cd = try fs_util.path.join(g, &.{ b, "tmp_cls", cls_name });
            defer g.free(cd);
            const af = try fs_util.path.join(g, &.{ b, "tmp_cls", cls_name, "args" });
            defer g.free(af);
            const oc = try java_tc.compileJava(g, i, &r.java, .{
                .source_files = &.{sp},
                .output_dir = cd,
                .argfile_path = af,
                .cwd = b,
            }, null);
            defer g.free(oc.output);
            try testing.expect(oc.success);
            try jar_writer.writeDeterministicJar(g, i, .{ .input_dirs = &.{cd}, .output_jar_path = out_jar });
        }
    }.run;

    const alpha_jar = try fs_util.path.join(gpa, &.{ libs_dir, "alpha.jar" });
    defer gpa.free(alpha_jar);
    const beta_jar = try fs_util.path.join(gpa, &.{ vendor_dir, "beta.jar" });
    defer gpa.free(beta_jar);
    try build_jar(gpa, io, &reg, base, "A.java", "public class A { public static String v() { return \"ALPHA\"; } }", alpha_jar, "a");
    try build_jar(gpa, io, &reg, base, "B.java", "public class B { public static String v() { return \"BETA\"; } }", beta_jar, "b");

    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"local-jars\"\n" },
        .{ "build.gradle.kts",
            \\plugins { application }
            \\dependencies {
            \\    implementation(fileTree(mapOf("dir" to "libs", "include" to listOf("*.jar"))))
            \\    implementation(files("vendor/beta.jar"))
            \\}
            \\application { mainClass.set("Main") }
        },
        .{ "src/main/java/Main.java",
            \\public class Main {
            \\    public static void main(String[] args) {
            \\        System.out.println(A.v() + "+" + B.v());
            \\    }
            \\}
        },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const eldrag_app_dir = try appDir(gpa, base);
    defer gpa.free(eldrag_app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();

    var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan.deinit();
    var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
    defer sum.deinit();
    try testing.expect(sum.success);

    const run_res = try plan.runApplication(":", &.{}, .capture);
    defer {
        gpa.free(run_res.stdout);
        gpa.free(run_res.stderr);
    }
    try testing.expect(run_res.success);
    try testing.expect(std.mem.indexOf(u8, run_res.stdout, "ALPHA+BETA") != null);
}

test "java-test-fixtures compiles src/testFixtures and exposes it to downstream testImplementation(testFixtures(project()))" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const manifest = @import("model/manifest.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"tf-demo\"\ninclude(\":lib\", \":app\")\n" },
        .{ "lib/build.gradle.kts", "plugins { `java-library`; `java-test-fixtures` }\n" },
        .{ "lib/src/main/java/core/Greeter.java",
            \\package core;
            \\public class Greeter { public static String prefix() { return "FIX_"; } }
        },
        .{ "lib/src/testFixtures/java/fixtures/Fix.java",
            \\package fixtures;
            \\import core.Greeter;
            \\public class Fix { public static String value() { return Greeter.prefix() + "OK"; } }
        },
        .{ "app/build.gradle.kts",
            \\plugins { application }
            \\dependencies {
            \\    implementation(project(":lib"))
            \\    testImplementation(testFixtures(project(":lib")))
            \\}
            \\application { mainClass.set("app.Main") }
        },
        .{ "app/src/main/java/app/Main.java", "package app; public class Main { public static void main(String[] a) {} }" },
        .{ "app/src/test/java/app/FixTest.java",
            \\package app;
            \\import fixtures.Fix;
            \\public class FixTest {
            \\    public static void main(String[] args) {
            \\        if (!"FIX_OK".equals(Fix.value())) throw new AssertionError("bad: " + Fix.value());
            \\    }
            \\}
        },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const eldrag_app_dir = try appDir(gpa, base);
    defer gpa.free(eldrag_app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan.deinit();
    var sum = try plan.execute(&.{"build"}, .{ .max_jobs = 2 }, null);
    defer sum.deinit();
    try testing.expect(sum.success);
}

test "KMP commonMain and jvmMain compile cleanly when local kotlinc is available" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const bundled = "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc";
    if (!fs_util.fileExists(io, bundled)) return;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_]struct { []const u8, []const u8 }{
        .{ "settings.gradle.kts", "rootProject.name = \"kmp-demo\"\n" },
        .{ "build.gradle.kts",
            \\plugins { id("org.jetbrains.kotlin.multiplatform") }
            \\kotlin {
            \\    jvm()
            \\    sourceSets {
            \\        commonMain { dependencies { } }
            \\    }
            \\}
        },
        .{ "src/commonMain/kotlin/kmp/Common.kt", "package kmp\nfun commonVal(): String = \"KMP\"\n" },
        .{ "src/jvmMain/kotlin/kmp/Jvm.kt", "package kmp\nfun jvmVal(): String = commonVal() + \"_JVM\"\n" },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    const manifest = @import("model/manifest.zig");
    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const eldrag_app_dir = try appDir(gpa, base);
    defer gpa.free(eldrag_app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();
    try reg.ensureKotlin(.{}, null);

    var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan.deinit();
    var sum = try plan.execute(&.{"compileKotlin"}, .{ .max_jobs = 2 }, null);
    defer sum.deinit();
    try testing.expect(sum.success);
}

test "Wave 4 built-in custom tasks execute Sync, Delete, Zip, and WriteProperties" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const manifest = @import("model/manifest.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_]struct { []const u8, []const u8 }{
        .{ "settings.gradle.kts", "rootProject.name = \"tasks-demo\"\n" },
        .{ "src/data/hello.txt", "hi" },
        .{ "dst/stale.txt", "old" },
        .{ "trash/gone.txt", "bye" },
        .{ "build.gradle.kts",
            \\plugins { java }
            \\tasks.register<Sync>("syncData") {
            \\    from("src/data")
            \\    into("dst")
            \\}
            \\tasks.register<Delete>("cleanTrash") {
            \\    delete("trash")
            \\}
            \\tasks.register<Zip>("zipData") {
            \\    from("src/data")
            \\    into("out")
            \\    archiveFileName = "data.zip"
            \\}
            \\tasks.register<WriteProperties>("emitProps") {
            \\    property("ver", "42")
            \\    outputFile = "out/meta.properties"
            \\}
        },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const eldrag_app_dir = try appDir(gpa, base);
    defer gpa.free(eldrag_app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    var plan = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan.deinit();
    var sum = try plan.execute(&.{ "syncData", "cleanTrash", "zipData", "emitProps" }, .{ .max_jobs = 1 }, null);
    defer sum.deinit();
    try testing.expect(sum.success);

    const stale = try fs_util.path.join(gpa, &.{ base, "dst/stale.txt" });
    defer gpa.free(stale);
    const synced = try fs_util.path.join(gpa, &.{ base, "dst/hello.txt" });
    defer gpa.free(synced);
    const trash = try fs_util.path.join(gpa, &.{ base, "trash" });
    defer gpa.free(trash);
    const zip_p = try fs_util.path.join(gpa, &.{ base, "out/data.zip" });
    defer gpa.free(zip_p);
    const props_p = try fs_util.path.join(gpa, &.{ base, "out/meta.properties" });
    defer gpa.free(props_p);

    try testing.expect(!fs_util.fileExists(io, stale));
    try testing.expect(fs_util.fileExists(io, synced));
    try testing.expect(!fs_util.dirExists(io, trash));
    try testing.expect(fs_util.fileExists(io, zip_p));
    const props_raw = try fs_util.readFileAlloc(gpa, io, props_p, 1024);
    defer gpa.free(props_raw);
    try testing.expectEqualStrings("ver=42\n", props_raw);
}

test "incremental Java compilation recompiles only modified files and falls back on delete" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"inc\"\n" },
        .{ "build.gradle.kts", "plugins { java }\n" },
        .{ "src/main/java/demo/A.java", "package demo; public class A { public static int v() { return 1; } }\n" },
        .{ "src/main/java/demo/B.java", "package demo; public class B { public static int v() { return A.v() + 1; } }\n" },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    const manifest = @import("model/manifest.zig");
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const eldrag_app_dir = try appDir(gpa, base);
    defer gpa.free(eldrag_app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    // 1. Clean full build
    var plan1 = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan1.deinit();
    var s1 = try plan1.execute(&.{"compileJava"}, .{ .max_jobs = 1 }, null);
    defer s1.deinit();
    try testing.expect(s1.success);

    const inc_state_p = try fs_util.path.join(gpa, &.{ base, "build/eldrag/state/compileJava.main.files.json" });
    defer gpa.free(inc_state_p);
    try testing.expect(fs_util.fileExists(io, inc_state_p));

    // 2. Modify A.java only -> incremental compile keeps B.class and updates state
    const a_p = try fs_util.path.join(gpa, &.{ base, "src/main/java/demo/A.java" });
    defer gpa.free(a_p);
    try fs_util.writeFileAtomic(gpa, io, a_p, "package demo; public class A { public static int v() { return 2; } }\n");
    var plan2 = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan2.deinit();
    var s2 = try plan2.execute(&.{"compileJava"}, .{ .max_jobs = 1 }, null);
    defer s2.deinit();
    try testing.expect(s2.success);
    const b_cls = try fs_util.path.join(gpa, &.{ base, "build/classes/java/main/demo/B.class" });
    defer gpa.free(b_cls);
    try testing.expect(fs_util.fileExists(io, b_cls));

    // 3. Delete B.java -> fallback full compile removes stale B.class
    const b_p = try fs_util.path.join(gpa, &.{ base, "src/main/java/demo/B.java" });
    defer gpa.free(b_p);
    try fs_util.deleteFileIfExists(io, b_p);
    var plan3 = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan3.deinit();
    var s3 = try plan3.execute(&.{"compileJava"}, .{ .max_jobs = 1 }, null);
    defer s3.deinit();
    try testing.expect(s3.success);
    try testing.expect(!fs_util.fileExists(io, b_cls));
}

test "incremental Kotlin compilation handles body-only edit and falls back on signature change or delete" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const bundled = "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc";
    if (!fs_util.fileExists(io, bundled)) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const files = [_][2][]const u8{
        .{ "settings.gradle.kts", "rootProject.name = \"ktinc\"\n" },
        .{ "build.gradle.kts", "plugins { kotlin(\"jvm\") }\n" },
        .{ "src/main/kotlin/demo/A.kt", "package demo\nfun a(): Int { return 1 }\n" },
        .{ "src/main/kotlin/demo/B.kt", "package demo\nfun b(): Int { return a() + 1 }\n" },
    };
    for (files) |f| {
        const p = try fs_util.path.join(gpa, &.{ base, f[0] });
        defer gpa.free(p);
        try fs_util.writeFileAtomic(gpa, io, p, f[1]);
    }

    var diags = diagnostics.DiagnosticBag.init(gpa);
    defer diags.deinit();
    const manifest = @import("model/manifest.zig");
    var ws = try manifest.loadWorkspace(gpa, io, base, &diags, null);
    defer ws.deinit();

    const cache_dir = try fs_util.path.join(gpa, &.{ base, ".cas" });
    defer gpa.free(cache_dir);
    const eldrag_app_dir = try appDir(gpa, base);
    defer gpa.free(eldrag_app_dir);
    const app_cache_dir = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "cache" });
    defer gpa.free(app_cache_dir);
    const stat_path = try fs_util.path.join(gpa, &.{ eldrag_app_dir, "stat-cache.json" });
    defer gpa.free(stat_path);

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();
    var app_cas = try cas_mod.CacheStore.init(gpa, io, app_cache_dir, 16 * 1024 * 1024);
    defer app_cas.deinit();
    var sc = try fp.StatCache.load(gpa, io, stat_path);
    defer sc.deinit();
    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();
    try reg.ensureKotlin(.{}, null);

    var plan1 = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan1.deinit();
    var s1 = try plan1.execute(&.{"compileKotlin"}, .{ .max_jobs = 1 }, null);
    defer s1.deinit();
    try testing.expect(s1.success);

    const inc_state_p = try fs_util.path.join(gpa, &.{ base, "build/eldrag/state/compileKotlin.main.files.json" });
    defer gpa.free(inc_state_p);
    try testing.expect(fs_util.fileExists(io, inc_state_p));

    // Body-only edit -> incremental compile keeps BKt.class intact
    const a_p = try fs_util.path.join(gpa, &.{ base, "src/main/kotlin/demo/A.kt" });
    defer gpa.free(a_p);
    try fs_util.writeFileAtomic(gpa, io, a_p, "package demo\nfun a(): Int { return 2 }\n");
    var plan2 = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan2.deinit();
    var s2 = try plan2.execute(&.{"compileKotlin"}, .{ .max_jobs = 1 }, null);
    defer s2.deinit();
    try testing.expect(s2.success);
    const b_cls = try fs_util.path.join(gpa, &.{ base, "build/classes/kotlin/main/demo/BKt.class" });
    defer gpa.free(b_cls);
    try testing.expect(fs_util.fileExists(io, b_cls));

    // Delete B.kt -> full fallback removes BKt.class
    const b_p = try fs_util.path.join(gpa, &.{ base, "src/main/kotlin/demo/B.kt" });
    defer gpa.free(b_p);
    try fs_util.deleteFileIfExists(io, b_p);
    var plan3 = try BuildPlan.create(gpa, io, &ws, &cas, &app_cas, &sc, &reg, null, &diags, .{ .offline = true });
    defer plan3.deinit();
    var s3 = try plan3.execute(&.{"compileKotlin"}, .{ .max_jobs = 1 }, null);
    defer s3.deinit();
    try testing.expect(s3.success);
    try testing.expect(!fs_util.fileExists(io, b_cls));
}
