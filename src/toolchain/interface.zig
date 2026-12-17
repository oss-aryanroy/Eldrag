const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const resolver_mod = @import("../deps/resolver.zig");

/// Clean JVM-isolation boundary: Java toolchain descriptor.
pub const JavaToolchain = struct {
    javac_path: []const u8,
    java_path: []const u8,
    version: []const u8,
    major: u16 = 0,
};

pub fn parseJavaMajor(version_line: []const u8) ?u16 {
    var i: usize = 0;
    while (i < version_line.len) : (i += 1) {
        if (!std.ascii.isDigit(version_line[i])) continue;
        var j = i;
        while (j < version_line.len and std.ascii.isDigit(version_line[j])) : (j += 1) {}
        const first = std.fmt.parseInt(u16, version_line[i..j], 10) catch return null;
        if (first == 1 and j + 1 < version_line.len and version_line[j] == '.' and std.ascii.isDigit(version_line[j + 1])) {
            var k = j + 1;
            while (k < version_line.len and std.ascii.isDigit(version_line[k])) : (k += 1) {}
            return std.fmt.parseInt(u16, version_line[j + 1 .. k], 10) catch null;
        }
        if (first >= 6 and first <= 99) return first;
        i = j;
    }
    return null;
}

pub const KotlinMode = enum {
    none,
    cli_kotlinc,
    maven_embeddable,
};

/// Clean JVM-isolation boundary: Kotlin compiler descriptor.
pub const KotlinToolchain = struct {
    mode: KotlinMode = .none,
    kotlinc_path: ?[]const u8 = null,
    stdlib_jar: ?[]const u8 = null,
    stdlib_sha256: ?[64]u8 = null,
    compiler_cp: []const []const u8 = &.{},
    version: []const u8 = "none",
};

pub const DiscoverOptions = struct {
    kotlinc_override: ?[]const u8 = null,
    kotlin_version: []const u8 = "2.1.20",
    offline: bool = false,
    ephemeral_dir: ?[]const u8 = null,
    require_exact_version: bool = false,
    /// Use the Maven `kotlin-compiler-embeddable` even if a local `kotlinc` would do.
    embeddable_only: bool = false,
};

/// Owns discovered native/JVM toolchains behind an explicit isolation interface.
pub const ToolchainRegistry = struct {
    gpa: Allocator,
    io: Io,
    arena: *std.heap.ArenaAllocator,
    java: JavaToolchain,
    java_by_major: std.AutoHashMap(u16, JavaToolchain),
    scanned_jdks: bool = false,
    kotlin: KotlinToolchain = .{},
    env_map: ?*const std.process.Environ.Map,
    build_metrics: ?*metrics.BuildMetrics = null,

    pub fn discoverJava(
        gpa: Allocator,
        io: Io,
        env_map: ?*const std.process.Environ.Map,
        build_metrics: ?*metrics.BuildMetrics,
        cas: ?*cas_mod.CacheStore,
    ) !ToolchainRegistry {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const javac_path = try findTool(a, io, env_map, "JAVA_HOME", "javac") orelse return error.JavacNotFound;
        const java_path = try findTool(a, io, env_map, "JAVA_HOME", "java") orelse return error.JavaNotFound;
        const java_ver = try probeJavacVersionCached(a, gpa, io, javac_path, env_map, build_metrics, cas);
        const major = parseJavaMajor(java_ver) orelse 0;
        const primary: JavaToolchain = .{
            .javac_path = javac_path,
            .java_path = java_path,
            .version = java_ver,
            .major = major,
        };
        var by_major = std.AutoHashMap(u16, JavaToolchain).init(gpa);
        errdefer by_major.deinit();
        if (major > 0) try by_major.put(major, primary);

        return .{
            .gpa = gpa,
            .io = io,
            .arena = arena,
            .java = primary,
            .java_by_major = by_major,
            .env_map = env_map,
            .build_metrics = build_metrics,
        };
    }

    pub fn javaForVersion(
        self: *ToolchainRegistry,
        required_major: ?u16,
        cas: ?*cas_mod.CacheStore,
    ) !*const JavaToolchain {
        const req = required_major orelse return &self.java;
        if (req == 0 or req == self.java.major) return &self.java;
        if (self.java_by_major.getPtr(req)) |tc| return tc;

        if (!self.scanned_jdks) {
            self.scanned_jdks = true;
            try self.scanInstalledJdks(req, cas);
            if (self.java_by_major.getPtr(req)) |tc| return tc;
        } else {
            // Check Homebrew versioned keg specifically in case a later call asks for a different major
            try self.probeJdkHome(try std.fmt.allocPrint(self.arena.allocator(), "/opt/homebrew/opt/openjdk@{d}/libexec/openjdk.jdk/Contents/Home", .{req}), cas);
            if (self.java_by_major.getPtr(req)) |tc| return tc;
        }

        // Fall back to the default JDK when it is newer/equal (`javac --release <req>` handles older targets).
        if (self.java.major >= req) return &self.java;
        return error.MatchingJdkToolchainNotFound;
    }

    fn probeJdkHome(self: *ToolchainRegistry, home: []const u8, cas: ?*cas_mod.CacheStore) !void {
        const a = self.arena.allocator();
        const javac_p = try fs_util.path.join(a, &.{ home, "bin", "javac" });
        const java_p = try fs_util.path.join(a, &.{ home, "bin", "java" });
        if (!fs_util.fileExists(self.io, javac_p) or !fs_util.fileExists(self.io, java_p)) return;
        const ver = probeJavacVersionCached(a, self.gpa, self.io, javac_p, self.env_map, self.build_metrics, cas) catch return;
        const maj = parseJavaMajor(ver) orelse return;
        if (!self.java_by_major.contains(maj)) {
            try self.java_by_major.put(maj, .{
                .javac_path = javac_p,
                .java_path = java_p,
                .version = ver,
                .major = maj,
            });
        }
    }

    fn scanInstalledJdks(self: *ToolchainRegistry, req: u16, cas: ?*cas_mod.CacheStore) !void {
        const a = self.arena.allocator();
        try self.probeJdkHome(try std.fmt.allocPrint(a, "/opt/homebrew/opt/openjdk@{d}/libexec/openjdk.jdk/Contents/Home", .{req}), cas);
        try self.probeJdkHome("/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home", cas);
        try self.probeJdkHome("/Applications/Android Studio.app/Contents/jbr/Contents/Home", cas);

        var scan_roots: std.ArrayList([]const u8) = .empty;
        try scan_roots.appendSlice(a, &.{ "/Library/Java/JavaVirtualMachines", "/usr/lib/jvm" });
        if (self.env_map) |em| {
            if (em.get("HOME")) |home| {
                try scan_roots.append(a, try fs_util.path.join(a, &.{ home, ".jdks" }));
                try scan_roots.append(a, try fs_util.path.join(a, &.{ home, ".sdkman", "candidates", "java" }));
            }
        }

        for (scan_roots.items) |root| {
            var dir = fs_util.openDir(self.io, root, .{ .iterate = true }) catch continue;
            defer dir.close(self.io);
            var it = dir.iterate();
            while (it.next(self.io) catch null) |ent| {
                if (ent.kind != .directory and ent.kind != .sym_link) continue;
                const cand_mac = try fs_util.path.join(a, &.{ root, ent.name, "Contents", "Home" });
                try self.probeJdkHome(cand_mac, cas);
                const cand_std = try fs_util.path.join(a, &.{ root, ent.name });
                try self.probeJdkHome(cand_std, cas);
            }
        }
    }

    fn probeJavacVersionCached(
        a: Allocator,
        gpa: Allocator,
        io: Io,
        javac_path: []const u8,
        env_map: ?*const std.process.Environ.Map,
        build_metrics: ?*metrics.BuildMetrics,
        cas: ?*cas_mod.CacheStore,
    ) ![]const u8 {
        const JavaProbeJson = struct {
            javac_path: []const u8,
            javac_size: u64,
            javac_mtime_ns: i64,
            java_home: []const u8,
            jvm_dir_mtime_ns: i64,
            version: []const u8,
        };

        const java_home = if (env_map) |em| (em.get("JAVA_HOME") orelse "") else "";
        const jstat = fs_util.statFile(io, javac_path) catch null;
        const jvm_mtime_ns: i64 = blk: {
            var jd = fs_util.openDir(io, "/Library/Java/JavaVirtualMachines", .{}) catch break :blk 0;
            defer jd.close(io);
            const ds = jd.stat(io) catch break :blk 0;
            break :blk @intCast(std.math.clamp(ds.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64)));
        };

        if (cas) |store| {
            if (jstat) |js| {
                const jm: i64 = @intCast(std.math.clamp(js.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64)));
                const key_hex = hash.sha256Bytes(javac_path);
                const probe_name = try std.fmt.allocPrint(a, "javac_{s}.json", .{key_hex[0..16]});
                const probe_path = try fs_util.path.join(a, &.{ store.root_dir, "tool-cache", probe_name });
                if (fs_util.readFileAlloc(gpa, io, probe_path, 32 * 1024) catch null) |raw| {
                    defer gpa.free(raw);
                    if (std.json.parseFromSlice(JavaProbeJson, gpa, raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
                        defer parsed.deinit();
                        if (std.mem.eql(u8, parsed.value.javac_path, javac_path) and
                            parsed.value.javac_size == js.size and
                            parsed.value.javac_mtime_ns == jm and
                            std.mem.eql(u8, parsed.value.java_home, java_home) and
                            parsed.value.jvm_dir_mtime_ns == jvm_mtime_ns)
                        {
                            return try a.dupe(u8, parsed.value.version);
                        }
                    }
                }
            }
        }

        const ver = try queryVersionLine(a, gpa, io, &.{ javac_path, "-version" }, build_metrics);

        if (cas) |store| {
            if (jstat) |js| {
                const key_hex = hash.sha256Bytes(javac_path);
                const probe_name = try std.fmt.allocPrint(a, "javac_{s}.json", .{key_hex[0..16]});
                const probe_path = try fs_util.path.join(a, &.{ store.root_dir, "tool-cache", probe_name });
                const payload: JavaProbeJson = .{
                    .javac_path = javac_path,
                    .javac_size = js.size,
                    .javac_mtime_ns = @intCast(std.math.clamp(js.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64))),
                    .java_home = java_home,
                    .jvm_dir_mtime_ns = jvm_mtime_ns,
                    .version = ver,
                };
                if (std.json.Stringify.valueAlloc(gpa, payload, .{ .whitespace = .indent_2 }) catch null) |jb| {
                    defer gpa.free(jb);
                    fs_util.writeFileAtomic(gpa, io, probe_path, jb) catch {};
                }
            }
        }

        return ver;
    }

    pub fn deinit(self: *ToolchainRegistry) void {
        self.java_by_major.deinit();
        self.arena.deinit();
        self.gpa.destroy(self.arena);
    }

    /// Lazily discovers Kotlin compiler tooling (CLI or Maven embeddable fallback).
    pub fn ensureKotlin(
        self: *ToolchainRegistry,
        opts: DiscoverOptions,
        cas: ?*cas_mod.CacheStore,
    ) !void {
        if (self.kotlin.mode != .none) return;
        const a = self.arena.allocator();

        // 1. Explicit --kotlinc override
        if (opts.kotlinc_override) |kc| {
            if (fs_util.fileExists(self.io, kc)) {
                try self.initCliKotlin(a, kc, cas);
                return;
            }
            return error.KotlincNotFound;
        }

        // Compiler plugins are published for the embeddable compiler only, so they skip local installs.
        if (!opts.embeddable_only) {
            // 2. Environment variables ($ELDRAG_KOTLINC, $KOTLIN_HOME)
            if (self.env_map) |em| {
                if (em.get("ELDRAG_KOTLINC")) |ek| {
                    if (fs_util.fileExists(self.io, ek)) {
                        try self.initCliKotlin(a, ek, cas);
                        if (!opts.require_exact_version or kotlinVersionMatches(self.kotlin.version, opts.kotlin_version)) return;
                        self.kotlin = .{};
                    }
                }
            }

            if (try findTool(a, self.io, self.env_map, "KOTLIN_HOME", "kotlinc")) |path_kc| {
                try self.initCliKotlin(a, path_kc, cas);
                if (!opts.require_exact_version or kotlinVersionMatches(self.kotlin.version, opts.kotlin_version)) return;
                self.kotlin = .{};
            }

            // 3. Common macOS / Android Studio / Homebrew locations
            const well_known = [_][]const u8{
                "/opt/homebrew/bin/kotlinc",
                "/usr/local/bin/kotlinc",
                "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc",
            };
            for (well_known) |cand| {
                if (fs_util.fileExists(self.io, cand)) {
                    try self.initCliKotlin(a, cand, cas);
                    if (!opts.require_exact_version or kotlinVersionMatches(self.kotlin.version, opts.kotlin_version)) return;
                    self.kotlin = .{};
                }
            }
        }

        // 4. Fallback: resolve kotlin-compiler-embeddable + kotlin-stdlib from Maven Central
        if (cas != null or opts.ephemeral_dir != null) {
            var res = resolver_mod.Resolver.init(self.gpa, self.io, cas, .{
                .offline = opts.offline,
                .ephemeral_dir = if (cas == null) opts.ephemeral_dir else null,
            });
            defer res.deinit();
            if (self.build_metrics) |m| res.setMetrics(m);

            const deps = [_]model.ExternalDep{
                .{ .group = "org.jetbrains.kotlin", .artifact = "kotlin-compiler-embeddable", .version = opts.kotlin_version },
                .{ .group = "org.jetbrains.kotlin", .artifact = "kotlin-stdlib", .version = opts.kotlin_version },
            };
            const repos = [_]model.RepoSpec{model.RepoSpec.mavenCentral()};
            var result = res.resolve(&deps, &repos) catch return error.KotlincNotFound;
            defer result.deinit();

            var cp = try a.alloc([]const u8, result.artifacts.len);
            var stdlib_jar: ?[]const u8 = null;
            var stdlib_sha: ?[64]u8 = null;
            for (result.artifacts, 0..) |art, i| {
                cp[i] = try a.dupe(u8, art.jar_path);
                if (std.mem.eql(u8, art.coord.artifact, "kotlin-stdlib")) {
                    stdlib_jar = cp[i];
                    stdlib_sha = art.sha256;
                }
            }

            self.kotlin = .{
                .mode = .maven_embeddable,
                .compiler_cp = cp,
                .stdlib_jar = stdlib_jar,
                .stdlib_sha256 = stdlib_sha,
                .version = try std.fmt.allocPrint(a, "kotlinc-embeddable {s}", .{opts.kotlin_version}),
            };
            return;
        }

        return error.KotlincNotFound;
    }

    fn kotlinVersionMatches(banner: []const u8, expected: []const u8) bool {
        const pos = std.mem.indexOf(u8, banner, expected) orelse return false;
        const after = pos + expected.len;
        if (after >= banner.len) return true;
        const c = banner[after];
        return c == ' ' or c == '\t' or c == '(' or c == '-' or c == '\r' or c == '\n';
    }

    fn initCliKotlin(
        self: *ToolchainRegistry,
        a: Allocator,
        kotlinc_path: []const u8,
        cas: ?*cas_mod.CacheStore,
    ) !void {
        const dup_kc = try a.dupe(u8, kotlinc_path);

        var compiler_jar: ?[]u8 = null;
        var stdlib_candidate: ?[]u8 = null;
        if (fs_util.path.dirname(dup_kc)) |bin_dir| {
            if (fs_util.path.dirname(bin_dir)) |kc_home| {
                const cj = try fs_util.path.join(a, &.{ kc_home, "lib", "kotlin-compiler.jar" });
                if (fs_util.fileExists(self.io, cj)) compiler_jar = cj;
                const sj = try fs_util.path.join(a, &.{ kc_home, "lib", "kotlin-stdlib.jar" });
                if (fs_util.fileExists(self.io, sj)) stdlib_candidate = sj;
            }
        }

        const ProbeJson = struct {
            kotlinc_path: []const u8,
            compiler_size: u64,
            compiler_mtime_ns: i64,
            stdlib_size: u64,
            stdlib_mtime_ns: i64,
            version: []const u8,
            stdlib_sha256: []const u8,
        };

        const comp_stat = fs_util.statFile(self.io, compiler_jar orelse dup_kc) catch null;
        const stdlib_stat = if (stdlib_candidate) |sc| (fs_util.statFile(self.io, sc) catch null) else null;

        if (cas) |store| {
            if (comp_stat) |cs| {
                const key_hex = hash.sha256Bytes(dup_kc);
                const probe_name = try std.fmt.allocPrint(a, "kotlinc_{s}.json", .{key_hex[0..16]});
                const probe_path = try fs_util.path.join(a, &.{ store.root_dir, "tool-cache", probe_name });
                if (fs_util.readFileAlloc(self.gpa, self.io, probe_path, 64 * 1024) catch null) |raw| {
                    defer self.gpa.free(raw);
                    if (std.json.parseFromSlice(ProbeJson, self.gpa, raw, .{ .ignore_unknown_fields = true }) catch null) |parsed| {
                        defer parsed.deinit();
                        const cm: i64 = @intCast(std.math.clamp(cs.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64)));
                        const sm: i64 = if (stdlib_stat) |ss| @intCast(std.math.clamp(ss.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64))) else 0;
                        const ssz: u64 = if (stdlib_stat) |ss| ss.size else 0;

                        if (std.mem.eql(u8, parsed.value.kotlinc_path, dup_kc) and
                            parsed.value.compiler_size == cs.size and
                            parsed.value.compiler_mtime_ns == cm and
                            parsed.value.stdlib_size == ssz and
                            parsed.value.stdlib_mtime_ns == sm)
                        {
                            if (stdlib_candidate != null and parsed.value.stdlib_sha256.len == 64 and store.hasValidBlob(parsed.value.stdlib_sha256)) {
                                var ssha: [64]u8 = undefined;
                                @memcpy(&ssha, parsed.value.stdlib_sha256);
                                self.kotlin = .{
                                    .mode = .cli_kotlinc,
                                    .kotlinc_path = dup_kc,
                                    .stdlib_jar = try store.ensureJarView(a, &ssha),
                                    .stdlib_sha256 = ssha,
                                    .version = try a.dupe(u8, parsed.value.version),
                                };
                                return;
                            } else if (stdlib_candidate == null) {
                                self.kotlin = .{
                                    .mode = .cli_kotlinc,
                                    .kotlinc_path = dup_kc,
                                    .stdlib_jar = null,
                                    .stdlib_sha256 = null,
                                    .version = try a.dupe(u8, parsed.value.version),
                                };
                                return;
                            }
                        }
                    }
                }
            }
        }

        const ver = try queryVersionLine(a, self.gpa, self.io, &.{ dup_kc, "-version" }, self.build_metrics);

        var stdlib_jar: ?[]const u8 = null;
        var stdlib_sha: ?[64]u8 = null;
        if (stdlib_candidate) |candidate| {
            if (cas) |store| {
                const pr = try store.putFile(candidate, .dep);
                stdlib_jar = try store.ensureJarView(a, &pr.sha256);
                stdlib_sha = pr.sha256;
            } else {
                stdlib_jar = candidate;
            }
        }

        if (cas) |store| {
            if (comp_stat) |cs| {
                const key_hex = hash.sha256Bytes(dup_kc);
                const probe_name = try std.fmt.allocPrint(a, "kotlinc_{s}.json", .{key_hex[0..16]});
                const probe_path = try fs_util.path.join(a, &.{ store.root_dir, "tool-cache", probe_name });
                const payload: ProbeJson = .{
                    .kotlinc_path = dup_kc,
                    .compiler_size = cs.size,
                    .compiler_mtime_ns = @intCast(std.math.clamp(cs.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64))),
                    .stdlib_size = if (stdlib_stat) |ss| ss.size else 0,
                    .stdlib_mtime_ns = if (stdlib_stat) |ss| @intCast(std.math.clamp(ss.mtime.toNanoseconds(), std.math.minInt(i64), std.math.maxInt(i64))) else 0,
                    .version = ver,
                    .stdlib_sha256 = if (stdlib_sha) |*s| s else "",
                };
                if (std.json.Stringify.valueAlloc(self.gpa, payload, .{ .whitespace = .indent_2 }) catch null) |jb| {
                    defer self.gpa.free(jb);
                    fs_util.writeFileAtomic(self.gpa, self.io, probe_path, jb) catch {};
                }
            }
        }

        self.kotlin = .{
            .mode = .cli_kotlinc,
            .kotlinc_path = dup_kc,
            .stdlib_jar = stdlib_jar,
            .stdlib_sha256 = stdlib_sha,
            .version = ver,
        };
    }
};

fn findTool(
    a: Allocator,
    io: Io,
    env_map: ?*const std.process.Environ.Map,
    home_env: []const u8,
    tool_name: []const u8,
) !?[]const u8 {
    if (env_map) |em| {
        if (em.get(home_env)) |home_dir| {
            const cand = try fs_util.path.join(a, &.{ home_dir, "bin", tool_name });
            if (fs_util.fileExists(io, cand)) return cand;
        }
        if (em.get("PATH")) |path_env| {
            var it = std.mem.splitScalar(u8, path_env, ':');
            while (it.next()) |dir| {
                if (dir.len == 0) continue;
                const cand = try fs_util.path.join(a, &.{ dir, tool_name });
                if (fs_util.fileExists(io, cand)) return cand;
            }
        }
    }
    const fallbacks = [_][]const u8{ "/usr/bin", "/opt/homebrew/bin", "/usr/local/bin" };
    for (fallbacks) |fb| {
        const cand = try fs_util.path.join(a, &.{ fb, tool_name });
        if (fs_util.fileExists(io, cand)) return cand;
    }
    return null;
}

fn queryVersionLine(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    build_metrics: ?*metrics.BuildMetrics,
) ![]const u8 {
    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }

    const raw = if (std.mem.trim(u8, res.stdout, " \t\r\n").len > 0) res.stdout else res.stderr;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const first_line = if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| trimmed[0..nl] else trimmed;
    return try a.dupe(u8, first_line);
}

test "ToolchainRegistry discovers javac/java and kotlinc cleanly" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var reg = try ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();

    try testing.expect(reg.java.javac_path.len > 0);
    try testing.expect(reg.java.version.len > 0);

    // If Android Studio or system kotlinc exists, verify discovery succeeds
    if (fs_util.fileExists(io, "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc")) {
        try reg.ensureKotlin(.{}, null);
        try testing.expectEqual(KotlinMode.cli_kotlinc, reg.kotlin.mode);
        try testing.expect(reg.kotlin.stdlib_jar != null);
    }

    // parseJavaMajor handles modern and legacy 1.8 formats
    try testing.expectEqual(@as(?u16, 21), parseJavaMajor("javac 21.0.5"));
    try testing.expectEqual(@as(?u16, 17), parseJavaMajor("openjdk 17.0.12 2024-07-16"));
    try testing.expectEqual(@as(?u16, 8), parseJavaMajor("javac 1.8.0_412"));

    // Fast path for null or matching major returns the primary toolchain
    try testing.expectEqual(&reg.java, try reg.javaForVersion(null, null));
    try testing.expectEqual(&reg.java, try reg.javaForVersion(reg.java.major, null));
    if (reg.java.major >= 17) {
        const tc_old = try reg.javaForVersion(17, null);
        try testing.expect(tc_old.major >= 17);
    }
}
