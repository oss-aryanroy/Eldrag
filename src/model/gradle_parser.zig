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
                try tokens.append(alloc, .{ .kind = .string, .text = str_val, .line = start_line, .col = start_col });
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
    diags: *diagnostics.DiagnosticBag,
    compat_issues: *std.ArrayList(model.CompatIssue),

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
        if (t.kind == .string or t.kind == .number) {
            _ = self.next();
            return t.text;
        }
        if (t.kind == .ident) {
            _ = self.next();
            return t.text;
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
                        try parseRepositoriesBlock(&p, &out.shared_repos);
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

        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "includeBuild")) {
            _ = p.next();
            p.skipUnknownStatement();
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
    return parseBuildScriptWithCatalog(alloc, content, file_path, null, diags);
}

pub fn parseBuildScriptWithCatalog(
    alloc: Allocator,
    content: []const u8,
    file_path: []const u8,
    catalog: ?*const version_catalog.VersionCatalog,
    diags: *diagnostics.DiagnosticBag,
) !ParsedBuildScript {
    const tokens = try Lexer.tokenize(alloc, content);
    var result = ParsedBuildScript.init(alloc);
    var p: Parser = .{
        .alloc = alloc,
        .tokens = tokens,
        .file_path = file_path,
        .catalog = catalog,
        .diags = diags,
        .compat_issues = &result.compat_issues,
    };

    try parseBlockBody(&p, &result.project_patch, &result, false);
    return result;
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
            try parsePluginsBlock(p, target);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "apply")) {
            _ = p.next();
            try parseApplyStatement(p, target);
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
            try parseRepositoriesBlock(p, &target.repositories);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "dependencies")) {
            _ = p.next();
            try parseDependenciesBlock(p, target);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "java")) {
            _ = p.next();
            try parseJavaBlock(p, &target.java);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "kotlin")) {
            _ = p.next();
            try parseKotlinBlock(p, &target.kotlin);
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
            if (root_result) |rr| {
                try parseExtBlock(p, &rr.ext_vars);
            } else {
                p.skipBalanced(.lbrace, .rbrace);
            }
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "android")) {
            _ = p.next();
            try parseAndroidBlock(p, &target.android, &target.kotlin);
            try p.recordCompatIssue(tok, "COMPAT_ANDROID", "Android Gradle Plugin configuration block", "Android APK/NDK builds execute via Tier 3 Ephemeral Gradle Bridge");
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "ksp")) {
            _ = p.next();
            try parseKspBlock(p, &target.android);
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
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "react")) {
            _ = p.next();
            target.android.is_react_native = true;
            p.skipBalanced(.lbrace, .rbrace);
            try p.recordCompatIssue(tok, "COMPAT_REACT_NATIVE", "React Native Gradle Plugin configuration block", "React Native autolinking & Hermes bundling execute via Tier 3 Ephemeral Gradle Bridge");
            continue;
        }
        if (tok.kind == .ident and (std.mem.eql(u8, tok.text, "def") or std.mem.eql(u8, tok.text, "val"))) {
            _ = p.next();
            p.skipUnknownStatement();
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
                    if (ver) |v| target.kotlin.version = try p.alloc.dupe(u8, v);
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
            if (apply_enabled) {
                if (catalog_dotted) |cd| {
                    if (std.mem.startsWith(u8, cd, "libs.plugins.")) {
                        if (p.catalog) |cat| {
                            const alias_path = cd["libs.plugins.".len..];
                            if (cat.lookupPlugin(p.alloc, alias_path)) |cp| {
                                const kind = model.PluginKind.fromId(cp.id);
                                try target.addPlugin(p.alloc, .{
                                    .kind = kind,
                                    .id = try p.alloc.dupe(u8, cp.id),
                                    .version = if (cp.version) |v| try p.alloc.dupe(u8, v) else null,
                                });
                                if ((kind == .kotlin_jvm or kind == .kotlin_android or kind == .kotlin_compose) and cp.version != null and target.kotlin.version == null) {
                                    target.kotlin.version = try p.alloc.dupe(u8, cp.version.?);
                                }
                                if (kind == .ksp and cp.version != null and target.android.ksp_version == null) {
                                    target.android.ksp_version = try p.alloc.dupe(u8, cp.version.?);
                                }
                                continue;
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

fn parseApplyStatement(p: *Parser, target: *model.ProjectPatch) !void {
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
                if (kind == .react_native or kind == .android_app or kind == .android_lib or kind == .kotlin_android or kind == .google_services) {
                    return;
                }
                return;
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

fn parseRepositoriesBlock(p: *Parser, repos: *std.ArrayList(model.RepoSpec)) !void {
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
            try appendUniqueRepo(p.alloc, repos, model.RepoSpec.mavenCentral());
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
            try appendUniqueRepo(p.alloc, repos, model.RepoSpec.google());
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "gradlePluginPortal")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "maven")) {
            _ = p.next();
            var url_found: ?[]const u8 = null;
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
                        url_found = p.parseAssignedString();
                    } else {
                        p.skipUnknownStatement();
                    }
                }
            }
            if (url_found) |u| {
                const clean = std.mem.trimEnd(u8, u, "/");
                try appendUniqueRepo(p.alloc, repos, .{
                    .kind = .maven_url,
                    .url = try p.alloc.dupe(u8, clean),
                });
            }
            continue;
        }

        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn appendUniqueRepo(alloc: Allocator, repos: *std.ArrayList(model.RepoSpec), r: model.RepoSpec) !void {
    for (repos.items) |existing| {
        if (existing.kind == r.kind and std.mem.eql(u8, existing.url, r.url)) return;
    }
    try repos.append(alloc, r);
}

fn parseDependenciesBlock(p: *Parser, target: *model.ProjectPatch) !void {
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
            if (p.peek().kind == .lparen) p.skipBalanced(.lparen, .rparen);
            p.skipBalanced(.lbrace, .rbrace);
            p.skipSeps();
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "else")) {
                _ = p.next();
                p.skipBalanced(.lbrace, .rbrace);
            }
            try p.recordCompatIssue(tok, "COMPAT_DEP_COND", "conditional dependencies (if/else) are not read", "resolved dynamically by Tier 2/3 Gradle bridge");
            continue;
        }

        if (tok.kind == .ident) {
            if (model.DepScope.fromString(tok.text)) |scope| {
                _ = p.next();
                try parseDependencyEntry(p, target, scope);
                continue;
            }
        }

        const msg = try std.fmt.allocPrint(p.alloc, "unsupported dependency configuration '{s}'", .{tok.text});
        try p.recordCompatIssue(tok, "COMPAT_DEP", msg, "supported scopes: implementation, api, compileOnly, runtimeOnly, testImplementation, testCompileOnly, testRuntimeOnly");
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn parseDependencyEntry(p: *Parser, target: *model.ProjectPatch, scope: model.DepScope) !void {
    const has_paren = p.matchKind(.lparen);
    if (has_paren) p.skipNewlines();

    var dep_decl: ?model.DependencyDecl = null;

    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "project")) {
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
            const ver = target.kotlin.version orelse "2.1.20";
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
        _ = p.next();
        if (p.matchKind(.lparen)) {
            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "libs")) {
                if (try readDottedChain(p)) |cd| {
                    if (std.mem.startsWith(u8, cd, "libs.")) {
                        if (p.catalog) |cat| {
                            if (cat.lookupLibrary(p.alloc, cd["libs.".len..])) |lib| {
                                dep_decl = .{
                                    .scope = scope,
                                    .target = .{ .external = .{
                                        .group = try p.alloc.dupe(u8, lib.group),
                                        .artifact = try p.alloc.dupe(u8, lib.artifact),
                                        .version = try p.alloc.dupe(u8, lib.version),
                                        .is_platform = true,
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
                    dep_decl = .{ .scope = scope, .target = .{ .external = ext } };
                } else |_| {}
            }
            _ = p.matchKind(.rparen);
        }
    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "libs")) {
        const tok = p.peek();
        if (try readDottedChain(p)) |cd| {
            if (std.mem.startsWith(u8, cd, "libs.")) {
                if (p.catalog) |cat| {
                    if (cat.lookupLibrary(p.alloc, cd["libs.".len..])) |lib| {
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
        const coord_str = p.next().text;
        if (model.parseCoordSpec(p.alloc, coord_str)) |ext| {
            dep_decl = .{ .scope = scope, .target = .{ .external = ext } };
        } else |_| {
            const msg = try std.fmt.allocPrint(p.alloc, "invalid dependency coordinate '{s}'", .{coord_str});
            try p.recordCompatIssue(p.peek(), "COMPAT_DEP_COORD", msg, "expected group:artifact:version");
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

    // Optional trailing { exclude(...) } block
    var exclusions: std.ArrayList(model.Exclusion) = .empty;
    if (p.peek().kind == .lbrace) {
        _ = p.next();
        while (true) {
            p.skipSeps();
            if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                _ = p.matchKind(.rbrace);
                break;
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
        if (exclusions.items.len > 0 and decl.target == .external) {
            decl.target.external.exclusions = try exclusions.toOwnedSlice(p.alloc);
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
                                        if (std.fmt.parseInt(u16, jv, 10)) |rel| java.release = rel else |_| {}
                                    }
                                    _ = p.matchKind(.rparen);
                                }
                            }
                        } else if (parseJavaVersionValue(p)) |jv| {
                            java.source_compat = try p.alloc.dupe(u8, jv);
                            java.target_compat = java.source_compat;
                            if (std.fmt.parseInt(u16, jv, 10)) |rel| java.release = rel else |_| {}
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

fn parseKotlinBlock(p: *Parser, kotlin: *model.KotlinConfig) !void {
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
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "compilerOptions")) {
            _ = p.next();
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "jvmTarget")) {
                        _ = p.next();
                        if (p.matchKind(.dot)) {
                            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "set")) {
                                _ = p.next();
                                if (p.matchKind(.lparen)) {
                                    if (parseJavaVersionValue(p)) |jv| {
                                        kotlin.jvm_target = try p.alloc.dupe(u8, jv);
                                    }
                                    _ = p.matchKind(.rparen);
                                }
                            }
                        } else if (parseJavaVersionValue(p)) |jv| {
                            kotlin.jvm_target = try p.alloc.dupe(u8, jv);
                        }
                    } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "jvmDefault")) {
                        _ = p.next();
                        if (p.matchKind(.dot)) {
                            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "set")) {
                                _ = p.next();
                                if (p.matchKind(.lparen)) {
                                    if (parseJvmDefaultModeValue(p)) |dm| {
                                        kotlin.jvm_default = try p.alloc.dupe(u8, dm);
                                    }
                                    _ = p.matchKind(.rparen);
                                }
                            }
                        } else {
                            _ = p.matchKind(.eq);
                            if (parseJvmDefaultModeValue(p)) |dm| {
                                kotlin.jvm_default = try p.alloc.dupe(u8, dm);
                            }
                        }
                    } else {
                        p.skipUnknownStatement();
                    }
                }
            }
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
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "useJUnitPlatform")) {
            _ = p.next();
            if (p.matchKind(.lparen)) _ = p.matchKind(.rparen);
            target.use_junit_platform = true;
            continue;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "jvmArgs")) {
            _ = p.next();
            _ = p.matchKind(.eq);
            const args = try parseStringListArg(p);
            if (args.len > 0) target.java.test_jvm_args = args;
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
        if (p.matchKind(.lt)) {
            while (p.peek().kind != .gt and p.peek().kind != .eof) {
                const t = p.next();
                if (std.mem.eql(u8, t.text, "Test")) is_test_task = true;
                if (std.mem.indexOf(u8, t.text, "KotlinCompile") != null) is_kotlin_compile = true;
            }
            _ = p.matchKind(.gt);
        }
        if (p.matchKind(.lparen)) {
            while (p.peek().kind != .rparen and p.peek().kind != .eof) {
                const t = p.next();
                if (std.mem.eql(u8, t.text, "test") or std.mem.eql(u8, t.text, "Test")) is_test_task = true;
                if (std.mem.indexOf(u8, t.text, "KotlinCompile") != null) is_kotlin_compile = true;
            }
            _ = p.matchKind(.rparen);
        }
        if (is_test_task) {
            try parseTestBlock(p, target);
            return;
        }
        if (is_kotlin_compile and p.matchKind(.lbrace)) {
            while (true) {
                p.skipSeps();
                if (p.peek().kind == .eof or p.peek().kind == .rbrace) {
                    _ = p.matchKind(.rbrace);
                    break;
                }
                if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "compilerOptions")) {
                    _ = p.next();
                    if (p.matchKind(.lbrace)) {
                        while (p.peek().kind != .rbrace and p.peek().kind != .eof) {
                            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "jvmTarget")) {
                                _ = p.next();
                                if (p.matchKind(.dot)) {
                                    _ = p.next();
                                    if (p.matchKind(.lparen)) {
                                        if (parseJavaVersionValue(p)) |jv| target.kotlin.jvm_target = try p.alloc.dupe(u8, jv);
                                        _ = p.matchKind(.rparen);
                                    }
                                } else if (parseJavaVersionValue(p)) |jv| {
                                    target.kotlin.jvm_target = try p.alloc.dupe(u8, jv);
                                }
                            } else _ = p.next();
                        }
                        _ = p.matchKind(.rbrace);
                    }
                } else if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "kotlinOptions")) {
                    _ = p.next();
                    if (p.matchKind(.lbrace)) {
                        while (p.peek().kind != .rbrace and p.peek().kind != .eof) {
                            if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "jvmTarget")) {
                                _ = p.next();
                                if (parseJavaVersionValue(p)) |jv| target.kotlin.jvm_target = try p.alloc.dupe(u8, jv);
                            } else _ = p.next();
                        }
                        _ = p.matchKind(.rbrace);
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

    try p.recordCompatIssue(name, "COMPAT_TASK", "custom Gradle tasks.* configuration block", "custom task registration/customization requires Tier 2/3 Gradle execution");
    _ = p.next();
    p.skipUnknownStatement();
}

fn readDottedOrScalarValue(p: *Parser) !?[]const u8 {
    _ = p.matchKind(.eq);
    p.skipNewlines();
    const first = p.peek();
    if (first.kind == .string or first.kind == .number) {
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
    for ([_][]const u8{ "adbOptions", "compileOptions", "compileSdk", "compileSdkVersion", "def", "flavorDimensions", "installation", "lint", "lintOptions", "testInstrumentationRunner", "testInstrumentationRunnerArguments", "testOptions", "val" }) |harmless| {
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
        if (std.mem.eql(u8, call, "getenv")) return .{ .from = .env, .key = key };
        if (std.mem.eql(u8, call, "findProperty") or std.mem.eql(u8, call, "property")) return .{ .from = .gradle_property, .key = key };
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
                try ext_vars.put(try p.alloc.dupe(u8, k), v);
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
            try parseRepositoriesBlock(p, &rr.project_patch.repositories);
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

fn parseAndroidBlock(p: *Parser, android: *model.AndroidConfig, kotlin: *model.KotlinConfig) !void {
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
                if (try readDottedOrScalarValue(p)) |v| android.compile_sdk = v;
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
                try parseDefaultConfigBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "externalNativeBuild")) {
                _ = p.next();
                try parseExternalNativeBuildBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "buildFeatures")) {
                _ = p.next();
                try parseBuildFeaturesBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "buildTypes")) {
                _ = p.next();
                try parseBuildTypesBlock(p, android);
                continue;
            }
            if (std.mem.eql(u8, key, "kotlin")) {
                _ = p.next();
                try parseKotlinBlock(p, kotlin);
                continue;
            }
            if (std.mem.eql(u8, key, "compileOptions")) {
                _ = p.next();
                p.skipBalanced(.lbrace, .rbrace);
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
                try p.recordCompatIssue(tok, "UNSUPPORTED_FLAVORS", "product flavors are not supported", "build with --use-gradle-bridge");
                _ = p.next();
                p.skipUnknownStatement();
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

    while (true) {
        p.skipSeps();
        const dt = p.peek();
        if (dt.kind == .eof) break;
        if (dt.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (dt.kind == .ident) {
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
                if (p.matchKind(.lparen)) {
                    var args_arr: std.ArrayList(Token) = .empty;
                    var depth: usize = 1;
                    while (depth > 0 and p.peek().kind != .eof) {
                        const tk = p.next();
                        if (tk.kind == .lparen) {
                            depth += 1;
                        } else if (tk.kind == .rparen) {
                            depth -= 1;
                            if (depth == 0) break;
                        }
                        if (tk.kind != .comma and tk.kind != .newline) {
                            try args_arr.append(p.alloc, tk);
                        }
                    }
                    // Static literal form: exact 3 string tokens and no ${...} interpolation
                    if (args_arr.items.len == 3 and
                        args_arr.items[0].kind == .string and
                        args_arr.items[1].kind == .string and
                        args_arr.items[2].kind == .string and
                        std.mem.indexOf(u8, args_arr.items[2].text, "${") == null)
                    {
                        try bc_list.append(p.alloc, .{
                            .type_name = try p.alloc.dupe(u8, args_arr.items[0].text),
                            .name = try p.alloc.dupe(u8, args_arr.items[1].text),
                            .value_expr = try p.alloc.dupe(u8, args_arr.items[2].text),
                        });
                    } else if (args_arr.items.len >= 2) {
                        const name = args_arr.items[1].text;
                        const msg = try std.fmt.allocPrint(p.alloc, "buildConfigField {s} is computed and is left out: pass --build-config-env String:{s}=ENV_VAR", .{ name, name });
                        try p.recordCompatIssue(dt, "IGNORED_BUILD_CONFIG", msg, "only literal values are read from the build script");
                    }
                } else {
                    p.skipUnknownStatement();
                }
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
            if (p.matchKind(.lbrace)) {
                while (true) {
                    p.skipSeps();
                    const ct = p.peek();
                    if (ct.kind == .eof or ct.kind == .rbrace) {
                        _ = p.matchKind(.rbrace);
                        break;
                    }
                    if (ct.kind == .ident and std.mem.eql(u8, ct.text, "path")) {
                        _ = p.next();
                        _ = p.matchKind(.eq);
                        if (p.peek().kind == .ident and std.mem.eql(u8, p.peek().text, "file")) {
                            _ = p.next();
                            if (p.matchKind(.lparen)) {
                                if (p.peek().kind == .string) {
                                    android.cmake_path = try p.alloc.dupe(u8, p.next().text);
                                }
                                _ = p.matchKind(.rparen);
                            }
                        } else if (p.peek().kind == .string) {
                            android.cmake_path = try p.alloc.dupe(u8, p.next().text);
                        }
                        continue;
                    }
                    _ = p.next();
                    p.skipUnknownStatement();
                }
            }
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
            if (std.mem.eql(u8, k, "compose") or std.mem.eql(u8, k, "buildConfig") or std.mem.eql(u8, k, "prefab")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| {
                    const b = std.mem.eql(u8, v, "true");
                    if (std.mem.eql(u8, k, "compose")) android.compose_enabled = b else if (std.mem.eql(u8, k, "buildConfig")) android.build_config_enabled = b else android.prefab_enabled = b;
                }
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

fn parseKspBlock(p: *Parser, android: *model.AndroidConfig) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var list: std.ArrayList(model.KeyValPair) = .empty;
    for (android.ksp_args) |x| try list.append(p.alloc, x);

    while (true) {
        p.skipSeps();
        const tok = p.peek();
        if (tok.kind == .eof or tok.kind == .rbrace) {
            _ = p.matchKind(.rbrace);
            break;
        }
        if (tok.kind == .ident and std.mem.eql(u8, tok.text, "arg")) {
            _ = p.next();
            if (p.matchKind(.lparen)) {
                const k_opt = if (p.peek().kind == .string) try p.alloc.dupe(u8, p.next().text) else null;
                _ = p.matchKind(.comma);
                const v_opt = if (p.peek().kind == .string) try p.alloc.dupe(u8, p.next().text) else null;
                while (p.peek().kind != .eof and p.peek().kind != .rparen) _ = p.next();
                _ = p.matchKind(.rparen);
                if (k_opt) |ks| {
                    if (v_opt) |vs| try list.append(p.alloc, .{ .key = ks, .val = vs });
                }
                continue;
            }
        }
        _ = p.next();
        p.skipUnknownStatement();
    }
    if (list.items.len > 0) android.ksp_args = try list.toOwnedSlice(p.alloc);
}

const BuildTypeKind = enum { release, debug, other };

fn parseBuildTypesBlock(p: *Parser, android: *model.AndroidConfig) !void {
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
            const name = p.next().text;
            if (std.mem.eql(u8, name, "release")) {
                try parseBuildTypeEntry(p, android, .release);
                continue;
            }
            if (std.mem.eql(u8, name, "debug")) {
                try parseBuildTypeEntry(p, android, .debug);
                continue;
            }
            if ((std.mem.eql(u8, name, "getByName") or
                std.mem.eql(u8, name, "named") or
                std.mem.eql(u8, name, "create")) and p.peek().kind == .lparen)
            {
                _ = p.next(); // '('
                var bt_name: []const u8 = "";
                if (p.peek().kind == .string) {
                    bt_name = p.next().text;
                }
                while (p.peek().kind != .eof and p.peek().kind != .rparen) {
                    _ = p.next();
                }
                _ = p.matchKind(.rparen);
                const bt_kind: BuildTypeKind = if (std.mem.eql(u8, bt_name, "release"))
                    .release
                else if (std.mem.eql(u8, bt_name, "debug"))
                    .debug
                else
                    .other;
                try parseBuildTypeEntry(p, android, bt_kind);
                continue;
            }
            if (p.peek().kind == .lbrace) {
                try parseBuildTypeEntry(p, android, .other);
                continue;
            }
            p.skipUnknownStatement();
            continue;
        }
        _ = p.next();
        p.skipUnknownStatement();
    }
}

fn parseBuildTypeEntry(p: *Parser, android: *model.AndroidConfig, bt_kind: BuildTypeKind) !void {
    if (!p.matchKind(.lbrace)) {
        p.skipUnknownStatement();
        return;
    }
    var pg_list: std.ArrayList([]const u8) = .empty;
    for (android.proguard_files) |existing| try pg_list.append(p.alloc, existing);
    var dbg_ph: std.ArrayList(model.KeyValPair) = .empty;
    for (android.debug_manifest_placeholders) |existing| try dbg_ph.append(p.alloc, existing);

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
            if (std.mem.eql(u8, key, "signingConfig")) {
                _ = p.next();
                _ = p.matchKind(.eq);
                // signingConfigs.release, signingConfigs["release"], signingConfigs.getByName("release"), or null
                const expr = takeStatement(p);
                var name: ?[]const u8 = null;
                if (expr.len >= 3 and std.mem.eql(u8, expr[0].text, "signingConfigs")) {
                    for (expr[1..]) |t| {
                        if (t.kind == .string or (t.kind == .ident and expr.len == 3)) name = t.text;
                    }
                }
                // Any other expression still names a key, so a release must not fall back to the debug one.
                if (name == null and expr.len > 0 and !std.mem.eql(u8, expr[0].text, "null")) name = expr[0].text;
                if (name) |n| {
                    if (bt_kind == .release) android.release_signing = try p.alloc.dupe(u8, n);
                    if (bt_kind == .debug) android.debug_signing = try p.alloc.dupe(u8, n);
                }
                continue;
            }
            if (std.mem.eql(u8, key, "applicationIdSuffix")) {
                if (bt_kind == .release) try ignoredSetting(p, tok, "buildTypes.release");
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| {
                    if (bt_kind == .debug) android.debug_application_id_suffix = v;
                }
                continue;
            }
            if (std.mem.eql(u8, key, "manifestPlaceholders")) {
                _ = p.next();
                if (bt_kind == .debug) {
                    try parseManifestPlaceholderEntry(p, &dbg_ph);
                } else {
                    if (bt_kind == .release) try ignoredSetting(p, tok, "buildTypes.release");
                    var discard: std.ArrayList(model.KeyValPair) = .empty;
                    try parseManifestPlaceholderEntry(p, &discard);
                }
                continue;
            }
            if (std.mem.eql(u8, key, "minifyEnabled") or std.mem.eql(u8, key, "isMinifyEnabled")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| {
                    if (bt_kind == .release) {
                        if (boolValue(p, v)) |b| android.minify_enabled_release = b;
                    }
                }
                continue;
            }
            if (std.mem.eql(u8, key, "shrinkResources") or std.mem.eql(u8, key, "isShrinkResources")) {
                _ = p.next();
                if (try readDottedOrScalarValue(p)) |v| {
                    if (bt_kind == .release) {
                        if (boolValue(p, v)) |b| android.shrink_resources_release = b;
                    }
                }
                continue;
            }
            if (std.mem.eql(u8, key, "proguardFiles") or std.mem.eql(u8, key, "setProguardFiles")) {
                _ = p.next();
                while (p.peek().kind != .eof and
                    p.peek().kind != .newline and
                    p.peek().kind != .semi and
                    p.peek().kind != .rbrace)
                {
                    const pt = p.peek();
                    if (pt.kind == .ident and std.mem.eql(u8, pt.text, "getDefaultProguardFile")) {
                        _ = p.next();
                        if (p.peek().kind == .lparen) p.skipBalanced(.lparen, .rparen);
                        continue;
                    }
                    if (pt.kind == .string) {
                        const s = p.next().text;
                        if (bt_kind == .release and std.mem.endsWith(u8, s, ".pro")) {
                            try pg_list.append(p.alloc, try p.alloc.dupe(u8, s));
                        }
                        continue;
                    }
                    _ = p.next();
                }
                continue;
            }
        }
        if (bt_kind != .other) {
            try ignoredSetting(p, tok, if (bt_kind == .release) "buildTypes.release" else "buildTypes.debug");
        }
        _ = p.next();
        p.skipUnknownStatement();
    }
    if (bt_kind == .release and pg_list.items.len > 0) {
        android.proguard_files = try pg_list.toOwnedSlice(p.alloc);
    }
    if (bt_kind == .debug and dbg_ph.items.len > 0) {
        android.debug_manifest_placeholders = try dbg_ph.toOwnedSlice(p.alloc);
    }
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
    try testing.expectEqual(@as(?bool, true), gr.project_patch.android.minify_enabled_release);
    try testing.expectEqual(@as(?bool, true), gr.project_patch.android.shrink_resources_release);
    try testing.expectEqual(@as(usize, 1), gr.project_patch.android.proguard_files.len);
    try testing.expectEqualStrings("proguard-rules.pro", gr.project_patch.android.proguard_files[0]);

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
    try testing.expectEqual(@as(?bool, true), kt.project_patch.android.minify_enabled_release);
    try testing.expectEqual(@as(?bool, true), kt.project_patch.android.shrink_resources_release);
    try testing.expectEqual(@as(usize, 1), kt.project_patch.android.proguard_files.len);
    try testing.expectEqualStrings("custom.pro", kt.project_patch.android.proguard_files[0]);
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
    try testing.expectEqualStrings(".debug", patch.android.debug_application_id_suffix.?);
    try testing.expectEqualStrings("App", patch.android.manifest_placeholders[0].val);
    try testing.expectEqualStrings("App Debug", patch.android.debug_manifest_placeholders[0].val);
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
        \\    defaultConfig { buildConfigField("String", "K", "\\"${key}\\""); resValue("string", "a", "b") }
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
    try testing.expectEqualStrings("IGNORED_BUILD_CONFIG@3;IGNORED_SETTING@3;UNSUPPORTED_FLAVORS@5;IGNORED_SETTING@7;COMPAT_ANDROID@1;", seen.items);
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
    try testing.expectEqualStrings("release", k.release_signing.?);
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
    try testing.expectEqualStrings("debug", gr.debug_signing.?);
    try testing.expectEqualStrings("release", gr.release_signing.?);
    try testing.expectEqual(@as(usize, 2), gr.signing_configs.len);
    try testing.expectEqualStrings("debug.keystore", gr.signing_configs[0].store_file.?.key);
    const r = gr.signing_configs[1];
    try testing.expect(r.store_from_root and r.store_file.?.from == .gradle_property);
    try testing.expectEqualStrings("UP_PASS", r.store_password.?.key);
    try testing.expectEqualStrings("keystore.properties", r.key_alias.?.file);
}
