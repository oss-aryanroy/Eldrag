const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const model = @import("../model/build_model.zig");
const aar_mod = @import("aar.zig");

pub const KeyVal = struct {
    key: []const u8,
    val: []const u8,
};

pub const BuildConfigField = struct {
    type_name: []const u8,
    name: []const u8,
    value_expr: []const u8,
};

pub const LocalLibraryModule = struct {
    name: []const u8,
    namespace: []const u8,
    manifest_path: ?[]const u8 = null,
    src_dirs: []const []const u8 = &.{}, // scanned recursively for both .kt and .java
    res_dirs: []const []const u8 = &.{},
    assets_dirs: []const []const u8 = &.{},
    jni_libs_dirs: []const []const u8 = &.{},
    has_build_config: bool = false,
    build_config_fields: []const BuildConfigField = &.{},
    extra_java_files: []const []const u8 = &.{},
    extra_kt_files: []const []const u8 = &.{},
    proguard_files: []const []const u8 = &.{},
    direct_deps: []const model.ExternalDep = &.{},
    exclude_src_prefixes: []const []const u8 = &.{},
};

pub const ManifestMergeOptions = struct {
    app_manifest_path: []const u8,
    library_manifests: []const []const u8 = &.{},
    application_id: []const u8,
    min_sdk: u32,
    target_sdk: u32,
    version_code: u32 = 1,
    version_name: []const u8 = "1.0",
    placeholders: []const KeyVal = &.{},
    output_path: []const u8,
};

const ElementBlock = struct {
    tag_name: []const u8,
    android_name: ?[]const u8,
    is_remove: bool,
    raw_xml: []const u8,
};

const ParsedManifest = struct {
    package_name: ?[]const u8,
    manifest_attrs: []const u8,
    app_attrs: []const u8,
    top_elements: []const ElementBlock,
    app_elements: []const ElementBlock,
};

pub fn mergeManifests(gpa: Allocator, io: Io, opts: ManifestMergeOptions) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const app_raw = try fs_util.readFileAlloc(a, io, opts.app_manifest_path, 4 * 1024 * 1024);
    const app_sub = try substitutePlaceholders(a, app_raw, opts.application_id, opts.placeholders);
    const app_m = try parseManifestXml(a, app_sub, null);

    var lib_manifests: std.ArrayList(ParsedManifest) = .empty;
    for (opts.library_manifests) |lm_path| {
        const lm_raw = fs_util.readFileAlloc(a, io, lm_path, 4 * 1024 * 1024) catch continue;
        const lm_pkg = aar_mod.parseManifestPackage(lm_raw);
        const lm_sub = try substitutePlaceholders(a, lm_raw, opts.application_id, opts.placeholders);
        const pm = try parseManifestXml(a, lm_sub, lm_pkg);
        try lib_manifests.append(a, pm);
    }

    // Track explicit tools:node="remove" directives from app manifest
    var removed_top = std.StringHashMap(void).init(a);
    var removed_app = std.StringHashMap(void).init(a);
    for (app_m.top_elements) |el| {
        if (el.is_remove) {
            try removed_top.put(try elementKey(a, el), {});
        }
    }
    for (app_m.app_elements) |el| {
        if (el.is_remove) {
            try removed_app.put(try elementKey(a, el), {});
        }
    }

    // Collect merged xmlns declarations for root <manifest>
    var root_attrs: std.ArrayList(u8) = .empty;
    const base_attrs = try stripAttr(a, app_m.manifest_attrs, "package");
    try root_attrs.appendSlice(a, std.mem.trim(u8, base_attrs, " \t\r\n"));
    if (std.mem.indexOf(u8, root_attrs.items, "xmlns:android=") == null) {
        try appendSpaceIfNeeded(a, &root_attrs);
        try root_attrs.appendSlice(a, "xmlns:android=\"http://schemas.android.com/apk/res/android\"");
    }
    if (std.mem.indexOf(u8, root_attrs.items, "xmlns:tools=") == null) {
        try appendSpaceIfNeeded(a, &root_attrs);
        try root_attrs.appendSlice(a, "xmlns:tools=\"http://schemas.android.com/tools\"");
    }
    for (lib_manifests.items) |lm| {
        try appendMissingXmlns(a, &root_attrs, lm.manifest_attrs);
    }
    try appendSpaceIfNeeded(a, &root_attrs);
    try root_attrs.appendSlice(a, try std.fmt.allocPrint(a, "package=\"{s}\"", .{opts.application_id}));
    if (std.mem.indexOf(u8, root_attrs.items, "android:versionCode=") == null) {
        try appendSpaceIfNeeded(a, &root_attrs);
        try root_attrs.appendSlice(a, try std.fmt.allocPrint(a, "android:versionCode=\"{d}\"", .{opts.version_code}));
    }
    if (std.mem.indexOf(u8, root_attrs.items, "android:versionName=") == null) {
        try appendSpaceIfNeeded(a, &root_attrs);
        try root_attrs.appendSlice(a, try std.fmt.allocPrint(a, "android:versionName=\"{s}\"", .{opts.version_name}));
    }

    // Deduplicate top-level elements (uses-permission, queries, etc.)
    var seen_top = std.StringHashMap(void).init(a);
    var merged_top: std.ArrayList([]const u8) = .empty;
    for (app_m.top_elements) |el| {
        if (std.mem.eql(u8, el.tag_name, "uses-sdk") or el.is_remove) continue;
        const k = try elementKey(a, el);
        if (!seen_top.contains(k)) {
            try seen_top.put(k, {});
            try merged_top.append(a, el.raw_xml);
        }
    }
    for (lib_manifests.items) |lm| {
        for (lm.top_elements) |el| {
            if (std.mem.eql(u8, el.tag_name, "uses-sdk") or el.is_remove) continue;
            const k = try elementKey(a, el);
            if (removed_top.contains(k) or seen_top.contains(k)) continue;
            try seen_top.put(k, {});
            try merged_top.append(a, el.raw_xml);
        }
    }

    // Merge <application> attributes (app wins; pick up missing e.g. appComponentFactory, usesCleartextTraffic)
    var app_attr_buf: std.ArrayList(u8) = .empty;
    try app_attr_buf.appendSlice(a, std.mem.trim(u8, app_m.app_attrs, " \t\r\n"));
    for (lib_manifests.items) |lm| {
        for ([_][]const u8{ "android:appComponentFactory", "android:usesCleartextTraffic" }) |attr_name| {
            if (findAttr(lm.app_attrs, attr_name)) |val| {
                if (findAttr(app_attr_buf.items, attr_name) == null) {
                    try appendSpaceIfNeeded(a, &app_attr_buf);
                    try app_attr_buf.appendSlice(a, try std.fmt.allocPrint(a, "{s}=\"{s}\"", .{ attr_name, val }));
                }
            }
        }
    }

    // Merge <application> child elements (app wins; merge child nodes like <meta-data> on duplicate components)
    var seen_app = std.StringHashMap(usize).init(a);
    var merged_app: std.ArrayList([]const u8) = .empty;
    for (app_m.app_elements) |el| {
        if (el.is_remove) continue;
        const k = try elementKey(a, el);
        if (seen_app.get(k)) |existing_idx| {
            merged_app.items[existing_idx] = try mergeElementChildren(a, merged_app.items[existing_idx], el.tag_name, el.raw_xml);
        } else {
            try seen_app.put(k, merged_app.items.len);
            try merged_app.append(a, el.raw_xml);
        }
    }
    for (lib_manifests.items) |lm| {
        for (lm.app_elements) |el| {
            if (el.is_remove) continue;
            const k = try elementKey(a, el);
            if (removed_app.contains(k)) continue;
            if (seen_app.get(k)) |existing_idx| {
                merged_app.items[existing_idx] = try mergeElementChildren(a, merged_app.items[existing_idx], el.tag_name, el.raw_xml);
            } else {
                try seen_app.put(k, merged_app.items.len);
                try merged_app.append(a, el.raw_xml);
            }
        }
    }
    for (merged_app.items) |*raw_item| {
        raw_item.* = try stripRemovedChildren(a, raw_item.*);
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    try out.appendSlice(a, "<manifest ");
    try out.appendSlice(a, root_attrs.items);
    try out.appendSlice(a, ">\n");
    try out.appendSlice(a, try std.fmt.allocPrint(
        a,
        "    <uses-sdk android:minSdkVersion=\"{d}\" android:targetSdkVersion=\"{d}\" />\n",
        .{ opts.min_sdk, opts.target_sdk },
    ));
    for (merged_top.items) |xml| {
        try out.appendSlice(a, "    ");
        try out.appendSlice(a, xml);
        try out.append(a, '\n');
    }
    if (app_attr_buf.items.len > 0) {
        try out.appendSlice(a, "    <application ");
        try out.appendSlice(a, app_attr_buf.items);
        try out.appendSlice(a, ">\n");
    } else {
        try out.appendSlice(a, "    <application>\n");
    }
    for (merged_app.items) |xml| {
        try out.appendSlice(a, "        ");
        try out.appendSlice(a, xml);
        try out.append(a, '\n');
    }
    try out.appendSlice(a, "    </application>\n</manifest>\n");

    try fs_util.writeFileAtomic(gpa, io, opts.output_path, out.items);
}

/// Stands in for the Crashlytics Gradle plugin: without this string the SDK throws at
/// app startup. The all-zero ID is what the plugin emits when no mapping is uploaded.
// ponytail: no mapping/native-symbol upload to Crashlytics; generate a real ID when that lands.
pub const crashlytics_values_xml =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<resources xmlns:tools="http://schemas.android.com/tools" tools:keep="@string/com.google.firebase.crashlytics.mapping_file_id">
    \\    <string name="com.google.firebase.crashlytics.mapping_file_id" translatable="false">00000000000000000000000000000000</string>
    \\</resources>
    \\
;

pub fn generateGoogleServicesXml(
    gpa: Allocator,
    io: Io,
    google_services_json_path: []const u8,
    application_id: []const u8,
    output_values_xml_path: []const u8,
) !bool {
    const raw = fs_util.readFileAlloc(gpa, io, google_services_json_path, 4 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer gpa.free(raw);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidGoogleServicesJson,
    };
    const proj_info = switch (root.get("project_info") orelse return error.InvalidGoogleServicesJson) {
        .object => |o| o,
        else => return error.InvalidGoogleServicesJson,
    };
    const clients = switch (root.get("client") orelse return error.InvalidGoogleServicesJson) {
        .array => |ar| ar,
        else => return error.InvalidGoogleServicesJson,
    };

    var matched_client: ?std.json.ObjectMap = null;
    for (clients.items) |ci| {
        if (ci != .object) continue;
        const cinfo = ci.object.get("client_info") orelse continue;
        if (cinfo != .object) continue;
        const aci = cinfo.object.get("android_client_info") orelse continue;
        if (aci != .object) continue;
        if (jsonGetStr(aci.object, "package_name")) |pkg| {
            if (std.mem.eql(u8, pkg, application_id)) {
                matched_client = ci.object;
                break;
            }
        }
    }
    const client_obj = matched_client orelse return error.GoogleServicesPackageMismatch;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n");

    if (jsonGetStr(proj_info, "project_number")) |v| {
        try appendXmlStringRes(&buf, gpa, "gcm_defaultSenderId", v);
    }
    if (jsonGetStr(proj_info, "firebase_url")) |v| {
        try appendXmlStringRes(&buf, gpa, "firebase_database_url", v);
    }
    if (proj_info.get("project_id")) |pv| {
        if (pv == .string) try appendXmlStringRes(&buf, gpa, "project_id", pv.string);
    }
    if (jsonGetStr(proj_info, "storage_bucket")) |v| {
        try appendXmlStringRes(&buf, gpa, "google_storage_bucket", v);
    }

    if (client_obj.get("client_info")) |civ| {
        if (civ == .object) {
            if (jsonGetStr(civ.object, "mobilesdk_app_id")) |app_id| {
                try appendXmlStringRes(&buf, gpa, "google_app_id", app_id);
            }
        }
    }
    if (client_obj.get("api_key")) |akv| {
        if (akv == .array and akv.array.items.len > 0 and akv.array.items[0] == .object) {
            if (jsonGetStr(akv.array.items[0].object, "current_key")) |key| {
                try appendXmlStringRes(&buf, gpa, "google_api_key", key);
                try appendXmlStringRes(&buf, gpa, "google_crash_reporting_api_key", key);
            }
        }
    }

    try buf.appendSlice(gpa, "</resources>\n");
    try fs_util.writeFileAtomic(gpa, io, output_values_xml_path, buf.items);
    return true;
}

pub fn generateBuildConfig(
    gpa: Allocator,
    io: Io,
    output_src_root: []const u8,
    package_name: []const u8,
    application_id: []const u8,
    build_type: []const u8,
    debug: bool,
    version_code: u32,
    version_name: []const u8,
    extra_fields: []const BuildConfigField,
) ![]u8 {
    const pkg_rel = try gpa.dupe(u8, package_name);
    defer gpa.free(pkg_rel);
    std.mem.replaceScalar(u8, pkg_rel, '.', '/');

    const out_path = try fs_util.path.join(gpa, &.{ output_src_root, pkg_rel, "BuildConfig.java" });
    errdefer gpa.free(out_path);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    const hdr = try std.fmt.allocPrint(gpa,
        \\/** Automatically generated file by Eldrag. DO NOT MODIFY */
        \\package {s};
        \\
        \\public final class BuildConfig {{
        \\  public static final boolean DEBUG = Boolean.parseBoolean("{s}");
        \\  public static final String APPLICATION_ID = "{s}";
        \\  public static final String BUILD_TYPE = "{s}";
        \\  public static final int VERSION_CODE = {d};
        \\  public static final String VERSION_NAME = "{s}";
        \\
    , .{
        package_name,
        if (debug) "true" else "false",
        application_id,
        build_type,
        version_code,
        version_name,
    });
    defer gpa.free(hdr);
    try buf.appendSlice(gpa, hdr);

    if (!std.mem.eql(u8, package_name, application_id)) {
        var has_lpn = false;
        for (extra_fields) |ef| {
            if (std.mem.eql(u8, ef.name, "LIBRARY_PACKAGE_NAME")) {
                has_lpn = true;
                break;
            }
        }
        if (!has_lpn) {
            const lpn_line = try std.fmt.allocPrint(gpa, "  public static final String LIBRARY_PACKAGE_NAME = \"{s}\";\n", .{package_name});
            defer gpa.free(lpn_line);
            try buf.appendSlice(gpa, lpn_line);
        }
    }

    for (extra_fields) |ef| {
        const line = try std.fmt.allocPrint(gpa, "  public static final {s} {s} = {s};\n", .{
            ef.type_name, ef.name, ef.value_expr,
        });
        defer gpa.free(line);
        try buf.appendSlice(gpa, line);
    }
    try buf.appendSlice(gpa, "}\n");

    try fs_util.writeFileAtomic(gpa, io, out_path, buf.items);
    return out_path;
}

fn appendXmlStringRes(buf: *std.ArrayList(u8), gpa: Allocator, name: []const u8, val: []const u8) !void {
    const line = try std.fmt.allocPrint(gpa, "    <string name=\"{s}\" translatable=\"false\">{s}</string>\n", .{ name, val });
    defer gpa.free(line);
    try buf.appendSlice(gpa, line);
}

fn jsonGetStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn substitutePlaceholders(
    a: Allocator,
    raw: []const u8,
    application_id: []const u8,
    extra: []const KeyVal,
) ![]const u8 {
    if (std.mem.indexOf(u8, raw, "${") == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (i + 1 < raw.len and raw[i] == '$' and raw[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 2, '}')) |end_b| {
                const key = raw[i + 2 .. end_b];
                if (std.mem.eql(u8, key, "applicationId")) {
                    try out.appendSlice(a, application_id);
                    i = end_b + 1;
                    continue;
                }
                var replaced = false;
                for (extra) |kv| {
                    if (std.mem.eql(u8, key, kv.key)) {
                        try out.appendSlice(a, kv.val);
                        i = end_b + 1;
                        replaced = true;
                        break;
                    }
                }
                if (replaced) continue;
            }
        }
        try out.append(a, raw[i]);
        i += 1;
    }
    return out.items;
}

fn parseManifestXml(
    a: Allocator,
    xml_in: []const u8,
    fallback_pkg: ?[]const u8,
) !ParsedManifest {
    const xml = try stripCommentsAndPi(a, xml_in);
    const pkg = aar_mod.parseManifestPackage(xml) orelse fallback_pkg;

    const m_open = std.mem.indexOf(u8, xml, "<manifest") orelse {
        return .{
            .package_name = pkg,
            .manifest_attrs = "",
            .app_attrs = "",
            .top_elements = &.{},
            .app_elements = &.{},
        };
    };
    const m_gt = std.mem.indexOfScalarPos(u8, xml, m_open, '>') orelse return .{
        .package_name = pkg,
        .manifest_attrs = "",
        .app_attrs = "",
        .top_elements = &.{},
        .app_elements = &.{},
    };
    const manifest_attrs = std.mem.trim(u8, xml[m_open + "<manifest".len .. m_gt], " \t\r\n");

    const m_close = std.mem.lastIndexOf(u8, xml, "</manifest>") orelse xml.len;
    const m_body = if (m_gt + 1 < m_close) xml[m_gt + 1 .. m_close] else "";

    var top_els: std.ArrayList(ElementBlock) = .empty;
    var app_els: std.ArrayList(ElementBlock) = .empty;
    var app_attrs: []const u8 = "";

    var i: usize = 0;
    while (findNextElementSpan(m_body, i)) |span| {
        i = span.end;
        const elem_xml = m_body[span.start..span.end];
        if (std.mem.eql(u8, span.tag_name, "application")) {
            const first_gt = std.mem.indexOfScalar(u8, elem_xml, '>') orelse continue;
            const raw_attr = elem_xml["<application".len..first_gt];
            app_attrs = if (std.mem.endsWith(u8, raw_attr, "/"))
                std.mem.trim(u8, raw_attr[0 .. raw_attr.len - 1], " \t\r\n")
            else
                std.mem.trim(u8, raw_attr, " \t\r\n");

            if (!span.self_closing) {
                const close_pos = std.mem.lastIndexOf(u8, elem_xml, "</application>") orelse elem_xml.len;
                const app_body = if (first_gt + 1 < close_pos) elem_xml[first_gt + 1 .. close_pos] else "";
                var j: usize = 0;
                while (findNextElementSpan(app_body, j)) |sub| {
                    j = sub.end;
                    const raw_sub = app_body[sub.start..sub.end];
                    const expanded = if (pkg) |p| try expandLeadingDotNames(a, raw_sub, p) else raw_sub;
                    try app_els.append(a, makeElementBlock(sub.tag_name, expanded));
                }
            }
        } else {
            try top_els.append(a, makeElementBlock(span.tag_name, elem_xml));
        }
    }

    return .{
        .package_name = pkg,
        .manifest_attrs = manifest_attrs,
        .app_attrs = app_attrs,
        .top_elements = top_els.items,
        .app_elements = app_els.items,
    };
}

const ElemSpan = struct {
    start: usize,
    end: usize,
    tag_name: []const u8,
    self_closing: bool,
};

fn findNextElementSpan(src: []const u8, from: usize) ?ElemSpan {
    var i = from;
    while (i < src.len) {
        const lt = std.mem.indexOfScalarPos(u8, src, i, '<') orelse return null;
        if (lt + 1 >= src.len) return null;
        if (src[lt + 1] == '/') {
            const gt = std.mem.indexOfScalarPos(u8, src, lt + 2, '>') orelse return null;
            i = gt + 1;
            continue;
        }
        const gt = findTagGt(src, lt + 1) orelse return null;
        const inner = std.mem.trim(u8, src[lt + 1 .. gt], " \t\r\n");
        const self_closing = inner.len > 0 and inner[inner.len - 1] == '/';
        var ne: usize = 0;
        const body = if (self_closing) inner[0 .. inner.len - 1] else inner;
        while (ne < body.len and !std.ascii.isWhitespace(body[ne])) : (ne += 1) {}
        const tag_name = body[0..ne];

        if (self_closing) {
            return .{ .start = lt, .end = gt + 1, .tag_name = tag_name, .self_closing = true };
        }

        // Balance nested tags of same name
        var depth: usize = 1;
        var scan = gt + 1;
        while (scan < src.len and depth > 0) {
            const nlt = std.mem.indexOfScalarPos(u8, src, scan, '<') orelse break;
            if (nlt + 1 >= src.len) break;
            const ngt = findTagGt(src, nlt + 1) orelse break;
            const n_inner = std.mem.trim(u8, src[nlt + 1 .. ngt], " \t\r\n");
            if (n_inner.len > 0 and n_inner[0] == '/') {
                const cname = std.mem.trim(u8, n_inner[1..], " \t\r\n");
                if (std.mem.eql(u8, cname, tag_name)) {
                    depth -= 1;
                    if (depth == 0) {
                        return .{ .start = lt, .end = ngt + 1, .tag_name = tag_name, .self_closing = false };
                    }
                }
            } else {
                const n_sc = n_inner.len > 0 and n_inner[n_inner.len - 1] == '/';
                var cne: usize = 0;
                const nb = if (n_sc) n_inner[0 .. n_inner.len - 1] else n_inner;
                while (cne < nb.len and !std.ascii.isWhitespace(nb[cne])) : (cne += 1) {}
                if (!n_sc and std.mem.eql(u8, nb[0..cne], tag_name)) {
                    depth += 1;
                }
            }
            scan = ngt + 1;
        }
        return .{ .start = lt, .end = src.len, .tag_name = tag_name, .self_closing = false };
    }
    return null;
}

fn findTagGt(src: []const u8, start: usize) ?usize {
    var quote: ?u8 = null;
    var i = start;
    while (i < src.len) : (i += 1) {
        if (quote) |q| {
            if (src[i] == q) quote = null;
        } else {
            if (src[i] == '"' or src[i] == '\'') quote = src[i] else if (src[i] == '>') return i;
        }
    }
    return null;
}

fn stripCommentsAndPi(a: Allocator, xml: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < xml.len) {
        if (std.mem.startsWith(u8, xml[i..], "<!--")) {
            if (std.mem.indexOfPos(u8, xml, i + 4, "-->")) |ec| {
                i = ec + 3;
                continue;
            }
            break;
        }
        if (std.mem.startsWith(u8, xml[i..], "<?")) {
            if (std.mem.indexOfPos(u8, xml, i + 2, "?>")) |ep| {
                i = ep + 2;
                continue;
            }
            break;
        }
        try out.append(a, xml[i]);
        i += 1;
    }
    return out.items;
}

fn makeElementBlock(tag_name: []const u8, raw_xml: []const u8) ElementBlock {
    const gt = findTagGt(raw_xml, 1) orelse raw_xml.len;
    const head = raw_xml[0..gt];
    const aname = findAttr(head, "android:name");
    const is_rm = if (findAttr(head, "tools:node")) |tn| std.mem.eql(u8, tn, "remove") else false;
    return .{
        .tag_name = tag_name,
        .android_name = aname,
        .is_remove = is_rm,
        .raw_xml = raw_xml,
    };
}

fn elementKey(a: Allocator, el: ElementBlock) ![]const u8 {
    if (el.android_name) |an| {
        return std.fmt.allocPrint(a, "{s}::{s}", .{ el.tag_name, an });
    }
    return std.fmt.allocPrint(a, "{s}::raw::{s}", .{ el.tag_name, std.mem.trim(u8, el.raw_xml, " \t\r\n") });
}

fn mergeElementChildren(
    a: Allocator,
    existing_xml: []const u8,
    tag_name: []const u8,
    incoming_xml: []const u8,
) ![]const u8 {
    const in_gt = findTagGt(incoming_xml, 1) orelse return existing_xml;
    const in_head = std.mem.trimEnd(u8, incoming_xml[0..in_gt], " \t\r\n");
    if (in_head.len > 0 and in_head[in_head.len - 1] == '/') return existing_xml;

    const close_tag = try std.fmt.allocPrint(a, "</{s}>", .{tag_name});
    const in_close = std.mem.lastIndexOf(u8, incoming_xml, close_tag) orelse return existing_xml;
    if (in_gt + 1 >= in_close) return existing_xml;
    const in_body = incoming_xml[in_gt + 1 .. in_close];

    const ex_gt = findTagGt(existing_xml, 1) orelse return existing_xml;
    const ex_head = std.mem.trimEnd(u8, existing_xml[0..ex_gt], " \t\r\n");
    const ex_sc = ex_head.len > 0 and ex_head[ex_head.len - 1] == '/';

    var seen_children = std.StringHashMap(void).init(a);
    var ex_close: usize = existing_xml.len;
    if (!ex_sc) {
        ex_close = std.mem.lastIndexOf(u8, existing_xml, close_tag) orelse return existing_xml;
        if (ex_gt + 1 < ex_close) {
            const ex_body = existing_xml[ex_gt + 1 .. ex_close];
            var j: usize = 0;
            while (findNextElementSpan(ex_body, j)) |sub| {
                j = sub.end;
                const sub_el = makeElementBlock(sub.tag_name, ex_body[sub.start..sub.end]);
                try seen_children.put(try elementKey(a, sub_el), {});
            }
        }
    }

    var to_append: std.ArrayList([]const u8) = .empty;
    var k: usize = 0;
    while (findNextElementSpan(in_body, k)) |sub| {
        k = sub.end;
        const sub_xml = in_body[sub.start..sub.end];
        const sub_el = makeElementBlock(sub.tag_name, sub_xml);
        if (sub_el.is_remove) continue;
        const ck = try elementKey(a, sub_el);
        if (seen_children.contains(ck)) continue;
        try seen_children.put(ck, {});
        try to_append.append(a, sub_xml);
    }

    if (to_append.items.len == 0) return existing_xml;

    var out: std.ArrayList(u8) = .empty;
    if (ex_sc) {
        const open_no_slash = std.mem.trimEnd(u8, ex_head[0 .. ex_head.len - 1], " \t\r\n");
        try out.appendSlice(a, open_no_slash);
        try out.appendSlice(a, ">\n");
        for (to_append.items) |child| {
            try out.appendSlice(a, "            ");
            try out.appendSlice(a, child);
            try out.append(a, '\n');
        }
        try out.appendSlice(a, "        ");
        try out.appendSlice(a, close_tag);
    } else {
        try out.appendSlice(a, existing_xml[0..ex_close]);
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(a, '\n');
        }
        for (to_append.items) |child| {
            try out.appendSlice(a, "            ");
            try out.appendSlice(a, child);
            try out.append(a, '\n');
        }
        try out.appendSlice(a, existing_xml[ex_close..]);
    }
    return out.items;
}

fn stripRemovedChildren(a: Allocator, elem_xml: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, elem_xml, "tools:node") == null) return elem_xml;
    const gt = findTagGt(elem_xml, 1) orelse return elem_xml;
    const head = std.mem.trimEnd(u8, elem_xml[0..gt], " \t\r\n");
    if (head.len > 0 and head[head.len - 1] == '/') return elem_xml;

    const first_span = findNextElementSpan(elem_xml, 0) orelse return elem_xml;
    const close_tag = try std.fmt.allocPrint(a, "</{s}>", .{first_span.tag_name});
    const close_pos = std.mem.lastIndexOf(u8, elem_xml, close_tag) orelse return elem_xml;
    if (gt + 1 >= close_pos) return elem_xml;

    const body = elem_xml[gt + 1 .. close_pos];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, elem_xml[0 .. gt + 1]);
    var pos: usize = 0;
    var removed_any = false;
    while (findNextElementSpan(body, pos)) |sub| {
        const sub_el = makeElementBlock(sub.tag_name, body[sub.start..sub.end]);
        if (sub_el.is_remove) {
            removed_any = true;
        } else {
            try out.appendSlice(a, body[pos..sub.end]);
        }
        pos = sub.end;
    }
    if (!removed_any) return elem_xml;
    try out.appendSlice(a, body[pos..]);
    try out.appendSlice(a, elem_xml[close_pos..]);
    return out.items;
}

fn expandLeadingDotNames(a: Allocator, xml: []const u8, pkg: []const u8) ![]const u8 {
    var out = xml;
    for ([_][]const u8{ "android:name=\".", "android:name='." }) |pat| {
        if (std.mem.indexOf(u8, out, pat) == null) continue;
        const quote = pat[pat.len - 1];
        var buf: std.ArrayList(u8) = .empty;
        var pos: usize = 0;
        const prefix = pat[0 .. pat.len - 1]; // android:name="
        while (std.mem.indexOfPos(u8, out, pos, pat)) |hit| {
            try buf.appendSlice(a, out[pos..hit]);
            try buf.appendSlice(a, prefix);
            try buf.appendSlice(a, pkg);
            try buf.append(a, '.');
            pos = hit + pat.len;
            _ = quote;
        }
        try buf.appendSlice(a, out[pos..]);
        out = buf.items;
    }
    return out;
}

fn findAttr(head: []const u8, attr: []const u8) ?[]const u8 {
    for ([_]u8{ '"', '\'' }) |q| {
        var idx: usize = 0;
        while (std.mem.indexOfPos(u8, head, idx, attr)) |hit| {
            const after = hit + attr.len;
            const prev_ok = hit == 0 or std.ascii.isWhitespace(head[hit - 1]);
            if (prev_ok and after + 1 < head.len and head[after] == '=' and head[after + 1] == q) {
                const start = after + 2;
                const end = std.mem.indexOfScalarPos(u8, head, start, q) orelse break;
                return head[start..end];
            }
            idx = after;
        }
    }
    return null;
}

fn stripAttr(a: Allocator, head: []const u8, attr: []const u8) ![]const u8 {
    var cur = head;
    for ([_]u8{ '"', '\'' }) |q| {
        const needle_eq = try std.fmt.allocPrint(a, "{s}={c}", .{ attr, q });
        if (std.mem.indexOf(u8, cur, needle_eq)) |hit| {
            const start = hit + needle_eq.len;
            if (std.mem.indexOfScalarPos(u8, cur, start, q)) |end_q| {
                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(a, cur[0..hit]);
                try buf.appendSlice(a, cur[end_q + 1 ..]);
                cur = buf.items;
            }
        }
    }
    return cur;
}

fn appendMissingXmlns(a: Allocator, dest: *std.ArrayList(u8), src_attrs: []const u8) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src_attrs, pos, "xmlns:")) |hit| {
        const eq = std.mem.indexOfScalarPos(u8, src_attrs, hit, '=') orelse break;
        const decl_name = std.mem.trim(u8, src_attrs[hit..eq], " \t");
        if (eq + 1 >= src_attrs.len) break;
        const q = src_attrs[eq + 1];
        if (q != '"' and q != '\'') {
            pos = eq + 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, src_attrs, eq + 2, q) orelse break;
        if (std.mem.indexOf(u8, dest.items, decl_name) == null) {
            try appendSpaceIfNeeded(a, dest);
            try dest.appendSlice(a, src_attrs[hit .. close + 1]);
        }
        pos = close + 1;
    }
}

fn appendSpaceIfNeeded(a: Allocator, buf: *std.ArrayList(u8)) !void {
    if (buf.items.len > 0 and !std.ascii.isWhitespace(buf.items[buf.items.len - 1])) {
        try buf.append(a, ' ');
    }
}

test "mergeManifests combines permissions/providers, expands dots, substitutes applicationId, and writes google-services XML" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const app_m = try fs_util.path.join(gpa, &.{ base, "app", "AndroidManifest.xml" });
    defer gpa.free(app_m);
    try fs_util.writeFileAtomic(gpa, io, app_m,
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android">
        \\  <uses-permission android:name="android.permission.INTERNET" />
        \\  <application android:name=".MainApplication" android:label="Demo">
        \\    <activity android:name=".MainActivity" android:exported="true" />
        \\  </application>
        \\</manifest>
    );

    const lib_m = try fs_util.path.join(gpa, &.{ base, "lib", "AndroidManifest.xml" });
    defer gpa.free(lib_m);
    try fs_util.writeFileAtomic(gpa, io, lib_m,
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.lib.net">
        \\  <uses-permission android:name="android.permission.INTERNET" />
        \\  <uses-permission android:name="android.permission.CAMERA" />
        \\  <application>
        \\    <provider android:name=".InitProvider" android:authorities="${applicationId}.init" />
        \\  </application>
        \\</manifest>
    );

    const merged_out = try fs_util.path.join(gpa, &.{ base, "out", "AndroidManifest.xml" });
    defer gpa.free(merged_out);

    try mergeManifests(gpa, io, .{
        .app_manifest_path = app_m,
        .library_manifests = &.{lib_m},
        .application_id = "com.ex.app",
        .min_sdk = 24,
        .target_sdk = 36,
        .output_path = merged_out,
    });

    const merged = try fs_util.readFileAlloc(gpa, io, merged_out, 1024 * 1024);
    defer gpa.free(merged);

    try testing.expect(std.mem.indexOf(u8, merged, "package=\"com.ex.app\"") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "android:minSdkVersion=\"24\"") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "android.permission.CAMERA") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "com.lib.net.InitProvider") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "com.ex.app.init") != null);

    // Check INTERNET wasn't duplicated
    const first_net = std.mem.indexOf(u8, merged, "android.permission.INTERNET").?;
    try testing.expect(std.mem.indexOfPos(u8, merged, first_net + 10, "android.permission.INTERNET") == null);

    // Check google-services.json conversion
    const gs_json = try fs_util.path.join(gpa, &.{ base, "google-services.json" });
    defer gpa.free(gs_json);
    try fs_util.writeFileAtomic(gpa, io, gs_json,
        \\{
        \\  "project_info": { "project_number": "12345", "project_id": "demo-id", "storage_bucket": "demo.appspot.com" },
        \\  "client": [
        \\    {
        \\      "client_info": { "mobilesdk_app_id": "1:12345:android:abc", "android_client_info": { "package_name": "com.ex.app" } },
        \\      "api_key": [{ "current_key": "AIzaDemo" }]
        \\    }
        \\  ]
        \\}
    );
    const gs_xml = try fs_util.path.join(gpa, &.{ base, "gs_res", "values", "values.xml" });
    defer gpa.free(gs_xml);
    const ok = try generateGoogleServicesXml(gpa, io, gs_json, "com.ex.app", gs_xml);
    try testing.expect(ok);
    const gs_out = try fs_util.readFileAlloc(gpa, io, gs_xml, 64 * 1024);
    defer gpa.free(gs_out);
    try testing.expect(std.mem.indexOf(u8, gs_out, "AIzaDemo") != null);
    try testing.expect(std.mem.indexOf(u8, gs_out, "demo-id") != null);
}

test "mergeManifests merges child meta-data across duplicate InitializationProvider entries" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const app_m = try fs_util.path.join(gpa, &.{ base, "app", "AndroidManifest.xml" });
    defer gpa.free(app_m);
    try fs_util.writeFileAtomic(gpa, io, app_m,
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android">
        \\  <application android:label="Demo">
        \\    <activity android:name=".MainActivity" android:exported="true" />
        \\  </application>
        \\</manifest>
    );

    const lib1 = try fs_util.path.join(gpa, &.{ base, "lib1", "AndroidManifest.xml" });
    defer gpa.free(lib1);
    try fs_util.writeFileAtomic(gpa, io, lib1,
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="androidx.emoji2">
        \\  <application>
        \\    <provider android:name="androidx.startup.InitializationProvider" android:authorities="${applicationId}.androidx-startup" android:exported="false">
        \\      <meta-data android:name="androidx.emoji2.text.EmojiCompatInitializer" android:value="androidx.startup" />
        \\    </provider>
        \\  </application>
        \\</manifest>
    );

    const lib2 = try fs_util.path.join(gpa, &.{ base, "lib2", "AndroidManifest.xml" });
    defer gpa.free(lib2);
    try fs_util.writeFileAtomic(gpa, io, lib2,
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="androidx.lifecycle.process">
        \\  <application>
        \\    <provider android:name="androidx.startup.InitializationProvider" android:authorities="${applicationId}.androidx-startup" android:exported="false">
        \\      <meta-data android:name="androidx.lifecycle.ProcessLifecycleInitializer" android:value="androidx.startup" />
        \\    </provider>
        \\  </application>
        \\</manifest>
    );

    const lib3 = try fs_util.path.join(gpa, &.{ base, "lib3", "AndroidManifest.xml" });
    defer gpa.free(lib3);
    try fs_util.writeFileAtomic(gpa, io, lib3,
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="androidx.profileinstaller">
        \\  <application>
        \\    <provider android:name="androidx.startup.InitializationProvider" android:authorities="${applicationId}.androidx-startup" android:exported="false">
        \\      <meta-data android:name="androidx.profileinstaller.ProfileInstallerInitializer" android:value="androidx.startup" />
        \\      <meta-data android:name="androidx.emoji2.text.EmojiCompatInitializer" android:value="androidx.startup" />
        \\    </provider>
        \\  </application>
        \\</manifest>
    );

    const merged_out = try fs_util.path.join(gpa, &.{ base, "out", "AndroidManifest.xml" });
    defer gpa.free(merged_out);

    try mergeManifests(gpa, io, .{
        .app_manifest_path = app_m,
        .library_manifests = &.{ lib1, lib2, lib3 },
        .application_id = "com.ex.app",
        .min_sdk = 29,
        .target_sdk = 36,
        .output_path = merged_out,
    });

    const merged = try fs_util.readFileAlloc(gpa, io, merged_out, 1024 * 1024);
    defer gpa.free(merged);

    // Only one InitializationProvider element, containing all three unique meta-data initializers.
    const first_prov = std.mem.indexOf(u8, merged, "androidx.startup.InitializationProvider").?;
    try testing.expect(std.mem.indexOfPos(u8, merged, first_prov + 20, "androidx.startup.InitializationProvider") == null);
    try testing.expect(std.mem.indexOf(u8, merged, "androidx.emoji2.text.EmojiCompatInitializer") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "androidx.lifecycle.ProcessLifecycleInitializer") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "androidx.profileinstaller.ProfileInstallerInitializer") != null);
    const first_emoji = std.mem.indexOf(u8, merged, "androidx.emoji2.text.EmojiCompatInitializer").?;
    try testing.expect(std.mem.indexOfPos(u8, merged, first_emoji + 20, "androidx.emoji2.text.EmojiCompatInitializer") == null);
}
