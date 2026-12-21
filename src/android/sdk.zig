const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const coords = @import("../deps/coords.zig");

pub const AndroidSdk = struct {
    gpa: Allocator,
    sdk_root: []u8,
    compile_sdk: u32,
    android_jar: []u8,
    build_tools_version: []u8,
    build_tools_dir: []u8,
    aapt2_path: []u8,
    d8_jar_path: []u8,
    apksigner_jar_path: []u8,
    zipalign_path: []u8,
    cmake_path: ?[]u8 = null,
    ninja_path: ?[]u8 = null,
    ndk_version: ?[]u8 = null,
    ndk_dir: ?[]u8 = null,
    llvm_strip_path: ?[]u8 = null,

    pub fn deinit(self: *AndroidSdk) void {
        self.gpa.free(self.sdk_root);
        self.gpa.free(self.android_jar);
        self.gpa.free(self.build_tools_version);
        self.gpa.free(self.build_tools_dir);
        self.gpa.free(self.aapt2_path);
        self.gpa.free(self.d8_jar_path);
        self.gpa.free(self.apksigner_jar_path);
        self.gpa.free(self.zipalign_path);
        if (self.cmake_path) |p| self.gpa.free(p);
        if (self.ninja_path) |p| self.gpa.free(p);
        if (self.ndk_version) |v| self.gpa.free(v);
        if (self.ndk_dir) |d| self.gpa.free(d);
        if (self.llvm_strip_path) |p| self.gpa.free(p);
    }
};

pub fn discover(
    gpa: Allocator,
    io: Io,
    env_map: ?*const std.process.Environ.Map,
    compile_sdk_opt: ?[]const u8,
    build_tools_opt: ?[]const u8,
    ndk_opt: ?[]const u8,
) !AndroidSdk {
    const sdk_root = try findSdkRoot(gpa, io, env_map) orelse return error.AndroidSdkNotFound;
    errdefer gpa.free(sdk_root);

    // 1. Platform android.jar
    const plat = try findPlatform(gpa, io, sdk_root, compile_sdk_opt) orelse return error.AndroidPlatformNotFound;
    const compile_sdk = plat.api_level;
    const android_jar = plat.jar_path;
    errdefer gpa.free(android_jar);

    // 2. Build-tools
    const bt = try findBuildTools(gpa, io, sdk_root, build_tools_opt) orelse return error.AndroidBuildToolsNotFound;
    const bt_ver = bt.version;
    const bt_dir = bt.dir;
    errdefer gpa.free(bt_ver);
    errdefer gpa.free(bt_dir);

    const aapt2_path = try fs_util.path.join(gpa, &.{ bt_dir, "aapt2" });
    errdefer gpa.free(aapt2_path);
    const d8_jar_path = try fs_util.path.join(gpa, &.{ bt_dir, "lib", "d8.jar" });
    errdefer gpa.free(d8_jar_path);
    const apksigner_jar_path = try fs_util.path.join(gpa, &.{ bt_dir, "lib", "apksigner.jar" });
    errdefer gpa.free(apksigner_jar_path);
    const zipalign_path = try fs_util.path.join(gpa, &.{ bt_dir, "zipalign" });
    errdefer gpa.free(zipalign_path);

    if (!fs_util.fileExists(io, aapt2_path) or !fs_util.fileExists(io, d8_jar_path)) {
        return error.AndroidBuildToolsIncomplete;
    }

    // 3. Optional CMake + Ninja
    var cmake_path: ?[]u8 = null;
    var ninja_path: ?[]u8 = null;
    errdefer if (cmake_path) |p| gpa.free(p);
    errdefer if (ninja_path) |p| gpa.free(p);

    if (try pickHighestSubdir(gpa, io, sdk_root, "cmake", null)) |cm_ver| {
        defer gpa.free(cm_ver);
        const cm_bin = try fs_util.path.join(gpa, &.{ sdk_root, "cmake", cm_ver, "bin", "cmake" });
        const nj_bin = try fs_util.path.join(gpa, &.{ sdk_root, "cmake", cm_ver, "bin", "ninja" });
        if (fs_util.fileExists(io, cm_bin) and fs_util.fileExists(io, nj_bin)) {
            cmake_path = cm_bin;
            ninja_path = nj_bin;
        } else {
            gpa.free(cm_bin);
            gpa.free(nj_bin);
        }
    }

    // 4. Optional NDK + llvm-strip
    var ndk_version: ?[]u8 = null;
    var ndk_dir: ?[]u8 = null;
    var llvm_strip_path: ?[]u8 = null;
    errdefer if (ndk_version) |v| gpa.free(v);
    errdefer if (ndk_dir) |d| gpa.free(d);
    errdefer if (llvm_strip_path) |p| gpa.free(p);

    if (try pickHighestSubdir(gpa, io, sdk_root, "ndk", ndk_opt)) |nv| {
        ndk_version = nv;
        ndk_dir = try fs_util.path.join(gpa, &.{ sdk_root, "ndk", nv });
        const prebuilt_tags: []const []const u8 = switch (builtin.os.tag) {
            .macos => &.{ "darwin-arm64", "darwin-x86_64" },
            .linux => &.{"linux-x86_64"},
            else => &.{"linux-x86_64"},
        };
        for (prebuilt_tags) |tag| {
            const sp = try fs_util.path.join(gpa, &.{
                ndk_dir.?, "toolchains", "llvm", "prebuilt", tag, "bin", "llvm-strip",
            });
            if (fs_util.fileExists(io, sp)) {
                llvm_strip_path = sp;
                break;
            }
            gpa.free(sp);
        }
    }

    return .{
        .gpa = gpa,
        .sdk_root = sdk_root,
        .compile_sdk = compile_sdk,
        .android_jar = android_jar,
        .build_tools_version = bt_ver,
        .build_tools_dir = bt_dir,
        .aapt2_path = aapt2_path,
        .d8_jar_path = d8_jar_path,
        .apksigner_jar_path = apksigner_jar_path,
        .zipalign_path = zipalign_path,
        .cmake_path = cmake_path,
        .ninja_path = ninja_path,
        .ndk_version = ndk_version,
        .ndk_dir = ndk_dir,
        .llvm_strip_path = llvm_strip_path,
    };
}

fn findSdkRoot(
    gpa: Allocator,
    io: Io,
    env_map: ?*const std.process.Environ.Map,
) !?[]u8 {
    if (env_map) |em| {
        for ([_][]const u8{ "ANDROID_HOME", "ANDROID_SDK_ROOT" }) |var_name| {
            if (em.get(var_name)) |val| {
                if (val.len > 0 and fs_util.dirExists(io, val)) {
                    return try fs_util.realPathAlloc(gpa, io, val);
                }
            }
        }
        if (em.get("HOME")) |home| {
            for ([_][]const []const u8{
                &.{ home, "Library", "Android", "sdk" },
                &.{ home, "Android", "Sdk" },
            }) |parts| {
                const cand = try fs_util.path.join(gpa, parts);
                if (fs_util.dirExists(io, cand)) {
                    const real = try fs_util.realPathAlloc(gpa, io, cand);
                    gpa.free(cand);
                    return real;
                }
                gpa.free(cand);
            }
        }
    }
    return null;
}

const PlatformPick = struct {
    api_level: u32,
    jar_path: []u8,
};

fn parseApiLevel(str: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, str, " \t\r\n");
    const stripped = if (std.mem.startsWith(u8, trimmed, "android-"))
        trimmed["android-".len..]
    else
        trimmed;
    if (std.mem.indexOfScalar(u8, stripped, '.')) |dot| {
        return std.fmt.parseInt(u32, stripped[0..dot], 10) catch null;
    }
    return std.fmt.parseInt(u32, stripped, 10) catch null;
}

fn findPlatform(
    gpa: Allocator,
    io: Io,
    sdk_root: []const u8,
    requested_opt: ?[]const u8,
) !?PlatformPick {
    if (requested_opt) |req| {
        if (parseApiLevel(req)) |lvl| {
            // Try exact folder name first so e.g. "37.2" picks android-37.2 over android-37.0.
            const trimmed = std.mem.trim(u8, req, " \t\r\n");
            const stripped = if (std.mem.startsWith(u8, trimmed, "android-")) trimmed["android-".len..] else trimmed;
            const pdir_exact = try std.fmt.allocPrint(gpa, "{s}/platforms/android-{s}/android.jar", .{ sdk_root, stripped });
            if (fs_util.fileExists(io, pdir_exact)) {
                return .{ .api_level = lvl, .jar_path = pdir_exact };
            }
            gpa.free(pdir_exact);
            const pdir = try std.fmt.allocPrint(gpa, "{s}/platforms/android-{d}/android.jar", .{ sdk_root, lvl });
            if (fs_util.fileExists(io, pdir)) {
                return .{ .api_level = lvl, .jar_path = pdir };
            }
            gpa.free(pdir);
            const pdir_dot0 = try std.fmt.allocPrint(gpa, "{s}/platforms/android-{d}.0/android.jar", .{ sdk_root, lvl });
            if (fs_util.fileExists(io, pdir_dot0)) {
                return .{ .api_level = lvl, .jar_path = pdir_dot0 };
            }
            gpa.free(pdir_dot0);
        }
    }

    const plats_dir = try fs_util.path.join(gpa, &.{ sdk_root, "platforms" });
    defer gpa.free(plats_dir);
    var dir = fs_util.openDir(io, plats_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var best_lvl: u32 = 0;
    var best_name: ?[]u8 = null;
    defer if (best_name) |bn| gpa.free(bn);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "android-")) continue;
        const lvl = parseApiLevel(entry.name) orelse continue;
        const jar_cand = try fs_util.path.join(gpa, &.{ plats_dir, entry.name, "android.jar" });
        const exists = fs_util.fileExists(io, jar_cand);
        gpa.free(jar_cand);
        if (!exists) continue;
        if (best_name == null or lvl > best_lvl) {
            if (best_name) |bn| gpa.free(bn);
            best_lvl = lvl;
            best_name = try gpa.dupe(u8, entry.name);
        }
    }

    if (best_name) |bn| {
        const jar = try fs_util.path.join(gpa, &.{ plats_dir, bn, "android.jar" });
        return .{ .api_level = best_lvl, .jar_path = jar };
    }
    return null;
}

const BuildToolsPick = struct {
    version: []u8,
    dir: []u8,
};

fn findBuildTools(
    gpa: Allocator,
    io: Io,
    sdk_root: []const u8,
    requested_opt: ?[]const u8,
) !?BuildToolsPick {
    const ver = try pickHighestSubdir(gpa, io, sdk_root, "build-tools", requested_opt) orelse return null;
    errdefer gpa.free(ver);
    const dir = try fs_util.path.join(gpa, &.{ sdk_root, "build-tools", ver });
    return .{ .version = ver, .dir = dir };
}

fn pickHighestSubdir(
    gpa: Allocator,
    io: Io,
    sdk_root: []const u8,
    sub: []const u8,
    preferred_opt: ?[]const u8,
) !?[]u8 {
    if (preferred_opt) |pref| {
        if (pref.len > 0) {
            const p = try fs_util.path.join(gpa, &.{ sdk_root, sub, pref });
            defer gpa.free(p);
            if (fs_util.dirExists(io, p)) {
                return try gpa.dupe(u8, pref);
            }
        }
    }

    const parent = try fs_util.path.join(gpa, &.{ sdk_root, sub });
    defer gpa.free(parent);
    var dir = fs_util.openDir(io, parent, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var best: ?[]u8 = null;
    errdefer if (best) |b| gpa.free(b);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (best == null or coords.compareMavenVersion(entry.name, best.?) == .gt) {
            if (best) |b| gpa.free(b);
            best = try gpa.dupe(u8, entry.name);
        }
    }
    return best;
}

test "AndroidSdk discovers host SDK if installed" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var host_env = try testing.environ.createMap(gpa);
    defer host_env.deinit();
    const candidate = try std.fmt.allocPrint(gpa, "{s}/Library/Android/sdk", .{host_env.get("HOME") orelse ""});
    defer gpa.free(candidate);
    if (!fs_util.dirExists(io, candidate)) return;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("ANDROID_HOME", candidate);

    var sdk = try discover(gpa, io, &env, "36", "36.0.0", "27.1.12297006");
    defer sdk.deinit();

    try testing.expectEqual(@as(u32, 36), sdk.compile_sdk);
    try testing.expectEqualStrings("36.0.0", sdk.build_tools_version);
    try testing.expect(fs_util.fileExists(io, sdk.aapt2_path));
    try testing.expect(fs_util.fileExists(io, sdk.d8_jar_path));
}

test "findPlatform prefers exact minor API folder android-37.2 over android-37.0" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    for ([_][]const u8{ "android-37.0", "android-37.2" }) |plat| {
        const jar = try fs_util.path.join(gpa, &.{ root, "platforms", plat, "android.jar" });
        defer gpa.free(jar);
        try fs_util.writeFileAtomic(gpa, io, jar, "jar");
    }

    const picked = (try findPlatform(gpa, io, root, "37.2")).?;
    defer gpa.free(picked.jar_path);
    try testing.expectEqual(@as(u32, 37), picked.api_level);
    try testing.expect(std.mem.endsWith(u8, picked.jar_path, "platforms/android-37.2/android.jar"));
}
