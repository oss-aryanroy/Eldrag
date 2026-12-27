//! Native SQLDelight codegen driver.
//! Resolves `app.cash.sqldelight:gradle-plugin`, `compiler-env`, and the SQLite dialect JAR
//! via Eldrag's Maven/Gradle metadata resolver, then runs a tiny reflective Java driver
//! (`EldragSqlDelightRunner`) to emit Kotlin sources with zero Gradle invocation.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const ephemeral = @import("../ephemeral.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const resolver_mod = @import("../deps/resolver.zig");
const iface = @import("../toolchain/interface.zig");
const task_cache = @import("task_cache.zig");

pub const default_version = "2.4.1";

const runner_java_source =
    \\import java.io.File;
    \\import java.lang.reflect.Constructor;
    \\import java.lang.reflect.InvocationHandler;
    \\import java.lang.reflect.Method;
    \\import java.lang.reflect.Proxy;
    \\import java.util.ArrayList;
    \\import java.util.Collections;
    \\import java.util.LinkedHashSet;
    \\import java.util.List;
    \\import java.util.ServiceLoader;
    \\import java.util.Set;
    \\
    \\public final class EldragSqlDelightRunner {
    \\    private static Object handleObjectMethod(Object proxy, Method m, Object[] args, String label) {
    \\        String n = m.getName();
    \\        if ("toString".equals(n)) return label;
    \\        if ("hashCode".equals(n)) return System.identityHashCode(proxy);
    \\        if ("equals".equals(n)) return proxy == (args != null && args.length > 0 ? args[0] : null);
    \\        return null;
    \\    }
    \\
    \\    private static void deleteRec(File f) {
    \\        if (!f.exists()) return;
    \\        File[] kids = f.listFiles();
    \\        if (kids != null) {
    \\            for (File k : kids) deleteRec(k);
    \\        }
    \\        f.delete();
    \\    }
    \\
    \\    private static Class<?> loadOptional(String name) {
    \\        try {
    \\            return Class.forName(name);
    \\        } catch (ClassNotFoundException e) {
    \\            return null;
    \\        }
    \\    }
    \\
    \\    @SuppressWarnings("unchecked")
    \\    public static void main(String[] args) throws Exception {
    \\        if (args.length < 9) {
    \\            System.err.println("usage: EldragSqlDelightRunner <pkg> <className> <module> <outDir> <deriveSchema> <async> <treatNull> <expandStar> <srcDir>...");
    \\            System.exit(2);
    \\        }
    \\        final String packageName = args[0];
    \\        final String className = args[1];
    \\        final String moduleName = args[2];
    \\        final File outDir = new File(args[3]);
    \\        final boolean deriveSchema = Boolean.parseBoolean(args[4]);
    \\        final boolean generateAsync = Boolean.parseBoolean(args[5]);
    \\        final boolean treatNull = Boolean.parseBoolean(args[6]);
    \\        final boolean expandStar = Boolean.parseBoolean(args[7]);
    \\        final List<File> srcFiles = new ArrayList<>();
    \\        for (int i = 8; i < args.length; i++) {
    \\            File d = new File(args[i]);
    \\            if (d.exists()) srcFiles.add(d);
    \\        }
    \\        if (srcFiles.isEmpty()) return;
    \\
    \\        deleteRec(outDir);
    \\        outDir.mkdirs();
    \\
    \\        ClassLoader cl = EldragSqlDelightRunner.class.getClassLoader();
    \\        Class<?> dialectCls = Class.forName("app.cash.sqldelight.dialect.api.SqlDelightDialect");
    \\        Object dialect = ServiceLoader.load(dialectCls, cl).iterator().next();
    \\
    \\        Class<?> sfCls = Class.forName("app.cash.sqldelight.core.SqlDelightSourceFolder");
    \\        final Set<Object> sourceFolders = new LinkedHashSet<>();
    \\        for (final File sf : srcFiles) {
    \\            Object folderProxy = Proxy.newProxyInstance(cl, new Class<?>[]{sfCls}, new InvocationHandler() {
    \\                @Override public Object invoke(Object proxy, Method m, Object[] a) {
    \\                    if (m.getDeclaringClass() == Object.class) return handleObjectMethod(proxy, m, a, sf.getPath());
    \\                    String n = m.getName();
    \\                    if ("getFolder".equals(n)) return sf;
    \\                    if ("getDependency".equals(n)) return Boolean.FALSE;
    \\                    return null;
    \\                }
    \\            });
    \\            sourceFolders.add(folderProxy);
    \\        }
    \\
    \\        Class<?> unitCls = Class.forName("app.cash.sqldelight.core.SqlDelightCompilationUnit");
    \\        final Object unitProxy = Proxy.newProxyInstance(cl, new Class<?>[]{unitCls}, new InvocationHandler() {
    \\            @Override public Object invoke(Object proxy, Method m, Object[] a) {
    \\                if (m.getDeclaringClass() == Object.class) return handleObjectMethod(proxy, m, a, "SqlDelightUnit(main)");
    \\                String n = m.getName();
    \\                if ("getName".equals(n)) return "main";
    \\                if ("getSourceFolders".equals(n)) return sourceFolders;
    \\                if ("getOutputDirectoryFile".equals(n)) return outDir;
    \\                return null;
    \\            }
    \\        });
    \\
    \\        Class<?> optsCls = loadOptional("app.cash.sqldelight.core.SqlDelightDatabaseOptions");
    \\        Class<?> propsCls = loadOptional("app.cash.sqldelight.core.SqlDelightDatabaseProperties");
    \\        List<Class<?>> dbIfaces = new ArrayList<>();
    \\        if (optsCls != null) dbIfaces.add(optsCls);
    \\        if (propsCls != null) dbIfaces.add(propsCls);
    \\        final File rootDir = srcFiles.get(0);
    \\        Object dbProxy = Proxy.newProxyInstance(cl, dbIfaces.toArray(new Class<?>[0]), new InvocationHandler() {
    \\            @Override public Object invoke(Object proxy, Method m, Object[] a) {
    \\                if (m.getDeclaringClass() == Object.class) return handleObjectMethod(proxy, m, a, className);
    \\                String n = m.getName();
    \\                if ("getPackageName".equals(n)) return packageName;
    \\                if ("getClassName".equals(n)) return className;
    \\                if ("getDependencies".equals(n)) return Collections.emptyList();
    \\                if ("getDeriveSchemaFromMigrations".equals(n)) return deriveSchema;
    \\                if ("getTreatNullAsUnknownForEquality".equals(n)) return treatNull;
    \\                if ("getGenerateAsync".equals(n)) return generateAsync;
    \\                if ("getExpandSelectStar".equals(n)) return expandStar;
    \\                if ("getCodegenExcludedColumns".equals(n)) return Collections.emptySet();
    \\                if ("getCompilationUnits".equals(n)) return Collections.singletonList(unitProxy);
    \\                if ("getRootDirectory".equals(n)) return rootDir;
    \\                return null;
    \\            }
    \\        });
    \\
    \\        Class<?> envCls = Class.forName("app.cash.sqldelight.core.SqlDelightEnvironment");
    \\        Constructor<?> chosen = null;
    \\        for (Constructor<?> c : envCls.getConstructors()) {
    \\            Class<?>[] pt = c.getParameterTypes();
    \\            if (pt.length < 5) continue;
    \\            if (pt[pt.length - 1].getName().endsWith("DefaultConstructorMarker")) continue;
    \\            boolean firstOk = (optsCls != null && pt[0].equals(optsCls)) || (propsCls != null && pt[0].equals(propsCls));
    \\            if (firstOk && pt[1].equals(unitCls) && pt[2].equals(boolean.class) && pt[3].equals(dialectCls) && pt[4].equals(String.class)) {
    \\                if (chosen == null || pt.length > chosen.getParameterTypes().length) chosen = c;
    \\            }
    \\        }
    \\        if (chosen == null) {
    \\            System.err.println("incompatible SqlDelightEnvironment constructor signatures");
    \\            System.exit(1);
    \\        }
    \\        Class<?>[] pt = chosen.getParameterTypes();
    \\        Object[] ctorArgs = new Object[pt.length];
    \\        ctorArgs[0] = dbProxy;
    \\        ctorArgs[1] = unitProxy;
    \\        ctorArgs[2] = Boolean.FALSE;
    \\        ctorArgs[3] = dialect;
    \\        ctorArgs[4] = moduleName;
    \\        for (int i = 5; i < pt.length; i++) {
    \\            if (Set.class.isAssignableFrom(pt[i])) ctorArgs[i] = Collections.emptySet();
    \\            else if (List.class.isAssignableFrom(pt[i])) ctorArgs[i] = (i == 6) ? srcFiles : Collections.emptyList();
    \\            else ctorArgs[i] = null;
    \\        }
    \\        Object env = chosen.newInstance(ctorArgs);
    \\
    \\        Class<?> fn1Cls = Class.forName("kotlin.jvm.functions.Function1");
    \\        final Object unitInstance = Class.forName("kotlin.Unit").getField("INSTANCE").get(null);
    \\        Object loggerProxy = Proxy.newProxyInstance(cl, new Class<?>[]{fn1Cls}, new InvocationHandler() {
    \\            @Override public Object invoke(Object proxy, Method m, Object[] a) {
    \\                if (m.getDeclaringClass() == Object.class) return handleObjectMethod(proxy, m, a, "sqldelight-logger");
    \\                return unitInstance;
    \\            }
    \\        });
    \\
    \\        Method gen = envCls.getMethod("generateSqlDelightFiles", fn1Cls);
    \\        Object status = gen.invoke(env, loggerProxy);
    \\        if (status != null && status.getClass().getName().endsWith("$Failure")) {
    \\            Method getErrors = status.getClass().getMethod("getErrors");
    \\            List<?> errs = (List<?>) getErrors.invoke(status);
    \\            for (Object e : errs) System.err.println(String.valueOf(e));
    \\            System.exit(1);
    \\        }
    \\    }
    \\}
    \\
;

var compile_mutex: Io.Mutex = .init;

pub const GenerateOptions = struct {
    module_name: []const u8,
    module_dir: []const u8,
    sqldelight_version: ?[]const u8 = null,
    databases: []const model.SqlDelightDatabaseSpec,
    out_root_dir: []const u8,
    java_info: *const iface.JavaToolchain,
    storage_mode: ephemeral.StorageMode = .persistent_cas,
    cas: ?*cas_mod.CacheStore = null,
    task_cas: ?*cas_mod.CacheStore = null,
    deps_scratch_dir: []const u8,
    repos: []const model.RepoSpec = &.{},
    local_m2_dir: ?[]const u8 = null,
    offline: bool = false,
    max_jobs: usize = 0,
    build_metrics: ?*metrics.BuildMetrics = null,
};

pub const GenerateResult = struct {
    out_dirs: []const []const u8,
    all_cached: bool,
    error_msg: ?[]u8 = null,
};

fn ensureRunnerClassDir(
    gpa: Allocator,
    io: Io,
    java_info: *const iface.JavaToolchain,
    cache_root: []const u8,
) ![]u8 {
    compile_mutex.lockUncancelable(io);
    defer compile_mutex.unlock(io);

    const cls_dir = try std.fmt.allocPrint(gpa, "{s}/sqldelight-runner/cls_jdk{d}", .{ cache_root, java_info.major });
    errdefer gpa.free(cls_dir);
    const cls_file = try fs_util.path.join(gpa, &.{ cls_dir, "EldragSqlDelightRunner.class" });
    defer gpa.free(cls_file);
    if (fs_util.fileExists(io, cls_file)) return cls_dir;

    try fs_util.createDirPath(io, cls_dir);
    var rand_b: [4]u8 = undefined;
    io.random(&rand_b);
    const tag = std.fmt.bytesToHex(rand_b, .lower);
    const stage_dir = try std.fmt.allocPrint(gpa, "{s}/sqldelight-runner/tmp_{s}", .{ cache_root, tag });
    defer {
        fs_util.deleteTreeIfExists(io, stage_dir) catch {};
        gpa.free(stage_dir);
    }
    try fs_util.createDirPath(io, stage_dir);

    const src_p = try fs_util.path.join(gpa, &.{ stage_dir, "EldragSqlDelightRunner.java" });
    defer gpa.free(src_p);
    try fs_util.writeFileAtomic(gpa, io, src_p, runner_java_source);

    const res = try std.process.run(gpa, io, .{
        .argv = &.{ java_info.javac_path, "-d", stage_dir, src_p },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    if (!res.term.success()) return error.SqlDelightRunnerCompileFailed;

    const files = try fs_util.collectFilesSorted(gpa, io, stage_dir, ".class");
    defer fs_util.freeStringList(gpa, files);
    for (files) |rel| {
        const src = try fs_util.path.join(gpa, &.{ stage_dir, rel });
        defer gpa.free(src);
        const dst = try fs_util.path.join(gpa, &.{ cls_dir, rel });
        defer gpa.free(dst);
        Io.Dir.renameAbsolute(src, dst, io) catch {
            if (!fs_util.fileExists(io, dst)) return error.SqlDelightRunnerCompileFailed;
        };
    }
    return cls_dir;
}

fn unzipInto(io: Io, zip_path: []const u8, dest_dir: []const u8) !void {
    try fs_util.createDirPath(io, dest_dir);
    var dest = try fs_util.openDir(io, dest_dir, .{ .iterate = true });
    defer dest.close(io);

    var file = try fs_util.openFile(io, zip_path, .{});
    defer file.close(io);
    var read_buf: [16384]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    try std.zip.extract(dest, &reader, .{ .allow_backslashes = true });
}

fn computeDbCacheKey(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    version: []const u8,
    dialect_coord: []const u8,
    spec: model.SqlDelightDatabaseSpec,
    src_dirs: []const []const u8,
) ![64]u8 {
    var h = hash.Hasher.init();
    h.updateTag("android:sqldelight:v1");
    h.updateStr(version);
    h.updateStr(dialect_coord);
    h.updateStr(spec.name);
    h.updateStr(spec.package_name);
    h.updateInt(u8, if (spec.derive_schema_from_migrations) 1 else 0);
    h.updateInt(u8, if (spec.generate_async) 1 else 0);
    h.updateInt(u8, if (spec.treat_null_as_unknown_for_equality) 1 else 0);
    h.updateInt(u8, if (spec.expand_select_star) 1 else 0);
    const exts = [_][]const u8{ ".sq", ".sqm" };
    for (src_dirs) |sd| {
        try task_cache.hashDirTreeFiltered(gpa, io, &h, sd, sd, &exts, &.{}, &.{});
    }
    _ = a;
    return h.finalHex();
}

pub fn generateDatabases(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    opts: GenerateOptions,
) !GenerateResult {
    var out_dirs: std.ArrayList([]const u8) = .empty;
    if (opts.databases.len == 0) {
        return .{ .out_dirs = &.{}, .all_cached = true };
    }

    const version = opts.sqldelight_version orelse default_version;
    const runner_cache_root = if (opts.storage_mode == .persistent_cas and opts.cas != null)
        opts.cas.?.root_dir
    else
        opts.deps_scratch_dir;
    var runner_cls_dir: ?[]u8 = null;
    defer if (runner_cls_dir) |rc| gpa.free(rc);

    var repos: std.ArrayList(model.RepoSpec) = .empty;
    for (opts.repos) |r| try repos.append(a, r);
    try repos.append(a, model.RepoSpec.google());
    try repos.append(a, model.RepoSpec.mavenCentral());

    var all_cached = true;
    const sq_exts = [_][]const u8{ ".sq", ".sqm" };

    for (opts.databases) |spec| {
        var src_dirs: std.ArrayList([]const u8) = .empty;
        if (spec.src_dirs.len == 0) {
            const def_dir = try fs_util.path.join(a, &.{ opts.module_dir, "src", "main", "sqldelight" });
            if (fs_util.dirExists(io, def_dir)) try src_dirs.append(a, def_dir);
        } else {
            for (spec.src_dirs) |sd| {
                const resolved = try fs_util.resolvePath(a, opts.module_dir, sd);
                if (fs_util.dirExists(io, resolved)) try src_dirs.append(a, resolved);
            }
        }
        if (src_dirs.items.len == 0) continue;

        var total_sq_files: usize = 0;
        for (src_dirs.items) |sd| {
            const found = try task_cache.collectFilesFilteredSorted(gpa, io, sd, &sq_exts, &.{}, &.{});
            defer fs_util.freeStringList(gpa, found);
            total_sq_files += found.len;
        }
        if (total_sq_files == 0) continue;

        const dialect_coord = spec.dialect orelse try std.fmt.allocPrint(a, "app.cash.sqldelight:sqlite-3-18-dialect:{s}", .{version});
        const out_dir = try fs_util.path.join(a, &.{ opts.out_root_dir, spec.name });
        const cache_key = try computeDbCacheKey(a, gpa, io, version, dialect_coord, spec, src_dirs.items);

        if (opts.task_cas) |tcas| {
            if (try task_cache.restoreCachedJar(tcas, gpa, &cache_key)) |hit_val| {
                var hit = hit_val;
                defer hit.deinit(gpa);
                try fs_util.deleteTreeIfExists(io, out_dir);
                try unzipInto(io, hit.jar_path, out_dir);
                try out_dirs.append(a, out_dir);
                continue;
            }
        }
        all_cached = false;

        if (runner_cls_dir == null) {
            runner_cls_dir = try ensureRunnerClassDir(gpa, io, opts.java_info, runner_cache_root);
        }

        const intellij_excl = model.Exclusion{ .group = "com.jetbrains.intellij.platform", .module = "*" };
        const gradle_plugin_excls = [_]model.Exclusion{
            .{ .group = "org.jetbrains.kotlin", .module = "kotlin-gradle-plugin" },
            .{ .group = "org.jetbrains.kotlin", .module = "kotlin-gradle-plugin-api" },
            .{ .group = "com.android.tools.build", .module = "*" },
            intellij_excl,
        };
        const dialect_excls = [_]model.Exclusion{intellij_excl};

        var dialect_dep = model.parseCoordSpec(a, dialect_coord) catch model.ExternalDep{
            .group = "app.cash.sqldelight",
            .artifact = "sqlite-3-18-dialect",
            .version = version,
        };
        dialect_dep.exclusions = &dialect_excls;

        const roots = [_]model.ExternalDep{
            .{
                .group = "app.cash.sqldelight",
                .artifact = "gradle-plugin",
                .version = version,
                .exclusions = &gradle_plugin_excls,
            },
            .{
                .group = "app.cash.sqldelight",
                .artifact = "compiler-env",
                .version = version,
                .exclusions = &dialect_excls,
            },
            dialect_dep,
        };

        const active_cas: ?*cas_mod.CacheStore = if (opts.storage_mode == .ephemeral) null else opts.cas;
        const eph_dir: ?[]const u8 = if (opts.storage_mode == .ephemeral) opts.deps_scratch_dir else null;
        var res = resolver_mod.Resolver.init(gpa, io, active_cas, .{
            .offline = opts.offline,
            .local_m2_dir = opts.local_m2_dir,
            .ephemeral_dir = eph_dir,
            .android_build_type = null,
            .max_concurrency = if (opts.max_jobs > 0) opts.max_jobs else 16,
        });
        defer res.deinit();
        if (opts.build_metrics) |m| res.setMetrics(m);

        var resolved = try res.resolve(&roots, repos.items);
        defer resolved.deinit();

        var cp_entries: std.ArrayList([]const u8) = .empty;
        try cp_entries.append(a, runner_cls_dir.?);
        for (resolved.artifacts) |art| {
            if (std.mem.endsWith(u8, art.jar_path, ".jar")) {
                try cp_entries.append(a, try a.dupe(u8, art.jar_path));
            }
        }
        const cp_str = try std.mem.join(a, fs_util.classpath_sep, cp_entries.items);

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            opts.java_info.java_path,
            "-Xmx1024m",
            "-cp",
            cp_str,
            "EldragSqlDelightRunner",
            spec.package_name,
            spec.name,
            opts.module_name,
            out_dir,
            if (spec.derive_schema_from_migrations) "true" else "false",
            if (spec.generate_async) "true" else "false",
            if (spec.treat_null_as_unknown_for_equality) "true" else "false",
            if (spec.expand_select_star) "true" else "false",
        });
        for (src_dirs.items) |sd| try argv.append(a, sd);

        if (opts.build_metrics) |m| m.recordProcessSpawn();
        const run_res = try std.process.run(gpa, io, .{
            .argv = argv.items,
            .cwd = .{ .path = opts.module_dir },
        });
        defer {
            gpa.free(run_res.stdout);
            gpa.free(run_res.stderr);
        }
        if (!run_res.term.success()) {
            return .{
                .out_dirs = out_dirs.items,
                .all_cached = false,
                .error_msg = try std.fmt.allocPrint(gpa, "{s}{s}", .{ run_res.stdout, run_res.stderr }),
            };
        }

        if (opts.task_cas) |tcas| {
            const tmp_zip = try fs_util.path.join(a, &.{ opts.out_root_dir, try std.fmt.allocPrint(a, "{s}.zip", .{spec.name}) });
            const task_lbl = try std.fmt.allocPrint(a, ":{s}:sqldelight:{s}", .{ opts.module_name, spec.name });
            if (try task_cache.storeClassDirAsJar(tcas, gpa, io, task_lbl, &cache_key, out_dir, tmp_zip)) |stored_val| {
                var stored = stored_val;
                stored.deinit(gpa);
            }
        }
        try out_dirs.append(a, out_dir);
    }

    return .{ .out_dirs = out_dirs.items, .all_cached = all_cached };
}
