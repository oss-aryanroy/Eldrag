//! Live build progress: a line for each finished task and, below them, a status line with a spinner
//! that says what is running now, so a long step never looks stuck. Off a terminal (CI, a pipe)
//! the same task lines are printed as they finish, without the status line or colour.
//!
//! One build per process, so the state is global. Every function does nothing until `init`.
//! `-q` leaves only `note` and `write`: warnings and output that was asked for.

const std = @import("std");
const Io = std.Io;
const TaskStatus = @import("metrics.zig").TaskStatus;

pub const Console = enum { auto, plain, rich };

pub const Color = enum {
    green,
    red,
    yellow,
    cyan,
    dim,
    bold,

    fn code(self: Color) []const u8 {
        return switch (self) {
            .green => "\x1b[32m",
            .red => "\x1b[31m",
            .yellow => "\x1b[33m",
            .cyan => "\x1b[36m",
            .dim => "\x1b[2m",
            .bold => "\x1b[1m",
        };
    }
};

const reset = "\x1b[0m";
const clear = "\r\x1b[2K";

const Text = struct {
    buf: [192]u8 = undefined,
    len: usize = 0,

    fn set(self: *Text, comptime fmt: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {}; // too long: keep what fits
        self.len = w.end;
    }

    fn get(self: *const Text) []const u8 {
        return self.buf[0..self.len];
    }
};

const State = struct {
    io: Io,
    live: bool,
    quiet: bool,
    color: bool,
    unicode: bool,
    verbose: bool,
    began: Io.Timestamp,
    mutex: Io.Mutex = .init,
    ticker: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// What is running now; several in a parallel JVM build.
    running: [4]Text = undefined,
    count: usize = 0,
    /// From the first step to `idle` or `stop`, so the gaps between steps do not look stuck.
    busy: bool = false,
    hidden: usize = 0,
    step_began: Io.Timestamp,
    detail: Text = .{},
    files: u32 = 0,
    bytes: u64 = 0,
    frame: usize = 0,
};

var state: ?State = null;

pub fn init(io: Io, env: ?*const std.process.Environ.Map, console: Console, quiet: bool, verbose: bool) void {
    if (state != null) return;
    const get = struct {
        fn get(e: ?*const std.process.Environ.Map, name: []const u8) []const u8 {
            return if (e) |map| map.get(name) orelse "" else "";
        }
    }.get;
    // A terminal that is not "dumb"; also turns escape codes on where Windows needs that.
    const terminal = if (Io.File.stdout().enableAnsiEscapeCodes(io)) true else |_| false;
    const live = !quiet and switch (console) {
        .auto => terminal,
        .plain => false,
        .rich => true,
    };
    var unicode = false;
    for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const v = get(env, name);
        if (v.len == 0) continue;
        unicode = std.ascii.findIgnoreCase(v, "utf-8") != null or std.ascii.findIgnoreCase(v, "utf8") != null;
        break;
    }
    const now = Io.Clock.awake.now(io);
    state = .{
        .io = io,
        .live = live,
        .quiet = quiet,
        .color = live and get(env, "NO_COLOR").len == 0,
        .unicode = unicode,
        .verbose = verbose,
        .began = now,
        .step_began = now,
    };
    if (live) state.?.ticker = std.Thread.spawn(.{}, tick, .{}) catch null;
}

/// The build is over: the status line goes, colour stays for the summary. Call before anything
/// else takes over the terminal.
pub fn stop() void {
    const s = if (state) |*s| s else return;
    s.stopping.store(true, .release);
    if (s.ticker) |t| t.join();
    s.ticker = null;
    if (s.live) out(s, clear);
    s.live = false;
}

pub fn deinit() void {
    stop();
    state = null;
}

/// For `run`, whose stdout belongs to the program: off a terminal, print no task lines.
pub fn terminalOnly() void {
    const s = lock() orelse return;
    defer unlock(s);
    if (!s.live) s.quiet = true;
}

/// `color` when the output takes it, else nothing, so callers can always print it.
pub fn paint(color: Color) []const u8 {
    return if (state != null and state.?.color) color.code() else "";
}

pub fn unpaint() []const u8 {
    return if (state != null and state.?.color) reset else "";
}

/// A step of a sequential build: whatever ran before it is over.
pub fn step(name: []const u8) void {
    const s = lock() orelse return;
    defer unlock(s);
    s.count = 0;
    s.hidden = 0;
    add(s, name);
}

/// A task of a parallel build, ended by `finished` with the same name.
pub fn started(name: []const u8) void {
    const s = lock() orelse return;
    defer unlock(s);
    add(s, name);
}

fn add(s: *State, name: []const u8) void {
    if (s.count == 0) restartStep(s);
    s.busy = true;
    if (s.count < s.running.len) {
        s.running[s.count].set("{s}", .{name});
        s.count += 1;
    } else s.hidden += 1;
    draw(s);
}

fn restartStep(s: *State) void {
    s.step_began = Io.Clock.awake.now(s.io);
    s.detail.len = 0;
    s.files = 0;
    s.bytes = 0;
}

/// More about the running step: a module, a file, a counter.
pub fn detail(comptime fmt: []const u8, args: anytype) void {
    const s = lock() orelse return;
    defer unlock(s);
    s.detail.set(fmt, args);
}

pub fn downloading(url: []const u8) void {
    detail("downloading {s}", .{fileName(url)});
}

/// A piece of `url` arrived; `file_done` ends it. Names the file whose bytes are moving, which
/// among parallel downloads is not the one asked for last, and nothing once it is in.
pub fn received(url: []const u8, bytes: usize, file_done: bool) void {
    const s = lock() orelse return;
    defer unlock(s);
    s.bytes += bytes;
    if (file_done) {
        s.files += 1;
        s.detail.len = 0;
    } else s.detail.set("downloading {s}", .{fileName(url)});
}

fn fileName(url: []const u8) []const u8 {
    return url[if (std.mem.lastIndexOfScalar(u8, url, '/')) |i| i + 1 else 0..];
}

/// `std.process.run` for a command that reports `[done/total]`, shown as it advances.
pub fn runCounting(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, label: []const u8) !std.process.RunResult {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(io);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: Io.File.MultiReader = undefined;
    pipes.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();
    while (pipes.fill(64, .none)) |_| {
        if (lastCount(pipes.reader(0).buffered())) |count| detail("{s} {s}", .{ label, count });
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try pipes.checkAnyError();
    const term = try child.wait(io);
    const stdout = try pipes.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = try pipes.toOwnedSlice(1) };
}

/// The `[12/340]` that starts the latest such line.
fn lastCount(output: []const u8) ?[]const u8 {
    var end = output.len;
    while (std.mem.lastIndexOfScalar(u8, output[0..end], '[')) |at| : (end = at) {
        if (at > 0 and output[at - 1] != '\n') continue;
        const close = std.mem.indexOfScalarPos(u8, output, at, ']') orelse continue;
        const inside = output[at + 1 .. close];
        const slash = std.mem.indexOfScalar(u8, inside, '/') orelse continue;
        _ = std.fmt.parseInt(u32, inside[0..slash], 10) catch continue;
        _ = std.fmt.parseInt(u32, inside[slash + 1 ..], 10) catch continue;
        return output[at .. close + 1];
    }
    return null;
}

pub fn finished(name: []const u8, status: TaskStatus, ms: i64) void {
    const s = lock() orelse return;
    defer unlock(s);
    var i: usize = 0;
    while (i < s.count) : (i += 1) {
        if (!std.mem.eql(u8, s.running[i].get(), name)) continue;
        s.count -= 1;
        s.running[i] = s.running[s.count];
        break;
    } else if (s.hidden > 0) s.hidden -= 1;
    if (s.count == 0) restartStep(s);

    if (s.quiet) return;
    // Aggregate tasks that did nothing are noise.
    if (!s.verbose and status == .up_to_date and isAlias(name)) return;

    var line: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&line);
    if (s.live) {
        const color: Color = switch (status) {
            .executed => .green,
            .failed => .red,
            .from_cache => .cyan,
            .up_to_date, .skipped => .dim,
        };
        const on = s.color;
        var time: [24]u8 = undefined;
        w.print(clear ++ "> Task {s:<40} {s}{s:<10}{s} {s}{s:>7}{s}\n", .{
            name,
            if (on) color.code() else "",
            status.label(),
            if (on) reset else "",
            if (on) Color.dim.code() else "",
            duration(&time, ms),
            if (on) reset else "",
        }) catch {};
    } else w.print("> Task {s} {s} ({d} ms)\n", .{ name, status.label(), ms }) catch {};
    out(s, w.buffered());
    draw(s);
}

/// A message from inside the build, printed above the status line.
pub fn note(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    write(w.buffered());
}

/// `note` for text of any length, such as a test report.
pub fn write(text: []const u8) void {
    const s = lock() orelse return;
    defer unlock(s);
    if (s.live) out(s, clear);
    const warning = s.color and std.mem.indexOf(u8, text, "warning") != null;
    if (warning) out(s, Color.yellow.code());
    out(s, text);
    if (warning) out(s, reset);
    out(s, "\n");
    draw(s);
}

/// Nothing of ours is running: a child that owns the terminal, such as Gradle, is about to.
pub fn idle() void {
    const s = lock() orelse return;
    defer unlock(s);
    s.count = 0;
    s.busy = false;
    if (s.live) out(s, clear);
}

/// Clears the status line before something writes to stderr; the next tick draws it again.
pub fn interrupt() void {
    const s = lock() orelse return;
    defer unlock(s);
    if (s.live) out(s, clear);
}

fn lock() ?*State {
    const s = if (state) |*s| s else return null;
    s.mutex.lockUncancelable(s.io);
    return s;
}

fn unlock(s: *State) void {
    s.mutex.unlock(s.io);
}

fn out(s: *State, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(s.io, bytes) catch {};
}

fn tick() void {
    while (true) {
        const s = if (state) |*s| s else return;
        if (s.stopping.load(.acquire)) return;
        s.mutex.lockUncancelable(s.io);
        s.frame +%= 1;
        draw(s);
        s.mutex.unlock(s.io);
        Io.sleep(s.io, .fromMilliseconds(100), .awake) catch return;
    }
}

fn draw(s: *State) void {
    if (!s.live or !s.busy) return;
    var line: [768]u8 = undefined;
    const now = Io.Clock.awake.now(s.io);
    const text = statusLine(&line, s, s.step_began.durationTo(now).toMilliseconds(), s.began.durationTo(now).toMilliseconds());
    out(s, text);
}

fn statusLine(buf: []u8, s: *const State, step_ms: i64, total_ms: i64) []const u8 {
    const braille = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    const ascii = [_][]const u8{ "|", "/", "-", "\\" };
    const spin = if (s.unicode) braille[s.frame % braille.len] else ascii[s.frame % ascii.len];
    const cyan = if (s.color) Color.cyan.code() else "";
    const bold = if (s.color) Color.bold.code() else "";
    const dim = if (s.color) Color.dim.code() else "";
    const off = if (s.color) reset else "";

    var w: Io.Writer = .fixed(buf);
    var step_buf: [24]u8 = undefined;
    var total_buf: [24]u8 = undefined;
    // Wrapping is switched off while drawing, so a narrow terminal cuts the line instead.
    w.print(clear ++ "\x1b[?7l{s}{s}{s} {s}", .{ cyan, spin, off, bold }) catch {};
    if (s.count == 0) w.writeAll("working") catch {};
    for (s.running[0..s.count], 0..) |*name, i| w.print("{s}{s}", .{ if (i > 0) ", " else "", name.get() }) catch {};
    if (s.hidden > 0) w.print(" +{d}", .{s.hidden}) catch {};
    // The times come first: a narrow terminal cuts the end of the line.
    w.print("{s} {s}  {s}total {s}{s}", .{ off, duration(&step_buf, step_ms), dim, duration(&total_buf, total_ms), off }) catch {};
    if (s.detail.len > 0) w.print("  {s}", .{s.detail.get()}) catch {};
    if (s.bytes >= 100_000) {
        w.print("  {s}({d} files, {d:.1} MB){s}", .{ dim, s.files, @as(f64, @floatFromInt(s.bytes)) / 1e6, off }) catch {};
    }
    w.writeAll("\x1b[?7h") catch {};
    return w.buffered();
}

pub fn duration(buf: []u8, ms: i64) []const u8 {
    const t: u64 = @intCast(@max(ms, 0));
    return (if (t < 1000)
        std.fmt.bufPrint(buf, "{d}ms", .{t})
    else if (t < 60_000)
        std.fmt.bufPrint(buf, "{d}.{d}s", .{ t / 1000, t % 1000 / 100 })
    else
        std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ t / 60_000, t % 60_000 / 1000 })) catch "";
}

fn isAlias(name: []const u8) bool {
    const bare = name[if (std.mem.lastIndexOfScalar(u8, name, ':')) |i| i + 1 else 0..];
    for ([_][]const u8{ "classes", "assemble", "build" }) |alias| {
        if (std.mem.eql(u8, bare, alias)) return true;
    }
    return false;
}

test "durations read like a person would say them, and the status line names what runs" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("85ms", duration(&buf, 85));
    try std.testing.expectEqualStrings("4.2s", duration(&buf, 4230));
    try std.testing.expectEqualStrings("1m 05s", duration(&buf, 65_400));

    var s: State = .{ .io = std.testing.io, .live = true, .quiet = false, .color = false, .unicode = false, .verbose = false, .began = .zero, .step_began = .zero };
    s.running[0].set(":app:ndkCmake", .{});
    s.count = 1;
    s.detail.set("[{d}/{d}]", .{ 3, 9 });
    var line: [768]u8 = undefined;
    try std.testing.expectEqualStrings(clear ++ "\x1b[?7l| :app:ndkCmake 2.0s  total 1m 00s  [3/9]\x1b[?7h", statusLine(&line, &s, 2000, 60_000));
    try std.testing.expectEqualStrings("[12/40]", lastCount("[11/40] CXX a.o\n[12/40] CXX b.o\nnote: in x[0] here\n").?);
    try std.testing.expect(lastCount("warning: [-Wdeprecated]\n") == null);
}
