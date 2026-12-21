//! Turns a `signingConfigs` entry from the build script into a keystore and passwords, at signing time only.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const model = @import("../model/build_model.zig");

pub const Resolved = struct {
    keystore: []const u8,
    key_alias: []const u8,
    store_password: []const u8,
    key_password: []const u8,
};

pub const Outcome = union(enum) {
    ok: Resolved,
    /// What could not be read, for the warning. Never a value.
    missing: []const u8,
};

pub const Context = struct {
    io: Io,
    env: ?*const std.process.Environ.Map,
    cli_props: ?*const std.StringHashMap([]const u8) = null,
    root_dir: []const u8,
    module_dir: []const u8,
};

/// Everything returned is allocated in `a`, an arena.
pub fn resolve(a: Allocator, ctx: Context, cfg: model.SigningConfig) !Outcome {
    const store = (try value(a, ctx, cfg.store_file)) orelse return .{ .missing = "storeFile" };
    const alias = (try value(a, ctx, cfg.key_alias)) orelse return .{ .missing = "keyAlias" };
    const store_password = (try value(a, ctx, cfg.store_password)) orelse return .{ .missing = "storePassword" };
    const key_password = (try value(a, ctx, cfg.key_password)) orelse store_password;
    const keystore = try fs_util.resolvePath(a, if (cfg.store_from_root) ctx.root_dir else ctx.module_dir, store);
    if (!fs_util.fileExists(ctx.io, keystore)) return .{ .missing = try std.fmt.allocPrint(a, "the keystore file {s}", .{keystore}) };
    return .{ .ok = .{ .keystore = keystore, .key_alias = alias, .store_password = store_password, .key_password = key_password } };
}

pub fn value(a: Allocator, ctx: Context, ref_opt: ?model.ValueRef) anyerror!?[]const u8 {
    const ref = ref_opt orelse return null;
    if (try read(a, ctx, ref)) |found| return found;
    return value(a, ctx, if (ref.fallback) |f| f.* else null);
}

/// Whether a dependency condition holds. A property or variable that is not set is absent, as in Gradle.
pub fn holds(a: Allocator, ctx: Context, c: *const model.Condition) anyerror!bool {
    return switch (c.*) {
        .always => |b| b,
        .truthy => |r| if (try value(a, ctx, r)) |v| v.len > 0 else false,
        .to_bool => |r| if (try value(a, ctx, r)) |v| std.ascii.eqlIgnoreCase(std.mem.trim(u8, v, " \t"), "true") else false,
        .present => |r| (try value(a, ctx, r)) != null,
        .has_property => |k| (try value(a, ctx, .{ .from = .gradle_property, .key = k })) != null,
        .equals => |pair| blk: {
            const l = (try value(a, ctx, pair[0])) orelse break :blk false;
            const r = (try value(a, ctx, pair[1])) orelse break :blk false;
            break :blk std.mem.eql(u8, l, r);
        },
        .not => |x| !(try holds(a, ctx, x)),
        .both => |pair| (try holds(a, ctx, pair[0])) and (try holds(a, ctx, pair[1])),
        .either => |pair| (try holds(a, ctx, pair[0])) or (try holds(a, ctx, pair[1])),
    };
}

fn read(a: Allocator, ctx: Context, ref: model.ValueRef) !?[]const u8 {
    switch (ref.from) {
        .literal => return ref.key,
        .env => return if (ctx.env) |env| env.get(ref.key) else null,
        .gradle_property => {
            // Gradle's own order: -P CLI flags, the environment, the user's gradle.properties, then the project's and module's.
            if (ctx.cli_props) |cp| {
                if (cp.get(ref.key)) |v| return v;
            }
            if (ctx.env) |env| {
                if (env.get(try std.fmt.allocPrint(a, "ORG_GRADLE_PROJECT_{s}", .{ref.key}))) |v| return v;
                const user_home = env.get("GRADLE_USER_HOME") orelse
                    if (env.get("HOME")) |home| try fs_util.path.join(a, &.{ home, ".gradle" }) else null;
                if (user_home) |dir| {
                    if (try fromFile(a, ctx.io, try fs_util.path.join(a, &.{ dir, "gradle.properties" }), ref.key)) |v| return v;
                }
            }
            if (try fromFile(a, ctx.io, try fs_util.path.join(a, &.{ ctx.root_dir, "gradle.properties" }), ref.key)) |v| return v;
            if (!std.mem.eql(u8, ctx.module_dir, ctx.root_dir)) {
                return fromFile(a, ctx.io, try fs_util.path.join(a, &.{ ctx.module_dir, "gradle.properties" }), ref.key);
            }
            return null;
        },
        .properties_file => {
            const base = if (ref.file_from_root) ctx.root_dir else ctx.module_dir;
            return fromFile(a, ctx.io, try fs_util.resolvePath(a, base, ref.file), ref.key);
        },
    }
}

fn fromFile(a: Allocator, io: Io, path: []const u8, key: []const u8) !?[]const u8 {
    const raw = fs_util.readFileAlloc(a, io, path, 1024 * 1024) catch return null;
    return property(a, raw, key);
}

/// One key of a Java `.properties` file. Line continuations and \uXXXX escapes are not handled.
fn property(a: Allocator, raw: []const u8, key: []const u8) !?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimStart(u8, std.mem.trimEnd(u8, line_raw, "\r"), " \t");
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = std.mem.trimStart(u8, line[key.len..], " \t");
        if (rest.len > 0 and (rest[0] == '=' or rest[0] == ':')) {
            rest = std.mem.trimStart(u8, rest[1..], " \t");
        } else if (rest.len == line.len - key.len and rest.len > 0) {
            continue; // a longer key that merely starts with this one
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (rest[i] == '\\' and i + 1 < rest.len) i += 1;
            try out.append(a, rest[i]);
        }
        found = try out.toOwnedSlice(a); // the last one wins
    }
    return found;
}

test "property reads the forms Java accepts" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "# c\nkeyAlias = upload\nkeyAliasOld=no\nstorePassword:p\\=w#1\nbare value\n";
    try testing.expectEqualStrings("upload", (try property(a, raw, "keyAlias")).?);
    try testing.expectEqualStrings("p=w#1", (try property(a, raw, "storePassword")).?);
    try testing.expectEqualStrings("value", (try property(a, raw, "bare")).?);
    try testing.expect(try property(a, raw, "storeFile") == null);
}

test "resolve reads each value from where the script points" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "up.jks", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keystore.properties", .data = "pass=from-file\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gradle.properties", .data = "ALIAS=from-gradle\n" });

    var env = std.process.Environ.Map.init(a);
    try env.put("KEY_PASS", "from-env");
    const ctx: Context = .{ .io = io, .env = &env, .root_dir = root, .module_dir = root };
    const out = try resolve(a, ctx, .{
        .name = "release",
        .store_file = .{ .from = .literal, .key = "up.jks" },
        .key_alias = .{ .from = .gradle_property, .key = "ALIAS" },
        .store_password = .{ .from = .properties_file, .key = "pass", .file = "keystore.properties" },
        .key_password = .{ .from = .env, .key = "KEY_PASS" },
    });
    try testing.expectEqualStrings("from-gradle", out.ok.key_alias);
    try testing.expectEqualStrings("from-file", out.ok.store_password);
    try testing.expectEqualStrings("from-env", out.ok.key_password);

    const none = try resolve(a, ctx, .{ .name = "release", .store_file = .{ .from = .env, .key = "UNSET" } });
    try testing.expectEqualStrings("storeFile", none.missing);
}

test "cli -P property overrides ORG_GRADLE_PROJECT env and gradle.properties" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const mod_dir = try fs_util.path.join(a, &.{ root, "app" });
    try fs_util.createDirPath(io, mod_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "gradle.properties", .data = "foo=from-root\nonlyRoot=root\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/gradle.properties", .data = "onlyMod=mod\n" });

    var env = std.process.Environ.Map.init(a);
    try env.put("ORG_GRADLE_PROJECT_foo", "from-env");
    var cli = std.StringHashMap([]const u8).init(a);
    try cli.put("foo", "from-cli");

    const ctx: Context = .{ .io = io, .env = &env, .cli_props = &cli, .root_dir = root, .module_dir = mod_dir };
    try testing.expectEqualStrings("from-cli", (try value(a, ctx, .{ .from = .gradle_property, .key = "foo" })).?);
    const ctx_no_cli: Context = .{ .io = io, .env = &env, .root_dir = root, .module_dir = mod_dir };
    try testing.expectEqualStrings("from-env", (try value(a, ctx_no_cli, .{ .from = .gradle_property, .key = "foo" })).?);
    try testing.expectEqualStrings("root", (try value(a, ctx, .{ .from = .gradle_property, .key = "onlyRoot" })).?);
    try testing.expectEqualStrings("mod", (try value(a, ctx, .{ .from = .gradle_property, .key = "onlyMod" })).?);
}
