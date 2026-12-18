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
    const ctx: signing.Context = .{ .io = io, .env = null, .cli_props = &ws.cli_properties, .root_dir = ws.root_dir, .module_dir = proj.dir };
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
    return pomXmlWithPackaging(a, io, ws, proj, null);
}

pub fn pomXmlWithPackaging(
    a: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    proj: *const model.ProjectConfig,
    packaging: ?[]const u8,
) ![]const u8 {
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
            .local_file, .local_file_tree => {},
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
    if (packaging) |pkg| try element(a, &out, "  ", "packaging", pkg);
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

/// Generates Gradle Module Metadata v1.1 (`.module`) JSON listing published files and checksums.
pub fn moduleJson(
    a: Allocator,
    io: Io,
    ws: *const model.WorkspaceConfig,
    proj: *const model.ProjectConfig,
    packaging: []const u8,
    files: []const File,
) ![]const u8 {
    const own = try coordinates(a, io, ws, proj);
    var file_entries: std.ArrayList(u8) = .empty;
    var first = true;
    for (files) |f| {
        if (std.mem.eql(u8, f.suffix, ".pom") or std.mem.eql(u8, f.suffix, ".module")) continue;
        if (!first) try file_entries.appendSlice(a, ",");
        first = false;
        const name = try std.fmt.allocPrint(a, "{s}-{s}{s}", .{ own.artifact, own.version, f.suffix });
        try file_entries.print(a,
            \\
            \\        {{"name":"{s}","url":"{s}","size":{d},"sha512":"{s}","sha256":"{s}","sha1":"{s}","md5":"{s}"}}
        , .{
            name,
            name,
            f.bytes.len,
            try hex(a, std.crypto.hash.sha2.Sha512, f.bytes),
            try hex(a, std.crypto.hash.sha2.Sha256, f.bytes),
            try hex(a, std.crypto.hash.Sha1, f.bytes),
            try hex(a, std.crypto.hash.Md5, f.bytes),
        });
    }
    var deps_buf: std.ArrayList(u8) = .empty;
    var d_first = true;
    for (proj.dependencies.items) |d| {
        if (d.scope != .api and d.scope != .implementation) continue;
        if (d.target != .external) continue;
        const ex = d.target.external;
        if (!d_first) try deps_buf.appendSlice(a, ",");
        d_first = false;
        try deps_buf.print(a,
            \\{{"group":"{s}","module":"{s}","version":{{"requires":"{s}"}}}}
        , .{ ex.group, ex.artifact, ex.version });
    }
    return try std.fmt.allocPrint(a,
        \\{{
        \\  "formatVersion": "1.1",
        \\  "component": {{"group": "{s}", "module": "{s}", "version": "{s}"}},
        \\  "createdBy": {{"eldrag": {{"version": "0.1.0"}}}},
        \\  "variants": [
        \\    {{
        \\      "name": "apiElements",
        \\      "attributes": {{"org.gradle.category": "library", "org.gradle.usage": "java-api", "org.gradle.libraryelements": "{s}"}},
        \\      "dependencies": [{s}],
        \\      "files": [{s}]
        \\    }},
        \\    {{
        \\      "name": "runtimeElements",
        \\      "attributes": {{"org.gradle.category": "library", "org.gradle.usage": "java-runtime", "org.gradle.libraryelements": "{s}"}},
        \\      "dependencies": [{s}],
        \\      "files": [{s}]
        \\    }}
        \\  ]
        \\}}
        \\
    , .{ own.group, own.artifact, own.version, packaging, deps_buf.items, file_entries.items, packaging, deps_buf.items, file_entries.items });
}

/// Generates version-level `maven-metadata.xml` for a `-SNAPSHOT` upload.
pub fn snapshotMetadataXml(
    a: Allocator,
    c: Coordinates,
    timestamp: []const u8,
    build_number: u32,
    files: []const File,
) ![]const u8 {
    var sv: std.ArrayList(u8) = .empty;
    const ver_base = if (std.mem.endsWith(u8, c.version, "-SNAPSHOT"))
        c.version[0 .. c.version.len - "-SNAPSHOT".len]
    else
        c.version;
    const ts_ver = try std.fmt.allocPrint(a, "{s}-{s}-{d}", .{ ver_base, timestamp, build_number });
    for (files) |f| {
        const ext = std.mem.trimStart(u8, f.suffix, ".-");
        try sv.print(a,
            \\      <snapshotVersion>
            \\        <extension>{s}</extension>
            \\        <value>{s}</value>
            \\        <updated>{s}</updated>
            \\      </snapshotVersion>
            \\
        , .{ ext, ts_ver, timestamp });
    }
    return try std.fmt.allocPrint(a,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<metadata modelVersion="1.1.0">
        \\  <groupId>{s}</groupId>
        \\  <artifactId>{s}</artifactId>
        \\  <version>{s}</version>
        \\  <versioning>
        \\    <snapshot>
        \\      <timestamp>{s}</timestamp>
        \\      <buildNumber>{d}</buildNumber>
        \\    </snapshot>
        \\    <lastUpdated>{s}</lastUpdated>
        \\    <snapshotVersions>
        \\{s}    </snapshotVersions>
        \\  </versioning>
        \\</metadata>
        \\
    , .{ c.group, c.artifact, c.version, timestamp, build_number, timestamp, sv.items });
}

/// Detach-signs `bytes` via `gpg --batch --yes --armor --detach-sign`. Returns `null` if `gpg` is unavailable.
pub fn signBytesGpg(a: Allocator, gpa: Allocator, io: Io, bytes: []const u8, key_id: ?[]const u8) !?[]const u8 {
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const tag = std.fmt.bytesToHex(rand_bytes, .lower);
    const in_p = try std.fmt.allocPrint(a, "/tmp/eldrag-gpg-{s}.in", .{tag});
    const out_p = try std.fmt.allocPrint(a, "{s}.asc", .{in_p});
    defer fs_util.deleteFileIfExists(io, in_p) catch {};
    defer fs_util.deleteFileIfExists(io, out_p) catch {};
    try fs_util.writeFileAtomic(gpa, io, in_p, bytes);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "gpg", "--batch", "--yes", "--armor", "--detach-sign", "-o", out_p });
    if (key_id) |kid| try argv.appendSlice(a, &.{ "--local-user", kid });
    try argv.append(a, in_p);
    const res = std.process.run(gpa, io, .{ .argv = argv.items }) catch return null;
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    if (!res.term.success() or !fs_util.fileExists(io, out_p)) return null;
    return try fs_util.readFileAlloc(a, io, out_p, 1024 * 1024);
}

pub fn upload(a: Allocator, io: Io, to: Destination, c: Coordinates, files: []const File) !void {
    if (c.group.len == 0) return error.MissingPublicationGroup;
    const group_path = try a.dupe(u8, c.group);
    std.mem.replaceScalar(u8, group_path, '.', '/');
    const artifact_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ group_path, c.artifact });
    const now: u64 = @intCast(Io.Clock.real.now(io).toSeconds());
    const is_snapshot = std.mem.endsWith(u8, c.version, "-SNAPSHOT");
    for (files) |f| {
        try put(a, io, to, try std.fmt.allocPrint(a, "{s}/{s}/{s}-{s}{s}", .{ artifact_path, c.version, c.artifact, c.version, f.suffix }), f.bytes);
    }
    if (is_snapshot and to != .maven_local) {
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = now };
        const day = epoch.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const time = epoch.getDaySeconds();
        const ts = try std.fmt.allocPrint(a, "{d:0>4}{d:0>2}{d:0>2}.{d:0>2}{d:0>2}{d:0>2}", .{
            day.year, month.month.numeric(), month.day_index + 1,
            time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
        });
        const ver_base = c.version[0 .. c.version.len - "-SNAPSHOT".len];
        for (files) |f| {
            try put(a, io, to, try std.fmt.allocPrint(a, "{s}/{s}/{s}-{s}-{s}-1{s}", .{ artifact_path, c.version, c.artifact, ver_base, ts, f.suffix }), f.bytes);
        }
        try put(a, io, to, try std.fmt.allocPrint(a, "{s}/{s}/maven-metadata.xml", .{ artifact_path, c.version }), try snapshotMetadataXml(a, c, ts, 1, files));
    }

    const name = if (to == .maven_local) "maven-metadata-local.xml" else "maven-metadata.xml";
    const rel = try std.fmt.allocPrint(a, "{s}/{s}", .{ artifact_path, name });
    const existing: []const u8 = switch (to) {
        .maven_local, .directory => |root| fs_util.readFileAlloc(a, io, try fs_util.path.join(a, &.{ root, rel }), 4 * 1024 * 1024) catch "",
        .http => |root| (try resolver.httpFetch(a, io, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, rel }))) orelse "",
    };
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

test "pomXmlWithPackaging emits packaging element for AAR publications" {
    var ws = try model.WorkspaceConfig.init(std.testing.allocator, "demo", "/tmp/demo");
    defer ws.deinit();
    const a = ws.alloc();
    var p: model.ProjectConfig = .{
        .path = ":lib",
        .name = "lib",
        .dir = "/tmp/demo/lib",
        .group = "dev.eldrag",
        .version = "1.2.3",
        .has_explicit_version = true,
    };
    try ws.projects.append(a, p);
    _ = &p;
    const xml = try pomXmlWithPackaging(a, std.testing.io, &ws, &ws.projects.items[0], "aar");
    try std.testing.expect(std.mem.indexOf(u8, xml, "<packaging>aar</packaging>") != null);
    const jar_xml = try pomXml(a, std.testing.io, &ws, &ws.projects.items[0]);
    try std.testing.expect(std.mem.indexOf(u8, jar_xml, "<packaging>") == null);

    const mod_json = try moduleJson(a, std.testing.io, &ws, &ws.projects.items[0], "aar", &.{.{ .suffix = ".aar", .bytes = "AAR" }});
    try std.testing.expect(std.mem.indexOf(u8, mod_json, "\"formatVersion\": \"1.1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mod_json, "lib-1.2.3.aar") != null);

    const snap_xml = try snapshotMetadataXml(a, .{ .group = "dev.eldrag", .artifact = "lib", .version = "1.2.3-SNAPSHOT" }, "20261228.101112", 1, &.{.{ .suffix = ".jar", .bytes = "JAR" }});
    try std.testing.expect(std.mem.indexOf(u8, snap_xml, "<timestamp>20261228.101112</timestamp>") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap_xml, "1.2.3-20261228.101112-1") != null);
}
