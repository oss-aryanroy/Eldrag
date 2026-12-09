//! `maven-publish`: a library's POM, jars and checksums, into ~/.m2, a folder or an HTTP repository.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("model/build_model.zig");
const fs_util = @import("fs_util.zig");
const resolver = @import("deps/resolver.zig");
const signing = @import("android/signing.zig");

pub const Coordinates = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
};

/// A file beside the POM: `<artifact>-<version><suffix>`.
pub const File = struct {
    suffix: []const u8,
    bytes: []const u8,
};

pub fn coordinates(a: Allocator, io: Io, ws: *const model.WorkspaceConfig, proj: *const model.ProjectConfig) !Coordinates {
    const ctx: signing.Context = .{ .io = io, .env = null, .root_dir = ws.root_dir, .module_dir = proj.dir };
    const group = proj.publish.group orelse if (proj.group.len > 0) proj.group else (try signing.value(a, ctx, .{ .from = .gradle_property, .key = "group" })) orelse "";
    const version = proj.publish.version orelse if (proj.has_explicit_version) proj.version else (try signing.value(a, ctx, .{ .from = .gradle_property, .key = "version" })) orelse "unspecified";
    return .{ .group = group, .artifact = proj.publish.artifact orelse proj.name, .version = version };
}

fn escape(a: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, c),
    };
}

fn element(a: Allocator, out: *std.ArrayList(u8), indent: []const u8, name: []const u8, text: []const u8) !void {
    try out.print(a, "{s}<{s}>", .{ indent, name });
    try escape(a, out, text);
    try out.print(a, "</{s}>\n", .{name});
}

/// `implementation` is `runtime` to a consumer and `api` is `compile`, as Gradle writes it.
pub fn pomXml(a: Allocator, io: Io, ws: *const model.WorkspaceConfig, proj: *const model.ProjectConfig) ![]const u8 {
    const own = try coordinates(a, io, ws, proj);
    var managed: std.ArrayList(u8) = .empty;
    var deps: std.ArrayList(u8) = .empty;
    var has_stdlib = false;

    for (proj.dependencies.items) |dep| {
        const scope: []const u8 = switch (dep.scope) {
            .api => "compile",
            .implementation, .runtime_only => "runtime",
            else => continue,
        };
        switch (dep.target) {
            .project => |path| {
                const other = ws.findProject(path) orelse return error.UnknownProjectDependency;
                const c = try coordinates(a, io, ws, other);
                try dependency(a, &deps, c.group, c.artifact, c.version, null, scope, &.{});
            },
            .external => |e| {
                if (std.mem.eql(u8, e.group, "org.jetbrains.kotlin") and std.mem.startsWith(u8, e.artifact, "kotlin-stdlib")) has_stdlib = true;
                if (e.is_platform) {
                    try dependency(a, &managed, e.group, e.artifact, e.version, null, "import", &.{});
                } else {
                    try dependency(a, &deps, e.group, e.artifact, e.version, e.classifier, scope, e.exclusions);
                }
            },
        }
    }
    // The Kotlin plugin adds the standard library without being asked.
    if (proj.hasKotlin() and !has_stdlib) {
        try dependency(a, &deps, "org.jetbrains.kotlin", "kotlin-stdlib", proj.kotlinVersion(), null, "compile", &.{});
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<project xmlns="http://maven.apache.org/POM/4.0.0" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
        \\  <modelVersion>4.0.0</modelVersion>
        \\
    );
    try element(a, &out, "  ", "groupId", own.group);
    try element(a, &out, "  ", "artifactId", own.artifact);
    try element(a, &out, "  ", "version", own.version);
    if (proj.publish.pom.len > 0) try out.print(a, "  {s}\n", .{proj.publish.pom});
    if (managed.items.len > 0) try out.print(a, "  <dependencyManagement>\n  <dependencies>\n{s}  </dependencies>\n  </dependencyManagement>\n", .{managed.items});
    if (deps.items.len > 0) try out.print(a, "  <dependencies>\n{s}  </dependencies>\n", .{deps.items});
    try out.appendSlice(a, "</project>\n");
    return out.items;
}

fn dependency(a: Allocator, out: *std.ArrayList(u8), group: []const u8, artifact: []const u8, version: []const u8, classifier: ?[]const u8, scope: []const u8, exclusions: []const model.Exclusion) !void {
    try out.appendSlice(a, "    <dependency>\n");
    try element(a, out, "      ", "groupId", group);
    try element(a, out, "      ", "artifactId", artifact);
    if (version.len > 0) try element(a, out, "      ", "version", version);
    if (classifier) |c| try element(a, out, "      ", "classifier", c);
    if (std.mem.eql(u8, scope, "import")) try element(a, out, "      ", "type", "pom");
    try element(a, out, "      ", "scope", scope);
    if (exclusions.len > 0) {
        try out.appendSlice(a, "      <exclusions>\n");
        for (exclusions) |x| {
            try out.appendSlice(a, "        <exclusion>\n");
            try element(a, out, "          ", "groupId", x.group orelse "*");
            try element(a, out, "          ", "artifactId", x.module orelse "*");
            try out.appendSlice(a, "        </exclusion>\n");
        }
        try out.appendSlice(a, "      </exclusions>\n");
    }
    try out.appendSlice(a, "    </dependency>\n");
}

/// The versions already published, plus this one.
pub fn metadataXml(a: Allocator, existing: []const u8, c: Coordinates, unix_seconds: u64) ![]const u8 {
    var versions: std.ArrayList(u8) = .empty;
    var rest = existing;
    if (std.mem.indexOf(u8, rest, "<versions>")) |at| {
        rest = rest[at..];
        while (std.mem.indexOf(u8, rest, "<version>")) |start| {
            rest = rest[start + "<version>".len ..];
            const end = std.mem.indexOf(u8, rest, "</version>") orelse break;
            if (!std.mem.eql(u8, rest[0..end], c.version)) try element(a, &versions, "      ", "version", rest[0..end]);
        }
    }
    try element(a, &versions, "      ", "version", c.version);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<metadata>\n");
    try element(a, &out, "  ", "groupId", c.group);
    try element(a, &out, "  ", "artifactId", c.artifact);
    try out.appendSlice(a, "  <versioning>\n");
    try element(a, &out, "    ", "latest", c.version);
    if (!std.mem.endsWith(u8, c.version, "-SNAPSHOT")) try element(a, &out, "    ", "release", c.version);
    try out.print(a, "    <versions>\n{s}    </versions>\n", .{versions.items});

    const epoch: std.time.epoch.EpochSeconds = .{ .secs = unix_seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    try out.print(a, "    <lastUpdated>{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}</lastUpdated>\n", .{
        day.year,               month.month.numeric(),     month.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
    try out.appendSlice(a, "  </versioning>\n</metadata>\n");
    return out.items;
}

pub const Destination = union(enum) {
    /// ~/.m2/repository: no checksums, as Maven and Gradle leave it.
    maven_local: []const u8,
    directory: []const u8,
    http: []const u8,
};

/// Where a repository of `publishing {}` points.
pub fn destination(a: Allocator, ws: *const model.WorkspaceConfig, proj: *const model.ProjectConfig, repo: model.RepoSpec, local_m2: ?[]const u8) !Destination {
    if (repo.kind == .maven_local) return .{ .maven_local = local_m2 orelse return error.NoHomeDirectory };
    var url = repo.url;
    if (url.len == 0) return error.UnreadableRepositoryUrl;
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) return .{ .http = url };
    if (std.mem.startsWith(u8, url, "file:")) url = if (std.mem.startsWith(u8, url, "file://")) url["file://".len..] else url["file:".len..];
    if (std.mem.indexOf(u8, url, "://") != null) return error.UnsupportedRepositoryProtocol;
    inline for (.{
        .{ "$buildDir", proj.dir, "build" },
        .{ "$rootBuildDir", ws.root_dir, "build" },
        .{ "$rootDir", ws.root_dir, "" },
    }) |entry| {
        if (std.mem.startsWith(u8, url, entry[0])) {
            return .{ .directory = try fs_util.path.join(a, &.{ entry[1], entry[2], std.mem.trimStart(u8, url[entry[0].len..], "/") }) };
        }
    }
    return .{ .directory = try fs_util.resolvePath(a, proj.dir, url) };
}

fn hex(a: Allocator, comptime Hash: type, bytes: []const u8) ![]const u8 {
    var digest: [Hash.digest_length]u8 = undefined;
    Hash.hash(bytes, &digest, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn put(a: Allocator, io: Io, to: Destination, rel: []const u8, bytes: []const u8) !void {
    const checksums = [_][2][]const u8{
        .{ ".md5", try hex(a, std.crypto.hash.Md5, bytes) },
        .{ ".sha1", try hex(a, std.crypto.hash.Sha1, bytes) },
        .{ ".sha256", try hex(a, std.crypto.hash.sha2.Sha256, bytes) },
        .{ ".sha512", try hex(a, std.crypto.hash.sha2.Sha512, bytes) },
    };
    switch (to) {
        .maven_local => |root| try fs_util.writeFile(io, try fs_util.path.join(a, &.{ root, rel }), bytes),
        .directory => |root| {
            const path = try fs_util.path.join(a, &.{ root, rel });
            try fs_util.writeFile(io, path, bytes);
            for (checksums) |c| try fs_util.writeFile(io, try std.mem.concat(a, u8, &.{ path, c[0] }), c[1]);
        },
        .http => |root| {
            const url = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, rel });
            try resolver.httpPut(a, io, url, bytes);
            for (checksums) |c| try resolver.httpPut(a, io, try std.mem.concat(a, u8, &.{ url, c[0] }), c[1]);
        },
    }
}

/// ponytail: SNAPSHOT versions are uploaded under their plain names, without Gradle's timestamped copies.
pub fn upload(a: Allocator, io: Io, to: Destination, c: Coordinates, files: []const File) !void {
    if (c.group.len == 0) return error.MissingPublicationGroup;
    const group_path = try a.dupe(u8, c.group);
    std.mem.replaceScalar(u8, group_path, '.', '/');
    const artifact_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ group_path, c.artifact });
    for (files) |f| {
        try put(a, io, to, try std.fmt.allocPrint(a, "{s}/{s}/{s}-{s}{s}", .{ artifact_path, c.version, c.artifact, c.version, f.suffix }), f.bytes);
    }

    const name = if (to == .maven_local) "maven-metadata-local.xml" else "maven-metadata.xml";
    const rel = try std.fmt.allocPrint(a, "{s}/{s}", .{ artifact_path, name });
    const existing: []const u8 = switch (to) {
        .maven_local, .directory => |root| fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ root, rel }), 4 * 1024 * 1024) catch "",
        .http => |root| (try resolver.httpFetch(a, io, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, rel }))) orelse "",
    };
    const now: u64 = @intCast(Io.Clock.real.now(io).toSeconds());
    try put(a, io, to, rel, try metadataXml(a, existing, c, now));
}

test "published metadata keeps earlier versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c: Coordinates = .{ .group = "g", .artifact = "a", .version = "1.1" };
    const first = try metadataXml(a, "", .{ .group = "g", .artifact = "a", .version = "1.0" }, 0);
    const second = try metadataXml(a, first, c, 86_400 + 3_661);
    try std.testing.expect(std.mem.indexOf(u8, second, "<version>1.0</version>") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "<version>1.1</version>") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "<lastUpdated>19700102010101</lastUpdated>") != null);
    // Publishing a version again does not list it twice.
    try std.testing.expectEqual(2, std.mem.count(u8, try metadataXml(a, second, c, 0), "      <version>"));
}
