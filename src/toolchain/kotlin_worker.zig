const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const iface = @import("interface.zig");
const java_tc = @import("java.zig");

const default_idle_timeout_ms: u64 = 45_000;
var compile_mutex: Io.Mutex = .init;

/// Pure-Java loopback worker using reflection so it compiles with plain `javac` and has
/// zero compile-time Kotlin dependency. Automatically shuts down after `idleTimeoutMs`
/// so idle RAM returns to 0 MiB.
const worker_java_source =
    \\import java.io.*;
    \\import java.lang.reflect.*;
    \\import java.net.*;
    \\import java.nio.charset.StandardCharsets;
    \\import java.nio.file.*;
    \\
    \\public final class EldragKotlinWorker {
    \\    private static final Object COMPILE_LOCK = new Object();
    \\    private static Object compilerInstance = null;
    \\    private static Method execMethod = null;
    \\
    \\    private static synchronized void ensureCompiler() throws Exception {
    \\        if (execMethod != null) return;
    \\        Class<?> cls = Class.forName("org.jetbrains.kotlin.cli.jvm.K2JVMCompiler");
    \\        compilerInstance = cls.getDeclaredConstructor().newInstance();
    \\        execMethod = cls.getMethod("exec", PrintStream.class, String[].class);
    \\    }
    \\
    \\    private static void removeIfOwned(Path jsonPath, String token) {
    \\        try {
    \\            if (Files.exists(jsonPath)) {
    \\                String txt = new String(Files.readAllBytes(jsonPath), StandardCharsets.UTF_8);
    \\                if (txt.contains("\"" + token + "\"")) {
    \\                    Files.deleteIfExists(jsonPath);
    \\                }
    \\            }
    \\        } catch (Throwable ignored) {}
    \\    }
    \\
    \\    private static void writeState(Path jsonPath, int port, String token) throws IOException {
    \\        Path parent = jsonPath.getParent();
    \\        if (parent != null) Files.createDirectories(parent);
    \\        Path tmp = Paths.get(jsonPath.toString() + ".tmp." + System.nanoTime());
    \\        String body = "{\"port\":" + port + ",\"token\":\"" + token + "\"}\n";
    \\        Files.write(tmp, body.getBytes(StandardCharsets.UTF_8));
    \\        try {
    \\            Files.move(tmp, jsonPath, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
    \\        } catch (AtomicMoveNotSupportedException e) {
    \\            Files.move(tmp, jsonPath, StandardCopyOption.REPLACE_EXISTING);
    \\        }
    \\    }
    \\
    \\    private static void writeReply(OutputStream out, int code, byte[] bytes) throws IOException {
    \\        String header = code + "\n" + bytes.length + "\n";
    \\        out.write(header.getBytes(StandardCharsets.UTF_8));
    \\        if (bytes.length > 0) out.write(bytes);
    \\        out.flush();
    \\    }
    \\
    \\    public static void main(String[] args) throws Exception {
    \\        if (args.length < 3) System.exit(2);
    \\        Path jsonPath = Paths.get(args[0]);
    \\        String token = args[1];
    \\        int idleMs = Integer.parseInt(args[2]);
    \\        if (idleMs < 1000) idleMs = 1000;
    \\
    \\        try (ServerSocket server = new ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))) {
    \\            server.setSoTimeout(idleMs);
    \\            writeState(jsonPath, server.getLocalPort(), token);
    \\            try {
    \\                while (true) {
    \\                    Socket sock;
    \\                    try {
    \\                        sock = server.accept();
    \\                    } catch (SocketTimeoutException timeout) {
    \\                        break;
    \\                    }
    \\                    try (Socket s = sock) {
    \\                        s.setSoTimeout(120_000);
    \\                        BufferedReader br = new BufferedReader(new InputStreamReader(s.getInputStream(), StandardCharsets.UTF_8));
    \\                        OutputStream out = s.getOutputStream();
    \\                        String tokLine = br.readLine();
    \\                        if (tokLine == null || !token.equals(tokLine)) {
    \\                            continue;
    \\                        }
    \\                        String cmd = br.readLine();
    \\                        if (cmd == null) continue;
    \\                        if (cmd.equals("SHUTDOWN")) {
    \\                            writeReply(out, 0, new byte[0]);
    \\                            break;
    \\                        }
    \\                        if (!cmd.startsWith("COMPILE\t")) {
    \\                            writeReply(out, 2, "unknown command\n".getBytes(StandardCharsets.UTF_8));
    \\                            continue;
    \\                        }
    \\                        String argfile = cmd.substring("COMPILE\t".length());
    \\                        ByteArrayOutputStream baos = new ByteArrayOutputStream();
    \\                        int exitCode;
    \\                        synchronized (COMPILE_LOCK) {
    \\                            try (PrintStream ps = new PrintStream(baos, true, "UTF-8")) {
    \\                                ensureCompiler();
    \\                                Object res = execMethod.invoke(compilerInstance, ps, new String[]{"@" + argfile});
    \\                                Method getCode = res.getClass().getMethod("getCode");
    \\                                exitCode = ((Integer) getCode.invoke(res)).intValue();
    \\                            } catch (Throwable t) {
    \\                                ByteArrayOutputStream errBuf = new ByteArrayOutputStream();
    \\                                t.printStackTrace(new PrintStream(errBuf, true, "UTF-8"));
    \\                                baos.write(errBuf.toByteArray());
    \\                                exitCode = 1;
    \\                            }
    \\                        }
    \\                        writeReply(out, exitCode, baos.toByteArray());
    \\                    } catch (Throwable ignored) {}
    \\                }
    \\            } finally {
    \\                removeIfOwned(jsonPath, token);
    \\            }
    \\        }
    \\    }
    \\}
    \\
;

const WorkerState = struct {
    port: u16,
    token: []const u8,
};

fn workerDisabled(env_map: ?*const std.process.Environ.Map) bool {
    const em = env_map orelse return false;
    if (em.get("ELDRAG_KOTLIN_WORKER")) |v| {
        return std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false");
    }
    return false;
}

fn effectiveIdleTimeoutMs(override_ms: ?u64, env_map: ?*const std.process.Environ.Map) u64 {
    if (override_ms) |ms| return @max(@as(u64, 1000), ms);
    if (env_map) |em| {
        if (em.get("ELDRAG_KOTLIN_WORKER_IDLE_MS")) |v| {
            if (std.fmt.parseInt(u64, v, 10) catch null) |parsed| {
                return @max(@as(u64, 1000), parsed);
            }
        }
    }
    return default_idle_timeout_ms;
}

fn resolveCompilerClasspath(
    a: Allocator,
    io: Io,
    kotlin_info: *const iface.KotlinToolchain,
) !?[]const u8 {
    switch (kotlin_info.mode) {
        .maven_embeddable => {
            if (kotlin_info.compiler_cp.len == 0) return null;
            return try std.mem.join(a, fs_util.classpath_sep, kotlin_info.compiler_cp);
        },
        .cli_kotlinc => {
            const kp = kotlin_info.kotlinc_path orelse return null;
            const bin_dir = fs_util.path.dirname(kp) orelse return null;
            const home_dir = fs_util.path.dirname(bin_dir) orelse return null;
            const compiler_jar = try fs_util.path.join(a, &.{ home_dir, "lib", "kotlin-compiler.jar" });
            if (!fs_util.fileExists(io, compiler_jar)) return null;
            return compiler_jar;
        },
        .none => return null,
    }
}

fn ensureWorkerClassDir(
    gpa: Allocator,
    io: Io,
    java_info: *const iface.JavaToolchain,
    worker_cache_dir: []const u8,
) ![]u8 {
    compile_mutex.lockUncancelable(io);
    defer compile_mutex.unlock(io);

    const cls_dir = try std.fmt.allocPrint(gpa, "{s}/kotlin-worker/cls_jdk{d}", .{ worker_cache_dir, java_info.major });
    errdefer gpa.free(cls_dir);
    const cls_file = try fs_util.path.join(gpa, &.{ cls_dir, "EldragKotlinWorker.class" });
    defer gpa.free(cls_file);
    if (fs_util.fileExists(io, cls_file)) return cls_dir;

    try fs_util.createDirPath(io, cls_dir);
    var rand_b: [4]u8 = undefined;
    io.random(&rand_b);
    const tag = std.fmt.bytesToHex(rand_b, .lower);
    const stage_dir = try std.fmt.allocPrint(gpa, "{s}/kotlin-worker/tmp_{s}", .{ worker_cache_dir, tag });
    defer {
        fs_util.deleteTreeIfExists(io, stage_dir) catch {};
        gpa.free(stage_dir);
    }
    try fs_util.createDirPath(io, stage_dir);

    const src_p = try fs_util.path.join(gpa, &.{ stage_dir, "EldragKotlinWorker.java" });
    defer gpa.free(src_p);
    try fs_util.writeFileAtomic(gpa, io, src_p, worker_java_source);

    const res = try std.process.run(gpa, io, .{
        .argv = &.{ java_info.javac_path, "-d", stage_dir, src_p },
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    if (!res.term.success()) return error.WorkerCompileFailed;

    const staged_cls = try fs_util.path.join(gpa, &.{ stage_dir, "EldragKotlinWorker.class" });
    defer gpa.free(staged_cls);
    Io.Dir.renameAbsolute(staged_cls, cls_file, io) catch {
        if (!fs_util.fileExists(io, cls_file)) return error.WorkerCompileFailed;
    };
    return cls_dir;
}

fn readWorkerState(a: Allocator, io: Io, json_path: []const u8) ?WorkerState {
    const raw = fs_util.readFileAlloc(a, io, json_path, 4096) catch return null;
    const parsed = std.json.parseFromSlice(WorkerState, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    if (parsed.value.port == 0 or parsed.value.token.len == 0) return null;
    return parsed.value;
}

fn sendWorkerRequest(
    gpa: Allocator,
    io: Io,
    st: WorkerState,
    cmd_line: []const u8,
) !java_tc.CompileOutcome {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", st.port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var rbuf: [8192]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var sr = stream.reader(io, &rbuf);

    try sw.interface.writeAll(st.token);
    try sw.interface.writeByte('\n');
    try sw.interface.writeAll(cmd_line);
    try sw.interface.writeByte('\n');
    try sw.interface.flush();

    const code_raw = try sr.interface.takeDelimiterExclusive('\n');
    const code_trimmed = std.mem.trim(u8, code_raw, " \r\n");
    const exit_code = try std.fmt.parseInt(i32, code_trimmed, 10);
    _ = try sr.interface.takeByte(); // consume '\n'

    const len_raw = try sr.interface.takeDelimiterExclusive('\n');
    const len_trimmed = std.mem.trim(u8, len_raw, " \r\n");
    const out_len = try std.fmt.parseInt(usize, len_trimmed, 10);
    _ = try sr.interface.takeByte(); // consume '\n'

    const out_buf = try gpa.alloc(u8, out_len);
    errdefer gpa.free(out_buf);
    if (out_len > 0) {
        try sr.interface.readSliceAll(out_buf);
    }
    return .{
        .success = exit_code == 0,
        .output = out_buf,
    };
}

/// Computes the worker state JSON path for a given `(java_path, kotlin_version, compiler_cp)` tuple.
pub fn workerJsonPath(
    gpa: Allocator,
    worker_cache_dir: []const u8,
    java_path: []const u8,
    kotlin_version: []const u8,
    compiler_cp: []const u8,
) ![]u8 {
    var h = hash.Hasher.init();
    h.updateTag("eldrag:ktWorker:v1");
    h.updateStr(java_path);
    h.updateStr(kotlin_version);
    h.updateStr(compiler_cp);
    const key = h.finalHex();
    return std.fmt.allocPrint(gpa, "{s}/kotlin-worker/w_{s}/worker.json", .{ worker_cache_dir, key[0..16] });
}

/// Attempts to compile `argfile_path` via a warm loopback Kotlin worker JVM.
/// Returns `null` if the worker is disabled, unsupported for this Kotlin install, or unreachable
/// so the caller seamlessly falls back to a direct `std.process.run`.
pub fn tryCompileViaWorker(
    gpa: Allocator,
    io: Io,
    java_info: *const iface.JavaToolchain,
    kotlin_info: *const iface.KotlinToolchain,
    argfile_path: []const u8,
    worker_cache_dir: []const u8,
    idle_timeout_ms_opt: ?u64,
    env_map: ?*const std.process.Environ.Map,
    build_metrics: ?*metrics.BuildMetrics,
) !?java_tc.CompileOutcome {
    if (workerDisabled(env_map)) return null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const cp_joined = (try resolveCompilerClasspath(a, io, kotlin_info)) orelse return null;
    const cls_dir = ensureWorkerClassDir(gpa, io, java_info, worker_cache_dir) catch return null;
    defer gpa.free(cls_dir);

    const json_path = try workerJsonPath(gpa, worker_cache_dir, java_info.java_path, kotlin_info.version, cp_joined);
    defer gpa.free(json_path);

    const cmd_line = try std.fmt.allocPrint(a, "COMPILE\t{s}", .{argfile_path});

    // 1. Fast path: reuse an already-running warm worker.
    if (readWorkerState(a, io, json_path)) |st| {
        if (sendWorkerRequest(gpa, io, st, cmd_line)) |outcome| {
            return outcome;
        } else |_| {
            fs_util.deleteFileIfExists(io, json_path) catch {};
        }
    }

    // 2. Cold path: spawn a detached idle-timeout worker JVM and connect once ready.
    var tok_bytes: [16]u8 = undefined;
    io.random(&tok_bytes);
    const token = std.fmt.bytesToHex(tok_bytes, .lower);
    const idle_ms = effectiveIdleTimeoutMs(idle_timeout_ms_opt, env_map);
    const idle_str = try std.fmt.allocPrint(a, "{d}", .{idle_ms});
    const full_cp = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ cls_dir, fs_util.classpath_sep, cp_joined });
    if (fs_util.path.dirname(json_path)) |parent| {
        fs_util.createDirPath(io, parent) catch return null;
    }
    fs_util.deleteFileIfExists(io, json_path) catch {};

    if (build_metrics) |m| m.recordProcessSpawn();
    _ = std.process.spawn(io, .{
        .argv = &.{
            java_info.java_path,
            "-Xmx2048m",
            "-cp",
            full_cp,
            "EldragKotlinWorker",
            json_path,
            &token,
            idle_str,
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return null;

    // Poll up to 3.0s for the worker to bind its loopback port and write worker.json.
    var waited: u32 = 0;
    while (waited < 120) : (waited += 1) {
        if (readWorkerState(a, io, json_path)) |st| {
            if (std.mem.eql(u8, st.token, &token)) {
                return sendWorkerRequest(gpa, io, st, cmd_line) catch return null;
            }
        }
        Io.sleep(io, .fromMilliseconds(25), .awake) catch break;
    }
    return null;
}

/// Requests graceful shutdown of a running worker identified by `json_path`.
pub fn shutdownWorker(gpa: Allocator, io: Io, json_path: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const st = readWorkerState(arena.allocator(), io, json_path) orelse return;
    const outcome = sendWorkerRequest(gpa, io, st, "SHUTDOWN") catch return;
    gpa.free(outcome.output);
}

test "kotlin worker compiles, serves consecutive requests, and shuts down cleanly" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const bundled = "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc";
    if (!fs_util.fileExists(io, bundled)) return;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    var reg = try iface.ToolchainRegistry.discoverJava(gpa, io, null, null, null);
    defer reg.deinit();
    try reg.ensureKotlin(.{}, null);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cp_joined = (try resolveCompilerClasspath(a, io, &reg.kotlin)) orelse return;
    const wjson = try workerJsonPath(gpa, base, reg.java.java_path, reg.kotlin.version, cp_joined);
    defer gpa.free(wjson);
    defer shutdownWorker(gpa, io, wjson);

    const src1 = try fs_util.path.join(a, &.{ base, "A.kt" });
    const src2 = try fs_util.path.join(a, &.{ base, "B.kt" });
    const out_dir = try fs_util.path.join(a, &.{ base, "cls" });
    try fs_util.writeFileAtomic(gpa, io, src1, "package demo\nfun a(): Int = 1\n");
    try fs_util.writeFileAtomic(gpa, io, src2, "package demo\nfun b(): Int = 2\n");
    try fs_util.createDirPath(io, out_dir);

    const af1 = try fs_util.path.join(a, &.{ base, "k1.args" });
    const af2 = try fs_util.path.join(a, &.{ base, "k2.args" });
    var buf1: std.ArrayList(u8) = .empty;
    try java_tc.appendQuotedArg(&buf1, a, "-d");
    try java_tc.appendQuotedArg(&buf1, a, out_dir);
    if (reg.kotlin.stdlib_jar) |sj| {
        try java_tc.appendQuotedArg(&buf1, a, "-no-stdlib");
        try java_tc.appendQuotedArg(&buf1, a, "-classpath");
        try java_tc.appendQuotedArg(&buf1, a, sj);
    }
    try java_tc.appendQuotedArg(&buf1, a, src1);
    try fs_util.writeFileAtomic(gpa, io, af1, buf1.items);

    var buf2: std.ArrayList(u8) = .empty;
    try java_tc.appendQuotedArg(&buf2, a, "-d");
    try java_tc.appendQuotedArg(&buf2, a, out_dir);
    if (reg.kotlin.stdlib_jar) |sj| {
        try java_tc.appendQuotedArg(&buf2, a, "-no-stdlib");
        try java_tc.appendQuotedArg(&buf2, a, "-classpath");
        try java_tc.appendQuotedArg(&buf2, a, sj);
    }
    try java_tc.appendQuotedArg(&buf2, a, src2);
    try fs_util.writeFileAtomic(gpa, io, af2, buf2.items);

    const r1 = (try tryCompileViaWorker(gpa, io, &reg.java, &reg.kotlin, af1, base, 10_000, null, null)).?;
    defer gpa.free(r1.output);
    try testing.expect(r1.success);

    const r2 = (try tryCompileViaWorker(gpa, io, &reg.java, &reg.kotlin, af2, base, 10_000, null, null)).?;
    defer gpa.free(r2.output);
    try testing.expect(r2.success);

    try testing.expect(fs_util.fileExists(io, try fs_util.path.join(a, &.{ out_dir, "demo", "AKt.class" })));
    try testing.expect(fs_util.fileExists(io, try fs_util.path.join(a, &.{ out_dir, "demo", "BKt.class" })));

    shutdownWorker(gpa, io, wjson);
    var waits: u32 = 0;
    while (waits < 40 and fs_util.fileExists(io, wjson)) : (waits += 1) {
        Io.sleep(io, .fromMilliseconds(25), .awake) catch break;
    }
    try testing.expect(!fs_util.fileExists(io, wjson));
}
