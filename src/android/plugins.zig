//! Native implementations of common Android Gradle ecosystem plugins:
//! - `androidx.navigation.safeargs` (Safe Args `*Directions` / `*Args` codegen)
//! - `com.google.android.libraries.mapsplatform.secrets-gradle-plugin` (secrets loader)
//! - `com.google.protobuf` (`protoc` invocation for Java / Kotlin / Lite)
//! - `com.google.android.gms.oss-licenses-plugin` (`res/raw/third_party_licenses` emitter)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const model = @import("../model/build_model.zig");
const manifest_merger = @import("manifest_merger.zig");

pub const SecretsResult = struct {
    build_config_fields: []const manifest_merger.BuildConfigField,
    placeholders: []const manifest_merger.KeyVal,
};

fn isIgnoredSecretKey(key: []const u8, ignore_list: []const []const u8) bool {
    if (std.mem.eql(u8, key, "sdk.dir") or std.mem.eql(u8, key, "ndk.dir") or std.mem.eql(u8, key, "cmake.dir")) return true;
    for (ignore_list) |pat| {
        if (std.mem.eql(u8, pat, key)) return true;
        if (std.mem.endsWith(u8, pat, ".*")) {
            if (std.mem.startsWith(u8, key, pat[0 .. pat.len - 2])) return true;
        }
    }
    return false;
}

fn loadPropsIntoMap(
    a: Allocator,
    io: Io,
    path: []const u8,
    map: *std.StringHashMap([]const u8),
) !void {
    if (!fs_util.fileExists(io, path)) return;
    const raw = fs_util.readFileAlloc(a, io, path, 2 * 1024 * 1024) catch return;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '!') continue;
        const eq = std.mem.indexOfAny(u8, line, "=:") orelse continue;
        const k = std.mem.trim(u8, line[0..eq], " \t");
        const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (k.len == 0) continue;
        try map.put(try a.dupe(u8, k), try a.dupe(u8, v));
    }
}

/// Loads secrets from `default_file` overlaid by `props_file` (defaulting to
/// `local.defaults.properties` and `local.properties` / `secrets.properties`).
pub fn loadSecrets(
    a: Allocator,
    io: Io,
    project_dir: []const u8,
    root_dir: []const u8,
    props_file: ?[]const u8,
    default_file: ?[]const u8,
    ignore_list: []const []const u8,
) !SecretsResult {
    var map = std.StringHashMap([]const u8).init(a);
    const def_name = default_file orelse "local.defaults.properties";
    for ([_][]const u8{ root_dir, project_dir }) |dir| {
        try loadPropsIntoMap(a, io, try fs_util.path.join(a, &.{ dir, def_name }), &map);
    }
    if (props_file) |pf| {
        for ([_][]const u8{ root_dir, project_dir }) |dir| {
            try loadPropsIntoMap(a, io, try fs_util.path.join(a, &.{ dir, pf }), &map);
        }
    } else {
        for ([_][]const u8{ root_dir, project_dir }) |dir| {
            try loadPropsIntoMap(a, io, try fs_util.path.join(a, &.{ dir, "local.properties" }), &map);
            try loadPropsIntoMap(a, io, try fs_util.path.join(a, &.{ dir, "secrets.properties" }), &map);
        }
    }

    var bc: std.ArrayList(manifest_merger.BuildConfigField) = .empty;
    var ph: std.ArrayList(manifest_merger.KeyVal) = .empty;
    var keys: std.ArrayList([]const u8) = .empty;
    var it = map.keyIterator();
    while (it.next()) |kp| try keys.append(a, kp.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    for (keys.items) |k| {
        if (isIgnoredSecretKey(k, ignore_list)) continue;
        const v = map.get(k).?;
        const clean_name = try a.dupe(u8, k);
        for (clean_name) |*ch| {
            if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '_') ch.* = '_';
        }
        try ph.append(a, .{ .key = k, .val = v });
        try bc.append(a, .{
            .type_name = "String",
            .name = clean_name,
            .value_expr = try std.fmt.allocPrint(a, "\"{s}\"", .{try escapeJavaStr(a, v)}),
        });
    }
    return .{ .build_config_fields = bc.items, .placeholders = ph.items };
}

fn escapeJavaStr(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| switch (c) {
        '\\' => try out.appendSlice(a, "\\\\"),
        '"' => try out.appendSlice(a, "\\\""),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        else => try out.append(a, c),
    };
    return out.items;
}

const NavArg = struct {
    name: []const u8,
    arg_type: []const u8,
    default_value: ?[]const u8 = null,
    nullable: bool = false,
};

const NavAction = struct {
    id: []const u8,
    destination: ?[]const u8 = null,
    args: []const NavArg = &.{},
};

const NavDest = struct {
    id: []const u8,
    class_fqcn: []const u8,
    actions: []const NavAction = &.{},
    args: []const NavArg = &.{},
};

fn xmlAttr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, tag, i, name)) |pos| {
        const before_ok = pos == 0 or std.ascii.isWhitespace(tag[pos - 1]);
        const after = pos + name.len;
        if (before_ok and after < tag.len and tag[after] == '=') {
            const q_idx = std.mem.indexOfScalarPos(u8, tag, after + 1, '"') orelse return null;
            const end_q = std.mem.indexOfScalarPos(u8, tag, q_idx + 1, '"') orelse return null;
            return tag[q_idx + 1 .. end_q];
        }
        i = after;
    }
    return null;
}

fn stripIdPrefix(raw: []const u8) []const u8 {
    if (std.mem.startsWith(u8, raw, "@+id/")) return raw["@+id/".len..];
    if (std.mem.startsWith(u8, raw, "@id/")) return raw["@id/".len..];
    return raw;
}

fn toCamelMethod(a: Allocator, id: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var cap = false;
    for (id) |c| {
        if (c == '_' or c == '-' or c == '.') {
            cap = true;
            continue;
        }
        if (out.items.len == 0) {
            try out.append(a, std.ascii.toLower(c));
        } else if (cap) {
            try out.append(a, std.ascii.toUpper(c));
        } else {
            try out.append(a, c);
        }
        cap = false;
    }
    return if (out.items.len == 0) "action" else out.items;
}

fn javaTypeForArg(arg_type: []const u8) []const u8 {
    if (std.mem.eql(u8, arg_type, "integer") or std.mem.eql(u8, arg_type, "reference")) return "int";
    if (std.mem.eql(u8, arg_type, "long")) return "long";
    if (std.mem.eql(u8, arg_type, "float")) return "float";
    if (std.mem.eql(u8, arg_type, "boolean")) return "boolean";
    if (std.mem.eql(u8, arg_type, "string")) return "String";
    return arg_type;
}

fn bundleMethodForType(java_type: []const u8) []const u8 {
    if (std.mem.eql(u8, java_type, "int")) return "Int";
    if (std.mem.eql(u8, java_type, "long")) return "Long";
    if (std.mem.eql(u8, java_type, "float")) return "Float";
    if (std.mem.eql(u8, java_type, "boolean")) return "Boolean";
    return "String";
}

/// Generates Safe Args Java `*Directions` and `*Args` classes from `res/navigation/*.xml`.
pub fn generateSafeArgs(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    namespace: []const u8,
    res_dirs: []const []const u8,
    out_dir: []const u8,
) !usize {
    var generated: usize = 0;
    for (res_dirs) |rd| {
        const nav_dir = try fs_util.path.join(a, &.{ rd, "navigation" });
        if (!fs_util.dirExists(io, nav_dir)) continue;
        const files = try fs_util.collectFilesSorted(gpa, io, nav_dir, ".xml");
        defer fs_util.freeStringList(gpa, files);

        for (files) |rel| {
            const raw = fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ nav_dir, rel }), 2 * 1024 * 1024) catch continue;
            var dests: std.ArrayList(NavDest) = .empty;
            var cur_dest: ?NavDest = null;
            var cur_actions: std.ArrayList(NavAction) = .empty;
            var cur_args: std.ArrayList(NavArg) = .empty;
            var in_action: ?NavAction = null;
            var act_args: std.ArrayList(NavArg) = .empty;

            var pos: usize = 0;
            while (std.mem.indexOfScalarPos(u8, raw, pos, '<')) |lt| {
                const gt = std.mem.indexOfScalarPos(u8, raw, lt + 1, '>') orelse break;
                const tag = raw[lt + 1 .. gt];
                pos = gt + 1;
                if (tag.len == 0 or tag[0] == '!' or tag[0] == '?') continue;
                const self_closing = tag[tag.len - 1] == '/';
                const is_close = tag[0] == '/';
                const name_start: usize = if (is_close) 1 else 0;
                var name_end = name_start;
                while (name_end < tag.len and !std.ascii.isWhitespace(tag[name_end]) and tag[name_end] != '/') name_end += 1;
                const tname = tag[name_start..name_end];

                if (is_close) {
                    if (std.mem.eql(u8, tname, "action")) {
                        if (in_action) |*act| {
                            act.args = act_args.items;
                            try cur_actions.append(a, act.*);
                            in_action = null;
                            act_args = .empty;
                        }
                    } else if (std.mem.eql(u8, tname, "fragment") or std.mem.eql(u8, tname, "dialog") or std.mem.eql(u8, tname, "activity")) {
                        if (cur_dest) |*cd| {
                            cd.actions = cur_actions.items;
                            cd.args = cur_args.items;
                            try dests.append(a, cd.*);
                            cur_dest = null;
                            cur_actions = .empty;
                            cur_args = .empty;
                        }
                    }
                    continue;
                }

                if (std.mem.eql(u8, tname, "fragment") or std.mem.eql(u8, tname, "dialog") or std.mem.eql(u8, tname, "activity")) {
                    const id = stripIdPrefix(xmlAttr(tag, "android:id") orelse "");
                    const cls = xmlAttr(tag, "android:name") orelse "";
                    if (id.len > 0 and cls.len > 0) {
                        const d: NavDest = .{ .id = id, .class_fqcn = cls };
                        if (self_closing) {
                            try dests.append(a, d);
                        } else {
                            cur_dest = d;
                            cur_actions = .empty;
                            cur_args = .empty;
                        }
                    }
                } else if (std.mem.eql(u8, tname, "action") and cur_dest != null) {
                    const aid = stripIdPrefix(xmlAttr(tag, "android:id") orelse "");
                    const dst = if (xmlAttr(tag, "app:destination")) |d| stripIdPrefix(d) else null;
                    if (aid.len > 0) {
                        const act: NavAction = .{ .id = aid, .destination = dst };
                        if (self_closing) {
                            try cur_actions.append(a, act);
                        } else {
                            in_action = act;
                            act_args = .empty;
                        }
                    }
                } else if (std.mem.eql(u8, tname, "argument")) {
                    const aname = xmlAttr(tag, "android:name") orelse continue;
                    const atype = xmlAttr(tag, "app:argType") orelse "string";
                    const def_v = xmlAttr(tag, "android:defaultValue");
                    const nullable = if (xmlAttr(tag, "app:nullable")) |nv| std.mem.eql(u8, nv, "true") else false;
                    const arg: NavArg = .{ .name = aname, .arg_type = atype, .default_value = def_v, .nullable = nullable };
                    if (in_action != null) try act_args.append(a, arg) else if (cur_dest != null) try cur_args.append(a, arg);
                }
            }

            // Emit *Directions.java and *Args.java for each destination
            for (dests.items) |dest| {
                const dot = std.mem.lastIndexOfScalar(u8, dest.class_fqcn, '.');
                const pkg = if (dot) |d| dest.class_fqcn[0..d] else namespace;
                const simple = if (dot) |d| dest.class_fqcn[d + 1 ..] else dest.class_fqcn;
                const pkg_dir = try fs_util.path.join(a, &.{ out_dir, try pkgToPath(a, pkg) });
                try fs_util.createDirPath(io, pkg_dir);

                if (dest.actions.len > 0) {
                    var src: std.ArrayList(u8) = .empty;
                    try src.print(a, "package {s};\nimport android.os.Bundle;\nimport androidx.navigation.ActionOnlyNavDirections;\nimport androidx.navigation.NavDirections;\nimport {s}.R;\npublic class {s}Directions {{\n  private {s}Directions() {{}}\n", .{ pkg, namespace, simple, simple });
                    for (dest.actions) |act| {
                        const mname = try toCamelMethod(a, act.id);
                        try src.print(a, "  public static NavDirections {s}() {{\n    return new ActionOnlyNavDirections(R.id.{s});\n  }}\n", .{ mname, act.id });
                    }
                    try src.appendSlice(a, "}\n");
                    const path = try fs_util.path.join(a, &.{ pkg_dir, try std.fmt.allocPrint(a, "{s}Directions.java", .{simple}) });
                    try fs_util.writeFileAtomic(gpa, io, path, src.items);
                    generated += 1;
                }

                if (dest.args.len > 0) {
                    var src: std.ArrayList(u8) = .empty;
                    try src.print(a, "package {s};\nimport android.os.Bundle;\nimport androidx.navigation.NavArgs;\npublic class {s}Args implements NavArgs {{\n  private final Bundle arguments;\n  private {s}Args(Bundle arguments) {{ this.arguments = arguments; }}\n  public static {s}Args fromBundle(Bundle bundle) {{ return new {s}Args(bundle); }}\n", .{ pkg, simple, simple, simple, simple });
                    for (dest.args) |arg| {
                        const jt = javaTypeForArg(arg.arg_type);
                        const getter = try toCamelMethod(a, try std.fmt.allocPrint(a, "get_{s}", .{arg.name}));
                        const bm = bundleMethodForType(jt);
                        try src.print(a, "  public {s} {s}() {{ return arguments.get{s}(\"{s}\"); }}\n", .{ jt, getter, bm, arg.name });
                    }
                    try src.appendSlice(a, "}\n");
                    const path = try fs_util.path.join(a, &.{ pkg_dir, try std.fmt.allocPrint(a, "{s}Args.java", .{simple}) });
                    try fs_util.writeFileAtomic(gpa, io, path, src.items);
                    generated += 1;
                }
            }
        }
    }
    return generated;
}

fn pkgToPath(a: Allocator, pkg: []const u8) ![]const u8 {
    const out = try a.dupe(u8, pkg);
    std.mem.replaceScalar(u8, out, '.', '/');
    return out;
}

/// Invokes `protoc` over `.proto` files in `proto_dirs`.
pub fn generateProtobuf(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    protoc_bin: []const u8,
    proto_dirs: []const []const u8,
    out_java_dir: []const u8,
    out_kotlin_dir: ?[]const u8,
    lite: bool,
) !?[]const u8 {
    var proto_files: std.ArrayList([]const u8) = .empty;
    var inc_args: std.ArrayList([]const u8) = .empty;
    for (proto_dirs) |pd| {
        if (!fs_util.dirExists(io, pd)) continue;
        try inc_args.append(a, try std.fmt.allocPrint(a, "-I{s}", .{pd}));
        const files = try fs_util.collectFilesSorted(gpa, io, pd, ".proto");
        defer fs_util.freeStringList(gpa, files);
        for (files) |rel| try proto_files.append(a, try fs_util.path.join(a, &.{ pd, rel }));
    }
    if (proto_files.items.len == 0) return null;

    try fs_util.createDirPath(io, out_java_dir);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, protoc_bin);
    try argv.appendSlice(a, inc_args.items);
    try argv.append(a, try std.fmt.allocPrint(a, "--java_out={s}{s}", .{ if (lite) "lite:" else "", out_java_dir }));
    if (out_kotlin_dir) |okd| {
        try fs_util.createDirPath(io, okd);
        try argv.append(a, try std.fmt.allocPrint(a, "--kotlin_out={s}{s}", .{ if (lite) "lite:" else "", okd }));
    }
    try argv.appendSlice(a, proto_files.items);

    const res = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    if (!res.term.success()) {
        return try std.fmt.allocPrint(a, "{s}{s}", .{ res.stdout, res.stderr });
    }
    return null;
}

/// Generates `res/raw/third_party_licenses` and `res/raw/third_party_license_metadata`
/// for `com.google.android.gms.oss-licenses-plugin`.
pub fn generateOssLicensesResources(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    deps: []const model.ExternalDep,
    out_res_dir: []const u8,
) !void {
    const raw_dir = try fs_util.path.join(a, &.{ out_res_dir, "raw" });
    try fs_util.createDirPath(io, raw_dir);

    var licenses: std.ArrayList(u8) = .empty;
    var meta: std.ArrayList(u8) = .empty;
    for (deps) |d| {
        const start = licenses.items.len;
        const text = try std.fmt.allocPrint(a, "{s}:{s}:{s}\n", .{ d.group, d.artifact, d.version });
        try licenses.appendSlice(a, text);
        try meta.print(a, "{d}:{d} {s}:{s}\n", .{ start, text.len, d.group, d.artifact });
    }
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ raw_dir, "third_party_licenses" }), licenses.items);
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ raw_dir, "third_party_license_metadata" }), meta.items);
}

test "loadSecrets respects defaults, overrides, and ignoreList" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ base, "local.defaults.properties" }), "MAPS_KEY=DEFAULT\nAPI_URL=https://def\n");
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ base, "local.properties" }), "sdk.dir=/sdk\nMAPS_KEY=REAL\nSKIP_ME=1\n");

    const res = try loadSecrets(a, io, base, base, null, null, &.{"SKIP_ME"});
    try testing.expectEqual(@as(usize, 2), res.build_config_fields.len);
    try testing.expectEqualStrings("API_URL", res.build_config_fields[0].name);
    try testing.expectEqualStrings("MAPS_KEY", res.build_config_fields[1].name);
    try testing.expectEqualStrings("\"REAL\"", res.build_config_fields[1].value_expr);
}

test "generateSafeArgs emits Directions and Args Java sources from navigation XML" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const nav =
        \\<navigation xmlns:android="http://schemas.android.com/apk/res/android" xmlns:app="http://schemas.android.com/apk/res-auto">
        \\  <fragment android:id="@+id/homeFragment" android:name="com.demo.HomeFragment">
        \\    <action android:id="@+id/action_home_to_detail" app:destination="@id/detailFragment"/>
        \\  </fragment>
        \\  <fragment android:id="@+id/detailFragment" android:name="com.demo.DetailFragment">
        \\    <argument android:name="item_id" app:argType="integer"/>
        \\  </fragment>
        \\</navigation>
    ;
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ base, "res", "navigation", "main.xml" }), nav);
    const out = try fs_util.path.join(a, &.{ base, "gen" });
    const count = try generateSafeArgs(a, gpa, io, "com.demo", &.{try fs_util.path.join(a, &.{ base, "res" })}, out);
    try testing.expectEqual(@as(usize, 2), count);
    const dirs = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ out, "com", "demo", "HomeFragmentDirections.java" }), 8192);
    try testing.expect(std.mem.indexOf(u8, dirs, "actionHomeToDetail()") != null);
    const args = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ out, "com", "demo", "DetailFragmentArgs.java" }), 8192);
    try testing.expect(std.mem.indexOf(u8, args, "getItemId()") != null);
}

test "generateOssLicensesResources emits third_party_licenses and metadata" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const out = try fs_util.path.join(a, &.{ base, "res" });
    try generateOssLicensesResources(a, gpa, io, &.{.{ .group = "com.squareup.okhttp3", .artifact = "okhttp", .version = "4.12.0" }}, out);
    const lic = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ out, "raw", "third_party_licenses" }), 4096);
    const meta = try fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ out, "raw", "third_party_license_metadata" }), 4096);
    try testing.expect(std.mem.indexOf(u8, lic, "com.squareup.okhttp3:okhttp:4.12.0") != null);
    try testing.expect(std.mem.indexOf(u8, meta, "0:") != null);
}
