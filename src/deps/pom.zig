const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../model/build_model.zig");

pub const PomDep = struct {
    group: []const u8 = "",
    artifact: []const u8 = "",
    version: ?[]const u8 = null,
    scope: []const u8 = "compile",
    type_str: []const u8 = "jar",
    classifier: ?[]const u8 = null,
    optional: bool = false,
    exclusions: std.ArrayList(model.Exclusion) = .empty,
};

pub const ParentRef = struct {
    group: []const u8 = "",
    artifact: []const u8 = "",
    version: []const u8 = "",
};

pub const Relocation = struct {
    group: ?[]const u8 = null,
    artifact: ?[]const u8 = null,
    version: ?[]const u8 = null,
};

pub const PomModel = struct {
    group_id: []const u8 = "",
    artifact_id: []const u8 = "",
    version: []const u8 = "",
    packaging: []const u8 = "jar",
    has_gradle_metadata: bool = false,
    parent: ?ParentRef = null,
    relocation: ?Relocation = null,
    properties: std.StringHashMap([]const u8),
    dependency_management: std.ArrayList(PomDep) = .empty,
    dependencies: std.ArrayList(PomDep) = .empty,

    pub fn init(alloc: Allocator) PomModel {
        return .{
            .properties = std.StringHashMap([]const u8).init(alloc),
        };
    }

    pub fn lookupManagedDep(self: *const PomModel, group: []const u8, artifact: []const u8) ?PomDep {
        for (self.dependency_management.items) |d| {
            if (std.mem.eql(u8, d.group, group) and std.mem.eql(u8, d.artifact, artifact)) {
                return d;
            }
        }
        return null;
    }
};

fn decodeXmlEntities(alloc: Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) {
        return std.mem.trim(u8, raw, " \t\r\n");
    }
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 1, ';')) |semi| {
                const ent = raw[i + 1 .. semi];
                if (std.mem.eql(u8, ent, "amp")) {
                    try out.append(alloc, '&');
                } else if (std.mem.eql(u8, ent, "lt")) {
                    try out.append(alloc, '<');
                } else if (std.mem.eql(u8, ent, "gt")) {
                    try out.append(alloc, '>');
                } else if (std.mem.eql(u8, ent, "quot")) {
                    try out.append(alloc, '"');
                } else if (std.mem.eql(u8, ent, "apos")) {
                    try out.append(alloc, '\'');
                } else if (ent.len > 1 and ent[0] == '#') {
                    const cp: u21 = if (ent.len > 2 and (ent[1] == 'x' or ent[1] == 'X'))
                        std.fmt.parseInt(u21, ent[2..], 16) catch '?'
                    else
                        std.fmt.parseInt(u21, ent[1..], 10) catch '?';
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch 0;
                    try out.appendSlice(alloc, buf[0..len]);
                } else {
                    try out.appendSlice(alloc, raw[i .. semi + 1]);
                }
                i = semi + 1;
                continue;
            }
        }
        try out.append(alloc, raw[i]);
        i += 1;
    }
    return std.mem.trim(u8, try out.toOwnedSlice(alloc), " \t\r\n");
}

fn pathIs(stack: []const []const u8, comptime target: []const u8) bool {
    var it = std.mem.splitScalar(u8, target, '/');
    var idx: usize = 0;
    while (it.next()) |seg| {
        if (idx >= stack.len) return false;
        if (!std.mem.eql(u8, stack[idx], seg)) return false;
        idx += 1;
    }
    return idx == stack.len;
}

fn stripTagNamespace(name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
        return name[colon + 1 ..];
    }
    return name;
}

pub fn parsePom(alloc: Allocator, xml: []const u8) !PomModel {
    var pom = PomModel.init(alloc);
    pom.has_gradle_metadata = std.mem.indexOf(u8, xml, "published-with-gradle-metadata") != null;
    var stack: std.ArrayList([]const u8) = .empty;

    var in_parent = false;
    var parent_tmp: ParentRef = .{};
    var in_relocation = false;
    var reloc_tmp: Relocation = .{};

    var cur_dep: ?PomDep = null;
    var cur_dep_managed = false;
    var cur_excl: ?model.Exclusion = null;

    var text_buf: std.ArrayList(u8) = .empty;

    var i: usize = 0;
    while (i < xml.len) {
        if (xml[i] == '<') {
            // Comment <!-- ... -->
            if (std.mem.startsWith(u8, xml[i..], "<!--")) {
                if (std.mem.indexOfPos(u8, xml, i + 4, "-->")) |end_c| {
                    i = end_c + 3;
                    continue;
                }
                break;
            }
            // CDATA <![CDATA[ ... ]]>
            if (std.mem.startsWith(u8, xml[i..], "<![CDATA[")) {
                if (std.mem.indexOfPos(u8, xml, i + 9, "]]>")) |end_cd| {
                    try text_buf.appendSlice(alloc, xml[i + 9 .. end_cd]);
                    i = end_cd + 3;
                    continue;
                }
                break;
            }
            // XML declaration / PI <? ... ?> or <!DOCTYPE ...>
            if (i + 1 < xml.len and (xml[i + 1] == '?' or xml[i + 1] == '!')) {
                if (std.mem.indexOfScalarPos(u8, xml, i + 2, '>')) |end_pi| {
                    i = end_pi + 1;
                    continue;
                }
                break;
            }

            // Regular tag <...>
            const close_gt = findTagEnd(xml, i + 1) orelse break;
            const raw_tag = std.mem.trim(u8, xml[i + 1 .. close_gt], " \t\r\n");
            i = close_gt + 1;

            if (raw_tag.len == 0) continue;

            if (raw_tag[0] == '/') {
                // Closing tag
                const tag_name = stripTagNamespace(std.mem.trim(u8, raw_tag[1..], " \t\r\n"));
                const text = try decodeXmlEntities(alloc, text_buf.items);
                defer text_buf.clearRetainingCapacity();

                if (stack.items.len > 0) {
                    if (pathIs(stack.items, "project/groupId")) {
                        if (text.len > 0) pom.group_id = try alloc.dupe(u8, text);
                    } else if (pathIs(stack.items, "project/artifactId")) {
                        if (text.len > 0) pom.artifact_id = try alloc.dupe(u8, text);
                    } else if (pathIs(stack.items, "project/version")) {
                        if (text.len > 0) pom.version = try alloc.dupe(u8, text);
                    } else if (pathIs(stack.items, "project/packaging")) {
                        if (text.len > 0) pom.packaging = try alloc.dupe(u8, text);
                    } else if (in_parent and stack.items.len == 3 and std.mem.eql(u8, stack.items[1], "parent")) {
                        if (std.mem.eql(u8, tag_name, "groupId")) parent_tmp.group = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "artifactId")) parent_tmp.artifact = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "version")) parent_tmp.version = try alloc.dupe(u8, text);
                    } else if (in_parent and pathIs(stack.items, "project/parent")) {
                        pom.parent = parent_tmp;
                        in_parent = false;
                    } else if (in_relocation and pathIs(stack.items, "project/distributionManagement/relocation")) {
                        pom.relocation = reloc_tmp;
                        in_relocation = false;
                    } else if (in_relocation and stack.items.len == 4) {
                        if (std.mem.eql(u8, tag_name, "groupId")) reloc_tmp.group = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "artifactId")) reloc_tmp.artifact = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "version")) reloc_tmp.version = try alloc.dupe(u8, text);
                    } else if (stack.items.len == 3 and std.mem.eql(u8, stack.items[0], "project") and std.mem.eql(u8, stack.items[1], "properties")) {
                        try pom.properties.put(try alloc.dupe(u8, tag_name), try alloc.dupe(u8, text));
                    } else if (cur_excl != null and std.mem.eql(u8, tag_name, "groupId")) {
                        cur_excl.?.group = try alloc.dupe(u8, text);
                    } else if (cur_excl != null and std.mem.eql(u8, tag_name, "artifactId")) {
                        cur_excl.?.module = try alloc.dupe(u8, text);
                    } else if (cur_excl != null and std.mem.eql(u8, tag_name, "exclusion")) {
                        if (cur_dep != null) try cur_dep.?.exclusions.append(alloc, cur_excl.?);
                        cur_excl = null;
                    } else if (cur_dep != null and std.mem.eql(u8, tag_name, "dependency")) {
                        if (cur_dep_managed) {
                            try pom.dependency_management.append(alloc, cur_dep.?);
                        } else {
                            try pom.dependencies.append(alloc, cur_dep.?);
                        }
                        cur_dep = null;
                    } else if (cur_dep != null and cur_excl == null) {
                        if (std.mem.eql(u8, tag_name, "groupId")) cur_dep.?.group = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "artifactId")) cur_dep.?.artifact = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "version")) cur_dep.?.version = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "scope")) cur_dep.?.scope = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "type")) cur_dep.?.type_str = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "classifier")) cur_dep.?.classifier = try alloc.dupe(u8, text) else if (std.mem.eql(u8, tag_name, "optional")) cur_dep.?.optional = std.ascii.eqlIgnoreCase(text, "true");
                    }

                    // Pop matching stack element safely
                    var pop_idx = stack.items.len;
                    while (pop_idx > 0) {
                        pop_idx -= 1;
                        if (std.mem.eql(u8, stack.items[pop_idx], tag_name)) {
                            stack.items.len = pop_idx;
                            break;
                        }
                    }
                }
            } else {
                // Opening or self-closing tag
                text_buf.clearRetainingCapacity();
                const self_closing = raw_tag[raw_tag.len - 1] == '/';
                const tag_body = if (self_closing) raw_tag[0 .. raw_tag.len - 1] else raw_tag;
                var name_end: usize = 0;
                while (name_end < tag_body.len and !std.ascii.isWhitespace(tag_body[name_end])) : (name_end += 1) {}
                const tag_name = stripTagNamespace(tag_body[0..name_end]);

                if (!self_closing) {
                    try stack.append(alloc, tag_name);
                    if (pathIs(stack.items, "project/parent")) {
                        in_parent = true;
                        parent_tmp = .{};
                    } else if (pathIs(stack.items, "project/distributionManagement/relocation")) {
                        in_relocation = true;
                        reloc_tmp = .{};
                    } else if (pathIs(stack.items, "project/dependencies/dependency")) {
                        cur_dep = .{};
                        cur_dep_managed = false;
                    } else if (pathIs(stack.items, "project/dependencyManagement/dependencies/dependency")) {
                        cur_dep = .{};
                        cur_dep_managed = true;
                    } else if (cur_dep != null and std.mem.eql(u8, tag_name, "exclusion")) {
                        cur_excl = .{};
                    }
                } else {
                    // Self-closing tag inside dependency or properties (e.g. <optional/>)
                    if (stack.items.len == 2 and std.mem.eql(u8, stack.items[1], "properties")) {
                        try pom.properties.put(try alloc.dupe(u8, tag_name), "");
                    }
                }
            }
        } else {
            const next_lt = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
            try text_buf.appendSlice(alloc, xml[i..next_lt]);
            i = next_lt;
        }
    }

    // Inherit groupId / version from parent if omitted on child
    if (pom.group_id.len == 0) {
        if (pom.parent) |par| pom.group_id = par.group;
    }
    if (pom.version.len == 0) {
        if (pom.parent) |par| pom.version = par.version;
    }

    return pom;
}

fn findTagEnd(xml: []const u8, start: usize) ?usize {
    var quote: ?u8 = null;
    var i = start;
    while (i < xml.len) : (i += 1) {
        const ch = xml[i];
        if (quote) |q| {
            if (ch == q) quote = null;
        } else {
            if (ch == '"' or ch == '\'') quote = ch else if (ch == '>') return i;
        }
    }
    return null;
}

/// Merges parent POM properties and dependencyManagement into child (child overrides parent).
pub fn mergeParent(alloc: Allocator, child: *PomModel, parent: *const PomModel) !void {
    if (child.group_id.len == 0) child.group_id = parent.group_id;
    if (child.version.len == 0) child.version = parent.version;

    var pit = parent.properties.iterator();
    while (pit.next()) |kv| {
        if (!child.properties.contains(kv.key_ptr.*)) {
            try child.properties.put(kv.key_ptr.*, kv.value_ptr.*);
        }
    }

    for (parent.dependency_management.items) |pm| {
        if (child.lookupManagedDep(pm.group, pm.artifact) == null) {
            try child.dependency_management.append(alloc, pm);
        }
    }
}

/// Populates standard Maven project.* properties and interpolates `${...}` placeholders.
pub fn interpolatePom(alloc: Allocator, pom: *PomModel) !void {
    if (pom.group_id.len > 0) {
        try pom.properties.put("project.groupId", pom.group_id);
        try pom.properties.put("pom.groupId", pom.group_id);
    }
    if (pom.artifact_id.len > 0) {
        try pom.properties.put("project.artifactId", pom.artifact_id);
        try pom.properties.put("pom.artifactId", pom.artifact_id);
    }
    if (pom.version.len > 0) {
        try pom.properties.put("project.version", pom.version);
        try pom.properties.put("pom.version", pom.version);
    }
    if (pom.parent) |par| {
        if (par.group.len > 0) try pom.properties.put("project.parent.groupId", par.group);
        if (par.artifact.len > 0) try pom.properties.put("project.parent.artifactId", par.artifact);
        if (par.version.len > 0) try pom.properties.put("project.parent.version", par.version);
    }

    for (pom.dependency_management.items) |*d| {
        d.group = try interpolate(alloc, d.group, &pom.properties);
        d.artifact = try interpolate(alloc, d.artifact, &pom.properties);
        if (d.version) |v| d.version = try interpolate(alloc, v, &pom.properties);
    }
    for (pom.dependencies.items) |*d| {
        d.group = try interpolate(alloc, d.group, &pom.properties);
        d.artifact = try interpolate(alloc, d.artifact, &pom.properties);
        if (d.version) |v| d.version = try interpolate(alloc, v, &pom.properties);
        d.scope = try interpolate(alloc, d.scope, &pom.properties);
        // Apply dependencyManagement defaults if version/scope missing
        if (d.version == null or d.version.?.len == 0) {
            if (pom.lookupManagedDep(d.group, d.artifact)) |mg| {
                if (mg.version) |mv| d.version = try interpolate(alloc, mv, &pom.properties);
                if (std.mem.eql(u8, d.scope, "compile") and !std.mem.eql(u8, mg.scope, "compile")) {
                    d.scope = mg.scope;
                }
                if (mg.exclusions.items.len > 0 and d.exclusions.items.len == 0) {
                    for (mg.exclusions.items) |ex| try d.exclusions.append(alloc, ex);
                }
            }
        }
    }
}

pub fn interpolate(alloc: Allocator, input: []const u8, props: *const std.StringHashMap([]const u8)) ![]const u8 {
    if (std.mem.indexOf(u8, input, "${") == null) return input;
    var current = input;
    var pass: usize = 0;
    while (pass < 8) : (pass += 1) {
        if (std.mem.indexOf(u8, current, "${") == null) break;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        var changed = false;
        while (i < current.len) {
            if (i + 1 < current.len and current[i] == '$' and current[i + 1] == '{') {
                if (std.mem.indexOfScalarPos(u8, current, i + 2, '}')) |end_b| {
                    const key = current[i + 2 .. end_b];
                    if (props.get(key)) |val| {
                        try out.appendSlice(alloc, val);
                        i = end_b + 1;
                        changed = true;
                        continue;
                    }
                }
            }
            try out.append(alloc, current[i]);
            i += 1;
        }
        if (!changed) break;
        current = try out.toOwnedSlice(alloc);
    }
    return current;
}

test "parsePom handles parent inheritance, properties interpolation, exclusions, and dependencyManagement" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parent_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<project>
        \\  <groupId>org.demo</groupId>
        \\  <artifactId>demo-parent</artifactId>
        \\  <version>2.0.0</version>
        \\  <packaging>pom</packaging>
        \\  <properties>
        \\    <slf4j.version>2.0.16</slf4j.version>
        \\  </properties>
        \\  <dependencyManagement>
        \\    <dependencies>
        \\      <dependency>
        \\        <groupId>org.slf4j</groupId>
        \\        <artifactId>slf4j-api</artifactId>
        \\        <version>${slf4j.version}</version>
        \\      </dependency>
        \\    </dependencies>
        \\  </dependencyManagement>
        \\</project>
    ;

    const child_xml =
        \\<project>
        \\  <parent>
        \\    <groupId>org.demo</groupId>
        \\    <artifactId>demo-parent</artifactId>
        \\    <version>2.0.0</version>
        \\  </parent>
        \\  <artifactId>demo-lib</artifactId>
        \\  <!-- comment with <ignored/> tag -->
        \\  <dependencies>
        \\    <dependency>
        \\      <groupId>org.slf4j</groupId>
        \\      <artifactId>slf4j-api</artifactId>
        \\    </dependency>
        \\    <dependency>
        \\      <groupId>com.foo</groupId>
        \\      <artifactId>bar</artifactId>
        \\      <version>${project.version}</version>
        \\      <optional>true</optional>
        \\      <exclusions>
        \\        <exclusion>
        \\          <groupId>commons-logging</groupId>
        \\          <artifactId>*</artifactId>
        \\        </exclusion>
        \\      </exclusions>
        \\    </dependency>
        \\  </dependencies>
        \\</project>
    ;

    var parent = try parsePom(a, parent_xml);
    var child = try parsePom(a, child_xml);
    try mergeParent(a, &child, &parent);
    try interpolatePom(a, &child);

    try testing.expectEqualStrings("org.demo", child.group_id);
    try testing.expectEqualStrings("2.0.0", child.version);
    try testing.expectEqual(@as(usize, 2), child.dependencies.items.len);
    try testing.expectEqualStrings("2.0.16", child.dependencies.items[0].version.?);
    try testing.expectEqualStrings("2.0.0", child.dependencies.items[1].version.?);
    try testing.expect(child.dependencies.items[1].optional);
    try testing.expectEqualStrings("commons-logging", child.dependencies.items[1].exclusions.items[0].group.?);
}
