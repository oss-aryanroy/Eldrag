const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("build_model.zig");
const version_catalog = @import("version_catalog.zig");
const diagnostics = @import("../diagnostics.zig");

pub const TokenKind = enum {
    ident,
    string,
    number,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    dot,
    comma,
    eq,
    colon,
    lt,
    gt,
    newline,
    semi,
    other,
    eof,
};

pub const Token = struct {
    kind: TokenKind,
    text: []const u8,
    line: u32,
    col: u32,
    single_quoted: bool = false,
};

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,

    pub fn tokenize(alloc: Allocator, src: []const u8) ![]Token {
        var lex: Lexer = .{ .src = src };
        var tokens: std.ArrayList(Token) = .empty;
        errdefer tokens.deinit(alloc);

        while (lex.pos < lex.src.len) {
            const c = lex.src[lex.pos];
            if (c == ' ' or c == '\t' or c == '\r') {
                lex.advance(1);
                continue;
            }
            if (c == '\n') {
                try tokens.append(alloc, .{ .kind = .newline, .text = "\n", .line = lex.line, .col = lex.col });
                lex.advance(1);
                continue;
            }
            if (c == '/' and lex.pos + 1 < lex.src.len) {
                if (lex.src[lex.pos + 1] == '/') {
                    while (lex.pos < lex.src.len and lex.src[lex.pos] != '\n') lex.advance(1);
                    continue;
                }
                if (lex.src[lex.pos + 1] == '*') {
                    lex.advance(2);
                    while (lex.pos + 1 < lex.src.len) {
                        if (lex.src[lex.pos] == '*' and lex.src[lex.pos + 1] == '/') {
                            lex.advance(2);
                            break;
                        }
                        lex.advance(1);
                    } else {
                        lex.pos = lex.src.len;
                    }
                    continue;
                }
            }

            const start_line = lex.line;
            const start_col = lex.col;

            if (c == '"' or c == '\'') {
                const str_val = try lex.readString(alloc, c);
                try tokens.append(alloc, .{ .kind = .string, .text = str_val, .line = start_line, .col = start_col, .single_quoted = (c == '\'') });
                continue;
            }
            if (c == '`') {
                lex.advance(1);
                const s_start = lex.pos;
                while (lex.pos < lex.src.len and lex.src[lex.pos] != '`') lex.advance(1);
                const text = lex.src[s_start..lex.pos];
                if (lex.pos < lex.src.len) lex.advance(1);
                try tokens.append(alloc, .{ .kind = .ident, .text = text, .line = start_line, .col = start_col });
                continue;
            }

            if (std.ascii.isAlphabetic(c) or c == '_') {
                const start = lex.pos;
                while (lex.pos < lex.src.len) {
                    const ch = lex.src[lex.pos];
                    if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
                        lex.advance(1);
                    } else break;
                }
                try tokens.append(alloc, .{ .kind = .ident, .text = lex.src[start..lex.pos], .line = start_line, .col = start_col });
                continue;
            }

            if (std.ascii.isDigit(c)) {
                const start = lex.pos;
                while (lex.pos < lex.src.len and (std.ascii.isDigit(lex.src[lex.pos]) or lex.src[lex.pos] == '.')) {
                    lex.advance(1);
                }
                try tokens.append(alloc, .{ .kind = .number, .text = lex.src[start..lex.pos], .line = start_line, .col = start_col });
                continue;
            }

            const kind: TokenKind = switch (c) {
                '{' => .lbrace,
                '}' => .rbrace,
                '(' => .lparen,
                ')' => .rparen,
                '[' => .lbracket,
                ']' => .rbracket,
                '.' => .dot,
                ',' => .comma,
                '=' => .eq,
                ':' => .colon,
                '<' => .lt,
                '>' => .gt,
                ';' => .semi,
                else => .other,
            };
            try tokens.append(alloc, .{ .kind = kind, .text = lex.src[lex.pos .. lex.pos + 1], .line = start_line, .col = start_col });
            lex.advance(1);
        }

        try tokens.append(alloc, .{ .kind = .eof, .text = "", .line = lex.line, .col = lex.col });
        return try tokens.toOwnedSlice(alloc);
    }

    fn advance(self: *Lexer, n: usize) void {
        var i: usize = 0;
        while (i < n and self.pos < self.src.len) : (i += 1) {
            if (self.src[self.pos] == '\n') {
                self.line += 1;
                self.col = 1;
            } else {
                self.col += 1;
            }
            self.pos += 1;
        }
    }

    fn readString(self: *Lexer, alloc: Allocator, quote: u8) ![]const u8 {
        self.advance(1);
        // Triple-quoted?
        if (self.pos + 1 < self.src.len and self.src[self.pos] == quote and self.src[self.pos + 1] == quote) {
            self.advance(2);
            const start = self.pos;
            while (self.pos + 2 < self.src.len) {
                if (self.src[self.pos] == quote and self.src[self.pos + 1] == quote and self.src[self.pos + 2] == quote) {
                    const slice = self.src[start..self.pos];
                    self.advance(3);
                    return try alloc.dupe(u8, slice);
                }
                self.advance(1);
            }
            const rest = self.src[start..self.src.len];
            self.pos = self.src.len;
            return try alloc.dupe(u8, rest);
        }

        var out: std.ArrayList(u8) = .empty;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == quote) {
                self.advance(1);
                break;
            }
            if (ch == '\\' and self.pos + 1 < self.src.len) {
                self.advance(1);
                const esc = self.src[self.pos];
                const mapped: u8 = switch (esc) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    '\\' => '\\',
                    '"' => '"',
                    '\'' => '\'',
                    '$' => '$',
                    else => esc,
                };
                try out.append(alloc, mapped);
                self.advance(1);
                continue;
            }
            try out.append(alloc, ch);
            self.advance(1);
        }
        return try out.toOwnedSlice(alloc);
    }
};

const Parser = struct {
    alloc: Allocator,
    tokens: []const Token,
    idx: usize = 0,
    file_path: []const u8,
    catalog: ?*const version_catalog.VersionCatalog = null,
    catalogs: ?*const std.StringHashMap(*const version_catalog.VersionCatalog) = null,
    ext_vars_in: ?*const std.StringHashMap([]const u8) = null,
    local_vars: std.StringHashMap([]const u8),
    action_patches: std.StringHashMap(*model.ProjectPatch),
    diags: *diagnostics.DiagnosticBag,
    compat_issues: *std.ArrayList(model.CompatIssue),

    fn lookupCatalog(self: *const Parser, name: []const u8) ?*const version_catalog.VersionCatalog {
        if (self.catalogs) |map| {
            if (map.get(name)) |c| return c;
        }
        if (std.mem.eql(u8, name, "libs")) return self.catalog;
        return null;
    }

    fn peek(self: *const Parser) Token {
        if (self.idx >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[self.idx];
    }

    fn peekAt(self: *const Parser, offset: usize) Token {
        const i = self.idx + offset;
        if (i >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[i];
    }

    fn next(self: *Parser) Token {
        const t = self.peek();
        if (self.idx + 1 < self.tokens.len) self.idx += 1;
        return t;
    }

    fn skipSeps(self: *Parser) void {
        while (true) {
            const k = self.peek().kind;
            if (k == .newline or k == .semi) {
                _ = self.next();
            } else break;
        }
    }

    fn skipNewlines(self: *Parser) void {
        while (self.peek().kind == .newline) _ = self.next();
    }

    fn matchKind(self: *Parser, kind: TokenKind) bool {
        if (self.peek().kind == kind) {
            _ = self.next();
            return true;
        }
        return false;
    }

    fn skipBalanced(self: *Parser, open: TokenKind, close: TokenKind) void {
        if (!self.matchKind(open)) return;
        var depth: usize = 1;
        while (depth > 0 and self.peek().kind != .eof) {
            const t = self.next();
            if (t.kind == open) depth += 1 else if (t.kind == close) depth -= 1;
        }
    }

    fn skipUnknownStatement(self: *Parser) void {
        while (self.peek().kind != .eof) {
            const k = self.peek().kind;
            if (k == .newline or k == .semi or k == .rbrace) {
                if (k != .rbrace) _ = self.next();
                return;
            }
            if (k == .lbrace) {
                self.skipBalanced(.lbrace, .rbrace);
                return;
            }
            if (k == .lparen) {
                self.skipBalanced(.lparen, .rparen);
                continue;
            }
            _ = self.next();
        }
    }

    fn recordCompatIssue(
        self: *Parser,
        tok: Token,
        code: []const u8,
        msg: []const u8,
        hint: []const u8,
    ) !void {
        const dup_code = try self.alloc.dupe(u8, code);
        const dup_msg = try self.alloc.dupe(u8, msg);
        const dup_file = try self.alloc.dupe(u8, self.file_path);
        try self.compat_issues.append(self.alloc, .{
            .tier = .tier2_tooling_bridge,
            .code = dup_code,
            .message = dup_msg,
            .file = dup_file,
            .line = tok.line,
            .col = tok.col,
        });
        try self.diags.add(
            .warning,
            code,
            msg,
            .{ .file = self.file_path, .line = tok.line, .col = tok.col },
            hint,
            .tier2_tooling_bridge,
        );
    }

    fn expectStringOrIdentValue(self: *Parser) ?[]const u8 {
        const t = self.peek();
        if (t.kind == .string) {
            _ = self.next();
            return interpolateString(self, t) catch t.text;
        }
        if (t.kind == .number) {
            _ = self.next();
            return t.text;
        }
        if (t.kind == .ident) {
            _ = self.next();
            return t.text;
        }
        return null;
    }

    fn lookupVar(self: *const Parser, raw_name: []const u8) ?[]const u8 {
        const prefixes = [_][]const u8{ "rootProject.ext.", "project.ext.", "ext." };
        var key = raw_name;
        for (prefixes) |pref| {
            if (std.mem.startsWith(u8, raw_name, pref)) {
                key = raw_name[pref.len..];
                break;
            }
        }
        if (self.local_vars.get(raw_name)) |v| return v;
        if (self.local_vars.get(key)) |v| return v;
        if (self.ext_vars_in) |ev| {
            if (ev.get(raw_name)) |v| return v;
            if (ev.get(key)) |v| return v;
        }
        return null;
    }

    /// Parses `.set("foo")`, `("foo")`, or `= "foo"` or `"foo"` (Groovy/Kotlin setter forms).
    fn parseAssignedString(self: *Parser) ?[]const u8 {
        if (self.matchKind(.dot)) {
            if (self.peek().kind == .ident and std.mem.eql(u8, self.peek().text, "set")) {
                _ = self.next();
                if (self.matchKind(.lparen)) {
                    self.skipNewlines();
                    const v = self.expectStringOrIdentValue();
                    self.skipNewlines();
                    _ = self.matchKind(.rparen);
                    return v;
                }
            }
        }
        if (self.matchKind(.eq)) {
            self.skipNewlines();
            if (self.peek().kind == .ident and (std.mem.eql(u8, self.peek().text, "uri") or std.mem.eql(u8, self.peek().text, "file"))) {
                _ = self.next();
                if (self.matchKind(.lparen)) {
                    const v = self.expectStringOrIdentValue();
                    _ = self.matchKind(.rparen);
                    return v;
                }
                return self.expectStringOrIdentValue();
            }
            return self.expectStringOrIdentValue();
        }
        if (self.matchKind(.lparen)) {
            self.skipNewlines();
            const v = self.expectStringOrIdentValue();
            self.skipNewlines();
            _ = self.matchKind(.rparen);
            return v;
        }
        return self.expectStringOrIdentValue();
    }
};

pub fn parseSettings(
    alloc: Allocator,
    content: []const u8,
    file_path: []const u8,
    diags: *diagnostics.DiagnosticBag,
) !model.SettingsModel {
    const tokens = try Lexer.tokenize(alloc, content);
    var out: model.SettingsModel = .{};
    var p: Parser = .{
        .alloc = alloc,
        .tokens = tokens,
        .file_path = file_path,
        .local_vars = std.StringHashMap([]const u8).init(alloc),
        .action_patches = std.StringHashMap(*model.ProjectPatch).init(alloc),
        .diags = diags,
        .compat_issues = &out.compat_issues,
    };

    // Track custom projectDir mappings before normalizing
    var custom_dirs = std.StringHashMap([]const u8).init(alloc);

    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "rootProject")) {
            _ = p.next();
            if (p.matchKind(.dot) and p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "name")) {
                _ = p.next();
                if (p.parseAssignedString()) |name| {
                    out.root_name = try alloc.dupe(u8, name);
                }
            } else {
                p.skipUnknownStatement();
            }
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "include")) {
            _ = p.next();
            const has_paren = p.matchKind(.lparen);
            while (p.peek().kind != .eof) {
                if (has_paren) p.skipNewlines();
                if (has_paren and p.peek().kind == .rparen) {
                    _ = p.next();
                    break;
                }
                if (!has_paren and (p.peek().kind == .newline or p.peek().kind == .semi or p.peek().kind == .rbrace)) {
                    break;
                }
                if (p.peek().kind == .comma) {
                    _ = p.next();
                    continue;
                }
                if (p.peek().kind == .string) {
                    const s = p.next().text;
                    const gpath = try model.normalizeProjectPath(alloc, s);
                    const rel = try model.projectPathToRelDir(alloc, gpath);
                    try out.subprojects.append(alloc, .{
                        .gradle_path = gpath,
                        .rel_dir = rel,
                    });
                    continue;
                }
                break;
            }
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "project")) {
            _ = p.next();
            if (p.matchKind(.lparen)) {
                const proj_str = p.expectStringOrIdentValue();
                _ = p.matchKind(.rparen);
                if (proj_str != null and p.matchKind(.dot) and p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "projectDir")) {
                    _ = p.next();
                    if (parseProjectDirExpr(&p)) |dir_val| {
                        const norm = try model.normalizeProjectPath(alloc, proj_str.?);
                        try custom_dirs.put(norm, try alloc.dupe(u8, dir_val));
                        continue;
                    }
                }
            }
            p.skipUnknownStatement();
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "pluginManagement")) {
            _ = p.next();
            p.skipBalanced(.lbrace, .rbrace);
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "dependencyResolutionManagement")) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "repositories")) {
                        _ = p.next();
                        try parseRepositoriesBlock(&p, &out.shared_repos, false);
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "versionCatalogs")) {
                        _ = p.next();
                        if (p.matchKind(.lbrace)) {
                            while (true) {
                                p.skipSeps();
                                const vt = p.peek();
                                if (vt.kind == .eof or vt.kind == .rbrace) {
                                    _ = p.matchKind(.rbrace);
                                    break;
                                }
                                if (vt.kind != .ident) {
                                    _ = p.next();
                                    continue;
                                }
                                var cname = p.next().text;
                                if ((std.mem.eql(u8, cname, "create") or std.mem.eql(u8, cname, "register") or std.mem.eql(u8, cname, "maybeCreate")) and p.matchKind(.lparen)) {
                                    if (p.peek().kind == .string) cname = p.next().text;
                                    while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                                    _ = p.matchKind(.rparen);
                                }
                                if (p.matchKind(.lbrace)) {
                                    while (true) {
                                        p.skipSeps();
                                        if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                                            _ = p.matchKind(.rbrace);
                                            break;
                                        }
                                        if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "from")) {
                                            _ = p.next();
                                            for (takeStatement(&p)) |ft| {
                                                if (ft.kind == .string) {
                                                    try out.version_catalogs.append(alloc, .{
                                                        .key = try alloc.dupe(u8, cname),
                                                        .val = try alloc.dupe(u8, ft.text),
                                                    });
                                                    break;
                                                }
                                            }
                                            continue;
                                        }
                                        p.skipUnknownStatement();
                                    }
                                }
                            }
                        }
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "repositoriesMode")) {
                        _ = p.next();
                        p.skipUnknownStatement();
                    } else {
                        p.skipUnknownStatement();
                    }
                }
            }
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "plugins")) {
            _ = p.next();
            p.skipBalanced(.lbrace, .rbrace);
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "buildCache")) {
            _ = p.next();
            try parseBuildCacheBlock(&p, &out.remote_cache);
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "includeBuild")) {
            _ = p.next();
            const has_paren = p.matchKind(.lparen);
            if (p.peek().kind == .string) {
                const inc_path = p.next().text;
                if (inc_path.len > 0) try out.included_builds.append(alloc, try alloc.dupe(u8, inc_path));
            }
            if (has_paren) {
                while (p.peek().kind != .rparen and p.peek().kind != .eof) _ = p.next();
                _ = p.matchKind(.rparen);
            }
            if (p.peek().kind == .lbrace) p.skipBalanced(.lbrace, .rbrace);
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "extensions")) {
            _ = p.next();
            p.skipUnknownStatement();
            try p.recordCompatIssue(tok, "COMPAT_SETTINGS_EXT", "settings extensions.configure(...) hook (e.g., React Native autolinking)", "delegated to Tier 2/3 Gradle bridge");
            continue;
        }

        const msg = try std.fmt.allocPrint(alloc, "unrecognized statement '{s}' in settings script", .{tok.text});
        try p.recordCompatIssue(tok, "COMPAT_SETTINGS", msg, "declarative settings constructs (rootProject.name, include, repositories) are supported natively");
        _ = p.next();
        p.skipUnknownStatement();
    }

    for (out.subprojects.items) |*sp| {
        if (custom_dirs.get(sp.gradle_path)) |cd| {
            sp.rel_dir = cd;
        }
    }

    return out;
}

pub const ParsedBuildScript = struct {
    project_patch: model.ProjectPatch = .{},
    allprojects_patch: model.ProjectPatch = .{},
    subprojects_patch: model.ProjectPatch = .{},
    ext_vars: std.StringHashMap([]const u8),
    applied_scripts: std.ArrayList([]const u8) = .empty,
    compat_issues: std.ArrayList(model.CompatIssue) = .empty,

    pub fn init(alloc: Allocator) ParsedBuildScript {
        return .{
            .ext_vars = std.StringHashMap([]const u8).init(alloc),
        };
    }
};

pub fn parseBuildScript(
    alloc: Allocator,
    content: []const u8,
    file_path: []const u8,
    diags: *diagnostics.DiagnosticBag,
) !ParsedBuildScript {
    return parseBuildScriptWithContext(alloc, content, file_path, null, null, diags);
}

pub fn parseBuildScriptWithCatalog(
    alloc: Allocator,
    content: []const u8,
    file_path: []const u8,
    catalog: ?*const version_catalog.VersionCatalog,
    diags: *diagnostics.DiagnosticBag,
) !ParsedBuildScript {
    return parseBuildScriptWithContext(alloc, content, file_path, catalog, null, diags);
}

pub fn parseBuildScriptWithContext(
    alloc: Allocator,
    content: []const u8,
    file_path: []const u8,
    catalog: ?*const version_catalog.VersionCatalog,
    known_vars: ?*const std.StringHashMap([]const u8),
    diags: *diagnostics.DiagnosticBag,
) !ParsedBuildScript {
    return parseBuildScriptWithCatalogs(alloc, content, file_path, catalog, null, known_vars, diags);
}

pub fn parseBuildScriptWithCatalogs(
    alloc: Allocator,
    content: []const u8,
    file_path: []const u8,
    catalog: ?*const version_catalog.VersionCatalog,
    catalogs: ?*const std.StringHashMap(*const version_catalog.VersionCatalog),
    known_vars: ?*const std.StringHashMap([]const u8),
    diags: *diagnostics.DiagnosticBag,
) !ParsedBuildScript {
    const tokens = try Lexer.tokenize(alloc, content);
    var result = ParsedBuildScript.init(alloc);
    var p: Parser = .{
        .alloc = alloc,
        .tokens = tokens,
        .file_path = file_path,
        .catalog = catalog,
        .catalogs = catalogs,
        .ext_vars_in = known_vars,
        .local_vars = std.StringHashMap([]const u8).init(alloc),
        .action_patches = std.StringHashMap(*model.ProjectPatch).init(alloc),
        .diags = diags,
        .compat_issues = &result.compat_issues,
    };

    try parseBlockBody(&p, &result.project_patch, &result, false);
    return result;
}

/// Interpolates `$var` and `${expr}` in double-quoted strings (and Kotlin `.kts` strings).
/// Leaves Groovy single-quoted `'...'` strings literal and leaves unknown placeholders intact
/// so `$buildDir`, `$rootDir`, etc. continue flowing through unchanged.
fn interpolateString(p: *const Parser, tok: Token) ![]const u8 {
    if (tok.single_quoted and !std.mem.endsWith(u8, p.file_path, ".kts")) return tok.text;
    const s = tok.text;
    if (std.mem.indexOfScalar(u8, s, '$') == null) return s;

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var changed = false;
    while (i < s.len) {
        if (s[i] != '$') {
            try out.append(p.alloc, s[i]);
            i += 1;
            continue;
        }
        if (i + 1 < s.len and s[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, s, i + 2, '}')) |close| {
                const expr = std.mem.trim(u8, s[i + 2 .. close], " \t");
                if (p.lookupVar(expr)) |val| {
                    try out.appendSlice(p.alloc, val);
                    i = close + 1;
                    changed = true;
                    continue;
                }
            }
            try out.append(p.alloc, s[i]);
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_' or s[end] == '.')) : (end += 1) {}
        if (end > i + 1) {
            const name = std.mem.trimEnd(u8, s[i + 1 .. end], ".");
            if (name.len > 0) {
                if (p.lookupVar(name)) |val| {
                    try out.appendSlice(p.alloc, val);
                    i = i + 1 + name.len;
                    changed = true;
                    continue;
                }
            }
        }
        try out.append(p.alloc, s[i]);
        i += 1;
    }
    if (!changed) return s;
    return try out.toOwnedSlice(p.alloc);
}

fn parseBlockBody(
    p: *Parser,
    target: *model.ProjectPatch,
    root_result: ?*ParsedBuildScript,
    stop_at_rbrace: bool,
) anyerror!void {
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (stop_at_rbrace and tok.kind == .rbrace) {
            _ = p.next();
            break;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "plugins")) {
            _ = p.next();
            if (p.matchKind(.dot)) {
                try parsePluginsDirective(p, target);
            } else {
                try parsePluginsBlock(p, target);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "apply")) {
            _ = p.next();
            try parseApplyStatement(p, target, root_result);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "group")) {
            _ = p.next();
            if (p.parseAssignedString()) |v| {
                target.group = try p.alloc.dupe(u8, v);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "version")) {
            _ = p.next();
            if (p.parseAssignedString()) |v| {
                target.version = try p.alloc.dupe(u8, v);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "repositories")) {
            _ = p.next();
            try parseRepositoriesBlock(p, &target.repositories, false);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "configurations")) {
            _ = p.next();
            try parseConfigurationsBlock(p, &target.resolution_strategy);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "dependencies")) {
            _ = p.next();
            if (p.matchKind(.dot)) {
                try parseDependenciesDirective(p, target);
            } else {
                try parseDependenciesBlock(p, target);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "java")) {
            _ = p.next();
            try parseJavaBlock(p, &target.java);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "publishing")) {
            _ = p.next();
            try parsePublishingBlock(p, &target.publish);
            continue;
        }
        // The same block where the `publishing` accessor does not exist (`subprojects {}` in Kotlin).
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "configure") and isPublishingExtension(p)) {
            while (p.peek().kind != .lbrace and p.peek().kind != .eof) _ = p.next();
            try parsePublishingBlock(p, &target.publish);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "kotlin")) {
            _ = p.next();
            try parseKotlinBlock(p, &target.kotlin, target);
            if (target.java.toolchain_version == null) {
                if (target.kotlin.jvm_target) |jt| {
                    if (std.fmt.parseInt(u16, jt, 10)) |rel| target.java.toolchain_version = rel else |_| {}
                }
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "application")) {
            _ = p.next();
            try parseApplicationBlock(p, &target.java);
            continue;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "sourceCompatibility") or std.mem.eql(u8, tok.text, "targetCompatibility"))) {
            const is_src = std.mem.eql(u8, tok.text, "sourceCompatibility");
            _ = p.next();
            if (parseJavaVersionValue(p)) |jv| {
                if (is_src) target.java.source_compat = jv else target.java.target_compat = jv;
                if (std.fmt.parseInt(u16, jv, 10)) |rel| {
                    target.java.release = rel;
                } else |_| {}
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "mainClassName")) {
            _ = p.next();
            if (p.parseAssignedString()) |mc| {
                target.java.main_class = try p.alloc.dupe(u8, mc);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "tasks")) {
            _ = p.next();
            try parseTasksDirective(p, target);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "allprojects") and root_result != null) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                try parseBlockBody(p, &root_result.?.allprojects_patch, null, true);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "subprojects") and root_result != null) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                try parseBlockBody(p, &root_result.?.subprojects_patch, null, true);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "assetPack")) {
            _ = p.next();
            try parseAssetPackBlock(p, &target.android);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "test")) {
            _ = p.next();
            try parseTestBlock(p, target);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "jar")) {
            _ = p.next();
            p.skipBalanced(.lbrace, .rbrace);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "buildscript")) {
            _ = p.next();
            if (root_result) |rr| {
                try parseBuildscriptBlock(p, rr);
            } else {
                p.skipBalanced(.lbrace, .rbrace);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "ext")) {
            _ = p.next();
            if (p.matchKind(.dot) and p.peek().kind == .ident) {
                const k = p.next().text;
                if (try readDottedOrScalarValue(p)) |v| {
                    const resolved = p.lookupVar(v) orelse v;
                    const key_dup = try p.alloc.dupe(u8, k);
                    const val_dup = try p.alloc.dupe(u8, resolved);
                    try p.local_vars.put(key_dup, val_dup);
                    if (root_result) |rr| try rr.ext_vars.put(key_dup, val_dup);
                } else {
                    p.skipUnknownStatement();
                }
            } else if (root_result) |rr| {
                try parseExtBlock(p, &rr.ext_vars);
            } else {
                p.skipBalanced(.lbrace, .rbrace);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "extra") and p.peekAt(1).kind == .lbracket) {
            _ = p.next();
            _ = p.matchKind(.lbracket);
            const k = if (p.peek().kind == .string) p.next().text else null;
            _ = p.matchKind(.rbracket);
            if (k) |key_s| {
                if (try readDottedOrScalarValue(p)) |v| {
                    const resolved = p.lookupVar(v) orelse v;
                    const key_dup = try p.alloc.dupe(u8, key_s);
                    const val_dup = try p.alloc.dupe(u8, resolved);
                    try p.local_vars.put(key_dup, val_dup);
                    if (root_result) |rr| try rr.ext_vars.put(key_dup, val_dup);
                    continue;
                }
            }
            p.skipUnknownStatement();
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "android")) {
            _ = p.next();
            try parseAndroidBlock(p, &target.android, &target.kotlin, target);
            try p.recordCompatIssue(tok, "COMPAT_ANDROID", "Android Gradle Plugin configuration block", "Android APK/NDK builds execute via Tier 3 Ephemeral Gradle Bridge");
            continue;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "ksp") or std.mem.eql(u8, tok.text, "kapt") or std.mem.eql(u8, tok.text, "room"))) {
            _ = p.next();
            try parseProcessorArgs(p, &target.android);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "allOpen")) {
            _ = p.next();
            try parseAnnotationList(p, &target.kotlin.all_open_annotations);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "noArg")) {
            _ = p.next();
            try parseAnnotationList(p, &target.kotlin.no_arg_annotations);
            continue;
        }
        // The Hilt plugin's own switches tune work Eldrag does not split up in the first place.
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "hilt")) {
            _ = p.next();
            p.skipSeps();
            p.skipBalanced(.lbrace, .rbrace);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "baselineProfile")) {
            _ = p.next();
            p.skipBalanced(.lbrace, .rbrace);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "import")) {
            _ = p.next();
            p.skipUnknownStatement();
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "composeCompiler")) {
            _ = p.next();
            try parseComposeCompilerBlock(p, &target.kotlin);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "secrets")) {
            _ = p.next();
            try parseSecretsBlock(p, &target.android);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "protobuf")) {
            _ = p.next();
            try parseProtobufBlock(p, &target.android);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "sqldelight")) {
            _ = p.next();
            try parseSqlDelightBlock(p, &target.android);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "extensions") and
            p.peekAt(1).kind == .dot and p.peekAt(2).kind == .ident and std.mem.eql(u8, p.peekAt(2).text, "configure"))
        {
            _ = p.next(); // extensions
            _ = p.next(); // .
            _ = p.next(); // configure
            var is_android_ext = false;
            var is_pub_ext = false;
            if (p.matchKind(.lt)) {
                var depth: usize = 1;
                while (depth > 0 and p.peek().kind != .eof) {
                    const tk = p.next();
                    if (tk.kind == .lt) {
                        depth += 1;
                    } else if (tk.kind == .gt) {
                        depth -= 1;
                    } else if (tk.kind == .ident) {
                        if (isAndroidExtensionTypeName(tk.text)) is_android_ext = true;
                        if (std.mem.eql(u8, tk.text, "PublishingExtension")) is_pub_ext = true;
                    }
                }
            }
            if (p.matchKind(.lparen)) {
                var depth: usize = 1;
                while (depth > 0 and p.peek().kind != .eof) {
                    const tk = p.next();
                    if (tk.kind == .lparen) {
                        depth += 1;
                    } else if (tk.kind == .rparen) {
                        depth -= 1;
                    } else if (tk.kind == .ident or tk.kind == .string) {
                        if (isAndroidExtensionTypeName(tk.text) or std.mem.eql(u8, tk.text, "android")) is_android_ext = true;
                        if (std.mem.eql(u8, tk.text, "PublishingExtension") or std.mem.eql(u8, tk.text, "publishing")) is_pub_ext = true;
                    }
                }
            }
            p.skipNewlines();
            if (is_android_ext and p.peek().kind == .lbrace) {
                try parseAndroidBlock(p, &target.android, &target.kotlin, target);
            } else if (is_pub_ext and p.peek().kind == .lbrace) {
                try parsePublishingBlock(p, &target.publish);
            } else if (p.peek().kind == .lbrace) {
                p.skipBalanced(.lbrace, .rbrace);
            } else {
                p.skipUnknownStatement();
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "react")) {
            _ = p.next();
            target.android.is_react_native = true;
            try parseReactBlock(p, &target.android.react);
            try p.recordCompatIssue(tok, "COMPAT_REACT_NATIVE", "React Native Gradle Plugin configuration block", "React Native autolinking & Hermes bundling execute via Tier 3 Ephemeral Gradle Bridge");
            continue;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "def") or std.mem.eql(u8, tok.text, "val"))) {
            _ = p.next();
            if (p.peek().kind == .ident and p.peekAt(1).kind == .eq) {
                const name = p.next().text;
                _ = p.next(); // '='
                p.skipNewlines();
                if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "Action")) {
                    _ = p.next(); // Action
                    if (p.matchKind(.lt)) {
                        var depth: usize = 1;
                        while (depth > 0 and p.peek().kind != .eof) {
                            const tk = p.next();
                            if (tk.kind == .lt) depth += 1 else if (tk.kind == .gt) depth -= 1;
                        }
                    }
                    if (p.matchKind(.lparen)) {
                        var depth: usize = 1;
                        while (depth > 0 and p.peek().kind != .eof) {
                            const tk = p.next();
                            if (tk.kind == .lparen) depth += 1 else if (tk.kind == .rparen) depth -= 1;
                        }
                    }
                    p.skipNewlines();
                    if (p.matchKind(.lbrace)) {
                        const action_patch = try p.alloc.create(model.ProjectPatch);
                        action_patch.* = .{};
                        try parseBlockBody(p, action_patch, null, true);
                        try p.action_patches.put(try p.alloc.dupe(u8, name), action_patch);
                        continue;
                    }
                }
                const stmt = takeStatement(p);
                if (stmt.len == 1 and (stmt[0].kind == .string or stmt[0].kind == .number or
                    (stmt[0].kind == .ident and (std.mem.eql(u8, stmt[0].text, "true") or std.mem.eql(u8, stmt[0].text, "false")))))
                {
                    const val_raw = if (stmt[0].kind == .string) try interpolateString(p, stmt[0]) else stmt[0].text;
                    const key_dup = try p.alloc.dupe(u8, name);
                    const val_dup = try p.alloc.dupe(u8, val_raw);
                    try p.local_vars.put(key_dup, val_dup);
                    if (root_result) |rr| try rr.ext_vars.put(key_dup, val_dup);
                } else if (stmt.len >= 1 and stmt[0].kind == .ident) {
                    var chain: std.ArrayList(u8) = .empty;
                    var valid_chain = true;
                    for (stmt, 0..) |st, si| {
                        if (si % 2 == 0) {
                            if (st.kind != .ident) {
                                valid_chain = false;
                                break;
                            }
                            try chain.appendSlice(p.alloc, st.text);
                        } else {
                            if (st.kind != .dot) {
                                valid_chain = false;
                                break;
                            }
                            try chain.append(p.alloc, '.');
                        }
                    }
                    if (valid_chain) {
                        if (p.lookupVar(chain.items)) |val| {
                            const key_dup = try p.alloc.dupe(u8, name);
                            const val_dup = try p.alloc.dupe(u8, val);
                            try p.local_vars.put(key_dup, val_dup);
                            if (root_result) |rr| try rr.ext_vars.put(key_dup, val_dup);
                        }
                    }
                }
            } else {
                p.skipUnknownStatement();
            }
            continue;
        }

        // `rootProject.allprojects { repositories { ... } }` in a module: the module gets those repositories.
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "rootProject") and p.peekAt(1).kind == .dot and p.peekAt(3).kind == .lbrace and
            (std.mem.eql(u8, p.peekAt(2).text, "allprojects") or std.mem.eql(u8, p.peekAt(2).text, "subprojects")))
        {
            for (0..4) |_| _ = p.next();
            try parseBlockBody(p, target, null, true);
            continue;
        }

        // Unrecognized statement -> record Tier 2 compatibility diagnostic and skip cleanly
        const msg = try std.fmt.allocPrint(p.alloc, "imperative/unsupported Gradle DSL construct '{s}'", .{tok.text});
        try p.recordCompatIssue(
            tok,
            "COMPAT_DSL",
            msg,
            "Tier 1 supports declarative Gradle DSL blocks; imperative logic requires Tier 2 Gradle Tooling Bridge",
        );
        _ = p.next();
        p.skipUnknownStatement();
    }
}

/// A version on a Kotlin or KSP plugin counts even with `apply false`: that is where multi-module builds declare it.
fn noteToolVersion(p: *Parser, target: *model.ProjectPatch, kind: model.PluginKind, version: ?[]const u8) !void {
    const v = version orelse return;
    if (std.mem.indexOfScalar(u8, v, '$') != null) return;
    switch (kind) {
        .kotlin_jvm, .kotlin_android, .kotlin_multiplatform, .kotlin_compose, .kotlin_kapt, .kotlin_serialization => {
            if (target.kotlin.version == null) target.kotlin.version = try p.alloc.dupe(u8, v);
        },
        .ksp => {
            if (target.android.ksp_version == null) target.android.ksp_version = try p.alloc.dupe(u8, v);
        },
        .sqldelight => {
            if (target.android.sqldelight_version == null) target.android.sqldelight_version = try p.alloc.dupe(u8, v);
        },
        else => {},
    }
}

fn isAndroidExtensionTypeName(name: []const u8) bool {
    return std.mem.eql(u8, name, "CommonExtension") or
        std.mem.eql(u8, name, "ApplicationExtension") or
        std.mem.eql(u8, name, "LibraryExtension") or
        std.mem.eql(u8, name, "BaseExtension") or
        std.mem.eql(u8, name, "TestedExtension");
}

fn parsePluginsDirective(p: *Parser, target: *model.ProjectPatch) anyerror!void {
    if (p.peek().kind != .ident) {
        p.skipUnknownStatement();
        return;
    }
    const method = p.next().text;
    if (std.mem.eql(u8, method, "withId")) {
        var pid: ?[]const u8 = null;
        var action_name: ?[]const u8 = null;
        if (p.matchKind(.lparen)) {
            p.skipNewlines();
            pid = p.expectStringOrIdentValue();
            while (p.peek().kind != .eof and p.peek().kind != .rparen) {
                if (p.peek().kind == .comma or p.peek().kind == .newline) {
                    _ = p.next();
                    continue;
                }
                if (p.peek().kind == .ident and action_name == null) {
                    action_name = p.next().text;
                } else {
                    _ = p.next();
                }
            }
            _ = p.matchKind(.rparen);
        } else {
            pid = p.expectStringOrIdentValue();
        }
        p.skipNewlines();
        var chosen_patch: ?*const model.ProjectPatch = null;
        if (p.matchKind(.lbrace)) {
            const patch = try p.alloc.create(model.ProjectPatch);
            patch.* = .{};
            try parseBlockBody(p, patch, null, true);
            chosen_patch = patch;
        } else if (action_name) |an| {
            if (p.action_patches.get(an)) |existing| {
                chosen_patch = existing;
            }
        }
        if (pid) |id_str| {
            if (chosen_patch) |cp| {
                try target.plugin_patches.append(p.alloc, .{
                    .plugin_id = try p.alloc.dupe(u8, id_str),
                    .patch = cp,
                });
            }
        }
        return;
    }
    if (std.mem.eql(u8, method, "withType")) {
        if (p.matchKind(.lt)) {
            var depth: usize = 1;
            while (depth > 0 and p.peek().kind != .eof) {
                const tk = p.next();
                if (tk.kind == .lt) depth += 1 else if (tk.kind == .gt) depth -= 1;
            }
        }
        if (p.matchKind(.lparen)) {
            var depth: usize = 1;
            while (depth > 0 and p.peek().kind != .eof) {
                const tk = p.next();
                if (tk.kind == .lparen) depth += 1 else if (tk.kind == .rparen) depth -= 1;
            }
        }
        p.skipNewlines();
        if (p.peek().kind == .lbrace) p.skipBalanced(.lbrace, .rbrace);
        return;
    }
    p.skipUnknownStatement();
}

fn parseDependenciesDirective(p: *Parser, target: *model.ProjectPatch) Allocator.Error!void {
    if (p.peek().kind != .ident) {
        p.skipUnknownStatement();
        return;
    }
    const method = p.next().text;
    if (std.mem.eql(u8, method, "add") and p.matchKind(.lparen)) {
        p.skipNewlines();
        const scope_str = if (p.peek().kind == .string) p.next().text else null;
        p.skipNewlines();
        _ = p.matchKind(.comma);
        p.skipNewlines();
        if (scope_str) |ss| {
            var scope_opt: ?model.DepScope = model.DepScope.fromString(ss);
            var variant_opt: ?[]const u8 = null;
            if (scope_opt == null) {
                if (variantConfiguration(ss)) |vc| {
                    scope_opt = vc.scope;
                    variant_opt = vc.variant;
                }
            }
            if (scope_opt) |sc| {
                const before = target.dependencies.items.len;
                try parseDependencyEntry(p, target, sc);
                if (variant_opt) |vq| {
                    for (target.dependencies.items[before..]) |*d| d.variant = try p.alloc.dupe(u8, vq);
                }
            } else {
                var depth: usize = 1;
                while (depth > 0 and p.peek().kind != .eof) {
                    const tk = p.next();
                    if (tk.kind == .lparen) depth += 1 else if (tk.kind == .rparen) depth -= 1;
                }
                return;
            }
        }
        p.skipNewlines();
        while (p.peek().kind != .eof and p.peek().kind != .rparen and p.peek().kind != .newline and p.peek().kind != .rbrace) {
            _ = p.next();
        }
        _ = p.matchKind(.rparen);
        return;
    }
    p.skipUnknownStatement();
}

fn parseSqlDelightBoolProp(p: *Parser) bool {
    if (p.matchKind(.dot)) {
        if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "set")) {
            _ = p.next();
        }
    }
    for (takeStatement(p)) |tk| {
        if (boolValue(p, tk.text)) |b| return b;
    }
    return false;
}

fn parseSqlDelightStringProp(p: *Parser) !?[]const u8 {
    if (p.matchKind(.dot)) {
        if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "set")) {
            _ = p.next();
        }
    }
    _ = p.matchKind(.eq);
    var last_str: ?[]const u8 = null;
    for (takeStatement(p)) |tk| {
        if (tk.kind == .string) {
            last_str = try p.alloc.dupe(u8, try interpolateString(p, tk));
        }
    }
    return last_str;
}

fn parseSqlDelightBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var dbs: std.ArrayList(model.SqlDelightDatabaseSpec) = .empty;
    try dbs.appendSlice(p.alloc, android.sqldelight_databases);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "databases")) {
            _ = p.next();
            if (!p.matchKind(.lbrace)) {
                p.skipUnknownStatement();
                continue;
            }
            while (true) {
                p.skipSeps();
                const dt = p.peek();
                if (dt.kind == .eof or dt.kind == .rbrace) {
                    _ = p.matchKind(.rbrace);
                    break;
                }
                if (dt.kind != .ident and dt.kind != .string) {
                    _ = p.next();
                    continue;
                }
                var db_name = p.next().text;
                if ((std.mem.eql(u8, db_name, "create") or std.mem.eql(u8, db_name, "register") or std.mem.eql(u8, db_name, "named")) and p.matchKind(.lparen)) {
                    if (p.peek().kind == .string) db_name = p.next().text;
                    while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                    _ = p.matchKind(.rparen);
                }
                if (!p.matchKind(.lbrace)) {
                    p.skipUnknownStatement();
                    continue;
                }
                var spec: model.SqlDelightDatabaseSpec = .{
                    .name = try p.alloc.dupe(u8, db_name),
                    .package_name = "",
                };
                var src_dirs: std.ArrayList([]const u8) = .empty;
                while (true) {
                    p.skipSeps();
                    const ft = p.peek();
                    if (ft.kind == .eof or ft.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (ft.kind == .ident) {
                        const k = p.next().text;
                        if (std.mem.eql(u8, k, "packageName")) {
                            if (try parseSqlDelightStringProp(p)) |v| spec.package_name = v;
                            continue;
                        }
                        if (std.mem.eql(u8, k, "schemaOutputDirectory")) {
                            if (try parseSqlDelightStringProp(p)) |v| spec.schema_output_dir = v;
                            continue;
                        }
                        if (std.mem.eql(u8, k, "dialect")) {
                            if (p.matchKind(.lparen)) {
                                p.skipNewlines();
                                if (p.peek().kind == .string) {
                                    spec.dialect = try p.alloc.dupe(u8, try interpolateString(p, p.next()));
                                } else if (p.peek().kind == .ident) {
                                    if (std.mem.eql(u8, p.peek().text, "rootProject") and p.peekAt(1).kind == .dot and p.lookupCatalog(p.peekAt(2).text) != null) {
                                        _ = p.next();
                                        _ = p.next();
                                    }
                                    if (p.lookupCatalog(p.peek().text) != null) {
                                        if (try readDottedChain(p)) |cd| {
                                            if (std.mem.indexOfScalar(u8, cd, '.')) |d1| {
                                                if (p.lookupCatalog(cd[0..d1])) |cat| {
                                                    if (cat.lookupLibrary(p.alloc, cd[d1 + 1 ..])) |lib| {
                                                        spec.dialect = try std.fmt.allocPrint(p.alloc, "{s}:{s}:{s}", .{ lib.group, lib.artifact, lib.version });
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                                _ = p.matchKind(.rparen);
                            } else {
                                if (try parseSqlDelightStringProp(p)) |v| spec.dialect = v;
                            }
                            continue;
                        }
                        if (std.mem.eql(u8, k, "srcDirs")) {
                            if (p.matchKind(.dot)) {
                                if (p.peek().kind == .ident) _ = p.next();
                            }
                            for (takeStatement(p)) |tk| {
                                if (tk.kind == .string) try src_dirs.append(p.alloc, try p.alloc.dupe(u8, try interpolateString(p, tk)));
                            }
                            continue;
                        }
                        if (std.mem.eql(u8, k, "deriveSchemaFromMigrations")) {
                            spec.derive_schema_from_migrations = parseSqlDelightBoolProp(p);
                            continue;
                        }
                        if (std.mem.eql(u8, k, "generateAsync")) {
                            spec.generate_async = parseSqlDelightBoolProp(p);
                            continue;
                        }
                        if (std.mem.eql(u8, k, "treatNullAsUnknownForEquality")) {
                            spec.treat_null_as_unknown_for_equality = parseSqlDelightBoolProp(p);
                            continue;
                        }
                        if (std.mem.eql(u8, k, "expandSelectStar")) {
                            spec.expand_select_star = parseSqlDelightBoolProp(p);
                            continue;
                        }
                    }
                    p.skipUnknownStatement();
                }
                if (src_dirs.items.len > 0) spec.src_dirs = src_dirs.items;
                if (spec.package_name.len > 0) try dbs.append(p.alloc, spec);
            }
            continue;
        }
        p.skipUnknownStatement();
    }
    android.sqldelight_databases = dbs.items;
}

fn parsePluginsBlock(p: *Parser, target: *model.ProjectPatch) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }

    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }

        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "java") or
            std.mem.eql(u8, tok.text, "java-library") or
            std.mem.eql(u8, tok.text, "application") or
            std.mem.eql(u8, tok.text, "maven-publish") or
            std.mem.eql(u8, tok.text, "groovy")))
        {
            const id_tok = p.next().text;
            try target.addPlugin(p.alloc, .{
                .kind = model.PluginKind.fromId(id_tok),
                .id = try p.alloc.dupe(u8, id_tok),
            });
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "id")) {
            _ = p.next();
            var pid: ?[]const u8 = null;
            if (p.matchKind(.lparen)) {
                pid = p.expectStringOrIdentValue();
                _ = p.matchKind(.rparen);
            } else {
                pid = p.expectStringOrIdentValue();
            }

            var ver: ?[]const u8 = null;
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "version")) {
                _ = p.next();
                if (p.matchKind(.lparen)) {
                    ver = p.expectStringOrIdentValue();
                    _ = p.matchKind(.rparen);
                } else {
                    ver = p.expectStringOrIdentValue();
                }
            }
            if (pid) |id_str| try noteToolVersion(p, target, model.PluginKind.fromId(id_str), ver);
            // Optional `apply false`
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "apply")) {
                _ = p.next();
                if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "false")) {
                    _ = p.next();
                    continue;
                }
                _ = p.expectStringOrIdentValue();
            }

            if (pid) |id_str| {
                const kind = model.PluginKind.fromId(id_str);
                try target.addPlugin(p.alloc, .{
                    .kind = kind,
                    .id = try p.alloc.dupe(u8, id_str),
                    .version = if (ver) |v| try p.alloc.dupe(u8, v) else null,
                });
                if (kind == .unknown) {
                    const msg = try std.fmt.allocPrint(p.alloc, "third-party Gradle plugin '{s}' is not executed natively in Tier 1", .{id_str});
                    try p.recordCompatIssue(tok, "COMPAT_PLUGIN", msg, "plugin requires Tier 2/3 Gradle execution");
                }
            }
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "kotlin")) {
            _ = p.next();
            var sub: ?[]const u8 = null;
            if (p.matchKind(.lparen)) {
                sub = p.expectStringOrIdentValue();
                _ = p.matchKind(.rparen);
            } else {
                sub = p.expectStringOrIdentValue();
            }
            var ver: ?[]const u8 = null;
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "version")) {
                _ = p.next();
                ver = p.expectStringOrIdentValue();
            }
            if (ver != null) try noteToolVersion(p, target, .kotlin_jvm, ver);
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "apply")) {
                _ = p.next();
                if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "false")) {
                    _ = p.next();
                    continue;
                }
            }
            if (sub) |s| {
                if (std.mem.eql(u8, s, "jvm")) {
                    try target.addPlugin(p.alloc, .{
                        .kind = .kotlin_jvm,
                        .id = "org.jetbrains.kotlin.jvm",
                        .version = if (ver) |v| try p.alloc.dupe(u8, v) else null,
                    });
                } else {
                    const full_id = try std.fmt.allocPrint(p.alloc, "org.jetbrains.kotlin.{s}", .{s});
                    try target.addPlugin(p.alloc, .{
                        .kind = model.PluginKind.fromId(full_id),
                        .id = full_id,
                        .version = if (ver) |v| try p.alloc.dupe(u8, v) else null,
                    });
                }
            }
            continue;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "alias")) {
            _ = p.next();
            var catalog_dotted: ?[]const u8 = null;
            if (p.matchKind(.lparen)) {
                catalog_dotted = try readDottedChain(p);
                _ = p.matchKind(.rparen);
            } else {
                catalog_dotted = try readDottedChain(p);
            }
            var apply_enabled = true;
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "apply")) {
                _ = p.next();
                if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "false")) {
                    _ = p.next();
                    apply_enabled = false;
                } else {
                    _ = p.expectStringOrIdentValue();
                }
            }
            if (catalog_dotted) |cd| {
                if (std.mem.indexOfScalar(u8, cd, '.')) |d1| {
                    const cname = cd[0..d1];
                    const rest = cd[d1 + 1 ..];
                    if (std.mem.startsWith(u8, rest, "plugins.")) {
                        if (p.lookupCatalog(cname)) |cat| {
                            if (cat.lookupPlugin(p.alloc, rest["plugins.".len..])) |cp| {
                                try noteToolVersion(p, target, model.PluginKind.fromId(cp.id), cp.version);
                            }
                        }
                    }
                }
            }
            if (apply_enabled) {
                if (catalog_dotted) |cd| {
                    if (std.mem.indexOfScalar(u8, cd, '.')) |d1| {
                        const cname = cd[0..d1];
                        const rest = cd[d1 + 1 ..];
                        if (std.mem.startsWith(u8, rest, "plugins.")) {
                            if (p.lookupCatalog(cname)) |cat| {
                                if (cat.lookupPlugin(p.alloc, rest["plugins.".len..])) |cp| {
                                    const kind = model.PluginKind.fromId(cp.id);
                                    try target.addPlugin(p.alloc, .{
                                        .kind = kind,
                                        .id = try p.alloc.dupe(u8, cp.id),
                                        .version = if (cp.version) |v| try p.alloc.dupe(u8, v) else null,
                                    });
                                    continue;
                                }
                            }
                        }
                    }
                }
                const msg = try std.fmt.allocPrint(p.alloc, "unresolved plugin alias '{s}'", .{catalog_dotted orelse "alias"});
                try p.recordCompatIssue(tok, "COMPAT_PLUGIN", msg, "ensure gradle/libs.versions.toml defines the referenced plugin alias");
            }
            continue;
        }

        const msg = try std.fmt.allocPrint(p.alloc, "unsupported plugins block entry '{s}'", .{tok.text});
        try p.recordCompatIssue(tok, "COMPAT_PLUGIN", msg, "use standard id(\"...\") or kotlin(\"jvm\") plugin declarations");
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn parseApplyStatement(p: *Parser, target: *model.ProjectPatch, root_result: ?*ParsedBuildScript) !void {
    const start_tok = p.peek();
    const has_paren = p.matchKind(.lparen);
    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "plugin")) {
        _ = p.next();
        if (p.matchKind(.eq) or p.matchKind(.colon)) {
            if (p.expectStringOrIdentValue()) |pid| {
                const kind = model.PluginKind.fromId(pid);
                try target.addPlugin(p.alloc, .{
                    .kind = kind,
                    .id = try p.alloc.dupe(u8, pid),
                });
                if (has_paren) _ = p.matchKind(.rparen);
                return;
            }
        }
    }
    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "from")) {
        _ = p.next();
        if (p.matchKind(.eq) or p.matchKind(.colon)) {
            var from_path: ?[]const u8 = null;
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "file")) {
                _ = p.next();
                if (p.matchKind(.lparen)) {
                    if (p.peek().kind == .string) from_path = try interpolateString(p, p.next());
                    _ = p.matchKind(.rparen);
                }
            } else if (p.peek().kind == .string) {
                from_path = try interpolateString(p, p.next());
            }
            if (has_paren) {
                while (p.peek().kind != .rparen and p.peek().kind != .eof) _ = p.next();
                _ = p.matchKind(.rparen);
            }
            if (from_path) |fp_val| {
                if (fp_val.len > 0) {
                    if (root_result) |rr| {
                        try rr.applied_scripts.append(p.alloc, try p.alloc.dupe(u8, fp_val));
                    }
                    return;
                }
            }
        }
    }
    if (has_paren) {
        while (p.peek().kind != .rparen and p.peek().kind != .eof) _ = p.next();
        _ = p.matchKind(.rparen);
    } else {
        p.skipUnknownStatement();
    }
    try p.recordCompatIssue(start_tok, "COMPAT_APPLY", "imperative apply(...) script/plugin reference", "use declarative plugins { ... } block where possible");
}

/// The local cache is Eldrag's own; only an HTTP remote matters.
fn parseBuildCacheBlock(p: *Parser, out: *?model.RemoteCache) !void {
    if (!p.matchKind(.lbrace)) return p.skipUnknownStatement();
    while (true) {
        p.skipSeps();
        const tok = p.next();
        if (tok.kind == .eof or tok.kind == .rbrace) return;
        const is_remote = std.mem.eql(u8, tok.text, "remote");
        // `remote<HttpBuildCache>`, `remote(HttpBuildCache::class)`
        while (p.peek().kind != .lbrace and p.peek().kind != .newline and p.peek().kind != .rbrace and p.peek().kind != .eof) _ = p.next();
        if (!is_remote or !p.matchKind(.lbrace)) {
            if (p.peek().kind == .lbrace) p.skipBalanced(.lbrace, .rbrace);
            continue;
        }
        var remote: model.RemoteCache = .{ .url = "" };
        var enabled = true;
        while (true) {
            p.skipSeps();
            const key = p.next();
            if (key.kind == .eof or key.kind == .rbrace) break;
            if (std.mem.eql(u8, key.text, "url") or std.mem.eql(u8, key.text, "setUrl")) {
                if (p.parseAssignedString()) |url| {
                    if (std.mem.indexOfScalar(u8, url, '$') == null) remote.url = try p.alloc.dupe(u8, std.mem.trimEnd(u8, url, "/"));
                }
            } else if (std.mem.eql(u8, key.text, "credentials")) {
                var unused = false;
                remote.credentials = try parseCredentials(p, &unused);
            } else if (std.mem.eql(u8, key.text, "push") or std.mem.eql(u8, key.text, "isPush") or std.mem.eql(u8, key.text, "isEnabled") or std.mem.eql(u8, key.text, "enabled")) {
                const expr = takeStatement(p);
                var literal: ?bool = null;
                var from_env = false;
                var name: ?[]const u8 = null;
                for (expr) |t| {
                    if (std.mem.eql(u8, t.text, "true")) literal = true;
                    if (std.mem.eql(u8, t.text, "false")) literal = false;
                    if (std.mem.eql(u8, t.text, "getenv")) from_env = true;
                    if (t.kind == .string) name = t.text;
                }
                if (std.mem.endsWith(u8, key.text, "nabled")) {
                    enabled = literal orelse true;
                } else if (literal) |on| {
                    remote.push = on;
                } else if (from_env and name != null) {
                    remote.push_env = try p.alloc.dupe(u8, name.?);
                }
            }
        }
        if (enabled and remote.url.len > 0) out.* = remote;
    }
}

fn parseRepoContentBlock(p: *Parser, cf: *model.RepoContentFilter, is_maven_content: bool) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var ig: std.ArrayList([]const u8) = .empty;
    try ig.appendSlice(p.alloc, cf.include_groups);
    var eg: std.ArrayList([]const u8) = .empty;
    try eg.appendSlice(p.alloc, cf.exclude_groups);
    var ir: std.ArrayList([]const u8) = .empty;
    try ir.appendSlice(p.alloc, cf.include_group_by_regex);
    var im: std.ArrayList([]const u8) = .empty;
    try im.appendSlice(p.alloc, cf.include_modules);
    var em: std.ArrayList([]const u8) = .empty;
    try em.appendSlice(p.alloc, cf.exclude_modules);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (is_maven_content or std.mem.eql(u8, k, "releasesOnly") or std.mem.eql(u8, k, "snapshotsOnly")) {
                if (std.mem.eql(u8, k, "releasesOnly")) cf.releases_only = true;
                if (std.mem.eql(u8, k, "snapshotsOnly")) cf.snapshots_only = true;
                _ = takeStatement(p);
                continue;
            }
            if (std.mem.eql(u8, k, "includeGroup")) {
                for (takeStatement(p)) |tk| if (tk.kind == .string) try ig.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                continue;
            }
            if (std.mem.eql(u8, k, "excludeGroup")) {
                for (takeStatement(p)) |tk| if (tk.kind == .string) try eg.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                continue;
            }
            if (std.mem.eql(u8, k, "includeGroupByRegex")) {
                for (takeStatement(p)) |tk| if (tk.kind == .string) try ir.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                continue;
            }
            if (std.mem.eql(u8, k, "includeModule")) {
                var g: ?[]const u8 = null;
                var m: ?[]const u8 = null;
                for (takeStatement(p)) |tk| {
                    if (tk.kind != .string) continue;
                    if (g == null) g = tk.text else m = tk.text;
                }
                if (g != null and m != null) try im.append(p.alloc, try std.fmt.allocPrint(p.alloc, "{s}:{s}", .{ g.?, m.? }));
                continue;
            }
            if (std.mem.eql(u8, k, "excludeModule")) {
                var g: ?[]const u8 = null;
                var m: ?[]const u8 = null;
                for (takeStatement(p)) |tk| {
                    if (tk.kind != .string) continue;
                    if (g == null) g = tk.text else m = tk.text;
                }
                if (g != null and m != null) try em.append(p.alloc, try std.fmt.allocPrint(p.alloc, "{s}:{s}", .{ g.?, m.? }));
                continue;
            }
        }
        p.skipUnknownStatement();
    }
    cf.include_groups = ig.items;
    cf.exclude_groups = eg.items;
    cf.include_group_by_regex = ir.items;
    cf.include_modules = im.items;
    cf.exclude_modules = em.items;
}

fn parseConfigurationsBlock(p: *Parser, strat: *model.ResolutionStrategy) !void {
    if (p.matchKind(.dot)) {
        const call = p.peek().text;
        if (std.mem.eql(u8, call, "all") or std.mem.eql(u8, call, "configureEach")) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    const tok = p.peek();
                    if (tok.kind == .eof or tok.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (tok.kind == .ident and std.mem.eql(u8, tok.text, "resolutionStrategy")) {
                        _ = p.next();
                        try parseResolutionStrategyBlock(p, strat);
                        continue;
                    }
                    p.skipUnknownStatement();
                }
            }
            return;
        }
        p.skipUnknownStatement();
        return;
    }
    if (p.matchKind(.lbrace)) {
        while (true) {
            p.skipSeps();
            const tok = p.peek();
            if (tok.kind == .eof or tok.kind == .rbrace) {
                _ = p.matchKind(.rbrace);
                break;
            }
            if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "all") or std.mem.eql(u8, tok.text, "configureEach"))) {
                _ = p.next();
                if (p.matchKind(.lbrace)) {
                    while (true) {
                        p.skipSeps();
                        const it = p.peek();
                        if (it.kind == .eof or it.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (it.kind == .ident and std.mem.eql(u8, it.text, "resolutionStrategy")) {
                            _ = p.next();
                            try parseResolutionStrategyBlock(p, strat);
                            continue;
                        }
                        p.skipUnknownStatement();
                    }
                }
                continue;
            }
            p.skipUnknownStatement();
        }
    } else {
        p.skipUnknownStatement();
    }
}

fn parseResolutionStrategyBlock(p: *Parser, strat: *model.ResolutionStrategy) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var forced: std.ArrayList(model.ExternalDep) = .empty;
    try forced.appendSlice(p.alloc, strat.forced_versions);
    var subs: std.ArrayList(model.DepSubstitution) = .empty;
    try subs.appendSlice(p.alloc, strat.substitutions);
    var rules: std.ArrayList(model.EachDepRule) = .empty;
    try rules.appendSlice(p.alloc, strat.each_dep_rules);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (std.mem.eql(u8, k, "force")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) {
                        if (model.parseCoordSpec(p.alloc, tk.text) catch null) |ext| {
                            try forced.append(p.alloc, ext);
                        }
                    }
                }
                continue;
            }
            if (std.mem.eql(u8, k, "failOnVersionConflict")) {
                strat.fail_on_version_conflict = true;
                _ = takeStatement(p);
                continue;
            }
            if (std.mem.eql(u8, k, "dependencySubstitution") and p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    const st = p.peek();
                    if (st.kind == .eof or st.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (st.kind == .ident and std.mem.eql(u8, st.text, "substitute")) {
                        _ = p.next();
                        var from_ga: ?[]const u8 = null;
                        var to_ext: ?model.ExternalDep = null;
                        var to_proj: ?[]const u8 = null;
                        const toks = takeStatement(p);
                        var ti: usize = 0;
                        var after_using = false;
                        while (ti < toks.len) : (ti += 1) {
                            if (toks[ti].kind == .ident and std.mem.eql(u8, toks[ti].text, "using")) {
                                after_using = true;
                            } else if (toks[ti].kind == .ident and std.mem.eql(u8, toks[ti].text, "project")) {
                                var j = ti + 1;
                                while (j < toks.len and toks[j].kind != .string) : (j += 1) {}
                                if (j < toks.len) to_proj = try model.normalizeProjectPath(p.alloc, toks[j].text);
                            } else if (toks[ti].kind == .string) {
                                if (!after_using and from_ga == null) {
                                    from_ga = try p.alloc.dupe(u8, toks[ti].text);
                                } else if (after_using and to_proj == null and to_ext == null) {
                                    if (model.parseCoordSpec(p.alloc, toks[ti].text) catch null) |ex| to_ext = ex;
                                }
                            }
                        }
                        if (from_ga) |fg| {
                            if (to_ext != null or to_proj != null) {
                                try subs.append(p.alloc, .{ .from_ga = fg, .to_external = to_ext, .to_project = to_proj });
                            }
                        }
                        continue;
                    }
                    p.skipUnknownStatement();
                }
                continue;
            }
            if (std.mem.eql(u8, k, "eachDependency") and p.matchKind(.lbrace)) {
                var rule: model.EachDepRule = .{};
                var depth: usize = 1;
                while (depth > 0 and p.peek().kind != .eof) {
                    const rt = p.next();
                    if (rt.kind == .lbrace) depth += 1
                    else if (rt.kind == .rbrace) depth -= 1
                    else if (rt.kind == .ident and std.mem.eql(u8, rt.text, "group")) {
                        if (p.matchKind(.eq)) _ = p.matchKind(.eq);
                        if (p.peek().kind == .string) rule.match_group = try p.alloc.dupe(u8, p.next().text);
                    } else if (rt.kind == .ident and std.mem.eql(u8, rt.text, "name")) {
                        if (p.matchKind(.eq)) _ = p.matchKind(.eq);
                        if (p.peek().kind == .string) rule.match_name = try p.alloc.dupe(u8, p.next().text);
                    } else if (rt.kind == .ident and std.mem.eql(u8, rt.text, "useVersion")) {
                        _ = p.matchKind(.lparen);
                        if (p.peek().kind == .string) rule.use_version = try p.alloc.dupe(u8, p.next().text);
                        _ = p.matchKind(.rparen);
                    } else if (rt.kind == .ident and std.mem.eql(u8, rt.text, "useTarget")) {
                        _ = p.matchKind(.lparen);
                        if (p.peek().kind == .string) rule.use_target = try p.alloc.dupe(u8, p.next().text);
                        _ = p.matchKind(.rparen);
                    }
                }
                if (rule.use_version != null or rule.use_target != null) {
                    try rules.append(p.alloc, rule);
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
    strat.forced_versions = forced.items;
    strat.substitutions = subs.items;
    strat.each_dep_rules = rules.items;
}

fn parseRepositoriesBlock(p: *Parser, repos: *std.ArrayList(model.RepoSpec), publishing: bool) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }

    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "mavenCentral")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            var repo = model.RepoSpec.mavenCentral();
            if (p.matchKind(.lbrace)) {
                var cf: model.RepoContentFilter = .{};
                var has_cf = false;
                while (true) {
                    p.skipSeps();
                    if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "content")) {
                        _ = p.next();
                        try parseRepoContentBlock(p, &cf, false);
                        has_cf = true;
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "mavenContent")) {
                        _ = p.next();
                        try parseRepoContentBlock(p, &cf, true);
                        has_cf = true;
                    } else p.skipUnknownStatement();
                }
                if (has_cf) repo.content = cf;
            }
            try appendUniqueRepo(p.alloc, repos, repo);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "mavenLocal")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            try appendUniqueRepo(p.alloc, repos, model.RepoSpec.mavenLocal());
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "google")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            var repo = model.RepoSpec.google();
            if (p.matchKind(.lbrace)) {
                var cf: model.RepoContentFilter = .{};
                var has_cf = false;
                while (true) {
                    p.skipSeps();
                    if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "content")) {
                        _ = p.next();
                        try parseRepoContentBlock(p, &cf, false);
                        has_cf = true;
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "mavenContent")) {
                        _ = p.next();
                        try parseRepoContentBlock(p, &cf, true);
                        has_cf = true;
                    } else p.skipUnknownStatement();
                }
                if (has_cf) repo.content = cf;
            }
            try appendUniqueRepo(p.alloc, repos, repo);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "gradlePluginPortal")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "flatDir")) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "dirs") or std.mem.eql(u8, p.peek().text, "dir"))) {
                        _ = p.next();
                        for (takeStatement(p)) |dt| {
                            if (dt.kind == .string) {
                                try appendUniqueRepo(p.alloc, repos, .{
                                    .kind = .flat_dir,
                                    .url = try p.alloc.dupe(u8, dt.text),
                                });
                            }
                        }
                        continue;
                    }
                    p.skipUnknownStatement();
                }
            }
            continue;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "maven") or std.mem.eql(u8, tok.text, "ivy"))) {
            const is_ivy = std.mem.eql(u8, tok.text, "ivy");
            _ = p.next();
            var url_found: ?[]const u8 = null;
            var credentials: ?model.RepoCredentials = null;
            var repo_name: ?[]const u8 = null;
            var ivy_pat: ?[]const u8 = null;
            var cf: model.RepoContentFilter = .{};
            var has_cf = false;
            var named_after_repo = false;
            if (p.matchKind(.lparen)) {
                while (p.peek().kind != .rparen and p.peek().kind != .eof) {
                    if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "url") or std.mem.eql(u8, p.peek().text, "setUrl"))) {
                        _ = p.next();
                        url_found = p.parseAssignedString();
                    } else if (p.peek().kind == .string and url_found == null) {
                        url_found = p.next().text;
                    } else {
                        _ = p.next();
                    }
                }
                _ = p.matchKind(.rparen);
            }
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "url") or std.mem.eql(u8, p.peek().text, "setUrl"))) {
                        _ = p.next();
                        url_found = if (publishing) try publishUrl(p) else p.parseAssignedString();
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "name")) {
                        _ = p.next();
                        repo_name = p.parseAssignedString();
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "credentials")) {
                        _ = p.next();
                        credentials = try parseCredentials(p, &named_after_repo);
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "content")) {
                        _ = p.next();
                        try parseRepoContentBlock(p, &cf, false);
                        has_cf = true;
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "mavenContent")) {
                        _ = p.next();
                        try parseRepoContentBlock(p, &cf, true);
                        has_cf = true;
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "patternLayout")) {
                        _ = p.next();
                        if (p.matchKind(.lbrace)) {
                            while (true) {
                                p.skipSeps();
                                if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                                    _ = p.matchKind(.rbrace);
                                    break;
                                }
                                if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "artifact")) {
                                    _ = p.next();
                                    for (takeStatement(p)) |at| {
                                        if (at.kind == .string) ivy_pat = try p.alloc.dupe(u8, at.text);
                                    }
                                } else p.skipUnknownStatement();
                            }
                        }
                    } else if (p.peek().kind == .lbrace) {
                        p.skipBalanced(.lbrace, .rbrace);
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "authentication")) {
                        _ = p.next();
                        p.skipSeps();
                        p.skipBalanced(.lbrace, .rbrace);
                    } else {
                        p.skipUnknownStatement();
                    }
                }
            }
            // `credentials(PasswordCredentials::class)` reads `<name>Username` and `<name>Password`.
            if (named_after_repo and repo_name != null) {
                if (credentials.?.username == null) credentials.?.username = .{ .from = .gradle_property, .key = try std.fmt.allocPrint(p.alloc, "{s}Username", .{repo_name.?}) };
                if (credentials.?.password == null) credentials.?.password = .{ .from = .gradle_property, .key = try std.fmt.allocPrint(p.alloc, "{s}Password", .{repo_name.?}) };
            }
            if (url_found) |u| {
                const clean = std.mem.trimEnd(u8, u, "/");
                try appendUniqueRepo(p.alloc, repos, .{
                    .kind = if (is_ivy) .ivy else .maven_url,
                    .url = try p.alloc.dupe(u8, clean),
                    .name = if (repo_name) |rn| try p.alloc.dupe(u8, rn) else null,
                    .credentials = credentials,
                    .content = if (has_cf) cf else null,
                    .ivy_pattern = ivy_pat,
                });
            }
            continue;
        }

        _ = p.next();
        p.skipUnknownStatement();
    }
}

/// A publishing destination's `url`, or "" when only running the script would tell.
fn publishUrl(p: *Parser) ![]const u8 {
    var text: []const u8 = "";
    var strings: usize = 0;
    var in_build = false;
    var in_root_project = false;
    var in_root_dir = false;
    for (takeStatement(p)) |t| switch (t.kind) {
        .string => {
            text = t.text;
            strings += 1;
        },
        .ident => {
            if (std.mem.eql(u8, t.text, "buildDir") or std.mem.eql(u8, t.text, "buildDirectory")) {
                in_build = true;
            } else if (std.mem.eql(u8, t.text, "rootProject")) {
                in_root_project = true;
            } else if (std.mem.eql(u8, t.text, "rootDir")) {
                in_root_dir = true;
            } else for ([_][]const u8{ "uri", "file", "layout", "dir", "get", "asFile", "project", "projectDir", "set" }) |known| {
                if (std.mem.eql(u8, t.text, known)) break;
            } else return "";
        },
        else => {},
    };
    if (strings > 1) return "";
    // `"$buildDir/repo"`, `"${rootProject.buildDir}/repo"`
    if (std.mem.startsWith(u8, text, "$")) {
        const braced = std.mem.startsWith(u8, text, "${");
        var end: usize = if (braced) std.mem.indexOfScalar(u8, text, '}') orelse return "" else 1;
        if (!braced) {
            while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
        }
        const name = text[0..end];
        if (std.mem.indexOf(u8, name, "buildDir") != null) {
            in_build = true;
            in_root_project = std.mem.indexOf(u8, name, "rootProject") != null;
        } else if (std.mem.indexOf(u8, name, "rootDir") != null) {
            in_root_dir = true;
        } else if (std.mem.indexOf(u8, name, "projectDir") == null) return "";
        text = std.mem.trimStart(u8, text[@min(end + @intFromBool(braced), text.len)..], "/");
    }
    if (std.mem.indexOfScalar(u8, text, '$') != null) return "";
    const base: []const u8 = if (in_build) (if (in_root_project) "$rootBuildDir" else "$buildDir") else if (in_root_dir) "$rootDir" else return try p.alloc.dupe(u8, text);
    return if (text.len == 0) base else try std.fmt.allocPrint(p.alloc, "{s}/{s}", .{ base, text });
}

fn isPublishingExtension(p: *const Parser) bool {
    var i = p.idx;
    while (i < p.tokens.len and p.tokens[i].kind != .lbrace and p.tokens[i].kind != .newline) : (i += 1) {
        if (std.mem.eql(u8, p.tokens[i].text, "PublishingExtension")) return true;
    }
    return false;
}

fn parsePublishingBlock(p: *Parser, publish: *model.PublishConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.next();
        if (tok.kind == .eof or tok.kind == .rbrace) return;
        if (std.mem.eql(u8, tok.text, "repositories")) {
            try parseRepositoriesBlock(p, &publish.repositories, true);
        } else if (std.mem.eql(u8, tok.text, "publications") and p.matchKind(.lbrace)) {
            // `create<MavenPublication>("maven") {}`, `maven(MavenPublication) {}`, `withType<…> {}`
            while (true) {
                p.skipSeps();
                if (p.peek().kind == .eof or p.matchKind(.rbrace)) break;
                while (p.peek().kind != .lbrace and p.peek().kind != .newline and p.peek().kind != .rbrace and p.peek().kind != .eof) _ = p.next();
                if (p.matchKind(.lbrace)) try parsePublication(p, publish);
            }
        } else p.skipUnknownStatement();
    }
}

fn parsePublication(p: *Parser, publish: *model.PublishConfig) !void {
    while (true) {
        p.skipSeps();
        const tok = p.next();
        if (tok.kind == .eof or tok.kind == .rbrace) return;
        const field: ?*?[]const u8 = if (std.mem.eql(u8, tok.text, "groupId")) &publish.group else if (std.mem.eql(u8, tok.text, "artifactId")) &publish.artifact else if (std.mem.eql(u8, tok.text, "version")) &publish.version else null;
        if (field) |out| {
            var value: ?[]const u8 = null;
            var from_project = false;
            for (takeStatement(p)) |t| {
                if (t.kind == .string) value = t.text;
                if (std.mem.eql(u8, t.text, "project") or std.mem.eql(u8, t.text, "rootProject")) from_project = true;
            }
            if (value) |v| {
                if (std.mem.indexOfScalar(u8, v, '$') == null) {
                    if (out == &publish.artifact and out.* != null and !std.mem.eql(u8, out.*.?, v)) {
                        try p.recordCompatIssue(tok, "COMPAT_PUBLISH", "several publications in one project", "publish with --use-gradle-bridge");
                    }
                    out.* = try p.alloc.dupe(u8, v);
                    continue;
                }
            } else if (from_project) continue; // `groupId = project.group` is the default
            try p.recordCompatIssue(tok, "COMPAT_PUBLISH", "publication coordinates computed by the script", "write them as plain strings");
        } else if (std.mem.eql(u8, tok.text, "pom") and p.peek().kind == .lbrace) {
            var xml: std.ArrayList(u8) = .empty;
            try parsePomBlock(p, &xml);
            publish.pom = xml.items;
        } else p.skipUnknownStatement();
    }
}

/// `pom {}` names its elements as the POM does: `name.set("x")`, `licenses { license { url = "y" } }`.
fn parsePomBlock(p: *Parser, xml: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    _ = p.matchKind(.lbrace);
    while (true) {
        p.skipSeps();
        const tok = p.next();
        if (tok.kind == .eof or tok.kind == .rbrace) return;
        if (p.peek().kind == .lbrace and !std.mem.eql(u8, tok.text, "withXml")) {
            try xml.print(p.alloc, "<{s}>", .{tok.text});
            try parsePomBlock(p, xml);
            try xml.print(p.alloc, "</{s}>", .{tok.text});
            continue;
        }
        var value: ?[]const u8 = null;
        var strings: usize = 0;
        for (takeStatement(p)) |t| {
            if (t.kind != .string) continue;
            value = t.text;
            strings += 1;
        }
        if (strings == 1 and tok.kind == .ident and std.mem.indexOfScalar(u8, value.?, '$') == null) {
            try xml.print(p.alloc, "<{s}>", .{tok.text});
            for (value.?) |c| switch (c) {
                '&' => try xml.appendSlice(p.alloc, "&amp;"),
                '<' => try xml.appendSlice(p.alloc, "&lt;"),
                '>' => try xml.appendSlice(p.alloc, "&gt;"),
                else => try xml.append(p.alloc, c),
            };
            try xml.print(p.alloc, "</{s}>", .{tok.text});
        } else try p.recordCompatIssue(tok, "COMPAT_PUBLISH", "a pom {} entry computed by the script", "write it as a plain string");
    }
}

fn parseCredentials(p: *Parser, named_after_repo: *bool) !model.RepoCredentials {
    var out: model.RepoCredentials = .{};
    if (p.matchKind(.lparen)) {
        while (p.peek().kind != .rparen and p.peek().kind != .eof) {
            if (std.mem.eql(u8, p.next().text, "PasswordCredentials")) named_after_repo.* = true;
        }
        _ = p.matchKind(.rparen);
    }
    p.skipSeps();
    if (!p.matchKind(.lbrace)) return out;
    while (p.peek().kind != .eof) {
        p.skipSeps();
        if (p.matchKind(.rbrace)) break;
        const key = p.next().text;
        _ = p.matchKind(.eq);
        const expr = takeStatement(p);
        if (std.mem.eql(u8, key, "username")) {
            out.username = try valueRef(p, expr);
        } else if (std.mem.eql(u8, key, "password")) {
            out.password = try valueRef(p, expr);
        } else if (std.mem.eql(u8, key, "name") and expr.len == 1 and expr[0].kind == .string) {
            out.header_name = try p.alloc.dupe(u8, expr[0].text);
        } else if (std.mem.eql(u8, key, "value")) {
            out.header_value = try valueRef(p, expr);
        }
    }
    return out;
}

fn appendUniqueRepo(alloc: Allocator, repos: *std.ArrayList(model.RepoSpec), r: model.RepoSpec) !void {
    for (repos.items) |existing| {
        if (existing.kind == r.kind and std.mem.eql(u8, existing.url, r.url)) return;
    }
    try repos.append(alloc, r);
}

/// `if (cond) { ... } else if (cond) { ... } else { ... }` around dependencies. The `if` is already read.
/// Each branch's dependencies carry the condition under which they apply. A condition that depends on
/// anything but properties and the environment is not read: its branch is skipped with a warning.
fn parseConditionalDependencies(p: *Parser, target: *model.ProjectPatch, at: Token, outer: ?*const model.Condition) Allocator.Error!void {
    const cond = if (takeParenRun(p)) |run| try parseCondition(p, run) else null;
    const then_cond = if (cond) |c| try allOf(p, outer, c) else null;
    try parseBranch(p, target, at, then_cond);

    p.skipSeps();
    if (!(p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "else"))) return;
    _ = p.next();
    const else_cond = if (cond) |c| try allOf(p, outer, try notOf(p, c)) else null;
    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "if")) {
        const tok = p.next();
        // An unreadable condition leaves nothing to chain the next branch to.
        if (else_cond == null) {
            if (takeParenRun(p) != null) try parseBranch(p, target, tok, null);
            p.skipSeps();
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "else")) {
                _ = p.next();
                try parseBranch(p, target, tok, null);
            }
            return;
        }
        return parseConditionalDependencies(p, target, tok, else_cond);
    }
    try parseBranch(p, target, at, else_cond);
}

/// The dependencies of one branch, tagged with `cond`; with no `cond` the branch is skipped and reported.
fn parseBranch(p: *Parser, target: *model.ProjectPatch, at: Token, cond: ?*const model.Condition) Allocator.Error!void {
    if (cond == null) {
        p.skipBalanced(.lbrace, .rbrace);
        try p.recordCompatIssue(at, "COMPAT_DEP_COND", "dependencies under a condition other than a property or environment variable are not read", "move them out of the condition, or build through the Gradle bridge");
        return;
    }
    const before = target.dependencies.items.len;
    try parseDependenciesBlock(p, target);
    for (target.dependencies.items[before..]) |*d| d.condition = try allOf(p, d.condition, cond.?);
}

fn allOf(p: *Parser, a: ?*const model.Condition, b: *const model.Condition) !*const model.Condition {
    const first = a orelse return b;
    const out = try p.alloc.create(model.Condition);
    out.* = .{ .both = .{ first, b } };
    return out;
}

fn notOf(p: *Parser, c: *const model.Condition) !*const model.Condition {
    const out = try p.alloc.create(model.Condition);
    out.* = .{ .not = c };
    return out;
}

/// The tokens between the parentheses that follow, which are consumed.
fn takeParenRun(p: *Parser) ?[]const Token {
    if (p.peek().kind != .lparen) return null;
    _ = p.next();
    const start = p.idx;
    var depth: usize = 1;
    while (p.peek().kind != .eof) {
        const t = p.next();
        if (t.kind == .lparen) {
            depth += 1;
        } else if (t.kind == .rparen) {
            depth -= 1;
            if (depth == 0) return p.tokens[start .. p.idx - 1];
        }
    }
    return null;
}

/// null when the condition uses anything beyond `!`, `&&`, `||`, `==`, `!=`, `true`/`false`, `hasProperty`,
/// `toBoolean` and values that `valueRef` reads.
fn parseCondition(p: *Parser, run: []const Token) !?*const model.Condition {
    var toks: std.ArrayList(Token) = .empty;
    for (run) |t| if (t.kind != .newline) try toks.append(p.alloc, t);
    var cp: CondParser = .{ .p = p, .t = toks.items };
    const c = (try cp.parseOr()) orelse return null;
    return if (cp.i == cp.t.len) c else null;
}

const Operand = union(enum) { cond: *const model.Condition, value: model.ValueRef, null_literal };

const CondParser = struct {
    p: *Parser,
    t: []const Token,
    i: usize = 0,

    fn opAt(self: *const CondParser, i: usize) ?[]const u8 {
        if (i + 1 >= self.t.len) return null;
        const a = self.t[i];
        const b = self.t[i + 1];
        if (a.kind == .other and b.kind == .other and a.text[0] == '&' and b.text[0] == '&') return "&&";
        if (a.kind == .other and b.kind == .other and a.text[0] == '|' and b.text[0] == '|') return "||";
        if (a.kind == .eq and b.kind == .eq) return "==";
        if (a.kind == .other and a.text[0] == '!' and b.kind == .eq) return "!=";
        return null;
    }

    fn parseOr(self: *CondParser) Allocator.Error!?*const model.Condition {
        var left = (try self.parseAnd()) orelse return null;
        while (self.opAt(self.i)) |op| {
            if (!std.mem.eql(u8, op, "||")) break;
            self.i += 2;
            const right = (try self.parseAnd()) orelse return null;
            const out = try self.p.alloc.create(model.Condition);
            out.* = .{ .either = .{ left, right } };
            left = out;
        }
        return left;
    }

    fn parseAnd(self: *CondParser) Allocator.Error!?*const model.Condition {
        var left = (try self.parseUnary()) orelse return null;
        while (self.opAt(self.i)) |op| {
            if (!std.mem.eql(u8, op, "&&")) break;
            self.i += 2;
            const right = (try self.parseUnary()) orelse return null;
            const out = try self.p.alloc.create(model.Condition);
            out.* = .{ .both = .{ left, right } };
            left = out;
        }
        return left;
    }

    fn parseUnary(self: *CondParser) Allocator.Error!?*const model.Condition {
        if (self.i < self.t.len and self.t[self.i].kind == .other and self.t[self.i].text[0] == '!' and self.opAt(self.i) == null) {
            self.i += 1;
            return notOf(self.p, (try self.parseUnary()) orelse return null);
        }
        const left = (try self.parseAtom()) orelse return null;
        const op = self.opAt(self.i) orelse return self.asCondition(left);
        if (!std.mem.eql(u8, op, "==") and !std.mem.eql(u8, op, "!=")) return self.asCondition(left);
        self.i += 2;
        const right = (try self.parseAtom()) orelse return null;
        const equal: ?*const model.Condition = switch (left) {
            .value => |l| switch (right) {
                .null_literal => blk: {
                    const out = try self.p.alloc.create(model.Condition);
                    out.* = .{ .present = l };
                    break :blk try notOf(self.p, out);
                },
                .value => |r| blk: {
                    const out = try self.p.alloc.create(model.Condition);
                    out.* = .{ .equals = .{ l, r } };
                    break :blk out;
                },
                .cond => null,
            },
            // `x.toBoolean() == true`
            .cond => |l| switch (right) {
                .cond => |r| if (r.* == .always) (if (r.always) l else try notOf(self.p, l)) else null,
                else => null,
            },
            .null_literal => null,
        };
        const e = equal orelse return null;
        return if (std.mem.eql(u8, op, "!=")) try notOf(self.p, e) else e;
    }

    fn asCondition(self: *CondParser, o: Operand) !?*const model.Condition {
        switch (o) {
            .cond => |c| return c,
            .value => |v| {
                const out = try self.p.alloc.create(model.Condition);
                out.* = .{ .truthy = v };
                return out;
            },
            .null_literal => return null,
        }
    }

    fn parseAtom(self: *CondParser) Allocator.Error!?Operand {
        if (self.i >= self.t.len) return null;
        if (self.t[self.i].kind == .lparen) {
            self.i += 1;
            const inner = (try self.parseOr()) orelse return null;
            if (self.i >= self.t.len or self.t[self.i].kind != .rparen) return null;
            self.i += 1;
            return .{ .cond = inner };
        }
        const start = self.i;
        var depth: usize = 0;
        while (self.i < self.t.len) : (self.i += 1) {
            const k = self.t[self.i].kind;
            if (k == .lparen or k == .lbracket) {
                depth += 1;
            } else if (k == .rparen or k == .rbracket) {
                if (depth == 0) break;
                depth -= 1;
            } else if (depth == 0 and self.opAt(self.i) != null) break;
        }
        return self.operand(self.t[start..self.i]);
    }

    fn operand(self: *CondParser, r: []const Token) !?Operand {
        if (r.len == 0) return null;
        const p = self.p;
        if (r.len == 1 and r[0].kind == .ident) {
            const name = r[0].text;
            const lit = std.mem.eql(u8, name, "true");
            if (lit or std.mem.eql(u8, name, "false")) {
                const out = try p.alloc.create(model.Condition);
                out.* = .{ .always = lit };
                return .{ .cond = out };
            }
            if (std.mem.eql(u8, name, "null")) return .null_literal;
            // A variable the script sets is not a Gradle property: read its literal, or give up.
            if (scriptVariable(p.tokens, name)) |decl| {
                const v = decl orelse return null;
                return .{ .value = .{ .from = .literal, .key = v } };
            }
        }
        // `x.toBoolean()`, `x?.toBoolean()` and `x.toBoolean`
        const last = r[r.len - 1];
        var base: ?[]const Token = null;
        if (last.kind == .ident and std.mem.eql(u8, last.text, "toBoolean") and r.len >= 2) base = r[0 .. r.len - 2];
        if (r.len >= 4 and last.kind == .rparen and r[r.len - 2].kind == .lparen and std.mem.eql(u8, r[r.len - 3].text, "toBoolean")) base = r[0 .. r.len - 4];
        if (base) |b| {
            const trimmed = if (b.len > 0 and std.mem.eql(u8, b[b.len - 1].text, "?")) b[0 .. b.len - 1] else b;
            const ref = (try self.valueOf(trimmed)) orelse return null;
            const out = try p.alloc.create(model.Condition);
            out.* = .{ .to_bool = ref };
            return .{ .cond = out };
        }
        // `hasProperty("k")`
        if (r.len >= 4 and last.kind == .rparen and r[r.len - 2].kind == .string and r[r.len - 3].kind == .lparen and
            std.mem.eql(u8, r[r.len - 4].text, "hasProperty"))
        {
            const out = try p.alloc.create(model.Condition);
            out.* = .{ .has_property = try p.alloc.dupe(u8, r[r.len - 2].text) };
            return .{ .cond = out };
        }
        return if (try self.valueOf(r)) |v| .{ .value = v } else null;
    }

    fn valueOf(self: *CondParser, r: []const Token) !?model.ValueRef {
        if (r.len == 1 and r[0].kind == .ident) {
            if (scriptVariable(self.p.tokens, r[0].text)) |decl| return .{ .from = .literal, .key = decl orelse return null };
        }
        return valueRef(self.p, r);
    }
};

/// Whether the script itself sets `name` (`def x = ...`, `val x = ...`, `x = ...`, inside `ext { }`).
/// null: it does not, so `name` is a Gradle property. Otherwise its literal value, or null inside when
/// it is anything but a string, number or boolean.
fn scriptVariable(tokens: []const Token, name: []const u8) ??[]const u8 {
    for (tokens, 0..) |t, i| {
        if (t.kind != .ident or !std.mem.eql(u8, t.text, name) or i + 1 >= tokens.len) continue;
        const declared = i > 0 and tokens[i - 1].kind == .ident and
            (std.mem.eql(u8, tokens[i - 1].text, "def") or std.mem.eql(u8, tokens[i - 1].text, "val") or std.mem.eql(u8, tokens[i - 1].text, "var"));
        const assigned = tokens[i + 1].kind == .eq and !(i + 2 < tokens.len and tokens[i + 2].kind == .eq);
        if (!declared and !assigned) continue;
        const rhs_at: usize = if (tokens[i + 1].kind == .eq) i + 2 else i + 1;
        if (rhs_at < tokens.len) {
            const rhs = tokens[rhs_at];
            const ends = rhs_at + 1 >= tokens.len or tokens[rhs_at + 1].kind == .newline or tokens[rhs_at + 1].kind == .semi or tokens[rhs_at + 1].kind == .rbrace;
            if (ends and (rhs.kind == .string or rhs.kind == .number or (rhs.kind == .ident and (std.mem.eql(u8, rhs.text, "true") or std.mem.eql(u8, rhs.text, "false"))))) {
                return rhs.text;
            }
        }
        return @as(?[]const u8, null);
    }
    return null;
}

fn parseDependenciesBlock(p: *Parser, target: *model.ProjectPatch) Allocator.Error!void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }

    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "if")) {
            _ = p.next();
            try parseConditionalDependencies(p, target, tok, null);
            continue;
        }

        if (tok.kind == .ident) {
            if (model.DepScope.fromString(tok.text)) |scope| processors: {
                // Only Android builds have instrumented tests; elsewhere fall through to the warning.
                if (scope == .android_test_implementation and !isAndroidPatch(target)) break :processors;
                _ = p.next();
                try parseDependencyEntry(p, target, scope);
                continue;
            }
        }

        if (tok.kind == .ident and isAndroidPatch(target)) {
            if (variantConfiguration(tok.text)) |vc| {
                _ = p.next();
                const before = target.dependencies.items.len;
                try parseDependencyEntry(p, target, vc.scope);
                for (target.dependencies.items[before..]) |*d| d.variant = try p.alloc.dupe(u8, vc.variant);
                continue;
            }
        }

        const msg = try std.fmt.allocPrint(p.alloc, "unsupported dependency configuration '{s}'", .{tok.text});
        try p.recordCompatIssue(tok, "COMPAT_DEP", msg, "supported scopes: implementation, api, compileOnly, runtimeOnly, testImplementation, testCompileOnly, testRuntimeOnly");
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn isAndroidPatch(target: *const model.ProjectPatch) bool {
    for (target.plugins.items) |pl| {
        if (pl.kind == .android_app or pl.kind == .android_lib) return true;
    }
    return false;
}

/// `freeImplementation`, `stagingApi`, `freeDebugRuntimeOnly`, `debugKsp`, `releaseKapt`.
fn variantConfiguration(name: []const u8) ?struct { variant: []const u8, scope: model.DepScope } {
    if (std.mem.startsWith(u8, name, "test") or std.mem.startsWith(u8, name, "androidTest")) return null;
    const suffixes = [_]struct { []const u8, model.DepScope }{
        .{ "AndroidTestImplementation", .android_test_implementation },
        .{ "AnnotationProcessor", .annotation_processor },
        .{ "TestImplementation", .test_implementation },
        .{ "CompileOnlyApi", .compile_only_api },
        .{ "Implementation", .implementation },
        .{ "CompileOnly", .compile_only },
        .{ "RuntimeOnly", .runtime_only },
        .{ "Kapt", .kapt },
        .{ "Ksp", .ksp },
        .{ "Api", .api },
    };
    for (suffixes) |sfx| {
        if (name.len > sfx[0].len and std.mem.endsWith(u8, name, sfx[0])) {
            return .{ .variant = name[0 .. name.len - sfx[0].len], .scope = sfx[1] };
        }
    }
    return null;
}

fn parseDependencyEntry(p: *Parser, target: *model.ProjectPatch, scope: model.DepScope) !void {
    const has_paren = p.matchKind(.lparen);
    if (has_paren) p.skipNewlines();

    var dep_decl: ?model.DependencyDecl = null;
    var extra_decls: std.ArrayList(model.DependencyDecl) = .empty;

    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "fileTree")) {
        _ = p.next();
        var dir: []const u8 = ".";
        var includes: std.ArrayList([]const u8) = .empty;
        var excludes: std.ArrayList([]const u8) = .empty;
        if (p.matchKind(.lparen)) {
            var depth: usize = 1;
            var mode: enum { none, dir, include, exclude } = .none;
            while (depth > 0 and p.peek().kind != .eof) {
                const tk = p.next();
                switch (tk.kind) {
                    .lparen => depth += 1,
                    .rparen => depth -= 1,
                    .ident => {
                        if (std.mem.eql(u8, tk.text, "dir")) mode = .dir
                        else if (std.mem.eql(u8, tk.text, "include") or std.mem.eql(u8, tk.text, "includes")) mode = .include
                        else if (std.mem.eql(u8, tk.text, "exclude") or std.mem.eql(u8, tk.text, "excludes")) mode = .exclude
                        else if (std.mem.eql(u8, tk.text, "to") or std.mem.eql(u8, tk.text, "listOf") or std.mem.eql(u8, tk.text, "arrayOf") or std.mem.eql(u8, tk.text, "mapOf")) {}
                    },
                    .string => {
                        const s = try interpolateString(p, tk);
                        if (std.mem.eql(u8, s, "dir")) mode = .dir
                        else if (std.mem.eql(u8, s, "include") or std.mem.eql(u8, s, "includes")) mode = .include
                        else if (std.mem.eql(u8, s, "exclude") or std.mem.eql(u8, s, "excludes")) mode = .exclude
                        else switch (mode) {
                            .none, .dir => {
                                dir = try p.alloc.dupe(u8, s);
                                if (mode == .dir) mode = .none;
                            },
                            .include => try includes.append(p.alloc, try p.alloc.dupe(u8, s)),
                            .exclude => try excludes.append(p.alloc, try p.alloc.dupe(u8, s)),
                        }
                    },
                    .rbracket => if (mode == .include or mode == .exclude) {
                        mode = .none;
                    },
                    else => {},
                }
            }
        } else if (p.peek().kind == .string) {
            dir = try p.alloc.dupe(u8, try interpolateString(p, p.next()));
        }
        if (p.peek().kind == .lbrace) {
            _ = p.next();
            while (true) {
                p.skipSeps();
                if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                    _ = p.matchKind(.rbrace);
                    break;
                }
                if (p.peek().kind == .ident) {
                    const k = p.next().text;
                    const is_inc = std.mem.eql(u8, k, "include");
                    const is_exc = std.mem.eql(u8, k, "exclude");
                    if (is_inc or is_exc) {
                        for (takeStatement(p)) |st| {
                            if (st.kind == .string) {
                                const sv = try p.alloc.dupe(u8, try interpolateString(p, st));
                                if (is_inc) try includes.append(p.alloc, sv) else try excludes.append(p.alloc, sv);
                            }
                        }
                        continue;
                    }
                }
                p.skipUnknownStatement();
            }
        }
        dep_decl = .{
            .scope = scope,
            .target = .{ .local_file_tree = .{
                .dir = dir,
                .includes = includes.items,
                .excludes = excludes.items,
            } },
        };
        if (has_paren) _ = p.matchKind(.rparen);
        try target.dependencies.append(p.alloc, dep_decl.?);
        return;
    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "files")) {
        _ = p.next();
        const fp_paren = p.matchKind(.lparen);
        while (p.peek().kind != .eof) {
            if (fp_paren and p.peek().kind == .rparen) {
                _ = p.next();
                break;
            }
            if (!fp_paren and (p.peek().kind == .newline or p.peek().kind == .semi or p.peek().kind == .rbrace)) break;
            if (p.peek().kind == .string) {
                const sv = try p.alloc.dupe(u8, try interpolateString(p, p.next()));
                try extra_decls.append(p.alloc, .{
                    .scope = scope,
                    .target = .{ .local_file = sv },
                });
            } else {
                _ = p.next();
            }
        }
        if (has_paren) _ = p.matchKind(.rparen);
        for (extra_decls.items) |ed| try target.dependencies.append(p.alloc, ed);
        return;
    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "testFixtures")) {
        _ = p.next();
        const tf_paren = p.matchKind(.lparen);
        const before = target.dependencies.items.len;
        try parseDependencyEntry(p, target, scope);
        for (target.dependencies.items[before..]) |*d| d.is_test_fixtures = true;
        if (tf_paren) _ = p.matchKind(.rparen);
        if (has_paren) _ = p.matchKind(.rparen);
        return;
    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "project")) {
        _ = p.next();
        var proj_str: ?[]const u8 = null;
        if (p.matchKind(.lparen)) {
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "path")) {
                _ = p.next();
                _ = p.matchKind(.eq);
            }
            proj_str = p.expectStringOrIdentValue();
            _ = p.matchKind(.rparen);
        } else {
            proj_str = p.expectStringOrIdentValue();
        }
        if (proj_str) |ps| {
            dep_decl = .{
                .scope = scope,
                .target = .{ .project = try model.normalizeProjectPath(p.alloc, ps) },
            };
        }
    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "projects")) {
        // A type-safe accessor; the workspace loader turns it into a path once every project is known.
        if (try readDottedChain(p)) |chain| dep_decl = .{ .scope = scope, .target = .{ .project = chain } };
    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "kotlin")) {
        _ = p.next();
        var mod_name: ?[]const u8 = null;
        if (p.matchKind(.lparen)) {
            mod_name = p.expectStringOrIdentValue();
            _ = p.matchKind(.rparen);
        } else {
            mod_name = p.expectStringOrIdentValue();
        }
        if (mod_name) |mn| {
            const art = try std.fmt.allocPrint(p.alloc, "kotlin-{s}", .{mn});
            // Empty means "the project's Kotlin version", filled in once the workspace is loaded.
            const ver = target.kotlin.version orelse "";
            dep_decl = .{
                .scope = scope,
                .target = .{ .external = .{
                    .group = "org.jetbrains.kotlin",
                    .artifact = art,
                    .version = try p.alloc.dupe(u8, ver),
                } },
            };
        }
    } else if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "platform") or std.mem.eql(u8, p.peek().text, "enforcedPlatform"))) {
        const is_enforced = std.mem.eql(u8, p.peek().text, "enforcedPlatform");
        _ = p.next();
        if (p.matchKind(.lparen)) {
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "rootProject") and
                p.peekAt(1).kind == .dot and p.lookupCatalog(p.peekAt(2).text) != null)
            {
                _ = p.next();
                _ = p.next();
            }
            if (p.peek().kind == .ident and p.lookupCatalog(p.peek().text) != null) {
                if (try readDottedChain(p)) |cd| {
                    if (std.mem.indexOfScalar(u8, cd, '.')) |d1| {
                        const cname = cd[0..d1];
                        const rest = cd[d1 + 1 ..];
                        if (p.lookupCatalog(cname)) |cat| {
                            if (cat.lookupLibrary(p.alloc, rest)) |lib| {
                                dep_decl = .{
                                    .scope = scope,
                                    .target = .{ .external = .{
                                        .group = try p.alloc.dupe(u8, lib.group),
                                        .artifact = try p.alloc.dupe(u8, lib.artifact),
                                        .version = try p.alloc.dupe(u8, lib.version),
                                        .is_platform = true,
                                        .is_enforced_platform = is_enforced,
                                    } },
                                };
                            }
                        }
                    }
                }
            } else if (p.expectStringOrIdentValue()) |coord| {
                if (model.parseCoordSpec(p.alloc, coord)) |ext_val| {
                    var ext = ext_val;
                    ext.is_platform = true;
                    ext.is_enforced_platform = is_enforced;
                    dep_decl = .{ .scope = scope, .target = .{ .external = ext } };
                } else |_| {}
            }
            _ = p.matchKind(.rparen);
        }
    } else if (p.peek().kind == .ident and (p.lookupCatalog(p.peek().text) != null or
        (std.mem.eql(u8, p.peek().text, "rootProject") and p.peekAt(1).kind == .dot and p.lookupCatalog(p.peekAt(2).text) != null)))
    {
        if (std.mem.eql(u8, p.peek().text, "rootProject")) {
            _ = p.next();
            _ = p.next();
        }
        const tok = p.peek();
        if (try readDottedChain(p)) |cd| {
            if (std.mem.indexOfScalar(u8, cd, '.')) |d1| {
                const cname = cd[0..d1];
                const rest = cd[d1 + 1 ..];
                if (p.lookupCatalog(cname)) |cat| {
                    if (std.mem.startsWith(u8, rest, "bundles.")) {
                        if (cat.lookupBundle(p.alloc, rest["bundles.".len..])) |libs| {
                            for (libs) |lib| {
                                try extra_decls.append(p.alloc, .{
                                    .scope = scope,
                                    .target = .{ .external = .{
                                        .group = try p.alloc.dupe(u8, lib.group),
                                        .artifact = try p.alloc.dupe(u8, lib.artifact),
                                        .version = try p.alloc.dupe(u8, lib.version),
                                    } },
                                });
                            }
                            if (has_paren) _ = p.matchKind(.rparen);
                            for (extra_decls.items) |ed| try target.dependencies.append(p.alloc, ed);
                            return;
                        }
                    } else if (cat.lookupLibrary(p.alloc, rest)) |lib| {
                        dep_decl = .{
                            .scope = scope,
                            .target = .{ .external = .{
                                .group = try p.alloc.dupe(u8, lib.group),
                                .artifact = try p.alloc.dupe(u8, lib.artifact),
                                .version = try p.alloc.dupe(u8, lib.version),
                            } },
                        };
                    }
                }
            }
        }
        if (dep_decl == null) {
            const msg = try std.fmt.allocPrint(p.alloc, "unresolved catalog dependency '{s}'", .{tok.text});
            try p.recordCompatIssue(tok, "COMPAT_DEP_EXPR", msg, "version catalogs / custom expressions require Tier 2 Gradle Tooling Bridge");
        }
    } else if (p.peek().kind == .string) {
        const coord_tok = p.next();
        const coord_str = try interpolateString(p, coord_tok);
        if (model.parseCoordSpec(p.alloc, coord_str)) |ext| {
            dep_decl = .{ .scope = scope, .target = .{ .external = ext } };
        } else |_| {
            const msg = try std.fmt.allocPrint(p.alloc, "invalid dependency coordinate '{s}'", .{coord_str});
            try p.recordCompatIssue(coord_tok, "COMPAT_DEP_COORD", msg, "expected group:artifact:version");
        }
    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "group")) {
        // Groovy map syntax: implementation group: '...', name: '...', version: '...'
        var grp: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        var ver: ?[]const u8 = null;
        while (p.peek().kind != .eof and p.peek().kind != .newline and p.peek().kind != .rbrace and p.peek().kind != .rparen and p.peek().kind != .lbrace) {
            if (p.peek().kind == .ident) {
                const k = p.next().text;
                _ = p.matchKind(.colon);
                const v = p.expectStringOrIdentValue();
                if (std.mem.eql(u8, k, "group")) grp = v else if (std.mem.eql(u8, k, "name")) name = v else if (std.mem.eql(u8, k, "version")) ver = v;
            } else {
                _ = p.next();
            }
        }
        if (grp != null and name != null and ver != null) {
            dep_decl = .{
                .scope = scope,
                .target = .{ .external = .{
                    .group = try p.alloc.dupe(u8, grp.?),
                    .artifact = try p.alloc.dupe(u8, name.?),
                    .version = try p.alloc.dupe(u8, ver.?),
                } },
            };
        }
    } else {
        const tok = p.peek();
        const msg = try std.fmt.allocPrint(p.alloc, "unsupported dependency expression '{s}'", .{tok.text});
        try p.recordCompatIssue(tok, "COMPAT_DEP_EXPR", msg, "version catalogs / custom expressions require Tier 2 Gradle Tooling Bridge");
        p.skipUnknownStatement();
    }

    if (has_paren) {
        p.skipNewlines();
        _ = p.matchKind(.rparen);
    }

    // Optional trailing { exclude(...); version { strictly/require/prefer/reject(...) } } block
    var exclusions: std.ArrayList(model.Exclusion) = .empty;
    var strict_ver: ?[]const u8 = null;
    var fallback_ver: ?[]const u8 = null;
    var rejected_vers: std.ArrayList([]const u8) = .empty;
    if (p.peek().kind == .lbrace) {
        _ = p.next();
        while (true) {
            p.skipSeps();
            if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                _ = p.matchKind(.rbrace);
                break;
            }
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "version")) {
                _ = p.next();
                if (p.matchKind(.lbrace)) {
                    while (true) {
                        p.skipSeps();
                        if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (p.peek().kind == .ident) {
                            const vk = p.next().text;
                            const is_strict = std.mem.eql(u8, vk, "strictly");
                            const is_req = std.mem.eql(u8, vk, "require");
                            const is_pref = std.mem.eql(u8, vk, "prefer");
                            const is_rej = std.mem.eql(u8, vk, "reject");
                            if (is_strict or is_req or is_pref or is_rej) {
                                const vp = p.matchKind(.lparen);
                                while (p.peek().kind != .eof and p.peek().kind != .newline and p.peek().kind != .semi and p.peek().kind != .rbrace) {
                                    if (vp and p.peek().kind == .rparen) {
                                        _ = p.next();
                                        break;
                                    }
                                    if (p.peek().kind == .string) {
                                        const vs = try interpolateString(p, p.next());
                                        if (is_strict) {
                                            strict_ver = try p.alloc.dupe(u8, vs);
                                            fallback_ver = strict_ver;
                                        } else if (is_req or is_pref) {
                                            if (fallback_ver == null) fallback_ver = try p.alloc.dupe(u8, vs);
                                        } else if (is_rej) {
                                            try rejected_vers.append(p.alloc, try p.alloc.dupe(u8, vs));
                                        }
                                    } else {
                                        _ = p.next();
                                    }
                                }
                                continue;
                            }
                        }
                        p.skipUnknownStatement();
                    }
                }
                continue;
            }
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "exclude")) {
                _ = p.next();
                const ex_paren = p.matchKind(.lparen);
                var ex_grp: ?[]const u8 = null;
                var ex_mod: ?[]const u8 = null;
                while (p.peek().kind != .eof and p.peek().kind != .newline and p.peek().kind != .rbrace) {
                    if (ex_paren and p.peek().kind == .rparen) {
                        _ = p.next();
                        break;
                    }
                    if (p.peek().kind == .ident) {
                        const k = p.next().text;
                        if (p.matchKind(.eq) or p.matchKind(.colon)) {
                            const v = p.expectStringOrIdentValue();
                            if (v) |vs| {
                                if (std.mem.eql(u8, k, "group")) ex_grp = try p.alloc.dupe(u8, vs) else if (std.mem.eql(u8, k, "module")) ex_mod = try p.alloc.dupe(u8, vs);
                            }
                        }
                    } else {
                        _ = p.next();
                    }
                }
                if (ex_grp != null or ex_mod != null) {
                    try exclusions.append(p.alloc, .{ .group = ex_grp, .module = ex_mod });
                }
                continue;
            }
            p.skipUnknownStatement();
        }
    }

    if (dep_decl) |*decl| {
        if (decl.target == .external) {
            if (exclusions.items.len > 0) decl.target.external.exclusions = try exclusions.toOwnedSlice(p.alloc);
            if (strict_ver) |sv| decl.target.external.strict_version = sv;
            if (decl.target.external.version.len == 0) {
                if (fallback_ver) |fv| decl.target.external.version = fv;
            }
            if (rejected_vers.items.len > 0) decl.target.external.rejected_versions = try rejected_vers.toOwnedSlice(p.alloc);
        }
        try target.dependencies.append(p.alloc, decl.*);
    }
}

fn parseJavaVersionValue(p: *Parser) ?[]const u8 {
    _ = p.matchKind(.eq);
    p.skipNewlines();
    const t = p.peek();
    if (t.kind == .string or t.kind == .number) {
        _ = p.next();
        return normalizeJavaVersionStr(t.text);
    }
    if (t.kind == .ident) {
        _ = p.next();
        if (std.mem.eql(u8, t.text, "JavaVersion") and p.matchKind(.dot)) {
            const member = p.peek();
            if (member.kind == .ident) {
                _ = p.next();
                if (std.mem.startsWith(u8, member.text, "VERSION_")) {
                    return normalizeJavaVersionStr(member.text["VERSION_".len..]);
                }
                if (std.mem.eql(u8, member.text, "toVersion") and p.matchKind(.lparen)) {
                    const v = p.expectStringOrIdentValue();
                    _ = p.matchKind(.rparen);
                    if (v) |vs| return normalizeJavaVersionStr(vs);
                }
            }
        } else if (std.mem.eql(u8, t.text, "JavaLanguageVersion") and p.matchKind(.dot)) {
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "of")) {
                _ = p.next();
                if (p.matchKind(.lparen)) {
                    const v = p.expectStringOrIdentValue();
                    _ = p.matchKind(.rparen);
                    if (v) |vs| return normalizeJavaVersionStr(vs);
                }
            }
        } else if (std.mem.startsWith(u8, t.text, "JVM_")) {
            return normalizeJavaVersionStr(t.text["JVM_".len..]);
        } else if (std.mem.eql(u8, t.text, "JvmTarget") and p.matchKind(.dot)) {
            const member = p.peek();
            if (member.kind == .ident) {
                _ = p.next();
                if (std.mem.startsWith(u8, member.text, "JVM_")) {
                    return normalizeJavaVersionStr(member.text["JVM_".len..]);
                }
            }
        }
    }
    return null;
}

fn normalizeJavaVersionStr(raw: []const u8) []const u8 {
    if (std.mem.startsWith(u8, raw, "1_")) return raw[2..];
    if (std.mem.startsWith(u8, raw, "1.")) return raw[2..];
    return raw;
}

fn parseJavaBlock(p: *Parser, java: *model.JavaConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "withSourcesJar")) {
            java.sources_jar = true;
            _ = takeStatement(p);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "withJavadocJar")) {
            java.javadoc_jar = true;
            _ = takeStatement(p);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "sourceCompatibility")) {
            _ = p.next();
            if (parseJavaVersionValue(p)) |jv| {
                java.source_compat = try p.alloc.dupe(u8, jv);
                if (std.fmt.parseInt(u16, jv, 10)) |rel| java.release = rel else |_| {}
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "targetCompatibility")) {
            _ = p.next();
            if (parseJavaVersionValue(p)) |jv| {
                java.target_compat = try p.alloc.dupe(u8, jv);
                if (java.release == null) {
                    if (std.fmt.parseInt(u16, jv, 10)) |rel| java.release = rel else |_| {}
                }
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "toolchain")) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "languageVersion")) {
                        _ = p.next();
                        if (p.matchKind(.dot)) {
                            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "set")) {
                                _ = p.next();
                                if (p.matchKind(.lparen)) {
                                    if (parseJavaVersionValue(p)) |jv| {
                                        java.source_compat = try p.alloc.dupe(u8, jv);
                                        java.target_compat = java.source_compat;
                                        if (std.fmt.parseInt(u16, jv, 10)) |rel| {
                                            java.release = rel;
                                            java.toolchain_version = rel;
                                        } else |_| {}
                                    }
                                    _ = p.matchKind(.rparen);
                                }
                            }
                        } else if (parseJavaVersionValue(p)) |jv| {
                            java.source_compat = try p.alloc.dupe(u8, jv);
                            java.target_compat = java.source_compat;
                            if (std.fmt.parseInt(u16, jv, 10)) |rel| {
                                java.release = rel;
                                java.toolchain_version = rel;
                            } else |_| {}
                        }
                    } else {
                        p.skipUnknownStatement();
                    }
                }
            }
            continue;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "withSourcesJar") or std.mem.eql(u8, tok.text, "withJavadocJar"))) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            continue;
        }
        p.skipUnknownStatement();
    }
}

fn parseKotlinVersionValue(p: *Parser) ?[]const u8 {
    var last: ?[]const u8 = null;
    while (p.peek().kind == .ident or p.peek().kind == .string or p.peek().kind == .dot or p.peek().kind == .number) {
        const t = p.next();
        if (t.kind == .string) return t.text;
        if (t.kind == .ident or t.kind == .number) last = t.text;
    }
    const raw = last orelse return null;
    if (std.mem.startsWith(u8, raw, "KOTLIN_")) {
        // KOTLIN_2_0 -> 2.0
        const tail = raw["KOTLIN_".len..];
        const out = p.alloc.dupe(u8, tail) catch return tail;
        std.mem.replaceScalar(u8, out, '_', '.');
        return out;
    }
    return raw;
}

fn parseKotlinCompilerOptionEntry(p: *Parser, kotlin: *model.KotlinConfig, fca: *std.ArrayList([]const u8), opts: *std.ArrayList([]const u8)) !void {
    const tok = p.peek();
    if (tok.kind == .ident and std.mem.eql(u8, tok.text, "jvmTarget")) {
        _ = p.next();
        if (p.matchKind(.dot)) {
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "set")) {
                _ = p.next();
                if (p.matchKind(.lparen)) {
                    if (parseJavaVersionValue(p)) |jv| kotlin.jvm_target = try p.alloc.dupe(u8, jv);
                    _ = p.matchKind(.rparen);
                }
            }
        } else if (parseJavaVersionValue(p)) |jv| {
            kotlin.jvm_target = try p.alloc.dupe(u8, jv);
        }
    } else if (tok.kind == .ident and std.mem.eql(u8, tok.text, "jvmDefault")) {
        _ = p.next();
        if (p.matchKind(.dot)) {
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "set")) {
                _ = p.next();
                if (p.matchKind(.lparen)) {
                    if (parseJvmDefaultModeValue(p)) |dm| kotlin.jvm_default = try p.alloc.dupe(u8, dm);
                    _ = p.matchKind(.rparen);
                }
            }
        } else {
            _ = p.matchKind(.eq);
            if (parseJvmDefaultModeValue(p)) |dm| kotlin.jvm_default = try p.alloc.dupe(u8, dm);
        }
    } else if (tok.kind == .ident and std.mem.eql(u8, tok.text, "freeCompilerArgs")) {
        _ = p.next();
        for (takeStatement(p)) |tk| {
            if (tk.kind == .string) try fca.append(p.alloc, try p.alloc.dupe(u8, tk.text));
        }
    } else if (tok.kind == .ident and std.mem.eql(u8, tok.text, "languageVersion")) {
        _ = p.next();
        if (p.matchKind(.dot)) {
            _ = p.next();
            if (p.matchKind(.lparen)) {
                if (parseKotlinVersionValue(p)) |kv| kotlin.language_version = try p.alloc.dupe(u8, kv);
                _ = p.matchKind(.rparen);
            }
        } else {
            _ = p.matchKind(.eq);
            if (parseKotlinVersionValue(p)) |kv| kotlin.language_version = try p.alloc.dupe(u8, kv);
        }
    } else if (tok.kind == .ident and std.mem.eql(u8, tok.text, "apiVersion")) {
        _ = p.next();
        if (p.matchKind(.dot)) {
            _ = p.next();
            if (p.matchKind(.lparen)) {
                if (parseKotlinVersionValue(p)) |kv| kotlin.api_version = try p.alloc.dupe(u8, kv);
                _ = p.matchKind(.rparen);
            }
        } else {
            _ = p.matchKind(.eq);
            if (parseKotlinVersionValue(p)) |kv| kotlin.api_version = try p.alloc.dupe(u8, kv);
        }
    } else if (tok.kind == .ident and std.mem.eql(u8, tok.text, "allWarningsAsErrors")) {
        _ = p.next();
        for (takeStatement(p)) |tk| {
            if (boolValue(p, tk.text)) |b| kotlin.all_warnings_as_errors = b;
        }
    } else if (tok.kind == .ident and std.mem.eql(u8, tok.text, "optIn")) {
        _ = p.next();
        for (takeStatement(p)) |tk| {
            if (tk.kind == .string) try opts.append(p.alloc, try p.alloc.dupe(u8, tk.text));
        }
    } else {
        p.skipUnknownStatement();
    }
}

fn parseKotlinCompilerOptionsBody(p: *Parser, kotlin: *model.KotlinConfig) !void {
    if (!p.matchKind(.lbrace)) return;
    var fca: std.ArrayList([]const u8) = .empty;
    try fca.appendSlice(p.alloc, kotlin.free_compiler_args);
    var opts: std.ArrayList([]const u8) = .empty;
    try opts.appendSlice(p.alloc, kotlin.opt_in);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        try parseKotlinCompilerOptionEntry(p, kotlin, &fca, &opts);
    }
    kotlin.free_compiler_args = fca.items;
    kotlin.opt_in = opts.items;
}

fn parseComposeCompilerBlock(p: *Parser, kotlin: *model.KotlinConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var files: std.ArrayList([]const u8) = .empty;
    try files.appendSlice(p.alloc, kotlin.compose_stability_config_files);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (std.mem.eql(u8, k, "stabilityConfigurationFile") or std.mem.eql(u8, k, "stabilityConfigurationFiles")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try files.append(p.alloc, try p.alloc.dupe(u8, try interpolateString(p, tk)));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "metricsDestination")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) kotlin.compose_metrics_dir = try p.alloc.dupe(u8, try interpolateString(p, tk));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "reportsDestination")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) kotlin.compose_reports_dir = try p.alloc.dupe(u8, try interpolateString(p, tk));
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
    kotlin.compose_stability_config_files = files.items;
}

fn parseSecretsBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var ignores: std.ArrayList([]const u8) = .empty;
    try ignores.appendSlice(p.alloc, android.secrets_ignore_list);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (std.mem.eql(u8, k, "propertiesFileName")) {
                if (try readDottedOrScalarValue(p)) |v| android.secrets_props_file = v;
                continue;
            }
            if (std.mem.eql(u8, k, "defaultPropertiesFileName")) {
                if (try readDottedOrScalarValue(p)) |v| android.secrets_default_file = v;
                continue;
            }
            if (std.mem.eql(u8, k, "ignoreList")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try ignores.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
    android.secrets_ignore_list = ignores.items;
}

fn parseProtobufBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var depth: usize = 1;
    var in_protoc = false;
    while (depth > 0 and p.peek().kind != .eof) {
        const tk = p.next();
        switch (tk.kind) {
            .lbrace => depth += 1,
            .rbrace => {
                depth -= 1;
                if (depth == 1) in_protoc = false;
            },
            .ident => {
                if (std.mem.eql(u8, tk.text, "protoc")) in_protoc = true
                else if (in_protoc and std.mem.eql(u8, tk.text, "artifact")) {
                    if (try readDottedOrScalarValue(p)) |v| android.protobuf_protoc_artifact = v;
                } else if (std.mem.eql(u8, tk.text, "kotlin")) {
                    android.protobuf_kotlin = true;
                } else if (std.mem.eql(u8, tk.text, "lite")) {
                    android.protobuf_lite = true;
                }
            },
            .string => {
                if (std.mem.eql(u8, tk.text, "lite")) android.protobuf_lite = true;
            },
            else => {},
        }
    }
}

fn parseReactBlock(p: *Parser, react: *model.ReactConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var extra_pk: std.ArrayList([]const u8) = .empty;
    try extra_pk.appendSlice(p.alloc, react.extra_packager_args);
    var hf: std.ArrayList([]const u8) = .empty;
    try hf.appendSlice(p.alloc, react.hermes_flags);
    var dv: std.ArrayList([]const u8) = .empty;
    try dv.appendSlice(p.alloc, react.debuggable_variants);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (std.mem.eql(u8, k, "root")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) react.root = try p.alloc.dupe(u8, try interpolateString(p, tk));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "entryFile")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) react.entry_file = try p.alloc.dupe(u8, try interpolateString(p, tk));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "bundleAssetName")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) react.bundle_asset_name = try p.alloc.dupe(u8, tk.text);
                }
                continue;
            }
            if (std.mem.eql(u8, k, "bundleCommand")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) react.bundle_command = try p.alloc.dupe(u8, tk.text);
                }
                continue;
            }
            if (std.mem.eql(u8, k, "hermesEnabled")) {
                for (takeStatement(p)) |tk| {
                    if (boolValue(p, tk.text)) |b| react.hermes_enabled = b;
                }
                continue;
            }
            if (std.mem.eql(u8, k, "autolinkLibrariesWithApp")) {
                react.autolink_libraries_with_app = true;
                _ = takeStatement(p);
                continue;
            }
            if (std.mem.eql(u8, k, "extraPackagerArgs")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try extra_pk.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "hermesFlags")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try hf.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "debuggableVariants")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try dv.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
    react.extra_packager_args = extra_pk.items;
    react.hermes_flags = hf.items;
    react.debuggable_variants = dv.items;
}

fn parseNativeBuildFlagsBlock(p: *Parser, flags: *model.NativeBuildFlags, android: ?*model.AndroidConfig, is_cmake: bool) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(p.alloc, flags.arguments);
    var cflags: std.ArrayList([]const u8) = .empty;
    try cflags.appendSlice(p.alloc, flags.c_flags);
    var cppflags: std.ArrayList([]const u8) = .empty;
    try cppflags.appendSlice(p.alloc, flags.cpp_flags);
    var targets: std.ArrayList([]const u8) = .empty;
    try targets.appendSlice(p.alloc, flags.targets);
    var abis: std.ArrayList([]const u8) = .empty;
    try abis.appendSlice(p.alloc, flags.abi_filters);
    while (true) {
        p.skipSeps();
        const ct = p.peek();
        if (ct.kind == .eof or ct.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (ct.kind == .ident) {
            const k = p.next().text;
            if (android != null and std.mem.eql(u8, k, "path")) {
                _ = p.matchKind(.eq);
                var found: ?[]const u8 = null;
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) found = try p.alloc.dupe(u8, tk.text);
                }
                if (found) |fp| {
                    if (is_cmake) android.?.cmake_path = fp else android.?.ndk_build_path = fp;
                }
                continue;
            }
            if (android != null and is_cmake and std.mem.eql(u8, k, "version")) {
                if (try readDottedOrScalarValue(p)) |v| android.?.cmake_version = v;
                continue;
            }
            if (android != null and std.mem.eql(u8, k, "buildStagingDirectory")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) {
                        const dp = try p.alloc.dupe(u8, tk.text);
                        if (is_cmake) android.?.cmake_build_staging_dir = dp else android.?.ndk_build_staging_dir = dp;
                    }
                }
                continue;
            }
            const dst: ?*std.ArrayList([]const u8) =
                if (std.mem.eql(u8, k, "arguments")) &args
                else if (std.mem.eql(u8, k, "cFlags")) &cflags
                else if (std.mem.eql(u8, k, "cppFlags")) &cppflags
                else if (std.mem.eql(u8, k, "targets")) &targets
                else if (std.mem.eql(u8, k, "abiFilters")) &abis
                else null;
            if (dst) |list| {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try list.append(p.alloc, try p.alloc.dupe(u8, try interpolateString(p, tk)));
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
    flags.arguments = args.items;
    flags.c_flags = cflags.items;
    flags.cpp_flags = cppflags.items;
    flags.targets = targets.items;
    flags.abi_filters = abis.items;
}

fn parseKotlinBlock(p: *Parser, kotlin: *model.KotlinConfig, target: *model.ProjectPatch) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "jvmToolchain")) {
            _ = p.next();
            if (p.matchKind(.lparen)) {
                if (p.expectStringOrIdentValue()) |v| {
                    kotlin.jvm_target = try p.alloc.dupe(u8, normalizeJavaVersionStr(v));
                }
                _ = p.matchKind(.rparen);
            } else if (p.expectStringOrIdentValue()) |v| {
                kotlin.jvm_target = try p.alloc.dupe(u8, normalizeJavaVersionStr(v));
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "explicitApi")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            kotlin.explicit_api_mode = "strict";
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "explicitApiWarning")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            kotlin.explicit_api_mode = "warning";
            continue;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "jvm") or std.mem.eql(u8, tok.text, "androidTarget") or std.mem.eql(u8, tok.text, "androidLibrary"))) {
            _ = p.next();
            kotlin.is_multiplatform = true;
            if (p.matchKind(.lparen)) {
                while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                _ = p.matchKind(.rparen);
            }
            if (p.peek().kind == .lbrace) p.skipBalanced(.lbrace, .rbrace);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "sourceSets")) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    const ss = p.peek();
                    if (ss.kind == .eof or ss.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (ss.kind != .ident) {
                        _ = p.next();
                        continue;
                    }
                    const ss_name = p.next().text;
                    const is_test_ss = std.mem.endsWith(u8, ss_name, "Test");
                    // Consume optional `by getting {` / `getting {` / `named("...") {`
                    while (p.peek().kind != .lbrace and p.peek().kind != .newline and p.peek().kind != .rbrace and p.peek().kind != .eof) _ = p.next();
                    if (!p.matchKind(.lbrace)) continue;
                    while (true) {
                        p.skipSeps();
                        const inner = p.peek();
                        if (inner.kind == .eof or inner.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (inner.kind == .ident and std.mem.eql(u8, inner.text, "dependencies")) {
                            _ = p.next();
                            const before = target.dependencies.items.len;
                            try parseDependenciesBlock(p, target);
                            if (is_test_ss) {
                                for (target.dependencies.items[before..]) |*d| {
                                    d.scope = switch (d.scope) {
                                        .implementation, .api => .test_implementation,
                                        .compile_only => .test_compile_only,
                                        .runtime_only => .test_runtime_only,
                                        else => d.scope,
                                    };
                                }
                            }
                            continue;
                        }
                        p.skipUnknownStatement();
                    }
                }
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "compilerOptions")) {
            _ = p.next();
            try parseKotlinCompilerOptionsBody(p, kotlin);
            continue;
        }
        p.skipUnknownStatement();
    }
}

fn parseApplicationBlock(p: *Parser, java: *model.JavaConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "mainClass") or std.mem.eql(u8, tok.text, "mainClassName"))) {
            _ = p.next();
            if (p.parseAssignedString()) |mc| {
                java.main_class = try p.alloc.dupe(u8, mc);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "applicationDefaultJvmArgs")) {
            _ = p.next();
            _ = p.matchKind(.eq);
            const args = try parseStringListArg(p);
            if (args.len > 0) java.default_jvm_args = args;
            continue;
        }
        p.skipUnknownStatement();
    }
}

fn parseProjectDirExpr(p: *Parser) ?[]const u8 {
    _ = p.matchKind(.eq);
    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "new")) {
        _ = p.next();
    }
    if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "file") or std.mem.eql(u8, p.peek().text, "File"))) {
        _ = p.next();
        if (p.matchKind(.lparen)) {
            var last_str: ?[]const u8 = null;
            var depth: usize = 1;
            while (p.peek().kind != .eof and depth > 0) {
                const t = p.next();
                if (t.kind == .lparen) depth += 1 else if (t.kind == .rparen) depth -= 1 else if (t.kind == .string) last_str = t.text;
            }
            return last_str;
        }
    }
    if (p.peek().kind == .string) return p.next().text;
    return null;
}

fn parseJvmDefaultModeValue(p: *Parser) ?[]const u8 {
    var last: ?[]const u8 = null;
    while (p.peek().kind == .ident or p.peek().kind == .string or p.peek().kind == .dot) {
        const t = p.next();
        if (t.kind == .ident or t.kind == .string) last = t.text;
    }
    const raw = last orelse return null;
    if (std.ascii.eqlIgnoreCase(raw, "ENABLE")) return "enable";
    if (std.ascii.eqlIgnoreCase(raw, "NO_COMPATIBILITY") or std.ascii.eqlIgnoreCase(raw, "no-compatibility")) return "no-compatibility";
    if (std.ascii.eqlIgnoreCase(raw, "DISABLE")) return "disable";
    return raw;
}

fn parseStringListArg(p: *Parser) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "listOf") or std.mem.eql(u8, p.peek().text, "mutableListOf") or std.mem.eql(u8, p.peek().text, "arrayOf"))) {
        _ = p.next();
    }
    if (p.matchKind(.lparen)) {
        while (p.peek().kind != .eof and p.peek().kind != .rparen) {
            if (p.peek().kind == .string) {
                try list.append(p.alloc, try p.alloc.dupe(u8, p.next().text));
            } else {
                _ = p.next();
            }
        }
        _ = p.matchKind(.rparen);
    } else if (p.matchKind(.lbracket)) {
        while (p.peek().kind != .eof and p.peek().kind != .rbracket) {
            if (p.peek().kind == .string) {
                try list.append(p.alloc, try p.alloc.dupe(u8, p.next().text));
            } else {
                _ = p.next();
            }
        }
        _ = p.matchKind(.rbracket);
    }
    return list.items;
}

/// `testOptions { unitTests { isReturnDefaultValues = true; all { } } }`, or the same as `unitTests.x = y`.
fn parseTestOptions(p: *Parser, target: *model.ProjectPatch, depth: u8) std.mem.Allocator.Error!void {
    while (true) {
        p.skipSeps();
        const tok = p.next();
        if (tok.kind == .eof or tok.kind == .rbrace) return;
        if (std.mem.eql(u8, tok.text, "unitTests") or tok.kind == .dot or std.mem.eql(u8, tok.text, "apply")) {
            if (depth < 4 and p.matchKind(.lbrace)) try parseTestOptions(p, target, depth + 1);
        } else if (std.mem.eql(u8, tok.text, "all")) {
            if (p.peek().kind == .lbrace) try parseTestBlock(p, target) else p.skipUnknownStatement();
        } else {
            const on = for (takeStatement(p)) |t| {
                if (std.mem.eql(u8, t.text, "true")) break true;
            } else false;
            if (std.mem.endsWith(u8, tok.text, "eturnDefaultValues")) {
                if (on) target.android.unit_tests_return_defaults = true;
            } else if (std.mem.endsWith(u8, tok.text, "ncludeAndroidResources")) {
                if (on) target.android.unit_tests_include_resources = true;
            }
        }
    }
}

/// `systemProperty("key", "value")`, or the Groovy `systemProperty 'key', 'value'`.
fn parseTestPair(p: *Parser, tok: Token, list: *[]const model.KeyValPair) !void {
    var key: ?[]const u8 = null;
    var value: ?[]const u8 = null;
    for (takeStatement(p)) |t| {
        if (t.kind != .string and t.kind != .number) continue;
        if (key == null) key = t.text else value = t.text;
    }
    if (key == null or value == null or std.mem.indexOfScalar(u8, value.?, '$') != null) {
        return p.recordCompatIssue(tok, "COMPAT_TEST", "a test setting computed by the script is not passed on", "write it as plain strings");
    }
    const pair: model.KeyValPair = .{ .key = try p.alloc.dupe(u8, key.?), .val = try p.alloc.dupe(u8, value.?) };
    list.* = try std.mem.concat(p.alloc, model.KeyValPair, &.{ list.*, &.{pair} });
}

fn parseTestBlock(p: *Parser, target: *model.ProjectPatch) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        // `all { it.systemProperty(...) }`
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "it") or std.mem.eql(u8, tok.text, "test")) and p.idx + 1 < p.tokens.len and p.tokens[p.idx + 1].kind == .dot) {
            _ = p.next();
            _ = p.next();
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "useJUnitPlatform")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            target.use_junit_platform = true;
            if (p.matchKind(.lbrace)) {
                var inc: std.ArrayList([]const u8) = .empty;
                try inc.appendSlice(p.alloc, target.java.test_include_tags);
                var exc: std.ArrayList([]const u8) = .empty;
                try exc.appendSlice(p.alloc, target.java.test_exclude_tags);
                while (true) {
                    p.skipSeps();
                    const jt = p.peek();
                    if (jt.kind == .eof or jt.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (jt.kind == .ident and std.mem.eql(u8, jt.text, "includeTags")) {
                        _ = p.next();
                        for (takeStatement(p)) |st| if (st.kind == .string) try inc.append(p.alloc, try p.alloc.dupe(u8, st.text));
                        continue;
                    }
                    if (jt.kind == .ident and std.mem.eql(u8, jt.text, "excludeTags")) {
                        _ = p.next();
                        for (takeStatement(p)) |st| if (st.kind == .string) try exc.append(p.alloc, try p.alloc.dupe(u8, st.text));
                        continue;
                    }
                    p.skipUnknownStatement();
                }
                target.java.test_include_tags = inc.items;
                target.java.test_exclude_tags = exc.items;
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "jvmArgs")) {
            _ = p.next();
            _ = p.matchKind(.eq);
            const args = try parseStringListArg(p);
            if (args.len > 0) target.java.test_jvm_args = try std.mem.concat(p.alloc, []const u8, &.{ target.java.test_jvm_args, args });
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "systemProperty")) {
            _ = p.next();
            try parseTestPair(p, tok, &target.java.test_system_properties);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "environment")) {
            _ = p.next();
            try parseTestPair(p, tok, &target.java.test_environment);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "maxHeapSize")) {
            _ = p.next();
            for (takeStatement(p)) |t| {
                if (t.kind != .string) continue;
                const flag = try std.fmt.allocPrint(p.alloc, "-Xmx{s}", .{t.text});
                target.java.test_jvm_args = try std.mem.concat(p.alloc, []const u8, &.{ target.java.test_jvm_args, &.{flag} });
            }
            continue;
        }
        p.skipUnknownStatement();
    }
}

fn parseTasksDirective(p: *Parser, target: *model.ProjectPatch) !void {
    if (!p.matchKind(.dot)) {
        p.skipUnknownStatement();
        return;
    }
    const name = p.peek();
    if (name.kind != .ident) {
        p.skipUnknownStatement();
        return;
    }

    if (std.mem.eql(u8, name.text, "test")) {
        _ = p.next();
        try parseTestBlock(p, target);
        return;
    }

    if (std.mem.eql(u8, name.text, "named") or std.mem.eql(u8, name.text, "withType")) {
        _ = p.next();
        var is_test_task = false;
        var is_kotlin_compile = false;
        var is_java_compile = false;
        if (p.matchKind(.lt)) {
            while (p.peek().kind != .gt and p.peek().kind != .eof) {
                const t = p.next();
                if (std.mem.eql(u8, t.text, "Test")) is_test_task = true;
                if (std.mem.indexOf(u8, t.text, "KotlinCompile") != null) is_kotlin_compile = true;
                if (std.mem.eql(u8, t.text, "JavaCompile")) is_java_compile = true;
            }
            _ = p.matchKind(.gt);
        }
        if (p.matchKind(.lparen)) {
            while (p.peek().kind != .rparen and p.peek().kind != .eof) {
                const t = p.next();
                if (std.mem.eql(u8, t.text, "test") or std.mem.eql(u8, t.text, "Test")) is_test_task = true;
                if (std.mem.indexOf(u8, t.text, "KotlinCompile") != null) is_kotlin_compile = true;
                if (std.mem.eql(u8, t.text, "JavaCompile")) is_java_compile = true;
            }
            _ = p.matchKind(.rparen);
        }
        if (p.matchKind(.dot)) {
            if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "configureEach") or std.mem.eql(u8, p.peek().text, "all"))) {
                _ = p.next();
            } else {
                p.skipUnknownStatement();
                return;
            }
        }
        if (is_test_task) {
            try parseTestBlock(p, target);
            return;
        }
        if (is_java_compile and p.matchKind(.lbrace)) {
            var jc_args: std.ArrayList([]const u8) = .empty;
            try jc_args.appendSlice(p.alloc, target.java.compiler_args);
            while (true) {
                p.skipSeps();
                if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                    _ = p.matchKind(.rbrace);
                    break;
                }
                if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "options")) {
                    _ = p.next();
                    if (p.matchKind(.dot) and p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "compilerArgs")) {
                        _ = p.next();
                        for (takeStatement(p)) |tk| {
                            if (tk.kind == .string) try jc_args.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                        }
                        continue;
                    }
                    if (p.matchKind(.lbrace)) {
                        while (p.peek().kind != .rbrace and p.peek().kind != .eof) {
                            p.skipSeps();
                            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "compilerArgs")) {
                                _ = p.next();
                                for (takeStatement(p)) |tk| {
                                    if (tk.kind == .string) try jc_args.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                                }
                            } else {
                                p.skipUnknownStatement();
                            }
                        }
                        _ = p.matchKind(.rbrace);
                        continue;
                    }
                }
                p.skipUnknownStatement();
            }
            target.java.compiler_args = jc_args.items;
            return;
        }
        if (is_kotlin_compile and p.matchKind(.lbrace)) {
            while (true) {
                p.skipSeps();
                if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                    _ = p.matchKind(.rbrace);
                    break;
                }
                if (p.peek().kind == .ident and (std.mem.eql(u8, p.peek().text, "compilerOptions") or std.mem.eql(u8, p.peek().text, "kotlinOptions"))) {
                    _ = p.next();
                    if (p.matchKind(.dot)) {
                        var fca: std.ArrayList([]const u8) = .empty;
                        try fca.appendSlice(p.alloc, target.kotlin.free_compiler_args);
                        var opts: std.ArrayList([]const u8) = .empty;
                        try opts.appendSlice(p.alloc, target.kotlin.opt_in);
                        try parseKotlinCompilerOptionEntry(p, &target.kotlin, &fca, &opts);
                        target.kotlin.free_compiler_args = fca.items;
                        target.kotlin.opt_in = opts.items;
                    } else {
                        try parseKotlinCompilerOptionsBody(p, &target.kotlin);
                    }
                } else {
                    p.skipUnknownStatement();
                }
            }
            return;
        }
        p.skipBalanced(.lbrace, .rbrace);
        return;
    }

    if (std.mem.eql(u8, name.text, "jar")) {
        _ = p.next();
        p.skipBalanced(.lbrace, .rbrace);
        return;
    }

    if (std.mem.eql(u8, name.text, "register")) {
        _ = p.next();
        var task_name: ?[]const u8 = null;
        var task_type: ?@FieldType(model.CustomTaskSpec, "kind") = null;
        const map_task_kind = struct {
            fn f(name_s: []const u8) ?@FieldType(model.CustomTaskSpec, "kind") {
                if (std.mem.eql(u8, name_s, "Exec")) return .exec;
                if (std.mem.eql(u8, name_s, "Copy")) return .copy;
                if (std.mem.eql(u8, name_s, "Sync")) return .sync;
                if (std.mem.eql(u8, name_s, "Delete")) return .delete;
                if (std.mem.eql(u8, name_s, "Zip")) return .zip;
                if (std.mem.eql(u8, name_s, "Tar")) return .tar;
                if (std.mem.eql(u8, name_s, "Jar")) return .jar;
                if (std.mem.eql(u8, name_s, "ProcessResources")) return .process_resources;
                if (std.mem.eql(u8, name_s, "JavaExec")) return .java_exec;
                if (std.mem.eql(u8, name_s, "WriteProperties")) return .write_properties;
                return null;
            }
        }.f;
        if (p.matchKind(.lt)) {
            while (p.peek().kind != .gt and p.peek().kind != .eof) {
                const t = p.next();
                if (map_task_kind(t.text)) |tk| task_type = tk;
            }
            _ = p.matchKind(.gt);
        }
        if (p.matchKind(.lparen)) {
            while (p.peek().kind != .rparen and p.peek().kind != .eof) {
                const t = p.next();
                if (t.kind == .string and task_name == null) {
                    task_name = try interpolateString(p, t);
                } else if (t.kind == .ident) {
                    if (map_task_kind(t.text)) |tk| task_type = tk;
                }
            }
            _ = p.matchKind(.rparen);
        }
        p.skipNewlines();
        if (task_name != null and task_type != null and p.matchKind(.lbrace)) {
            var spec: model.CustomTaskSpec = .{
                .name = try p.alloc.dupe(u8, task_name.?),
                .kind = task_type.?,
            };
            var argv: std.ArrayList([]const u8) = .empty;
            var depends_on: std.ArrayList([]const u8) = .empty;
            var del_targets: std.ArrayList([]const u8) = .empty;
            var props_list: std.ArrayList(model.KeyValPair) = .empty;
            var imperative = false;
            while (true) {
                p.skipSeps();
                const bt = p.peek();
                if (bt.kind == .eof or bt.kind == .rbrace) {
                    _ = p.matchKind(.rbrace);
                    break;
                }
                if (bt.kind == .ident and (std.mem.eql(u8, bt.text, "commandLine") or std.mem.eql(u8, bt.text, "args") or std.mem.eql(u8, bt.text, "executable"))) {
                    const key = p.next().text;
                    const is_exec = std.mem.eql(u8, key, "executable");
                    const is_cmd = std.mem.eql(u8, key, "commandLine");
                    if (is_cmd) argv.clearRetainingCapacity();
                    const stmt = takeStatement(p);
                    if (is_exec) {
                        for (stmt) |st| {
                            if (st.kind == .string) {
                                const val = try interpolateString(p, st);
                                try argv.insert(p.alloc, 0, try p.alloc.dupe(u8, val));
                                break;
                            }
                        }
                    } else {
                        for (stmt) |st| {
                            if (st.kind == .string) {
                                const val = try interpolateString(p, st);
                                try argv.append(p.alloc, try p.alloc.dupe(u8, val));
                            }
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and std.mem.eql(u8, bt.text, "dependsOn")) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            const val = try interpolateString(p, st);
                            try depends_on.append(p.alloc, try p.alloc.dupe(u8, val));
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and std.mem.eql(u8, bt.text, "workingDir")) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            spec.working_dir = try p.alloc.dupe(u8, try interpolateString(p, st));
                            break;
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and std.mem.eql(u8, bt.text, "from")) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            spec.copy_from = try p.alloc.dupe(u8, try interpolateString(p, st));
                            break;
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and (std.mem.eql(u8, bt.text, "into") or std.mem.eql(u8, bt.text, "destinationDirectory") or std.mem.eql(u8, bt.text, "destinationDir"))) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            spec.copy_into = try p.alloc.dupe(u8, try interpolateString(p, st));
                            break;
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and std.mem.eql(u8, bt.text, "delete")) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            try del_targets.append(p.alloc, try p.alloc.dupe(u8, try interpolateString(p, st)));
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and (std.mem.eql(u8, bt.text, "archiveFileName") or std.mem.eql(u8, bt.text, "archiveFile") or std.mem.eql(u8, bt.text, "outputFile") or std.mem.eql(u8, bt.text, "destinationFile"))) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            spec.archive_path = try p.alloc.dupe(u8, try interpolateString(p, st));
                            break;
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and std.mem.eql(u8, bt.text, "mainClass")) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            spec.main_class = try p.alloc.dupe(u8, try interpolateString(p, st));
                            break;
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and std.mem.eql(u8, bt.text, "classpath")) {
                    _ = p.next();
                    for (takeStatement(p)) |st| {
                        if (st.kind == .string) {
                            spec.classpath_project = try p.alloc.dupe(u8, try interpolateString(p, st));
                            break;
                        }
                    }
                    continue;
                }
                if (bt.kind == .ident and std.mem.eql(u8, bt.text, "property")) {
                    _ = p.next();
                    var pk: ?[]const u8 = null;
                    var pv: ?[]const u8 = null;
                    for (takeStatement(p)) |st| {
                        if (st.kind != .string) continue;
                        if (pk == null) pk = try p.alloc.dupe(u8, try interpolateString(p, st)) else pv = try p.alloc.dupe(u8, try interpolateString(p, st));
                    }
                    if (pk != null and pv != null) try props_list.append(p.alloc, .{ .key = pk.?, .val = pv.? });
                    continue;
                }
                imperative = true;
                _ = p.next();
                p.skipUnknownStatement();
            }
            if (imperative) {
                try p.recordCompatIssue(name, "COMPAT_TASK", "imperative Gradle tasks.register block", "custom task registration/customization requires Tier 2/3 Gradle execution");
            } else {
                spec.argv = try argv.toOwnedSlice(p.alloc);
                spec.depends_on = try depends_on.toOwnedSlice(p.alloc);
                spec.delete_targets = try del_targets.toOwnedSlice(p.alloc);
                spec.properties = try props_list.toOwnedSlice(p.alloc);
                try target.custom_tasks.append(p.alloc, spec);
            }
            return;
        }
        p.skipBalanced(.lbrace, .rbrace);
        try p.recordCompatIssue(name, "COMPAT_TASK", "custom Gradle tasks.* configuration block", "custom task registration/customization requires Tier 2/3 Gradle execution");
        return;
    }

    try p.recordCompatIssue(name, "COMPAT_TASK", "custom Gradle tasks.* configuration block", "custom task registration/customization requires Tier 2/3 Gradle execution");
    _ = p.next();
    p.skipUnknownStatement();
}

fn readDottedOrScalarValue(p: *Parser) !?[]const u8 {
    _ = p.matchKind(.eq);
    p.skipNewlines();
    const first = p.peek();
    if (first.kind == .string) {
        _ = p.next();
        return try interpolateString(p, first);
    }
    if (first.kind == .number) {
        _ = p.next();
        return try p.alloc.dupe(u8, first.text);
    }
    if (first.kind == .ident) {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(p.alloc, p.next().text);
        while (p.matchKind(.dot)) {
            const nxt = p.peek();
            if (nxt.kind == .ident or nxt.kind == .number) {
                try buf.append(p.alloc, '.');
                try buf.appendSlice(p.alloc, p.next().text);
            } else break;
        }
        return try buf.toOwnedSlice(p.alloc);
    }
    return null;
}

/// A Gradle boolean: a literal, or a script-level `def x = true` / `val x = false`.
/// Records a setting the native build does not act on, so the build can say so instead of dropping it silently.
/// Settings that cannot change the APK or bundle are left out.
fn ignoredSetting(p: *Parser, tok: Token, block: []const u8) !void {
    if (tok.kind != .ident) return;
    for ([_][]const u8{ "adbOptions", "compileSdk", "compileSdkVersion", "def", "installation", "val" }) |harmless| {
        if (std.mem.eql(u8, tok.text, harmless)) return;
    }
    const msg = try std.fmt.allocPrint(p.alloc, "`{s}.{s}` is not supported and is ignored", .{ block, tok.text });
    try p.recordCompatIssue(tok, "IGNORED_SETTING", msg, "build with --use-gradle-bridge if the app depends on it");
}

/// The tokens up to the end of the statement, brackets balanced.
fn takeStatement(p: *Parser) []const Token {
    const from = p.idx;
    var depth: usize = 0;
    while (p.peek().kind != .eof) {
        const k = p.peek().kind;
        if (depth == 0 and (k == .newline or k == .semi or k == .rbrace)) break;
        if (k == .lparen or k == .lbracket or k == .lbrace) depth += 1;
        if ((k == .rparen or k == .rbracket or k == .rbrace) and depth > 0) depth -= 1;
        _ = p.next();
    }
    return p.tokens[from..p.idx];
}

/// `create("name") { }` (Kotlin) and `name { }` (Groovy), also behind an `if`.
fn parseSigningConfigsBlock(p: *Parser, list: *std.ArrayList(model.SigningConfig)) std.mem.Allocator.Error!void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) return;
        if (tok.kind == .rbrace) {
            _ = p.next();
            return;
        }
        if (tok.kind == .lbrace) {
            try parseSigningConfigsBlock(p, list); // the body of an `if`
            continue;
        }
        _ = p.next();
        if (tok.kind != .ident) continue;
        if (std.mem.eql(u8, tok.text, "if")) {
            p.skipBalanced(.lparen, .rparen);
            continue;
        }
        var name = tok.text;
        if (p.peek().kind == .lparen) {
            _ = p.next();
            if (p.peek().kind != .string) {
                p.skipUnknownStatement();
                continue;
            }
            name = p.next().text;
            while (p.peek().kind != .eof and p.next().kind != .rparen) {}
        }
        if (p.peek().kind != .lbrace) {
            p.skipUnknownStatement();
            continue;
        }
        try list.append(p.alloc, try parseSigningEntry(p, try p.alloc.dupe(u8, name)));
    }
}

fn parseSigningEntry(p: *Parser, name: []const u8) !model.SigningConfig {
    var cfg: model.SigningConfig = .{ .name = name };
    _ = p.matchKind(.lbrace);
    var depth: usize = 1;
    while (depth > 0) {
        p.skipSeps();
        const tok = p.next();
        switch (tok.kind) {
            .eof => break,
            .lbrace => depth += 1,
            .rbrace => depth -= 1,
            .ident => {
                if (std.mem.eql(u8, tok.text, "if")) {
                    p.skipBalanced(.lparen, .rparen); // its body is read; a value that is not there stays unread
                } else if (std.mem.eql(u8, tok.text, "else")) {
                    p.skipBalanced(.lbrace, .rbrace);
                } else {
                    if (std.mem.eql(u8, tok.text, "enableV1Signing") or std.mem.eql(u8, tok.text, "v1SigningEnabled")) {
                        _ = p.matchKind(.eq);
                        const expr = takeStatement(p);
                        if (expr.len > 0) cfg.enable_v1 = boolValue(p, expr[expr.len - 1].text);
                        continue;
                    }
                    if (std.mem.eql(u8, tok.text, "enableV2Signing") or std.mem.eql(u8, tok.text, "v2SigningEnabled")) {
                        _ = p.matchKind(.eq);
                        const expr = takeStatement(p);
                        if (expr.len > 0) cfg.enable_v2 = boolValue(p, expr[expr.len - 1].text);
                        continue;
                    }
                    if (std.mem.eql(u8, tok.text, "enableV3Signing") or std.mem.eql(u8, tok.text, "v3SigningEnabled")) {
                        _ = p.matchKind(.eq);
                        const expr = takeStatement(p);
                        if (expr.len > 0) cfg.enable_v3 = boolValue(p, expr[expr.len - 1].text);
                        continue;
                    }
                    if (std.mem.eql(u8, tok.text, "enableV4Signing") or std.mem.eql(u8, tok.text, "v4SigningEnabled")) {
                        _ = p.matchKind(.eq);
                        const expr = takeStatement(p);
                        if (expr.len > 0) cfg.enable_v4 = boolValue(p, expr[expr.len - 1].text);
                        continue;
                    }
                    const field: ?*?model.ValueRef = if (std.mem.eql(u8, tok.text, "storeFile"))
                        &cfg.store_file
                    else if (std.mem.eql(u8, tok.text, "storePassword"))
                        &cfg.store_password
                    else if (std.mem.eql(u8, tok.text, "keyAlias"))
                        &cfg.key_alias
                    else if (std.mem.eql(u8, tok.text, "keyPassword"))
                        &cfg.key_password
                    else
                        null;
                    _ = p.matchKind(.eq);
                    const expr = takeStatement(p);
                    if (field) |f| {
                        var inner = expr;
                        const file_root = stripFileCall(&inner);
                        if (std.mem.eql(u8, tok.text, "storeFile")) cfg.store_from_root = file_root orelse false;
                        f.* = try valueRef(p, inner);
                    }
                }
            },
            else => {},
        }
    }
    return cfg;
}

/// Unwraps `file(x)`, `project.file(x)` and `rootProject.file(x)`; true when relative to the root project.
fn stripFileCall(expr: *[]const Token) ?bool {
    const e = expr.*;
    var i: usize = 0;
    var root = false;
    if (e.len > 2 and e[1].kind == .dot and (std.mem.eql(u8, e[0].text, "rootProject") or std.mem.eql(u8, e[0].text, "project"))) {
        root = std.mem.eql(u8, e[0].text, "rootProject");
        i = 2;
    }
    if (e.len < i + 3 or !std.mem.eql(u8, e[i].text, "file") or e[i + 1].kind != .lparen or e[e.len - 1].kind != .rparen) return null;
    expr.* = e[i + 2 .. e.len - 1];
    return root;
}

/// A literal, a Gradle property, `System.getenv`, or a key of a loaded `.properties` file. Anything else is null.
fn valueRef(p: *Parser, expr_in: []const Token) !?model.ValueRef {
    var e = expr_in;
    // `a ?: b` tries `a`, then `b`.
    for (e, 0..) |t, i| {
        if (std.mem.eql(u8, t.text, "?") and i + 1 < e.len and e[i + 1].kind == .colon) {
            const rest = try valueRef(p, e[i + 2 ..]);
            var first = (try valueRef(p, e[0..i])) orelse return rest;
            if (rest) |r| {
                const boxed = try p.alloc.create(model.ValueRef);
                boxed.* = r;
                first.fallback = boxed;
            }
            return first;
        }
    }
    // The `providers` API: `.get()` and `.orNull` only unwrap.
    if (e.len > 4 and std.mem.eql(u8, e[e.len - 3].text, "get") and e[e.len - 1].kind == .rparen) e = e[0 .. e.len - 4];
    if (e.len > 2 and std.mem.eql(u8, e[e.len - 1].text, "orNull")) e = e[0 .. e.len - 2];
    // `as String`, `!!` and `.toString()` change nothing here.
    for (e, 0..) |t, i| {
        if (std.mem.eql(u8, t.text, "as") or std.mem.eql(u8, t.text, "!") or
            (std.mem.eql(u8, t.text, "toString") and i > 0))
        {
            e = e[0..if (std.mem.eql(u8, t.text, "toString")) i - 1 else i];
            break;
        }
    }
    if (e.len == 0) return null;
    if (e.len == 1 and e[0].kind == .string) {
        if (std.mem.indexOf(u8, e[0].text, "${") != null) return null;
        return .{ .from = .literal, .key = try p.alloc.dupe(u8, e[0].text) };
    }
    if (e.len == 1 and e[0].kind == .ident) {
        if (std.mem.eql(u8, e[0].text, "null")) return null;
        return .{ .from = .gradle_property, .key = try p.alloc.dupe(u8, e[0].text) };
    }
    // call("x"): System.getenv, findProperty, property, <file>.getProperty
    if (e.len >= 4 and e[e.len - 1].kind == .rparen and e[e.len - 2].kind == .string and e[e.len - 3].kind == .lparen) {
        const call = e[e.len - 4].text;
        const key = try p.alloc.dupe(u8, e[e.len - 2].text);
        const owner: []const u8 = if (e.len >= 6 and e[e.len - 5].kind == .dot) e[e.len - 6].text else "";
        if (std.mem.eql(u8, call, "getenv") or std.mem.eql(u8, call, "environmentVariable")) return .{ .from = .env, .key = key };
        if (std.mem.eql(u8, call, "findProperty") or std.mem.eql(u8, call, "property") or std.mem.eql(u8, call, "gradleProperty")) return .{ .from = .gradle_property, .key = key };
        if (std.mem.eql(u8, call, "getProperty")) return propertiesRef(p, owner, key);
    }
    // <file>["x"]
    if (e.len == 4 and e[1].kind == .lbracket and e[2].kind == .string and e[3].kind == .rbracket) {
        return propertiesRef(p, e[0].text, try p.alloc.dupe(u8, e[2].text));
    }
    return null;
}

fn propertiesRef(p: *Parser, variable: []const u8, key: []const u8) !?model.ValueRef {
    const file = propertiesFileOf(p.tokens, variable, 0) orelse return null;
    return .{ .from = .properties_file, .key = key, .file = try p.alloc.dupe(u8, file.path), .file_from_root = file.from_root };
}

const PropertiesFile = struct { path: []const u8, from_root: bool };

/// The `.properties` file a script variable was loaded from: named where it is declared, or in its `.load(...)`.
fn propertiesFileOf(tokens: []const Token, variable: []const u8, depth: u8) ?PropertiesFile {
    if (depth > 2 or variable.len == 0) return null;
    for (tokens, 0..) |t, i| {
        const declares = i > 0 and std.mem.eql(u8, t.text, variable) and
            (std.mem.eql(u8, tokens[i - 1].text, "val") or std.mem.eql(u8, tokens[i - 1].text, "def"));
        const loads = i + 2 < tokens.len and std.mem.eql(u8, t.text, variable) and
            tokens[i + 1].kind == .dot and std.mem.eql(u8, tokens[i + 2].text, "load");
        if (!declares and !loads) continue;
        var from_root = false;
        var j = i + 1;
        while (j < tokens.len and tokens[j].kind != .newline and tokens[j].kind != .semi) : (j += 1) {
            if (std.mem.eql(u8, tokens[j].text, "rootProject")) from_root = true;
            if (tokens[j].kind == .string and std.mem.endsWith(u8, tokens[j].text, ".properties")) {
                return .{ .path = tokens[j].text, .from_root = from_root };
            }
            if (loads and j > i + 2 and tokens[j].kind == .ident) {
                if (propertiesFileOf(tokens, tokens[j].text, depth + 1)) |found| return found;
            }
        }
    }
    return null;
}

fn boolValue(p: *const Parser, v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "true")) return true;
    if (std.mem.eql(u8, v, "false")) return false;
    if (p.tokens.len < 4) return null;
    for (0..p.tokens.len - 3) |i| {
        const t = p.tokens[i..][0..4];
        if (!std.mem.eql(u8, t[0].text, "def") and !std.mem.eql(u8, t[0].text, "val")) continue;
        if (!std.mem.eql(u8, t[1].text, v) or t[2].kind != .eq) continue;
        if (std.mem.eql(u8, t[3].text, "true")) return true;
        if (std.mem.eql(u8, t[3].text, "false")) return false;
    }
    return null;
}

fn parseExtBlock(p: *Parser, ext_vars: *std.StringHashMap([]const u8)) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (try readDottedOrScalarValue(p)) |v| {
                const resolved = p.lookupVar(v) orelse v;
                const key_dup = try p.alloc.dupe(u8, k);
                const val_dup = try p.alloc.dupe(u8, resolved);
                try ext_vars.put(key_dup, val_dup);
                try p.local_vars.put(key_dup, val_dup);
                continue;
            }
        }
        p.skipUnknownStatement();
    }
}

fn parseBuildscriptBlock(p: *Parser, rr: *ParsedBuildScript) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "ext")) {
            _ = p.next();
            try parseExtBlock(p, &rr.ext_vars);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "repositories")) {
            _ = p.next();
            try parseRepositoriesBlock(p, &rr.project_patch.repositories, false);
            continue;
        }
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn readDottedChain(p: *Parser) !?[]const u8 {
    if (p.peek().kind != .ident) return null;
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(p.alloc, p.next().text);
    while (p.matchKind(.dot)) {
        const nxt = p.peek();
        if (nxt.kind == .ident or nxt.kind == .number) {
            try buf.append(p.alloc, '.');
            try buf.appendSlice(p.alloc, p.next().text);
        } else break;
    }
    return try buf.toOwnedSlice(p.alloc);
}

fn parseCompileSdkBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var major: ?[]const u8 = null;
    var minor: ?[]const u8 = null;
    var preview: ?[]const u8 = null;
    var depth: usize = 1;
    while (depth > 0 and p.peek().kind != .eof) {
        const tk = p.next();
        if (tk.kind == .lbrace) {
            depth += 1;
        } else if (tk.kind == .rbrace) {
            depth -= 1;
        } else if (tk.kind == .ident and std.mem.eql(u8, tk.text, "release")) {
            if (p.matchKind(.lparen)) {
                if (p.peek().kind == .number or p.peek().kind == .string) {
                    major = try p.alloc.dupe(u8, p.next().text);
                }
                while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                _ = p.matchKind(.rparen);
            }
        } else if (tk.kind == .ident and std.mem.eql(u8, tk.text, "preview")) {
            if (p.matchKind(.lparen)) {
                if (p.peek().kind == .string or p.peek().kind == .number) {
                    preview = try p.alloc.dupe(u8, p.next().text);
                }
                while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                _ = p.matchKind(.rparen);
            }
        } else if (tk.kind == .ident and std.mem.eql(u8, tk.text, "minorApiLevel")) {
            _ = p.matchKind(.eq);
            if (p.peek().kind == .number) {
                minor = try p.alloc.dupe(u8, p.next().text);
            }
        }
    }
    if (preview) |pv| {
        android.compile_sdk = pv;
    } else if (major) |mj| {
        if (minor) |mn| {
            android.compile_sdk = try std.fmt.allocPrint(p.alloc, "{s}.{s}", .{ mj, mn });
        } else {
            android.compile_sdk = mj;
        }
    }
}

fn parseDefaultConfigDotted(p: *Parser, android: *model.AndroidConfig) !void {
    const dt = p.peek();
    if (dt.kind != .ident) {
        p.skipUnknownStatement();
        return;
    }
    var ph_list: std.ArrayList(model.KeyValPair) = .empty;
    for (android.manifest_placeholders) |x| try ph_list.append(p.alloc, x);
    var bc_list: std.ArrayList(model.BuildConfigEntry) = .empty;
    for (android.build_config_fields) |x| try bc_list.append(p.alloc, x);
    var rv_list: std.ArrayList(model.ResValueEntry) = .empty;
    for (android.res_values) |x| try rv_list.append(p.alloc, x);
    var cpg_list: std.ArrayList([]const u8) = .empty;
    for (android.consumer_proguard_files) |x| try cpg_list.append(p.alloc, x);
    var lf_list: std.ArrayList([]const u8) = .empty;
    for (android.android_resources.locale_filters) |x| try lf_list.append(p.alloc, x);

    if (std.mem.eql(u8, dt.text, "testInstrumentationRunner")) {
        _ = p.next();
        if (try readDottedOrScalarValue(p)) |v| android.test_runner = v;
    } else if (std.mem.eql(u8, dt.text, "applicationId")) {
        _ = p.next();
        if (try readDottedOrScalarValue(p)) |v| android.application_id = v;
    } else if (std.mem.eql(u8, dt.text, "minSdk") or std.mem.eql(u8, dt.text, "minSdkVersion")) {
        _ = p.next();
        if (try readDottedOrScalarValue(p)) |v| android.min_sdk = v;
    } else if (std.mem.eql(u8, dt.text, "targetSdk") or std.mem.eql(u8, dt.text, "targetSdkVersion")) {
        _ = p.next();
        if (try readDottedOrScalarValue(p)) |v| android.target_sdk = v;
    } else if (std.mem.eql(u8, dt.text, "versionCode")) {
        _ = p.next();
        if (try readDottedOrScalarValue(p)) |v| android.version_code = std.fmt.parseInt(u32, v, 10) catch null;
    } else if (std.mem.eql(u8, dt.text, "versionName")) {
        _ = p.next();
        if (try readDottedOrScalarValue(p)) |v| android.version_name = v;
    } else if (std.mem.eql(u8, dt.text, "manifestPlaceholders")) {
        _ = p.next();
        try parseManifestPlaceholderEntry(p, &ph_list);
    } else if (std.mem.eql(u8, dt.text, "buildConfigField")) {
        _ = p.next();
        try parseBuildConfigField(p, dt, &bc_list);
    } else if (std.mem.eql(u8, dt.text, "resValue")) {
        _ = p.next();
        try parseResValueEntry(p, &rv_list);
    } else if (std.mem.eql(u8, dt.text, "consumerProguardFiles") or std.mem.eql(u8, dt.text, "consumerProguardFile")) {
        _ = p.next();
        for (takeStatement(p)) |tk| {
            if (tk.kind == .string) try cpg_list.append(p.alloc, try p.alloc.dupe(u8, tk.text));
        }
    } else if (std.mem.eql(u8, dt.text, "resourceConfigurations") or std.mem.eql(u8, dt.text, "resConfigs")) {
        _ = p.next();
        for (takeStatement(p)) |tk| {
            if (tk.kind == .string) try lf_list.append(p.alloc, try p.alloc.dupe(u8, tk.text));
        }
    } else if (std.mem.eql(u8, dt.text, "missingDimensionStrategy")) {
        _ = p.next();
        var missing: std.ArrayList(model.KeyValPair) = .empty;
        try missing.appendSlice(p.alloc, android.missing_dimensions);
        try parseMissingDimension(p, &missing);
        android.missing_dimensions = missing.items;
    } else {
        try ignoredSetting(p, dt, "defaultConfig");
        _ = p.next();
        p.skipUnknownStatement();
    }

    if (ph_list.items.len > 0) android.manifest_placeholders = try ph_list.toOwnedSlice(p.alloc);
    if (bc_list.items.len > 0) android.build_config_fields = try bc_list.toOwnedSlice(p.alloc);
    if (rv_list.items.len > 0) android.res_values = try rv_list.toOwnedSlice(p.alloc);
    if (cpg_list.items.len > 0) android.consumer_proguard_files = try cpg_list.toOwnedSlice(p.alloc);
    if (lf_list.items.len > 0) android.android_resources.locale_filters = try lf_list.toOwnedSlice(p.alloc);
}

fn parseBuildFeaturesDotted(p: *Parser, android: *model.AndroidConfig) !void {
    const tok = p.peek();
    if (tok.kind == .ident) {
        const k = tok.text;
        const features = [_]struct { []const u8, *bool }{
            .{ "compose", &android.compose_enabled },
            .{ "buildConfig", &android.build_config_enabled },
            .{ "prefab", &android.prefab_enabled },
            .{ "prefabPublishing", &android.prefab_publishing_enabled },
            .{ "aidl", &android.aidl_enabled },
            .{ "viewBinding", &android.view_binding_enabled },
            .{ "dataBinding", &android.data_binding_enabled },
        };
        const flag: ?*bool = for (features) |f| {
            if (std.mem.eql(u8, k, f[0])) break f[1];
        } else null;
        if (flag) |on| {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| on.* = std.mem.eql(u8, v, "true");
            return;
        }
    }
    _ = p.next();
    if (tok.kind == .ident) {
        if (try readDottedOrScalarValue(p)) |v| {
            if (std.mem.eql(u8, v, "true")) try ignoredSetting(p, tok, "buildFeatures");
            return;
        }
    }
    p.skipUnknownStatement();
}

fn parseCompileOptionsDotted(p: *Parser, android: *model.AndroidConfig) !void {
    const tok = p.peek();
    if (tok.kind == .eof) return;
    _ = p.next();
    const rest = takeStatement(p);
    if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "coreLibraryDesugaringEnabled") or std.mem.eql(u8, tok.text, "isCoreLibraryDesugaringEnabled"))) {
        if (rest.len > 0) {
            if (boolValue(p, rest[rest.len - 1].text)) |b| android.core_library_desugaring_enabled = b;
        }
        return;
    }
    var harmless = tok.kind != .ident or (rest.len > 0 and std.mem.eql(u8, rest[rest.len - 1].text, "false"));
    for ([_][]const u8{ "sourceCompatibility", "targetCompatibility", "encoding", "incremental" }) |name| {
        if (std.mem.eql(u8, tok.text, name)) harmless = true;
    }
    if (!harmless) try ignoredSetting(p, tok, "compileOptions");
}

fn parseTestOptionsDotted(p: *Parser, target: *model.ProjectPatch) !void {
    while (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "unitTests") and p.peekAt(1).kind == .dot) {
        _ = p.next();
        _ = p.next();
    }
    const tok = p.peek();
    if (tok.kind == .eof) return;
    _ = p.next();
    const on = for (takeStatement(p)) |t| {
        if (std.mem.eql(u8, t.text, "true")) break true;
    } else false;
    if (std.mem.endsWith(u8, tok.text, "eturnDefaultValues")) {
        if (on) target.android.unit_tests_return_defaults = true;
    } else if (std.mem.endsWith(u8, tok.text, "ncludeAndroidResources")) {
        if (on) target.android.unit_tests_include_resources = true;
    }
}

fn parsePackagingDotted(p: *Parser, android: *model.AndroidConfig, excludes: *std.ArrayList([]const u8), initial_scope: []const u8) !void {
    var scope = initial_scope;
    while (p.peek().kind == .ident and p.peekAt(1).kind == .dot) {
        const seg = p.next().text;
        _ = p.next();
        scope = seg;
    }
    const tok = p.peek();
    if (tok.kind != .ident) {
        p.skipUnknownStatement();
        return;
    }
    const key = tok.text;
    if (std.mem.eql(u8, key, "excludes") or std.mem.eql(u8, key, "exclude")) {
        _ = p.next();
        for (takeStatement(p)) |t| {
            if (t.kind == .string) try excludes.append(p.alloc, try p.alloc.dupe(u8, t.text));
        }
    } else if (std.mem.eql(u8, key, "pickFirsts") or std.mem.eql(u8, key, "pickFirst")) {
        _ = p.next();
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(p.alloc, android.packaging.pick_firsts);
        for (takeStatement(p)) |t| {
            if (t.kind == .string) try list.append(p.alloc, try p.alloc.dupe(u8, t.text));
        }
        android.packaging.pick_firsts = list.items;
    } else if (std.mem.eql(u8, key, "merges") or std.mem.eql(u8, key, "merge")) {
        _ = p.next();
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(p.alloc, android.packaging.merges);
        for (takeStatement(p)) |t| {
            if (t.kind == .string) try list.append(p.alloc, try p.alloc.dupe(u8, t.text));
        }
        android.packaging.merges = list.items;
    } else if (std.mem.eql(u8, key, "doNotStrip") or std.mem.eql(u8, key, "keepDebugSymbols")) {
        _ = p.next();
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(p.alloc, android.packaging.do_not_strip);
        for (takeStatement(p)) |t| {
            if (t.kind == .string) try list.append(p.alloc, try p.alloc.dupe(u8, t.text));
        }
        android.packaging.do_not_strip = list.items;
    } else if (std.mem.eql(u8, key, "useLegacyPackaging")) {
        _ = p.next();
        var on: ?bool = null;
        for (takeStatement(p)) |t| {
            if (boolValue(p, t.text)) |b| on = b;
        }
        if (on) |b| {
            if (std.mem.eql(u8, scope, "dex")) {
                android.packaging.dex_use_legacy_packaging = b;
            } else {
                android.packaging.jni_use_legacy_packaging = b;
            }
        }
    } else {
        try ignoredSetting(p, tok, scope);
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn parseAndroidBlock(p: *Parser, android: *model.AndroidConfig, kotlin: *model.KotlinConfig, target: *model.ProjectPatch) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident) {
            const key = tok.text;
            if (std.mem.eql(u8, key, "namespace")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.namespace = v;
                continue;
            }
            if (std.mem.eql(u8, key, "compileSdk") or std.mem.eql(u8, key, "compileSdkVersion")) {
                _ = p.next();
                if (p.peek().kind == .lbrace) {
                    try parseCompileSdkBlock(p, android);
                } else if (try readDottedOrScalarValue(p)) |v| {
                    android.compile_sdk = v;
                }
                continue;
            }
            if (std.mem.eql(u8, key, "buildToolsVersion")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.build_tools_version = v;
                continue;
            }
            if (std.mem.eql(u8, key, "ndkVersion")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.ndk_version = v;
                continue;
            }
            if (std.mem.eql(u8, key, "defaultConfig")) {
                _ = p.next();
                if (p.matchKind(.dot)) {
                    try parseDefaultConfigDotted(p, android);
                } else {
                    try parseDefaultConfigBlock(p, android);
                }
                continue;
            }
            if (std.mem.eql(u8, key, "externalNativeBuild")) {
                _ = p.next();
                try parseExternalNativeBuildBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "buildFeatures")) {
                _ = p.next();
                if (p.matchKind(.dot)) {
                    try parseBuildFeaturesDotted(p, android);
                } else {
                    try parseBuildFeaturesBlock(p, android);
                }
                continue;
            }
            // The older `viewBinding { enabled true }`.
            if (std.mem.eql(u8, key, "viewBinding") or std.mem.eql(u8, key, "dataBinding")) {
                _ = p.next();
                for (takeStatement(p)) |st| {
                    if (!std.mem.eql(u8, st.text, "true")) continue;
                    if (key[0] == 'v') android.view_binding_enabled = true else android.data_binding_enabled = true;
                }
                continue;
            }
            if (std.mem.eql(u8, key, "testOptions")) {
                _ = p.next();
                if (p.matchKind(.dot)) {
                    try parseTestOptionsDotted(p, target);
                } else if (p.matchKind(.lbrace)) {
                    try parseTestOptions(p, target, 0);
                }
                continue;
            }
            if (std.mem.eql(u8, key, "lint") or std.mem.eql(u8, key, "lintOptions")) {
                _ = p.next();
                try parseLintBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "buildTypes")) {
                _ = p.next();
                try parseOverlayBlock(p, .build_type, &android.build_types);
                continue;
            }
            if (std.mem.eql(u8, key, "kotlin")) {
                _ = p.next();
                try parseKotlinBlock(p, kotlin, target);
                continue;
            }
            if (std.mem.eql(u8, key, "prefab")) {
                _ = p.next();
                if (p.matchKind(.lbrace)) {
                    var mods: std.ArrayList(model.PrefabModuleSpec) = .empty;
                    try mods.appendSlice(p.alloc, android.prefab_modules);
                    while (true) {
                        p.skipSeps();
                        const mt = p.peek();
                        if (mt.kind == .eof or mt.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (mt.kind != .ident and mt.kind != .string) {
                            _ = p.next();
                            continue;
                        }
                        var mname = p.next().text;
                        if ((std.mem.eql(u8, mname, "create") or std.mem.eql(u8, mname, "register") or std.mem.eql(u8, mname, "named")) and p.matchKind(.lparen)) {
                            if (p.peek().kind == .string) mname = p.next().text;
                            while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                            _ = p.matchKind(.rparen);
                        }
                        var spec: model.PrefabModuleSpec = .{ .name = try p.alloc.dupe(u8, mname) };
                        if (p.matchKind(.lbrace)) {
                            while (true) {
                                p.skipSeps();
                                const ft = p.peek();
                                if (ft.kind == .eof or ft.kind == .rbrace) {
                                    _ = p.matchKind(.rbrace);
                                    break;
                                }
                                if (ft.kind == .ident and std.mem.eql(u8, ft.text, "headers")) {
                                    _ = p.next();
                                    if (try readDottedOrScalarValue(p)) |v| spec.headers = v;
                                    continue;
                                }
                                if (ft.kind == .ident and std.mem.eql(u8, ft.text, "libraryName")) {
                                    _ = p.next();
                                    if (try readDottedOrScalarValue(p)) |v| spec.library_name = v;
                                    continue;
                                }
                                p.skipUnknownStatement();
                            }
                        }
                        try mods.append(p.alloc, spec);
                    }
                    android.prefab_modules = mods.items;
                }
                continue;
            }
            if (std.mem.eql(u8, key, "compileOptions")) {
                _ = p.next();
                if (p.matchKind(.dot)) {
                    try parseCompileOptionsDotted(p, android);
                } else {
                    try parseCompileOptionsBlock(p, android);
                }
                continue;
            }
            if (std.mem.eql(u8, key, "sourceSets")) {
                _ = p.next();
                try parseSourceSetsBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "androidResources") or std.mem.eql(u8, key, "aaptOptions")) {
                _ = p.next();
                try parseAndroidResourcesBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "bundle")) {
                _ = p.next();
                try parseBundleBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "publishing")) {
                _ = p.next();
                try parseAndroidPublishingBlock(p, &android.publishing);
                continue;
            }
            if (std.mem.eql(u8, key, "dynamicFeatures")) {
                _ = p.next();
                var df: std.ArrayList([]const u8) = .empty;
                try df.appendSlice(p.alloc, android.dynamic_features);
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try df.append(p.alloc, try model.normalizeProjectPath(p.alloc, tk.text));
                }
                android.dynamic_features = df.items;
                continue;
            }
            if (std.mem.eql(u8, key, "assetPacks")) {
                _ = p.next();
                var ap: std.ArrayList([]const u8) = .empty;
                try ap.appendSlice(p.alloc, android.asset_packs);
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try ap.append(p.alloc, try model.normalizeProjectPath(p.alloc, tk.text));
                }
                android.asset_packs = ap.items;
                continue;
            }
            if (std.mem.eql(u8, key, "targetProjectPath")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.target_project_path = try model.normalizeProjectPath(p.alloc, v);
                continue;
            }
            if (std.mem.eql(u8, key, "testFixtures")) {
                _ = p.next();
                if (p.matchKind(.lbrace)) {
                    while (true) {
                        p.skipSeps();
                        const st = p.peek();
                        if (st.kind == .eof or st.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (st.kind == .ident and (std.mem.eql(u8, st.text, "enable") or std.mem.eql(u8, st.text, "isEnable"))) {
                            _ = p.next();
                            if (try readDottedOrScalarValue(p)) |v| {
                                if (boolValue(p, v)) |b| android.test_fixtures_enabled = b;
                            }
                            continue;
                        }
                        p.skipUnknownStatement();
                    }
                }
                continue;
            }
            if (std.mem.eql(u8, key, "signingConfigs")) {
                _ = p.next();
                var list: std.ArrayList(model.SigningConfig) = .empty;
                try parseSigningConfigsBlock(p, &list);
                if (list.items.len > 0) android.signing_configs = try list.toOwnedSlice(p.alloc);
                continue;
            }
            if (std.mem.eql(u8, key, "productFlavors")) {
                _ = p.next();
                try parseOverlayBlock(p, .flavor, &android.flavors);
                continue;
            }
            if (std.mem.eql(u8, key, "flavorDimensions")) {
                _ = p.next();
                var dims: std.ArrayList([]const u8) = .empty;
                try dims.appendSlice(p.alloc, android.flavor_dimensions);
                for (takeStatement(p)) |st| {
                    if (st.kind == .string) try dims.append(p.alloc, try p.alloc.dupe(u8, st.text));
                }
                android.flavor_dimensions = dims.items;
                continue;
            }
            if (std.mem.eql(u8, key, "splits")) {
                _ = p.next();
                try parseSplitsBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "packaging") or std.mem.eql(u8, key, "packagingOptions")) {
                _ = p.next();
                var list: std.ArrayList([]const u8) = .empty;
                try list.appendSlice(p.alloc, android.packaging_excludes);
                if (p.matchKind(.dot)) {
                    try parsePackagingDotted(p, android, &list, key);
                } else {
                    try parsePackagingBlock(p, android, &list, key);
                }
                android.packaging_excludes = list.items;
                continue;
            }
            if (std.mem.eql(u8, key, "val") or std.mem.eql(u8, key, "def")) {
                _ = p.next();
                p.skipUnknownStatement();
                continue;
            }
        }
        try ignoredSetting(p, tok, "android");
        _ = p.next();
        p.skipUnknownStatement();
    }
}

/// `splits { abi { enable true; reset(); include "x86", "arm64-v8a"; universalApk true } }`.
/// Other kinds of split (density, language) are reported.
fn parseSplitsBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "abi")) {
            _ = p.next();
            try parseAbiSplits(p, android);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "density")) {
            _ = p.next();
            try parseDensitySplits(p, android);
            continue;
        }
        try ignoredSetting(p, tok, "splits");
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn parseAbiSplits(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var enabled = false;
    var universal = false;
    var reset = false;
    var include: std.ArrayList([]const u8) = .empty;
    var exclude: std.ArrayList([]const u8) = .empty;
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident) {
            const key = tok.text;
            const is_enable = std.mem.eql(u8, key, "enable") or std.mem.eql(u8, key, "isEnable");
            const is_universal = std.mem.eql(u8, key, "universalApk") or std.mem.eql(u8, key, "isUniversalApk");
            if (is_enable or is_universal) {
                _ = p.next();
                var on = false;
                for (takeStatement(p)) |t| {
                    if (boolValue(p, t.text)) |b| on = b;
                }
                if (is_enable) enabled = on else universal = on;
                continue;
            }
            if (std.mem.eql(u8, key, "reset")) {
                _ = p.next();
                _ = takeStatement(p);
                reset = true;
                continue;
            }
            const is_include = std.mem.eql(u8, key, "include");
            if (is_include or std.mem.eql(u8, key, "exclude")) {
                _ = p.next();
                for (takeStatement(p)) |t| {
                    if (t.kind == .string) try (if (is_include) &include else &exclude).append(p.alloc, try p.alloc.dupe(u8, t.text));
                }
                continue;
            }
        }
        try ignoredSetting(p, tok, "splits.abi");
        _ = p.next();
        p.skipUnknownStatement();
    }
    if (!enabled) return;
    // Every ABI is split out unless `reset()` clears the list.
    var abis: std.ArrayList([]const u8) = .empty;
    if (!reset) for ([_][]const u8{ "armeabi-v7a", "arm64-v8a", "x86", "x86_64" }) |a| try abis.append(p.alloc, a);
    for (include.items) |a| {
        if (!containsString(abis.items, a)) try abis.append(p.alloc, a);
    }
    var kept: usize = 0;
    for (abis.items) |a| {
        if (containsString(exclude.items, a)) continue;
        abis.items[kept] = a;
        kept += 1;
    }
    abis.shrinkRetainingCapacity(kept);
    android.abi_splits = .{ .abis = abis.items, .universal = universal };
}

fn parseDensitySplits(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var enabled = false;
    var universal = false;
    var reset = false;
    var include: std.ArrayList([]const u8) = .empty;
    var exclude: std.ArrayList([]const u8) = .empty;
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident) {
            const key = tok.text;
            const is_enable = std.mem.eql(u8, key, "enable") or std.mem.eql(u8, key, "isEnable");
            const is_universal = std.mem.eql(u8, key, "universalApk") or std.mem.eql(u8, key, "isUniversalApk");
            if (is_enable or is_universal) {
                _ = p.next();
                var on = false;
                for (takeStatement(p)) |t| {
                    if (boolValue(p, t.text)) |b| on = b;
                }
                if (is_enable) enabled = on else universal = on;
                continue;
            }
            if (std.mem.eql(u8, key, "reset")) {
                _ = p.next();
                _ = takeStatement(p);
                reset = true;
                continue;
            }
            const is_include = std.mem.eql(u8, key, "include");
            if (is_include or std.mem.eql(u8, key, "exclude")) {
                _ = p.next();
                for (takeStatement(p)) |t| {
                    if (t.kind == .string) try (if (is_include) &include else &exclude).append(p.alloc, try p.alloc.dupe(u8, t.text));
                }
                continue;
            }
        }
        try ignoredSetting(p, tok, "splits.density");
        _ = p.next();
        p.skipUnknownStatement();
    }
    if (!enabled) return;
    var dens: std.ArrayList([]const u8) = .empty;
    if (!reset) for ([_][]const u8{ "mdpi", "hdpi", "xhdpi", "xxhdpi", "xxxhdpi" }) |d| try dens.append(p.alloc, d);
    for (include.items) |d| {
        if (!containsString(dens.items, d)) try dens.append(p.alloc, d);
    }
    var kept: usize = 0;
    for (dens.items) |d| {
        if (containsString(exclude.items, d)) continue;
        dens.items[kept] = d;
        kept += 1;
    }
    dens.shrinkRetainingCapacity(kept);
    android.density_splits = .{ .densities = dens.items, .universal = universal };
}

fn containsString(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// `packaging { jniLibs { excludes += ... }; resources { excludes += ... } }` and the older `packagingOptions { exclude ... }`.
/// `excludes` are acted on. `pickFirsts` already matches what the packager does with a duplicate (the first copy wins).
fn parsePackagingBlock(p: *Parser, android: *model.AndroidConfig, excludes: *std.ArrayList([]const u8), scope: []const u8) Allocator.Error!void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var merges: std.ArrayList([]const u8) = .empty;
    try merges.appendSlice(p.alloc, android.packaging.merges);
    var pick_firsts: std.ArrayList([]const u8) = .empty;
    try pick_firsts.appendSlice(p.alloc, android.packaging.pick_firsts);
    var do_not_strip: std.ArrayList([]const u8) = .empty;
    try do_not_strip.appendSlice(p.alloc, android.packaging.do_not_strip);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident) {
            const key = tok.text;
            const nested = std.mem.eql(u8, key, "jniLibs") or std.mem.eql(u8, key, "resources") or std.mem.eql(u8, key, "dex");
            if (nested and p.peekAt(1).kind == .lbrace) {
                _ = p.next();
                android.packaging.merges = merges.items;
                android.packaging.pick_firsts = pick_firsts.items;
                android.packaging.do_not_strip = do_not_strip.items;
                try parsePackagingBlock(p, android, excludes, key);
                merges = .empty;
                try merges.appendSlice(p.alloc, android.packaging.merges);
                pick_firsts = .empty;
                try pick_firsts.appendSlice(p.alloc, android.packaging.pick_firsts);
                do_not_strip = .empty;
                try do_not_strip.appendSlice(p.alloc, android.packaging.do_not_strip);
                continue;
            }
            // `resources.excludes += "x"`
            if (nested and p.peekAt(1).kind == .dot) {
                _ = p.next();
                _ = p.next();
                continue;
            }
            if (std.mem.eql(u8, key, "excludes") or std.mem.eql(u8, key, "exclude")) {
                _ = p.next();
                for (takeStatement(p)) |t| {
                    if (t.kind == .string) try excludes.append(p.alloc, try p.alloc.dupe(u8, t.text));
                }
                continue;
            }
            if (std.mem.eql(u8, key, "pickFirsts") or std.mem.eql(u8, key, "pickFirst")) {
                _ = p.next();
                for (takeStatement(p)) |t| {
                    if (t.kind == .string) try pick_firsts.append(p.alloc, try p.alloc.dupe(u8, t.text));
                }
                continue;
            }
            if (std.mem.eql(u8, key, "merges") or std.mem.eql(u8, key, "merge")) {
                _ = p.next();
                for (takeStatement(p)) |t| {
                    if (t.kind == .string) try merges.append(p.alloc, try p.alloc.dupe(u8, t.text));
                }
                continue;
            }
            if (std.mem.eql(u8, key, "doNotStrip") or std.mem.eql(u8, key, "keepDebugSymbols")) {
                _ = p.next();
                for (takeStatement(p)) |t| {
                    if (t.kind == .string) try do_not_strip.append(p.alloc, try p.alloc.dupe(u8, t.text));
                }
                continue;
            }
            if (std.mem.eql(u8, key, "useLegacyPackaging")) {
                _ = p.next();
                var on: ?bool = null;
                for (takeStatement(p)) |t| {
                    if (boolValue(p, t.text)) |b| on = b;
                }
                if (on) |b| {
                    if (std.mem.eql(u8, scope, "dex")) {
                        android.packaging.dex_use_legacy_packaging = b;
                    } else {
                        android.packaging.jni_use_legacy_packaging = b;
                    }
                }
                continue;
            }
        }
        try ignoredSetting(p, tok, scope);
        _ = p.next();
        p.skipUnknownStatement();
    }
    android.packaging.merges = merges.items;
    android.packaging.pick_firsts = pick_firsts.items;
    android.packaging.do_not_strip = do_not_strip.items;
}

/// `firebaseCrashlytics { mappingFileUploadEnabled true; nativeSymbolUploadEnabled true }`.
fn parseCrashlyticsBlock(p: *Parser, mapping: *?bool, native: *?bool) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ident) {
            const key = tok.text;
            const is_mapping = std.mem.eql(u8, key, "mappingFileUploadEnabled");
            if (is_mapping or std.mem.eql(u8, key, "nativeSymbolUploadEnabled")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| {
                    if (boolValue(p, v)) |b| (if (is_mapping) mapping else native).* = b;
                }
                continue;
            }
        }
        try ignoredSetting(p, tok, "firebaseCrashlytics");
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn parseManifestPlaceholderEntry(p: *Parser, list: *std.ArrayList(model.KeyValPair)) !void {
    if (p.matchKind(.lbracket)) {
        const k = if (p.peek().kind == .string) try p.alloc.dupe(u8, p.next().text) else null;
        _ = p.matchKind(.rbracket);
        _ = p.matchKind(.eq);
        if (k) |key_s| {
            if (p.peek().kind == .string) {
                try list.append(p.alloc, .{
                    .key = key_s,
                    .val = try p.alloc.dupe(u8, p.next().text),
                });
                return;
            }
        }
        p.skipUnknownStatement();
        return;
    }
    _ = p.matchKind(.eq);
    if (p.matchKind(.lbracket)) {
        while (p.peek().kind != .eof and p.peek().kind != .rbracket) {
            if (p.peek().kind == .ident or p.peek().kind == .string) {
                const k_s = try p.alloc.dupe(u8, p.next().text);
                if (p.matchKind(.colon) and p.peek().kind == .string) {
                    try list.append(p.alloc, .{
                        .key = k_s,
                        .val = try p.alloc.dupe(u8, p.next().text),
                    });
                }
                _ = p.matchKind(.comma);
            } else {
                _ = p.next();
            }
        }
        _ = p.matchKind(.rbracket);
        return;
    }
    p.skipUnknownStatement();
}

/// `buildConfigField("String", "NAME", "\"value\"")`, with or without parentheses.
fn parseBuildConfigField(p: *Parser, at: Token, list: *std.ArrayList(model.BuildConfigEntry)) !void {
    var args: std.ArrayList(Token) = .empty;
    for (takeStatement(p)) |tk| {
        if (tk.kind != .comma and tk.kind != .newline and tk.kind != .lparen and tk.kind != .rparen) try args.append(p.alloc, tk);
    }
    // Only literals (after known-variable interpolation): three strings and no unresolved ${...}.
    const interp_val = if (args.items.len == 3 and args.items[2].kind == .string)
        try interpolateString(p, args.items[2])
    else
        "";
    if (args.items.len == 3 and
        args.items[0].kind == .string and
        args.items[1].kind == .string and
        args.items[2].kind == .string and
        std.mem.indexOf(u8, interp_val, "${") == null)
    {
        try list.append(p.alloc, .{
            .type_name = try p.alloc.dupe(u8, args.items[0].text),
            .name = try p.alloc.dupe(u8, args.items[1].text),
            .value_expr = try p.alloc.dupe(u8, interp_val),
        });
    } else if (args.items.len >= 2) {
        const name = args.items[1].text;
        const msg = try std.fmt.allocPrint(p.alloc, "buildConfigField {s} is computed and is left out: pass --build-config-env String:{s}=ENV_VAR", .{ name, name });
        try p.recordCompatIssue(at, "IGNORED_BUILD_CONFIG", msg, "only literal values are read from the build script");
    }
}

/// `missingDimensionStrategy "store", "play", "amazon"`
fn parseMissingDimension(p: *Parser, list: *std.ArrayList(model.KeyValPair)) !void {
    var dimension: ?[]const u8 = null;
    for (takeStatement(p)) |t| {
        if (t.kind != .string) continue;
        if (dimension) |d| try list.append(p.alloc, .{ .key = d, .val = try p.alloc.dupe(u8, t.text) }) else dimension = try p.alloc.dupe(u8, t.text);
    }
}

fn parseResValueEntry(p: *Parser, list: *std.ArrayList(model.ResValueEntry)) !void {
    var args: std.ArrayList([]const u8) = .empty;
    for (takeStatement(p)) |tk| {
        if (tk.kind == .string) try args.append(p.alloc, try p.alloc.dupe(u8, try interpolateString(p, tk)));
    }
    if (args.items.len >= 3) {
        try list.append(p.alloc, .{
            .res_type = args.items[0],
            .name = args.items[1],
            .value = args.items[2],
        });
    }
}

fn parseSourceSetsBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var sets: std.ArrayList(model.SourceSetOverride) = .empty;
    try sets.appendSlice(p.alloc, android.source_sets);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind != .ident and tok.kind != .string) {
            _ = p.next();
            continue;
        }
        var name = p.next().text;
        const wrapped = std.mem.eql(u8, name, "named") or std.mem.eql(u8, name, "getByName") or std.mem.eql(u8, name, "create") or std.mem.eql(u8, name, "maybeCreate");
        if (wrapped and p.peek().kind == .lparen) {
            _ = p.next();
            if (p.peek().kind == .string) name = p.next().text;
            while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
            _ = p.matchKind(.rparen);
        }
        if (!p.matchKind(.lbrace)) {
            p.skipUnknownStatement();
            continue;
        }
        var java_d: std.ArrayList([]const u8) = .empty;
        var kt_d: std.ArrayList([]const u8) = .empty;
        var res_d: std.ArrayList([]const u8) = .empty;
        var assets_d: std.ArrayList([]const u8) = .empty;
        var jni_d: std.ArrayList([]const u8) = .empty;
        var aidl_d: std.ArrayList([]const u8) = .empty;
        var mf: ?[]const u8 = null;
        while (true) {
            p.skipSeps();
            const st = p.peek();
            if (st.kind == .eof or st.kind == .rbrace) {
                _ = p.matchKind(.rbrace);
                break;
            }
            if (st.kind == .ident) {
                const k = p.next().text;
                const dst: ?*std.ArrayList([]const u8) =
                    if (std.mem.eql(u8, k, "java")) &java_d
                    else if (std.mem.eql(u8, k, "kotlin")) &kt_d
                    else if (std.mem.eql(u8, k, "res")) &res_d
                    else if (std.mem.eql(u8, k, "assets")) &assets_d
                    else if (std.mem.eql(u8, k, "jniLibs")) &jni_d
                    else if (std.mem.eql(u8, k, "aidl")) &aidl_d
                    else null;
                if (dst) |list| {
                    if (p.matchKind(.lbrace)) {
                        while (true) {
                            p.skipSeps();
                            if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                                _ = p.matchKind(.rbrace);
                                break;
                            }
                            for (takeStatement(p)) |tk| {
                                if (tk.kind == .string) try list.append(p.alloc, try p.alloc.dupe(u8, try interpolateString(p, tk)));
                            }
                        }
                    } else {
                        for (takeStatement(p)) |tk| {
                            if (tk.kind == .string) try list.append(p.alloc, try p.alloc.dupe(u8, try interpolateString(p, tk)));
                        }
                    }
                    continue;
                }
                if (std.mem.eql(u8, k, "manifest")) {
                    for (takeStatement(p)) |tk| {
                        if (tk.kind == .string) mf = try p.alloc.dupe(u8, try interpolateString(p, tk));
                    }
                    continue;
                }
            }
            p.skipUnknownStatement();
        }
        try sets.append(p.alloc, .{
            .name = try p.alloc.dupe(u8, name),
            .java_dirs = java_d.items,
            .kotlin_dirs = kt_d.items,
            .res_dirs = res_d.items,
            .assets_dirs = assets_d.items,
            .jni_libs_dirs = jni_d.items,
            .aidl_dirs = aidl_d.items,
            .manifest_file = mf,
        });
    }
    android.source_sets = sets.items;
}

fn parseAndroidResourcesBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var nc: std.ArrayList([]const u8) = .empty;
    try nc.appendSlice(p.alloc, android.android_resources.no_compress);
    var ap: std.ArrayList([]const u8) = .empty;
    try ap.appendSlice(p.alloc, android.android_resources.additional_parameters);
    var lf: std.ArrayList([]const u8) = .empty;
    try lf.appendSlice(p.alloc, android.android_resources.locale_filters);
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (std.mem.eql(u8, k, "noCompress")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try nc.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "ignoreAssetsPattern")) {
                if (try readDottedOrScalarValue(p)) |v| android.android_resources.ignore_assets_pattern = v;
                continue;
            }
            if (std.mem.eql(u8, k, "additionalParameters")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try ap.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "cruncherEnabled") or std.mem.eql(u8, k, "isCruncherEnabled")) {
                if (try readDottedOrScalarValue(p)) |v| android.android_resources.cruncher_enabled = boolValue(p, v);
                continue;
            }
            if (std.mem.eql(u8, k, "localeFilters") or std.mem.eql(u8, k, "resourceConfigurations") or std.mem.eql(u8, k, "resConfigs")) {
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try lf.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
            if (std.mem.eql(u8, k, "generateLocaleConfig")) {
                if (try readDottedOrScalarValue(p)) |v| {
                    if (boolValue(p, v)) |b| android.android_resources.generate_locale_config = b;
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
    android.android_resources.no_compress = nc.items;
    android.android_resources.additional_parameters = ap.items;
    android.android_resources.locale_filters = lf.items;
}

fn parseAssetPackBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (std.mem.eql(u8, k, "packName")) {
                if (try readDottedOrScalarValue(p)) |v| android.asset_pack_name = v;
                continue;
            }
            if (std.mem.eql(u8, k, "dynamicDelivery") and p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    const st = p.peek();
                    if (st.kind == .eof or st.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (st.kind == .ident and std.mem.eql(u8, st.text, "deliveryType")) {
                        _ = p.next();
                        if (try readDottedOrScalarValue(p)) |v| android.asset_pack_delivery = v;
                        continue;
                    }
                    p.skipUnknownStatement();
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
}

fn parseAndroidPublishingBlock(p: *Parser, pub_cfg: *model.AndroidPublishingConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            if (std.mem.eql(u8, k, "singleVariant")) {
                if (p.matchKind(.lparen)) {
                    if (p.expectStringOrIdentValue()) |sv| pub_cfg.single_variant = try p.alloc.dupe(u8, sv);
                    while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                    _ = p.matchKind(.rparen);
                } else if (p.expectStringOrIdentValue()) |sv| {
                    pub_cfg.single_variant = try p.alloc.dupe(u8, sv);
                }
                if (p.matchKind(.lbrace)) {
                    while (true) {
                        p.skipSeps();
                        const st = p.peek();
                        if (st.kind == .eof or st.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (st.kind == .ident and std.mem.eql(u8, st.text, "withSourcesJar")) pub_cfg.with_sources_jar = true;
                        if (st.kind == .ident and std.mem.eql(u8, st.text, "withJavadocJar")) pub_cfg.with_javadoc_jar = true;
                        _ = p.next();
                        p.skipUnknownStatement();
                    }
                }
                continue;
            }
            if (std.mem.eql(u8, k, "multipleVariants")) {
                if (p.matchKind(.lparen)) {
                    while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                    _ = p.matchKind(.rparen);
                }
                if (p.matchKind(.lbrace)) {
                    while (true) {
                        p.skipSeps();
                        const st = p.peek();
                        if (st.kind == .eof or st.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (st.kind == .ident and std.mem.eql(u8, st.text, "allVariants")) pub_cfg.all_variants = true;
                        if (st.kind == .ident and std.mem.eql(u8, st.text, "withSourcesJar")) pub_cfg.with_sources_jar = true;
                        if (st.kind == .ident and std.mem.eql(u8, st.text, "withJavadocJar")) pub_cfg.with_javadoc_jar = true;
                        _ = p.next();
                        p.skipUnknownStatement();
                    }
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
}

fn parseBundleBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = p.next().text;
            const slot: ?*?bool =
                if (std.mem.eql(u8, k, "language")) &android.bundle.language_split
                else if (std.mem.eql(u8, k, "density")) &android.bundle.density_split
                else if (std.mem.eql(u8, k, "abi")) &android.bundle.abi_split
                else if (std.mem.eql(u8, k, "texture")) &android.bundle.texture_split
                else if (std.mem.eql(u8, k, "deviceTier")) &android.bundle.device_tier_split
                else if (std.mem.eql(u8, k, "countrySet")) &android.bundle.country_set_split
                else if (std.mem.eql(u8, k, "storeArchive")) &android.bundle.store_archive
                else null;
            if (slot != null and p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    const st = p.peek();
                    if (st.kind == .eof or st.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (st.kind == .ident and (std.mem.eql(u8, st.text, "enableSplit") or std.mem.eql(u8, st.text, "enable"))) {
                        _ = p.next();
                        if (try readDottedOrScalarValue(p)) |v| slot.?.* = boolValue(p, v);
                        continue;
                    }
                    p.skipUnknownStatement();
                }
                continue;
            }
        }
        p.skipUnknownStatement();
    }
}

fn parseDefaultConfigBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var abi_list: std.ArrayList([]const u8) = .empty;
    for (android.abi_filters) |x| try abi_list.append(p.alloc, x);
    var ph_list: std.ArrayList(model.KeyValPair) = .empty;
    for (android.manifest_placeholders) |x| try ph_list.append(p.alloc, x);
    var bc_list: std.ArrayList(model.BuildConfigEntry) = .empty;
    for (android.build_config_fields) |x| try bc_list.append(p.alloc, x);
    var rv_list: std.ArrayList(model.ResValueEntry) = .empty;
    for (android.res_values) |x| try rv_list.append(p.alloc, x);
    var cpg_list: std.ArrayList([]const u8) = .empty;
    for (android.consumer_proguard_files) |x| try cpg_list.append(p.alloc, x);
    var lf_list: std.ArrayList([]const u8) = .empty;
    for (android.android_resources.locale_filters) |x| try lf_list.append(p.alloc, x);

    while (true) {
        p.skipSeps();
        const dt = p.peek();
        if (dt.kind == .eof) break;
        if (dt.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (dt.kind == .ident) {
            if (std.mem.eql(u8, dt.text, "testInstrumentationRunner")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.test_runner = v;
                continue;
            }
            if (std.mem.eql(u8, dt.text, "applicationId")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.application_id = v;
                continue;
            }
            if (std.mem.eql(u8, dt.text, "minSdk") or std.mem.eql(u8, dt.text, "minSdkVersion")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.min_sdk = v;
                continue;
            }
            if (std.mem.eql(u8, dt.text, "targetSdk") or std.mem.eql(u8, dt.text, "targetSdkVersion")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.target_sdk = v;
                continue;
            }
            if (std.mem.eql(u8, dt.text, "versionCode")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| {
                    android.version_code = std.fmt.parseInt(u32, v, 10) catch null;
                }
                continue;
            }
            if (std.mem.eql(u8, dt.text, "versionName")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| android.version_name = v;
                continue;
            }
            if (std.mem.eql(u8, dt.text, "manifestPlaceholders")) {
                _ = p.next();
                try parseManifestPlaceholderEntry(p, &ph_list);
                continue;
            }
            if (std.mem.eql(u8, dt.text, "externalNativeBuild")) {
                _ = p.next();
                if (p.matchKind(.lbrace)) {
                    while (true) {
                        p.skipSeps();
                        const et = p.peek();
                        if (et.kind == .eof or et.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (et.kind == .ident and std.mem.eql(u8, et.text, "cmake")) {
                            _ = p.next();
                            try parseNativeBuildFlagsBlock(p, &android.cmake_flags, null, true);
                            continue;
                        }
                        if (et.kind == .ident and std.mem.eql(u8, et.text, "ndkBuild")) {
                            _ = p.next();
                            try parseNativeBuildFlagsBlock(p, &android.ndk_build_flags, null, false);
                            continue;
                        }
                        p.skipUnknownStatement();
                    }
                }
                continue;
            }
            if (std.mem.eql(u8, dt.text, "javaCompileOptions")) {
                _ = p.next();
                try parseProcessorArgs(p, android);
                continue;
            }
            if (std.mem.eql(u8, dt.text, "ndk")) {
                _ = p.next();
                if (p.matchKind(.lbrace)) {
                    while (true) {
                        p.skipSeps();
                        const nt = p.peek();
                        if (nt.kind == .eof or nt.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (nt.kind == .ident and std.mem.eql(u8, nt.text, "abiFilters")) {
                            _ = p.next();
                            while (p.peek().kind != .eof and p.peek().kind != .newline and p.peek().kind != .semi and p.peek().kind != .rbrace) {
                                if (p.peek().kind == .string) {
                                    try abi_list.append(p.alloc, try p.alloc.dupe(u8, p.next().text));
                                } else {
                                    _ = p.next();
                                }
                            }
                            continue;
                        }
                        _ = p.next();
                        p.skipUnknownStatement();
                    }
                }
                continue;
            }
            if (std.mem.eql(u8, dt.text, "buildConfigField")) {
                _ = p.next();
                try parseBuildConfigField(p, dt, &bc_list);
                continue;
            }
            if (std.mem.eql(u8, dt.text, "resValue")) {
                _ = p.next();
                try parseResValueEntry(p, &rv_list);
                continue;
            }
            if (std.mem.eql(u8, dt.text, "consumerProguardFiles") or std.mem.eql(u8, dt.text, "consumerProguardFile")) {
                _ = p.next();
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try cpg_list.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
            if (std.mem.eql(u8, dt.text, "resourceConfigurations") or std.mem.eql(u8, dt.text, "resConfigs")) {
                _ = p.next();
                for (takeStatement(p)) |tk| {
                    if (tk.kind == .string) try lf_list.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                }
                continue;
            }
            if (std.mem.eql(u8, dt.text, "vectorDrawables")) {
                _ = p.next();
                if (p.matchKind(.lbrace)) {
                    var gd: std.ArrayList([]const u8) = .empty;
                    try gd.appendSlice(p.alloc, android.vector_drawables.generated_densities);
                    while (true) {
                        p.skipSeps();
                        const vt = p.peek();
                        if (vt.kind == .eof or vt.kind == .rbrace) {
                            _ = p.matchKind(.rbrace);
                            break;
                        }
                        if (vt.kind == .ident and std.mem.eql(u8, vt.text, "useSupportLibrary")) {
                            _ = p.next();
                            if (try readDottedOrScalarValue(p)) |v| {
                                if (boolValue(p, v)) |b| android.vector_drawables.use_support_library = b;
                            }
                            continue;
                        }
                        if (vt.kind == .ident and std.mem.eql(u8, vt.text, "generatedDensities")) {
                            _ = p.next();
                            for (takeStatement(p)) |tk| {
                                if (tk.kind == .string) try gd.append(p.alloc, try p.alloc.dupe(u8, tk.text));
                            }
                            continue;
                        }
                        p.skipUnknownStatement();
                    }
                    android.vector_drawables.generated_densities = gd.items;
                }
                continue;
            }
            if (std.mem.eql(u8, dt.text, "firebaseCrashlytics")) {
                _ = p.next();
                try parseCrashlyticsBlock(p, &android.crashlytics_mapping_upload, &android.crashlytics_native_symbols);
                continue;
            }
            if (std.mem.eql(u8, dt.text, "missingDimensionStrategy")) {
                _ = p.next();
                var missing: std.ArrayList(model.KeyValPair) = .empty;
                try missing.appendSlice(p.alloc, android.missing_dimensions);
                try parseMissingDimension(p, &missing);
                android.missing_dimensions = missing.items;
                continue;
            }
        }
        try ignoredSetting(p, dt, "defaultConfig");
        _ = p.next();
        p.skipUnknownStatement();
    }

    if (abi_list.items.len > 0) android.abi_filters = try abi_list.toOwnedSlice(p.alloc);
    if (ph_list.items.len > 0) android.manifest_placeholders = try ph_list.toOwnedSlice(p.alloc);
    if (bc_list.items.len > 0) android.build_config_fields = try bc_list.toOwnedSlice(p.alloc);
    if (rv_list.items.len > 0) android.res_values = try rv_list.toOwnedSlice(p.alloc);
    if (cpg_list.items.len > 0) android.consumer_proguard_files = try cpg_list.toOwnedSlice(p.alloc);
    if (lf_list.items.len > 0) android.android_resources.locale_filters = try lf_list.toOwnedSlice(p.alloc);
}

fn parseExternalNativeBuildBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "cmake")) {
            _ = p.next();
            try parseNativeBuildFlagsBlock(p, &android.cmake_flags, android, true);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "ndkBuild")) {
            _ = p.next();
            try parseNativeBuildFlagsBlock(p, &android.ndk_build_flags, android, false);
            continue;
        }
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn parseBuildFeaturesBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident) {
            const k = tok.text;
            const features = [_]struct { []const u8, *bool }{
                .{ "compose", &android.compose_enabled },
                .{ "buildConfig", &android.build_config_enabled },
                .{ "prefab", &android.prefab_enabled },
                .{ "prefabPublishing", &android.prefab_publishing_enabled },
                .{ "aidl", &android.aidl_enabled },
                .{ "viewBinding", &android.view_binding_enabled },
                .{ "dataBinding", &android.data_binding_enabled },
            };
            const flag: ?*bool = for (features) |f| {
                if (std.mem.eql(u8, k, f[0])) break f[1];
            } else null;
            if (flag) |on| {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| on.* = std.mem.eql(u8, v, "true");
                continue;
            }
        }
        _ = p.next();
        if (tok.kind == .ident) {
            if (try readDottedOrScalarValue(p)) |v| {
                if (std.mem.eql(u8, v, "true")) try ignoredSetting(p, tok, "buildFeatures");
                continue;
            }
        }
        p.skipUnknownStatement();
    }
}

/// Java versions do not change the dex; desugaring flag is read and other options warn.
fn parseCompileOptionsBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            return;
        }
        _ = p.next();
        const rest = takeStatement(p);
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "coreLibraryDesugaringEnabled") or std.mem.eql(u8, tok.text, "isCoreLibraryDesugaringEnabled"))) {
            if (rest.len > 0) {
                if (boolValue(p, rest[rest.len - 1].text)) |b| android.core_library_desugaring_enabled = b;
            }
            continue;
        }
        var harmless = tok.kind != .ident or (rest.len > 0 and std.mem.eql(u8, rest[rest.len - 1].text, "false"));
        for ([_][]const u8{ "sourceCompatibility", "targetCompatibility", "encoding", "incremental" }) |name| {
            if (std.mem.eql(u8, tok.text, name)) harmless = true;
        }
        if (!harmless) try ignoredSetting(p, tok, "compileOptions");
    }
}

/// The settings that change whether `lint` passes: `abortOnError`, `warningsAsErrors`, `disable`, `baseline`.
fn parseLintBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var disable: std.ArrayList([]const u8) = .empty;
    var check_only: std.ArrayList([]const u8) = .empty;
    var enable: std.ArrayList([]const u8) = .empty;
    var error_ids: std.ArrayList([]const u8) = .empty;
    var warning_ids: std.ArrayList([]const u8) = .empty;
    var fatal_ids: std.ArrayList([]const u8) = .empty;
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        _ = p.next();
        const rest = takeStatement(p);
        const last = if (rest.len > 0) rest[rest.len - 1].text else "";
        if (std.mem.eql(u8, tok.text, "abortOnError") or std.mem.eql(u8, tok.text, "isAbortOnError")) {
            if (std.mem.eql(u8, last, "false")) android.lint_abort_on_error = false;
        } else if (std.mem.eql(u8, tok.text, "warningsAsErrors") or std.mem.eql(u8, tok.text, "isWarningsAsErrors")) {
            if (std.mem.eql(u8, last, "true")) android.lint_warnings_as_errors = true;
        } else if (std.mem.eql(u8, tok.text, "disable")) {
            for (rest) |t| if (t.kind == .string) try disable.append(p.alloc, try p.alloc.dupe(u8, t.text));
        } else if (std.mem.eql(u8, tok.text, "checkOnly")) {
            for (rest) |t| if (t.kind == .string) try check_only.append(p.alloc, try p.alloc.dupe(u8, t.text));
        } else if (std.mem.eql(u8, tok.text, "enable")) {
            for (rest) |t| if (t.kind == .string) try enable.append(p.alloc, try p.alloc.dupe(u8, t.text));
        } else if (std.mem.eql(u8, tok.text, "error")) {
            for (rest) |t| if (t.kind == .string) try error_ids.append(p.alloc, try p.alloc.dupe(u8, t.text));
        } else if (std.mem.eql(u8, tok.text, "warning")) {
            for (rest) |t| if (t.kind == .string) try warning_ids.append(p.alloc, try p.alloc.dupe(u8, t.text));
        } else if (std.mem.eql(u8, tok.text, "fatal")) {
            for (rest) |t| if (t.kind == .string) try fatal_ids.append(p.alloc, try p.alloc.dupe(u8, t.text));
        } else if (std.mem.eql(u8, tok.text, "sarifReport") or std.mem.eql(u8, tok.text, "isSarifReport")) {
            if (std.mem.eql(u8, last, "true")) android.lint_sarif_report = true;
        } else if (std.mem.eql(u8, tok.text, "xmlReport") or std.mem.eql(u8, tok.text, "isXmlReport")) {
            if (std.mem.eql(u8, last, "true")) android.lint_xml_report = true;
        } else if (std.mem.eql(u8, tok.text, "lintConfig")) {
            for (rest) |t| if (t.kind == .string) {
                android.lint_config = try p.alloc.dupe(u8, t.text);
            };
        } else if (std.mem.eql(u8, tok.text, "baseline")) {
            for (rest) |t| {
                if (t.kind == .string) android.lint_baseline = try p.alloc.dupe(u8, t.text);
            }
        } else {
            // Report-format switches change nothing about the result.
            for ([_][]const u8{ "checkReleaseBuilds", "isCheckReleaseBuilds", "checkDependencies", "htmlReport", "textReport", "quiet" }) |name| {
                if (std.mem.eql(u8, tok.text, name)) break;
            } else try ignoredSetting(p, tok, "lint");
        }
    }
    android.lint_disable = disable.items;
    android.lint_check_only = check_only.items;
    android.lint_enable = enable.items;
    android.lint_error = error_ids.items;
    android.lint_warning = warning_ids.items;
    android.lint_fatal = fatal_ids.items;
}

const Call = struct { name: []const u8, args: []const []const u8 };

/// For blocks where only a few calls matter: every `name("a", "b")` or `name "a"` at any depth,
/// plus `"k": "v"` and `["k"] = "v"`, reported as calls to `arg`.
fn collectCalls(p: *Parser) ![]const Call {
    var out: std.ArrayList(Call) = .empty;
    p.skipSeps();
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return out.items;
    }
    var depth: usize = 1;
    while (p.peek().kind != .eof) {
        const t = p.next();
        switch (t.kind) {
            .lbrace => depth += 1,
            .rbrace => {
                depth -= 1;
                if (depth == 0) break;
            },
            .ident => {
                _ = p.matchKind(.lparen);
                var args: std.ArrayList([]const u8) = .empty;
                while (p.peek().kind == .string) {
                    try args.append(p.alloc, try p.alloc.dupe(u8, p.next().text));
                    if (!p.matchKind(.comma)) break;
                }
                if (args.items.len > 0) try out.append(p.alloc, .{ .name = t.text, .args = args.items });
            },
            .string => {
                _ = p.matchKind(.rbracket);
                if ((p.matchKind(.colon) or p.matchKind(.eq)) and p.peek().kind == .string) {
                    const pair = try p.alloc.dupe([]const u8, &.{ try p.alloc.dupe(u8, t.text), try p.alloc.dupe(u8, p.next().text) });
                    try out.append(p.alloc, .{ .name = "arg", .args = pair });
                }
            },
            else => {},
        }
    }
    return out.items;
}

/// `ksp {}`, `kapt {}`, `annotationProcessorOptions {}` and the Room plugin all end up as processor arguments.
fn parseProcessorArgs(p: *Parser, android: *model.AndroidConfig) !void {
    var list: std.ArrayList(model.KeyValPair) = .empty;
    try list.appendSlice(p.alloc, android.ksp_args);
    for (try collectCalls(p)) |call| {
        if (std.mem.eql(u8, call.name, "arg") and call.args.len >= 2) {
            try list.append(p.alloc, .{ .key = call.args[0], .val = call.args[1] });
        } else if (std.mem.eql(u8, call.name, "schemaDirectory")) {
            try list.append(p.alloc, .{ .key = "room.schemaLocation", .val = call.args[call.args.len - 1] });
        }
    }
    android.ksp_args = list.items;
}

fn parseAnnotationList(p: *Parser, into: *[]const []const u8) !void {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(p.alloc, into.*);
    for (try collectCalls(p)) |call| {
        if (std.mem.startsWith(u8, call.name, "annotation")) try list.appendSlice(p.alloc, call.args);
    }
    into.* = list.items;
}

const OverlayKind = enum {
    build_type,
    flavor,

    fn label(self: OverlayKind) []const u8 {
        return if (self == .build_type) "buildTypes" else "productFlavors";
    }
};

/// `buildTypes {}` and `productFlavors {}`: `name {}`, `create("name") {}` and friends.
fn parseOverlayBlock(p: *Parser, kind: OverlayKind, list: *[]const model.Overlay) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var found: std.ArrayList(model.Overlay) = .empty;
    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind != .ident and tok.kind != .string) {
            _ = p.next();
            continue;
        }
        var name = p.next().text;
        var wrapped = false;
        for ([_][]const u8{ "create", "register", "getByName", "named", "maybeCreate" }) |call| {
            if (std.mem.eql(u8, name, call)) wrapped = true;
        }
        if (wrapped and p.peek().kind == .lparen) {
            _ = p.next();
            name = if (p.peek().kind == .string) p.next().text else "";
            while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
            _ = p.matchKind(.rparen);
        }
        const configures_all = std.mem.eql(u8, name, "all") or std.mem.eql(u8, name, "configureEach");
        if (configures_all and p.peek().kind == .lbrace) {
            const common = try parseOverlayEntry(p, kind, "");
            if (kind == .build_type) {
                for ([_][]const u8{ "debug", "release" }) |def_bt| {
                    var exists = false;
                    for (found.items) |f| if (std.mem.eql(u8, f.name, def_bt)) {
                        exists = true;
                    };
                    if (!exists) try found.append(p.alloc, .{ .name = def_bt });
                }
            }
            for (found.items) |*ov| {
                const orig_name = ov.name;
                ov.* = try ov.merge(p.alloc, common);
                ov.name = orig_name;
            }
            continue;
        }
        if (name.len == 0 or configures_all or p.peek().kind != .lbrace) {
            if (configures_all) try ignoredSetting(p, tok, kind.label());
            // `create("x")` with no block still declares x.
            if (wrapped and name.len > 0 and p.peek().kind != .lbrace) try found.append(p.alloc, .{ .name = try p.alloc.dupe(u8, name) });
            p.skipUnknownStatement();
            continue;
        }
        try found.append(p.alloc, try parseOverlayEntry(p, kind, try p.alloc.dupe(u8, name)));
    }
    list.* = try model.mergeOverlays(p.alloc, list.*, found.items);
}

fn parseOverlayEntry(p: *Parser, kind: OverlayKind, name: []const u8) !model.Overlay {
    var o: model.Overlay = .{ .name = name };
    if (!p.matchKind(.lbrace)) return o;
    var pro: std.ArrayList([]const u8) = .empty;
    var cpro: std.ArrayList([]const u8) = .empty;
    var placeholders: std.ArrayList(model.KeyValPair) = .empty;
    var fields: std.ArrayList(model.BuildConfigEntry) = .empty;
    var res_vals: std.ArrayList(model.ResValueEntry) = .empty;
    var missing: std.ArrayList(model.KeyValPair) = .empty;

    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof) break;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind != .ident) {
            _ = p.next();
            p.skipUnknownStatement();
            continue;
        }
        const key = tok.text;
        const is = struct {
            fn is(k: []const u8, names: []const []const u8) bool {
                for (names) |n| {
                    if (std.mem.eql(u8, k, n)) return true;
                }
                return false;
            }
        }.is;
        if (std.mem.eql(u8, key, "signingConfig")) {
            _ = p.next();
            _ = p.matchKind(.eq);
            // signingConfigs.release, signingConfigs["release"], signingConfigs.getByName("release"), or null
            const expr = takeStatement(p);
            var ref: ?[]const u8 = null;
            if (expr.len >= 3 and std.mem.eql(u8, expr[0].text, "signingConfigs")) {
                for (expr[1..]) |t| {
                    if (t.kind == .string or (t.kind == .ident and expr.len == 3)) ref = t.text;
                }
            }
            // Any other expression still names a key, so a release must not fall back to the debug one.
            if (ref == null and expr.len > 0 and !std.mem.eql(u8, expr[0].text, "null")) ref = expr[0].text;
            if (ref) |r| o.signing = try p.alloc.dupe(u8, r);
        } else if (is(key, &.{ "initWith", "matchingFallbacks", "setMatchingFallbacks" })) {
            _ = p.next();
            _ = p.matchKind(.eq);
            // initWith(getByName("release")), initWith buildTypes.release, matchingFallbacks += listOf("release")
            var last: ?[]const u8 = null;
            for (takeStatement(p)) |t| {
                if (t.kind != .string and t.kind != .ident) continue;
                if (is(t.text, &.{ "getByName", "buildTypes", "named", "listOf" })) continue;
                if (last == null) last = t.text;
            }
            if (last) |v| {
                if (std.mem.eql(u8, key, "initWith")) o.init_with = try p.alloc.dupe(u8, v) else o.matching_fallback = try p.alloc.dupe(u8, v);
            }
        } else if (is(key, &.{ "isDebuggable", "debuggable", "isMinifyEnabled", "minifyEnabled", "isShrinkResources", "shrinkResources" })) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| {
                if (boolValue(p, v)) |b| {
                    if (std.mem.indexOf(u8, key, "ebuggable") != null) {
                        o.debuggable = b;
                    } else if (std.mem.indexOf(u8, key, "inify") != null) {
                        o.minify = b;
                    } else o.shrink_resources = b;
                }
            }
        } else if (std.mem.eql(u8, key, "dimension")) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.dimension = v;
        } else if (std.mem.eql(u8, key, "applicationId")) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.application_id = v;
        } else if (std.mem.eql(u8, key, "applicationIdSuffix")) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.application_id_suffix = v;
        } else if (std.mem.eql(u8, key, "versionName")) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.version_name = v;
        } else if (std.mem.eql(u8, key, "versionNameSuffix")) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.version_name_suffix = v;
        } else if (std.mem.eql(u8, key, "versionCode")) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.version_code = std.fmt.parseInt(u32, v, 10) catch null;
        } else if (is(key, &.{ "minSdk", "minSdkVersion" })) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.min_sdk = v;
        } else if (is(key, &.{ "targetSdk", "targetSdkVersion" })) {
            _ = p.next();
            if (try readDottedOrScalarValue(p)) |v| o.target_sdk = v;
        } else if (is(key, &.{ "proguardFile", "proguardFiles", "setProguardFiles" })) {
            _ = p.next();
            for (takeStatement(p)) |t| {
                // getDefaultProguardFile("…android-optimize.txt") ends in .txt: R8's own rules cover it.
                if (t.kind == .string and std.mem.endsWith(u8, t.text, ".pro")) try pro.append(p.alloc, try p.alloc.dupe(u8, t.text));
            }
        } else if (std.mem.eql(u8, key, "manifestPlaceholders")) {
            _ = p.next();
            try parseManifestPlaceholderEntry(p, &placeholders);
        } else if (std.mem.eql(u8, key, "buildConfigField")) {
            _ = p.next();
            try parseBuildConfigField(p, tok, &fields);
        } else if (std.mem.eql(u8, key, "resValue")) {
            _ = p.next();
            try parseResValueEntry(p, &res_vals);
        } else if (is(key, &.{ "consumerProguardFile", "consumerProguardFiles" })) {
            _ = p.next();
            for (takeStatement(p)) |t| {
                if (t.kind == .string) try cpro.append(p.alloc, try p.alloc.dupe(u8, t.text));
            }
        } else if (std.mem.eql(u8, key, "missingDimensionStrategy")) {
            _ = p.next();
            try parseMissingDimension(p, &missing);
        } else if (std.mem.eql(u8, key, "externalNativeBuild")) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    const et = p.peek();
                    if (et.kind == .eof or et.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (et.kind == .ident and std.mem.eql(u8, et.text, "cmake")) {
                        _ = p.next();
                        try parseNativeBuildFlagsBlock(p, &o.cmake_flags, null, true);
                        continue;
                    }
                    if (et.kind == .ident and std.mem.eql(u8, et.text, "ndkBuild")) {
                        _ = p.next();
                        try parseNativeBuildFlagsBlock(p, &o.ndk_build_flags, null, false);
                        continue;
                    }
                    p.skipUnknownStatement();
                }
            }
        } else if (std.mem.eql(u8, key, "firebaseCrashlytics")) {
            _ = p.next();
            try parseCrashlyticsBlock(p, &o.crashlytics_mapping_upload, &o.crashlytics_native_symbols);
        } else {
            var buf: [96]u8 = undefined;
            try ignoredSetting(p, tok, std.fmt.bufPrint(&buf, "{s}.{s}", .{ kind.label(), name }) catch kind.label());
            _ = p.next();
            p.skipUnknownStatement();
        }
    }
    o.proguard_files = pro.items;
    o.consumer_proguard_files = cpro.items;
    o.manifest_placeholders = placeholders.items;
    o.build_config_fields = fields.items;
    o.res_values = res_vals.items;
    o.missing_dimensions = missing.items;
    return o;
}

fn testOverlay(android: model.AndroidConfig, name: []const u8) model.Overlay {
    for (android.build_types) |o| {
        if (std.mem.eql(u8, o.name, name)) return o;
    }
    return .{ .name = "" };
}

test "parseSettings parses multi-module settings.gradle.kts" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const src =
        \\rootProject.name = "eldrag-sample"
        \\pluginManagement {
        \\    repositories {
        \\        gradlePluginPortal()
        \\        mavenCentral()
        \\    }
        \\}
        \\dependencyResolutionManagement {
        \\    repositories {
        \\        mavenCentral()
        \\        maven { url = uri("https://jitpack.io") }
        \\    }
        \\}
        \\include(":core", ":kit")
        \\include(":app")
        \\project(":kit").projectDir = file("modules/kit")
    ;

    const s = try parseSettings(a, src, "settings.gradle.kts", &diags);
    try testing.expectEqualStrings("eldrag-sample", s.root_name);
    try testing.expectEqual(@as(usize, 3), s.subprojects.items.len);
    try testing.expectEqualStrings(":core", s.subprojects.items[0].gradle_path);
    try testing.expectEqualStrings("core", s.subprojects.items[0].rel_dir);
    try testing.expectEqualStrings("modules/kit", s.subprojects.items[1].rel_dir);
    try testing.expectEqual(@as(usize, 2), s.shared_repos.items.len);
    try testing.expectEqualStrings("https://jitpack.io", s.shared_repos.items[1].url);
    try testing.expectEqual(@as(usize, 0), s.compat_issues.items.len);
}

test "parseBuildScript parses Kotlin and Groovy DSL and flags unsupported blocks" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const kts_src =
        \\plugins {
        \\    java
        \\    kotlin("jvm") version "2.1.20"
        \\    application
        \\}
        \\group = "com.example"
        \\version = "1.2.3"
        \\repositories {
        \\    mavenCentral()
        \\    mavenLocal()
        \\}
        \\dependencies {
        \\    implementation(project(":core"))
        \\    api("com.google.code.gson:gson:2.11.0") {
        \\        exclude(group = "org.unwanted", module = "bad")
        \\    }
        \\    testImplementation("junit:junit:4.13.2")
        \\}
        \\java {
        \\    toolchain {
        \\        languageVersion.set(JavaLanguageVersion.of(21))
        \\    }
        \\}
        \\kotlin {
        \\    jvmToolchain(21)
        \\}
        \\application {
        \\    mainClass.set("com.example.MainKt")
        \\}
        \\tasks.test {
        \\    useJUnitPlatform()
        \\}
    ;

    const parsed = try parseBuildScript(a, kts_src, "build.gradle.kts", &diags);
    try testing.expectEqual(@as(usize, 3), parsed.project_patch.plugins.items.len);
    try testing.expectEqualStrings("com.example", parsed.project_patch.group.?);
    try testing.expectEqualStrings("1.2.3", parsed.project_patch.version.?);
    try testing.expectEqual(@as(?u16, 21), parsed.project_patch.java.release);
    try testing.expectEqualStrings("21", parsed.project_patch.kotlin.jvm_target.?);
    try testing.expectEqualStrings("com.example.MainKt", parsed.project_patch.java.main_class.?);
    try testing.expect(parsed.project_patch.use_junit_platform);
    try testing.expectEqual(@as(usize, 3), parsed.project_patch.dependencies.items.len);
    try testing.expectEqual(@as(usize, 1), parsed.project_patch.dependencies.items[1].target.external.exclusions.len);
    try testing.expectEqual(@as(usize, 0), parsed.compat_issues.items.len);

    // Groovy + imperative construct test
    const groovy_src =
        \\plugins {
        \\    id 'java-library'
        \\    id 'com.custom.unknown' version '1.0'
        \\}
        \\repositories {
        \\    mavenCentral()
        \\}
        \\dependencies {
        \\    implementation 'org.slf4j:slf4j-api:2.0.16'
        \\}
        \\customThing { doLast { println "hi" } }
    ;
    const groovy_parsed = try parseBuildScript(a, groovy_src, "build.gradle", &diags);
    try testing.expectEqual(@as(usize, 2), groovy_parsed.project_patch.plugins.items.len);
    try testing.expectEqual(@as(usize, 1), groovy_parsed.project_patch.dependencies.items.len);
    try testing.expect(groovy_parsed.compat_issues.items.len >= 2);
}

test "parseBuildScript extracts buildscript ext and android configuration" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const root_src =
        \\buildscript {
        \\    ext {
        \\        compileSdkVersion = 36
        \\        minSdkVersion = 24
        \\        ndkVersion = "27.1.12297006"
        \\    }
        \\    repositories { google(); mavenCentral() }
        \\}
        \\apply plugin: "com.facebook.react.rootproject"
    ;
    const rp = try parseBuildScript(a, root_src, "build.gradle", &diags);
    try testing.expectEqualStrings("36", rp.ext_vars.get("compileSdkVersion").?);
    try testing.expectEqualStrings("27.1.12297006", rp.ext_vars.get("ndkVersion").?);

    const app_src =
        \\apply plugin: "com.android.application"
        \\apply plugin: "org.jetbrains.kotlin.android"
        \\apply plugin: "com.facebook.react"
        \\react { autolinkLibrariesWithApp() }
        \\android {
        \\    ndkVersion rootProject.ext.ndkVersion
        \\    compileSdk rootProject.ext.compileSdkVersion
        \\    namespace "com.demo.app"
        \\    defaultConfig {
        \\        applicationId "com.demo.app"
        \\        minSdkVersion rootProject.ext.minSdkVersion
        \\    }
        \\}
    ;
    const ap = try parseBuildScript(a, app_src, "app/build.gradle", &diags);
    try testing.expect(ap.project_patch.android.is_react_native);
    try testing.expectEqualStrings("com.demo.app", ap.project_patch.android.namespace.?);
    try testing.expectEqualStrings("rootProject.ext.compileSdkVersion", ap.project_patch.android.compile_sdk.?);
}

test "parseBuildScript extracts Groovy and Kotlin DSL buildTypes.release R8 settings" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const groovy_src =
        \\apply plugin: "com.android.application"
        \\def enableProguardInReleaseBuilds = true
        \\android {
        \\    buildTypes {
        \\        debug { minifyEnabled false }
        \\        release {
        \\            minifyEnabled enableProguardInReleaseBuilds
        \\            shrinkResources true
        \\            proguardFiles getDefaultProguardFile('proguard-android-optimize.txt'), 'proguard-rules.pro'
        \\        }
        \\    }
        \\}
    ;
    const gr = try parseBuildScript(a, groovy_src, "app/build.gradle", &diags);
    const gr_rel = testOverlay(gr.project_patch.android, "release");
    try testing.expectEqual(@as(?bool, true), gr_rel.minify);
    try testing.expectEqual(@as(?bool, true), gr_rel.shrink_resources);
    try testing.expectEqual(@as(usize, 1), gr_rel.proguard_files.len);
    try testing.expectEqualStrings("proguard-rules.pro", gr_rel.proguard_files[0]);

    const kts_src =
        \\plugins { id("com.android.application") }
        \\android {
        \\    buildTypes {
        \\        getByName("release") {
        \\            isMinifyEnabled = true
        \\            isShrinkResources = true
        \\            setProguardFiles(listOf(getDefaultProguardFile("proguard-android.txt"), "custom.pro"))
        \\        }
        \\    }
        \\}
    ;
    const kt = try parseBuildScript(a, kts_src, "app/build.gradle.kts", &diags);
    const kt_rel = testOverlay(kt.project_patch.android, "release");
    try testing.expectEqual(@as(?bool, true), kt_rel.minify);
    try testing.expectEqual(@as(?bool, true), kt_rel.shrink_resources);
    try testing.expectEqual(@as(usize, 1), kt_rel.proguard_files.len);
    try testing.expectEqualStrings("custom.pro", kt_rel.proguard_files[0]);
}

test "parseBuildScriptWithCatalog resolves Compose, KSP, CMake, abiFilters, and manifestPlaceholders" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const toml =
        \\[versions]
        \\kotlin = "2.4.20"
        \\ksp = "2.3.12"
        \\composeBom = "2026.09.00"
        \\room = "2.8.5"
        \\
        \\[libraries]
        \\androidx-compose-bom = { group = "androidx.compose", name = "compose-bom", version.ref = "composeBom" }
        \\androidx-compose-ui = { group = "androidx.compose.ui", name = "ui" }
        \\androidx-room-compiler = { group = "androidx.room", name = "room-compiler", version.ref = "room" }
        \\
        \\[plugins]
        \\android-application = { id = "com.android.application", version = "9.4.0" }
        \\kotlin-compose = { id = "org.jetbrains.kotlin.plugin.compose", version.ref = "kotlin" }
        \\ksp = { id = "com.google.devtools.ksp", version.ref = "ksp" }
    ;
    const cat = try version_catalog.parse(a, toml);

    const kts =
        \\plugins {
        \\    alias(libs.plugins.android.application)
        \\    alias(libs.plugins.kotlin.compose)
        \\    alias(libs.plugins.ksp)
        \\}
        \\android {
        \\    namespace = "com.ex.app"
        \\    compileSdk = 37
        \\    defaultConfig {
        \\        applicationId = "com.ex.app"
        \\        minSdk = 29
        \\        manifestPlaceholders["appLabel"] = "App"
        \\        ndk { abiFilters += "arm64-v8a" }
        \\        buildConfigField("String", "LITERAL_KEY", "\"abc\"")
        \\    }
        \\    externalNativeBuild {
        \\        cmake { path = file("src/main/cpp/CMakeLists.txt") }
        \\    }
        \\    buildTypes {
        \\        debug {
        \\            applicationIdSuffix = ".debug"
        \\            manifestPlaceholders["appLabel"] = "App Debug"
        \\        }
        \\        release {
        \\            isMinifyEnabled = true
        \\            isShrinkResources = true
        \\        }
        \\    }
        \\    buildFeatures {
        \\        compose = true
        \\        buildConfig = true
        \\        prefab = true
        \\    }
        \\    kotlin {
        \\        compilerOptions { jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17) }
        \\    }
        \\}
        \\ksp {
        \\    arg("room.generateKotlin", "true")
        \\}
        \\dependencies {
        \\    implementation(platform(libs.androidx.compose.bom))
        \\    implementation(libs.androidx.compose.ui)
        \\    ksp(libs.androidx.room.compiler)
        \\}
    ;
    const parsed = try parseBuildScriptWithCatalog(a, kts, "app/build.gradle.kts", &cat, &diags);
    const patch = parsed.project_patch;
    try testing.expectEqualStrings("2.4.20", patch.kotlin.version.?);
    try testing.expectEqualStrings("2.3.12", patch.android.ksp_version.?);
    try testing.expect(patch.android.compose_enabled);
    try testing.expect(patch.android.build_config_enabled);
    try testing.expect(patch.android.prefab_enabled);
    try testing.expectEqualStrings("src/main/cpp/CMakeLists.txt", patch.android.cmake_path.?);
    try testing.expectEqualStrings("arm64-v8a", patch.android.abi_filters[0]);
    try testing.expectEqualStrings(".debug", testOverlay(patch.android, "debug").application_id_suffix.?);
    try testing.expectEqualStrings("App", patch.android.manifest_placeholders[0].val);
    try testing.expectEqualStrings("App Debug", testOverlay(patch.android, "debug").manifest_placeholders[0].val);
    try testing.expectEqualStrings("LITERAL_KEY", patch.android.build_config_fields[0].name);
    try testing.expectEqualStrings("room.generateKotlin", patch.android.ksp_args[0].key);
    try testing.expectEqual(@as(usize, 3), patch.dependencies.items.len);
    try testing.expect(patch.dependencies.items[0].target.external.is_platform);
    try testing.expectEqual(model.DepScope.ksp, patch.dependencies.items[2].scope);
}

test "settings the native build ignores are recorded, supported ones are not" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const cat = try version_catalog.parse(arena.allocator(), "[versions]\n");
    const kts =
        \\android {
        \\    namespace = "com.ex"
        \\    defaultConfig { buildConfigField("String", "K", "\\"${key}\\""); renderscriptTargetApi = 21; resValue("string", "a", "b") }
        \\    flavorDimensions += "tier"
        \\    productFlavors { create("free") { dimension = "tier" } }
        \\    signingConfigs { create("release") { storeFile = file("k.jks") } }
        \\    buildFeatures { compose = true; viewBinding = true; aidl = false }
        \\    buildTypes { release { isMinifyEnabled = true; signingConfig = signingConfigs.getByName("release") }; create("beta") { versionNameSuffix = "b" } }
        \\    lint { abortOnError = false }
        \\}
    ;
    const parsed = try parseBuildScriptWithCatalog(arena.allocator(), kts, "app/build.gradle.kts", &cat, &diags);
    var seen: std.ArrayList(u8) = .empty;
    for (parsed.compat_issues.items) |ci| try seen.print(arena.allocator(), "{s}@{d};", .{ ci.code, ci.line });
    try testing.expectEqualStrings("IGNORED_BUILD_CONFIG@3;IGNORED_SETTING@3;COMPAT_ANDROID@1;", seen.items);
    try testing.expectEqual(@as(usize, 1), parsed.project_patch.android.res_values.len);
}

test "settings outside android and inside compileOptions and lint are recorded" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const cat = try version_catalog.parse(arena.allocator(), "[versions]\n");
    const kts =
        \\android {
        \\    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; isCoreLibraryDesugaringEnabled = true; unknownFlag = true }
        \\    lint { abortOnError = false; warningsAsErrors = true; disable += "NewApi"; checkOnly += "X" }
        \\}
        \\spotless { ratchetFrom = "main" }
    ;
    const parsed = try parseBuildScriptWithCatalog(arena.allocator(), kts, "app/build.gradle.kts", &cat, &diags);
    var seen: std.ArrayList(u8) = .empty;
    for (parsed.compat_issues.items) |ci| try seen.print(arena.allocator(), "{s}@{d};", .{ ci.code, ci.line });
    try testing.expectEqualStrings("IGNORED_SETTING@2;COMPAT_ANDROID@1;COMPAT_DSL@5;", seen.items);
    const android = parsed.project_patch.android;
    try testing.expect(android.core_library_desugaring_enabled);
    try testing.expect(!android.lint_abort_on_error and android.lint_warnings_as_errors);
    try testing.expectEqualStrings("NewApi", android.lint_disable[0]);
    try testing.expectEqualStrings("X", android.lint_check_only[0]);
}

test "repository credentials are read in their usual forms" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const cat = try version_catalog.parse(a, "[versions]\n");
    const kts =
        \\repositories {
        \\    maven {
        \\        url = uri("https://a.example/maven")
        \\        credentials {
        \\            username = findProperty("user") as String? ?: System.getenv("USER_A")
        \\            password = providers.environmentVariable("TOKEN").get()
        \\        }
        \\    }
        \\    maven { name = "corp"; url = uri("https://b.example"); credentials(PasswordCredentials::class) }
        \\    maven {
        \\        url = uri("https://c.example")
        \\        credentials(HttpHeaderCredentials::class) { name = "Private-Token"; value = System.getenv("GL") }
        \\        authentication { create<HttpHeaderAuthentication>("header") }
        \\    }
        \\}
    ;
    const repos = (try parseBuildScriptWithCatalog(a, kts, "build.gradle.kts", &cat, &diags)).project_patch.repositories.items;
    try testing.expectEqual(@as(usize, 3), repos.len);
    const first = repos[0].credentials.?;
    try testing.expectEqualStrings("user", first.username.?.key);
    try testing.expectEqualStrings("USER_A", first.username.?.fallback.?.key);
    try testing.expect(first.password.?.from == .env);
    try testing.expectEqualStrings("corpPassword", repos[1].credentials.?.password.?.key);
    try testing.expectEqualStrings("Private-Token", repos[2].credentials.?.header_name.?);
    try testing.expectEqualStrings("GL", repos[2].credentials.?.header_value.?.key);
}

test "signingConfigs are read in the Kotlin and Groovy forms apps use" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const cat = try version_catalog.parse(a, "[versions]\n");

    const kts =
        \\android {
        \\    val other = rootProject.file("other.properties")
        \\    val keystore = rootProject.file("keystore.properties").takeIf { it.exists() }?.let { f -> Properties().apply { f.inputStream().use(::load) } }
        \\    signingConfigs {
        \\        if (keystore != null) create("release") {
        \\            storeFile = file(keystore.getProperty("storeFile"))
        \\            storePassword = keystore["storePassword"] as String
        \\            keyAlias = System.getenv("ALIAS")
        \\            keyPassword = "k"
        \\        }
        \\    }
        \\    buildTypes { release { signingConfig = signingConfigs.findByName("release") } }
        \\}
    ;
    const k = (try parseBuildScriptWithCatalog(a, kts, "app/build.gradle.kts", &cat, &diags)).project_patch.android;
    try testing.expectEqualStrings("release", testOverlay(k, "release").signing.?);
    const c = k.signing_configs[0];
    try testing.expectEqualStrings("keystore.properties", c.store_file.?.file);
    try testing.expect(c.store_file.?.file_from_root and !c.store_from_root);
    try testing.expectEqualStrings("storePassword", c.store_password.?.key);
    try testing.expect(c.key_alias.?.from == .env and c.key_password.?.from == .literal);

    const groovy =
        \\def propsFile = rootProject.file("keystore.properties")
        \\def props = new Properties()
        \\props.load(new FileInputStream(propsFile))
        \\android {
        \\    signingConfigs {
        \\        debug {
        \\            storeFile file('debug.keystore')
        \\            storePassword 'android'
        \\        }
        \\        release {
        \\            if (project.hasProperty('UP_FILE')) {
        \\                storeFile rootProject.file(UP_FILE)
        \\                storePassword UP_PASS
        \\            }
        \\            keyAlias props['keyAlias']
        \\        }
        \\    }
        \\    buildTypes {
        \\        debug { signingConfig signingConfigs.debug }
        \\        release { signingConfig signingConfigs.release }
        \\    }
        \\}
    ;
    const gr = (try parseBuildScriptWithCatalog(a, groovy, "app/build.gradle", &cat, &diags)).project_patch.android;
    try testing.expectEqualStrings("debug", testOverlay(gr, "debug").signing.?);
    try testing.expectEqualStrings("release", testOverlay(gr, "release").signing.?);
    try testing.expectEqual(@as(usize, 2), gr.signing_configs.len);
    try testing.expectEqualStrings("debug.keystore", gr.signing_configs[0].store_file.?.key);
    const r = gr.signing_configs[1];
    try testing.expect(r.store_from_root and r.store_file.?.from == .gradle_property);
    try testing.expectEqualStrings("UP_PASS", r.store_password.?.key);
    try testing.expectEqualStrings("keystore.properties", r.key_alias.?.file);
}

test "publishing is read in Kotlin and Groovy forms" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const cat = try version_catalog.parse(a, "[versions]\n");
    const groovy =
        \\plugins { id 'maven-publish' }
        \\java { withSourcesJar() }
        \\publishing {
        \\    publications {
        \\        mavenJava(MavenPublication) {
        \\            artifactId 'core'
        \\            groupId = project.group
        \\            from components.java
        \\            pom { name = 'Core'; scm { url = 'https://x.example' } }
        \\        }
        \\    }
        \\    repositories {
        \\        mavenLocal()
        \\        maven { url "$buildDir/repo" }
        \\        maven { url = layout.buildDirectory.dir("other") }
        \\        maven { url = version.endsWith('SNAPSHOT') ? snapshots : releases }
        \\    }
        \\}
    ;
    const patch = (try parseBuildScriptWithCatalog(a, groovy, "build.gradle", &cat, &diags)).project_patch;
    try testing.expectEqualStrings("core", patch.publish.artifact.?);
    try testing.expect(patch.publish.group == null);
    try testing.expect(patch.java.sources_jar);
    try testing.expectEqualStrings("<name>Core</name><scm><url>https://x.example</url></scm>", patch.publish.pom);
    const repos = patch.publish.repositories.items;
    try testing.expectEqual(@as(usize, 4), repos.len);
    try testing.expectEqualStrings("$buildDir/repo", repos[1].url);
    try testing.expectEqualStrings("$buildDir/other", repos[2].url);
    // A computed url is kept as unreadable, so publishing fails instead of skipping it.
    try testing.expectEqualStrings("", repos[3].url);
}

test "settings buildCache gives the remote cache, not a bridge fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diags = diagnostics.DiagnosticBag.init(std.testing.allocator);
    defer diags.deinit();
    const out = try parseSettings(arena.allocator(),
        \\buildCache {
        \\    local { isEnabled = true }
        \\    remote<HttpBuildCache> {
        \\        url = uri("https://cache.example.com/cache/")
        \\        isPush = System.getenv("CI") != null
        \\        credentials { username = System.getenv("U") }
        \\    }
        \\}
        \\include(":app")
    , "settings.gradle.kts", &diags);
    try std.testing.expectEqualStrings("https://cache.example.com/cache", out.remote_cache.?.url);
    try std.testing.expectEqualStrings("CI", out.remote_cache.?.push_env.?);
    try std.testing.expect(!out.remote_cache.?.push and out.remote_cache.?.credentials != null);
    try std.testing.expectEqual(0, out.compat_issues.items.len);
    try std.testing.expectEqual(1, out.subprojects.items.len);

    const groovy = try parseSettings(arena.allocator(), "buildCache {\n remote(HttpBuildCache) {\n url = 'http://h/c'\n push = true\n }\n}\n", "settings.gradle", &diags);
    try std.testing.expect(groovy.remote_cache.?.push);
}

test "dependencies under if/else carry their condition, and unreadable conditions are reported" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const parsed = try parseBuildScript(arena.allocator(),
        \\dependencies {
        \\    implementation "g:always:1"
        \\    if (hermesEnabled.toBoolean()) {
        \\        implementation "g:hermes:1"
        \\    } else if (project.hasProperty("jsc") && System.getenv("CI") != null) {
        \\        implementation "g:jsc:1"
        \\    } else {
        \\        implementation "g:other:1"
        \\    }
        \\    if (someFunction(foo)) {
        \\        implementation "g:skipped:1"
        \\    }
        \\}
    , "build.gradle", &diags);
    const deps = parsed.project_patch.dependencies.items;
    try testing.expectEqual(@as(usize, 4), deps.len);
    try testing.expect(deps[0].condition == null);
    try testing.expectEqualStrings("hermes", deps[1].target.external.artifact);
    try testing.expect(deps[1].condition.?.* == .to_bool);
    try testing.expectEqualStrings("jsc", deps[2].target.external.artifact);
    try testing.expect(deps[2].condition.?.* == .both);
    try testing.expectEqualStrings("other", deps[3].target.external.artifact);
    try testing.expect(deps[3].condition.?.* == .both);
    var skipped: usize = 0;
    for (parsed.compat_issues.items) |ci| {
        if (std.mem.eql(u8, ci.code, "COMPAT_DEP_COND")) skipped += 1;
    }
    try testing.expectEqual(@as(usize, 1), skipped);
}

test "splits.abi, packaging and rootProject repositories are read, not ignored" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const parsed = try parseBuildScript(arena.allocator(),
        \\android {
        \\    splits {
        \\        abi {
        \\            enable true
        \\            reset()
        \\            include "x86", "arm64-v8a"
        \\            universalApk true
        \\        }
        \\    }
        \\    packaging {
        \\        jniLibs.pickFirsts += ['**/libc++_shared.so']
        \\        jniLibs { excludes += ["**/libjsc.so"] }
        \\        resources { excludes += ['/META-INF/{AL2.0,LGPL2.1}'] }
        \\    }
        \\    packagingOptions { exclude 'META-INF/LICENSE' }
        \\}
        \\rootProject.allprojects {
        \\    repositories { google(); mavenCentral() }
        \\}
    , "build.gradle", &diags);
    const sp = parsed.project_patch.android.abi_splits.?;
    try testing.expectEqual(@as(usize, 2), sp.abis.len);
    try testing.expectEqualStrings("arm64-v8a", sp.abis[1]);
    try testing.expect(sp.universal);
    const ex = parsed.project_patch.android.packaging_excludes;
    try testing.expectEqual(@as(usize, 3), ex.len);
    try testing.expectEqualStrings("**/libjsc.so", ex[0]);
    try testing.expectEqualStrings("META-INF/LICENSE", ex[2]);
    try testing.expectEqual(@as(usize, 2), parsed.project_patch.repositories.items.len);
    try testing.expectEqual(@as(usize, 0), parsed.compat_issues.items.len - androidNotices(parsed));
}

fn androidNotices(parsed: ParsedBuildScript) usize {
    var n: usize = 0;
    for (parsed.compat_issues.items) |ci| {
        if (std.mem.eql(u8, ci.code, "COMPAT_ANDROID")) n += 1;
    }
    return n;
}

test "firebaseCrashlytics switches are read for build types and defaultConfig" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const parsed = try parseBuildScript(arena.allocator(),
        \\android {
        \\    defaultConfig { firebaseCrashlytics { mappingFileUploadEnabled = false } }
        \\    buildTypes {
        \\        release {
        \\            firebaseCrashlytics {
        \\                nativeSymbolUploadEnabled true
        \\                unstrippedNativeLibsDir file("x")
        \\            }
        \\        }
        \\    }
        \\}
    , "build.gradle", &diags);
    const android = parsed.project_patch.android;
    try testing.expectEqual(@as(?bool, false), android.crashlytics_mapping_upload);
    try testing.expectEqual(@as(?bool, true), android.build_types[0].crashlytics_native_symbols);
    var ignored: usize = 0;
    for (parsed.compat_issues.items) |ci| {
        if (std.mem.eql(u8, ci.code, "IGNORED_SETTING")) ignored += 1;
    }
    try testing.expectEqual(@as(usize, 1), ignored);
}

test "Phase 1 DSL: interpolation, ext/def/val/extra, apply from, includeBuild, tasks.register, enforcedPlatform, strictly/reject, toolchain" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const settings = try parseSettings(a,
        \\rootProject.name = "comp-demo"
        \\include(":app")
        \\includeBuild("shared-lib")
        \\includeBuild("build-logic") {
        \\    dependencySubstitution {}
        \\}
    , "settings.gradle.kts", &diags);
    try testing.expectEqual(@as(usize, 2), settings.included_builds.items.len);
    try testing.expectEqualStrings("shared-lib", settings.included_builds.items[0]);
    try testing.expectEqualStrings("build-logic", settings.included_builds.items[1]);

    var known = std.StringHashMap([]const u8).init(a);
    try known.put("cliVer", "2.11.0");
    try known.put("apiHost", "https://example.test");

    const kts = try parseBuildScriptWithContext(a,
        \\plugins { java }
        \\val guavaVer = "33.0.0-jre"
        \\ext.extraVer = "1.2.3"
        \\extra["tagVer"] = "4.5.6"
        \\apply(from = "$rootDir/gradle/common.gradle.kts")
        \\java {
        \\    toolchain {
        \\        languageVersion.set(JavaLanguageVersion.of(21))
        \\    }
        \\}
        \\dependencies {
        \\    implementation("com.google.code.gson:gson:$cliVer")
        \\    implementation("com.google.guava:guava:${guavaVer}")
        \\    implementation("org.example:extra:$extraVer")
        \\    implementation("org.example:tag:$tagVer")
        \\    implementation(enforcedPlatform("org.example:bom:1.0.0"))
        \\    implementation("org.example:pinned") {
        \\        version {
        \\            strictly("2.0.0")
        \\            reject("2.0.1", "2.0.2")
        \\        }
        \\    }
        \\}
        \\tasks.register<Exec>("genCode") {
        \\    dependsOn("classes")
        \\    workingDir("sub")
        \\    commandLine("echo", "$extraVer")
        \\}
        \\tasks.register("copyAssets", Copy::class) {
        \\    from("src/assets")
        \\    into("build/assets")
        \\}
        \\android {
        \\    defaultConfig {
        \\        buildConfigField("String", "API_HOST", "\"$apiHost\"")
        \\    }
        \\}
    , "app/build.gradle.kts", null, &known, &diags);

    try testing.expectEqual(@as(usize, 1), kts.applied_scripts.items.len);
    try testing.expectEqualStrings("$rootDir/gradle/common.gradle.kts", kts.applied_scripts.items[0]);
    try testing.expectEqual(@as(?u16, 21), kts.project_patch.java.toolchain_version);
    try testing.expectEqualStrings("33.0.0-jre", kts.ext_vars.get("guavaVer").?);
    try testing.expectEqualStrings("1.2.3", kts.ext_vars.get("extraVer").?);
    try testing.expectEqualStrings("4.5.6", kts.ext_vars.get("tagVer").?);

    const deps = kts.project_patch.dependencies.items;
    try testing.expectEqual(@as(usize, 6), deps.len);
    try testing.expectEqualStrings("2.11.0", deps[0].target.external.version);
    try testing.expectEqualStrings("33.0.0-jre", deps[1].target.external.version);
    try testing.expectEqualStrings("1.2.3", deps[2].target.external.version);
    try testing.expectEqualStrings("4.5.6", deps[3].target.external.version);
    try testing.expect(deps[4].target.external.is_platform);
    try testing.expect(deps[4].target.external.is_enforced_platform);
    try testing.expectEqualStrings("2.0.0", deps[5].target.external.strict_version.?);
    try testing.expectEqualStrings("2.0.0", deps[5].target.external.version);
    try testing.expectEqual(@as(usize, 2), deps[5].target.external.rejected_versions.len);
    try testing.expectEqualStrings("2.0.1", deps[5].target.external.rejected_versions[0]);
    try testing.expectEqualStrings("\"https://example.test\"", kts.project_patch.android.build_config_fields[0].value_expr);

    try testing.expectEqual(@as(usize, 2), kts.project_patch.custom_tasks.items.len);
    const t0 = kts.project_patch.custom_tasks.items[0];
    try testing.expectEqualStrings("genCode", t0.name);
    try testing.expectEqualStrings("echo", t0.argv[0]);
    try testing.expectEqualStrings("1.2.3", t0.argv[1]);
    try testing.expectEqualStrings("sub", t0.working_dir.?);
    try testing.expectEqualStrings("classes", t0.depends_on[0]);
    const t1 = kts.project_patch.custom_tasks.items[1];
    try testing.expectEqualStrings("copyAssets", t1.name);
    try testing.expectEqualStrings("src/assets", t1.copy_from.?);
    try testing.expectEqualStrings("build/assets", t1.copy_into.?);

    var bad_task_issues: usize = 0;
    for (kts.compat_issues.items) |ci| {
        if (std.mem.eql(u8, ci.code, "COMPAT_TASK") or std.mem.eql(u8, ci.code, "COMPAT_APPLY")) bad_task_issues += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad_task_issues);

    // Groovy single-quoted strings remain literal (no interpolation)
    const gr = try parseBuildScriptWithContext(a,
        \\dependencies {
        \\    implementation 'org.example:lit:$cliVer'
        \\    implementation "org.example:exp:$cliVer"
        \\}
    , "build.gradle", null, &known, &diags);
    try testing.expectEqualStrings("$cliVer", gr.project_patch.dependencies.items[0].target.external.version);
    try testing.expectEqualStrings("2.11.0", gr.project_patch.dependencies.items[1].target.external.version);
}

test "Wave 1 AGP DSL: desugaring, resValue, sourceSets, androidResources, vectorDrawables, density splits, packaging, signing v1-v4, bundle, flatDir, fileTree, files, variant scopes" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const src =
        \\plugins {
        \\    id("com.android.application")
        \\}
        \\repositories {
        \\    flatDir { dirs("libs", "aars") }
        \\}
        \\android {
        \\    compileOptions {
        \\        sourceCompatibility = JavaVersion.VERSION_17
        \\        isCoreLibraryDesugaringEnabled = true
        \\    }
        \\    defaultConfig {
        \\        resValue("string", "app_label", "EldragApp")
        \\        consumerProguardFiles("consumer-rules.pro", "extra.pro")
        \\        resourceConfigurations += listOf("en", "hi")
        \\        vectorDrawables {
        \\            useSupportLibrary = true
        \\            generatedDensities("hdpi", "xhdpi")
        \\        }
        \\    }
        \\    sourceSets {
        \\        named("main") {
        \\            java.srcDirs("src/extra/java")
        \\            res.srcDirs += "src/extra/res"
        \\            manifest.srcFile("src/extra/AndroidManifest.xml")
        \\        }
        \\    }
        \\    androidResources {
        \\        noCompress += listOf("tflite", "onnx")
        \\        additionalParameters += "--warn-manifest-validation"
        \\        cruncherEnabled = false
        \\        generateLocaleConfig = true
        \\    }
        \\    splits {
        \\        density {
        \\            enable = true
        \\            reset()
        \\            include("xhdpi", "xxhdpi")
        \\            universalApk = true
        \\        }
        \\    }
        \\    packaging {
        \\        resources {
        \\            merges += "META-INF/INDEX.LIST"
        \\            pickFirsts += "META-INF/custom.txt"
        \\        }
        \\        jniLibs {
        \\            doNotStrip += "**/libkeep.so"
        \\            useLegacyPackaging = true
        \\        }
        \\        dex {
        \\            useLegacyPackaging = false
        \\        }
        \\    }
        \\    signingConfigs {
        \\        create("release") {
        \\            storeFile = file("rel.jks")
        \\            enableV1Signing = false
        \\            enableV2Signing = true
        \\            enableV3Signing = true
        \\            enableV4Signing = false
        \\        }
        \\    }
        \\    bundle {
        \\        language { enableSplit = false }
        \\        density { enableSplit = true }
        \\        abi { enableSplit = true }
        \\        storeArchive { enable = true }
        \\    }
        \\}
        \\dependencies {
        \\    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.2")
        \\    implementation(fileTree(mapOf("dir" to "libs", "include" to listOf("*.jar", "*.aar"), "exclude" to listOf("ignore.jar"))))
        \\    implementation(files("vendor/a.jar", "vendor/b.aar"))
        \\    freeDebugKsp("com.google.dagger:hilt-compiler:2.52")
        \\}
    ;
    const parsed = try parseBuildScript(a, src, "app/build.gradle.kts", &diags);
    const ad = parsed.project_patch.android;
    try testing.expect(ad.core_library_desugaring_enabled);
    try testing.expectEqual(@as(usize, 1), ad.res_values.len);
    try testing.expectEqualStrings("app_label", ad.res_values[0].name);
    try testing.expectEqual(@as(usize, 2), ad.consumer_proguard_files.len);
    try testing.expectEqual(@as(usize, 2), ad.android_resources.locale_filters.len);
    try testing.expect(ad.vector_drawables.use_support_library);
    try testing.expectEqual(@as(usize, 2), ad.vector_drawables.generated_densities.len);
    try testing.expectEqual(@as(usize, 1), ad.source_sets.len);
    try testing.expectEqualStrings("src/extra/java", ad.source_sets[0].java_dirs[0]);
    try testing.expectEqualStrings("src/extra/res", ad.source_sets[0].res_dirs[0]);
    try testing.expectEqualStrings("src/extra/AndroidManifest.xml", ad.source_sets[0].manifest_file.?);
    try testing.expectEqual(@as(usize, 2), ad.android_resources.no_compress.len);
    try testing.expectEqual(@as(usize, 1), ad.android_resources.additional_parameters.len);
    try testing.expectEqual(false, ad.android_resources.cruncher_enabled.?);
    try testing.expect(ad.android_resources.generate_locale_config);
    try testing.expect(ad.density_splits != null);
    try testing.expect(ad.density_splits.?.universal);
    try testing.expectEqual(@as(usize, 2), ad.density_splits.?.densities.len);
    try testing.expectEqualStrings("META-INF/INDEX.LIST", ad.packaging.merges[0]);
    try testing.expectEqualStrings("META-INF/custom.txt", ad.packaging.pick_firsts[0]);
    try testing.expectEqualStrings("**/libkeep.so", ad.packaging.do_not_strip[0]);
    try testing.expectEqual(true, ad.packaging.jni_use_legacy_packaging.?);
    try testing.expectEqual(false, ad.packaging.dex_use_legacy_packaging.?);
    try testing.expectEqual(false, ad.signing_configs[0].enable_v1.?);
    try testing.expectEqual(true, ad.signing_configs[0].enable_v2.?);
    try testing.expectEqual(true, ad.signing_configs[0].enable_v3.?);
    try testing.expectEqual(false, ad.signing_configs[0].enable_v4.?);
    try testing.expectEqual(false, ad.bundle.language_split.?);
    try testing.expectEqual(true, ad.bundle.density_split.?);
    try testing.expectEqual(true, ad.bundle.abi_split.?);
    try testing.expectEqual(true, ad.bundle.store_archive.?);
    try testing.expectEqual(@as(usize, 2), parsed.project_patch.repositories.items.len);
    try testing.expectEqual(model.RepoKind.flat_dir, parsed.project_patch.repositories.items[0].kind);
    const deps = parsed.project_patch.dependencies.items;
    try testing.expectEqual(@as(usize, 5), deps.len);
    try testing.expectEqual(model.DepScope.core_library_desugaring, deps[0].scope);
    try testing.expect(deps[1].target == .local_file_tree);
    try testing.expectEqualStrings("libs", deps[1].target.local_file_tree.dir);
    try testing.expectEqual(@as(usize, 2), deps[1].target.local_file_tree.includes.len);
    try testing.expectEqualStrings("ignore.jar", deps[1].target.local_file_tree.excludes[0]);
    try testing.expect(deps[2].target == .local_file);
    try testing.expectEqualStrings("vendor/a.jar", deps[2].target.local_file);
    try testing.expectEqualStrings("vendor/b.aar", deps[3].target.local_file);
    try testing.expectEqual(model.DepScope.ksp, deps[4].scope);
    try testing.expectEqualStrings("freeDebug", deps[4].variant.?);
}

test "Wave 2 DSL: android.publishing, dynamicFeatures, assetPacks, assetPack, targetProjectPath, testFixtures" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();
    const src =
        \\plugins { id("com.android.library") }
        \\android {
        \\    dynamicFeatures += setOf(":feat_maps")
        \\    assetPacks += setOf(":pack_audio")
        \\    targetProjectPath = ":app"
        \\    testFixtures { enable = true }
        \\    publishing {
        \\        singleVariant("release") {
        \\            withSourcesJar()
        \\            withJavadocJar()
        \\        }
        \\    }
        \\}
        \\assetPack {
        \\    packName = "pack_audio"
        \\    dynamicDelivery { deliveryType = "on-demand" }
        \\}
        \\dependencies {
        \\    testImplementation(testFixtures(project(":lib")))
        \\}
    ;
    const parsed = try parseBuildScript(a, src, "lib/build.gradle.kts", &diags);
    const ad = parsed.project_patch.android;
    try testing.expectEqualStrings(":feat_maps", ad.dynamic_features[0]);
    try testing.expectEqualStrings(":pack_audio", ad.asset_packs[0]);
    try testing.expectEqualStrings(":app", ad.target_project_path.?);
    try testing.expect(ad.test_fixtures_enabled);
    try testing.expectEqualStrings("release", ad.publishing.single_variant.?);
    try testing.expect(ad.publishing.with_sources_jar and ad.publishing.with_javadoc_jar);
    try testing.expectEqualStrings("pack_audio", ad.asset_pack_name.?);
    try testing.expectEqualStrings("on-demand", ad.asset_pack_delivery);
    try testing.expectEqual(@as(usize, 1), parsed.project_patch.dependencies.items.len);
    try testing.expect(parsed.project_patch.dependencies.items[0].is_test_fixtures);
    try testing.expectEqualStrings(":lib", parsed.project_patch.dependencies.items[0].target.project);
}

test "parseBuildScript handles Wave 3 NDK, prefabPublishing, Kotlin/Compose, JavaCompile, KMP, secrets, protobuf, and react DSL" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const src =
        \\plugins {
        \\    id("com.android.library")
        \\    id("org.jetbrains.kotlin.multiplatform")
        \\}
        \\android {
        \\    buildFeatures { prefabPublishing = true }
        \\    prefab {
        \\        core {
        \\            headers = "src/main/cpp/include"
        \\            libraryName = "libcore"
        \\        }
        \\    }
        \\    externalNativeBuild {
        \\        cmake {
        \\            path = file("src/main/cpp/CMakeLists.txt")
        \\            version = "3.22.1"
        \\            cFlags += "-O2"
        \\            cppFlags += "-std=c++20"
        \\            targets += "core"
        \\            arguments += "-DANDROID_STL=c++_shared"
        \\        }
        \\        ndkBuild {
        \\            path = file("src/main/jni/Android.mk")
        \\        }
        \\    }
        \\}
        \\kotlin {
        \\    explicitApi()
        \\    jvm()
        \\    androidTarget()
        \\    sourceSets {
        \\        commonMain {
        \\            dependencies {
        \\                implementation("org.example:common:1.0.0")
        \\            }
        \\        }
        \\        commonTest {
        \\            dependencies {
        \\                implementation("org.example:test-kit:1.0.0")
        \\            }
        \\        }
        \\    }
        \\    compilerOptions {
        \\        languageVersion.set(KotlinVersion.KOTLIN_2_0)
        \\        apiVersion.set(KotlinVersion.KOTLIN_1_9)
        \\        allWarningsAsErrors.set(true)
        \\        freeCompilerArgs.add("-Xcontext-receivers")
        \\        optIn.add("kotlin.RequiresOptIn")
        \\    }
        \\}
        \\composeCompiler {
        \\    stabilityConfigurationFile = "compose_compiler_config.conf"
        \\    metricsDestination = "build/compose_metrics"
        \\    reportsDestination = "build/compose_reports"
        \\}
        \\tasks.withType<JavaCompile> {
        \\    options.compilerArgs += listOf("-Xlint:deprecation")
        \\}
        \\secrets {
        \\    propertiesFileName = "secrets.properties"
        \\    defaultPropertiesFileName = "secrets.defaults.properties"
        \\    ignoreList.add("sdk.*")
        \\}
        \\protobuf {
        \\    protoc { artifact = "com.google.protobuf:protoc:3.25.3" }
        \\    generateProtoTasks {
        \\        all().forEach {
        \\            builtins {
        \\                java { option("lite") }
        \\                kotlin { option("lite") }
        \\            }
        \\        }
        \\    }
        \\}
        \\react {
        \\    entryFile = "index.custom.js"
        \\    bundleAssetName = "custom.bundle"
        \\    hermesEnabled = false
        \\    extraPackagerArgs = listOf("--max-workers", "2")
        \\    hermesFlags = listOf("-O")
        \\}
    ;
    const parsed = try parseBuildScript(a, src, "lib/build.gradle.kts", &diags);
    const ad = parsed.project_patch.android;
    const kt = parsed.project_patch.kotlin;
    try testing.expect(ad.prefab_publishing_enabled);
    try testing.expectEqual(@as(usize, 1), ad.prefab_modules.len);
    try testing.expectEqualStrings("core", ad.prefab_modules[0].name);
    try testing.expectEqualStrings("libcore", ad.prefab_modules[0].library_name.?);
    try testing.expectEqualStrings("3.22.1", ad.cmake_version.?);
    try testing.expectEqualStrings("-O2", ad.cmake_flags.c_flags[0]);
    try testing.expectEqualStrings("-std=c++20", ad.cmake_flags.cpp_flags[0]);
    try testing.expectEqualStrings("core", ad.cmake_flags.targets[0]);
    try testing.expectEqualStrings("-DANDROID_STL=c++_shared", ad.cmake_flags.arguments[0]);
    try testing.expectEqualStrings("src/main/jni/Android.mk", ad.ndk_build_path.?);
    try testing.expect(kt.is_multiplatform);
    try testing.expectEqualStrings("strict", kt.explicit_api_mode.?);
    try testing.expectEqualStrings("2.0", kt.language_version.?);
    try testing.expectEqualStrings("1.9", kt.api_version.?);
    try testing.expect(kt.all_warnings_as_errors);
    try testing.expectEqualStrings("-Xcontext-receivers", kt.free_compiler_args[0]);
    try testing.expectEqualStrings("kotlin.RequiresOptIn", kt.opt_in[0]);
    try testing.expectEqualStrings("compose_compiler_config.conf", kt.compose_stability_config_files[0]);
    try testing.expectEqualStrings("build/compose_metrics", kt.compose_metrics_dir.?);
    try testing.expectEqualStrings("build/compose_reports", kt.compose_reports_dir.?);
    try testing.expectEqualStrings("-Xlint:deprecation", parsed.project_patch.java.compiler_args[0]);
    try testing.expectEqualStrings("secrets.properties", ad.secrets_props_file.?);
    try testing.expectEqualStrings("secrets.defaults.properties", ad.secrets_default_file.?);
    try testing.expectEqualStrings("sdk.*", ad.secrets_ignore_list[0]);
    try testing.expectEqualStrings("com.google.protobuf:protoc:3.25.3", ad.protobuf_protoc_artifact.?);
    try testing.expect(ad.protobuf_lite);
    try testing.expect(ad.protobuf_kotlin);
    try testing.expectEqualStrings("index.custom.js", ad.react.entry_file.?);
    try testing.expectEqualStrings("custom.bundle", ad.react.bundle_asset_name.?);
    try testing.expect(!ad.react.hermes_enabled.?);
    try testing.expectEqual(@as(usize, 2), ad.react.extra_packager_args.len);
    try testing.expectEqual(@as(usize, 2), parsed.project_patch.dependencies.items.len);
    try testing.expectEqual(model.DepScope.implementation, parsed.project_patch.dependencies.items[0].scope);
    try testing.expectEqual(model.DepScope.test_implementation, parsed.project_patch.dependencies.items[1].scope);
}

test "parseSettings and parseBuildScript handle Wave 4 versionCatalogs, ivy, content filters, resolutionStrategy, buildTypes.all, and custom task types" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const set_src =
        \\rootProject.name = "w4"
        \\dependencyResolutionManagement {
        \\    versionCatalogs {
        \\        create("testLibs") {
        \\            from(files("gradle/testLibs.versions.toml"))
        \\        }
        \\    }
        \\}
    ;
    const sm = try parseSettings(a, set_src, "settings.gradle.kts", &diags);
    try testing.expectEqual(@as(usize, 1), sm.version_catalogs.items.len);
    try testing.expectEqualStrings("testLibs", sm.version_catalogs.items[0].key);

    const cat_src =
        \\[libraries]
        \\junit = "junit:junit:4.13.2"
        \\ok = "com.squareup.okhttp3:okhttp:4.12.0"
        \\[bundles]
        \\core = ["junit", "ok"]
    ;
    const cat = try version_catalog.parse(a, cat_src);
    var catalogs = std.StringHashMap(*const version_catalog.VersionCatalog).init(a);
    try catalogs.put("testLibs", &cat);

    const bld_src =
        \\repositories {
        \\    mavenCentral {
        \\        content { includeGroup("com.acme") }
        \\        mavenContent { releasesOnly() }
        \\    }
        \\    ivy {
        \\        url = uri("https://ivy.example.com")
        \\        patternLayout { artifact("[organisation]/[module]/[revision]/[artifact].[ext]") }
        \\    }
        \\}
        \\configurations.all {
        \\    resolutionStrategy {
        \\        force("com.acme:core:1.2.3")
        \\        failOnVersionConflict()
        \\        dependencySubstitution {
        \\            substitute(module("com.acme:old")).using(project(":new"))
        \\        }
        \\        eachDependency {
        \\            if (requested.group == "org.old") { useVersion("2.0.0") }
        \\        }
        \\    }
        \\}
        \\android {
        \\    buildTypes {
        \\        all { resValue("string", "env_flag", "1") }
        \\    }
        \\}
        \\dependencies {
        \\    implementation(testLibs.bundles.core)
        \\}
        \\tasks.register<Zip>("pack") {
        \\    from("src")
        \\    into("build/out")
        \\    archiveFileName = "out.zip"
        \\}
        \\tasks.register<Delete>("wipe") {
        \\    delete("build/tmp")
        \\}
        \\tasks.register<WriteProperties>("genProps") {
        \\    property("k", "v")
        \\    outputFile = "build/info.properties"
        \\}
    ;
    const parsed = try parseBuildScriptWithCatalogs(a, bld_src, "build.gradle.kts", null, &catalogs, null, &diags);
    try testing.expectEqual(@as(usize, 2), parsed.project_patch.repositories.items.len);
    try testing.expectEqualStrings("com.acme", parsed.project_patch.repositories.items[0].content.?.include_groups[0]);
    try testing.expect(parsed.project_patch.repositories.items[0].content.?.releases_only);
    try testing.expectEqual(model.RepoKind.ivy, parsed.project_patch.repositories.items[1].kind);
    try testing.expectEqualStrings("com.acme", parsed.project_patch.resolution_strategy.forced_versions[0].group);
    try testing.expect(parsed.project_patch.resolution_strategy.fail_on_version_conflict);
    try testing.expectEqualStrings(":new", parsed.project_patch.resolution_strategy.substitutions[0].to_project.?);
    try testing.expectEqualStrings("2.0.0", parsed.project_patch.resolution_strategy.each_dep_rules[0].use_version.?);
    try testing.expectEqual(@as(usize, 2), parsed.project_patch.dependencies.items.len);
    try testing.expectEqual(@as(usize, 3), parsed.project_patch.custom_tasks.items.len);
    try testing.expectEqual(@as(usize, 1), testOverlay(parsed.project_patch.android, "debug").res_values.len);
    try testing.expectEqual(@as(usize, 1), testOverlay(parsed.project_patch.android, "release").res_values.len);
}

test "AGP 9 subprojects Action, CommonExtension, dotted android props, KotlinCompile optIn, and sqldelight" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var cat = try version_catalog.parse(a,
        \\[versions]
        \\sqldelight = "2.4.1"
        \\[libraries]
        \\android-desugar = "com.android.tools:desugar_jdk_libs:2.1.5"
        \\junit4 = "junit:junit:4.13.2"
        \\[plugins]
        \\sqldelight = { id = "app.cash.sqldelight", version.ref = "sqldelight" }
        \\[bundles]
        \\test = ["junit4"]
    );
    var diags = diagnostics.DiagnosticBag.init(testing.allocator);
    defer diags.deinit();

    const root_src =
        \\plugins {
        \\    alias(libs.plugins.sqldelight) apply false
        \\}
        \\subprojects {
        \\    val setup = Action<Plugin<*>> {
        \\        extensions.configure<CommonExtension> {
        \\            compileSdk { version = release(37) { minorApiLevel = 2 } }
        \\            defaultConfig.minSdk = 26
        \\            compileOptions.sourceCompatibility = JavaVersion.VERSION_17
        \\            compileOptions.isCoreLibraryDesugaringEnabled = true
        \\            testOptions.unitTests.isIncludeAndroidResources = true
        \\        }
        \\        dependencies.add("coreLibraryDesugaring", rootProject.libs.android.desugar)
        \\        dependencies.add("testImplementation", rootProject.libs.bundles.test)
        \\    }
        \\    plugins.withId("com.android.library", setup)
        \\    plugins.withId("com.android.application", setup)
        \\    tasks.withType<KotlinCompile>().configureEach {
        \\        compilerOptions.optIn.addAll(
        \\            "kotlinx.coroutines.ExperimentalCoroutinesApi",
        \\            "kotlinx.serialization.ExperimentalSerializationApi",
        \\        )
        \\    }
        \\    tasks.withType<Test>().configureEach {
        \\        maxHeapSize = "2g"
        \\        systemProperty("roborazzi.test.record", "true")
        \\    }
        \\}
    ;
    const root_parsed = try parseBuildScriptWithCatalogs(a, root_src, "build.gradle.kts", &cat, null, null, &diags);
    try testing.expectEqualStrings("2.4.1", root_parsed.project_patch.android.sqldelight_version.?);
    try testing.expectEqual(@as(usize, 2), root_parsed.subprojects_patch.plugin_patches.items.len);
    const pp0 = root_parsed.subprojects_patch.plugin_patches.items[0];
    try testing.expectEqualStrings("com.android.library", pp0.plugin_id);
    try testing.expectEqualStrings("37.2", pp0.patch.android.compile_sdk.?);
    try testing.expectEqualStrings("26", pp0.patch.android.min_sdk.?);
    try testing.expect(pp0.patch.android.core_library_desugaring_enabled);
    try testing.expect(pp0.patch.android.unit_tests_include_resources);
    try testing.expectEqual(@as(usize, 2), pp0.patch.dependencies.items.len);
    try testing.expectEqual(model.DepScope.core_library_desugaring, pp0.patch.dependencies.items[0].scope);
    try testing.expectEqual(model.DepScope.test_implementation, pp0.patch.dependencies.items[1].scope);
    try testing.expectEqual(@as(usize, 2), root_parsed.subprojects_patch.kotlin.opt_in.len);
    try testing.expectEqualStrings("kotlinx.coroutines.ExperimentalCoroutinesApi", root_parsed.subprojects_patch.kotlin.opt_in[0]);
    try testing.expectEqualStrings("-Xmx2g", root_parsed.subprojects_patch.java.test_jvm_args[0]);
    try testing.expectEqualStrings("roborazzi.test.record", root_parsed.subprojects_patch.java.test_system_properties[0].key);
    try testing.expectEqual(@as(usize, 0), root_parsed.compat_issues.items.len);

    const mod_src =
        \\plugins {
        \\    alias(libs.plugins.sqldelight)
        \\}
        \\android {
        \\    namespace = "app.nano.data"
        \\    buildFeatures.compose = true
        \\    defaultConfig.consumerProguardFiles("consumer-rules.pro")
        \\    packaging.resources.excludes += setOf("META-INF/LICENSE*", "META-INF/NOTICE*")
        \\}
        \\sqldelight {
        \\    databases {
        \\        create("Database") {
        \\            packageName = "app.nano.data.db"
        \\            schemaOutputDirectory = file("src/main/sqldelight/databases")
        \\        }
        \\    }
        \\}
    ;
    const mod_parsed = try parseBuildScriptWithCatalogs(a, mod_src, "data/build.gradle.kts", &cat, null, null, &diags);
    try testing.expect(mod_parsed.project_patch.android.compose_enabled);
    try testing.expectEqualStrings("consumer-rules.pro", mod_parsed.project_patch.android.consumer_proguard_files[0]);
    try testing.expectEqual(@as(usize, 2), mod_parsed.project_patch.android.packaging_excludes.len);
    try testing.expectEqual(@as(usize, 1), mod_parsed.project_patch.android.sqldelight_databases.len);
    try testing.expectEqualStrings("Database", mod_parsed.project_patch.android.sqldelight_databases[0].name);
    try testing.expectEqualStrings("app.nano.data.db", mod_parsed.project_patch.android.sqldelight_databases[0].package_name);
    try testing.expectEqualStrings("src/main/sqldelight/databases", mod_parsed.project_patch.android.sqldelight_databases[0].schema_output_dir.?);
}
