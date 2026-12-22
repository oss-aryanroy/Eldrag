const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const ephemeral = @import("../ephemeral.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const resolver_mod = @import("../deps/resolver.zig");
const java_tc = @import("../toolchain/java.zig");
const manifest_merger = @import("manifest_merger.zig");

pub const KspJob = struct {
    module_name: []const u8,
    project_base_dir: []const u8,
    kotlin_version: []const u8 = "2.1.20",
    ksp_version: []const u8 = "2.1.20-1.0.31",
    processor_deps: []const model.ExternalDep,
    extra_processor_jars: []const []const u8 = &.{},
    src_dirs: []const []const u8 = &.{},
    extra_sources: []const []const u8 = &.{},
    extra_java_roots: []const []const u8 = &.{},
    ap_options: []const manifest_merger.KeyVal = &.{},
};

pub const KspRunOptions = struct {
    java_path: []const u8,
    compile_classpath: []const []const u8,
    storage_mode: ephemeral.StorageMode,
    cas: ?*cas_mod.CacheStore = null,
    local_m2_dir: ?[]const u8 = null,
    scratch_dir: []const u8,
    deps_scratch_dir: []const u8,
    offline: bool = false,
    extra_repos: []const model.RepoSpec = &.{},
    max_jobs: usize = 0,
};

pub const KspResult = struct {
    gpa: Allocator,
    success: bool,
    kotlin_out_dir: []u8 = &.{},
    java_out_dir: []u8 = &.{},
    res_out_dir: []u8 = &.{},
    output: []u8 = &.{},

    pub fn deinit(self: *KspResult) void {
        if (self.kotlin_out_dir.len > 0) self.gpa.free(self.kotlin_out_dir);
        if (self.java_out_dir.len > 0) self.gpa.free(self.java_out_dir);
        if (self.res_out_dir.len > 0) self.gpa.free(self.res_out_dir);
        if (self.output.len > 0) self.gpa.free(self.output);
    }
};

pub fn isKsp1Version(ver: []const u8) bool {
    return std.mem.indexOf(u8, ver, "-1.") != null;
}

pub fn kspVersionForKotlin(kotlin_ver: []const u8) []const u8 {
    if (std.mem.startsWith(u8, kotlin_ver, "2.4.")) return "2.3.12";
    if (std.mem.startsWith(u8, kotlin_ver, "2.3.")) return "2.3.12";
    if (std.mem.startsWith(u8, kotlin_ver, "2.2.20")) return "2.2.20-2.0.4";
    if (std.mem.startsWith(u8, kotlin_ver, "2.2.10")) return "2.2.10-2.0.2";
    if (std.mem.startsWith(u8, kotlin_ver, "2.2.0")) return "2.2.0-2.0.2";
    if (std.mem.startsWith(u8, kotlin_ver, "2.1.21")) return "2.1.21-2.0.2";
    if (std.mem.startsWith(u8, kotlin_ver, "2.1.20")) return "2.1.20-1.0.31";
    if (std.mem.startsWith(u8, kotlin_ver, "2.1.10")) return "2.1.10-1.0.29";
    if (std.mem.startsWith(u8, kotlin_ver, "2.1.0")) return "2.1.0-1.0.28";
    return "2.1.20-1.0.31";
}

fn parseMajorMinor(ver: []const u8) ?struct { maj: u32, min: u32 } {
    var segs = std.mem.splitAny(u8, ver, ".-");
    const m_s = segs.next() orelse return null;
    const n_s = segs.next() orelse return null;
    const maj = std.fmt.parseInt(u32, m_s, 10) catch return null;
    const min = std.fmt.parseInt(u32, n_s, 10) catch return null;
    return .{ .maj = maj, .min = min };
}

pub fn clampKsp2LanguageVersion(a: Allocator, kotlin_ver: []const u8, ksp_ver: []const u8) ![]const u8 {
    const kv = parseMajorMinor(kotlin_ver);
    const sv = parseMajorMinor(ksp_ver);
    if (kv != null and sv != null) {
        const k = kv.?;
        const s = sv.?;
        const use_k = (k.maj < s.maj) or (k.maj == s.maj and k.min <= s.min);
        const pick = if (use_k) k else s;
        return std.fmt.allocPrint(a, "{d}.{d}", .{ pick.maj, pick.min });
    }
    if (sv) |s| return std.fmt.allocPrint(a, "{d}.{d}", .{ s.maj, s.min });
    if (kv) |k| return std.fmt.allocPrint(a, "{d}.{d}", .{ k.maj, k.min });
    return "2.1";
}

pub fn runKspJob(
    gpa: Allocator,
    io: Io,
    job: *const KspJob,
    opts: KspRunOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !KspResult {
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    // Collect source files first
    var src_files: std.ArrayList([]const u8) = .empty;
    var seen_src = std.StringHashMap(void).init(a);
    for (job.extra_sources) |es| {
        if (es.len == 0 or seen_src.contains(es)) continue;
        if (std.mem.endsWith(u8, es, ".kt") or std.mem.endsWith(u8, es, ".java")) {
            if (fs_util.fileExists(io, es)) {
                try seen_src.put(es, {});
                try src_files.append(a, es);
            }
        }
    }
    for (job.src_dirs) |sd| {
        if (!fs_util.dirExists(io, sd)) continue;
        const rels = try fs_util.collectFilesSorted(gpa, io, sd, null);
        defer fs_util.freeStringList(gpa, rels);
        for (rels) |rel| {
            if (std.mem.endsWith(u8, rel, ".kt") or std.mem.endsWith(u8, rel, ".java")) {
                const full = try fs_util.path.join(a, &.{ sd, rel });
                if (!seen_src.contains(full)) {
                    try seen_src.put(full, {});
                    try src_files.append(a, full);
                }
            }
        }
    }

    const job_dir = try fs_util.path.join(a, &.{ opts.scratch_dir, job.module_name });
    const classes_dir = try fs_util.path.join(a, &.{ job_dir, "classes" });
    const java_dir = try fs_util.path.join(gpa, &.{ job_dir, "java" });
    errdefer gpa.free(java_dir);
    const kotlin_dir = try fs_util.path.join(gpa, &.{ job_dir, "kotlin" });
    errdefer gpa.free(kotlin_dir);
    const res_dir = try fs_util.path.join(gpa, &.{ job_dir, "resources" });
    errdefer gpa.free(res_dir);
    const caches_dir = try fs_util.path.join(a, &.{ job_dir, "caches" });
    const out_dir = try fs_util.path.join(a, &.{ job_dir, "ksp_out" });

    for ([_][]const u8{ classes_dir, java_dir, kotlin_dir, res_dir, caches_dir, out_dir }) |d| {
        try fs_util.createDirPath(io, d);
    }

    if (src_files.items.len == 0 or (job.processor_deps.len == 0 and job.extra_processor_jars.len == 0)) {
        return .{
            .gpa = gpa,
            .success = true,
            .kotlin_out_dir = kotlin_dir,
            .java_out_dir = java_dir,
            .res_out_dir = res_dir,
            .output = try gpa.dupe(u8, ""),
        };
    }

    // Build JVM repos (must explicitly include both Google and Maven Central since android_build_type=null)
    var repos: std.ArrayList(model.RepoSpec) = .empty;
    for (opts.extra_repos) |r| try repos.append(a, r);
    try repos.append(a, model.RepoSpec.google());
    try repos.append(a, model.RepoSpec.mavenCentral());

    const active_cas: ?*cas_mod.CacheStore = if (opts.storage_mode == .ephemeral) null else opts.cas;
    const eph_dir: ?[]const u8 = if (opts.storage_mode == .ephemeral) opts.deps_scratch_dir else null;

    var res = resolver_mod.Resolver.init(gpa, io, active_cas, .{
        .offline = opts.offline,
        .local_m2_dir = opts.local_m2_dir,
        .ephemeral_dir = eph_dir,
        .android_build_type = null,
        .max_concurrency = if (opts.max_jobs > 0) opts.max_jobs else 24,
    });
    defer res.deinit();
    if (build_metrics) |m| res.setMetrics(m);

    if (!isKsp1Version(job.ksp_version)) {
        return runKsp2Job(
            gpa,
            a,
            io,
            job,
            opts,
            &res,
            repos.items,
            classes_dir,
            java_dir,
            kotlin_dir,
            res_dir,
            caches_dir,
            out_dir,
            build_metrics,
        );
    }

    // 1. Resolve Kotlin embeddable compiler + KSP1 symbol-processing plugin JARs
    const comp_deps = [_]model.ExternalDep{
        .{ .group = "org.jetbrains.kotlin", .artifact = "kotlin-compiler-embeddable", .version = job.kotlin_version },
        .{ .group = "com.google.devtools.ksp", .artifact = "symbol-processing", .version = job.ksp_version },
        .{ .group = "com.google.devtools.ksp", .artifact = "symbol-processing-api", .version = job.ksp_version },
        .{ .group = "com.google.devtools.ksp", .artifact = "symbol-processing-common-deps", .version = job.ksp_version },
    };
    var comp_res = try res.resolve(&comp_deps, repos.items);
    defer comp_res.deinit();

    var comp_jars: std.ArrayList([]const u8) = .empty;
    var ksp_plugin_jar: ?[]const u8 = null;
    var kotlin_stdlib_jar: ?[]const u8 = null;

    for (comp_res.artifacts) |art| {
        if (!std.mem.endsWith(u8, art.jar_path, ".jar")) continue;
        try comp_jars.append(a, try a.dupe(u8, art.jar_path));
        if (std.mem.eql(u8, art.coord.group, "com.google.devtools.ksp") and
            std.mem.eql(u8, art.coord.artifact, "symbol-processing"))
        {
            ksp_plugin_jar = try a.dupe(u8, art.jar_path);
        }
        if (std.mem.eql(u8, art.coord.group, "org.jetbrains.kotlin") and
            std.mem.eql(u8, art.coord.artifact, "kotlin-stdlib"))
        {
            kotlin_stdlib_jar = try a.dupe(u8, art.jar_path);
        }
    }
    const plugin_jar = ksp_plugin_jar orelse return .{
        .gpa = gpa,
        .success = false,
        .kotlin_out_dir = kotlin_dir,
        .java_out_dir = java_dir,
        .res_out_dir = res_dir,
        .output = try gpa.dupe(u8, "failed to resolve com.google.devtools.ksp:symbol-processing JAR"),
    };

    // 2. Resolve annotation processor classpath (e.g. androidx.room:room-compiler)
    var ap_deps: std.ArrayList(model.ExternalDep) = .empty;
    for (job.processor_deps) |pd| try ap_deps.append(a, pd);
    try ap_deps.append(a, .{
        .group = "com.google.devtools.ksp",
        .artifact = "symbol-processing-api",
        .version = job.ksp_version,
    });
    var ap_res = try res.resolve(ap_deps.items, repos.items);
    defer ap_res.deinit();

    var ap_jars: std.ArrayList([]const u8) = .empty;
    for (job.extra_processor_jars) |pj| try ap_jars.append(a, pj);
    for (ap_res.artifacts) |art| {
        if (std.mem.endsWith(u8, art.jar_path, ".jar")) {
            try ap_jars.append(a, try a.dupe(u8, art.jar_path));
        }
    }

    // 3. Build compile classpath (include kotlin-stdlib from KSP resolution if missing)
    var cp_entries: std.ArrayList([]const u8) = .empty;
    var has_stdlib = false;
    for (opts.compile_classpath) |entry| {
        try cp_entries.append(a, entry);
        if (std.mem.indexOf(u8, entry, "kotlin-stdlib") != null) has_stdlib = true;
    }
    if (!has_stdlib) {
        if (kotlin_stdlib_jar) |sj| try cp_entries.append(a, sj);
    }

    const argfile_path = try fs_util.path.join(a, &.{ job_dir, "ksp.args" });
    const arg_bytes = try formatKspArgfile(gpa, .{
        .job = job,
        .classes_dir = classes_dir,
        .kotlin_dir = kotlin_dir,
        .java_dir = java_dir,
        .res_dir = res_dir,
        .caches_dir = caches_dir,
        .out_dir = out_dir,
        .plugin_jar = plugin_jar,
        .ap_jars = ap_jars.items,
        .classpath_entries = cp_entries.items,
        .sources = src_files.items,
    });
    defer gpa.free(arg_bytes);
    try fs_util.writeFileAtomic(gpa, io, argfile_path, arg_bytes);

    const comp_cp = try std.mem.join(a, ":", comp_jars.items);
    const at_arg = try std.fmt.allocPrint(a, "@{s}", .{argfile_path});

    if (build_metrics) |m| m.recordProcessSpawn();
    const run_res = try std.process.run(gpa, io, .{
        .argv = &.{
            opts.java_path,
            "-Xmx1536m",
            "-cp",
            comp_cp,
            "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler",
            at_arg,
        },
        .cwd = .{ .path = job.project_base_dir },
    });
    defer {
        gpa.free(run_res.stdout);
        gpa.free(run_res.stderr);
    }

    // Use-and-throw internal KSP compiler caches & empty class dir right away
    fs_util.deleteTreeIfExists(io, caches_dir) catch {};
    fs_util.deleteTreeIfExists(io, classes_dir) catch {};

    return .{
        .gpa = gpa,
        .success = run_res.term.success(),
        .kotlin_out_dir = kotlin_dir,
        .java_out_dir = java_dir,
        .res_out_dir = res_dir,
        .output = try java_tc.joinOutput(gpa, run_res.stdout, run_res.stderr),
    };
}

fn runKsp2Job(
    gpa: Allocator,
    a: Allocator,
    io: Io,
    job: *const KspJob,
    opts: KspRunOptions,
    res: *resolver_mod.Resolver,
    repos: []const model.RepoSpec,
    classes_dir: []const u8,
    java_dir: []u8,
    kotlin_dir: []u8,
    res_dir: []u8,
    caches_dir: []const u8,
    out_dir: []const u8,
    build_metrics: ?*metrics.BuildMetrics,
) !KspResult {
    // 1. Resolve KSP2 standalone runtime JARs
    const ksp2_deps = [_]model.ExternalDep{
        .{ .group = "com.google.devtools.ksp", .artifact = "symbol-processing-aa-embeddable", .version = job.ksp_version },
        .{ .group = "com.google.devtools.ksp", .artifact = "symbol-processing-api", .version = job.ksp_version },
        .{ .group = "com.google.devtools.ksp", .artifact = "symbol-processing-common-deps", .version = job.ksp_version },
    };
    var ksp2_res = try res.resolve(&ksp2_deps, repos);
    defer ksp2_res.deinit();

    var ksp2_jars: std.ArrayList([]const u8) = .empty;
    var ksp_stdlib_jar: ?[]const u8 = null;
    for (ksp2_res.artifacts) |art| {
        if (!std.mem.endsWith(u8, art.jar_path, ".jar")) continue;
        try ksp2_jars.append(a, try a.dupe(u8, art.jar_path));
        if (std.mem.eql(u8, art.coord.artifact, "kotlin-stdlib")) {
            ksp_stdlib_jar = try a.dupe(u8, art.jar_path);
        }
    }
    if (ksp2_jars.items.len == 0) {
        return .{
            .gpa = gpa,
            .success = false,
            .kotlin_out_dir = kotlin_dir,
            .java_out_dir = java_dir,
            .res_out_dir = res_dir,
            .output = try gpa.dupe(u8, "failed to resolve com.google.devtools.ksp:symbol-processing-aa-embeddable"),
        };
    }

    // 2. Resolve annotation processor classpath (e.g. androidx.room:room-compiler)
    var ap_jars: std.ArrayList([]const u8) = .empty;
    for (job.extra_processor_jars) |pj| try ap_jars.append(a, pj);
    if (job.processor_deps.len > 0) {
        var ap_deps: std.ArrayList(model.ExternalDep) = .empty;
        for (job.processor_deps) |pd| try ap_deps.append(a, pd);
        try ap_deps.append(a, .{
            .group = "com.google.devtools.ksp",
            .artifact = "symbol-processing-api",
            .version = job.ksp_version,
        });
        var ap_res = try res.resolve(ap_deps.items, repos);
        defer ap_res.deinit();
        for (ap_res.artifacts) |art| {
            if (std.mem.endsWith(u8, art.jar_path, ".jar")) {
                try ap_jars.append(a, try a.dupe(u8, art.jar_path));
            }
        }
    }
    if (ap_jars.items.len == 0) {
        return .{
            .gpa = gpa,
            .success = false,
            .kotlin_out_dir = kotlin_dir,
            .java_out_dir = java_dir,
            .res_out_dir = res_dir,
            .output = try gpa.dupe(u8, "no processor JARs resolved for KSP2"),
        };
    }

    // 3. Collect existing source & java roots + libraries
    var src_roots: std.ArrayList([]const u8) = .empty;
    for (job.src_dirs) |sd| {
        if (fs_util.dirExists(io, sd)) try src_roots.append(a, sd);
    }
    var java_roots: std.ArrayList([]const u8) = .empty;
    for (src_roots.items) |sr| try java_roots.append(a, sr);
    for (job.extra_java_roots) |jr| {
        if (fs_util.dirExists(io, jr)) try java_roots.append(a, jr);
    }

    var lib_entries: std.ArrayList([]const u8) = .empty;
    var has_stdlib = false;
    for (opts.compile_classpath) |entry| {
        try lib_entries.append(a, entry);
        if (std.mem.indexOf(u8, entry, "kotlin-stdlib") != null) has_stdlib = true;
    }
    if (!has_stdlib) {
        if (ksp_stdlib_jar) |sj| try lib_entries.append(a, sj);
    }

    const lang_ver = try clampKsp2LanguageVersion(a, job.kotlin_version, job.ksp_version);
    const ksp2_cp = try std.mem.join(a, ":", ksp2_jars.items);
    const ap_cp = try std.mem.join(a, ":", ap_jars.items);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        opts.java_path,
        "-Xmx2048m",
        "-cp",
        ksp2_cp,
        "com.google.devtools.ksp.cmdline.KSPJvmMain",
        try std.fmt.allocPrint(a, "-module-name={s}", .{job.module_name}),
        try std.fmt.allocPrint(a, "-project-base-dir={s}", .{job.project_base_dir}),
        try std.fmt.allocPrint(a, "-output-base-dir={s}", .{out_dir}),
        try std.fmt.allocPrint(a, "-caches-dir={s}", .{caches_dir}),
        try std.fmt.allocPrint(a, "-class-output-dir={s}", .{classes_dir}),
        try std.fmt.allocPrint(a, "-kotlin-output-dir={s}", .{kotlin_dir}),
        try std.fmt.allocPrint(a, "-java-output-dir={s}", .{java_dir}),
        try std.fmt.allocPrint(a, "-resource-output-dir={s}", .{res_dir}),
        "-jvm-target=17",
        try std.fmt.allocPrint(a, "-language-version={s}", .{lang_ver}),
        try std.fmt.allocPrint(a, "-api-version={s}", .{lang_ver}),
        "-incremental=false",
    });

    if (fs_util.path.dirname(opts.java_path)) |jbin| {
        if (fs_util.path.dirname(jbin)) |jhome| {
            if (fs_util.dirExists(io, jhome)) {
                try argv.append(a, try std.fmt.allocPrint(a, "-jdk-home={s}", .{jhome}));
            }
        }
    }

    if (src_roots.items.len > 0) {
        const sr_joined = try std.mem.join(a, ":", src_roots.items);
        try argv.append(a, try std.fmt.allocPrint(a, "-source-roots={s}", .{sr_joined}));
    }
    if (java_roots.items.len > 0) {
        const jr_joined = try std.mem.join(a, ":", java_roots.items);
        try argv.append(a, try std.fmt.allocPrint(a, "-java-source-roots={s}", .{jr_joined}));
    }
    if (lib_entries.items.len > 0) {
        const lib_joined = try std.mem.join(a, ":", lib_entries.items);
        try argv.append(a, try std.fmt.allocPrint(a, "-libraries={s}", .{lib_joined}));
    }
    if (job.ap_options.len > 0) {
        var opt_parts: std.ArrayList([]const u8) = .empty;
        for (job.ap_options) |ap| {
            try opt_parts.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ ap.key, ap.val }));
        }
        const opt_joined = try std.mem.join(a, ":", opt_parts.items);
        try argv.append(a, try std.fmt.allocPrint(a, "-processor-options={s}", .{opt_joined}));
    }
    try argv.append(a, ap_cp);

    if (build_metrics) |m| m.recordProcessSpawn();
    const run_res = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = job.project_base_dir },
    });
    defer {
        gpa.free(run_res.stdout);
        gpa.free(run_res.stderr);
    }

    fs_util.deleteTreeIfExists(io, caches_dir) catch {};
    fs_util.deleteTreeIfExists(io, classes_dir) catch {};

    return .{
        .gpa = gpa,
        .success = run_res.term.success(),
        .kotlin_out_dir = kotlin_dir,
        .java_out_dir = java_dir,
        .res_out_dir = res_dir,
        .output = try java_tc.joinOutput(gpa, run_res.stdout, run_res.stderr),
    };
}

const ArgfileInputs = struct {
    job: *const KspJob,
    classes_dir: []const u8,
    kotlin_dir: []const u8,
    java_dir: []const u8,
    res_dir: []const u8,
    caches_dir: []const u8,
    out_dir: []const u8,
    plugin_jar: []const u8,
    ap_jars: []const []const u8,
    classpath_entries: []const []const u8,
    sources: []const []const u8,
};

fn formatKspArgfile(gpa: Allocator, in: ArgfileInputs) ![]u8 {
    var arg_buf: std.ArrayList(u8) = .empty;
    errdefer arg_buf.deinit(gpa);

    try java_tc.appendQuotedArg(&arg_buf, gpa, "-no-stdlib");
    try java_tc.appendQuotedArg(&arg_buf, gpa, "-no-reflect");
    if (std.mem.indexOf(u8, in.job.ksp_version, "-1.") != null) {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-language-version");
        try java_tc.appendQuotedArg(&arg_buf, gpa, "1.9");
    }
    try java_tc.appendQuotedArg(&arg_buf, gpa, "-jvm-target");
    try java_tc.appendQuotedArg(&arg_buf, gpa, "17");
    try java_tc.appendQuotedArg(&arg_buf, gpa, "-module-name");
    try java_tc.appendQuotedArg(&arg_buf, gpa, in.job.module_name);
    try java_tc.appendQuotedArg(&arg_buf, gpa, "-d");
    try java_tc.appendQuotedArg(&arg_buf, gpa, in.classes_dir);

    if (in.classpath_entries.len > 0) {
        const cp = try std.mem.join(gpa, ":", in.classpath_entries);
        defer gpa.free(cp);
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-classpath");
        try java_tc.appendQuotedArg(&arg_buf, gpa, cp);
    }

    const xplugin = try std.fmt.allocPrint(gpa, "-Xplugin={s}", .{in.plugin_jar});
    defer gpa.free(xplugin);
    try java_tc.appendQuotedArg(&arg_buf, gpa, xplugin);

    const ap_cp = try std.mem.join(gpa, ":", in.ap_jars);
    defer gpa.free(ap_cp);

    const plugin_prefix = "plugin:com.google.devtools.ksp.symbol-processing:";
    const kvs = [_][2][]const u8{
        .{ "apclasspath", ap_cp },
        .{ "projectBaseDir", in.job.project_base_dir },
        .{ "classOutputDir", in.classes_dir },
        .{ "javaOutputDir", in.java_dir },
        .{ "kotlinOutputDir", in.kotlin_dir },
        .{ "resourceOutputDir", in.res_dir },
        .{ "cachesDir", in.caches_dir },
        .{ "kspOutputDir", in.out_dir },
        .{ "withCompilation", "false" },
        .{ "incremental", "false" },
        .{ "returnOkOnError", "false" },
    };
    for (kvs) |kv| {
        const opt_val = try std.fmt.allocPrint(gpa, "{s}{s}={s}", .{ plugin_prefix, kv[0], kv[1] });
        defer gpa.free(opt_val);
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-P");
        try java_tc.appendQuotedArg(&arg_buf, gpa, opt_val);
    }

    for (in.job.ap_options) |ap| {
        const opt_val = try std.fmt.allocPrint(gpa, "{s}apoption={s}={s}", .{ plugin_prefix, ap.key, ap.val });
        defer gpa.free(opt_val);
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-P");
        try java_tc.appendQuotedArg(&arg_buf, gpa, opt_val);
    }

    for (in.sources) |sf| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, sf);
    }

    return arg_buf.toOwnedSlice(gpa);
}

test "ksp argfile formats KSP1 plugin options and language-version cleanly" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const job: KspJob = .{
        .module_name = "asyncstorage",
        .project_base_dir = "/tmp/mod",
        .kotlin_version = "2.1.20",
        .ksp_version = "2.1.20-1.0.31",
        .processor_deps = &.{},
        .ap_options = &.{.{ .key = "room.generateKotlin", .val = "true" }},
    };

    const bytes = try formatKspArgfile(gpa, .{
        .job = &job,
        .classes_dir = "/tmp/classes",
        .kotlin_dir = "/tmp/kotlin",
        .java_dir = "/tmp/java",
        .res_dir = "/tmp/res",
        .caches_dir = "/tmp/caches",
        .out_dir = "/tmp/out",
        .plugin_jar = "/tmp/sp.jar",
        .ap_jars = &.{ "/tmp/room.jar", "/tmp/api.jar" },
        .classpath_entries = &.{"/tmp/android.jar"},
        .sources = &.{"/tmp/mod/Src.kt"},
    });
    defer gpa.free(bytes);

    try testing.expect(std.mem.indexOf(u8, bytes, "-language-version") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "-Xplugin=/tmp/sp.jar") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "plugin:com.google.devtools.ksp.symbol-processing:apclasspath=/tmp/room.jar:/tmp/api.jar") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "plugin:com.google.devtools.ksp.symbol-processing:apoption=room.generateKotlin=true") != null);
    try testing.expectEqualStrings("2.1.20-1.0.31", kspVersionForKotlin("2.1.20"));
}

test "KSP2 language-version clamping and version classification" {
    const testing = std.testing;
    const gpa = testing.allocator;

    try testing.expect(isKsp1Version("2.1.20-1.0.31"));
    try testing.expect(!isKsp1Version("2.3.12"));
    try testing.expect(!isKsp1Version("2.1.21-2.0.2"));

    const v1 = try clampKsp2LanguageVersion(gpa, "2.4.20", "2.3.12");
    defer gpa.free(v1);
    try testing.expectEqualStrings("2.3", v1);

    const v2 = try clampKsp2LanguageVersion(gpa, "2.2.10", "2.3.12");
    defer gpa.free(v2);
    try testing.expectEqualStrings("2.2", v2);
}
