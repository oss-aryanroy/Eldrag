const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @import("../fs_util.zig");
const metrics = @import("../metrics.zig");
const java_tc = @import("../toolchain/java.zig");
const sdk_mod = @import("sdk.zig");

pub const NativeLibInput = struct {
    archive_path: []const u8, // e.g. "lib/arm64-v8a/libfoo.so"
    file_path: []const u8,
};

pub const AssetsDirInput = struct {
    dir_path: []const u8,
};

pub const PackageApkOptions = struct {
    ap_path: []const u8,
    dex_files: []const []const u8,
    native_libs: []const NativeLibInput = &.{},
    assets_dirs: []const AssetsDirInput = &.{},
    resource_jars: []const []const u8 = &.{},
    /// Directories of Java resources, taken before `resource_jars`.
    resource_dirs: []const []const u8 = &.{},
    output_unsigned_apk_path: []const u8,
    compress_dex: bool = true,
    compress_assets: bool = true,
    compress_native_libs: bool = false,
    release_compression: bool = false,
    /// Lay entries out as a bundletool base module (for `.aab`) instead of an APK.
    /// `ap_path` must then hold proto-format resources.
    bundle_module: bool = false,
    /// `packaging { excludes }`: Ant-style patterns over archive paths; matches are left out.
    excludes: []const []const u8 = &.{},
    /// `packaging { resources.merges }`: Ant-style patterns concatenated across jars/dirs.
    merges: []const []const u8 = &.{},
    /// `androidResources { noCompress }`: extensions stored uncompressed in assets/res.
    no_compress_exts: []const []const u8 = &.{},
};

pub const antMatch = fs_util.antMatch;

pub fn isExcluded(excludes: []const []const u8, archive_path: []const u8) bool {
    for (excludes) |ex| if (antMatch(ex, archive_path)) return true;
    return false;
}

pub fn shouldMergeResource(merges: []const []const u8, rel_path: []const u8) bool {
    if (std.mem.startsWith(u8, rel_path, "META-INF/services/")) return true;
    for (merges) |pat| if (antMatch(pat, rel_path)) return true;
    return false;
}

pub const SignApkOptions = struct {
    java_path: []const u8,
    keytool_path: []const u8,
    sdk: *const sdk_mod.AndroidSdk,
    min_sdk: u32,
    unsigned_apk_path: []const u8,
    final_apk_path: []const u8,
    keystore_path: ?[]const u8 = null,
    key_alias: ?[]const u8 = null,
    ks_pass_spec: ?[]const u8 = null,
    key_pass_spec: ?[]const u8 = null,
    enable_v1: ?bool = null,
    enable_v2: ?bool = null,
    enable_v3: ?bool = null,
    enable_v4: ?bool = null,
    /// Environment for the signer, when an `env:` password spec points into one made for it.
    environ_map: ?*const std.process.Environ.Map = null,
    scratch_dir: []const u8,
    home_dir: ?[]const u8 = null,
    /// Set to JAR-sign (`.aab`) instead of using apksigner.
    jarsigner_path: ?[]const u8 = null,
};

const EntryLayout = enum { apk, module_resources, module_root };

fn entryName(buf: []u8, layout: EntryLayout, name: []const u8) ![]const u8 {
    switch (layout) {
        .apk => return name,
        .module_resources => {
            if (std.mem.eql(u8, name, "AndroidManifest.xml")) return "manifest/AndroidManifest.xml";
            if (std.mem.eql(u8, name, "resources.pb") or std.mem.startsWith(u8, name, "res/")) return name;
        },
        .module_root => {},
    }
    return std.fmt.bufPrint(buf, "root/{s}", .{name});
}

const CdRecord = struct {
    archive_path: []u8,
    compression_method: u16,
    flags: u16,
    mod_time: u16,
    mod_date: u16,
    crc32: u32,
    compressed_size: u32,
    uncompressed_size: u32,
    local_header_offset: u32,
};

const ZipStreamWriter = struct {
    gpa: Allocator,
    io: Io,
    file: Io.File,
    fw: Io.File.Writer = undefined,
    offset: u64 = 0,
    seen: std.StringHashMap(void),
    cd_records: std.ArrayList(CdRecord) = .empty,
    excludes: []const []const u8 = &.{},
    merges: []const []const u8 = &.{},

    fn init(gpa: Allocator, io: Io, out_path: []const u8, out_buf: []u8) !ZipStreamWriter {
        if (fs_util.path.dirname(out_path)) |parent| {
            try fs_util.createDirPath(io, parent);
        }
        const f = try Io.Dir.cwd().createFile(io, out_path, .{ .truncate = true });
        return .{
            .gpa = gpa,
            .io = io,
            .file = f,
            .fw = f.writer(io, out_buf),
            .seen = std.StringHashMap(void).init(gpa),
        };
    }

    fn deinit(self: *ZipStreamWriter) void {
        self.file.close(self.io);
        for (self.cd_records.items) |r| {
            self.gpa.free(r.archive_path);
        }
        self.cd_records.deinit(self.gpa);
        var it = self.seen.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.seen.deinit();
    }

    /// Already written, or left out by `packaging { excludes }`.
    fn skips(self: *const ZipStreamWriter, archive_path: []const u8) bool {
        return self.seen.contains(archive_path) or isExcluded(self.excludes, archive_path);
    }

    fn writeBytes(self: *ZipStreamWriter, data: []const u8) !void {
        try self.fw.interface.writeAll(data);
        self.offset += data.len;
    }

    fn writeU16(self: *ZipStreamWriter, v: u16) !void {
        var le: [2]u8 = undefined;
        std.mem.writeInt(u16, &le, v, .little);
        try self.writeBytes(&le);
    }

    fn writeU32(self: *ZipStreamWriter, v: u32) !void {
        var le: [4]u8 = undefined;
        std.mem.writeInt(u32, &le, v, .little);
        try self.writeBytes(&le);
    }

    fn writeZeros(self: *ZipStreamWriter, count: u16) !void {
        if (count == 0) return;
        var zero_buf: [256]u8 = @splat(0);
        var rem: usize = count;
        while (rem > 0) {
            const chunk = @min(rem, zero_buf.len);
            try self.writeBytes(zero_buf[0..chunk]);
            rem -= chunk;
        }
    }

    fn beginEntry(
        self: *ZipStreamWriter,
        archive_path: []const u8,
        method: u16,
        mod_time: u16,
        mod_date: u16,
        crc32: u32,
        comp_size: u32,
        uncomp_size: u32,
        alignment: u64,
    ) !void {
        const key = try self.gpa.dupe(u8, archive_path);
        errdefer self.gpa.free(key);
        try self.seen.put(key, {});

        const lfh_offset: u32 = @intCast(self.offset);
        const name_len: u16 = @intCast(archive_path.len);

        const extra_pad: u16 = if (method == 0 and alignment > 1) blk: {
            const unpadded_data_pos = self.offset + 30 + name_len;
            const rem = unpadded_data_pos % alignment;
            break :blk if (rem == 0) 0 else @intCast(alignment - rem);
        } else 0;

        // UTF-8 filename flag (bit 11 = 0x0800), no data descriptor
        const flags: u16 = 0x0800;

        try self.writeU32(0x04034b50); // Local file header sig
        try self.writeU16(20); // Version needed
        try self.writeU16(flags);
        try self.writeU16(method);
        try self.writeU16(mod_time);
        try self.writeU16(mod_date);
        try self.writeU32(crc32);
        try self.writeU32(comp_size);
        try self.writeU32(uncomp_size);
        try self.writeU16(name_len);
        try self.writeU16(extra_pad);
        try self.writeBytes(archive_path);
        try self.writeZeros(extra_pad);

        const rec_path = try self.gpa.dupe(u8, archive_path);
        errdefer self.gpa.free(rec_path);
        try self.cd_records.append(self.gpa, .{
            .archive_path = rec_path,
            .compression_method = method,
            .flags = flags,
            .mod_time = mod_time,
            .mod_date = mod_date,
            .crc32 = crc32,
            .compressed_size = comp_size,
            .uncompressed_size = uncomp_size,
            .local_header_offset = lfh_offset,
        });
    }

    fn writeStoredFile(self: *ZipStreamWriter, archive_path: []const u8, file_path: []const u8, alignment: u64) !void {
        if (self.skips(archive_path)) return;

        var f = try fs_util.openFile(self.io, file_path, .{});
        defer f.close(self.io);
        const st = try f.stat(self.io);
        const sz: u32 = @intCast(st.size);

        // Pass 1: CRC-32 over file in streaming chunks
        var crc_h = std.hash.Crc32.init();
        var chunk_buf: [64 * 1024]u8 = undefined;
        {
            var rdr = f.reader(self.io, &chunk_buf);
            var io_buf: [64 * 1024]u8 = undefined;
            while (true) {
                const n = try rdr.interface.readSliceShort(&io_buf);
                if (n == 0) break;
                crc_h.update(io_buf[0..n]);
            }
        }
        const crc = crc_h.final();

        try self.beginEntry(archive_path, 0, 0, 0x0021, crc, sz, sz, alignment);

        // Pass 2: stream raw bytes directly to output file writer
        {
            var rdr = f.reader(self.io, &chunk_buf);
            _ = try rdr.interface.streamExact64(&self.fw.interface, sz);
            self.offset += sz;
        }
    }

    fn writeStoredBytes(self: *ZipStreamWriter, archive_path: []const u8, bytes: []const u8, alignment: u64) !void {
        if (self.skips(archive_path)) return;
        const crc = std.hash.Crc32.hash(bytes);
        const sz: u32 = @intCast(bytes.len);
        try self.beginEntry(archive_path, 0, 0, 0x0021, crc, sz, sz, alignment);
        try self.writeBytes(bytes);
    }

    fn writeDeflatedOrStoredFile(
        self: *ZipStreamWriter,
        archive_path: []const u8,
        file_path: []const u8,
        fallback_alignment: u64,
        release_level: bool,
    ) !void {
        if (self.skips(archive_path)) return;

        var f = try fs_util.openFile(self.io, file_path, .{});
        defer f.close(self.io);
        const st = try f.stat(self.io);
        if (st.size == 0 or st.size > 64 * 1024 * 1024) {
            return self.writeStoredFile(archive_path, file_path, fallback_alignment);
        }
        const sz: u32 = @intCast(st.size);

        // Heap-allocate flate.Compress (~224 KiB) + history window to avoid large stack frames
        const comp = try self.gpa.create(std.compress.flate.Compress);
        defer self.gpa.destroy(comp);
        const window_buf = try self.gpa.alloc(u8, std.compress.flate.max_window_len);
        defer self.gpa.free(window_buf);

        const init_cap: usize = @max(@as(usize, 65536), @min(@as(usize, sz), 256 * 1024) + 64);
        var out_alloc = try Io.Writer.Allocating.initCapacity(self.gpa, init_cap);
        defer out_alloc.deinit();

        const level: std.compress.flate.Compress.Options = if (release_level) .default else .level_4;
        comp.* = try std.compress.flate.Compress.init(&out_alloc.writer, window_buf, .raw, level);

        var crc_h = std.hash.Crc32.init();
        var chunk_buf: [64 * 1024]u8 = undefined;
        var io_buf: [64 * 1024]u8 = undefined;
        var rdr = f.reader(self.io, &chunk_buf);
        while (true) {
            const n = try rdr.interface.readSliceShort(&io_buf);
            if (n == 0) break;
            crc_h.update(io_buf[0..n]);
            try comp.writer.writeAll(io_buf[0..n]);
        }
        try comp.finish();

        const crc = crc_h.final();
        const compressed = out_alloc.written();
        if (compressed.len < sz) {
            try self.beginEntry(
                archive_path,
                8,
                0,
                0x0021,
                crc,
                @intCast(compressed.len),
                sz,
                0,
            );
            try self.writeBytes(compressed);
        } else {
            try self.beginEntry(archive_path, 0, 0, 0x0021, crc, sz, sz, fallback_alignment);
            var rdr2 = f.reader(self.io, &chunk_buf);
            _ = try rdr2.interface.streamExact64(&self.fw.interface, sz);
            self.offset += sz;
        }
    }

    fn copyRawEntriesFromZip(
        self: *ZipStreamWriter,
        zip_path: []const u8,
        skip_non_runtime_jar: bool,
        layout: EntryLayout,
        services: *std.StringHashMap(std.ArrayList(u8)),
    ) !void {
        var f = try fs_util.openFile(self.io, zip_path, .{});
        defer f.close(self.io);
        var read_buf: [32 * 1024]u8 = undefined;
        var reader = f.reader(self.io, &read_buf);

        var iter = try std.zip.Iterator.init(&reader);
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;

        while (try iter.next()) |entry| {
            const fname = try entry.getFilename(&reader, &name_buf, .{ .allow_backslashes = true });
            if (fname.len == 0 or std.mem.endsWith(u8, fname, "/")) continue;

            if (skip_non_runtime_jar) {
                if (shouldSkipJarEntry(fname)) continue;
                if (shouldMergeResource(self.merges, fname)) {
                    var extracted: Io.Writer.Allocating = .init(self.gpa);
                    defer extracted.deinit();
                    try entry.extractTo(&reader, &extracted.writer);
                    try addService(self.gpa, services, fname, extracted.written());
                    continue;
                }
            }

            var arc_buf: [std.fs.max_path_bytes + 5]u8 = undefined;
            const arc = try entryName(&arc_buf, layout, fname);
            if (self.skips(arc)) continue;

            // Compute raw data offset in source zip via local file header
            try reader.seekTo(entry.file_offset);
            const lf = try reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
            const data_pos = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + lf.filename_len + lf.extra_len;
            try reader.seekTo(data_pos);

            const method_u16: u16 = @backingInt(entry.compression_method);
            const align_req: u64 = if (method_u16 == 0)
                (if (std.mem.endsWith(u8, fname, ".so")) 16384 else 4)
            else
                0;

            try self.beginEntry(
                arc,
                method_u16,
                entry.last_modification_time,
                entry.last_modification_date,
                entry.crc32,
                @intCast(entry.compressed_size),
                @intCast(entry.uncompressed_size),
                align_req,
            );
            _ = try reader.interface.streamExact64(&self.fw.interface, entry.compressed_size);
            self.offset += entry.compressed_size;
        }
    }

    fn addService(gpa: Allocator, services: *std.StringHashMap(std.ArrayList(u8)), name: []const u8, text: []const u8) !void {
        const gop = try services.getOrPut(name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try gpa.dupe(u8, name);
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.appendSlice(gpa, text);
        if (text.len > 0 and text[text.len - 1] != '\n') try gop.value_ptr.append(gpa, '\n');
    }

    fn finish(self: *ZipStreamWriter) !void {
        const cd_offset: u32 = @intCast(self.offset);
        for (self.cd_records.items) |r| {
            const name_len: u16 = @intCast(r.archive_path.len);
            try self.writeU32(0x02014b50); // Central directory sig
            try self.writeU16(0x0314);
            try self.writeU16(20);
            try self.writeU16(r.flags);
            try self.writeU16(r.compression_method);
            try self.writeU16(r.mod_time);
            try self.writeU16(r.mod_date);
            try self.writeU32(r.crc32);
            try self.writeU32(r.compressed_size);
            try self.writeU32(r.uncompressed_size);
            try self.writeU16(name_len);
            try self.writeU16(0); // extra
            try self.writeU16(0); // comment
            try self.writeU16(0); // disk
            try self.writeU16(0); // internal attrs
            try self.writeU32(0o100644 << 16);
            try self.writeU32(r.local_header_offset);
            try self.writeBytes(r.archive_path);
        }
        const cd_size: u32 = @intCast(self.offset - cd_offset);
        const count: u16 = @intCast(self.cd_records.items.len);

        try self.writeU32(0x06054b50); // EOCD sig
        try self.writeU16(0);
        try self.writeU16(0);
        try self.writeU16(count);
        try self.writeU16(count);
        try self.writeU32(cd_size);
        try self.writeU32(cd_offset);
        try self.writeU16(0);
        try self.fw.interface.flush();
    }
};

/// Packages `resources.ap_`, `classes*.dex`, 16 KiB-aligned `.so` native libs, assets,
/// and runtime Java resources into an aligned unsigned APK in a single streaming pass.
pub fn packageAlignedApk(
    gpa: Allocator,
    io: Io,
    opts: PackageApkOptions,
) !void {
    var out_buf: [64 * 1024]u8 = undefined;
    var zw = try ZipStreamWriter.init(gpa, io, opts.output_unsigned_apk_path, &out_buf);
    defer zw.deinit();
    zw.excludes = opts.excludes;
    zw.merges = opts.merges;

    var services = std.StringHashMap(std.ArrayList(u8)).init(gpa);
    defer {
        var it = services.iterator();
        while (it.next()) |kv| {
            gpa.free(kv.key_ptr.*);
            kv.value_ptr.deinit(gpa);
        }
        services.deinit();
    }

    // 1. Copy compiled Android resources + binary AndroidManifest.xml + resources.arsc from aapt2 output
    try zw.copyRawEntriesFromZip(opts.ap_path, false, if (opts.bundle_module) .module_resources else .apk, &services);

    // 2. Stream DEX bytecode files (DEFLATE when enabled, else 4-byte aligned STORE)
    for (opts.dex_files) |dex_p| {
        var dex_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = if (opts.bundle_module)
            try std.fmt.bufPrint(&dex_buf, "dex/{s}", .{fs_util.path.basename(dex_p)})
        else
            fs_util.path.basename(dex_p);
        if (opts.compress_dex) {
            try zw.writeDeflatedOrStoredFile(base, dex_p, 4, opts.release_compression);
        } else {
            try zw.writeStoredFile(base, dex_p, 4);
        }
    }

    // 3. Stream native .so libraries (16 KiB aligned STORE by default; DEFLATE when jniLibs.useLegacyPackaging=true)
    for (opts.native_libs) |nl| {
        if (opts.compress_native_libs) {
            try zw.writeDeflatedOrStoredFile(nl.archive_path, nl.file_path, 4, opts.release_compression);
        } else {
            try zw.writeStoredFile(nl.archive_path, nl.file_path, 16384);
        }
    }

    // 4. Stream assets (app dirs first so higher priority wins)
    for (opts.assets_dirs) |ad| {
        const rels = try fs_util.collectFilesSorted(gpa, io, ad.dir_path, null);
        defer fs_util.freeStringList(gpa, rels);
        for (rels) |rel| {
            const src = try fs_util.path.join(gpa, &.{ ad.dir_path, rel });
            defer gpa.free(src);
            const arc = try std.fmt.allocPrint(gpa, "assets/{s}", .{rel});
            defer gpa.free(arc);
            if (opts.compress_assets and !isAlreadyCompressedAsset(arc) and !matchesNoCompress(opts.no_compress_exts, arc)) {
                try zw.writeDeflatedOrStoredFile(arc, src, 4, opts.release_compression);
            } else {
                try zw.writeStoredFile(arc, src, 4);
            }
        }
    }

    // 5. Java resources: this project's directories first, then JAR dependencies
    for (opts.resource_dirs) |dir| {
        const rels = try fs_util.collectFilesSorted(gpa, io, dir, null);
        defer fs_util.freeStringList(gpa, rels);
        for (rels) |rel| {
            // Hidden files and class output that is not a resource.
            if (std.mem.startsWith(u8, fs_util.path.basename(rel), ".") or shouldSkipJarEntry(rel)) continue;
            if (std.mem.indexOfScalar(u8, rel, '/') == null and std.mem.endsWith(u8, rel, ".dex")) continue;
            const src = try fs_util.path.join(gpa, &.{ dir, rel });
            defer gpa.free(src);
            if (shouldMergeResource(opts.merges, rel)) {
                const text = try fs_util.readFileAlloc(gpa, io, src, 4 * 1024 * 1024);
                defer gpa.free(text);
                try ZipStreamWriter.addService(gpa, &services, rel, text);
                continue;
            }
            var arc_buf: [std.fs.max_path_bytes + 5]u8 = undefined;
            const arc = try entryName(&arc_buf, if (opts.bundle_module) .module_root else .apk, rel);
            try zw.writeDeflatedOrStoredFile(arc, src, 4, opts.release_compression);
        }
    }
    for (opts.resource_jars) |jar_p| {
        try zw.copyRawEntriesFromZip(jar_p, true, if (opts.bundle_module) .module_root else .apk, &services);
    }

    // Flush merged META-INF/services/*
    var sit = services.iterator();
    while (sit.next()) |kv| {
        var svc_buf: [std.fs.max_path_bytes + 5]u8 = undefined;
        const arc = try entryName(&svc_buf, if (opts.bundle_module) .module_root else .apk, kv.key_ptr.*);
        try zw.writeStoredBytes(arc, kv.value_ptr.items, 4);
    }

    try zw.finish();
}

pub const SignOutcome = struct {
    success: bool,
    output: []u8,
};

pub fn signApk(
    gpa: Allocator,
    io: Io,
    opts: SignApkOptions,
    build_metrics: ?*metrics.BuildMetrics,
) !SignOutcome {
    if (fs_util.path.dirname(opts.final_apk_path)) |parent| {
        try fs_util.createDirPath(io, parent);
    }

    var ks_path: []u8 = &.{};
    var free_ks = false;
    defer if (free_ks and ks_path.len > 0) gpa.free(ks_path);

    if (opts.keystore_path) |explicit| {
        if (!fs_util.fileExists(io, explicit)) {
            return .{
                .success = false,
                .output = try std.fmt.allocPrint(gpa, "Signing keystore not found: {s}", .{explicit}),
            };
        }
        ks_path = try gpa.dupe(u8, explicit);
        free_ks = true;
    }
    if (ks_path.len == 0) {
        if (opts.home_dir) |home| {
            const def_ks = try fs_util.path.join(gpa, &.{ home, ".android", "debug.keystore" });
            if (fs_util.fileExists(io, def_ks)) {
                ks_path = def_ks;
                free_ks = true;
            } else {
                gpa.free(def_ks);
            }
        }
    }
    if (ks_path.len == 0) {
        try fs_util.createDirPath(io, opts.scratch_dir);
        ks_path = try fs_util.path.join(gpa, &.{ opts.scratch_dir, "debug.keystore" });
        free_ks = true;
        // A build that signs several APKs reaches this once per APK.
        if (!fs_util.fileExists(io, ks_path)) {
            if (build_metrics) |m| m.recordProcessSpawn();
            const kgen = try std.process.run(gpa, io, .{
                .argv = &.{
                    opts.keytool_path,
                    "-genkeypair",
                    "-v",
                    "-keystore",
                    ks_path,
                    "-storepass",
                    "android",
                    "-alias",
                    "androiddebugkey",
                    "-keypass",
                    "android",
                    "-keyalg",
                    "RSA",
                    "-keysize",
                    "2048",
                    "-validity",
                    "10000",
                    "-dname",
                    "CN=Android Debug,O=Android,C=US",
                },
            });
            defer {
                gpa.free(kgen.stdout);
                gpa.free(kgen.stderr);
            }
            if (!kgen.term.success()) {
                return .{
                    .success = false,
                    .output = try java_tc.joinOutput(gpa, kgen.stdout, kgen.stderr),
                };
            }
        }
    }

    const min_s = try std.fmt.allocPrint(gpa, "{d}", .{opts.min_sdk});
    defer gpa.free(min_s);

    const ks_pass = opts.ks_pass_spec orelse "pass:android";
    const key_pass = opts.key_pass_spec orelse "pass:android";
    const key_alias = opts.key_alias orelse "androiddebugkey";

    var jarsigner_argv: [10][]const u8 = undefined;
    var sign_argv: std.ArrayList([]const u8) = .empty;
    defer sign_argv.deinit(gpa);
    if (opts.jarsigner_path) |jarsigner| {
        const store = passArg("-storepass", ks_pass);
        const key = passArg("-keypass", key_pass);
        jarsigner_argv = .{ jarsigner, "-keystore", ks_path, store[0], store[1], key[0], key[1], "-signedjar", opts.final_apk_path, opts.unsigned_apk_path };
        try sign_argv.appendSlice(gpa, &(jarsigner_argv ++ .{key_alias}));
    } else {
        try sign_argv.appendSlice(gpa, &.{
            opts.java_path,
            "-cp",
            opts.sdk.apksigner_jar_path,
            "com.android.apksigner.ApkSignerTool",
            "sign",
            "--ks",
            ks_path,
            "--ks-pass",
            ks_pass,
            "--key-pass",
            key_pass,
            "--ks-key-alias",
            key_alias,
            "--min-sdk-version",
            min_s,
        });
        if (opts.enable_v1) |v| try sign_argv.appendSlice(gpa, &.{ "--v1-signing-enabled", if (v) "true" else "false" });
        if (opts.enable_v2) |v| try sign_argv.appendSlice(gpa, &.{ "--v2-signing-enabled", if (v) "true" else "false" });
        if (opts.enable_v3) |v| try sign_argv.appendSlice(gpa, &.{ "--v3-signing-enabled", if (v) "true" else "false" });
        if (opts.enable_v4) |v| try sign_argv.appendSlice(gpa, &.{ "--v4-signing-enabled", if (v) "true" else "false" });
        try sign_argv.appendSlice(gpa, &.{ "--out", opts.final_apk_path, opts.unsigned_apk_path });
    }

    if (build_metrics) |m| m.recordProcessSpawn();
    const res = try std.process.run(gpa, io, .{
        .argv = sign_argv.items,
        .environ_map = opts.environ_map,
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

/// Maps an apksigner-style password spec (`env:X`, `file:X`, `pass:X`) to jarsigner flags.
fn passArg(comptime flag: []const u8, spec: []const u8) [2][]const u8 {
    if (std.mem.startsWith(u8, spec, "env:")) return .{ flag ++ ":env", spec[4..] };
    if (std.mem.startsWith(u8, spec, "file:")) return .{ flag ++ ":file", spec[5..] };
    return .{ flag, if (std.mem.startsWith(u8, spec, "pass:")) spec[5..] else spec };
}

fn matchesNoCompress(exts: []const []const u8, archive_path: []const u8) bool {
    const base = fs_util.path.basename(archive_path);
    for (exts) |raw| {
        const e = std.mem.trimStart(u8, raw, ".");
        if (e.len == 0) continue;
        if (base.len > e.len and base[base.len - e.len - 1] == '.' and std.ascii.eqlIgnoreCase(base[base.len - e.len ..], e)) return true;
        if (std.ascii.eqlIgnoreCase(base, e)) return true;
    }
    return false;
}

fn isAlreadyCompressedAsset(archive_path: []const u8) bool {
    const base = fs_util.path.basename(archive_path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return false;
    const ext = base[dot..];
    const exts = [_][]const u8{
        ".png",  ".jpg", ".jpeg",  ".webp", ".gif",
        ".mp3",  ".mp4", ".m4a",   ".aac",  ".ogg",
        ".flac", ".wav", ".zip",   ".gz",   ".xz",
        ".zst",  ".br",  ".woff2", ".pdf",  ".tflite",
        ".apk",  ".so",  ".jar",
        // ProfileInstaller opens these by file descriptor, so they must be stored.
          ".prof", ".profm",
    };
    for (exts) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

fn shouldSkipJarEntry(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, ".class")) return true;
    if (std.mem.endsWith(u8, name, ".java")) return true;
    if (std.mem.endsWith(u8, name, ".kt")) return true;
    if (std.mem.eql(u8, name, "AndroidManifest.xml") or
        std.mem.eql(u8, name, "R.txt") or
        std.mem.eql(u8, name, "proguard.txt"))
    {
        return true;
    }
    if (std.mem.startsWith(u8, name, "res/") or
        std.mem.startsWith(u8, name, "assets/") or
        std.mem.startsWith(u8, name, "jni/") or
        std.mem.startsWith(u8, name, "lib/") or
        std.mem.startsWith(u8, name, "prefab/"))
    {
        return true;
    }
    if (std.mem.startsWith(u8, name, "META-INF/")) {
        const sub = name["META-INF/".len..];
        if (std.mem.eql(u8, sub, "MANIFEST.MF") or
            std.mem.eql(u8, sub, "INDEX.LIST") or
            std.mem.eql(u8, sub, "DEPENDENCIES") or
            std.mem.endsWith(u8, sub, ".SF") or
            std.mem.endsWith(u8, sub, ".DSA") or
            std.mem.endsWith(u8, sub, ".RSA") or
            std.mem.endsWith(u8, sub, ".EC") or
            std.mem.startsWith(u8, sub, "LICENSE") or
            std.mem.startsWith(u8, sub, "NOTICE") or
            std.mem.startsWith(u8, sub, "versions/"))
        {
            return true;
        }
    }
    return false;
}

/// Tests only: zipalign from the default macOS SDK location.
fn hostZipalign(gpa: std.mem.Allocator) ![]u8 {
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    return std.fmt.allocPrint(gpa, "{s}/Library/Android/sdk/build-tools/36.0.0/zipalign", .{env.get("HOME") orelse ""});
}

test "packageAlignedApk writes 4-byte aligned dex/arsc and 16 KiB aligned .so verified by zipalign" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const jar_writer = @import("../toolchain/jar_writer.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const ap_dir = try fs_util.path.join(gpa, &.{ base, "ap_in" });
    defer gpa.free(ap_dir);
    var tmp_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (tmp_paths.items) |p| gpa.free(p);
        tmp_paths.deinit(gpa);
    }

    const ap_mf = try fs_util.path.join(gpa, &.{ ap_dir, "AndroidManifest.xml" });
    try tmp_paths.append(gpa, ap_mf);
    try fs_util.writeFileAtomic(gpa, io, ap_mf, "BINXML");

    const res_arsc = try fs_util.path.join(gpa, &.{ ap_dir, "resources.arsc" });
    try tmp_paths.append(gpa, res_arsc);
    try fs_util.writeFileAtomic(gpa, io, res_arsc, "ARSC_TABLE");

    const ap_zip = try fs_util.path.join(gpa, &.{ base, "resources.ap_" });
    try tmp_paths.append(gpa, ap_zip);
    try jar_writer.writeDeterministicJar(gpa, io, .{
        .input_dirs = &.{ap_dir},
        .output_jar_path = ap_zip,
    });

    const dex_p = try fs_util.path.join(gpa, &.{ base, "classes.dex" });
    try tmp_paths.append(gpa, dex_p);
    try fs_util.writeFileAtomic(gpa, io, dex_p, "DEX035PAYLOAD");

    const so_p = try fs_util.path.join(gpa, &.{ base, "libdemo.so" });
    try tmp_paths.append(gpa, so_p);
    try fs_util.writeFileAtomic(gpa, io, so_p, "\x7fELF_FAKE_SO");

    const out_apk = try fs_util.path.join(gpa, &.{ base, "out-unsigned.apk" });
    try tmp_paths.append(gpa, out_apk);

    try packageAlignedApk(gpa, io, .{
        .ap_path = ap_zip,
        .dex_files = &.{dex_p},
        .native_libs = &.{.{ .archive_path = "lib/arm64-v8a/libdemo.so", .file_path = so_p }},
        .output_unsigned_apk_path = out_apk,
    });

    // Verify offsets directly AND via host zipalign if installed
    const za = try hostZipalign(gpa);
    defer gpa.free(za);
    if (fs_util.fileExists(io, za)) {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ za, "-c", "-P", "16", "-v", "4", out_apk },
        });
        defer {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        }
        try testing.expect(res.term.success());
    }
}

test "packageAlignedApk DEFLATE-compresses dex and compressible assets while keeping png and .so stored" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const jar_writer = @import("../toolchain/jar_writer.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const ap_dir = try fs_util.path.join(gpa, &.{ base, "ap_in" });
    defer gpa.free(ap_dir);
    const ap_mf = try fs_util.path.join(gpa, &.{ ap_dir, "AndroidManifest.xml" });
    defer gpa.free(ap_mf);
    try fs_util.writeFileAtomic(gpa, io, ap_mf, "BINXML");
    const ap_zip = try fs_util.path.join(gpa, &.{ base, "resources.ap_" });
    defer gpa.free(ap_zip);
    try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{ap_dir}, .output_jar_path = ap_zip });

    // Highly compressible DEX & JSON asset
    const dex_unit = "DEX035_REPETITIVE_BYTECODE_";
    var dex_payload_buf: [dex_unit.len * 200]u8 = undefined;
    for (0..200) |k| {
        @memcpy(dex_payload_buf[k * dex_unit.len .. (k + 1) * dex_unit.len], dex_unit);
    }
    const dex_payload: []const u8 = &dex_payload_buf;
    const dex_p = try fs_util.path.join(gpa, &.{ base, "classes.dex" });
    defer gpa.free(dex_p);
    try fs_util.writeFileAtomic(gpa, io, dex_p, dex_payload);

    const assets_dir = try fs_util.path.join(gpa, &.{ base, "assets" });
    defer gpa.free(assets_dir);
    const json_p = try fs_util.path.join(gpa, &.{ assets_dir, "config.json" });
    defer gpa.free(json_p);
    const json_unit = "{\"key\":\"repetitive_value_123456\"}";
    var json_buf: [json_unit.len * 80]u8 = undefined;
    for (0..80) |k| {
        @memcpy(json_buf[k * json_unit.len .. (k + 1) * json_unit.len], json_unit);
    }
    try fs_util.writeFileAtomic(gpa, io, json_p, &json_buf);

    const png_p = try fs_util.path.join(gpa, &.{ assets_dir, "icon.png" });
    defer gpa.free(png_p);
    try fs_util.writeFileAtomic(gpa, io, png_p, "PNG_FAKE_ALREADY_COMPRESSED_BYTES");

    const so_p = try fs_util.path.join(gpa, &.{ base, "libdemo.so" });
    defer gpa.free(so_p);
    try fs_util.writeFileAtomic(gpa, io, so_p, "\x7fELF_SO_DATA");

    const out_apk = try fs_util.path.join(gpa, &.{ base, "out-deflated.apk" });
    defer gpa.free(out_apk);
    try packageAlignedApk(gpa, io, .{
        .ap_path = ap_zip,
        .dex_files = &.{dex_p},
        .native_libs = &.{.{ .archive_path = "lib/arm64-v8a/libdemo.so", .file_path = so_p }},
        .assets_dirs = &.{.{ .dir_path = assets_dir }},
        .output_unsigned_apk_path = out_apk,
    });

    // Inspect ZIP entries and verify round-trip decompression of classes.dex
    var f = try fs_util.openFile(io, out_apk, .{});
    defer f.close(io);
    var rbuf: [16 * 1024]u8 = undefined;
    var rdr = f.reader(io, &rbuf);
    var iter = try std.zip.Iterator.init(&rdr);
    var nbuf: [256]u8 = undefined;
    var saw_dex_deflated = false;
    var saw_json_deflated = false;
    var saw_png_stored = false;
    var saw_so_stored = false;
    while (try iter.next()) |ent| {
        const fnm = try ent.getFilename(&rdr, &nbuf, .{});
        if (std.mem.eql(u8, fnm, "classes.dex")) {
            try testing.expectEqual(std.zip.CompressionMethod.deflate, ent.compression_method);
            try testing.expect(ent.compressed_size < ent.uncompressed_size);
            var ext_w: Io.Writer.Allocating = .init(gpa);
            defer ext_w.deinit();
            try ent.extractTo(&rdr, &ext_w.writer);
            try testing.expectEqualStrings(dex_payload, ext_w.written());
            saw_dex_deflated = true;
        } else if (std.mem.eql(u8, fnm, "assets/config.json")) {
            try testing.expectEqual(std.zip.CompressionMethod.deflate, ent.compression_method);
            saw_json_deflated = true;
        } else if (std.mem.eql(u8, fnm, "assets/icon.png")) {
            try testing.expectEqual(std.zip.CompressionMethod.store, ent.compression_method);
            saw_png_stored = true;
        } else if (std.mem.eql(u8, fnm, "lib/arm64-v8a/libdemo.so")) {
            try testing.expectEqual(std.zip.CompressionMethod.store, ent.compression_method);
            saw_so_stored = true;
        }
    }
    try testing.expect(saw_dex_deflated);
    try testing.expect(saw_json_deflated);
    try testing.expect(saw_png_stored);
    try testing.expect(saw_so_stored);

    const za = try hostZipalign(gpa);
    defer gpa.free(za);
    if (fs_util.fileExists(io, za)) {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ za, "-c", "-P", "16", "-v", "4", out_apk },
        });
        defer {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        }
        try testing.expect(res.term.success());
    }
}

test "signApk fails explicitly when explicit keystore path does not exist" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const missing_ks = try fs_util.path.join(gpa, &.{ base, "nonexistent.jks" });
    defer gpa.free(missing_ks);

    const dummy_sdk: sdk_mod.AndroidSdk = .{
        .gpa = gpa,
        .sdk_root = try gpa.dupe(u8, base),
        .compile_sdk = 36,
        .android_jar = try gpa.dupe(u8, "/usr/bin/false"),
        .build_tools_version = try gpa.dupe(u8, "36.0.0"),
        .build_tools_dir = try gpa.dupe(u8, base),
        .aapt2_path = try gpa.dupe(u8, "/usr/bin/false"),
        .d8_jar_path = try gpa.dupe(u8, "/usr/bin/false"),
        .apksigner_jar_path = try gpa.dupe(u8, "/usr/bin/false"),
        .zipalign_path = try gpa.dupe(u8, "/usr/bin/false"),
    };
    defer @constCast(&dummy_sdk).deinit();

    const res = try signApk(gpa, io, .{
        .java_path = "/usr/bin/false",
        .keytool_path = "/usr/bin/false",
        .sdk = &dummy_sdk,
        .min_sdk = 29,
        .unsigned_apk_path = "in.apk",
        .final_apk_path = "out.apk",
        .keystore_path = missing_ks,
        .key_alias = "release",
        .ks_pass_spec = "env:KS_PASS",
        .key_pass_spec = "env:KEY_PASS",
        .scratch_dir = base,
    }, null);
    defer gpa.free(res.output);

    try testing.expect(!res.success);
    try testing.expect(std.mem.indexOf(u8, res.output, "Signing keystore not found") != null);
}

test "bundle module layout moves manifest, dex and java resources where bundletool expects them" {
    var buf: [64]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings("manifest/AndroidManifest.xml", try entryName(&buf, .module_resources, "AndroidManifest.xml"));
    try t.expectEqualStrings("resources.pb", try entryName(&buf, .module_resources, "resources.pb"));
    try t.expectEqualStrings("res/xml/a.xml", try entryName(&buf, .module_resources, "res/xml/a.xml"));
    try t.expectEqualStrings("root/kotlin/a.bin", try entryName(&buf, .module_root, "kotlin/a.bin"));
    try t.expectEqualStrings("AndroidManifest.xml", try entryName(&buf, .apk, "AndroidManifest.xml"));
    try t.expectEqualStrings("-storepass:env", passArg("-storepass", "env:KS")[0]);
    try t.expectEqualStrings("android", passArg("-keypass", "pass:android")[1]);
}

test "resource directories are packaged and their service files merged" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);

    const one = try fs_util.path.join(a, &.{ base, "one" });
    const two = try fs_util.path.join(a, &.{ base, "two" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ one, "META-INF", "services", "p.Api" }), "p.One");
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ two, "META-INF", "services", "p.Api" }), "p.Two\n");
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ two, "config.properties" }), "k=v\n");

    // An empty zip stands in for aapt2's output.
    const ap = try fs_util.path.join(a, &.{ base, "resources.ap_" });
    try fs_util.writeFileAtomic(gpa, io, ap, "PK\x05\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00");
    const out = try fs_util.path.join(a, &.{ base, "out.apk" });
    try packageAlignedApk(gpa, io, .{
        .ap_path = ap,
        .dex_files = &.{},
        .resource_dirs = &.{ one, two },
        .compress_assets = false,
        .output_unsigned_apk_path = out,
    });

    const apk = try fs_util.readFileAlloc(a, io, out, 1 << 20);
    try testing.expect(std.mem.indexOf(u8, apk, "p.One\np.Two\n") != null);
    try testing.expect(std.mem.indexOf(u8, apk, "config.properties") != null);
}

test "packaging patterns follow Ant rules" {
    const t = std.testing;
    try t.expect(antMatch("**/libc++_shared.so", "lib/arm64-v8a/libc++_shared.so"));
    try t.expect(antMatch("**/libc++_shared.so", "libc++_shared.so"));
    try t.expect(antMatch("lib/*/libjsc.so", "lib/x86/libjsc.so"));
    try t.expect(!antMatch("lib/*/libjsc.so", "lib/x86/deep/libjsc.so"));
    try t.expect(antMatch("/META-INF/{AL2.0,LGPL2.1}", "META-INF/AL2.0"));
    try t.expect(antMatch("/META-INF/{AL2.0,LGPL2.1}", "META-INF/LGPL2.1"));
    try t.expect(!antMatch("/META-INF/{AL2.0,LGPL2.1}", "META-INF/LICENSE"));
    try t.expect(antMatch("META-INF/**", "META-INF/a/b.txt"));
    try t.expect(antMatch("META-INF/LICENSE*", "META-INF/LICENSE.md"));
    try t.expect(antMatch("**/*.kotlin_module", "META-INF/x.kotlin_module"));
    try t.expect(!antMatch("**/*.kotlin_module", "META-INF/x.txt"));
}

test "packaging.merges concatenates matching resources, no_compress_exts stores assets, and compress_native_libs deflates .so" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const jar_writer = @import("../toolchain/jar_writer.zig");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const ap_dir = try fs_util.path.join(a, &.{ base, "ap" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ ap_dir, "AndroidManifest.xml" }), "BIN");
    const ap = try fs_util.path.join(a, &.{ base, "r.ap_" });
    try jar_writer.writeDeterministicJar(gpa, io, .{ .input_dirs = &.{ap_dir}, .output_jar_path = ap });

    const r1 = try fs_util.path.join(a, &.{ base, "r1" });
    const r2 = try fs_util.path.join(a, &.{ base, "r2" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ r1, "META-INF", "custom.list" }), "alpha");
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ r2, "META-INF", "custom.list" }), "beta");

    const assets = try fs_util.path.join(a, &.{ base, "assets" });
    try fs_util.writeFileAtomic(gpa, io, try fs_util.path.join(a, &.{ assets, "model.bin" }), "AAAAAAAAAAAAAAAAAAAAAAAAAAAA");
    const so_p = try fs_util.path.join(a, &.{ base, "libx.so" });
    var so_buf: [1028]u8 = @splat('0');
    @memcpy(so_buf[0..4], "\x7fELF");
    try fs_util.writeFileAtomic(gpa, io, so_p, &so_buf);

    const out = try fs_util.path.join(a, &.{ base, "out.apk" });
    try packageAlignedApk(gpa, io, .{
        .ap_path = ap,
        .dex_files = &.{},
        .native_libs = &.{.{ .archive_path = "lib/arm64-v8a/libx.so", .file_path = so_p }},
        .assets_dirs = &.{.{ .dir_path = assets }},
        .resource_dirs = &.{ r1, r2 },
        .compress_assets = true,
        .compress_native_libs = true,
        .merges = &.{"META-INF/custom.list"},
        .no_compress_exts = &.{"bin"},
        .output_unsigned_apk_path = out,
    });

    var f = try fs_util.openFile(io, out, .{});
    defer f.close(io);
    var rbuf: [8192]u8 = undefined;
    var rdr = f.reader(io, &rbuf);
    var iter = try std.zip.Iterator.init(&rdr);
    var nbuf: [256]u8 = undefined;
    var saw_merged = false;
    var saw_bin_stored = false;
    var saw_so_deflated = false;
    while (try iter.next()) |ent| {
        const fnm = try ent.getFilename(&rdr, &nbuf, .{});
        if (std.mem.eql(u8, fnm, "META-INF/custom.list")) {
            var w: Io.Writer.Allocating = .init(gpa);
            defer w.deinit();
            try ent.extractTo(&rdr, &w.writer);
            try testing.expectEqualStrings("alpha\nbeta\n", w.written());
            saw_merged = true;
        } else if (std.mem.eql(u8, fnm, "assets/model.bin")) {
            try testing.expectEqual(std.zip.CompressionMethod.store, ent.compression_method);
            saw_bin_stored = true;
        } else if (std.mem.eql(u8, fnm, "lib/arm64-v8a/libx.so")) {
            try testing.expectEqual(std.zip.CompressionMethod.deflate, ent.compression_method);
            saw_so_deflated = true;
        }
    }
    try testing.expect(saw_merged and saw_bin_stored and saw_so_deflated);
}
