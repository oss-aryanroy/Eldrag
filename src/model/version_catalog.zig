const std = @import("std");
const Allocator = std.mem.Allocator;

pub const CatalogLibrary = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8, // empty string when managed by a BOM
};

pub const CatalogPlugin = struct {
    id: []const u8,
    version: ?[]const u8 = null,
};

pub const VersionCatalog = struct {
    versions: std.StringHashMap([]const u8),
    libraries: std.StringHashMap(CatalogLibrary),
    plugins: std.StringHashMap(CatalogPlugin),
    bundles: std.StringHashMap([]const CatalogLibrary),

    pub fn lookupLibrary(self: *const VersionCatalog, a: Allocator, dotted_after_libs: []const u8) ?CatalogLibrary {
        const norm = normalizeAlias(a, dotted_after_libs) catch return null;
        return self.libraries.get(norm);
    }

    pub fn lookupPlugin(self: *const VersionCatalog, a: Allocator, dotted_after_libs_plugins: []const u8) ?CatalogPlugin {
        const norm = normalizeAlias(a, dotted_after_libs_plugins) catch return null;
        return self.plugins.get(norm);
    }

    pub fn lookupBundle(self: *const VersionCatalog, a: Allocator, dotted_after_bundles: []const u8) ?[]const CatalogLibrary {
        const norm = normalizeAlias(a, dotted_after_bundles) catch return null;
        return self.bundles.get(norm);
    }
};

const RawLibEntry = struct {
    norm_key: []const u8,
    group: []const u8,
    artifact: []const u8,
    version: ?[]const u8 = null,
    version_ref: ?[]const u8 = null,
};

const RawPluginEntry = struct {
    norm_key: []const u8,
    id: []const u8,
    version: ?[]const u8 = null,
    version_ref: ?[]const u8 = null,
};

pub fn normalizeAlias(a: Allocator, raw: []const u8) ![]u8 {
    const out = try a.dupe(u8, raw);
    for (out) |*c| {
        if (c.* == '-' or c.* == '_') c.* = '.';
    }
    return out;
}

const RawBundleEntry = struct {
    norm_key: []const u8,
    refs: []const []const u8,
};

const Section = enum { none, versions, libraries, plugins, bundles, other };

/// Parses a `gradle/libs.versions.toml` file into an arena-backed `VersionCatalog`.
pub fn parse(a: Allocator, toml: []const u8) !VersionCatalog {
    var versions = std.StringHashMap([]const u8).init(a);
    var libraries = std.StringHashMap(CatalogLibrary).init(a);
    var plugins = std.StringHashMap(CatalogPlugin).init(a);
    var bundles = std.StringHashMap([]const CatalogLibrary).init(a);

    var raw_libs: std.ArrayList(RawLibEntry) = .empty;
    var raw_plugins: std.ArrayList(RawPluginEntry) = .empty;
    var raw_bundles: std.ArrayList(RawBundleEntry) = .empty;

    var sec: Section = .none;
    var lines = std.mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |line_raw| {
        const clean = std.mem.trim(u8, stripTomlComment(line_raw), " \t\r\n");
        if (clean.len == 0) continue;

        if (clean[0] == '[' and clean[clean.len - 1] == ']') {
            const name = std.mem.trim(u8, clean[1 .. clean.len - 1], " \t");
            if (std.mem.eql(u8, name, "versions")) {
                sec = .versions;
            } else if (std.mem.eql(u8, name, "libraries")) {
                sec = .libraries;
            } else if (std.mem.eql(u8, name, "plugins")) {
                sec = .plugins;
            } else if (std.mem.eql(u8, name, "bundles")) {
                sec = .bundles;
            } else {
                sec = .other;
            }
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, clean, '=') orelse continue;
        const raw_key = std.mem.trim(u8, clean[0..eq], " \t\"'");
        const rhs = std.mem.trim(u8, clean[eq + 1 ..], " \t");
        if (raw_key.len == 0 or rhs.len == 0) continue;

        switch (sec) {
            .versions => {
                const v = unquoteTomlStr(rhs) orelse continue;
                try versions.put(try normalizeAlias(a, raw_key), try a.dupe(u8, v));
            },
            .libraries => {
                const norm_k = try normalizeAlias(a, raw_key);
                if (rhs[0] == '{') {
                    const inner = stripInlineBraces(rhs);
                    var grp = extractInlineField(inner, "group");
                    var art = extractInlineField(inner, "name");
                    if (grp == null and art == null) {
                        if (extractInlineField(inner, "module")) |mod| {
                            if (std.mem.indexOfScalar(u8, mod, ':')) |col| {
                                grp = mod[0..col];
                                art = mod[col + 1 ..];
                            }
                        }
                    }
                    if (grp == null or art == null) continue;
                    const v_ref = extractInlineField(inner, "version.ref");
                    const v_lit = extractInlineField(inner, "version");
                    try raw_libs.append(a, .{
                        .norm_key = norm_k,
                        .group = try a.dupe(u8, grp.?),
                        .artifact = try a.dupe(u8, art.?),
                        .version = if (v_lit) |vl| try a.dupe(u8, vl) else null,
                        .version_ref = if (v_ref) |vr| try normalizeAlias(a, vr) else null,
                    });
                } else if (unquoteTomlStr(rhs)) |shorthand| {
                    var segs = std.mem.splitScalar(u8, shorthand, ':');
                    const g = segs.next() orelse continue;
                    const ar = segs.next() orelse continue;
                    const v = segs.next();
                    try raw_libs.append(a, .{
                        .norm_key = norm_k,
                        .group = try a.dupe(u8, g),
                        .artifact = try a.dupe(u8, ar),
                        .version = if (v) |vv| try a.dupe(u8, vv) else null,
                    });
                }
            },
            .plugins => {
                const norm_k = try normalizeAlias(a, raw_key);
                if (rhs[0] == '{') {
                    const inner = stripInlineBraces(rhs);
                    const id = extractInlineField(inner, "id") orelse continue;
                    const v_ref = extractInlineField(inner, "version.ref");
                    const v_lit = extractInlineField(inner, "version");
                    try raw_plugins.append(a, .{
                        .norm_key = norm_k,
                        .id = try a.dupe(u8, id),
                        .version = if (v_lit) |vl| try a.dupe(u8, vl) else null,
                        .version_ref = if (v_ref) |vr| try normalizeAlias(a, vr) else null,
                    });
                } else if (unquoteTomlStr(rhs)) |shorthand| {
                    if (std.mem.indexOfScalar(u8, shorthand, ':')) |col| {
                        try raw_plugins.append(a, .{
                            .norm_key = norm_k,
                            .id = try a.dupe(u8, shorthand[0..col]),
                            .version = try a.dupe(u8, shorthand[col + 1 ..]),
                        });
                    } else {
                        try raw_plugins.append(a, .{
                            .norm_key = norm_k,
                            .id = try a.dupe(u8, shorthand),
                        });
                    }
                }
            },
            .bundles => {
                const norm_k = try normalizeAlias(a, raw_key);
                if (rhs[0] == '[' and rhs[rhs.len - 1] == ']') {
                    const inner = rhs[1 .. rhs.len - 1];
                    var refs: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.splitScalar(u8, inner, ',');
                    while (it.next()) |item| {
                        if (unquoteTomlStr(item)) |u| {
                            try refs.append(a, try normalizeAlias(a, u));
                        }
                    }
                    try raw_bundles.append(a, .{ .norm_key = norm_k, .refs = refs.items });
                }
            },
            .none, .other => {},
        }
    }

    for (raw_libs.items) |rl| {
        const ver = rl.version orelse if (rl.version_ref) |vr| (versions.get(vr) orelse "") else "";
        try libraries.put(rl.norm_key, .{
            .group = rl.group,
            .artifact = rl.artifact,
            .version = ver,
        });
    }
    for (raw_plugins.items) |rp| {
        const ver = rp.version orelse if (rp.version_ref) |vr| versions.get(vr) else null;
        try plugins.put(rp.norm_key, .{
            .id = rp.id,
            .version = ver,
        });
    }
    for (raw_bundles.items) |rb| {
        var resolved_libs: std.ArrayList(CatalogLibrary) = .empty;
        for (rb.refs) |ref_k| {
            if (libraries.get(ref_k)) |lib| try resolved_libs.append(a, lib);
        }
        try bundles.put(rb.norm_key, resolved_libs.items);
    }

    return .{
        .versions = versions,
        .libraries = libraries,
        .plugins = plugins,
        .bundles = bundles,
    };
}

fn stripTomlComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var esc = false;
    for (line, 0..) |c, i| {
        if (esc) {
            esc = false;
            continue;
        }
        if (quote != 0) {
            if (quote == '"' and c == '\\') {
                esc = true;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '#') {
            return line[0..i];
        }
    }
    return line;
}

fn unquoteTomlStr(s: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len >= 2 and ((t[0] == '"' and t[t.len - 1] == '"') or (t[0] == '\'' and t[t.len - 1] == '\''))) {
        return t[1 .. t.len - 1];
    }
    return null;
}

fn stripInlineBraces(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t");
    if (t.len >= 2 and t[0] == '{' and t[t.len - 1] == '}') {
        return std.mem.trim(u8, t[1 .. t.len - 1], " \t");
    }
    return t;
}

fn extractInlineField(inner: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < inner.len) {
        while (i < inner.len and (inner[i] == ' ' or inner[i] == '\t' or inner[i] == ',')) : (i += 1) {}
        if (i >= inner.len) break;

        const k_start = i;
        while (i < inner.len and inner[i] != '=' and inner[i] != ',') : (i += 1) {}
        if (i >= inner.len or inner[i] != '=') {
            if (i < inner.len) i += 1;
            continue;
        }
        const raw_k = std.mem.trim(u8, inner[k_start..i], " \t\"'");
        i += 1; // skip '='
        while (i < inner.len and (inner[i] == ' ' or inner[i] == '\t')) : (i += 1) {}
        if (i >= inner.len) break;

        if (inner[i] == '"' or inner[i] == '\'') {
            const q = inner[i];
            i += 1;
            const v_start = i;
            var esc = false;
            while (i < inner.len) : (i += 1) {
                if (esc) {
                    esc = false;
                    continue;
                }
                if (q == '"' and inner[i] == '\\') {
                    esc = true;
                    continue;
                }
                if (inner[i] == q) break;
            }
            const val = inner[v_start..i];
            if (i < inner.len) i += 1;
            if (std.mem.eql(u8, raw_k, key)) return val;
        } else if (inner[i] == '{') {
            // Skip or search nested version = { ref = "..." }
            const sub_start = i + 1;
            var depth: usize = 1;
            i += 1;
            while (i < inner.len and depth > 0) : (i += 1) {
                if (inner[i] == '{') depth += 1 else if (inner[i] == '}') depth -= 1;
            }
            const sub_inner = inner[sub_start..if (i > 0) i - 1 else sub_start];
            if (std.mem.eql(u8, key, "version.ref") and std.mem.eql(u8, raw_k, "version")) {
                if (extractInlineField(sub_inner, "ref")) |rv| return rv;
            }
        } else {
            const v_start = i;
            while (i < inner.len and inner[i] != ',') : (i += 1) {}
            const val = std.mem.trim(u8, inner[v_start..i], " \t");
            if (std.mem.eql(u8, raw_k, key)) return val;
        }
    }
    return null;
}

test "VersionCatalog parses versions, libraries (ref, BOM-managed, module, shorthand), and plugins" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sample =
        \\[versions]
        \\kotlin = "2.4.20"
        \\ksp = "2.3.12"
        \\coreKtx = "1.17.0"
        \\composeBom = "2026.09.00"
        \\haze = "2.0.1"
        \\
        \\[libraries]
        \\androidx-core-ktx = { group = "androidx.core", name = "core-ktx", version.ref = "coreKtx" }
        \\androidx-compose-bom = { group = "androidx.compose", name = "compose-bom", version.ref = "composeBom" }
        \\androidx-compose-ui = { group = "androidx.compose.ui", name = "ui" }
        \\haze-blur = { module = "dev.chrisbanes.haze:haze-blur", version.ref = "haze" }
        \\okhttp = "com.squareup.okhttp3:okhttp:4.12.0"
        \\
        \\[plugins]
        \\kotlin-compose = { id = "org.jetbrains.kotlin.plugin.compose", version.ref = "kotlin" }
        \\ksp = { id = "com.google.devtools.ksp", version.ref = "ksp" }
        \\
        \\[bundles]
        \\networking = ["okhttp", "haze-blur"]
    ;

    const cat = try parse(a, sample);
    try testing.expectEqualStrings("2.4.20", cat.versions.get("kotlin").?);

    const ck = cat.lookupLibrary(a, "androidx.core.ktx").?;
    try testing.expectEqualStrings("androidx.core", ck.group);
    try testing.expectEqualStrings("core-ktx", ck.artifact);
    try testing.expectEqualStrings("1.17.0", ck.version);

    const cu = cat.lookupLibrary(a, "androidx.compose.ui").?;
    try testing.expectEqualStrings("androidx.compose.ui", cu.group);
    try testing.expectEqualStrings("ui", cu.artifact);
    try testing.expectEqualStrings("", cu.version);

    const hz = cat.lookupLibrary(a, "haze.blur").?;
    try testing.expectEqualStrings("dev.chrisbanes.haze", hz.group);
    try testing.expectEqualStrings("haze-blur", hz.artifact);
    try testing.expectEqualStrings("2.0.1", hz.version);

    const ok = cat.lookupLibrary(a, "okhttp").?;
    try testing.expectEqualStrings("4.12.0", ok.version);

    const kp = cat.lookupPlugin(a, "kotlin.compose").?;
    try testing.expectEqualStrings("org.jetbrains.kotlin.plugin.compose", kp.id);
    try testing.expectEqualStrings("2.4.20", kp.version.?);

    const ks = cat.lookupPlugin(a, "ksp").?;
    try testing.expectEqualStrings("com.google.devtools.ksp", ks.id);
    try testing.expectEqualStrings("2.3.12", ks.version.?);

    const nb = cat.lookupBundle(a, "networking").?;
    try testing.expectEqual(@as(usize, 2), nb.len);
    try testing.expectEqualStrings("okhttp", nb[0].artifact);
    try testing.expectEqualStrings("haze-blur", nb[1].artifact);
}
