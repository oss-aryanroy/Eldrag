const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const iface = @import("interface.zig");
const java_tc = @import("java.zig");
const kotlin_worker = @import("kotlin_worker.zig");
const model = @import("../model/build_model.zig");
const resolver_mod = @import("../deps/resolver.zig");
const cas_mod = @import("../cache/cas.zig");

pub const PluginSet = struct {
    /// Artifacts under `org.jetbrains.kotlin`, published at the compiler's own version.
    artifacts: []const []const u8 = &.{},
    /// `-P` options.
    options: []const []const u8 = &.{},
};

/// The compiler plugins a project's Gradle plugins stand for.
pub fn compilerPlugins(a: Allocator, p: *const model.ProjectConfig) !PluginSet {
    var artifacts: std.ArrayList([]const u8) = .empty;
    var options: std.ArrayList([]const u8) = .empty;
    if (p.hasPlugin(.kotlin_compose) or p.android.compose_enabled) {
        try artifacts.append(a, "kotlin-compose-compiler-plugin-embeddable");
        for (p.kotlin.compose_stability_config_files) |scf| {
            try options.append(a, try std.fmt.allocPrint(a, "plugin:androidx.compose.compiler.plugins.kotlin:stabilityConfigurationPath={s}", .{scf}));
        }
        if (p.kotlin.compose_metrics_dir) |md| {
            try options.append(a, try std.fmt.allocPrint(a, "plugin:androidx.compose.compiler.plugins.kotlin:metricsDestination={s}", .{md}));
        }
        if (p.kotlin.compose_reports_dir) |rd| {
            try options.append(a, try std.fmt.allocPrint(a, "plugin:androidx.compose.compiler.plugins.kotlin:reportsDestination={s}", .{rd}));
        }
    }
    if (p.hasPlugin(.kotlin_serialization)) try artifacts.append(a, "kotlin-serialization-compiler-plugin-embeddable");
    if (p.hasPlugin(.kotlin_parcelize)) try artifacts.append(a, "kotlin-parcelize-compiler");

    const spring = p.hasPlugin(.kotlin_spring);
    if (spring or p.hasPlugin(.kotlin_allopen)) {
        try artifacts.append(a, "kotlin-allopen-compiler-plugin-embeddable");
        if (spring) try options.append(a, "plugin:org.jetbrains.kotlin.allopen:preset=spring");
        for (p.kotlin.all_open_annotations) |name| try options.append(a, try std.fmt.allocPrint(a, "plugin:org.jetbrains.kotlin.allopen:annotation={s}", .{name}));
    }
    const jpa = p.hasPlugin(.kotlin_jpa);
    if (jpa or p.hasPlugin(.kotlin_noarg)) {
        try artifacts.append(a, "kotlin-noarg-compiler-plugin-embeddable");
        if (jpa) try options.append(a, "plugin:org.jetbrains.kotlin.noarg:preset=jpa");
        for (p.kotlin.no_arg_annotations) |name| try options.append(a, try std.fmt.allocPrint(a, "plugin:org.jetbrains.kotlin.noarg:annotation={s}", .{name}));
    }
    return .{ .artifacts = artifacts.items, .options = options.items };
}

/// The plugin jars alone: whatever else they depend on is already on the compiler's own classpath.
pub fn resolvePluginJars(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    cas: ?*cas_mod.CacheStore,
    resolver_options: resolver_mod.ResolveOptions,
    repos: []const model.RepoSpec,
    artifacts: []const []const u8,
    version: []const u8,
) ![]const []const u8 {
    if (artifacts.len == 0) return &.{};
    var client = resolver_mod.Resolver.init(gpa, io, cas, resolver_options);
    defer client.deinit();
    const deps = try a.alloc(model.ExternalDep, artifacts.len);
    for (artifacts, deps) |name, *dep| dep.* = .{ .group = "org.jetbrains.kotlin", .artifact = name, .version = version };
    var result = try client.resolve(deps, repos);
    defer result.deinit();
    const jars = try a.alloc([]const u8, artifacts.len);
    next: for (artifacts, jars) |name, *jar| {
        for (result.artifacts) |art| {
            if (std.mem.eql(u8, art.coord.artifact, name)) {
                jar.* = try a.dupe(u8, art.jar_path);
                continue :next;
            }
        }
        return error.CompilerPluginNotFound;
    }
    return jars;
}

pub const CompileKotlinOptions = struct {
    module_name: []const u8,
    kt_sources: []const []const u8,
    java_sources: []const []const u8 = &.{}, // passed for joint Java+Kotlin symbol visibility
    output_dir: []const u8,
    argfile_path: []const u8,
    classpath: []const []const u8 = &.{},
    jvm_target: ?[]const u8 = null,
    jvm_default: ?[]const u8 = null,
    language_version: ?[]const u8 = null,
    api_version: ?[]const u8 = null,
    all_warnings_as_errors: bool = false,
    explicit_api_mode: ?[]const u8 = null,
    opt_in: []const []const u8 = &.{},
    free_compiler_args: []const []const u8 = &.{},
    multiplatform: bool = false,
    friend_paths: []const []const u8 = &.{},
    plugin_jars: []const []const u8 = &.{},
    plugin_options: []const []const u8 = &.{},
    worker_cache_dir: ?[]const u8 = null,
    env_map: ?*const std.process.Environ.Map = null,
    cwd: []const u8,
};

pub const KtDeclFingerprint = struct {
    hash: [64]u8,
    abi_unsafe: bool,
};

fn isKtAbiUnsafeKeyword(tok: []const u8) bool {
    const kws = [_][]const u8{
        "inline", "const", "sealed", "expect", "actual", "operator", "infix", "value", "annotation",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, tok, kw)) return true;
    }
    return false;
}

/// Computes a declaration-level ABI hash for a Kotlin source file by skipping comments and
/// brace-delimited `fun { ... }` bodies (while keeping expression bodies `= ...` and default
/// parameter expressions hashed). Files containing `inline`, `const`, `sealed`, `expect`,
/// `actual`, `operator`, `infix`, `value`, or `annotation` set `abi_unsafe = true` so edits
/// safely trigger a full module recompile.
pub fn ktDeclarationsFingerprint(src: []const u8) KtDeclFingerprint {
    var h = hash.Hasher.init();
    h.updateTag("eldrag:ktDecl:v1");
    var abi_unsafe = false;
    var pending_fun_body = false;
    var paren_depth: usize = 0;
    var body_brace_depth: usize = 0;

    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        // Skip whitespace
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        // Line comment //
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        // Nested block comment /* ... */
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            var depth: usize = 1;
            while (i < src.len and depth > 0) {
                if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '*') {
                    depth += 1;
                    i += 2;
                } else if (src[i] == '*' and i + 1 < src.len and src[i + 1] == '/') {
                    depth -= 1;
                    i += 2;
                } else {
                    i += 1;
                }
            }
            continue;
        }
        // Triple-quoted raw string """..."""
        if (c == '"' and i + 2 < src.len and src[i + 1] == '"' and src[i + 2] == '"') {
            const start = i;
            i += 3;
            while (i < src.len) {
                if (src[i] == '"' and i + 2 < src.len and src[i + 1] == '"' and src[i + 2] == '"') {
                    i += 3;
                    break;
                }
                i += 1;
            }
            if (body_brace_depth == 0) h.updateStr(src[start..i]);
            continue;
        }
        // Regular string "..." or char literal '...'
        if (c == '"' or c == '\'') {
            const start = i;
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                const ch = src[i];
                i += 1;
                if (ch == c) break;
            }
            if (body_brace_depth == 0) h.updateStr(src[start..i]);
            continue;
        }
        // Inside a skipped function body: only track brace depth
        if (body_brace_depth > 0) {
            if (c == '{') {
                body_brace_depth += 1;
            } else if (c == '}') {
                body_brace_depth -= 1;
            }
            i += 1;
            continue;
        }
        // Identifier / keyword
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
            const tok = src[start..i];
            h.updateStr(tok);
            if (isKtAbiUnsafeKeyword(tok)) abi_unsafe = true;
            if (std.mem.eql(u8, tok, "fun") and paren_depth == 0) {
                pending_fun_body = true;
            }
            continue;
        }
        // Numbers
        if (std.ascii.isDigit(c)) {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_' or src[i] == '.')) : (i += 1) {}
            h.updateStr(src[start..i]);
            continue;
        }
        // Punctuation & body detection
        if (pending_fun_body) {
            if (c == '(') {
                paren_depth += 1;
            } else if (c == ')') {
                if (paren_depth > 0) paren_depth -= 1;
            } else if (paren_depth == 0 and c == '=' and !(i + 1 < src.len and src[i + 1] == '=')) {
                // Expression body (`fun f() = ...`): inferred return type is part of ABI.
                pending_fun_body = false;
            } else if (paren_depth == 0 and c == '{') {
                pending_fun_body = false;
                body_brace_depth = 1;
                h.updateTag("{BODY}");
                i += 1;
                continue;
            } else if (paren_depth == 0 and c == ';') {
                pending_fun_body = false;
            }
        }
        h.updateRaw(src[i .. i + 1]);
        i += 1;
    }

    return .{
        .hash = h.finalHex(),
        .abi_unsafe = abi_unsafe,
    };
}

pub fn compileKotlin(
    gpa: Allocator,
    io: Io,
    java_info: *const iface.JavaToolchain,
    kotlin_info: *const iface.KotlinToolchain,
    opts: CompileKotlinOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !java_tc.CompileOutcome {
    try fs_util.createDirPath(io, opts.output_dir);
    if (opts.kt_sources.len == 0) {
        return .{ .success = true, .output = try gpa.dupe(u8, "") };
    }
    if (kotlin_info.mode == .none) {
        return .{
            .success = false,
            .output = try gpa.dupe(u8, "Kotlin toolchain is not initialized"),
        };
    }

    var arg_buf: std.ArrayList(u8) = .empty;
    defer arg_buf.deinit(gpa);

    try java_tc.appendQuotedArg(&arg_buf, gpa, "-d");
    try java_tc.appendQuotedArg(&arg_buf, gpa, opts.output_dir);
    try java_tc.appendQuotedArg(&arg_buf, gpa, "-module-name");
    try java_tc.appendQuotedArg(&arg_buf, gpa, opts.module_name);

    if (opts.jvm_target) |jt| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-jvm-target");
        try java_tc.appendQuotedArg(&arg_buf, gpa, jt);
    }
    if (opts.jvm_default) |jd| {
        const jd_flag = try std.fmt.allocPrint(gpa, "-jvm-default={s}", .{jd});
        defer gpa.free(jd_flag);
        try java_tc.appendQuotedArg(&arg_buf, gpa, jd_flag);
    }
    if (opts.language_version) |lv| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-language-version");
        try java_tc.appendQuotedArg(&arg_buf, gpa, lv);
    }
    if (opts.api_version) |av| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-api-version");
        try java_tc.appendQuotedArg(&arg_buf, gpa, av);
    }
    if (opts.all_warnings_as_errors) {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-Werror");
    }
    if (opts.explicit_api_mode) |ea| {
        const ea_flag = try std.fmt.allocPrint(gpa, "-Xexplicit-api={s}", .{ea});
        defer gpa.free(ea_flag);
        try java_tc.appendQuotedArg(&arg_buf, gpa, ea_flag);
    }
    for (opts.opt_in) |oi| {
        const oi_flag = try std.fmt.allocPrint(gpa, "-opt-in={s}", .{oi});
        defer gpa.free(oi_flag);
        try java_tc.appendQuotedArg(&arg_buf, gpa, oi_flag);
    }
    if (opts.multiplatform) {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-Xmulti-platform");
    }
    for (opts.free_compiler_args) |fa| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, fa);
    }
    if (opts.friend_paths.len > 0) {
        const joined_friends = try std.mem.join(gpa, ",", opts.friend_paths);
        defer gpa.free(joined_friends);
        const fp_flag = try std.fmt.allocPrint(gpa, "-Xfriend-paths={s}", .{joined_friends});
        defer gpa.free(fp_flag);
        try java_tc.appendQuotedArg(&arg_buf, gpa, fp_flag);
    }

    // Build classpath; include kotlin-stdlib if not already explicitly provided
    var cp_list: std.ArrayList([]const u8) = .empty;
    defer cp_list.deinit(gpa);
    var has_stdlib = false;
    for (opts.classpath) |entry| {
        try cp_list.append(gpa, entry);
        if (std.mem.indexOf(u8, entry, "kotlin-stdlib") != null) has_stdlib = true;
    }
    if (!has_stdlib) {
        if (kotlin_info.stdlib_jar) |sj| {
            try cp_list.append(gpa, sj);
            has_stdlib = true;
        }
    }

    if (has_stdlib) {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-no-stdlib");
    }
    if (cp_list.items.len > 0) {
        const cp = try std.mem.join(gpa, fs_util.classpath_sep, cp_list.items);
        defer gpa.free(cp);
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-classpath");
        try java_tc.appendQuotedArg(&arg_buf, gpa, cp);
    }

    for (opts.plugin_jars) |pj| {
        const xp = try std.fmt.allocPrint(gpa, "-Xplugin={s}", .{pj});
        defer gpa.free(xp);
        try java_tc.appendQuotedArg(&arg_buf, gpa, xp);
    }
    for (opts.plugin_options) |po| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, "-P");
        try java_tc.appendQuotedArg(&arg_buf, gpa, po);
    }

    for (opts.kt_sources) |sf| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, sf);
    }
    // Pass joint Java sources so Kotlin code can resolve symbols declared in sibling .java files
    for (opts.java_sources) |jf| {
        try java_tc.appendQuotedArg(&arg_buf, gpa, jf);
    }

    try fs_util.writeFileAtomic(gpa, io, opts.argfile_path, arg_buf.items);

    if (opts.worker_cache_dir) |wcache| {
        if (try kotlin_worker.tryCompileViaWorker(gpa, io, java_info, kotlin_info, opts.argfile_path, wcache, null, opts.env_map, build_metrics)) |outcome| {
            return outcome;
        }
    }

    const at_arg = try std.fmt.allocPrint(gpa, "@{s}", .{opts.argfile_path});
    defer gpa.free(at_arg);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var joined_compiler_cp: ?[]u8 = null;
    defer if (joined_compiler_cp) |jc| gpa.free(jc);

    switch (kotlin_info.mode) {
        .cli_kotlinc => {
            try argv.appendSlice(gpa, &.{ kotlin_info.kotlinc_path.?, at_arg });
        },
        .maven_embeddable => {
            joined_compiler_cp = try std.mem.join(gpa, fs_util.classpath_sep, kotlin_info.compiler_cp);
            try argv.appendSlice(gpa, &.{
                java_info.java_path,
                "-Xmx2048m",
                "-cp",
                joined_compiler_cp.?,
                "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler",
                at_arg,
            });
        },
        .none => unreachable,
    }

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = opts.cwd },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }

    return .{
        .success = res.term.success(),
        .output = try java_tc.joinOutput(gpa, res.stdout, res.stderr),
    };
}

test "compileKotlin compiles Kotlin source when local kotlinc is available" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const bundled = "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc";
    if (!fs_util.fileExists(io, bundled)) return;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const kt_src = try fs_util.path.join(gpa, &.{ base, "src", "Greet.kt" });
    defer gpa.free(kt_src);
    try fs_util.writeFileAtomic(gpa, io, kt_src,
        \\package demo
        \\fun greet(who: String): String = "Hello, $who!"
    );

    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();
    try reg.ensureKotlin(.{}, null);

    const out_dir = try fs_util.path.join(gpa, &.{ base, "classes" });
    defer gpa.free(out_dir);
    const argfile = try fs_util.path.join(gpa, &.{ base, "kotlinc.args" });
    defer gpa.free(argfile);

    const cres = try compileKotlin(gpa, io, &reg.java, &reg.kotlin, .{
        .module_name = "demo",
        .kt_sources = &.{kt_src},
        .output_dir = out_dir,
        .argfile_path = argfile,
        .jvm_target = "21",
        .cwd = base,
    }, null);
    defer gpa.free(cres.output);
    try testing.expect(cres.success);

    const class_file = try fs_util.path.join(gpa, &.{ out_dir, "demo", "GreetKt.class" });
    defer gpa.free(class_file);
    try testing.expect(fs_util.fileExists(io, class_file));
}

test "ktDeclarationsFingerprint ignores fun body edits and detects ABI or unsafe keywords" {
    const testing = std.testing;
    const f1 = ktDeclarationsFingerprint(
        \\package demo
        \\class Calc {
        \\    fun add(a: Int, b: Int): Int {
        \\        val s = a + b
        \\        return s
        \\    }
        \\}
    );
    const f2 = ktDeclarationsFingerprint(
        \\package demo
        \\// comment changed
        \\class Calc {
        \\    fun add(a: Int, b: Int): Int {
        \\        /* nested /* comment */ */
        \\        return a + b + 0
        \\    }
        \\}
    );
    const f_sig = ktDeclarationsFingerprint(
        \\package demo
        \\class Calc {
        \\    fun add(a: Long, b: Int): Long {
        \\        return a + b
        \\    }
        \\}
    );
    const f_expr1 = ktDeclarationsFingerprint("package demo\nfun v() = 1\n");
    const f_expr2 = ktDeclarationsFingerprint("package demo\nfun v() = \"one\"\n");
    const f_inline = ktDeclarationsFingerprint("package demo\ninline fun run(x: () -> Unit) { x() }\n");
    const f_const = ktDeclarationsFingerprint("package demo\nconst val X = 42\n");

    try testing.expect(!f1.abi_unsafe);
    try testing.expectEqualStrings(&f1.hash, &f2.hash);
    try testing.expect(!std.mem.eql(u8, &f1.hash, &f_sig.hash));
    try testing.expect(!std.mem.eql(u8, &f_expr1.hash, &f_expr2.hash));
    try testing.expect(f_inline.abi_unsafe);
    try testing.expect(f_const.abi_unsafe);
}
