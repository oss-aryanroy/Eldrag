const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Severity = enum {
    @"error",
    warning,
    note,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .@"error" => "error",
            .warning => "warning",
            .note => "note",
        };
    }
};

pub const CompatTier = enum {
    tier1_native,
    tier2_tooling_bridge,
    unsupported,

    pub fn label(self: CompatTier) []const u8 {
        return switch (self) {
            .tier1_native => "Tier 1 (Native Zig)",
            .tier2_tooling_bridge => "Tier 2 (Gradle Tooling Bridge)",
            .unsupported => "Unsupported",
        };
    }
};

pub const SourceLoc = struct {
    file: []const u8,
    line: u32 = 1,
    col: u32 = 1,
};

pub const Diagnostic = struct {
    severity: Severity,
    code: []const u8,
    message: []const u8,
    loc: ?SourceLoc = null,
    hint: ?[]const u8 = null,
    tier: ?CompatTier = null,

    pub fn format(self: Diagnostic, w: *Io.Writer) !void {
        if (self.loc) |l| {
            try w.print("{s}:{d}:{d}: ", .{ l.file, l.line, l.col });
        }
        try w.print("{s}[{s}]: {s}", .{ self.severity.label(), self.code, self.message });
        if (self.tier) |t| {
            try w.print(" [{s}]", .{t.label()});
        }
        if (self.hint) |h| {
            try w.print("\n  hint: {s}", .{h});
        }
    }
};

pub const DiagnosticBag = struct {
    gpa: Allocator,
    items: std.ArrayList(Diagnostic) = .empty,
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator) DiagnosticBag {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *DiagnosticBag) void {
        for (self.owned_strings.items) |s| self.gpa.free(s);
        self.owned_strings.deinit(self.gpa);
        self.items.deinit(self.gpa);
    }

    fn dupStr(self: *DiagnosticBag, s: []const u8) ![]const u8 {
        const copy = try self.gpa.dupe(u8, s);
        try self.owned_strings.append(self.gpa, copy);
        return copy;
    }

    pub fn add(
        self: *DiagnosticBag,
        severity: Severity,
        code: []const u8,
        message: []const u8,
        loc: ?SourceLoc,
        hint: ?[]const u8,
        tier: ?CompatTier,
    ) !void {
        const owned_loc: ?SourceLoc = if (loc) |l| .{
            .file = try self.dupStr(l.file),
            .line = l.line,
            .col = l.col,
        } else null;

        try self.items.append(self.gpa, .{
            .severity = severity,
            .code = try self.dupStr(code),
            .message = try self.dupStr(message),
            .loc = owned_loc,
            .hint = if (hint) |h| try self.dupStr(h) else null,
            .tier = tier,
        });
    }

    pub fn addFormatted(
        self: *DiagnosticBag,
        severity: Severity,
        code: []const u8,
        loc: ?SourceLoc,
        hint: ?[]const u8,
        tier: ?CompatTier,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        errdefer self.gpa.free(msg);
        try self.owned_strings.append(self.gpa, msg);

        const owned_loc: ?SourceLoc = if (loc) |l| .{
            .file = try self.dupStr(l.file),
            .line = l.line,
            .col = l.col,
        } else null;

        try self.items.append(self.gpa, .{
            .severity = severity,
            .code = try self.dupStr(code),
            .message = msg,
            .loc = owned_loc,
            .hint = if (hint) |h| try self.dupStr(h) else null,
            .tier = tier,
        });
    }

    pub fn hasErrors(self: *const DiagnosticBag) bool {
        for (self.items.items) |d| {
            if (d.severity == .@"error") return true;
        }
        return false;
    }

    pub fn countBySeverity(self: *const DiagnosticBag, sev: Severity) usize {
        var count: usize = 0;
        for (self.items.items) |d| {
            if (d.severity == sev) count += 1;
        }
        return count;
    }

    pub fn writeAll(self: *const DiagnosticBag, w: *Io.Writer) !void {
        for (self.items.items) |d| {
            try d.format(w);
            try w.writeByte('\n');
        }
    }
};

test "DiagnosticBag formats errors and warnings cleanly" {
    const testing = std.testing;
    var bag = DiagnosticBag.init(testing.allocator);
    defer bag.deinit();

    try bag.add(
        .warning,
        "COMPAT001",
        "imperative Gradle script block skipped in Tier 1",
        .{ .file = "build.gradle.kts", .line = 12, .col = 5 },
        "use Gradle Tooling Bridge (Tier 2) for custom imperative logic",
        .tier2_tooling_bridge,
    );
    try testing.expect(!bag.hasErrors());
    try testing.expectEqual(@as(usize, 1), bag.countBySeverity(.warning));

    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try bag.writeAll(&aw.writer);
    const out = aw.written();
    try testing.expect(std.mem.indexOf(u8, out, "build.gradle.kts:12:5: warning[COMPAT001]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Tier 2 (Gradle Tooling Bridge)") != null);
}
