const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../model/build_model.zig");

pub const VariantQuery = struct {
    build_type: []const u8 = "debug",
    android: bool = true,
    api_only: bool = false,
};

pub const ModuleFile = struct {
    name: []const u8,
    url: []const u8,
    size: u64 = 0,
    sha256: ?[]const u8 = null,
};

pub const ModuleDep = struct {
    group: []const u8,
    artifact: []const u8,
    version: ?[]const u8 = null,
    strict: bool = false,
    rejects: []const []const u8 = &.{},
    is_platform: bool = false,
    excludes: []const model.Exclusion = &.{},
};

pub const ModuleRedirect = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
};

pub const SelectedVariant = struct {
    name: []const u8,
    is_platform: bool = false,
    files: []const ModuleFile = &.{},
    dependencies: []const ModuleDep = &.{},
    constraints: []const ModuleDep = &.{},
    available_at: ?ModuleRedirect = null,
    owner_group: ?[]const u8 = null,
    owner_artifact: ?[]const u8 = null,
};

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getU64(obj: std.json.ObjectMap, key: []const u8) u64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| @intCast(@max(0, i)),
        else => 0,
    };
}

fn extractVersionConstraint(v_obj: std.json.Value) ?[]const u8 {
    const obj = switch (v_obj) {
        .object => |o| o,
        .string => |s| return if (s.len > 0) s else null,
        else => return null,
    };
    if (getStr(obj, "strictly")) |s| if (s.len > 0) return s;
    if (getStr(obj, "requires")) |s| if (s.len > 0) return s;
    if (getStr(obj, "prefers")) |s| if (s.len > 0) return s;
    return null;
}

fn scoreVariant(var_obj: std.json.ObjectMap, query: VariantQuery, allow_platform: bool) ?i32 {
    const attrs_val = var_obj.get("attributes") orelse return 0;
    const attrs = switch (attrs_val) {
        .object => |o| o,
        else => return 0,
    };

    if (getStr(attrs, "org.gradle.docstype") != null) return null;
    if (getStr(attrs, "org.gradle.category")) |cat| {
        if (std.mem.eql(u8, cat, "documentation") or std.mem.eql(u8, cat, "verification")) {
            return null;
        }
        if ((std.mem.eql(u8, cat, "platform") or std.mem.eql(u8, cat, "enforced-platform")) and !allow_platform) {
            return null;
        }
    }

    const usage = getStr(attrs, "org.gradle.usage") orelse "";
    if (std.mem.eql(u8, usage, "library-version-metadata") or
        std.mem.eql(u8, usage, "androidx-multiplatform-docs") or
        std.mem.eql(u8, usage, "kotlin-metadata") or
        std.mem.endsWith(u8, usage, "sources") or
        std.mem.endsWith(u8, usage, "javadoc"))
    {
        return null;
    }

    if (getStr(attrs, "org.gradle.jvm.environment")) |env_str| {
        if (std.mem.eql(u8, env_str, "non-jvm")) return null;
    }
    if (getStr(attrs, "org.jetbrains.kotlin.platform.type")) |kpt| {
        if (std.mem.eql(u8, kpt, "js") or
            std.mem.eql(u8, kpt, "wasm") or
            std.mem.eql(u8, kpt, "native") or
            std.mem.eql(u8, kpt, "common"))
        {
            return null;
        }
    }

    var score: i32 = 0;

    if (query.api_only) {
        if (std.mem.eql(u8, usage, "java-api")) {
            score += 500;
        } else if (std.mem.eql(u8, usage, "kotlin-api")) {
            score += 450;
        } else if (std.mem.eql(u8, usage, "java-runtime")) {
            score += 200;
        } else if (usage.len == 0) {
            score += 100;
        }
    } else {
        if (std.mem.eql(u8, usage, "java-runtime")) {
            score += 500;
        } else if (std.mem.eql(u8, usage, "kotlin-runtime")) {
            score += 450;
        } else if (std.mem.eql(u8, usage, "java-api")) {
            score += 150;
        } else if (std.mem.eql(u8, usage, "kotlin-api")) {
            score += 100;
        } else if (usage.len == 0) {
            score += 50;
        }
    }

    if (getStr(attrs, "com.android.build.api.attributes.BuildTypeAttr")) |bt| {
        if (std.mem.eql(u8, bt, query.build_type)) {
            score += 400;
        } else {
            score -= 300;
        }
    }

    if (getStr(attrs, "org.gradle.jvm.environment")) |jvm_env| {
        if (query.android) {
            if (std.mem.eql(u8, jvm_env, "android")) {
                score += 250;
            } else if (std.mem.eql(u8, jvm_env, "standard-jvm")) {
                score += 100;
            }
        } else if (std.mem.eql(u8, jvm_env, "standard-jvm")) {
            score += 200;
        }
    }

    if (getStr(attrs, "org.jetbrains.kotlin.platform.type")) |kpt| {
        if (query.android and std.mem.eql(u8, kpt, "androidJvm")) {
            score += 250;
        } else if (std.mem.eql(u8, kpt, "jvm")) {
            score += 80;
        }
    }

    if (getStr(attrs, "org.gradle.libraryelements")) |le| {
        if (query.android and std.mem.eql(u8, le, "aar")) {
            score += 60;
        } else if (std.mem.eql(u8, le, "jar")) {
            score += 40;
        }
    }

    if (getStr(attrs, "org.gradle.dependency.bundling")) |b| {
        if (std.mem.eql(u8, b, "external")) score += 10;
    }

    const has_files = if (var_obj.get("files")) |fv|
        (fv == .array and fv.array.items.len > 0)
    else
        false;
    const has_avail = var_obj.get("available-at") != null;
    if (has_files or has_avail) score += 50;

    return score;
}

fn parseDepsArray(a: Allocator, arr_val: ?std.json.Value) ![]const ModuleDep {
    const val = arr_val orelse return &.{};
    const arr = switch (val) {
        .array => |ar| ar,
        else => return &.{},
    };
    var list: std.ArrayList(ModuleDep) = .empty;
    for (arr.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const grp = getStr(obj, "group") orelse continue;
        const mod = getStr(obj, "module") orelse continue;

        const ver: ?[]const u8 = if (obj.get("version")) |vv|
            if (extractVersionConstraint(vv)) |vs| try a.dupe(u8, vs) else null
        else
            null;
        var is_strict = false;
        var rejects: std.ArrayList([]const u8) = .empty;
        if (obj.get("version")) |vv| {
            if (vv == .object) {
                if (getStr(vv.object, "strictly")) |s| {
                    if (s.len > 0) is_strict = true;
                }
                if (vv.object.get("rejects")) |rv| {
                    if (rv == .array) {
                        for (rv.array.items) |it| {
                            if (it == .string and it.string.len > 0) {
                                try rejects.append(a, try a.dupe(u8, it.string));
                            }
                        }
                    }
                }
            }
        }

        var is_plat = false;
        if (obj.get("attributes")) |av| {
            if (av == .object) {
                if (getStr(av.object, "org.gradle.category")) |cat| {
                    if (std.mem.eql(u8, cat, "platform") or std.mem.eql(u8, cat, "enforced-platform")) {
                        is_plat = true;
                    }
                }
            }
        }

        var excls: std.ArrayList(model.Exclusion) = .empty;
        if (obj.get("excludes")) |ev| {
            if (ev == .array) {
                for (ev.array.items) |ex_item| {
                    if (ex_item != .object) continue;
                    const eg = getStr(ex_item.object, "group");
                    const em = getStr(ex_item.object, "module");
                    try excls.append(a, .{
                        .group = if (eg) |s| try a.dupe(u8, s) else null,
                        .module = if (em) |s| try a.dupe(u8, s) else null,
                    });
                }
            }
        }

        try list.append(a, .{
            .group = try a.dupe(u8, grp),
            .artifact = try a.dupe(u8, mod),
            .version = ver,
            .strict = is_strict,
            .rejects = rejects.items,
            .is_platform = is_plat,
            .excludes = excls.items,
        });
    }
    return list.items;
}

/// Parses Gradle Module Metadata JSON (formatVersion 1.x) and selects the best
/// variant matching `query`. Allocates returned slices from `a`.
pub fn parseAndSelectVariant(
    a: Allocator,
    gpa: Allocator,
    json_bytes: []const u8,
    query: VariantQuery,
) !?SelectedVariant {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_bytes, .{});
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };

    var owner_group: ?[]const u8 = null;
    var owner_artifact: ?[]const u8 = null;
    if (root.get("component")) |cv| {
        if (cv == .object and cv.object.get("url") != null) {
            if (getStr(cv.object, "group")) |cg| {
                if (getStr(cv.object, "module")) |cm| {
                    owner_group = try a.dupe(u8, cg);
                    owner_artifact = try a.dupe(u8, cm);
                }
            }
        }
    }
    const vars_val = root.get("variants") orelse return null;
    const vars = switch (vars_val) {
        .array => |ar| ar,
        else => return null,
    };

    var best_idx: ?usize = null;
    var best_score: i32 = std.math.minInt(i32);

    for (vars.items, 0..) |v_item, idx| {
        const obj = switch (v_item) {
            .object => |o| o,
            else => continue,
        };
        const sc = scoreVariant(obj, query, false) orelse continue;
        if (best_idx == null or sc > best_score) {
            best_idx = idx;
            best_score = sc;
        }
    }

    // Fallback: allow platform variants (e.g. BOM modules with dependencyConstraints)
    var selected_platform = false;
    if (best_idx == null) {
        for (vars.items, 0..) |v_item, idx| {
            const obj = switch (v_item) {
                .object => |o| o,
                else => continue,
            };
            const sc = scoreVariant(obj, query, true) orelse continue;
            if (best_idx == null or sc > best_score) {
                best_idx = idx;
                best_score = sc;
                selected_platform = true;
            }
        }
    }

    const idx = best_idx orelse return null;
    const chosen = vars.items[idx].object;

    const name = if (getStr(chosen, "name")) |n| try a.dupe(u8, n) else "";

    var is_plat = selected_platform;
    if (chosen.get("attributes")) |av| {
        if (av == .object) {
            if (getStr(av.object, "org.gradle.category")) |cat| {
                if (std.mem.eql(u8, cat, "platform") or std.mem.eql(u8, cat, "enforced-platform")) {
                    is_plat = true;
                }
            }
        }
    }

    var files: std.ArrayList(ModuleFile) = .empty;
    if (chosen.get("files")) |fv| {
        if (fv == .array) {
            for (fv.array.items) |fi| {
                if (fi != .object) continue;
                const fname = getStr(fi.object, "name") orelse continue;
                const furl = getStr(fi.object, "url") orelse fname;
                const sha = getStr(fi.object, "sha256");
                try files.append(a, .{
                    .name = try a.dupe(u8, fname),
                    .url = try a.dupe(u8, furl),
                    .size = getU64(fi.object, "size"),
                    .sha256 = if (sha) |s| try a.dupe(u8, s) else null,
                });
            }
        }
    }

    var avail: ?ModuleRedirect = null;
    if (chosen.get("available-at")) |av| {
        if (av == .object) {
            const rg = getStr(av.object, "group");
            const rm = getStr(av.object, "module");
            const rv = getStr(av.object, "version");
            if (rg != null and rm != null and rv != null) {
                avail = .{
                    .group = try a.dupe(u8, rg.?),
                    .artifact = try a.dupe(u8, rm.?),
                    .version = try a.dupe(u8, rv.?),
                };
            }
        }
    }

    const deps = try parseDepsArray(a, chosen.get("dependencies"));
    const constraints = try parseDepsArray(a, chosen.get("dependencyConstraints"));

    return .{
        .name = name,
        .is_platform = is_plat,
        .files = files.items,
        .dependencies = deps,
        .constraints = constraints,
        .available_at = avail,
        .owner_group = owner_group,
        .owner_artifact = owner_artifact,
    };
}

test "parseAndSelectVariant selects debug Android AAR, handles KMP available-at, and skips sources" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rn_module_json =
        \\{
        \\  "formatVersion": "1.1",
        \\  "variants": [
        \\    {
        \\      "name": "sourcesElements",
        \\      "attributes": { "org.gradle.category": "documentation", "org.gradle.docstype": "sources", "org.gradle.usage": "java-runtime" },
        \\      "files": [{ "name": "react-android-0.80.1-sources.jar", "url": "react-android-0.80.1-sources.jar", "size": 10 }]
        \\    },
        \\    {
        \\      "name": "releaseVariantDefaultRuntimePublication",
        \\      "attributes": { "com.android.build.api.attributes.BuildTypeAttr": "release", "org.gradle.category": "library", "org.gradle.libraryelements": "aar", "org.gradle.usage": "java-runtime" },
        \\      "files": [{ "name": "react-android-0.80.1-release.aar", "url": "react-android-0.80.1-release.aar", "size": 20 }]
        \\    },
        \\    {
        \\      "name": "debugVariantDefaultRuntimePublication",
        \\      "attributes": { "com.android.build.api.attributes.BuildTypeAttr": "debug", "org.gradle.category": "library", "org.gradle.libraryelements": "aar", "org.gradle.usage": "java-runtime" },
        \\      "dependencies": [
        \\        { "group": "com.facebook.fbjni", "module": "fbjni", "version": { "requires": "0.7.0" } }
        \\      ],
        \\      "files": [{ "name": "react-android-0.80.1-debug.aar", "url": "react-android-0.80.1-debug.aar", "size": 30, "sha256": "deadbeef" }]
        \\    }
        \\  ]
        \\}
    ;

    const sel = (try parseAndSelectVariant(a, testing.allocator, rn_module_json, .{ .build_type = "debug", .android = true })).?;
    try testing.expectEqualStrings("debugVariantDefaultRuntimePublication", sel.name);
    try testing.expectEqualStrings("react-android-0.80.1-debug.aar", sel.files[0].url);
    try testing.expectEqualStrings("fbjni", sel.dependencies[0].artifact);

    const kmp_json =
        \\{
        \\  "formatVersion": "1.1",
        \\  "variants": [
        \\    {
        \\      "name": "iosArm64ApiElements",
        \\      "attributes": { "org.gradle.category": "library", "org.gradle.jvm.environment": "non-jvm", "org.gradle.usage": "kotlin-api", "org.jetbrains.kotlin.platform.type": "native" },
        \\      "available-at": { "group": "androidx.room", "module": "room-runtime-iosarm64", "version": "2.8.4" }
        \\    },
        \\    {
        \\      "name": "androidRuntimeElements-published",
        \\      "attributes": { "org.gradle.category": "library", "org.gradle.jvm.environment": "android", "org.gradle.libraryelements": "aar", "org.gradle.usage": "java-runtime", "org.jetbrains.kotlin.platform.type": "jvm" },
        \\      "available-at": { "group": "androidx.room", "module": "room-runtime-android", "version": "2.8.4" }
        \\    }
        \\  ]
        \\}
    ;
    const kmp_sel = (try parseAndSelectVariant(a, testing.allocator, kmp_json, .{ .build_type = "debug", .android = true })).?;
    try testing.expectEqualStrings("androidRuntimeElements-published", kmp_sel.name);
    try testing.expectEqualStrings("room-runtime-android", kmp_sel.available_at.?.artifact);
}
