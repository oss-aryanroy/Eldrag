//! Java sources the Android build generates from the project's own files.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");

/// Runs `aidl` over every `.aidl` file under `dirs`. Returns the compiler output if one fails.
pub fn compileAidl(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    aidl_path: []const u8,
    framework_aidl: []const u8,
    dirs: []const []const u8,
    include_dirs: []const []const u8,
    out_dir: []const u8,
) !?[]const u8 {
    for (dirs) |dir| {
        if (!fs_util.dirExists(io, dir)) continue;
        const files = try fs_util.collectFilesSorted(gpa, io, dir, ".aidl");
        defer fs_util.freeStringList(gpa, files);
        for (files) |rel| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{ aidl_path, "--lang=java" });
            if (fs_util.fileExists(io, framework_aidl)) try argv.append(a, try std.fmt.allocPrint(a, "-p{s}", .{framework_aidl}));
            for (include_dirs) |inc| {
                if (fs_util.dirExists(io, inc)) try argv.append(a, try std.fmt.allocPrint(a, "-I{s}", .{inc}));
            }
            try argv.appendSlice(a, &.{ "-o", out_dir, try fs_util.path.join(a, &.{ dir, rel }) });
            try fs_util.createDirPath(io, out_dir);
            const res = try std.process.run(a, io, .{ .argv = argv.items });
            if (!res.term.success()) return if (res.stderr.len > 0) res.stderr else res.stdout;
        }
    }
    return null;
}

// ---- View binding -----------------------------------------------------------------------------

const XmlTag = struct {
    name: []const u8,
    attrs: []const u8,
    depth: u32,

    fn attr(self: XmlTag, name: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, self.attrs, i, '=')) |eq| {
            var from = eq + 1;
            while (from < self.attrs.len and std.ascii.isWhitespace(self.attrs[from])) from += 1;
            if (from >= self.attrs.len) return null;
            const quote = self.attrs[from];
            const end = std.mem.indexOfScalarPos(u8, self.attrs, from + 1, quote) orelse return null;
            if (std.mem.eql(u8, std.mem.trim(u8, self.attrs[i..eq], " \t\r\n"), name)) return self.attrs[from + 1 .. end];
            i = end + 1;
        }
        return null;
    }
};

/// The elements of a layout file, in document order.
fn xmlTags(a: Allocator, xml: []const u8) ![]const XmlTag {
    var out: std.ArrayList(XmlTag) = .empty;
    var depth: u32 = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, i, '<')) |open| {
        const rest = xml[open..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            i = (std.mem.indexOfPos(u8, xml, open + 4, "-->") orelse break) + 3;
            continue;
        }
        // The closing `>`, ignoring any inside quoted values.
        var end = open + 1;
        var quote: u8 = 0;
        while (end < xml.len) : (end += 1) {
            const c = xml[end];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '>') break;
        }
        if (end >= xml.len) break;
        i = end + 1;
        const body = xml[open + 1 .. end];
        if (body.len == 0 or body[0] == '?' or body[0] == '!') continue;
        if (body[0] == '/') {
            depth -|= 1;
            continue;
        }
        const closed = body[body.len - 1] == '/';
        const inner = if (closed) body[0 .. body.len - 1] else body;
        const name_end = std.mem.indexOfAny(u8, inner, " \t\r\n") orelse inner.len;
        try out.append(a, .{ .name = inner[0..name_end], .attrs = inner[name_end..], .depth = depth });
        if (!closed) depth += 1;
    }
    return out.items;
}

/// `activity_main` -> `ActivityMain`, or `activityMain`.
fn camel(a: Allocator, name: []const u8, upper_first: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var up = upper_first;
    for (name) |c| {
        if (c == '_' or c == '.') {
            up = out.items.len > 0 or upper_first;
            continue;
        }
        try out.append(a, if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
    return out.items;
}

fn viewClass(a: Allocator, tag: XmlTag) ![]const u8 {
    const name = if (std.mem.eql(u8, tag.name, "view")) tag.attr("class") orelse "View" else tag.name;
    if (std.mem.indexOfScalar(u8, name, '.') != null) return std.mem.replaceOwned(u8, a, name, "$", ".");
    for ([_][]const u8{ "View", "ViewGroup", "ViewStub", "SurfaceView", "TextureView" }) |v| {
        if (std.mem.eql(u8, name, v)) return std.fmt.allocPrint(a, "android.view.{s}", .{name});
    }
    if (std.mem.eql(u8, name, "WebView")) return "android.webkit.WebView";
    return std.fmt.allocPrint(a, "android.widget.{s}", .{name});
}

const Field = struct {
    /// The R.id constant, e.g. `R.id.title` or `android.R.id.list`.
    id: []const u8,
    name: []const u8,
    type_name: []const u8,
    /// An `<include>`: the field is the included layout's binding.
    included: bool,
    /// How many of the layout's configurations declare it.
    seen: u32 = 1,
};

pub const Layout = struct {
    name: []const u8,
    /// The file in each configuration (`layout`, `layout-land`, ...).
    files: []const []const u8,
};

/// The `<Name>Binding.java` for a layout, or null if it opts out.
pub fn viewBinding(a: Allocator, package: []const u8, layout_name: []const u8, sources: []const []const u8) !?[]const u8 {
    var fields: std.ArrayList(Field) = .empty;
    var root_type: []const u8 = "";
    var root_id: ?[]const u8 = null;
    var merge = false;
    for (sources) |xml| {
        const tags = try xmlTags(a, xml);
        if (tags.len == 0) continue;
        var root = tags[0];
        if (std.mem.eql(u8, root.attr("tools:viewBindingIgnore") orelse "", "true")) return null;
        // Data binding writes the class for these.
        if (std.mem.eql(u8, root.name, "layout")) return null;
        merge = std.mem.eql(u8, root.name, "merge");
        const this_root = if (merge) "android.view.View" else try viewClass(a, root);
        root_type = if (root_type.len == 0 or std.mem.eql(u8, root_type, this_root)) this_root else "android.view.View";

        var in_file: std.StringHashMap(void) = .init(a);
        for (tags, 0..) |tag, index| {
            if (std.mem.eql(u8, tag.name, "fragment")) continue;
            const raw = tag.attr("android:id") orelse continue;
            const slash = std.mem.indexOfScalar(u8, raw, '/') orelse continue;
            const id_name = raw[slash + 1 ..];
            const platform = std.mem.startsWith(u8, raw, "@android:");
            const id = try std.fmt.allocPrint(a, "{s}R.id.{s}", .{ if (platform) "android." else "", try std.mem.replaceOwned(u8, a, id_name, ".", "_") });
            if (index == 0 and !merge) root_id = id;
            const include = std.mem.eql(u8, tag.name, "include");
            const type_name = if (include) blk: {
                const ref = tag.attr("layout") orelse continue;
                const other = ref[(std.mem.indexOfScalar(u8, ref, '/') orelse continue) + 1 ..];
                break :blk try std.fmt.allocPrint(a, "{s}.databinding.{s}Binding", .{ package, try camel(a, other, true) });
            } else try viewClass(a, tag);
            const name = try camel(a, id_name, false);
            if (in_file.contains(name)) continue;
            try in_file.put(name, {});
            for (fields.items) |*f| {
                if (!std.mem.eql(u8, f.name, name)) continue;
                f.seen += 1;
                if (!std.mem.eql(u8, f.type_name, type_name)) {
                    f.type_name = "android.view.View";
                    f.included = false;
                }
                break;
            } else try fields.append(a, .{ .id = id, .name = name, .type_name = type_name, .included = include });
        }
    }
    if (root_type.len == 0) return null;

    const class = try std.fmt.allocPrint(a, "{s}Binding", .{try camel(a, layout_name, true)});
    var o: std.ArrayList(u8) = .empty;
    try o.print(a,
        \\// Generated by Eldrag from {1s}.xml
        \\package {0s}.databinding;
        \\
        \\import {0s}.R;
        \\
        \\public final class {2s} implements androidx.viewbinding.ViewBinding {{
        \\    private final {3s} rootView;
        \\
    , .{ package, layout_name, class, root_type });
    for (fields.items) |f| {
        if (f.seen < sources.len) try o.appendSlice(a, "    @androidx.annotation.Nullable\n");
        try o.print(a, "    public final {s} {s};\n", .{ f.type_name, f.name });
    }
    try o.print(a, "\n    private {s}({s} rootView", .{ class, root_type });
    for (fields.items) |f| try o.print(a, ", {s} {s}", .{ f.type_name, f.name });
    try o.appendSlice(a, ") {\n        this.rootView = rootView;\n");
    for (fields.items) |f| try o.print(a, "        this.{s} = {s};\n", .{ f.name, f.name });
    try o.print(a, "    }}\n\n    @Override\n    public {s} getRoot() {{\n        return rootView;\n    }}\n\n", .{root_type});

    if (merge) {
        try o.print(a,
            \\    public static {0s} inflate(android.view.LayoutInflater inflater, android.view.ViewGroup parent) {{
            \\        if (parent == null) throw new NullPointerException("parent");
            \\        inflater.inflate(R.layout.{1s}, parent);
            \\        return bind(parent);
            \\    }}
            \\
        , .{ class, layout_name });
    } else {
        try o.print(a,
            \\    public static {0s} inflate(android.view.LayoutInflater inflater) {{
            \\        return inflate(inflater, null, false);
            \\    }}
            \\
            \\    public static {0s} inflate(android.view.LayoutInflater inflater, android.view.ViewGroup parent, boolean attachToParent) {{
            \\        android.view.View root = inflater.inflate(R.layout.{1s}, parent, false);
            \\        if (attachToParent) parent.addView(root);
            \\        return bind(root);
            \\    }}
            \\
        , .{ class, layout_name });
    }

    try o.print(a, "\n    public static {s} bind(android.view.View rootView) {{\n", .{class});
    for (fields.items) |f| {
        const is_root = root_id != null and std.mem.eql(u8, root_id.?, f.id);
        const found = if (is_root) "rootView" else try std.fmt.allocPrint(a, "androidx.viewbinding.ViewBindings.findChildViewById(rootView, {s})", .{f.id});
        if (f.included) {
            try o.print(a, "        android.view.View {0s}View = {1s};\n        {2s} {0s} = {0s}View == null ? null : {2s}.bind({0s}View);\n", .{ f.name, found, f.type_name });
        } else {
            try o.print(a, "        {0s} {1s} = ({0s}) (android.view.View) {2s};\n", .{ f.type_name, f.name, found });
        }
        if (f.seen == sources.len) {
            try o.print(a, "        if ({s} == null) throw new NullPointerException(\"Missing required view: {s}\");\n", .{ f.name, f.id });
        }
    }
    try o.print(a, "        return new {s}(({s}) rootView", .{ class, root_type });
    for (fields.items) |f| try o.print(a, ", {s}", .{f.name});
    try o.appendSlice(a, ");\n    }\n}\n");
    return o.items;
}

/// Writes a binding class for every layout under `res_dirs` into `out_dir`.
pub fn generateViewBindings(a: Allocator, gpa: Allocator, io: Io, package: []const u8, res_dirs: []const []const u8, out_dir: []const u8) !void {
    var layouts: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    // A later res directory overrides the same file of an earlier one.
    var by_file: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (res_dirs) |res| {
        if (!fs_util.dirExists(io, res)) continue;
        const files = try fs_util.collectFilesSorted(gpa, io, res, ".xml");
        defer fs_util.freeStringList(gpa, files);
        for (files) |rel| {
            const slash = std.mem.indexOfScalar(u8, rel, '/') orelse continue;
            const dir = rel[0..slash];
            if (!std.mem.eql(u8, dir, "layout") and !std.mem.startsWith(u8, dir, "layout-")) continue;
            try by_file.put(a, try a.dupe(u8, rel), try fs_util.path.join(a, &.{ res, rel }));
        }
    }
    for (by_file.keys(), by_file.values()) |rel, path| {
        const file = rel[std.mem.lastIndexOfScalar(u8, rel, '/').? + 1 ..];
        const entry = try layouts.getOrPutValue(a, file[0 .. file.len - ".xml".len], .empty);
        try entry.value_ptr.append(a, try fs_util.readFileAlloc(a, io, path, 4 * 1024 * 1024));
    }
    for (layouts.keys(), layouts.values()) |name, sources| {
        const java = (try viewBinding(a, package, name, sources.items)) orelse continue;
        var path: std.ArrayList(u8) = .empty;
        try path.print(a, "{s}/", .{out_dir});
        try path.appendSlice(a, try std.mem.replaceOwned(u8, a, package, ".", "/"));
        try path.print(a, "/databinding/{s}Binding.java", .{try camel(a, name, true)});
        try fs_util.writeFileAtomic(gpa, io, path.items, java);
    }
}

test "viewBinding exposes ids, includes and configuration differences" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const port =
        \\<?xml version="1.0"?>
        \\<!-- <TextView android:id="@+id/commented"/> -->
        \\<LinearLayout android:id="@+id/root_box" android:contentDescription="a > b">
        \\  <TextView android:id="@+id/title_text" />
        \\  <include android:id="@+id/bar" layout="@layout/tool_bar" />
        \\  <com.ex.Fancy android:id="@+id/fancy" />
        \\</LinearLayout>
    ;
    const land = "<LinearLayout><Button android:id=\"@+id/title_text\"/></LinearLayout>";
    const one = (try viewBinding(a, "com.ex", "activity_main", &.{port})).?;
    for ([_][]const u8{
        "public final class ActivityMainBinding",
        "public final android.widget.TextView titleText;",
        "public final com.ex.databinding.ToolBarBinding bar;",
        "public final com.ex.Fancy fancy;",
        "public final android.widget.LinearLayout rootBox;",
        "inflater.inflate(R.layout.activity_main, parent, false)",
    }) |want| try testing.expect(std.mem.indexOf(u8, one, want) != null);
    try testing.expect(std.mem.indexOf(u8, one, "commented") == null);
    try testing.expect(std.mem.indexOf(u8, one, "Nullable") == null);

    const two = (try viewBinding(a, "com.ex", "activity_main", &.{ port, land })).?;
    try testing.expect(std.mem.indexOf(u8, two, "public final android.view.View titleText;") != null);
    try testing.expect(std.mem.indexOf(u8, two, "@androidx.annotation.Nullable\n    public final com.ex.Fancy fancy;") != null);
    try testing.expect(try viewBinding(a, "com.ex", "x", &.{"<View tools:viewBindingIgnore=\"true\"/>"}) == null);
    try testing.expect(try viewBinding(a, "com.ex", "x", &.{"<layout><View/></layout>"}) == null);
}
