//! Build variants: flattens defaultConfig, the chosen product flavors and the build type into one set of values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../model/build_model.zig");
const Overlay = model.Overlay;

pub const Ref = struct {
    /// One per dimension, in dimension order.
    flavors: []const []const u8 = &.{},
    build_type: []const u8,

    /// `freeStaging`, or just `debug` without flavors.
    pub fn name(self: Ref, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.flavors) |f| try appendCamel(a, &out, f);
        try appendCamel(a, &out, self.build_type);
        return out.items;
    }
};

pub const Variant = struct {
    ref: Ref,
    name: []const u8,
    debuggable: bool,
    minify: bool,
    shrink_resources: bool,
    /// Whether the Crashlytics plugin uploads R8's mapping (it does for a minified variant unless told not to).
    crashlytics_mapping_upload: bool = false,
    /// `firebaseCrashlytics { nativeSymbolUploadEnabled }`
    crashlytics_native_symbols: bool = false,
    /// `debug` or `release`: what to ask libraries for.
    base_type: []const u8,
    application_id: ?[]const u8,
    version_code: ?u32,
    version_name: ?[]const u8,
    min_sdk: ?[]const u8,
    target_sdk: ?[]const u8,
    /// The `signingConfigs` name, if the script points at one.
    signing: ?[]const u8,
    proguard_files: []const []const u8,
    manifest_placeholders: []const model.KeyValPair,
    build_config_fields: []const model.BuildConfigEntry,
    res_values: []const model.ResValueEntry = &.{},
    consumer_proguard_files: []const []const u8 = &.{},
    cmake_flags: model.NativeBuildFlags = .{},
    ndk_build_flags: model.NativeBuildFlags = .{},
    /// `src/<name>` directories on top of `src/main`, lowest priority first.
    source_sets: []const []const u8,

    /// True when a `<qualifier>Implementation` dependency belongs to this variant.
    pub fn matches(self: Variant, qualifier: []const u8) bool {
        for (self.source_sets) |s| {
            if (std.mem.eql(u8, s, qualifier)) return true;
        }
        return false;
    }
};

fn appendCamel(a: Allocator, out: *std.ArrayList(u8), word: []const u8) !void {
    if (word.len == 0) return;
    try out.append(a, if (out.items.len == 0) word[0] else std.ascii.toUpper(word[0]));
    try out.appendSlice(a, word[1..]);
}

fn find(list: []const Overlay, name: []const u8) ?Overlay {
    for (list) |o| {
        if (std.mem.eql(u8, o.name, name)) return o;
    }
    return null;
}

/// The build type with `initWith` applied.
fn buildType(a: Allocator, cfg: model.AndroidConfig, name: []const u8, depth: u8) !Overlay {
    const own = find(cfg.build_types, name) orelse Overlay{ .name = name };
    var base: Overlay = .{ .name = name };
    if (own.init_with) |from| {
        if (depth < 4 and !std.mem.eql(u8, from, name)) base = try buildType(a, cfg, from, depth + 1);
    } else if (std.mem.eql(u8, name, "debug")) {
        base = .{ .name = name, .debuggable = true, .signing = "debug" };
    }
    var merged = try base.merge(a, own);
    merged.name = name;
    return merged;
}

/// A flavor without `dimension` belongs to the first one.
fn dimensionOf(cfg: model.AndroidConfig, f: Overlay) []const u8 {
    return f.dimension orelse (if (cfg.flavor_dimensions.len > 0) cfg.flavor_dimensions[0] else "");
}

fn dimensions(a: Allocator, cfg: model.AndroidConfig) ![]const []const u8 {
    var dims: std.ArrayList([]const u8) = .empty;
    try dims.appendSlice(a, cfg.flavor_dimensions);
    for (cfg.flavors) |f| {
        const d = dimensionOf(cfg, f);
        for (dims.items) |have| {
            if (std.mem.eql(u8, have, d)) break;
        } else try dims.append(a, d);
    }
    return dims.items;
}

fn flavorIn(cfg: model.AndroidConfig, dimension: []const u8, name: []const u8) bool {
    const f = find(cfg.flavors, name) orelse return false;
    return std.mem.eql(u8, dimensionOf(cfg, f), dimension);
}

/// The library variant an app variant consumes, matched the way AGP matches them: the same
/// flavor of a shared dimension, else `missingDimensionStrategy`, else the only one there is.
pub fn forLibrary(a: Allocator, lib: model.AndroidConfig, app: model.AndroidConfig, v: Variant) !Ref {
    var flavors: std.ArrayList([]const u8) = .empty;
    dimension: for (try dimensions(a, lib)) |dim| {
        var only: ?[]const u8 = null;
        var count: usize = 0;
        for (lib.flavors) |f| {
            if (!std.mem.eql(u8, dimensionOf(lib, f), dim)) continue;
            only = f.name;
            count += 1;
        }
        if (count == 0) continue;

        for (v.ref.flavors) |name| {
            const own = find(app.flavors, name) orelse continue;
            if (!std.mem.eql(u8, dimensionOf(app, own), dim)) continue;
            const want = if (flavorIn(lib, dim, name)) name else own.matching_fallback orelse return error.NoMatchingLibraryFlavor;
            if (!flavorIn(lib, dim, want)) return error.NoMatchingLibraryFlavor;
            try flavors.append(a, want);
            continue :dimension;
        }
        var missing: std.ArrayList(model.KeyValPair) = .empty;
        for (v.ref.flavors) |name| {
            if (find(app.flavors, name)) |f| try missing.appendSlice(a, f.missing_dimensions);
        }
        try missing.appendSlice(a, app.missing_dimensions);
        for (missing.items) |m| {
            if (std.mem.eql(u8, m.key, dim) and flavorIn(lib, dim, m.val)) {
                try flavors.append(a, m.val);
                continue :dimension;
            }
        }
        if (count != 1) return error.NoMatchingLibraryFlavor;
        try flavors.append(a, only.?);
    }
    const has_type = find(lib.build_types, v.ref.build_type) != null;
    return .{ .flavors = flavors.items, .build_type = if (has_type) v.ref.build_type else v.base_type };
}

/// Every variant the script declares.
pub fn all(a: Allocator, cfg: model.AndroidConfig) ![]const Ref {
    var types: std.ArrayList([]const u8) = .empty;
    try types.appendSlice(a, &.{ "debug", "release" });
    for (cfg.build_types) |bt| {
        if (!std.mem.eql(u8, bt.name, "debug") and !std.mem.eql(u8, bt.name, "release")) try types.append(a, bt.name);
    }

    var combos: std.ArrayList([]const []const u8) = .empty;
    try combos.append(a, &.{});
    for (try dimensions(a, cfg)) |dim| {
        var next: std.ArrayList([]const []const u8) = .empty;
        for (cfg.flavors) |f| {
            if (!std.mem.eql(u8, dimensionOf(cfg, f), dim)) continue;
            for (combos.items) |c| try next.append(a, try std.mem.concat(a, []const u8, &.{ c, &.{f.name} }));
        }
        if (next.items.len > 0) combos = next;
    }

    var out: std.ArrayList(Ref) = .empty;
    for (combos.items) |c| {
        for (types.items) |t| try out.append(a, .{ .flavors = c, .build_type = t });
    }
    return out.items;
}

/// The variants a task suffix means, as in Gradle: `FreeDebug` is one, `Debug` or `Free` every match, `""` all.
pub fn select(a: Allocator, cfg: model.AndroidConfig, suffix: []const u8) ![]const Ref {
    const refs = try all(a, cfg);
    if (suffix.len == 0) return refs;
    var out: std.ArrayList(Ref) = .empty;
    for (refs) |r| {
        if (std.ascii.eqlIgnoreCase(try r.name(a), suffix)) return a.dupe(Ref, &.{r});
        var hit = std.ascii.eqlIgnoreCase(r.build_type, suffix);
        for (r.flavors) |f| hit = hit or std.ascii.eqlIgnoreCase(f, suffix);
        if (hit) try out.append(a, r);
    }
    return out.items;
}

pub fn resolve(a: Allocator, cfg: model.AndroidConfig, ref: Ref) !Variant {
    // Flavors of earlier dimensions win, and the build type wins over all flavors.
    var flavors: Overlay = .{ .name = "" };
    var id_suffix: std.ArrayList(u8) = .empty;
    var version_suffix: std.ArrayList(u8) = .empty;
    var i = ref.flavors.len;
    while (i > 0) {
        i -= 1;
        flavors = try flavors.merge(a, find(cfg.flavors, ref.flavors[i]) orelse continue);
    }
    for (ref.flavors) |name| {
        const f = find(cfg.flavors, name) orelse continue;
        if (f.application_id_suffix) |s| try id_suffix.appendSlice(a, s);
        if (f.version_name_suffix) |s| try version_suffix.appendSlice(a, s);
    }
    const bt = try buildType(a, cfg, ref.build_type, 0);
    if (bt.application_id_suffix) |s| try id_suffix.appendSlice(a, s);
    if (bt.version_name_suffix) |s| try version_suffix.appendSlice(a, s);
    const both = try flavors.merge(a, bt);

    var application_id = flavors.application_id orelse cfg.application_id;
    if (id_suffix.items.len > 0) {
        if (application_id orelse cfg.namespace) |base| application_id = try std.mem.concat(a, u8, &.{ base, id_suffix.items });
    }
    var version_name = flavors.version_name orelse cfg.version_name;
    if (version_suffix.items.len > 0) version_name = try std.mem.concat(a, u8, &.{ version_name orelse "1.0", version_suffix.items });

    var sets: std.ArrayList([]const u8) = .empty;
    i = ref.flavors.len;
    while (i > 0) {
        i -= 1;
        try sets.append(a, ref.flavors[i]);
    }
    if (ref.flavors.len > 1) try sets.append(a, try (Ref{ .flavors = ref.flavors[0 .. ref.flavors.len - 1], .build_type = ref.flavors[ref.flavors.len - 1] }).name(a));
    try sets.append(a, ref.build_type);
    if (ref.flavors.len > 0) try sets.append(a, try ref.name(a));

    const debuggable = bt.debuggable orelse false;
    var placeholders: std.ArrayList(model.KeyValPair) = .empty;
    try placeholders.appendSlice(a, cfg.manifest_placeholders);
    try placeholders.appendSlice(a, both.manifest_placeholders);
    var fields: std.ArrayList(model.BuildConfigEntry) = .empty;
    for ([_][]const model.BuildConfigEntry{ cfg.build_config_fields, both.build_config_fields }) |list| {
        next: for (list) |f| {
            for (fields.items) |*have| {
                if (std.mem.eql(u8, have.name, f.name)) {
                    have.* = f;
                    continue :next;
                }
            }
            try fields.append(a, f);
        }
    }
    var res_vals: std.ArrayList(model.ResValueEntry) = .empty;
    for ([_][]const model.ResValueEntry{ cfg.res_values, both.res_values }) |list| {
        next: for (list) |rv| {
            for (res_vals.items) |*have| {
                if (std.mem.eql(u8, have.res_type, rv.res_type) and std.mem.eql(u8, have.name, rv.name)) {
                    have.* = rv;
                    continue :next;
                }
            }
            try res_vals.append(a, rv);
        }
    }
    var consumer_pg: std.ArrayList([]const u8) = .empty;
    try consumer_pg.appendSlice(a, cfg.consumer_proguard_files);
    try consumer_pg.appendSlice(a, both.consumer_proguard_files);

    return .{
        .ref = ref,
        .name = try ref.name(a),
        .debuggable = debuggable,
        .minify = bt.minify orelse false,
        .shrink_resources = bt.shrink_resources orelse false,
        .crashlytics_mapping_upload = both.crashlytics_mapping_upload orelse cfg.crashlytics_mapping_upload orelse (bt.minify orelse false),
        .crashlytics_native_symbols = both.crashlytics_native_symbols orelse cfg.crashlytics_native_symbols orelse false,
        .base_type = if (std.mem.eql(u8, ref.build_type, "debug") or std.mem.eql(u8, ref.build_type, "release"))
            ref.build_type
        else
            bt.matching_fallback orelse (if (debuggable) "debug" else "release"),
        .application_id = application_id,
        .version_code = flavors.version_code orelse cfg.version_code,
        .version_name = version_name,
        .min_sdk = flavors.min_sdk orelse cfg.min_sdk,
        .target_sdk = flavors.target_sdk orelse cfg.target_sdk,
        .signing = both.signing,
        .proguard_files = both.proguard_files,
        .manifest_placeholders = placeholders.items,
        .build_config_fields = fields.items,
        .res_values = res_vals.items,
        .consumer_proguard_files = consumer_pg.items,
        .cmake_flags = try cfg.cmake_flags.merge(a, both.cmake_flags),
        .ndk_build_flags = try cfg.ndk_build_flags.merge(a, both.ndk_build_flags),
        .source_sets = sets.items,
    };
}

test "flavors and build types combine the way Gradle combines them" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: model.AndroidConfig = .{
        .application_id = "com.x",
        .version_name = "2.0",
        .flavor_dimensions = &.{ "tier", "env" },
        .flavors = &.{
            .{ .name = "free", .dimension = "tier", .application_id_suffix = ".free", .min_sdk = "26" },
            .{ .name = "paid", .dimension = "tier" },
            .{ .name = "dev", .dimension = "env", .version_name_suffix = "-dev", .min_sdk = "30" },
        },
        .build_types = &.{
            .{ .name = "release", .minify = true, .signing = "upload" },
            .{ .name = "staging", .init_with = "release", .application_id_suffix = ".st" },
        },
    };
    try testing.expectEqual(@as(usize, 6), (try all(a, cfg)).len);
    try testing.expectEqual(@as(usize, 2), (try select(a, cfg, "Debug")).len);
    try testing.expectEqual(@as(usize, 3), (try select(a, cfg, "Free")).len);

    const one = try select(a, cfg, "FreeDevStaging");
    try testing.expectEqual(@as(usize, 1), one.len);
    const v = try resolve(a, cfg, one[0]);
    try testing.expectEqualStrings("freeDevStaging", v.name);
    try testing.expectEqualStrings("com.x.free.st", v.application_id.?);
    try testing.expectEqualStrings("2.0-dev", v.version_name.?);
    try testing.expectEqualStrings("26", v.min_sdk.?);
    try testing.expectEqualStrings("upload", v.signing.?);
    try testing.expect(v.minify and !v.debuggable);
    try testing.expectEqualStrings("release", v.base_type);
    try testing.expect(v.matches("free") and v.matches("freeDev") and v.matches("staging") and v.matches("freeDevStaging"));
    try testing.expect(!v.matches("paid") and !v.matches("release"));

    const dbg = try resolve(a, cfg, .{ .build_type = "debug" });
    try testing.expect(dbg.debuggable and !dbg.minify);
    try testing.expectEqualStrings("debug", dbg.signing.?);
}

test "Crashlytics uploads follow the build type, as the plugin's defaults do" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: model.AndroidConfig = .{
        .build_types = &.{
            .{ .name = "release", .minify = true, .crashlytics_native_symbols = true },
            .{ .name = "beta", .minify = true, .crashlytics_mapping_upload = false },
        },
    };
    const release = try resolve(a, cfg, .{ .build_type = "release" });
    try testing.expect(release.crashlytics_mapping_upload and release.crashlytics_native_symbols);
    const beta = try resolve(a, cfg, .{ .build_type = "beta" });
    try testing.expect(!beta.crashlytics_mapping_upload and !beta.crashlytics_native_symbols);
    const debug = try resolve(a, cfg, .{ .build_type = "debug" });
    try testing.expect(!debug.crashlytics_mapping_upload and !debug.crashlytics_native_symbols);
}

test "a library variant follows the app's flavors and build type" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app: model.AndroidConfig = .{
        .flavors = &.{ .{ .name = "free", .dimension = "tier" }, .{ .name = "pro", .dimension = "tier", .matching_fallback = "paid" } },
        .flavor_dimensions = &.{"tier"},
        .build_types = &.{.{ .name = "staging", .init_with = "release" }},
        .missing_dimensions = &.{.{ .key = "store", .val = "play" }},
    };
    const lib: model.AndroidConfig = .{
        .flavor_dimensions = &.{ "tier", "store" },
        .flavors = &.{
            .{ .name = "free", .dimension = "tier" },
            .{ .name = "paid", .dimension = "tier" },
            .{ .name = "amazon", .dimension = "store" },
            .{ .name = "play", .dimension = "store" },
        },
    };
    const pro = try forLibrary(a, lib, app, try resolve(a, app, .{ .flavors = &.{"pro"}, .build_type = "staging" }));
    try testing.expectEqualStrings("paidPlayRelease", try pro.name(a));
    const free = try forLibrary(a, lib, app, try resolve(a, app, .{ .flavors = &.{"free"}, .build_type = "debug" }));
    try testing.expectEqualStrings("freePlayDebug", try free.name(a));
    // Two flavors and nothing to choose between them with.
    var bare = app;
    bare.missing_dimensions = &.{};
    try testing.expectError(error.NoMatchingLibraryFlavor, forLibrary(a, lib, bare, try resolve(a, bare, .{ .flavors = &.{"free"}, .build_type = "debug" })));
}
