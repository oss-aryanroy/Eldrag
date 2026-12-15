//! Minimal reader for `~/.m2/settings.xml` `<servers>` credentials fallback.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");

pub const ServerCreds = struct {
    id: []const u8,
    username: []const u8,
    password: []const u8,
};

pub const ProxyConfig = struct {
    http_proxy: ?[]const u8 = null,
    https_proxy: ?[]const u8 = null,
    no_proxy: ?[]const u8 = null,
};

pub fn loadUserSettings(
    a: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
) ![]const ServerCreds {
    const em = env orelse return &.{};
    const home = em.get("HOME") orelse return &.{};
    var out: std.ArrayList(ServerCreds) = .empty;
    const path = try fs_util.path.join(a, &.{ home, ".m2", "settings.xml" });
    if (fs_util.readFileAlloc(a, io, path, 2 * 1024 * 1024) catch null) |raw| {
        try out.appendSlice(a, try parseSettingsXml(a, raw));
    }
    try out.appendSlice(a, try loadNetrc(a, io, env));
    return out.items;
}

pub fn loadNetrc(
    a: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
) ![]const ServerCreds {
    const em = env orelse return &.{};
    const home = em.get("HOME") orelse return &.{};
    const path = try fs_util.path.join(a, &.{ home, ".netrc" });
    const raw = fs_util.readFileAlloc(a, io, path, 512 * 1024) catch return &.{};
    return parseNetrc(a, raw);
}

pub fn parseNetrc(a: Allocator, text: []const u8) ![]const ServerCreds {
    var out: std.ArrayList(ServerCreds) = .empty;
    var cur_host: ?[]const u8 = null;
    var cur_user: ?[]const u8 = null;
    var cur_pass: ?[]const u8 = null;
    var toks = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (toks.next()) |tk| {
        if (std.mem.eql(u8, tk, "machine")) {
            if (cur_host != null and cur_user != null) {
                try out.append(a, .{
                    .id = cur_host.?,
                    .username = cur_user.?,
                    .password = cur_pass orelse "",
                });
            }
            cur_host = if (toks.next()) |h| try a.dupe(u8, h) else null;
            cur_user = null;
            cur_pass = null;
        } else if (std.mem.eql(u8, tk, "login")) {
            cur_user = if (toks.next()) |u| try a.dupe(u8, u) else null;
        } else if (std.mem.eql(u8, tk, "password")) {
            cur_pass = if (toks.next()) |p| try a.dupe(u8, p) else null;
        }
    }
    if (cur_host != null and cur_user != null) {
        try out.append(a, .{
            .id = cur_host.?,
            .username = cur_user.?,
            .password = cur_pass orelse "",
        });
    }
    return out.items;
}

pub fn detectHttpProxy(
    a: Allocator,
    env: ?*const std.process.Environ.Map,
    props: ?*const std.StringHashMap([]const u8),
) !ProxyConfig {
    var cfg: ProxyConfig = .{};
    if (env) |em| {
        if (em.get("HTTP_PROXY") orelse em.get("http_proxy")) |v| {
            if (v.len > 0) cfg.http_proxy = try a.dupe(u8, v);
        }
        if (em.get("HTTPS_PROXY") orelse em.get("https_proxy")) |v| {
            if (v.len > 0) cfg.https_proxy = try a.dupe(u8, v);
        }
        if (em.get("NO_PROXY") orelse em.get("no_proxy")) |v| {
            if (v.len > 0) cfg.no_proxy = try a.dupe(u8, v);
        }
    }
    if (props) |pm| {
        if (cfg.http_proxy == null) {
            if (pm.get("systemProp.http.proxyHost")) |h| {
                const port = pm.get("systemProp.http.proxyPort") orelse "8080";
                cfg.http_proxy = try std.fmt.allocPrint(a, "http://{s}:{s}", .{ h, port });
            }
        }
        if (cfg.https_proxy == null) {
            if (pm.get("systemProp.https.proxyHost")) |h| {
                const port = pm.get("systemProp.https.proxyPort") orelse "8080";
                cfg.https_proxy = try std.fmt.allocPrint(a, "http://{s}:{s}", .{ h, port });
            }
        }
        if (cfg.no_proxy == null) {
            if (pm.get("systemProp.http.nonProxyHosts")) |np| {
                cfg.no_proxy = try a.dupe(u8, np);
            }
        }
    }
    return cfg;
}

pub fn parseSettingsXml(a: Allocator, xml: []const u8) ![]const ServerCreds {
    const clean = try stripComments(a, xml);
    const servers_body = extractTagBody(clean, "servers") orelse return &.{};

    var out: std.ArrayList(ServerCreds) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, servers_body, pos, "<server>")) |start| {
        const body_start = start + "<server>".len;
        const end = std.mem.indexOfPos(u8, servers_body, body_start, "</server>") orelse break;
        const block = servers_body[body_start..end];
        pos = end + "</server>".len;

        const id_raw = extractTagBody(block, "id") orelse continue;
        const user_raw = extractTagBody(block, "username") orelse continue;
        const pass_raw = extractTagBody(block, "password") orelse continue;

        const id = try decodeXmlEntities(a, std.mem.trim(u8, id_raw, " \t\r\n"));
        const user = try decodeXmlEntities(a, std.mem.trim(u8, user_raw, " \t\r\n"));
        const pass = try decodeXmlEntities(a, std.mem.trim(u8, pass_raw, " \t\r\n"));
        if (id.len == 0 or user.len == 0) continue;

        try out.append(a, .{
            .id = id,
            .username = user,
            .password = pass,
        });
    }

    return out.items;
}

pub fn matchServer(creds: []const ServerCreds, repo_name: ?[]const u8, repo_url: []const u8) ?ServerCreds {
    if (repo_name) |rn| {
        for (creds) |c| {
            if (std.mem.eql(u8, c.id, rn)) return c;
        }
    }
    if (urlHost(repo_url)) |host| {
        for (creds) |c| {
            if (std.mem.eql(u8, c.id, host)) return c;
        }
    }
    return null;
}

fn urlHost(url: []const u8) ?[]const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const after = url[sep + 3 ..];
    const end = std.mem.indexOfAny(u8, after, "/:?") orelse after.len;
    const host = after[0..end];
    return if (host.len > 0) host else null;
}

fn stripComments(a: Allocator, xml: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, xml, "<!--") == null) return xml;
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, xml, pos, "<!--")) |start| {
        try out.appendSlice(a, xml[pos..start]);
        const end = std.mem.indexOfPos(u8, xml, start + 4, "-->") orelse {
            pos = xml.len;
            break;
        };
        pos = end + 3;
    }
    try out.appendSlice(a, xml[pos..]);
    return out.items;
}

fn extractTagBody(xml: []const u8, comptime tag: []const u8) ?[]const u8 {
    const open = std.mem.indexOf(u8, xml, "<" ++ tag ++ ">") orelse return null;
    const start = open + ("<" ++ tag ++ ">").len;
    const close = std.mem.indexOfPos(u8, xml, start, "</" ++ tag ++ ">") orelse return null;
    return xml[start..close];
}

fn decodeXmlEntities(a: Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) return try a.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.startsWith(u8, raw[i..], "&amp;")) {
                try out.append(a, '&');
                i += 5;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&lt;")) {
                try out.append(a, '<');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&gt;")) {
                try out.append(a, '>');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&quot;")) {
                try out.append(a, '"');
                i += 6;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&apos;")) {
                try out.append(a, '\'');
                i += 6;
                continue;
            }
        }
        try out.append(a, raw[i]);
        i += 1;
    }
    return out.items;
}

test "parseSettingsXml extracts Maven server credentials and ignores comments" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const xml =
        \\<settings>
        \\  <servers>
        \\    <!-- <server><id>commented</id><username>x</username><password>y</password></server> -->
        \\    <server>
        \\      <id>github</id>
        \\      <username>alice</username>
        \\      <password>s3cr&amp;t&lt;1&gt;</password>
        \\    </server>
        \\    <server>
        \\      <id>maven.pkg.example.com</id>
        \\      <username>bob</username>
        \\      <password>tok</password>
        \\    </server>
        \\  </servers>
        \\</settings>
    ;

    const creds = try parseSettingsXml(a, xml);
    try testing.expectEqual(@as(usize, 2), creds.len);
    try testing.expectEqualStrings("github", creds[0].id);
    try testing.expectEqualStrings("alice", creds[0].username);
    try testing.expectEqualStrings("s3cr&t<1>", creds[0].password);

    const m1 = matchServer(creds, "github", "https://other.example/maven").?;
    try testing.expectEqualStrings("alice", m1.username);
    const m2 = matchServer(creds, null, "https://maven.pkg.example.com/repo").?;
    try testing.expectEqualStrings("bob", m2.username);
    try testing.expect(matchServer(creds, "unknown", "https://repo1.maven.org/maven2") == null);
}

test "parseNetrc and detectHttpProxy extract fallback credentials and proxy settings" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const netrc =
        \\machine packages.example.com login ci password secret-tok
        \\machine other.example login u2 password p2
    ;
    const creds = try parseNetrc(a, netrc);
    try testing.expectEqual(@as(usize, 2), creds.len);
    try testing.expectEqualStrings("ci", creds[0].username);
    try testing.expectEqualStrings("secret-tok", creds[0].password);

    var props = std.StringHashMap([]const u8).init(a);
    try props.put("systemProp.https.proxyHost", "proxy.corp");
    try props.put("systemProp.https.proxyPort", "3128");
    const proxy = try detectHttpProxy(a, null, &props);
    try testing.expectEqualStrings("http://proxy.corp:3128", proxy.https_proxy.?);
}
