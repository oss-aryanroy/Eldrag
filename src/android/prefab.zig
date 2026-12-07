const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const aar_mod = @import("aar.zig");

pub const PrefabGenerateResult = struct {
    gpa: Allocator,
    prefab_root: []u8,
    package_count: usize,

    pub fn deinit(self: *PrefabGenerateResult) void {
        self.gpa.free(self.prefab_root);
    }

    pub fn abiFindRootAlloc(self: *const PrefabGenerateResult, gpa: Allocator, abi: []const u8) ![]u8 {
        return fs_util.path.join(gpa, &.{ self.prefab_root, abi, "prefab" });
    }
};

pub fn abiToTriple(abi: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, abi, "arm64-v8a")) return "aarch64-linux-android";
    if (std.mem.eql(u8, abi, "armeabi-v7a")) return "arm-linux-androideabi";
    if (std.mem.eql(u8, abi, "x86")) return "i686-linux-android";
    if (std.mem.eql(u8, abi, "x86_64")) return "x86_64-linux-android";
    return null;
}

const PrefabMeta = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    deps: []const []const u8 = &.{},
};

const ModuleMeta = struct {
    is_static: ?bool = null,
    export_libs: []const []const u8 = &.{},
};

/// Generates CMake `<Pkg>Config.cmake` and `<Pkg>ConfigVersion.cmake` trees under
/// `<out_prefab_root>/<abi>/prefab/lib/<triple>/cmake/<Pkg>/` for every Prefab-enabled
/// extracted AAR and each requested ABI.
pub fn generatePrefabConfigs(
    gpa: Allocator,
    io: Io,
    extracted_aars: []const aar_mod.ExtractedAar,
    abis: []const []const u8,
    out_prefab_root: []const u8,
) !PrefabGenerateResult {
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    try fs_util.createDirPath(io, out_prefab_root);
    var emitted_pkgs = std.StringHashMap(void).init(a);

    for (abis) |abi| {
        const triple = abiToTriple(abi) orelse continue;
        const abi_prefab_dir = try fs_util.path.join(a, &.{ out_prefab_root, abi, "prefab" });
        try fs_util.createDirPath(io, abi_prefab_dir);

        var abi_seen = std.StringHashMap(void).init(a);

        for (extracted_aars) |ea| {
            const pf_dir = ea.prefab_dir orelse continue;
            const meta = parsePrefabJson(a, io, pf_dir) catch continue;
            if (abi_seen.contains(meta.name)) continue;
            try abi_seen.put(meta.name, {});
            try emitted_pkgs.put(meta.name, {});

            const pkg_cmake_dir = try fs_util.path.join(a, &.{
                abi_prefab_dir,
                "lib",
                triple,
                "cmake",
                meta.name,
            });
            try fs_util.createDirPath(io, pkg_cmake_dir);

            const cfg_content = try buildPkgConfigCmake(a, io, pf_dir, &meta, abi);
            const cfg_path = try fs_util.path.join(a, &.{
                pkg_cmake_dir,
                try std.fmt.allocPrint(a, "{s}Config.cmake", .{meta.name}),
            });
            try fs_util.writeFileAtomic(gpa, io, cfg_path, cfg_content);

            if (meta.version) |ver| {
                if (ver.len > 0) {
                    const ver_content = try buildPkgConfigVersionCmake(a, ver);
                    const ver_path = try fs_util.path.join(a, &.{
                        pkg_cmake_dir,
                        try std.fmt.allocPrint(a, "{s}ConfigVersion.cmake", .{meta.name}),
                    });
                    try fs_util.writeFileAtomic(gpa, io, ver_path, ver_content);
                }
            }
        }
    }

    return .{
        .gpa = gpa,
        .prefab_root = try gpa.dupe(u8, out_prefab_root),
        .package_count = emitted_pkgs.count(),
    };
}

/// Publishes a locally-built Android CMake shared library as a Prefab CMake Config package
/// under `<prefab_root>/<abi>/prefab/lib/<triple>/cmake/<package_name>/<package_name>Config.cmake`
/// so downstream CMake builds in later dependency waves can `find_package(<package_name> REQUIRED)`
/// and link `<package_name>::<target_name>`.
pub fn publishLocalPrefabModule(
    gpa: Allocator,
    io: Io,
    prefab_root: []const u8,
    abi: []const u8,
    package_name: []const u8,
    target_name: []const u8,
    lib_path: []const u8,
    include_dir: ?[]const u8,
) !void {
    const triple = abiToTriple(abi) orelse return;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    const pkg_cmake_dir = try fs_util.path.join(a, &.{
        prefab_root,
        abi,
        "prefab",
        "lib",
        triple,
        "cmake",
        package_name,
    });
    try fs_util.createDirPath(io, pkg_cmake_dir);

    const target = try std.fmt.allocPrint(a, "{s}::{s}", .{ package_name, target_name });
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, try std.fmt.allocPrint(
        a,
        "if(NOT TARGET {s})\n" ++
            "add_library({s} SHARED IMPORTED)\n" ++
            "set_target_properties({s} PROPERTIES\n" ++
            "    IMPORTED_LOCATION \"{s}\"\n",
        .{ target, target, target, lib_path },
    ));
    if (include_dir) |inc| {
        if (inc.len > 0) {
            try buf.appendSlice(a, try std.fmt.allocPrint(
                a,
                "    INTERFACE_INCLUDE_DIRECTORIES \"{s}\"\n",
                .{inc},
            ));
        }
    }
    try buf.appendSlice(a, ")\nendif()\n");

    const cfg_path = try fs_util.path.join(a, &.{
        pkg_cmake_dir,
        try std.fmt.allocPrint(a, "{s}Config.cmake", .{package_name}),
    });
    try fs_util.writeFileAtomic(gpa, io, cfg_path, buf.items);
}

fn parsePrefabJson(a: Allocator, io: Io, pf_dir: []const u8) !PrefabMeta {
    const pj_path = try fs_util.path.join(a, &.{ pf_dir, "prefab.json" });
    const raw = try fs_util.readFileAlloc(a, io, pj_path, 512 * 1024);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true });
    if (parsed.value != .object) return error.InvalidPrefabJson;
    const obj = parsed.value.object;

    const name_v = obj.get("name") orelse return error.InvalidPrefabJson;
    if (name_v != .string or name_v.string.len == 0) return error.InvalidPrefabJson;

    var version: ?[]const u8 = null;
    if (obj.get("version")) |vv| {
        if (vv == .string and vv.string.len > 0) version = vv.string;
    }

    var deps: std.ArrayList([]const u8) = .empty;
    if (obj.get("dependencies")) |dv| {
        if (dv == .array) {
            for (dv.array.items) |it| {
                if (it == .string and it.string.len > 0) try deps.append(a, it.string);
            }
        }
    }

    return .{
        .name = name_v.string,
        .version = version,
        .deps = deps.items,
    };
}

fn parseModuleJson(a: Allocator, io: Io, mod_dir: []const u8) !ModuleMeta {
    const mj_path = try fs_util.path.join(a, &.{ mod_dir, "module.json" });
    const raw = fs_util.readFileAlloc(a, io, mj_path, 512 * 1024) catch return .{};
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true }) catch return .{};
    if (parsed.value != .object) return .{};
    const obj = parsed.value.object;

    var out: ModuleMeta = .{};
    var libs: std.ArrayList([]const u8) = .empty;
    if (obj.get("export_libraries")) |elv| {
        if (elv == .array) {
            for (elv.array.items) |it| {
                if (it == .string and it.string.len > 0) try libs.append(a, it.string);
            }
        }
    }
    if (obj.get("android")) |av| {
        if (av == .object) {
            if (av.object.get("static")) |sv| {
                if (sv == .bool) out.is_static = sv.bool;
            }
            if (av.object.get("export_libraries")) |aelv| {
                if (aelv == .array) {
                    for (aelv.array.items) |it| {
                        if (it == .string and it.string.len > 0) try libs.append(a, it.string);
                    }
                }
            }
        }
    }
    out.export_libs = libs.items;
    return out;
}

fn parseAbiStaticFlag(a: Allocator, io: Io, abi_dir: []const u8) ?bool {
    const aj_path = fs_util.path.join(a, &.{ abi_dir, "abi.json" }) catch return null;
    const raw = fs_util.readFileAlloc(a, io, aj_path, 64 * 1024) catch return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    if (parsed.value != .object) return null;
    if (parsed.value.object.get("static")) |sv| {
        if (sv == .bool) return sv.bool;
    }
    return null;
}

fn findModuleBinary(a: Allocator, io: Io, abi_dir: []const u8) !?struct { path: []const u8, is_static: bool } {
    var dir = Io.Dir.cwd().openDir(io, abi_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".so")) {
            return .{
                .path = try fs_util.path.join(a, &.{ abi_dir, entry.name }),
                .is_static = false,
            };
        }
        if (std.mem.endsWith(u8, entry.name, ".a")) {
            return .{
                .path = try fs_util.path.join(a, &.{ abi_dir, entry.name }),
                .is_static = true,
            };
        }
    }
    return null;
}

fn mapPrefabExportLib(a: Allocator, pkg_name: []const u8, raw_lib: []const u8, cross_pkgs: *std.StringHashMap(void)) ![]const u8 {
    if (std.mem.startsWith(u8, raw_lib, "//")) {
        const rest = raw_lib[2..];
        if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
            const other_pkg = rest[0..colon];
            const other_mod = rest[colon + 1 ..];
            if (!std.mem.eql(u8, other_pkg, pkg_name) and other_pkg.len > 0) {
                try cross_pkgs.put(other_pkg, {});
            }
            return try std.fmt.allocPrint(a, "{s}::{s}", .{ other_pkg, other_mod });
        }
    }
    if (std.mem.startsWith(u8, raw_lib, ":")) {
        return try std.fmt.allocPrint(a, "{s}::{s}", .{ pkg_name, raw_lib[1..] });
    }
    if (std.mem.startsWith(u8, raw_lib, "-l")) {
        return raw_lib[2..];
    }
    return raw_lib;
}

fn listDirsSorted(a: Allocator, io: Io, parent: []const u8) ![]const []const u8 {
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);

    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            try out.append(a, try a.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

fn buildPkgConfigCmake(
    a: Allocator,
    io: Io,
    pf_dir: []const u8,
    meta: *const PrefabMeta,
    abi: []const u8,
) ![]const u8 {
    const modules_dir = try fs_util.path.join(a, &.{ pf_dir, "modules" });
    const mod_names = try listDirsSorted(a, io, modules_dir);

    var cross_pkgs = std.StringHashMap(void).init(a);
    for (meta.deps) |d| {
        if (d.len > 0 and !std.mem.eql(u8, d, meta.name)) try cross_pkgs.put(d, {});
    }

    var body: std.ArrayList(u8) = .empty;

    for (mod_names) |mod_name| {
        const mod_dir = try fs_util.path.join(a, &.{ modules_dir, mod_name });
        const mod_meta = try parseModuleJson(a, io, mod_dir);
        const include_dir = try fs_util.path.join(a, &.{ mod_dir, "include" });
        const has_include = fs_util.dirExists(io, include_dir);
        const libs_dir = try fs_util.path.join(a, &.{ mod_dir, "libs" });
        const has_libs_root = fs_util.dirExists(io, libs_dir);
        const abi_sub = try std.fmt.allocPrint(a, "android.{s}", .{abi});
        const abi_dir = try fs_util.path.join(a, &.{ libs_dir, abi_sub });

        const bin_opt = try findModuleBinary(a, io, abi_dir);
        if (has_libs_root and bin_opt == null) {
            // Architecture-specific binary not provided for this ABI; skip.
            continue;
        }

        var mapped_links: std.ArrayList([]const u8) = .empty;
        for (mod_meta.export_libs) |el| {
            try mapped_links.append(a, try mapPrefabExportLib(a, meta.name, el, &cross_pkgs));
        }
        const links_joined = try std.mem.join(a, ";", mapped_links.items);

        const target = try std.fmt.allocPrint(a, "{s}::{s}", .{ meta.name, mod_name });
        try body.appendSlice(a, try std.fmt.allocPrint(a, "if(NOT TARGET {s})\n", .{target}));

        if (bin_opt) |bin| {
            const abi_static = parseAbiStaticFlag(a, io, abi_dir);
            const is_static = abi_static orelse mod_meta.is_static orelse bin.is_static;
            const kind_kw = if (is_static) "STATIC" else "SHARED";
            try body.appendSlice(a, try std.fmt.allocPrint(
                a,
                "add_library({s} {s} IMPORTED)\n" ++
                    "set_target_properties({s} PROPERTIES\n" ++
                    "    IMPORTED_LOCATION \"{s}\"\n",
                .{ target, kind_kw, target, bin.path },
            ));
            if (has_include) {
                try body.appendSlice(a, try std.fmt.allocPrint(
                    a,
                    "    INTERFACE_INCLUDE_DIRECTORIES \"{s}\"\n",
                    .{include_dir},
                ));
            }
            try body.appendSlice(a, try std.fmt.allocPrint(
                a,
                "    INTERFACE_LINK_LIBRARIES \"{s}\"\n" ++
                    ")\n",
                .{links_joined},
            ));
        } else {
            try body.appendSlice(a, try std.fmt.allocPrint(
                a,
                "add_library({s} INTERFACE IMPORTED)\n" ++
                    "set_target_properties({s} PROPERTIES\n",
                .{ target, target },
            ));
            if (has_include) {
                try body.appendSlice(a, try std.fmt.allocPrint(
                    a,
                    "    INTERFACE_INCLUDE_DIRECTORIES \"{s}\"\n",
                    .{include_dir},
                ));
            }
            try body.appendSlice(a, try std.fmt.allocPrint(
                a,
                "    INTERFACE_LINK_LIBRARIES \"{s}\"\n" ++
                    ")\n",
                .{links_joined},
            ));
        }
        try body.appendSlice(a, "endif()\n\n");
    }

    var hdr: std.ArrayList(u8) = .empty;
    var dep_names: std.ArrayList([]const u8) = .empty;
    var dit = cross_pkgs.keyIterator();
    while (dit.next()) |kp| try dep_names.append(a, kp.*);
    std.mem.sort([]const u8, dep_names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    if (dep_names.items.len > 0) {
        try hdr.appendSlice(a, "include(CMakeFindDependencyMacro)\n");
        for (dep_names.items) |dp| {
            try hdr.appendSlice(a, try std.fmt.allocPrint(a, "find_dependency({s})\n", .{dp}));
        }
        try hdr.appendSlice(a, "\n");
    }
    try hdr.appendSlice(a, body.items);
    return hdr.items;
}

fn buildPkgConfigVersionCmake(a: Allocator, version: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\set(PACKAGE_VERSION {s})
        \\if("${{PACKAGE_VERSION}}" VERSION_LESS "${{PACKAGE_FIND_VERSION}}")
        \\    set(PACKAGE_VERSION_COMPATIBLE FALSE)
        \\else()
        \\    set(PACKAGE_VERSION_COMPATIBLE TRUE)
        \\    if("${{PACKAGE_VERSION}}" VERSION_EQUAL "${{PACKAGE_FIND_VERSION}}")
        \\        set(PACKAGE_VERSION_EXACT TRUE)
        \\    endif()
        \\endif()
        \\
    , .{version});
}

test "generatePrefabConfigs emits CMake Config and ConfigVersion files per ABI" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const ta = arena_impl.allocator();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", ta);

    const aar_prefab = try fs_util.path.join(ta, &.{ base, "aar", "prefab" });
    try fs_util.writeFileAtomic(ta, io, try fs_util.path.join(ta, &.{ aar_prefab, "prefab.json" }),
        \\{"name":"ReactAndroid","schema_version":2,"dependencies":[],"version":"0.80.1"}
    );
    const mod_dir = try fs_util.path.join(ta, &.{ aar_prefab, "modules", "reactnative" });
    try fs_util.createDirPath(io, try fs_util.path.join(ta, &.{ mod_dir, "include" }));
    try fs_util.writeFileAtomic(ta, io, try fs_util.path.join(ta, &.{ mod_dir, "module.json" }),
        \\{"export_libraries":["//fbjni:fbjni",":jsi","-llog"],"android":{}}
    );
    try fs_util.writeFileAtomic(ta, io, try fs_util.path.join(ta, &.{ mod_dir, "libs", "android.arm64-v8a", "abi.json" }),
        \\{"abi":"arm64-v8a","api":24,"ndk":27,"stl":"c++_shared","static":false}
    );
    try fs_util.writeFileAtomic(ta, io, try fs_util.path.join(ta, &.{ mod_dir, "libs", "android.arm64-v8a", "libreactnative.so" }), "ELF");

    const hdr_mod = try fs_util.path.join(ta, &.{ aar_prefab, "modules", "jsi" });
    try fs_util.createDirPath(io, try fs_util.path.join(ta, &.{ hdr_mod, "include" }));
    try fs_util.writeFileAtomic(ta, io, try fs_util.path.join(ta, &.{ hdr_mod, "module.json" }), "{}");

    var aars = [_]aar_mod.ExtractedAar{.{
        .gpa = gpa,
        .name = try gpa.dupe(u8, "react-android"),
        .extract_dir = try fs_util.path.join(gpa, &.{ base, "aar" }),
        .prefab_dir = try gpa.dupe(u8, aar_prefab),
    }};
    defer aars[0].deinit();

    const prefab_out = try fs_util.path.join(ta, &.{ base, "out_prefab" });
    var res = try generatePrefabConfigs(gpa, io, &aars, &.{"arm64-v8a"}, prefab_out);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.package_count);

    const cfg_p = try fs_util.path.join(ta, &.{ prefab_out, "arm64-v8a/prefab/lib/aarch64-linux-android/cmake/ReactAndroid/ReactAndroidConfig.cmake" });
    const cfg_s = try fs_util.readFileAlloc(ta, io, cfg_p, 64 * 1024);

    try testing.expect(std.mem.indexOf(u8, cfg_s, "find_dependency(fbjni)") != null);
    try testing.expect(std.mem.indexOf(u8, cfg_s, "add_library(ReactAndroid::reactnative SHARED IMPORTED)") != null);
    try testing.expect(std.mem.indexOf(u8, cfg_s, "fbjni::fbjni;ReactAndroid::jsi;log") != null);
    try testing.expect(std.mem.indexOf(u8, cfg_s, "add_library(ReactAndroid::jsi INTERFACE IMPORTED)") != null);

    const ver_p = try fs_util.path.join(ta, &.{ prefab_out, "arm64-v8a/prefab/lib/aarch64-linux-android/cmake/ReactAndroid/ReactAndroidConfigVersion.cmake" });
    const ver_s = try fs_util.readFileAlloc(ta, io, ver_p, 16 * 1024);
    try testing.expect(std.mem.indexOf(u8, ver_s, "set(PACKAGE_VERSION 0.80.1)") != null);

    try publishLocalPrefabModule(
        gpa,
        io,
        prefab_out,
        "arm64-v8a",
        "react-native-nitro-modules",
        "NitroModules",
        "/tmp/libNitroModules.so",
        "/tmp/headers/nitromodules",
    );
    const nitro_p = try fs_util.path.join(ta, &.{
        prefab_out,
        "arm64-v8a/prefab/lib/aarch64-linux-android/cmake/react-native-nitro-modules/react-native-nitro-modulesConfig.cmake",
    });
    const nitro_s = try fs_util.readFileAlloc(ta, io, nitro_p, 16 * 1024);
    try testing.expect(std.mem.indexOf(u8, nitro_s, "add_library(react-native-nitro-modules::NitroModules SHARED IMPORTED)") != null);
    try testing.expect(std.mem.indexOf(u8, nitro_s, "IMPORTED_LOCATION \"/tmp/libNitroModules.so\"") != null);
    try testing.expect(std.mem.indexOf(u8, nitro_s, "INTERFACE_INCLUDE_DIRECTORIES \"/tmp/headers/nitromodules\"") != null);
}
