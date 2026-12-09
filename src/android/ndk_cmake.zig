const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const progress = @import("../progress.zig");
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const java_tc = @import("../toolchain/java.zig");
const sdk_mod = @import("sdk.zig");
const prefab_mod = @import("prefab.zig");
const apk_packager = @import("apk_packager.zig");

pub const PrefabPublishSpec = struct {
    package_name: []const u8,
    target_name: []const u8,
    include_dir: ?[]const u8 = null,
};

pub const CmakeBuildSpec = struct {
    name: []const u8,
    source_dir: []const u8,
    extra_cmake_args: []const []const u8 = &.{},
    min_sdk: u32 = 24,
    build_type: []const u8 = "Debug",
    stl: []const u8 = "c++_shared",
    prefab_publish: ?PrefabPublishSpec = null,
    depends_on: []const []const u8 = &.{},
};

pub const NdkCmakeOptions = struct {
    sdk: *const sdk_mod.AndroidSdk,
    prefab: *const prefab_mod.PrefabGenerateResult,
    specs: []const CmakeBuildSpec,
    abis: []const []const u8,
    scratch_dir: []const u8,
    symbols_out_dir: ?[]const u8 = null,
    /// Keep a copy of each built library before it is stripped, as `<abi>/<name>.so`, for Crashlytics symbol upload.
    unstripped_dir: ?[]const u8 = null,
    max_jobs: usize = 0,
};

pub const NdkCmakeResult = struct {
    gpa: Allocator,
    success: bool,
    native_libs: []apk_packager.NativeLibInput = &.{},
    stripped_dir: []u8 = &.{},
    error_output: ?[]u8 = null,

    pub fn deinit(self: *NdkCmakeResult) void {
        for (self.native_libs) |nl| {
            self.gpa.free(nl.archive_path);
            self.gpa.free(nl.file_path);
        }
        if (self.native_libs.len > 0) self.gpa.free(self.native_libs);
        if (self.stripped_dir.len > 0) self.gpa.free(self.stripped_dir);
        if (self.error_output) |e| self.gpa.free(e);
    }
};

const JobItem = struct {
    spec_idx: usize,
    abi: []const u8,
    err_output: ?[]u8 = null,
    failed: bool = false,
};

pub fn buildNativeLibraries(
    gpa: Allocator,
    io: Io,
    opts: NdkCmakeOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !NdkCmakeResult {
    if (opts.specs.len == 0 or opts.abis.len == 0) {
        return .{ .gpa = gpa, .success = true };
    }

    const cmake_path = opts.sdk.cmake_path orelse return .{
        .gpa = gpa,
        .success = false,
        .error_output = try gpa.dupe(u8, "Android SDK cmake binary not found (install SDK CMake component)"),
    };
    const ninja_path = opts.sdk.ninja_path orelse return .{
        .gpa = gpa,
        .success = false,
        .error_output = try gpa.dupe(u8, "Android SDK ninja binary not found"),
    };
    const ndk_dir = opts.sdk.ndk_dir orelse return .{
        .gpa = gpa,
        .success = false,
        .error_output = try gpa.dupe(u8, "Android NDK not found in SDK"),
    };
    const toolchain_file = try fs_util.path.join(gpa, &.{ ndk_dir, "build", "cmake", "android.toolchain.cmake" });
    defer gpa.free(toolchain_file);

    const stripped_root = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "stripped" });
    errdefer gpa.free(stripped_root);
    try fs_util.createDirPath(io, stripped_root);

    for (opts.abis) |abi| {
        const abi_strip_dir = try fs_util.path.join(gpa, &.{ stripped_root, abi });
        defer gpa.free(abi_strip_dir);
        try fs_util.createDirPath(io, abi_strip_dir);
    }

    const host_cores = std.Thread.getCpuCount() catch 4;
    const total_cores = if (opts.max_jobs > 0) opts.max_jobs else host_cores;

    // Partition CMake specs into topological dependency waves so local prefabPublishing
    // modules (e.g. NitroModules -> NitroImage -> VisionCamera) build and publish their
    // `<pkg>Config.cmake` files before downstream specs run CMake configure.
    const completed = try gpa.alloc(bool, opts.specs.len);
    defer gpa.free(completed);
    @memset(completed, false);
    var completed_count: usize = 0;

    var wave_specs: std.ArrayList(usize) = .empty;
    defer wave_specs.deinit(gpa);

    while (completed_count < opts.specs.len) {
        wave_specs.clearRetainingCapacity();
        for (opts.specs, 0..) |spec, si| {
            if (completed[si]) continue;
            var ready = true;
            for (spec.depends_on) |dep_name| {
                for (opts.specs, 0..) |other, oi| {
                    if (oi != si and std.mem.eql(u8, other.name, dep_name) and !completed[oi]) {
                        ready = false;
                        break;
                    }
                }
                if (!ready) break;
            }
            if (ready) try wave_specs.append(gpa, si);
        }
        // Cycle guard: if no spec became ready, run all remaining specs in one wave.
        if (wave_specs.items.len == 0) {
            for (0..opts.specs.len) |si| {
                if (!completed[si]) try wave_specs.append(gpa, si);
            }
        }

        const wave_jobs_len = wave_specs.items.len * opts.abis.len;
        const jobs = try gpa.alloc(JobItem, wave_jobs_len);
        defer {
            for (jobs) |j| {
                if (j.err_output) |eo| gpa.free(eo);
            }
            gpa.free(jobs);
        }

        var ji: usize = 0;
        for (opts.abis) |abi| {
            for (wave_specs.items) |si| {
                jobs[ji] = .{
                    .spec_idx = si,
                    .abi = abi,
                };
                ji += 1;
            }
        }

        // Limit concurrent cmake/ninja workers to 2 so each worker gets multiple cores
        // while keeping peak C++ compiler RAM and peak temporary .cxx disk bounded.
        const workers = @min(@as(usize, 2), @min(total_cores, wave_jobs_len));
        const ninja_jobs_per_worker = @max(@as(usize, 1), total_cores / workers);
        var next_idx = std.atomic.Value(usize).init(0);

        const Ctx = struct {
            gpa: Allocator,
            io: Io,
            opts: *const NdkCmakeOptions,
            cmake_path: []const u8,
            ninja_path: []const u8,
            ndk_dir: []const u8,
            toolchain_file: []const u8,
            stripped_root: []const u8,
            ninja_jobs: usize,
            build_metrics: ?*metrics.BuildMetrics,
            jobs: []JobItem,
            next_idx: *std.atomic.Value(usize),

            fn run(ctx: *@This()) void {
                while (true) {
                    const idx = ctx.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= ctx.jobs.len) break;
                    var job = &ctx.jobs[idx];
                    executeCmakeJob(
                        ctx.gpa,
                        ctx.io,
                        ctx.opts,
                        ctx.cmake_path,
                        ctx.ninja_path,
                        ctx.ndk_dir,
                        ctx.toolchain_file,
                        ctx.stripped_root,
                        ctx.ninja_jobs,
                        ctx.build_metrics,
                        job,
                    ) catch |err| {
                        job.failed = true;
                        if (job.err_output == null) {
                            job.err_output = std.fmt.allocPrint(ctx.gpa, "CMake job ({s}/{s}) error: {s}", .{
                                ctx.opts.specs[job.spec_idx].name, job.abi, @errorName(err),
                            }) catch null;
                        }
                    };
                }
            }
        };

        var ctx: Ctx = .{
            .gpa = gpa,
            .io = io,
            .opts = &opts,
            .cmake_path = cmake_path,
            .ninja_path = ninja_path,
            .ndk_dir = ndk_dir,
            .toolchain_file = toolchain_file,
            .stripped_root = stripped_root,
            .ninja_jobs = ninja_jobs_per_worker,
            .build_metrics = build_metrics,
            .jobs = jobs,
            .next_idx = &next_idx,
        };

        if (workers <= 1) {
            ctx.run();
        } else {
            const threads = try gpa.alloc(std.Thread, workers);
            defer gpa.free(threads);
            var spawned: usize = 0;
            errdefer for (threads[0..spawned]) |t| t.join();
            while (spawned < workers) : (spawned += 1) {
                threads[spawned] = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
            }
            for (threads[0..spawned]) |t| t.join();
        }

        for (jobs) |*j| {
            if (j.failed) {
                const msg = if (j.err_output) |eo| blk: {
                    j.err_output = null;
                    break :blk eo;
                } else try std.fmt.allocPrint(gpa, "CMake/Ninja build failed for {s} ({s})", .{
                    opts.specs[j.spec_idx].name, j.abi,
                });
                gpa.free(stripped_root);
                return .{
                    .gpa = gpa,
                    .success = false,
                    .error_output = msg,
                };
            }
        }

        for (wave_specs.items) |si| {
            completed[si] = true;
            completed_count += 1;
        }
    }

    // Stage NDK libc++_shared.so for each requested ABI only when at least one spec uses c++_shared.
    var needs_libcxx_shared = false;
    for (opts.specs) |spec| {
        if (std.mem.eql(u8, spec.stl, "c++_shared")) {
            needs_libcxx_shared = true;
            break;
        }
    }
    if (needs_libcxx_shared) {
        for (opts.abis) |abi| {
            if (findNdkLibcxxShared(gpa, io, ndk_dir, abi)) |libcxx_src| {
                defer gpa.free(libcxx_src);
                const libcxx_dst = try fs_util.path.join(gpa, &.{ stripped_root, abi, "libc++_shared.so" });
                defer gpa.free(libcxx_dst);
                if (!fs_util.fileExists(io, libcxx_dst)) {
                    if (opts.sdk.llvm_strip_path) |strip_bin| {
                        stripSharedLibOrCopy(gpa, io, strip_bin, libcxx_src, libcxx_dst, build_metrics) catch {
                            try fs_util.copyFileCreatingParents(io, libcxx_src, libcxx_dst);
                        };
                    } else {
                        try fs_util.copyFileCreatingParents(io, libcxx_src, libcxx_dst);
                    }
                }
            }
        }
    }

    // Collect stripped .so entries deterministically
    const rels = try fs_util.collectFilesSorted(gpa, io, stripped_root, ".so");
    defer fs_util.freeStringList(gpa, rels);

    var out_libs: std.ArrayList(apk_packager.NativeLibInput) = .empty;
    errdefer {
        for (out_libs.items) |nl| {
            gpa.free(nl.archive_path);
            gpa.free(nl.file_path);
        }
        out_libs.deinit(gpa);
    }

    for (rels) |rel| {
        const arc = try std.fmt.allocPrint(gpa, "lib/{s}", .{rel});
        errdefer gpa.free(arc);
        const full = try fs_util.path.join(gpa, &.{ stripped_root, rel });
        errdefer gpa.free(full);
        try out_libs.append(gpa, .{
            .archive_path = arc,
            .file_path = full,
        });
    }

    // Remove intermediate cmake build / unstripped obj dirs if anything remains
    const cxx_root = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "cxx" });
    defer gpa.free(cxx_root);
    const obj_root = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "obj" });
    defer gpa.free(obj_root);
    fs_util.deleteTreeIfExists(io, cxx_root) catch {};
    fs_util.deleteTreeIfExists(io, obj_root) catch {};

    return .{
        .gpa = gpa,
        .success = true,
        .native_libs = try out_libs.toOwnedSlice(gpa),
        .stripped_dir = stripped_root,
    };
}

fn executeCmakeJob(
    gpa: Allocator,
    io: Io,
    opts: *const NdkCmakeOptions,
    cmake_path: []const u8,
    ninja_path: []const u8,
    ndk_dir: []const u8,
    toolchain_file: []const u8,
    stripped_root: []const u8,
    ninja_jobs: usize,
    build_metrics: ?*metrics.BuildMetrics,
    job: *JobItem,
) !void {
    const spec = opts.specs[job.spec_idx];
    const job_tag = try std.fmt.allocPrint(gpa, "{d}_{s}", .{ job.spec_idx, job.abi });
    defer gpa.free(job_tag);

    const cxx_build_dir = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "cxx", job_tag });
    defer {
        fs_util.deleteTreeIfExists(io, cxx_build_dir) catch {};
        gpa.free(cxx_build_dir);
    }
    const obj_out_dir = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "obj", job_tag });
    defer {
        fs_util.deleteTreeIfExists(io, obj_out_dir) catch {};
        gpa.free(obj_out_dir);
    }

    try fs_util.createDirPath(io, cxx_build_dir);
    try fs_util.createDirPath(io, obj_out_dir);

    const find_root = try opts.prefab.abiFindRootAlloc(gpa, job.abi);
    defer gpa.free(find_root);

    const arg_h = try std.fmt.allocPrint(gpa, "-H{s}", .{spec.source_dir});
    defer gpa.free(arg_h);
    const arg_b = try std.fmt.allocPrint(gpa, "-B{s}", .{cxx_build_dir});
    defer gpa.free(arg_b);
    const arg_sysver = try std.fmt.allocPrint(gpa, "-DCMAKE_SYSTEM_VERSION={d}", .{spec.min_sdk});
    defer gpa.free(arg_sysver);
    const arg_plat = try std.fmt.allocPrint(gpa, "-DANDROID_PLATFORM=android-{d}", .{spec.min_sdk});
    defer gpa.free(arg_plat);
    const arg_abi = try std.fmt.allocPrint(gpa, "-DANDROID_ABI={s}", .{job.abi});
    defer gpa.free(arg_abi);
    const arg_cabi = try std.fmt.allocPrint(gpa, "-DCMAKE_ANDROID_ARCH_ABI={s}", .{job.abi});
    defer gpa.free(arg_cabi);
    const arg_ndk = try std.fmt.allocPrint(gpa, "-DANDROID_NDK={s}", .{ndk_dir});
    defer gpa.free(arg_ndk);
    const arg_cndk = try std.fmt.allocPrint(gpa, "-DCMAKE_ANDROID_NDK={s}", .{ndk_dir});
    defer gpa.free(arg_cndk);
    const arg_tc = try std.fmt.allocPrint(gpa, "-DCMAKE_TOOLCHAIN_FILE={s}", .{toolchain_file});
    defer gpa.free(arg_tc);
    const arg_make = try std.fmt.allocPrint(gpa, "-DCMAKE_MAKE_PROGRAM={s}", .{ninja_path});
    defer gpa.free(arg_make);
    const arg_libout = try std.fmt.allocPrint(gpa, "-DCMAKE_LIBRARY_OUTPUT_DIRECTORY={s}", .{obj_out_dir});
    defer gpa.free(arg_libout);
    const arg_runout = try std.fmt.allocPrint(gpa, "-DCMAKE_RUNTIME_OUTPUT_DIRECTORY={s}", .{obj_out_dir});
    defer gpa.free(arg_runout);
    const arg_btype = try std.fmt.allocPrint(gpa, "-DCMAKE_BUILD_TYPE={s}", .{spec.build_type});
    defer gpa.free(arg_btype);
    const arg_findroot = try std.fmt.allocPrint(gpa, "-DCMAKE_FIND_ROOT_PATH={s}", .{find_root});
    defer gpa.free(arg_findroot);
    const arg_stl = try std.fmt.allocPrint(gpa, "-DANDROID_STL={s}", .{spec.stl});
    defer gpa.free(arg_stl);

    var cfg_argv: std.ArrayList([]const u8) = .empty;
    defer cfg_argv.deinit(gpa);
    try cfg_argv.appendSlice(gpa, &.{
        cmake_path,
        arg_h,
        arg_b,
        "-DCMAKE_SYSTEM_NAME=Android",
        arg_sysver,
        arg_plat,
        arg_abi,
        arg_cabi,
        arg_ndk,
        arg_cndk,
        arg_tc,
        arg_make,
        arg_libout,
        arg_runout,
        arg_btype,
        arg_findroot,
        "-GNinja",
        arg_stl,
        "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON",
    });
    for (spec.extra_cmake_args) |ea| {
        try cfg_argv.append(gpa, ea);
    }

    progress.detail("configuring {s} {s}", .{ spec.name, job.abi });
    if (build_metrics) |m| m.recordProcessSpawn();
    const cfg_res = try std.process.run(gpa, io, .{
        .argv = cfg_argv.items,
    });
    defer {
        gpa.free(cfg_res.stdout);
        gpa.free(cfg_res.stderr);
    }
    if (!cfg_res.term.success()) {
        const joined = try java_tc.joinOutput(gpa, cfg_res.stdout, cfg_res.stderr);
        defer gpa.free(joined);
        job.failed = true;
        job.err_output = try std.fmt.allocPrint(gpa, "CMake configure failed for {s} ({s}):\n{s}", .{
            spec.name, job.abi, joined,
        });
        return;
    }

    const j_str = try std.fmt.allocPrint(gpa, "{d}", .{ninja_jobs});
    defer gpa.free(j_str);
    if (build_metrics) |m| m.recordProcessSpawn();
    const label = try std.fmt.allocPrint(gpa, "{s} {s}", .{ spec.name, job.abi });
    defer gpa.free(label);
    const build_res = try progress.runCounting(gpa, io, &.{ ninja_path, "-C", cxx_build_dir, "-j", j_str }, label);
    defer {
        gpa.free(build_res.stdout);
        gpa.free(build_res.stderr);
    }
    if (!build_res.term.success()) {
        const joined = try java_tc.joinOutput(gpa, build_res.stdout, build_res.stderr);
        defer gpa.free(joined);
        job.failed = true;
        job.err_output = try std.fmt.allocPrint(gpa, "Ninja build failed for {s} ({s}):\n{s}", .{
            spec.name, job.abi, joined,
        });
        return;
    }

    // Collect and strip built .so outputs immediately before defer deletes cxx_build_dir + obj_out_dir
    const built_sos = try fs_util.collectFilesSorted(gpa, io, obj_out_dir, ".so");
    defer fs_util.freeStringList(gpa, built_sos);

    for (built_sos) |rel| {
        const src_so = try fs_util.path.join(gpa, &.{ obj_out_dir, rel });
        defer gpa.free(src_so);
        const so_base = fs_util.path.basename(rel);
        const dst_so = try fs_util.path.join(gpa, &.{ stripped_root, job.abi, so_base });
        defer gpa.free(dst_so);

        if (opts.unstripped_dir) |keep| {
            const kept = try fs_util.path.join(gpa, &.{ keep, job.abi, so_base });
            defer gpa.free(kept);
            try fs_util.copyFileCreatingParents(io, src_so, kept);
        }
        if (opts.sdk.llvm_strip_path) |strip_bin| {
            try stripSharedLibOrCopy(gpa, io, strip_bin, src_so, dst_so, build_metrics);
        } else {
            try fs_util.copyFileCreatingParents(io, src_so, dst_so);
        }
    }

    // Publish local Prefab Config.cmake if this CMake module enables `prefabPublishing true`
    if (spec.prefab_publish) |pub_spec| {
        const expected_so_name = try std.fmt.allocPrint(gpa, "lib{s}.so", .{pub_spec.target_name});
        defer gpa.free(expected_so_name);
        var published_so: ?[]u8 = null;
        defer if (published_so) |p| gpa.free(p);

        for (built_sos) |rel| {
            const so_base = fs_util.path.basename(rel);
            if (std.mem.eql(u8, so_base, expected_so_name)) {
                published_so = try fs_util.path.join(gpa, &.{ stripped_root, job.abi, so_base });
                break;
            }
        }
        if (published_so == null and built_sos.len > 0) {
            const so_base = fs_util.path.basename(built_sos[0]);
            published_so = try fs_util.path.join(gpa, &.{ stripped_root, job.abi, so_base });
        }
        if (published_so) |lib_p| {
            try prefab_mod.publishLocalPrefabModule(
                gpa,
                io,
                opts.prefab.prefab_root,
                job.abi,
                pub_spec.package_name,
                pub_spec.target_name,
                lib_p,
                pub_spec.include_dir,
            );
        }
    }

    // Export CMake-generated private debug symbol files (e.g. private-symbols/libfoo.so.dbg) if requested.
    if (opts.symbols_out_dir) |sym_root| {
        const priv_dir = try fs_util.path.join(gpa, &.{ cxx_build_dir, "private-symbols" });
        defer gpa.free(priv_dir);
        if (fs_util.dirExists(io, priv_dir)) {
            const sym_files = try fs_util.collectFilesSorted(gpa, io, priv_dir, null);
            defer fs_util.freeStringList(gpa, sym_files);
            for (sym_files) |rel| {
                const src_sym = try fs_util.path.join(gpa, &.{ priv_dir, rel });
                defer gpa.free(src_sym);
                const dst_sym = try fs_util.path.join(gpa, &.{ sym_root, job.abi, rel });
                defer gpa.free(dst_sym);
                try fs_util.copyFileCreatingParents(io, src_sym, dst_sym);
            }
        }
    }

    // Collect prebuilt IMPORTED SHARED .so dependencies linked in build.ninja (outside NDK, prefab, and obj_out_dir).
    const ninja_build_path = try fs_util.path.join(gpa, &.{ cxx_build_dir, "build.ninja" });
    defer gpa.free(ninja_build_path);
    if (fs_util.fileExists(io, ninja_build_path)) {
        const ninja_text = try fs_util.readFileAlloc(gpa, io, ninja_build_path, 8 * 1024 * 1024);
        defer gpa.free(ninja_text);

        const linked_sos = try extractNinjaLinkedSharedLibs(gpa, ninja_text);
        defer fs_util.freeStringList(gpa, linked_sos);

        for (linked_sos) |src_so| {
            if (!fs_util.fileExists(io, src_so)) continue;
            if (isPathWithin(src_so, ndk_dir) or
                isPathWithin(src_so, opts.prefab.prefab_root) or
                isPathWithin(src_so, obj_out_dir)) continue;

            const so_base = fs_util.path.basename(src_so);
            const dst_so = try fs_util.path.join(gpa, &.{ stripped_root, job.abi, so_base });
            defer gpa.free(dst_so);
            if (fs_util.fileExists(io, dst_so)) continue;

            if (opts.sdk.llvm_strip_path) |strip_bin| {
                try stripSharedLibOrCopy(gpa, io, strip_bin, src_so, dst_so, build_metrics);
            } else {
                try fs_util.copyFileCreatingParents(io, src_so, dst_so);
            }
        }
    }
}

fn isPathWithin(candidate: []const u8, root: []const u8) bool {
    const trimmed_root = std.mem.trimEnd(u8, root, "/");
    if (trimmed_root.len == 0) return false;
    if (!std.mem.startsWith(u8, candidate, trimmed_root)) return false;
    return candidate.len == trimmed_root.len or candidate[trimmed_root.len] == '/';
}

/// Parses `LINK_LIBRARIES = ...` entries (including `$` line continuations) from Ninja build files
/// and returns unique absolute `.so` file paths referenced by CMake targets.
pub fn extractNinjaLinkedSharedLibs(gpa: Allocator, ninja_text: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| gpa.free(item);
        out.deinit(gpa);
    }

    var in_link_libs = false;
    var lines = std.mem.splitScalar(u8, ninja_text, '\n');
    while (lines.next()) |raw_line| {
        const line_no_cr = std.mem.trimEnd(u8, raw_line, "\r");
        var payload: []const u8 = undefined;
        if (!in_link_libs) {
            const left = std.mem.trimStart(u8, line_no_cr, " \t");
            if (!std.mem.startsWith(u8, left, "LINK_LIBRARIES")) continue;
            const after_kw = std.mem.trimStart(u8, left["LINK_LIBRARIES".len..], " \t");
            if (!std.mem.startsWith(u8, after_kw, "=")) continue;
            payload = after_kw[1..];
        } else {
            payload = line_no_cr;
        }

        const right = std.mem.trimEnd(u8, payload, " \t");
        if (std.mem.endsWith(u8, right, "$")) {
            in_link_libs = true;
            payload = right[0 .. right.len - 1];
        } else {
            in_link_libs = false;
        }

        var toks = std.mem.tokenizeAny(u8, payload, " \t");
        while (toks.next()) |raw_tok| {
            var tok = raw_tok;
            if (tok.len >= 2 and tok[0] == '"' and tok[tok.len - 1] == '"') {
                tok = tok[1 .. tok.len - 1];
            }
            if (tok.len > 3 and std.mem.startsWith(u8, tok, "/") and std.mem.endsWith(u8, tok, ".so")) {
                var dup = false;
                for (out.items) |existing| {
                    if (std.mem.eql(u8, existing, tok)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    try out.append(gpa, try gpa.dupe(u8, tok));
                }
            }
        }
    }

    return try out.toOwnedSlice(gpa);
}

pub const StripTarget = struct {
    archive_path: []const u8,
    src_path: []const u8,
    in_place: bool, // true ONLY for ephemeral scratch paths (e.g. <scratch>/aars/...)
};

/// Strips all unneeded symbols (`llvm-strip --strip-unneeded`) from a `.so`, falling
/// back to copying `src_path` to `dst_path` if stripping fails on an unusual binary.
pub fn stripSharedLibOrCopy(
    gpa: Allocator,
    io: Io,
    strip_bin: []const u8,
    src_path: []const u8,
    dst_path: []const u8,
    build_metrics: ?*metrics.BuildMetrics,
) !void {
    if (fs_util.path.dirname(dst_path)) |parent| {
        try fs_util.createDirPath(io, parent);
    }
    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ strip_bin, "--strip-unneeded", "-o", dst_path, src_path },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    if (!res.term.success()) {
        fs_util.deleteFileIfExists(io, dst_path) catch {};
        try fs_util.copyFileCreatingParents(io, src_path, dst_path);
    }
}

fn stripInPlaceOrKeep(
    gpa: Allocator,
    io: Io,
    strip_bin: []const u8,
    src_path: []const u8,
    build_metrics: ?*metrics.BuildMetrics,
) !void {
    const tmp_path = try std.fmt.allocPrint(gpa, "{s}.strip.tmp", .{src_path});
    defer gpa.free(tmp_path);

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ strip_bin, "--strip-unneeded", "-o", tmp_path, src_path },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    if (res.term.success() and fs_util.fileExists(io, tmp_path)) {
        Io.Dir.rename(Io.Dir.cwd(), tmp_path, Io.Dir.cwd(), src_path, io) catch {
            fs_util.deleteFileIfExists(io, tmp_path) catch {};
        };
    } else {
        fs_util.deleteFileIfExists(io, tmp_path) catch {};
    }
}

/// Strips native `.so` libraries in parallel across worker threads.
/// Returns `gpa`-owned paths in `targets` order (free with `fs_util.freeStringList`).
pub fn stripNativeLibsParallel(
    gpa: Allocator,
    io: Io,
    strip_bin: []const u8,
    targets: []const StripTarget,
    out_root: []const u8,
    max_jobs: usize,
    build_metrics: ?*metrics.BuildMetrics,
) ![][]u8 {
    const out_paths = try gpa.alloc([]u8, targets.len);
    const errors = try gpa.alloc(?anyerror, targets.len);
    @memset(out_paths, &.{});
    @memset(errors, null);
    defer gpa.free(errors);

    var succeed = false;
    defer if (!succeed) {
        for (out_paths) |p| if (p.len > 0) gpa.free(p);
        gpa.free(out_paths);
    };

    if (targets.len > 0) {
        try fs_util.createDirPath(io, out_root);
        var next_idx = std.atomic.Value(usize).init(0);
        const Ctx = struct {
            gpa: Allocator,
            io: Io,
            strip_bin: []const u8,
            targets: []const StripTarget,
            out_root: []const u8,
            out_paths: [][]u8,
            errors: []?anyerror,
            next_idx: *std.atomic.Value(usize),
            build_metrics: ?*metrics.BuildMetrics,

            fn run(ctx: *@This()) void {
                while (true) {
                    const idx = ctx.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= ctx.targets.len) break;
                    const t = ctx.targets[idx];
                    if (t.in_place) {
                        stripInPlaceOrKeep(ctx.gpa, ctx.io, ctx.strip_bin, t.src_path, ctx.build_metrics) catch |err| {
                            ctx.errors[idx] = err;
                            continue;
                        };
                        ctx.out_paths[idx] = ctx.gpa.dupe(u8, t.src_path) catch |err| {
                            ctx.errors[idx] = err;
                            continue;
                        };
                    } else {
                        const dst = fs_util.path.join(ctx.gpa, &.{ ctx.out_root, t.archive_path }) catch |err| {
                            ctx.errors[idx] = err;
                            continue;
                        };
                        stripSharedLibOrCopy(ctx.gpa, ctx.io, ctx.strip_bin, t.src_path, dst, ctx.build_metrics) catch |err| {
                            ctx.gpa.free(dst);
                            ctx.errors[idx] = err;
                            continue;
                        };
                        ctx.out_paths[idx] = dst;
                    }
                }
            }
        };

        var ctx: Ctx = .{
            .gpa = gpa,
            .io = io,
            .strip_bin = strip_bin,
            .targets = targets,
            .out_root = out_root,
            .out_paths = out_paths,
            .errors = errors,
            .next_idx = &next_idx,
            .build_metrics = build_metrics,
        };

        const cpu = std.Thread.getCpuCount() catch 4;
        const workers = @min(if (max_jobs > 0) max_jobs else cpu, targets.len);
        if (workers <= 1) {
            ctx.run();
        } else {
            const threads = try gpa.alloc(std.Thread, workers);
            defer gpa.free(threads);
            var spawned: usize = 0;
            errdefer for (threads[0..spawned]) |th| th.join();
            while (spawned < workers) : (spawned += 1) {
                threads[spawned] = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
            }
            for (threads[0..spawned]) |th| th.join();
        }

        for (errors) |e_opt| {
            if (e_opt) |err| return err;
        }
    }

    succeed = true;
    return out_paths;
}

fn findNdkLibcxxShared(gpa: Allocator, io: Io, ndk_dir: []const u8, abi: []const u8) ?[]u8 {
    const triple = prefab_mod.abiToTriple(abi) orelse return null;
    const prebuilt_tags: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "darwin-arm64", "darwin-x86_64" },
        .linux => &.{"linux-x86_64"},
        else => &.{"linux-x86_64"},
    };
    for (prebuilt_tags) |tag| {
        const p = fs_util.path.join(gpa, &.{
            ndk_dir, "toolchains", "llvm", "prebuilt", tag, "sysroot", "usr", "lib", triple, "libc++_shared.so",
        }) catch return null;
        if (fs_util.fileExists(io, p)) return p;
        gpa.free(p);
    }
    return null;
}

test "abiToTriple maps standard Android ABIs for NDK sysroot" {
    const testing = std.testing;
    try testing.expectEqualStrings("aarch64-linux-android", prefab_mod.abiToTriple("arm64-v8a").?);
    try testing.expectEqualStrings("arm-linux-androideabi", prefab_mod.abiToTriple("armeabi-v7a").?);
    try testing.expectEqualStrings("i686-linux-android", prefab_mod.abiToTriple("x86").?);
    try testing.expectEqualStrings("x86_64-linux-android", prefab_mod.abiToTriple("x86_64").?);
}

test "stripSharedLibOrCopy preserves source and falls back safely on non-ELF data" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const src = try fs_util.path.join(gpa, &.{ base, "in", "libbad.so" });
    defer gpa.free(src);
    const dst = try fs_util.path.join(gpa, &.{ base, "out", "lib", "arm64-v8a", "libbad.so" });
    defer gpa.free(dst);
    try fs_util.writeFileAtomic(gpa, io, src, "NOT_AN_ELF_BINARY_PAYLOAD");

    // Non-existent strip binary / failing strip falls back cleanly to copying src -> dst without mutating src.
    stripSharedLibOrCopy(gpa, io, "/usr/bin/false", src, dst, null) catch |err| return err;
    const got = try fs_util.readFileAlloc(gpa, io, dst, 1024);
    defer gpa.free(got);
    try testing.expectEqualStrings("NOT_AN_ELF_BINARY_PAYLOAD", got);
    const src_after = try fs_util.readFileAlloc(gpa, io, src, 1024);
    defer gpa.free(src_after);
    try testing.expectEqualStrings("NOT_AN_ELF_BINARY_PAYLOAD", src_after);
}

test "extractNinjaLinkedSharedLibs extracts unique absolute .so tokens across continuations" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const sample =
        \\build lib/libchelys.so: CXX_SHARED_LIBRARY_LINKER__chelys_Release
        \\  LINK_LIBRARIES = /opt/ffmpeg/arm64-v8a/lib/libavcodec.so $
        \\    "/opt/ffmpeg/arm64-v8a/lib/libavformat.so" -llog -lm $
        \\    /opt/ndk/sysroot/lib/liblog.so /opt/ffmpeg/arm64-v8a/lib/libavcodec.so
        \\  POST_BUILD = :
        \\
    ;

    const libs = try extractNinjaLinkedSharedLibs(gpa, sample);
    defer fs_util.freeStringList(gpa, libs);

    try testing.expectEqual(@as(usize, 3), libs.len);
    try testing.expectEqualStrings("/opt/ffmpeg/arm64-v8a/lib/libavcodec.so", libs[0]);
    try testing.expectEqualStrings("/opt/ffmpeg/arm64-v8a/lib/libavformat.so", libs[1]);
    try testing.expectEqualStrings("/opt/ndk/sysroot/lib/liblog.so", libs[2]);
    try testing.expect(isPathWithin(libs[2], "/opt/ndk/sysroot"));
    try testing.expect(!isPathWithin(libs[0], "/opt/ndk/sysroot"));
}
