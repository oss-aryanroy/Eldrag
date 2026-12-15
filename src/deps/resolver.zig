const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const progress = @import("../progress.zig");
const fs_util = @import("../fs_util.zig");
const hash = @import("../hash.zig");
const metrics = @import("../metrics.zig");
const cas_mod = @import("../cache/cas.zig");
const model = @import("../model/build_model.zig");
const coords = @import("coords.zig");
const pom_mod = @import("pom.zig");
const gm_mod = @import("gradle_module.zig");

pub const ConflictStrategy = enum {
    highest,
    nearest,

    pub fn label(self: ConflictStrategy) []const u8 {
        return switch (self) {
            .highest => "highest",
            .nearest => "nearest",
        };
    }

    pub fn fromString(s: []const u8) ?ConflictStrategy {
        if (std.ascii.eqlIgnoreCase(s, "highest")) return .highest;
        if (std.ascii.eqlIgnoreCase(s, "nearest")) return .nearest;
        return null;
    }
};

pub const ResolveOptions = struct {
    offline: bool = false,
    strategy: ConflictStrategy = .highest,
    local_m2_dir: ?[]const u8 = null,
    /// When set, all downloaded .pom/.module/.jar/.aar files stay strictly inside
    /// `<ephemeral_dir>/...` and zero reads/writes touch CacheStore (`cas`).
    ephemeral_dir: ?[]const u8 = null,
    /// When set (e.g. "debug" or "release"), enables Android AAR + Gradle `.module`
    /// variant resolution and includes Google Maven as a default repository.
    android_build_type: ?[]const u8 = null,
    resolution_strategy: model.ResolutionStrategy = .{},
    /// Optional SHA-256 verification map from `gradle/verification-metadata.xml`
    /// keyed by `<group>:<artifact>:<version>:<filename>`.
    verification_hashes: ?*const std.StringHashMap([]const u8) = null,
    max_concurrency: usize = 24,
};

pub const ResolvedArtifact = struct {
    coord: coords.Coord,
    sha256: [64]u8,
    jar_path: []const u8,
    ext: []const u8 = "jar",
    size: u64,
    from_cache: bool,
    depth: u32,
};

pub const ConflictRecord = struct {
    group_artifact: []const u8,
    requested_versions: []const []const u8,
    selected_version: []const u8,
    strategy: ConflictStrategy,
};

pub const ResolveResult = struct {
    gpa: Allocator,
    arena: *std.heap.ArenaAllocator,
    artifacts: []ResolvedArtifact,
    conflicts: []ConflictRecord,
    downloaded_count: usize,
    cache_hits: usize,

    pub fn deinit(self: *ResolveResult) void {
        self.arena.deinit();
        self.gpa.destroy(self.arena);
    }
};

const CandidateVersion = struct {
    coord: coords.Coord,
    depth: u32,
    order_idx: usize,
    exclusions: []const model.Exclusion,
    is_platform: bool = false,
    is_enforced_platform: bool = false,
    expected_sha256: ?[]const u8 = null,
    skip_download: bool = false,
};

const QueueNode = struct {
    coord: coords.Coord,
    depth: u32,
    exclusions: []const model.Exclusion,
    is_platform: bool = false,
    is_enforced_platform: bool = false,
};

const DeferredDep = struct {
    group: []const u8,
    artifact: []const u8,
    classifier: ?[]const u8,
    ext: []const u8,
    depth: u32,
    exclusions: []const model.Exclusion,
    is_platform: bool,
};

const ModConstraint = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
};

pub const Resolver = struct {
    gpa: Allocator,
    io: Io,
    cas: ?*cas_mod.CacheStore,
    http_client: std.http.Client,
    options: ResolveOptions,
    build_metrics: ?*metrics.BuildMetrics = null,
    missing_mutex: Io.Mutex = .init,
    missing_rels: std.StringHashMap(void),

    pub fn init(
        gpa: Allocator,
        io: Io,
        cas: ?*cas_mod.CacheStore,
        options: ResolveOptions,
    ) Resolver {
        return .{
            .gpa = gpa,
            .io = io,
            .cas = cas,
            .http_client = .{ .allocator = gpa, .io = io },
            .options = options,
            .missing_rels = std.StringHashMap(void).init(gpa),
        };
    }

    pub fn deinit(self: *Resolver) void {
        var it = self.missing_rels.keyIterator();
        while (it.next()) |kp| self.gpa.free(kp.*);
        self.missing_rels.deinit();
        self.http_client.deinit();
    }

    fn isMissingRel(self: *Resolver, rel: []const u8) bool {
        self.missing_mutex.lockUncancelable(self.io);
        defer self.missing_mutex.unlock(self.io);
        return self.missing_rels.contains(rel);
    }

    fn markMissingRel(self: *Resolver, rel: []const u8) void {
        if (!std.mem.endsWith(u8, rel, ".pom") and !std.mem.endsWith(u8, rel, ".module")) return;
        self.missing_mutex.lockUncancelable(self.io);
        defer self.missing_mutex.unlock(self.io);
        if (self.missing_rels.contains(rel)) return;
        const dup = self.gpa.dupe(u8, rel) catch return;
        self.missing_rels.put(dup, {}) catch self.gpa.free(dup);
    }

    pub fn setMetrics(self: *Resolver, m: *metrics.BuildMetrics) void {
        self.build_metrics = m;
    }

    pub fn resolve(
        self: *Resolver,
        root_deps: []const model.ExternalDep,
        repos: []const model.RepoSpec,
    ) !ResolveResult {
        const arena = try self.gpa.create(std.heap.ArenaAllocator);
        errdefer self.gpa.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var effective_repos: std.ArrayList(model.RepoSpec) = .empty;
        for (repos) |r| try effective_repos.append(a, r);
        if (effective_repos.items.len == 0) {
            if (self.options.android_build_type != null) {
                try effective_repos.append(a, model.RepoSpec.google());
            }
            try effective_repos.append(a, model.RepoSpec.mavenCentral());
        } else if (self.options.android_build_type != null) {
            var has_google = false;
            var has_central = false;
            for (effective_repos.items) |r| {
                if (r.kind == .google) has_google = true;
                if (r.kind == .maven_central) has_central = true;
            }
            if (!has_google) try effective_repos.append(a, model.RepoSpec.google());
            if (!has_central) try effective_repos.append(a, model.RepoSpec.mavenCentral());
        }

        var pom_cache = std.StringHashMap(pom_mod.PomModel).init(a);
        var variant_cache = std.StringHashMap(?gm_mod.SelectedVariant).init(a);
        var visited = std.StringHashMap(void).init(a);
        var candidates_by_ga = std.StringHashMap(std.ArrayList(CandidateVersion)).init(a);
        var ga_order: std.ArrayList([]const u8) = .empty;
        var bom_constraints = std.StringHashMap([]const u8).init(a);
        var enforced_versions = std.StringHashMap([]const u8).init(a);
        var rejected_versions = std.StringHashMap(std.ArrayList([]const u8)).init(a);
        var mod_constraints = std.StringHashMap(ModConstraint).init(a);
        var mod_constraint_order: std.ArrayList([]const u8) = .empty;
        var applied_mod_constraints = std.StringHashMap(void).init(a);
        var deferred_deps: std.ArrayList(DeferredDep) = .empty;
        var dynamic_version_cache = std.StringHashMap([]const u8).init(a);
        var canon_parent = std.StringHashMap([]const u8).init(a);

        // Seed enforced versions from resolutionStrategy.force(...)
        for (self.options.resolution_strategy.forced_versions) |fv| {
            if (fv.version.len > 0) {
                const fga = try std.fmt.allocPrint(a, "{s}:{s}", .{ fv.group, fv.artifact });
                try enforced_versions.put(fga, try a.dupe(u8, fv.version));
            }
        }

        var queue: std.ArrayList(QueueNode) = .empty;
        for ([2]bool{ true, false }) |want_plat| {
            for (root_deps) |orig_d| {
                if (orig_d.is_platform != want_plat) continue;
                const d = try applyResolutionStrategy(a, self.options.resolution_strategy, orig_d);
                const d_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ d.group, d.artifact });
                if (d.rejected_versions.len > 0) {
                    const rent = try rejected_versions.getOrPut(d_ga);
                    if (!rent.found_existing) rent.value_ptr.* = .empty;
                    for (d.rejected_versions) |rv| try rent.value_ptr.append(a, try a.dupe(u8, rv));
                }
                const effective_ver = if (d.strict_version) |sv| blk: {
                    try enforced_versions.put(d_ga, try a.dupe(u8, sv));
                    break :blk sv;
                } else d.version;
                if (effective_ver.len == 0 or std.mem.eql(u8, effective_ver, "unspecified")) {
                    try deferred_deps.append(a, .{
                        .group = try a.dupe(u8, d.group),
                        .artifact = try a.dupe(u8, d.artifact),
                        .classifier = if (d.classifier) |c| try a.dupe(u8, c) else null,
                        .ext = try a.dupe(u8, d.ext),
                        .depth = 0,
                        .exclusions = d.exclusions,
                        .is_platform = d.is_platform,
                    });
                    continue;
                }
                try queue.append(a, .{
                    .coord = .{
                        .group = try a.dupe(u8, d.group),
                        .artifact = try a.dupe(u8, d.artifact),
                        .version = try a.dupe(u8, effective_ver),
                        .classifier = if (d.classifier) |c| try a.dupe(u8, c) else null,
                        .ext = try a.dupe(u8, d.ext),
                    },
                    .depth = 0,
                    .exclusions = d.exclusions,
                    .is_platform = d.is_platform,
                    .is_enforced_platform = d.is_enforced_platform,
                });
            }
        }

        var order_counter: usize = 0;
        var q_idx: usize = 0;

        while (true) {
            if (q_idx >= queue.items.len) {
                var woke_any = false;
                var rem_deferred: std.ArrayList(DeferredDep) = .empty;
                for (deferred_deps.items) |dd| {
                    const ga_k = try std.fmt.allocPrint(a, "{s}:{s}", .{ dd.group, dd.artifact });
                    if (bom_constraints.get(ga_k)) |bv| {
                        try queue.append(a, .{
                            .coord = .{
                                .group = dd.group,
                                .artifact = dd.artifact,
                                .version = bv,
                                .classifier = dd.classifier,
                                .ext = dd.ext,
                            },
                            .depth = dd.depth,
                            .exclusions = dd.exclusions,
                            .is_platform = dd.is_platform,
                        });
                        woke_any = true;
                    } else {
                        try rem_deferred.append(a, dd);
                    }
                }
                deferred_deps = rem_deferred;
                if (!woke_any) {
                    // Apply Gradle .module dependencyConstraints ONLY to GAs already in the graph (canonical KMP-aware)
                    var canon_highest = std.StringHashMap([]const u8).init(a);
                    for (ga_order.items) |existing_ga| {
                        const list = candidates_by_ga.get(existing_ga).?.items;
                        if (list.len == 0) continue;
                        const cga = findCanonGa(&canon_parent, existing_ga);
                        var cur_best = canon_highest.get(cga);
                        for (list) |c_item| {
                            if (cur_best == null or coords.compareMavenVersion(c_item.coord.version, cur_best.?) == .gt) {
                                cur_best = c_item.coord.version;
                            }
                        }
                        if (cur_best) |cb| {
                            try canon_highest.put(cga, cb);
                        }
                    }

                    for (mod_constraint_order.items) |c_ga| {
                        const mc = mod_constraints.get(c_ga).?;
                        const canon_cga = findCanonGa(&canon_parent, c_ga);
                        const highest_cur = canon_highest.get(canon_cga) orelse continue;
                        if (coords.compareMavenVersion(mc.version, highest_cur) == .gt) {
                            const applied_key = try std.fmt.allocPrint(a, "{s}:{s}", .{ c_ga, mc.version });
                            if (applied_mod_constraints.contains(applied_key)) continue;
                            try applied_mod_constraints.put(applied_key, {});
                            try queue.append(a, .{
                                .coord = .{
                                    .group = mc.group,
                                    .artifact = mc.artifact,
                                    .version = mc.version,
                                    .ext = "jar",
                                },
                                .depth = 1,
                                .exclusions = &.{},
                                .is_platform = false,
                            });
                            woke_any = true;
                        }
                    }
                }
                if (!woke_any) break;
            }

            const wave_start = q_idx;
            const wave_end = queue.items.len;
            try self.prefetchWaveMetadata(
                a,
                queue.items[wave_start..wave_end],
                effective_repos.items,
                &visited,
                &pom_cache,
            );

            while (q_idx < wave_end) : (q_idx += 1) {
                var node = queue.items[q_idx];

                if (isDynamicVersion(node.coord.version)) {
                    const dyn_k = try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{
                        node.coord.group, node.coord.artifact, node.coord.version,
                    });
                    if (dynamic_version_cache.get(dyn_k)) |resolved_v| {
                        node.coord.version = resolved_v;
                    } else {
                        const rv = try self.resolveDynamicVersion(a, node.coord, effective_repos.items, &self.http_client);
                        try dynamic_version_cache.put(dyn_k, rv);
                        node.coord.version = rv;
                    }
                }
                if (node.coord.file_url_override == null and std.mem.endsWith(u8, node.coord.version, "-SNAPSHOT") and !self.options.offline) {
                    if (try self.resolveSnapshotFilename(a, node.coord, effective_repos.items, &self.http_client)) |snap_file| {
                        node.coord.file_url_override = snap_file;
                    }
                }

                const full_k = try node.coord.fullKey(a);
                if (visited.contains(full_k)) continue;
                try visited.put(full_k, {});

                const ga = try node.coord.groupArtifactKey(a);

                const pom = try self.loadEffectivePom(a, node.coord, effective_repos.items, &pom_cache, 0);
                if (pom.relocation) |rel| {
                    const target_coord: coords.Coord = .{
                        .group = rel.group orelse node.coord.group,
                        .artifact = rel.artifact orelse node.coord.artifact,
                        .version = rel.version orelse node.coord.version,
                        .classifier = node.coord.classifier,
                        .ext = node.coord.ext,
                    };
                    const rga = try target_coord.groupArtifactKey(a);
                    if (!std.mem.eql(u8, ga, rga)) {
                        try unionGa(&canon_parent, ga, rga);
                    }
                    try queue.append(a, .{
                        .coord = target_coord,
                        .depth = node.depth,
                        .exclusions = node.exclusions,
                        .is_platform = node.is_platform,
                        .is_enforced_platform = node.is_enforced_platform,
                    });
                    continue;
                }

                if (node.is_platform) {
                    for (pom.dependency_management.items) |dm| {
                        if (dm.version) |dv| {
                            if (dv.len > 0) {
                                const dm_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ dm.group, dm.artifact });
                                if (!bom_constraints.contains(dm_ga)) {
                                    try bom_constraints.put(dm_ga, try a.dupe(u8, dv));
                                }
                                if (node.is_enforced_platform and !enforced_versions.contains(dm_ga)) {
                                    try enforced_versions.put(dm_ga, try a.dupe(u8, dv));
                                }
                            }
                        }
                    }
                }

                const sel_variant = try self.loadModuleVariant(a, node.coord, &pom, effective_repos.items, &variant_cache);
                if (sel_variant) |sv| {
                    if (sv.owner_group) |og| {
                        if (sv.owner_artifact) |oa| {
                            const oga = try std.fmt.allocPrint(a, "{s}:{s}", .{ og, oa });
                            if (!std.mem.eql(u8, ga, oga)) {
                                try unionGa(&canon_parent, ga, oga);
                            }
                        }
                    }
                    if (sv.available_at) |redir| {
                        const rga = try std.fmt.allocPrint(a, "{s}:{s}", .{ redir.group, redir.artifact });
                        if (!std.mem.eql(u8, ga, rga)) {
                            try unionGa(&canon_parent, rga, ga);
                        }
                        try queue.append(a, .{
                            .coord = .{
                                .group = redir.group,
                                .artifact = redir.artifact,
                                .version = redir.version,
                                .classifier = node.coord.classifier,
                                .ext = node.coord.ext,
                            },
                            .depth = node.depth,
                            .exclusions = node.exclusions,
                            .is_platform = node.is_platform or sv.is_platform,
                        });
                        continue;
                    }

                    for (sv.constraints) |c| {
                        if (c.version) |cv| {
                            if (cv.len > 0) {
                                const c_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ c.group, c.artifact });
                                if (mod_constraints.get(c_ga)) |prev| {
                                    if (coords.compareMavenVersion(cv, prev.version) == .gt) {
                                        try mod_constraints.put(c_ga, .{
                                            .group = try a.dupe(u8, c.group),
                                            .artifact = try a.dupe(u8, c.artifact),
                                            .version = try a.dupe(u8, cv),
                                        });
                                    }
                                } else {
                                    try mod_constraint_order.append(a, c_ga);
                                    try mod_constraints.put(c_ga, .{
                                        .group = try a.dupe(u8, c.group),
                                        .artifact = try a.dupe(u8, c.artifact),
                                        .version = try a.dupe(u8, cv),
                                    });
                                }
                                if ((node.is_platform or sv.is_platform) and !bom_constraints.contains(c_ga)) {
                                    try bom_constraints.put(c_ga, try a.dupe(u8, cv));
                                }
                                if (node.is_enforced_platform and !enforced_versions.contains(c_ga)) {
                                    try enforced_versions.put(c_ga, try a.dupe(u8, cv));
                                }
                            }
                        }
                    }
                }

                var cand_coord = node.coord;
                var expected_sha: ?[]const u8 = null;
                var is_bom_only = node.is_platform or std.mem.eql(u8, pom.packaging, "pom");
                if (sel_variant) |sv| {
                    if (pickModuleArtifactFile(sv.files)) |mf| {
                        cand_coord.file_url_override = mf.url;
                        cand_coord.ext = if (std.mem.endsWith(u8, mf.url, ".aar"))
                            "aar"
                        else if (std.mem.endsWith(u8, mf.url, ".jar"))
                            "jar"
                        else
                            cand_coord.ext;
                        expected_sha = mf.sha256;
                        is_bom_only = sv.is_platform;
                    } else if (sv.is_platform) {
                        is_bom_only = true;
                    }
                } else if (std.mem.eql(u8, pom.packaging, "aar")) {
                    cand_coord.ext = "aar";
                }

                if (!is_bom_only or (node.depth == 0 and !node.is_platform and !std.mem.eql(u8, pom.packaging, "pom"))) {
                    const entry = try candidates_by_ga.getOrPut(ga);
                    if (!entry.found_existing) {
                        entry.value_ptr.* = .empty;
                        try ga_order.append(a, ga);
                    }
                    try entry.value_ptr.append(a, .{
                        .coord = cand_coord,
                        .depth = node.depth,
                        .order_idx = order_counter,
                        .exclusions = node.exclusions,
                        .is_platform = node.is_platform,
                        .expected_sha256 = expected_sha,
                        .skip_download = is_bom_only,
                    });
                    order_counter += 1;
                }

                if (sel_variant) |sv| {
                    for (sv.dependencies) |dep| {
                        if (isExcluded(dep.group, dep.artifact, node.exclusions)) continue;
                        if (dep.rejects.len > 0) {
                            const rej_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ dep.group, dep.artifact });
                            const rent = try rejected_versions.getOrPut(rej_ga);
                            if (!rent.found_existing) rent.value_ptr.* = .empty;
                            for (dep.rejects) |rv| try rent.value_ptr.append(a, try a.dupe(u8, rv));
                        }
                        if (dep.strict) {
                            if (dep.version) |strict_v| {
                                const s_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ dep.group, dep.artifact });
                                if (!enforced_versions.contains(s_ga)) try enforced_versions.put(s_ga, try a.dupe(u8, strict_v));
                            }
                        }

                        var merged_excl: std.ArrayList(model.Exclusion) = .empty;
                        for (node.exclusions) |ex| try merged_excl.append(a, ex);
                        for (dep.excludes) |ex| try merged_excl.append(a, ex);

                        const dep_ver = dep.version orelse blk: {
                            const d_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ dep.group, dep.artifact });
                            if (bom_constraints.get(d_ga)) |bv| break :blk bv;
                            if (pom.lookupManagedDep(dep.group, dep.artifact)) |mg| {
                                if (mg.version) |mv| break :blk mv;
                            }
                            try deferred_deps.append(a, .{
                                .group = dep.group,
                                .artifact = dep.artifact,
                                .classifier = null,
                                .ext = "jar",
                                .depth = node.depth + 1,
                                .exclusions = merged_excl.items,
                                .is_platform = dep.is_platform,
                            });
                            continue;
                        };
                        if (dep_ver.len == 0) continue;

                        try queue.append(a, .{
                            .coord = .{
                                .group = dep.group,
                                .artifact = dep.artifact,
                                .version = dep_ver,
                                .ext = "jar",
                            },
                            .depth = node.depth + 1,
                            .exclusions = merged_excl.items,
                            .is_platform = dep.is_platform,
                        });
                    }
                } else {
                    for (pom.dependencies.items) |dep| {
                        if (dep.optional) continue;
                        const sc = dep.scope;
                        if (!std.mem.eql(u8, sc, "compile") and !std.mem.eql(u8, sc, "runtime") and sc.len > 0) {
                            continue;
                        }
                        if (isExcluded(dep.group, dep.artifact, node.exclusions)) continue;

                        var merged_excl: std.ArrayList(model.Exclusion) = .empty;
                        for (node.exclusions) |ex| try merged_excl.append(a, ex);
                        for (dep.exclusions.items) |ex| try merged_excl.append(a, ex);

                        const ext = if (dep.type_str.len > 0 and
                            !std.mem.eql(u8, dep.type_str, "bundle") and
                            !std.mem.eql(u8, dep.type_str, "orbit"))
                            dep.type_str
                        else
                            "jar";

                        const dep_ver = dep.version orelse blk: {
                            const d_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ dep.group, dep.artifact });
                            if (bom_constraints.get(d_ga)) |bv| break :blk bv;
                            try deferred_deps.append(a, .{
                                .group = dep.group,
                                .artifact = dep.artifact,
                                .classifier = dep.classifier,
                                .ext = ext,
                                .depth = node.depth + 1,
                                .exclusions = merged_excl.items,
                                .is_platform = false,
                            });
                            continue;
                        };
                        if (dep_ver.len == 0) continue;

                        try queue.append(a, .{
                            .coord = .{
                                .group = dep.group,
                                .artifact = dep.artifact,
                                .version = dep_ver,
                                .classifier = dep.classifier,
                                .ext = ext,
                            },
                            .depth = node.depth + 1,
                            .exclusions = merged_excl.items,
                            .is_platform = false,
                        });
                    }
                }
            }
        }

        // Re-add rejects/strict handling exclusively for Gradle .module dependencies (first match)
        // Ensure every enforced version for a GA already in the graph is present as a candidate
        // (e.g. enforcedPlatform downgrading a transitive dependency to a version not yet fetched).
        var e_it = enforced_versions.iterator();
        while (e_it.next()) |kv| {
            const ega = kv.key_ptr.*;
            const ever = kv.value_ptr.*;
            const list = candidates_by_ga.get(ega) orelse continue;
            var have = false;
            for (list.items) |cand| {
                if (std.mem.eql(u8, cand.coord.version, ever)) {
                    have = true;
                    break;
                }
            }
            if (!have) {
                const colon = std.mem.indexOfScalar(u8, ega, ':') orelse continue;
                const grp = ega[0..colon];
                const art = ega[colon + 1 ..];
                const ec: coords.Coord = .{ .group = grp, .artifact = art, .version = ever, .ext = list.items[0].coord.ext };
                const fk = try ec.fullKey(a);
                if (!visited.contains(fk)) {
                    try visited.put(fk, {});
                    const epom = try self.loadEffectivePom(a, ec, effective_repos.items, &pom_cache, 0);
                    var cand_c = ec;
                    if (std.mem.eql(u8, epom.packaging, "aar")) cand_c.ext = "aar";
                    try candidates_by_ga.getPtr(ega).?.append(a, .{
                        .coord = cand_c,
                        .depth = list.items[0].depth,
                        .order_idx = order_counter,
                        .exclusions = list.items[0].exclusions,
                        .is_platform = false,
                        .skip_download = std.mem.eql(u8, epom.packaging, "pom"),
                    });
                    order_counter += 1;
                }
            }
        }

        // Merge candidate versions across canonical (KMP / relocated) group:artifact keys
        var merged_by_canon = std.StringHashMap(std.ArrayList(CandidateVersion)).init(a);
        var canon_order: std.ArrayList([]const u8) = .empty;
        for (ga_order.items) |ga| {
            const list = candidates_by_ga.get(ga).?.items;
            if (list.len == 0) continue;
            const cga = findCanonGa(&canon_parent, ga);
            const ent = try merged_by_canon.getOrPut(cga);
            if (!ent.found_existing) {
                ent.value_ptr.* = .empty;
                try canon_order.append(a, cga);
            }
            for (list) |cand| {
                try ent.value_ptr.append(a, cand);
            }
        }

        // Select winning versions and record conflicts
        var winners: std.ArrayList(CandidateVersion) = .empty;
        var conflicts: std.ArrayList(ConflictRecord) = .empty;
        const is_android = self.options.android_build_type != null;

        for (canon_order.items) |cga| {
            const raw_list = merged_by_canon.get(cga).?.items;
            if (raw_list.len == 0) continue;

            // Filter out rejected versions
            var filtered_list: std.ArrayList(CandidateVersion) = .empty;
            for (raw_list) |cand| {
                const cand_ga = try cand.coord.groupArtifactKey(a);
                if (isVersionRejected(&rejected_versions, cand_ga, cand.coord.version) or
                    isVersionRejected(&rejected_versions, cga, cand.coord.version))
                {
                    continue;
                }
                try filtered_list.append(a, cand);
            }
            if (filtered_list.items.len == 0) return error.DependencyVersionRejected;
            const list = filtered_list.items;

            const enforced_ver: ?[]const u8 = enforced_versions.get(cga) orelse blk: {
                for (list) |cand| {
                    const cand_ga = try cand.coord.groupArtifactKey(a);
                    if (enforced_versions.get(cand_ga)) |ev| break :blk ev;
                }
                break :blk null;
            };

            var distinct_vers: std.ArrayList([]const u8) = .empty;
            var best = list[0];

            for (list) |cand| {
                var seen = false;
                for (distinct_vers.items) |dv| {
                    if (std.mem.eql(u8, dv, cand.coord.version)) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) try distinct_vers.append(a, cand.coord.version);

                if (enforced_ver) |ev| {
                    const cand_enf = std.mem.eql(u8, cand.coord.version, ev);
                    const best_enf = std.mem.eql(u8, best.coord.version, ev);
                    if (cand_enf and !best_enf) {
                        best = cand;
                        continue;
                    }
                    if (!cand_enf and best_enf) continue;
                }

                const replace = switch (self.options.strategy) {
                    .highest => blk: {
                        const ver_ord = coords.compareMavenVersion(cand.coord.version, best.coord.version);
                        if (ver_ord == .gt) break :blk true;
                        if (ver_ord == .eq) {
                            break :blk preferPlatformVariant(cand.coord, best.coord, is_android);
                        }
                        break :blk false;
                    },
                    .nearest => cand.depth < best.depth or (cand.depth == best.depth and cand.order_idx < best.order_idx),
                };
                if (replace) best = cand;
            }

            if (distinct_vers.items.len > 1) {
                if (self.options.resolution_strategy.fail_on_version_conflict and enforced_ver == null) {
                    return error.VersionConflict;
                }
                try conflicts.append(a, .{
                    .group_artifact = cga,
                    .requested_versions = distinct_vers.items,
                    .selected_version = best.coord.version,
                    .strategy = self.options.strategy,
                });
            }
            try winners.append(a, best);
        }

        // Prune transitive artifacts reachable only from evicted/losing dependency versions
        var reachable_gas = std.StringHashMap(void).init(a);
        if (conflicts.items.len > 0) {
            var winner_map = std.StringHashMap(CandidateVersion).init(a);
            for (winners.items) |w| {
                try winner_map.put(findCanonGa(&canon_parent, try w.coord.groupArtifactKey(a)), w);
            }
            var prune_q: std.ArrayList(QueueNode) = .empty;
            for (root_deps) |d| {
                const ga_k = try std.fmt.allocPrint(a, "{s}:{s}", .{ d.group, d.artifact });
                if (winner_map.get(findCanonGa(&canon_parent, ga_k))) |w| {
                    try prune_q.append(a, .{ .coord = w.coord, .depth = 0, .exclusions = d.exclusions });
                }
            }
            var p_idx: usize = 0;
            while (p_idx < prune_q.items.len) : (p_idx += 1) {
                const pnode = prune_q.items[p_idx];
                const pga = findCanonGa(&canon_parent, try pnode.coord.groupArtifactKey(a));
                if (reachable_gas.contains(pga)) continue;
                try reachable_gas.put(pga, {});

                const pk = try gavKey(a, pnode.coord);
                if (variant_cache.get(pk)) |maybe_sv| {
                    if (maybe_sv) |sv| {
                        if (sv.available_at) |redir| {
                            const rga = try std.fmt.allocPrint(a, "{s}:{s}", .{ redir.group, redir.artifact });
                            if (winner_map.get(findCanonGa(&canon_parent, rga))) |rw| {
                                try prune_q.append(a, .{ .coord = rw.coord, .depth = pnode.depth, .exclusions = pnode.exclusions });
                            }
                            continue;
                        }
                        for (sv.dependencies) |dep| {
                            if (dep.is_platform) continue;
                            if (isExcluded(dep.group, dep.artifact, pnode.exclusions)) continue;
                            const dep_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ dep.group, dep.artifact });
                            if (winner_map.get(findCanonGa(&canon_parent, dep_ga))) |dw| {
                                var merged_excl: std.ArrayList(model.Exclusion) = .empty;
                                for (pnode.exclusions) |ex| try merged_excl.append(a, ex);
                                for (dep.excludes) |ex| try merged_excl.append(a, ex);
                                try prune_q.append(a, .{ .coord = dw.coord, .depth = pnode.depth + 1, .exclusions = merged_excl.items });
                            }
                        }
                        continue;
                    }
                }

                const pm = pom_cache.get(pk) orelse continue;
                if (pm.relocation) |rel| {
                    const rga = try std.fmt.allocPrint(a, "{s}:{s}", .{
                        rel.group orelse pnode.coord.group,
                        rel.artifact orelse pnode.coord.artifact,
                    });
                    if (winner_map.get(findCanonGa(&canon_parent, rga))) |rw| {
                        try prune_q.append(a, .{ .coord = rw.coord, .depth = pnode.depth, .exclusions = pnode.exclusions });
                    }
                    continue;
                }
                for (pm.dependencies.items) |dep| {
                    if (dep.optional) continue;
                    const sc = dep.scope;
                    if (!std.mem.eql(u8, sc, "compile") and !std.mem.eql(u8, sc, "runtime") and sc.len > 0) continue;
                    if (isExcluded(dep.group, dep.artifact, pnode.exclusions)) continue;
                    const dep_ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ dep.group, dep.artifact });
                    if (winner_map.get(findCanonGa(&canon_parent, dep_ga))) |dw| {
                        var merged_excl: std.ArrayList(model.Exclusion) = .empty;
                        for (pnode.exclusions) |ex| try merged_excl.append(a, ex);
                        for (dep.exclusions.items) |ex| try merged_excl.append(a, ex);
                        try prune_q.append(a, .{ .coord = dw.coord, .depth = pnode.depth + 1, .exclusions = merged_excl.items });
                    }
                }
            }
        }

        // Detect kotlin-stdlib >= 1.8.0 (which subsumes legacy kotlin-stdlib-jdk7/jdk8 < 1.8.0)
        var stdlib_ge_18 = false;
        for (winners.items) |win| {
            if (std.mem.eql(u8, win.coord.group, "org.jetbrains.kotlin") and
                std.mem.eql(u8, win.coord.artifact, "kotlin-stdlib") and
                coords.compareMavenVersion(win.coord.version, "1.8.0") != .lt)
            {
                stdlib_ge_18 = true;
                break;
            }
        }

        // Filter final download targets
        var targets: std.ArrayList(CandidateVersion) = .empty;
        for (winners.items) |win| {
            if (win.skip_download) continue;
            if (stdlib_ge_18 and
                std.mem.eql(u8, win.coord.group, "org.jetbrains.kotlin") and
                (std.mem.eql(u8, win.coord.artifact, "kotlin-stdlib-jdk7") or std.mem.eql(u8, win.coord.artifact, "kotlin-stdlib-jdk8")) and
                coords.compareMavenVersion(win.coord.version, "1.8.0") == .lt)
            {
                continue;
            }
            if (conflicts.items.len > 0) {
                const wga = findCanonGa(&canon_parent, try win.coord.groupArtifactKey(a));
                if (!reachable_gas.contains(wga)) continue;
            }
            if (pom_cache.get(try gavKey(a, win.coord))) |pm| {
                if (std.mem.eql(u8, pm.packaging, "pom") and win.coord.file_url_override == null) continue;
            }
            try targets.append(a, win);
        }

        const dl_res = try self.fetchArtifactsParallel(a, targets.items, effective_repos.items);

        var downloaded_count: usize = 0;
        var cache_hits: usize = 0;
        for (dl_res) |art| {
            if (art.from_cache) {
                cache_hits += 1;
            } else {
                downloaded_count += 1;
            }
        }

        std.mem.sort(ResolvedArtifact, dl_res, {}, struct {
            fn lessThan(_: void, x: ResolvedArtifact, y: ResolvedArtifact) bool {
                const g = std.mem.order(u8, x.coord.group, y.coord.group);
                if (g != .eq) return g == .lt;
                const ar = std.mem.order(u8, x.coord.artifact, y.coord.artifact);
                if (ar != .eq) return ar == .lt;
                return std.mem.order(u8, x.coord.version, y.coord.version) == .lt;
            }
        }.lessThan);

        if (self.build_metrics) |m| {
            m.deps_resolved_count += dl_res.len;
            m.deps_from_cache_count += cache_hits;
        }

        return .{
            .gpa = self.gpa,
            .arena = arena,
            .artifacts = dl_res,
            .conflicts = conflicts.items,
            .downloaded_count = downloaded_count,
            .cache_hits = cache_hits,
        };
    }

    const PrefetchJob = struct {
        coord: coords.Coord,
        rel_pom: []const u8,
        rel_mod: []const u8,
        pom_bytes: ?[]u8 = null,
        mod_bytes: ?[]u8 = null,
        err: ?anyerror = null,
    };

    fn prefetchWaveMetadata(
        self: *Resolver,
        a: Allocator,
        wave: []const QueueNode,
        repos: []const model.RepoSpec,
        visited: *const std.StringHashMap(void),
        pom_cache: *const std.StringHashMap(pom_mod.PomModel),
    ) !void {
        if (wave.len == 0) return;

        var seen_keys = std.StringHashMap(void).init(a);
        var jobs: std.ArrayList(PrefetchJob) = .empty;
        for (wave) |node| {
            if (isDynamicVersion(node.coord.version)) continue;
            const k = try node.coord.fullKey(a);
            const gav_k = try gavKey(a, node.coord);
            if (visited.contains(k) or pom_cache.contains(gav_k) or seen_keys.contains(k)) continue;
            try seen_keys.put(k, {});
            const rel_pom = try node.coord.repoRelativePath(a, "pom");
            const rel_mod = try node.coord.repoRelativePath(a, "module");
            try jobs.append(a, .{
                .coord = node.coord,
                .rel_pom = rel_pom,
                .rel_mod = rel_mod,
            });
        }
        if (jobs.items.len == 0) return;

        const want_mod = self.options.android_build_type != null;
        var next_idx = std.atomic.Value(usize).init(0);
        const Ctx = struct {
            resolver: *Resolver,
            repos: []const model.RepoSpec,
            jobs: []PrefetchJob,
            next_idx: *std.atomic.Value(usize),
            want_mod: bool,

            fn run(ctx: *@This()) void {
                var client: std.http.Client = .{ .allocator = ctx.resolver.gpa, .io = ctx.resolver.io };
                defer client.deinit();

                while (true) {
                    const idx = ctx.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= ctx.jobs.len) break;
                    var job = &ctx.jobs[idx];

                    const pom_res = ctx.resolver.fetchRawToStorageWithClient(
                        ctx.resolver.gpa,
                        &client,
                        job.rel_pom,
                        ctx.repos,
                        .pom,
                        false,
                        null,
                    ) catch |err| {
                        if (err != error.ArtifactNotFound) job.err = err;
                        continue;
                    };

                    if (pom_res.local_path) |lp| ctx.resolver.gpa.free(lp);
                    job.pom_bytes = pom_res.raw_bytes;
                    const check_mod = ctx.want_mod or (if (job.pom_bytes) |pb| std.mem.indexOf(u8, pb, "published-with-gradle-metadata") != null else false);
                    if (check_mod) {
                        if (ctx.resolver.fetchRawToStorageWithClient(
                            ctx.resolver.gpa,
                            &client,
                            job.rel_mod,
                            ctx.repos,
                            .pom,
                            false,
                            null,
                        )) |mod_res| {
                            if (mod_res.local_path) |lp| ctx.resolver.gpa.free(lp);
                            job.mod_bytes = mod_res.raw_bytes;
                        } else |_| {}
                    }
                }
            }
        };

        var ctx: Ctx = .{
            .resolver = self,
            .repos = repos,
            .jobs = jobs.items,
            .next_idx = &next_idx,
            .want_mod = want_mod,
        };

        const workers = @min(@max(1, self.options.max_concurrency), jobs.items.len);
        if (workers <= 1) {
            ctx.run();
        } else {
            var threads = try self.gpa.alloc(std.Thread, workers);
            defer self.gpa.free(threads);
            var spawned: usize = 0;
            errdefer for (threads[0..spawned]) |t| t.join();
            while (spawned < workers) : (spawned += 1) {
                threads[spawned] = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
            }
            for (threads[0..spawned]) |t| t.join();
        }

        var first_err: ?anyerror = null;
        for (jobs.items) |*j| {
            if (j.pom_bytes) |pb| self.gpa.free(pb);
            if (j.mod_bytes) |mb| self.gpa.free(mb);
            if (first_err == null) first_err = j.err;
        }
        if (first_err) |err| return err;
    }

    const DownloadSlot = struct {
        sha256: [64]u8 = @splat('0'),
        path: []u8 = &.{},
        ext: []const u8 = "jar",
        size: u64 = 0,
        from_cache: bool = false,
        err: ?anyerror = null,
    };

    fn fetchArtifactsParallel(
        self: *Resolver,
        a: Allocator,
        targets: []const CandidateVersion,
        repos: []const model.RepoSpec,
    ) ![]ResolvedArtifact {
        if (targets.len == 0) return try a.alloc(ResolvedArtifact, 0);

        const slots = try self.gpa.alloc(DownloadSlot, targets.len);
        defer {
            for (slots) |s| {
                if (s.path.len > 0) self.gpa.free(s.path);
            }
            self.gpa.free(slots);
        }
        @memset(slots, .{});

        var next_idx = std.atomic.Value(usize).init(0);
        const Ctx = struct {
            resolver: *Resolver,
            targets: []const CandidateVersion,
            repos: []const model.RepoSpec,
            slots: []DownloadSlot,
            next_idx: *std.atomic.Value(usize),

            fn run(ctx: *@This()) void {
                var client: std.http.Client = .{ .allocator = ctx.resolver.gpa, .io = ctx.resolver.io };
                defer client.deinit();

                while (true) {
                    const idx = ctx.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= ctx.targets.len) break;

                    const cand = ctx.targets[idx];
                    const rel = cand.coord.repoRelativePath(ctx.resolver.gpa, null) catch |err| {
                        ctx.slots[idx].err = err;
                        continue;
                    };
                    defer ctx.resolver.gpa.free(rel);

                    const res = ctx.resolver.fetchRawToStorageWithClient(
                        ctx.resolver.gpa,
                        &client,
                        rel,
                        ctx.repos,
                        .dep,
                        true,
                        cand.expected_sha256,
                    ) catch |err| {
                        if (err == error.ArtifactNotFound and std.mem.eql(u8, cand.coord.ext, "pom")) {
                            continue;
                        }
                        ctx.slots[idx].err = err;
                        continue;
                    };
                    if (ctx.resolver.options.verification_hashes) |vm| {
                        const fnm = cand.coord.file_url_override orelse std.fmt.allocPrint(ctx.resolver.gpa, "{s}-{s}.{s}", .{
                            cand.coord.artifact, cand.coord.version, cand.coord.ext,
                        }) catch null;
                        defer if (cand.coord.file_url_override == null) {
                            if (fnm) |f| ctx.resolver.gpa.free(f);
                        };
                        if (fnm) |f| {
                            if (std.fmt.allocPrint(ctx.resolver.gpa, "{s}:{s}:{s}:{s}", .{
                                cand.coord.group, cand.coord.artifact, cand.coord.version, f,
                            }) catch null) |vkey| {
                                defer ctx.resolver.gpa.free(vkey);
                                if (vm.get(vkey)) |exp| {
                                    if (!std.ascii.eqlIgnoreCase(exp, &res.sha256)) {
                                        if (res.local_path) |lp| ctx.resolver.gpa.free(lp);
                                        if (res.raw_bytes) |rb| ctx.resolver.gpa.free(rb);
                                        ctx.slots[idx].err = error.DependencyVerificationFailed;
                                        continue;
                                    }
                                }
                            }
                        }
                    }
                    ctx.slots[idx] = .{
                        .sha256 = res.sha256,
                        .path = res.local_path orelse &.{},
                        .ext = cand.coord.ext,
                        .size = res.size,
                        .from_cache = res.from_cache,
                    };
                    if (res.raw_bytes) |rb| ctx.resolver.gpa.free(rb);
                }
            }
        };

        var ctx: Ctx = .{
            .resolver = self,
            .targets = targets,
            .repos = repos,
            .slots = slots,
            .next_idx = &next_idx,
        };

        const workers = @min(@max(1, self.options.max_concurrency), targets.len);
        if (workers <= 1) {
            ctx.run();
        } else {
            var threads = try self.gpa.alloc(std.Thread, workers);
            defer self.gpa.free(threads);
            var spawned: usize = 0;
            errdefer for (threads[0..spawned]) |t| t.join();
            while (spawned < workers) : (spawned += 1) {
                threads[spawned] = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
            }
            for (threads[0..spawned]) |t| t.join();
        }

        var out: std.ArrayList(ResolvedArtifact) = .empty;
        for (slots, targets) |slot, cand| {
            if (slot.err) |err| {
                if (err == error.ArtifactNotFound and !@import("builtin").is_test) {
                    progress.interrupt();
                    std.debug.print("eldrag: artifact not found: {s}:{s}:{s} (.{s})\n", .{
                        cand.coord.group, cand.coord.artifact, cand.coord.version, cand.coord.ext,
                    });
                }
                return err;
            }
            if (slot.path.len == 0) continue;
            try out.append(a, .{
                .coord = cand.coord,
                .sha256 = slot.sha256,
                .jar_path = try a.dupe(u8, slot.path),
                .ext = try a.dupe(u8, cand.coord.ext),
                .size = slot.size,
                .from_cache = slot.from_cache,
                .depth = cand.depth,
            });
        }
        return out.items;
    }

    fn loadEffectivePom(
        self: *Resolver,
        a: Allocator,
        coord: coords.Coord,
        repos: []const model.RepoSpec,
        pom_cache: *std.StringHashMap(pom_mod.PomModel),
        depth: u8,
    ) anyerror!pom_mod.PomModel {
        const key = try gavKey(a, coord);
        if (pom_cache.get(key)) |cached| return cached;

        if (depth > 16) return error.PomParentCycle;

        const rel = try coord.repoRelativePath(a, "pom");
        const fetched = self.fetchRawToStorageWithClient(
            self.gpa,
            &self.http_client,
            rel,
            repos,
            .pom,
            false,
            null,
        ) catch |err| switch (err) {
            error.ArtifactNotFound => {
                var empty_pom = pom_mod.PomModel.init(a);
                empty_pom.group_id = coord.group;
                empty_pom.artifact_id = coord.artifact;
                empty_pom.version = coord.version;
                try pom_cache.put(key, empty_pom);
                return empty_pom;
            },
            else => return err,
        };
        defer {
            if (fetched.local_path) |lp| self.gpa.free(lp);
        }

        const xml = if (fetched.raw_bytes) |rb| blk: {
            defer self.gpa.free(rb);
            break :blk try a.dupe(u8, rb);
        } else if (self.cas) |cas_ptr|
            try cas_ptr.readBlobAlloc(a, &fetched.sha256, 16 * 1024 * 1024)
        else
            return error.ArtifactNotFound;

        var pom = try pom_mod.parsePom(a, xml);
        if (pom.group_id.len == 0) pom.group_id = coord.group;
        if (pom.artifact_id.len == 0) pom.artifact_id = coord.artifact;
        if (pom.version.len == 0) pom.version = coord.version;

        if (pom.parent) |par| {
            if (par.group.len > 0 and par.artifact.len > 0 and par.version.len > 0) {
                const par_coord: coords.Coord = .{
                    .group = par.group,
                    .artifact = par.artifact,
                    .version = par.version,
                    .ext = "pom",
                };
                const parent_pom = try self.loadEffectivePom(a, par_coord, repos, pom_cache, depth + 1);
                try pom_mod.mergeParent(a, &pom, &parent_pom);
            }
        }

        try pom_mod.interpolatePom(a, &pom);

        var bom_entries: std.ArrayList(pom_mod.PomDep) = .empty;
        for (pom.dependency_management.items) |dm| {
            if (std.mem.eql(u8, dm.scope, "import") and std.mem.eql(u8, dm.type_str, "pom")) {
                if (dm.version) |bv| {
                    const bom_coord: coords.Coord = .{
                        .group = dm.group,
                        .artifact = dm.artifact,
                        .version = bv,
                        .ext = "pom",
                    };
                    const bom_pom = self.loadEffectivePom(a, bom_coord, repos, pom_cache, depth + 1) catch continue;
                    for (bom_pom.dependency_management.items) |bd| {
                        try bom_entries.append(a, bd);
                    }
                }
            }
        }
        for (bom_entries.items) |be| {
            if (pom.lookupManagedDep(be.group, be.artifact) == null) {
                try pom.dependency_management.append(a, be);
            }
        }

        try pom_mod.interpolatePom(a, &pom);
        try pom_cache.put(key, pom);
        return pom;
    }

    fn loadModuleVariant(
        self: *Resolver,
        a: Allocator,
        coord: coords.Coord,
        pom: *const pom_mod.PomModel,
        repos: []const model.RepoSpec,
        variant_cache: *std.StringHashMap(?gm_mod.SelectedVariant),
    ) !?gm_mod.SelectedVariant {
        if (self.options.android_build_type == null and !pom.has_gradle_metadata) {
            return null;
        }
        const key = try gavKey(a, coord);
        if (variant_cache.get(key)) |cached| return cached;

        const rel = try coord.repoRelativePath(a, "module");
        const fetched = self.fetchRawToStorageWithClient(
            self.gpa,
            &self.http_client,
            rel,
            repos,
            .pom,
            false,
            null,
        ) catch |err| switch (err) {
            error.ArtifactNotFound => {
                try variant_cache.put(key, null);
                return null;
            },
            else => return err,
        };
        defer {
            if (fetched.local_path) |lp| self.gpa.free(lp);
        }

        const mod_bytes = if (fetched.raw_bytes) |rb| blk: {
            defer self.gpa.free(rb);
            break :blk try a.dupe(u8, rb);
        } else if (self.cas) |cas_ptr|
            try cas_ptr.readBlobAlloc(a, &fetched.sha256, 16 * 1024 * 1024)
        else {
            try variant_cache.put(key, null);
            return null;
        };

        const query: gm_mod.VariantQuery = .{
            .build_type = self.options.android_build_type orelse "release",
            .android = self.options.android_build_type != null,
            .api_only = false,
        };
        const sel = gm_mod.parseAndSelectVariant(a, self.gpa, mod_bytes, query) catch null;
        try variant_cache.put(key, sel);
        return sel;
    }

    const StoredBlob = struct {
        sha256: [64]u8,
        size: u64,
        from_cache: bool,
        local_path: ?[]u8 = null,
        raw_bytes: ?[]u8 = null,
    };

    fn fetchRawToStorageWithClient(
        self: *Resolver,
        gpa: Allocator,
        client: *std.http.Client,
        rel: []const u8,
        repos: []const model.RepoSpec,
        kind: cas_mod.BlobKind,
        materialize_view: bool,
        expected_sha256: ?[]const u8,
    ) !StoredBlob {
        if (self.isMissingRel(rel)) return error.ArtifactNotFound;

        if (self.options.ephemeral_dir) |eph| {
            const eph_path = try fs_util.path.join(gpa, &.{ eph, rel });
            errdefer gpa.free(eph_path);

            if (fs_util.fileExists(self.io, eph_path)) {
                const hr = try hash.sha256FileWithSize(self.io, eph_path);
                const raw = if (!materialize_view)
                    try fs_util.readFileAlloc(gpa, self.io, eph_path, 32 * 1024 * 1024)
                else
                    null;
                return .{
                    .sha256 = hr.hex,
                    .size = hr.size,
                    .from_cache = false,
                    .local_path = eph_path,
                    .raw_bytes = raw,
                };
            }

            // 1. Try local/file repos first in declared order
            for (repos) |repo| {
                if (try self.tryLocalRepoFile(gpa, repo, rel)) |local_p| {
                    defer gpa.free(local_p);
                    try fs_util.copyFileCreatingParents(self.io, local_p, eph_path);
                    const hr = try hash.sha256FileWithSize(self.io, eph_path);
                    const raw = if (!materialize_view)
                        try fs_util.readFileAlloc(gpa, self.io, eph_path, 32 * 1024 * 1024)
                    else
                        null;
                    return .{
                        .sha256 = hr.hex,
                        .size = hr.size,
                        .from_cache = false,
                        .local_path = eph_path,
                        .raw_bytes = raw,
                    };
                }
            }

            // 2. Try remote HTTP repos (prioritizing Google vs Maven Central by coordinate namespace)
            if (!self.options.offline) {
                const prefer_google = isGoogleNamespaceRel(rel);
                for ([2]bool{ true, false }) |want_match| {
                    for (repos) |repo| {
                        if (!isHttpRepo(repo)) continue;
                        if (!repoAllowsRel(repo, rel)) continue;
                        const matches_pref = (repo.kind == .google) == prefer_google;
                        if (matches_pref != want_match) continue;

                        const eff_rel = if (repo.kind == .ivy)
                            (try formatIvyRelFromMavenRel(gpa, repo.ivy_pattern, rel)) orelse try gpa.dupe(u8, rel)
                        else
                            try gpa.dupe(u8, rel);
                        defer gpa.free(eff_rel);
                        const url = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ repo.url, eff_rel });
                        defer gpa.free(url);
                        if (try httpGetAllocWithClient(gpa, self.io, client, url)) |bytes| {
                            errdefer gpa.free(bytes);
                            try self.verifyVerificationMetadata(rel, bytes);
                            try verifyArtifactSha(gpa, self.io, client, url, bytes, kind, expected_sha256, false);
                            if (self.build_metrics) |m| m.recordDownload(bytes.len);
                            try fs_util.writeFileAtomic(gpa, self.io, eph_path, bytes);
                            const hr = hash.sha256Bytes(bytes);
                            if (materialize_view) {
                                const sz = bytes.len;
                                gpa.free(bytes);
                                return .{
                                    .sha256 = hr,
                                    .size = sz,
                                    .from_cache = false,
                                    .local_path = eph_path,
                                };
                            } else {
                                return .{
                                    .sha256 = hr,
                                    .size = bytes.len,
                                    .from_cache = false,
                                    .local_path = eph_path,
                                    .raw_bytes = bytes,
                                };
                            }
                        }
                    }
                }
            }

            if (self.options.local_m2_dir) |m2| {
                const local_p = try fs_util.path.join(gpa, &.{ m2, rel });
                defer gpa.free(local_p);
                if (fs_util.fileExists(self.io, local_p)) {
                    try fs_util.copyFileCreatingParents(self.io, local_p, eph_path);
                    const hr = try hash.sha256FileWithSize(self.io, eph_path);
                    const raw = if (!materialize_view)
                        try fs_util.readFileAlloc(gpa, self.io, eph_path, 32 * 1024 * 1024)
                    else
                        null;
                    return .{
                        .sha256 = hr.hex,
                        .size = hr.size,
                        .from_cache = false,
                        .local_path = eph_path,
                        .raw_bytes = raw,
                    };
                }
            }

            self.markMissingRel(rel);
            return error.ArtifactNotFound;
        }

        const cas_ptr = self.cas orelse return error.CacheStoreRequired;
        const coord_key = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ kind.label(), rel });
        defer gpa.free(coord_key);

        if (try cas_ptr.getCoordRef(gpa, coord_key)) |cr_val| {
            var cr = cr_val;
            defer cr.deinit(gpa);
            if (cas_ptr.hasValidBlob(&cr.sha256)) {
                const ext = pathExtension(rel);
                const view = if (materialize_view) try cas_ptr.ensureArtifactView(gpa, &cr.sha256, ext) else null;
                return .{
                    .sha256 = cr.sha256,
                    .size = cr.size,
                    .from_cache = true,
                    .local_path = view,
                };
            }
        }

        for (repos) |repo| {
            if (try self.tryLocalRepoFile(gpa, repo, rel)) |local_p| {
                defer gpa.free(local_p);
                const put_res = try cas_ptr.putFile(local_p, kind);
                try cas_ptr.putCoordRef(coord_key, &put_res.sha256, put_res.size, local_p);
                const ext = pathExtension(rel);
                const view = if (materialize_view) try cas_ptr.ensureArtifactView(gpa, &put_res.sha256, ext) else null;
                return .{
                    .sha256 = put_res.sha256,
                    .size = put_res.size,
                    .from_cache = put_res.deduplicated,
                    .local_path = view,
                };
            }
        }

        const is_module_rel = std.mem.endsWith(u8, rel, ".module");
        if (is_module_rel) {
            const nomod_key = try std.fmt.allocPrint(gpa, "nomod:{s}", .{rel});
            defer gpa.free(nomod_key);
            if (try cas_ptr.getCoordRef(gpa, nomod_key)) |nr_val| {
                var nr = nr_val;
                nr.deinit(gpa);
                self.markMissingRel(rel);
                return error.ArtifactNotFound;
            }
        }

        if (!self.options.offline) {
            const prefer_google = isGoogleNamespaceRel(rel);
            for ([2]bool{ true, false }) |want_match| {
                for (repos) |repo| {
                    if (!isHttpRepo(repo)) continue;
                    if (!repoAllowsRel(repo, rel)) continue;
                    const matches_pref = (repo.kind == .google) == prefer_google;
                    if (matches_pref != want_match) continue;

                    const eff_rel = if (repo.kind == .ivy)
                        (try formatIvyRelFromMavenRel(gpa, repo.ivy_pattern, rel)) orelse try gpa.dupe(u8, rel)
                    else
                        try gpa.dupe(u8, rel);
                    defer gpa.free(eff_rel);
                    const url = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ repo.url, eff_rel });
                    defer gpa.free(url);
                    if (try httpGetAllocWithClient(gpa, self.io, client, url)) |bytes| {
                        errdefer gpa.free(bytes);
                        try self.verifyVerificationMetadata(rel, bytes);
                        try verifyArtifactSha(gpa, self.io, client, url, bytes, kind, expected_sha256, true);
                        if (self.build_metrics) |m| m.recordDownload(bytes.len);
                        const put_res = try cas_ptr.putBytes(bytes, kind);
                        try cas_ptr.putCoordRef(coord_key, &put_res.sha256, put_res.size, url);
                        const ext = pathExtension(rel);
                        const view = if (materialize_view) try cas_ptr.ensureArtifactView(gpa, &put_res.sha256, ext) else null;
                        return .{
                            .sha256 = put_res.sha256,
                            .size = put_res.size,
                            .from_cache = false,
                            .local_path = view,
                            .raw_bytes = if (materialize_view) blk: {
                                gpa.free(bytes);
                                break :blk null;
                            } else bytes,
                        };
                    }
                }
            }
        }

        if (self.options.local_m2_dir) |m2| {
            const local_p = try fs_util.path.join(gpa, &.{ m2, rel });
            defer gpa.free(local_p);
            if (fs_util.fileExists(self.io, local_p)) {
                const put_res = try cas_ptr.putFile(local_p, kind);
                try cas_ptr.putCoordRef(coord_key, &put_res.sha256, put_res.size, local_p);
                const ext = pathExtension(rel);
                const view = if (materialize_view) try cas_ptr.ensureArtifactView(gpa, &put_res.sha256, ext) else null;
                return .{
                    .sha256 = put_res.sha256,
                    .size = put_res.size,
                    .from_cache = put_res.deduplicated,
                    .local_path = view,
                };
            }
        }

        if (is_module_rel and !self.options.offline) {
            if (cas_ptr.putBytes("", .pom)) |empty_put| {
                const nomod_key = try std.fmt.allocPrint(gpa, "nomod:{s}", .{rel});
                defer gpa.free(nomod_key);
                cas_ptr.putCoordRef(nomod_key, &empty_put.sha256, 0, "missing") catch {};
            } else |_| {}
        }
        self.markMissingRel(rel);
        return error.ArtifactNotFound;
    }

    fn verifyVerificationMetadata(self: *Resolver, rel: []const u8, bytes: []const u8) !void {
        const vm = self.options.verification_hashes orelse return;
        const parts = splitMavenRel(rel) orelse return;
        var grp_buf: [256]u8 = undefined;
        if (parts.group_slash.len > grp_buf.len) return;
        @memcpy(grp_buf[0..parts.group_slash.len], parts.group_slash);
        std.mem.replaceScalar(u8, grp_buf[0..parts.group_slash.len], '/', '.');
        const key = try std.fmt.allocPrint(self.gpa, "{s}:{s}:{s}:{s}", .{
            grp_buf[0..parts.group_slash.len], parts.artifact, parts.version, parts.filename,
        });
        defer self.gpa.free(key);
        if (vm.get(key)) |expected_sha| {
            const actual = hash.sha256Bytes(bytes);
            if (!std.ascii.eqlIgnoreCase(expected_sha, &actual)) {
                return error.DependencyVerificationFailed;
            }
        }
    }

    fn tryLocalRepoFile(self: *Resolver, gpa: Allocator, repo: model.RepoSpec, rel: []const u8) !?[]u8 {
        if (!repoAllowsRel(repo, rel)) return null;
        const eff_rel = if (repo.kind == .ivy)
            (try formatIvyRelFromMavenRel(gpa, repo.ivy_pattern, rel)) orelse try gpa.dupe(u8, rel)
        else
            try gpa.dupe(u8, rel);
        defer gpa.free(eff_rel);
        if (repo.kind == .maven_local) {
            if (self.options.local_m2_dir) |m2| {
                const local_p = try fs_util.path.join(gpa, &.{ m2, eff_rel });
                if (fs_util.fileExists(self.io, local_p)) return local_p;
                gpa.free(local_p);
            }
            return null;
        }
        if (std.mem.startsWith(u8, repo.url, "file://") or fs_util.path.isAbsolute(repo.url)) {
            const base_dir = if (std.mem.startsWith(u8, repo.url, "file://"))
                repo.url["file://".len..]
            else
                repo.url;
            const local_p = try fs_util.path.join(gpa, &.{ base_dir, eff_rel });
            if (fs_util.fileExists(self.io, local_p)) return local_p;
            gpa.free(local_p);
            return null;
        }
        return null;
    }

    fn resolveSnapshotFilename(
        self: *Resolver,
        a: Allocator,
        coord: coords.Coord,
        repos: []const model.RepoSpec,
        client: *std.http.Client,
    ) !?[]const u8 {
        const group_slash = try a.dupe(u8, coord.group);
        std.mem.replaceScalar(u8, group_slash, '.', '/');
        const meta_rel = try std.fmt.allocPrint(a, "{s}/{s}/{s}/maven-metadata.xml", .{ group_slash, coord.artifact, coord.version });
        for (repos) |repo| {
            if (!repoAllowsCoord(repo, coord.group, coord.artifact, coord.version)) continue;
            var xml_bytes: ?[]const u8 = null;
            if (isHttpRepo(repo) and !self.options.offline) {
                const url = try std.fmt.allocPrint(a, "{s}/{s}", .{ repo.url, meta_rel });
                if (httpGetAllocWithClient(self.gpa, self.io, client, url) catch null) |raw| {
                    defer self.gpa.free(raw);
                    xml_bytes = try a.dupe(u8, raw);
                }
            }
            if (xml_bytes) |xml| {
                if (try parseSnapshotMetadata(a, xml, coord.artifact, coord.version, coord.ext, coord.classifier)) |fnm| {
                    return fnm;
                }
            }
        }
        return null;
    }

    fn resolveDynamicVersion(
        self: *Resolver,
        a: Allocator,
        coord: coords.Coord,
        repos: []const model.RepoSpec,
        client: *std.http.Client,
    ) ![]const u8 {
        const meta_rel = try coord.metadataRelativePath(a);
        for (repos) |repo| {
            if (!repoAllowsCoord(repo, coord.group, coord.artifact, coord.version)) continue;
            var xml_bytes: ?[]const u8 = null;
            if (std.mem.startsWith(u8, repo.url, "file://") or fs_util.path.isAbsolute(repo.url)) {
                const base = if (std.mem.startsWith(u8, repo.url, "file://")) repo.url["file://".len..] else repo.url;
                const p = try fs_util.path.join(a, &.{ base, meta_rel });
                xml_bytes = fs_util.readFileAlloc(a, self.io, p, 4 * 1024 * 1024) catch null;
            } else if (isHttpRepo(repo) and !self.options.offline) {
                const url = try std.fmt.allocPrint(a, "{s}/{s}", .{ repo.url, meta_rel });
                if (httpGetAllocWithClient(self.gpa, self.io, client, url) catch null) |raw| {
                    defer self.gpa.free(raw);
                    xml_bytes = try a.dupe(u8, raw);
                }
            }

            if (xml_bytes) |xml| {
                const vers = try parseMavenMetadataVersions(a, xml);
                if (std.mem.eql(u8, coord.version, "+") or std.mem.eql(u8, coord.version, "latest.release")) {
                    if (extractXmlTag(xml, "release")) |rel_v| {
                        return try a.dupe(u8, rel_v);
                    }
                }
                if (std.mem.eql(u8, coord.version, "latest.integration")) {
                    if (extractXmlTag(xml, "latest")) |lat_v| {
                        return try a.dupe(u8, lat_v);
                    }
                }
                if (coords.pickBestVersionFromList(vers, coord.version)) |best| {
                    return try a.dupe(u8, best);
                }
            }
        }
        return coords.parseSimpleConcreteFromRange(coord.version) orelse coord.version;
    }
};

pub const RepoAuth = struct {
    /// The repository URL, without a trailing slash.
    url: []const u8,
    header: std.http.Header,
};

/// Set once, before anything is resolved, so every resolver of the build (tools included) can log in.
pub var repo_auth: []const RepoAuth = &.{};

/// Uploads one file. Redirects are refused: a login must not follow them, and a body cannot be replayed.
pub fn httpPut(gpa: Allocator, io: Io, url: []const u8, bytes: []const u8) !void {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var req = try client.request(.PUT, try std.Uri.parse(url), .{ .redirect_behavior = .unhandled, .extra_headers = authFor(url) });
    defer req.deinit();
    if (req.connection) |conn| applySocketTimeouts(conn.stream_reader.stream);
    const body = try gpa.dupe(u8, bytes);
    defer gpa.free(body);
    try req.sendBodyComplete(body);
    const response = try req.receiveHead(&.{});
    switch (response.head.status) {
        .ok, .created, .accepted, .no_content => {},
        else => |status| {
            progress.interrupt();
            std.debug.print("eldrag: HTTP {d} uploading {s}\n", .{ @backingInt(status), url });
            return error.UploadFailed;
        },
    }
}

/// null when the repository has no such file.
pub fn httpFetch(gpa: Allocator, io: Io, url: []const u8) !?[]u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    return httpGet(gpa, &client, url, 3);
}

/// Never over plain HTTP, except to this machine.
fn authFor(url: []const u8) []const std.http.Header {
    const local = std.mem.startsWith(u8, url, "http://localhost") or std.mem.startsWith(u8, url, "http://127.0.0.1");
    if (!local and !std.mem.startsWith(u8, url, "https://")) return &.{};
    for (repo_auth) |*auth| {
        if (std.mem.startsWith(u8, url, auth.url) and url.len > auth.url.len and url[auth.url.len] == '/') {
            return @as(*const [1]std.http.Header, &auth.header);
        }
    }
    return &.{};
}

fn applySocketTimeouts(stream: Io.net.Stream) void {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) return;
    const tv: std.posix.timeval = .{ .sec = 20, .usec = 0 };
    std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}

fn httpGetAllocWithClient(
    gpa: Allocator,
    io: Io,
    client: *std.http.Client,
    url: []const u8,
) !?[]u8 {
    _ = io;
    return httpGet(gpa, client, url, 3);
}

fn httpGet(gpa: Allocator, client: *std.http.Client, url: []const u8, hops: u8) anyerror!?[]u8 {
    const uri = try std.Uri.parse(url);
    const auth = authFor(url);
    var last_err: ?anyerror = null;
    progress.downloading(url);

    var attempt: u8 = 0;
    while (attempt < 3) : (attempt += 1) {
        var req = client.request(.GET, uri, .{
            // With a login attached, redirects are followed by hand so it cannot go to another host.
            .redirect_behavior = if (auth.len > 0) .unhandled else .init(3),
            .keep_alive = (attempt == 0),
            .extra_headers = auth,
        }) catch |err| switch (err) {
            error.ConnectionRefused, error.NetworkUnreachable => return null,
            else => {
                last_err = err;
                if (attempt + 1 < 3) continue;
                return err;
            },
        };
        defer req.deinit();

        if (req.connection) |conn| {
            applySocketTimeouts(conn.stream_reader.stream);
        }

        req.sendBodiless() catch |err| {
            if (req.connection) |conn| conn.closing = true;
            last_err = err;
            continue;
        };

        var redirect_buffer: [8 * 1024]u8 = undefined;
        var response = req.receiveHead(&redirect_buffer) catch |err| {
            if (req.connection) |conn| conn.closing = true;
            last_err = err;
            continue;
        };

        // Re-apply socket timeouts in case receiveHead followed a redirect onto a new connection.
        if (req.connection) |conn| {
            applySocketTimeouts(conn.stream_reader.stream);
        }

        if (auth.len > 0 and response.head.status.class() == .redirect) {
            const location = response.head.location orelse return null;
            if (req.connection) |conn| conn.closing = true;
            if (hops == 0) return error.TooManyHttpRedirects;
            const next = if (std.mem.startsWith(u8, location, "/"))
                try std.fmt.allocPrint(gpa, "{s}{s}", .{ url[0 .. std.mem.indexOfScalarPos(u8, url, std.mem.indexOf(u8, url, "//").? + 2, '/') orelse url.len], location })
            else
                try gpa.dupe(u8, location);
            defer gpa.free(next);
            return httpGet(gpa, client, next, hops - 1);
        }
        // A refused login is not a missing artifact: report it, and never remember it as absent.
        if (response.head.status == .unauthorized or (response.head.status == .forbidden and authFor(url).len > 0)) {
            if (req.connection) |conn| conn.closing = true;
            progress.interrupt();
            std.debug.print("eldrag: HTTP {d} for {s}: check this repository's credentials\n", .{ @backingInt(response.head.status), url });
            return error.RepositoryUnauthorized;
        }
        if (response.head.status != .ok) {
            if (req.connection) |conn| conn.closing = true;
            return null;
        }

        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buffer.len > 0) gpa.free(decompress_buffer);

        var transfer_buffer: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

        var body: Io.Writer.Allocating = .init(gpa);
        defer body.deinit();

        // In pieces, so a large jar shows its bytes arriving.
        const failed: ?anyerror = while (true) {
            const n = reader.stream(&body.writer, .limited(256 * 1024)) catch |err| break if (err == error.EndOfStream) null else err;
            progress.received(url, n, false);
        };
        if (failed) |err| {
            if (req.connection) |conn| conn.closing = true;
            last_err = if (err == error.ReadFailed) response.bodyErr() orelse err else err;
            continue;
        }
        progress.received(url, 0, true);

        return try gpa.dupe(u8, body.written());
    }

    return last_err orelse error.HttpRequestFailed;
}

fn verifyArtifactSha(
    gpa: Allocator,
    io: Io,
    client: *std.http.Client,
    url: []const u8,
    bytes: []const u8,
    kind: cas_mod.BlobKind,
    expected_sha256: ?[]const u8,
    allow_sidecar: bool,
) !void {
    if (expected_sha256) |exp| {
        if (exp.len >= 64) {
            const actual = hash.sha256Bytes(bytes);
            if (!std.ascii.eqlIgnoreCase(exp[0..64], &actual)) {
                return error.ChecksumMismatch;
            }
            return;
        }
    }
    if (allow_sidecar and kind == .dep) {
        const sha_url = try std.fmt.allocPrint(gpa, "{s}.sha256", .{url});
        defer gpa.free(sha_url);
        if (httpGetAllocWithClient(gpa, io, client, sha_url) catch null) |expected_raw| {
            defer gpa.free(expected_raw);
            const expected = std.mem.trim(u8, expected_raw, " \t\r\n");
            if (expected.len >= 64) {
                const actual = hash.sha256Bytes(bytes);
                if (!std.ascii.eqlIgnoreCase(expected[0..64], &actual)) {
                    return error.ChecksumMismatch;
                }
            }
        }
    }
}

fn isLocalRepo(repo: model.RepoSpec) bool {
    return repo.kind == .maven_local or std.mem.startsWith(u8, repo.url, "file://") or fs_util.path.isAbsolute(repo.url);
}

fn isHttpRepo(repo: model.RepoSpec) bool {
    if (isLocalRepo(repo)) return false;
    if (std.mem.indexOfScalar(u8, repo.url, '$') != null) return false;
    return std.mem.startsWith(u8, repo.url, "http://") or std.mem.startsWith(u8, repo.url, "https://");
}

fn isGoogleNamespaceRel(rel: []const u8) bool {
    return std.mem.startsWith(u8, rel, "androidx/") or
        std.mem.startsWith(u8, rel, "com/android/") or
        std.mem.startsWith(u8, rel, "com/google/android/") or
        std.mem.startsWith(u8, rel, "com/google/firebase/");
}

fn gavKey(a: Allocator, coord: coords.Coord) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ coord.group, coord.artifact, coord.version });
}

fn findCanonGa(parents: *const std.StringHashMap([]const u8), ga: []const u8) []const u8 {
    var cur = ga;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        const next = parents.get(cur) orelse break;
        if (std.mem.eql(u8, next, cur)) break;
        cur = next;
    }
    return cur;
}

fn unionGa(parents: *std.StringHashMap([]const u8), a_ga: []const u8, b_ga: []const u8) !void {
    const ra = findCanonGa(parents, a_ga);
    const rb = findCanonGa(parents, b_ga);
    if (std.mem.eql(u8, ra, rb)) return;
    try parents.put(ra, rb);
}

fn preferPlatformVariant(cand: coords.Coord, best: coords.Coord, is_android: bool) bool {
    if (is_android) {
        const cand_pref = std.mem.endsWith(u8, cand.artifact, "-android") or std.mem.eql(u8, cand.ext, "aar");
        const best_pref = std.mem.endsWith(u8, best.artifact, "-android") or std.mem.eql(u8, best.ext, "aar");
        return cand_pref and !best_pref;
    }
    const cand_pref = std.mem.endsWith(u8, cand.artifact, "-jvm");
    const best_pref = std.mem.endsWith(u8, best.artifact, "-jvm");
    return cand_pref and !best_pref;
}

fn pickModuleArtifactFile(files: []const gm_mod.ModuleFile) ?gm_mod.ModuleFile {
    if (files.len == 0) return null;
    for (files) |f| {
        if (std.mem.endsWith(u8, f.url, ".aar")) return f;
    }
    for (files) |f| {
        if (std.mem.endsWith(u8, f.url, ".jar")) return f;
    }
    return files[0];
}

fn pathExtension(rel: []const u8) []const u8 {
    if (std.mem.endsWith(u8, rel, ".aar")) return "aar";
    if (std.mem.endsWith(u8, rel, ".pom")) return "pom";
    return "jar";
}

fn isDynamicVersion(ver: []const u8) bool {
    return coords.isDynamicVersion(ver);
}

const MavenRelParts = struct {
    group_slash: []const u8,
    artifact: []const u8,
    version: []const u8,
    filename: []const u8,
};

fn splitMavenRel(rel: []const u8) ?MavenRelParts {
    const s3 = std.mem.lastIndexOfScalar(u8, rel, '/') orelse return null;
    if (s3 == 0) return null;
    const s2 = std.mem.lastIndexOfScalar(u8, rel[0..s3], '/') orelse return null;
    if (s2 == 0) return null;
    const s1 = std.mem.lastIndexOfScalar(u8, rel[0..s2], '/') orelse return null;
    if (s1 == 0) return null;
    return .{
        .group_slash = rel[0..s1],
        .artifact = rel[s1 + 1 .. s2],
        .version = rel[s2 + 1 .. s3],
        .filename = rel[s3 + 1 ..],
    };
}

pub fn repoAllowsCoord(repo: model.RepoSpec, group: []const u8, artifact: []const u8, version: []const u8) bool {
    const cf = repo.content orelse return true;
    const is_snap = coords.containsIgnoreCase(version, "-snapshot");
    if (cf.releases_only and is_snap) return false;
    if (cf.snapshots_only and !is_snap) return false;
    for (cf.exclude_groups) |eg| {
        if (std.mem.eql(u8, eg, group)) return false;
    }
    var ga_buf: [256]u8 = undefined;
    const ga = std.fmt.bufPrint(&ga_buf, "{s}:{s}", .{ group, artifact }) catch "";
    for (cf.exclude_modules) |em| {
        if (std.mem.eql(u8, em, ga)) return false;
    }
    if (cf.include_groups.len > 0 or cf.include_group_by_regex.len > 0 or cf.include_modules.len > 0) {
        var matched = false;
        for (cf.include_groups) |ig| {
            if (std.mem.eql(u8, ig, group)) matched = true;
        }
        for (cf.include_group_by_regex) |pat| {
            // Simple prefix/wildcard matching for Gradle group regexes like `com\.example.*`
            var clean_buf: [128]u8 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            while (i < pat.len and n < clean_buf.len) : (i += 1) {
                if (pat[i] == '\\' and i + 1 < pat.len) {
                    i += 1;
                    clean_buf[n] = pat[i];
                    n += 1;
                } else if (pat[i] == '.' and i + 1 < pat.len and pat[i + 1] == '*') {
                    break;
                } else if (pat[i] == '^' or pat[i] == '$') {
                    continue;
                } else {
                    clean_buf[n] = pat[i];
                    n += 1;
                }
            }
            if (n > 0 and std.mem.startsWith(u8, group, clean_buf[0..n])) matched = true;
        }
        for (cf.include_modules) |im| {
            if (std.mem.eql(u8, im, ga)) matched = true;
        }
        if (!matched) return false;
    }
    return true;
}

fn repoAllowsRel(repo: model.RepoSpec, rel: []const u8) bool {
    if (repo.content == null) return true;
    const parts = splitMavenRel(rel) orelse return true;
    var grp_buf: [256]u8 = undefined;
    if (parts.group_slash.len > grp_buf.len) return true;
    @memcpy(grp_buf[0..parts.group_slash.len], parts.group_slash);
    std.mem.replaceScalar(u8, grp_buf[0..parts.group_slash.len], '/', '.');
    return repoAllowsCoord(repo, grp_buf[0..parts.group_slash.len], parts.artifact, parts.version);
}

pub fn formatIvyRelFromMavenRel(gpa: Allocator, pattern_opt: ?[]const u8, rel: []const u8) !?[]u8 {
    const parts = splitMavenRel(rel) orelse return null;
    const dot = std.mem.lastIndexOfScalar(u8, parts.filename, '.') orelse return null;
    const ext = parts.filename[dot + 1 ..];
    var grp_buf: [256]u8 = undefined;
    if (parts.group_slash.len > grp_buf.len) return null;
    @memcpy(grp_buf[0..parts.group_slash.len], parts.group_slash);
    std.mem.replaceScalar(u8, grp_buf[0..parts.group_slash.len], '/', '.');
    const org = grp_buf[0..parts.group_slash.len];
    const pat = pattern_opt orelse "[organisation]/[module]/[revision]/[artifact]-[revision].[ext]";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < pat.len) {
        if (std.mem.startsWith(u8, pat[i..], "[organisation]")) {
            try out.appendSlice(gpa, org);
            i += "[organisation]".len;
        } else if (std.mem.startsWith(u8, pat[i..], "[module]")) {
            try out.appendSlice(gpa, parts.artifact);
            i += "[module]".len;
        } else if (std.mem.startsWith(u8, pat[i..], "[revision]")) {
            try out.appendSlice(gpa, parts.version);
            i += "[revision]".len;
        } else if (std.mem.startsWith(u8, pat[i..], "[artifact]")) {
            try out.appendSlice(gpa, parts.artifact);
            i += "[artifact]".len;
        } else if (std.mem.startsWith(u8, pat[i..], "[ext]")) {
            try out.appendSlice(gpa, ext);
            i += "[ext]".len;
        } else if (std.mem.startsWith(u8, pat[i..], "[type]")) {
            try out.appendSlice(gpa, ext);
            i += "[type]".len;
        } else if (std.mem.startsWith(u8, pat[i..], "(-[classifier])")) {
            i += "(-[classifier])".len;
        } else {
            try out.append(gpa, pat[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(gpa);
}

pub fn parseMavenMetadataVersions(a: Allocator, xml: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, xml, pos, "<version>")) |open_v| {
        const start = open_v + "<version>".len;
        const end_v = std.mem.indexOfPos(u8, xml, start, "</version>") orelse break;
        const v = std.mem.trim(u8, xml[start..end_v], " \t\r\n");
        if (v.len > 0) try out.append(a, try a.dupe(u8, v));
        pos = end_v + "</version>".len;
    }
    return out.items;
}

pub fn parseSnapshotMetadata(
    a: Allocator,
    xml: []const u8,
    artifact: []const u8,
    version: []const u8,
    ext: []const u8,
    classifier: ?[]const u8,
) !?[]const u8 {
    // 1. Prefer matching <snapshotVersion> entry
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, xml, pos, "<snapshotVersion>")) |s| {
        const end = std.mem.indexOfPos(u8, xml, s, "</snapshotVersion>") orelse break;
        const block = xml[s..end];
        pos = end + "</snapshotVersion>".len;
        const b_ext = extractXmlTag(block, "extension") orelse "";
        const b_cls = extractXmlTag(block, "classifier");
        const b_val = extractXmlTag(block, "value") orelse continue;
        if (!std.mem.eql(u8, b_ext, ext)) continue;
        if (classifier == null and b_cls != null) continue;
        if (classifier) |c| {
            if (b_cls == null or !std.mem.eql(u8, b_cls.?, c)) continue;
        }
        if (classifier) |c| {
            return try std.fmt.allocPrint(a, "{s}-{s}-{s}.{s}", .{ artifact, b_val, c, ext });
        }
        return try std.fmt.allocPrint(a, "{s}-{s}.{s}", .{ artifact, b_val, ext });
    }
    // 2. Fallback to <snapshot><timestamp> + <buildNumber>
    if (extractXmlTag(xml, "timestamp")) |ts| {
        if (extractXmlTag(xml, "buildNumber")) |bn| {
            const base = std.mem.trimEnd(u8, version, "-SNAPSHOT");
            const ver_base = if (base.len < version.len) version[0 .. version.len - "-SNAPSHOT".len] else version;
            if (classifier) |c| {
                return try std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}.{s}", .{ artifact, ver_base, ts, bn, c, ext });
            }
            return try std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}.{s}", .{ artifact, ver_base, ts, bn, ext });
        }
    }
    return null;
}

/// Parses `gradle/verification-metadata.xml` into `<group>:<artifact>:<version>:<filename>` -> sha256 hex.
pub fn loadVerificationMetadata(a: Allocator, io: Io, root_dir: []const u8) !?std.StringHashMap([]const u8) {
    const path = try fs_util.path.join(a, &.{ root_dir, "gradle", "verification-metadata.xml" });
    if (!fs_util.fileExists(io, path)) return null;
    const raw = fs_util.readFileAlloc(a, io, path, 8 * 1024 * 1024) catch return null;
    return try parseVerificationMetadataXml(a, raw);
}

pub fn parseVerificationMetadataXml(a: Allocator, xml: []const u8) !std.StringHashMap([]const u8) {
    var map = std.StringHashMap([]const u8).init(a);
    var cur_g: []const u8 = "";
    var cur_n: []const u8 = "";
    var cur_v: []const u8 = "";
    var cur_file: []const u8 = "";
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, pos, '<')) |lt| {
        const gt = std.mem.indexOfScalarPos(u8, xml, lt + 1, '>') orelse break;
        const tag = xml[lt + 1 .. gt];
        pos = gt + 1;
        if (std.mem.startsWith(u8, tag, "component ")) {
            cur_g = xmlAttrVal(tag, "group") orelse "";
            cur_n = xmlAttrVal(tag, "name") orelse "";
            cur_v = xmlAttrVal(tag, "version") orelse "";
        } else if (std.mem.startsWith(u8, tag, "artifact ")) {
            cur_file = xmlAttrVal(tag, "name") orelse "";
        } else if (std.mem.startsWith(u8, tag, "sha256 ")) {
            if (xmlAttrVal(tag, "value")) |sha| {
                if (cur_g.len > 0 and cur_n.len > 0 and cur_v.len > 0 and cur_file.len > 0) {
                    const key = try std.fmt.allocPrint(a, "{s}:{s}:{s}:{s}", .{ cur_g, cur_n, cur_v, cur_file });
                    try map.put(key, try a.dupe(u8, sha));
                }
            }
        }
    }
    return map;
}

fn xmlAttrVal(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, tag, i, name)) |pos| {
        const before_ok = pos == 0 or std.ascii.isWhitespace(tag[pos - 1]);
        const after = pos + name.len;
        if (before_ok and after < tag.len and tag[after] == '=') {
            const q1 = std.mem.indexOfScalarPos(u8, tag, after + 1, '"') orelse return null;
            const q2 = std.mem.indexOfScalarPos(u8, tag, q1 + 1, '"') orelse return null;
            return tag[q1 + 1 .. q2];
        }
        i = after;
    }
    return null;
}

fn applyResolutionStrategy(a: Allocator, strat: model.ResolutionStrategy, d: model.ExternalDep) !model.ExternalDep {
    var out = d;
    const ga = try std.fmt.allocPrint(a, "{s}:{s}", .{ out.group, out.artifact });
    for (strat.substitutions) |sub| {
        if (std.mem.eql(u8, sub.from_ga, ga)) {
            if (sub.to_external) |te| {
                out.group = te.group;
                out.artifact = te.artifact;
                if (te.version.len > 0) out.version = te.version;
            }
        }
    }
    for (strat.each_dep_rules) |rule| {
        const g_ok = if (rule.match_group) |mg| std.mem.eql(u8, mg, out.group) else true;
        const n_ok = if (rule.match_name) |mn| std.mem.eql(u8, mn, out.artifact) else true;
        if (!g_ok or !n_ok) continue;
        if (rule.use_version) |uv| out.version = uv;
        if (rule.use_target) |ut| {
            if (model.parseCoordSpec(a, ut) catch null) |parsed| {
                out.group = parsed.group;
                out.artifact = parsed.artifact;
                if (parsed.version.len > 0) out.version = parsed.version;
            }
        }
    }
    return out;
}

fn extractXmlTag(xml: []const u8, comptime tag: []const u8) ?[]const u8 {
    const open = std.mem.indexOf(u8, xml, "<" ++ tag ++ ">") orelse return null;
    const start = open + ("<" ++ tag ++ ">").len;
    const close = std.mem.indexOfPos(u8, xml, start, "</" ++ tag ++ ">") orelse return null;
    return std.mem.trim(u8, xml[start..close], " \t\r\n");
}

fn isVersionRejected(
    rejected: *const std.StringHashMap(std.ArrayList([]const u8)),
    ga: []const u8,
    version: []const u8,
) bool {
    const list = rejected.get(ga) orelse return false;
    for (list.items) |rv| {
        if (std.mem.eql(u8, rv, version)) return true;
    }
    return false;
}

fn isExcluded(group: []const u8, artifact: []const u8, exclusions: []const model.Exclusion) bool {
    for (exclusions) |ex| {
        const g_match = if (ex.group) |eg| std.mem.eql(u8, eg, "*") or std.mem.eql(u8, eg, group) else true;
        const m_match = if (ex.module) |em| std.mem.eql(u8, em, "*") or std.mem.eql(u8, em, artifact) else true;
        if (g_match and m_match) return true;
    }
    return false;
}

fn writeMockArtifact(
    gpa: Allocator,
    io: Io,
    repo_root: []const u8,
    group_path: []const u8,
    artifact: []const u8,
    version: []const u8,
    pom_xml: []const u8,
    bin_ext: []const u8,
    bin_bytes: []const u8,
) !void {
    const pom_p = try std.fmt.allocPrint(gpa, "{s}/{s}/{s}/{s}/{s}-{s}.pom", .{
        repo_root, group_path, artifact, version, artifact, version,
    });
    defer gpa.free(pom_p);
    try fs_util.writeFileAtomic(gpa, io, pom_p, pom_xml);

    const jar_p = try std.fmt.allocPrint(gpa, "{s}/{s}/{s}/{s}/{s}-{s}.{s}", .{
        repo_root, group_path, artifact, version, artifact, version, bin_ext,
    });
    defer gpa.free(jar_p);
    try fs_util.writeFileAtomic(gpa, io, jar_p, bin_bytes);
}

test "Resolver resolves transitive dependencies, conflicts (highest vs nearest), exclusions, and CAS dedup" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "mock-repo" });
    defer gpa.free(repo_dir);
    const cache_dir = try fs_util.path.join(gpa, &.{ base, "cas" });
    defer gpa.free(cache_dir);

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "lib-a", "1.0",
        \\<project>
        \\  <groupId>org.ex</groupId><artifactId>lib-a</artifactId><version>1.0</version>
        \\  <dependencies>
        \\    <dependency><groupId>org.ex</groupId><artifactId>lib-c</artifactId><version>1.0</version></dependency>
        \\    <dependency><groupId>org.ex</groupId><artifactId>lib-d</artifactId><version>1.0</version><optional>true</optional></dependency>
        \\  </dependencies>
        \\</project>
    , "jar", "JAR-A");

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "lib-b", "1.0",
        \\<project>
        \\  <groupId>org.ex</groupId><artifactId>lib-b</artifactId><version>1.0</version>
        \\  <dependencies>
        \\    <dependency><groupId>org.ex</groupId><artifactId>lib-c</artifactId><version>2.0</version></dependency>
        \\    <dependency><groupId>org.ex</groupId><artifactId>lib-e</artifactId><version>1.0</version></dependency>
        \\  </dependencies>
        \\</project>
    , "jar", "JAR-B");

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "lib-c", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>lib-c</artifactId><version>1.0</version></project>
    , "jar", "JAR-C-1");

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "lib-c", "2.0",
        \\<project><groupId>org.ex</groupId><artifactId>lib-c</artifactId><version>2.0</version></project>
    , "jar", "JAR-C-2");

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "lib-e", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>lib-e</artifactId><version>1.0</version></project>
    , "jar", "JAR-A");

    var cas = try cas_mod.CacheStore.init(gpa, io, cache_dir, 16 * 1024 * 1024);
    defer cas.deinit();

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    const root_deps = [_]model.ExternalDep{
        .{ .group = "org.ex", .artifact = "lib-c", .version = "1.0" },
        .{ .group = "org.ex", .artifact = "lib-a", .version = "1.0" },
        .{ .group = "org.ex", .artifact = "lib-b", .version = "1.0" },
    };

    {
        var r = Resolver.init(gpa, io, &cas, .{ .strategy = .highest });
        defer r.deinit();
        var res = try r.resolve(&root_deps, &repos);
        defer res.deinit();

        try testing.expectEqual(@as(usize, 4), res.artifacts.len);
        try testing.expectEqual(@as(usize, 1), res.conflicts.len);
        try testing.expectEqualStrings("2.0", res.conflicts[0].selected_version);
    }

    {
        var r = Resolver.init(gpa, io, &cas, .{ .strategy = .nearest });
        defer r.deinit();
        var res = try r.resolve(&root_deps, &repos);
        defer res.deinit();

        try testing.expectEqual(@as(usize, 4), res.artifacts.len);
        try testing.expectEqualStrings("1.0", res.conflicts[0].selected_version);
        try testing.expect(res.cache_hits >= 3);
    }
}

test "Resolver supports AAR packaging, .module variant selection, and ephemeral zero-CAS mode" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo_dir);
    const eph_dir = try fs_util.path.join(gpa, &.{ base, "eph" });
    defer gpa.free(eph_dir);

    try writeMockArtifact(gpa, io, repo_dir, "com/ex", "ui-widget", "1.2.0",
        \\<project>
        \\  <groupId>com.ex</groupId><artifactId>ui-widget</artifactId><version>1.2.0</version>
        \\  <packaging>aar</packaging>
        \\  <!-- do_not_remove: published-with-gradle-metadata -->
        \\  <dependencies>
        \\    <dependency><groupId>com.ex</groupId><artifactId>core-util</artifactId><version>1.0.0</version><optional>true</optional></dependency>
        \\  </dependencies>
        \\</project>
    , "aar", "AAR-BYTES");

    const mod_p = try std.fmt.allocPrint(gpa, "{s}/com/ex/ui-widget/1.2.0/ui-widget-1.2.0.module", .{repo_dir});
    defer gpa.free(mod_p);
    try fs_util.writeFileAtomic(gpa, io, mod_p,
        \\{
        \\  "formatVersion": "1.1",
        \\  "variants": [
        \\    {
        \\      "name": "debugRuntime",
        \\      "attributes": { "com.android.build.api.attributes.BuildTypeAttr": "debug", "org.gradle.category": "library", "org.gradle.libraryelements": "aar", "org.gradle.usage": "java-runtime" },
        \\      "dependencies": [{ "group": "com.ex", "module": "core-util", "version": { "requires": "1.0.0" } }],
        \\      "files": [{ "name": "ui-widget-1.2.0.aar", "url": "ui-widget-1.2.0.aar", "size": 9 }]
        \\    }
        \\  ]
        \\}
    );

    try writeMockArtifact(gpa, io, repo_dir, "com/ex", "core-util", "1.0.0",
        \\<project><groupId>com.ex</groupId><artifactId>core-util</artifactId><version>1.0.0</version></project>
    , "jar", "JAR-CORE");

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    var r = Resolver.init(gpa, io, null, .{
        .ephemeral_dir = eph_dir,
        .android_build_type = "debug",
        .max_concurrency = 4,
    });
    defer r.deinit();

    const deps = [_]model.ExternalDep{
        .{ .group = "com.ex", .artifact = "ui-widget", .version = "1.2.0" },
    };
    var res = try r.resolve(&deps, &repos);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 2), res.artifacts.len);
    var saw_aar = false;
    for (res.artifacts) |art| {
        if (std.mem.eql(u8, art.coord.artifact, "ui-widget")) {
            saw_aar = true;
            try testing.expectEqualStrings("aar", art.ext);
            try testing.expect(std.mem.endsWith(u8, art.jar_path, ".aar"));
        }
    }
    try testing.expect(saw_aar);
}

test "Resolver applies .module dependencyConstraints only to existing graph members" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo_dir);
    const eph_dir = try fs_util.path.join(gpa, &.{ base, "eph" });
    defer gpa.free(eph_dir);

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "mainlib", "2.0",
        \\<project><groupId>org.ex</groupId><artifactId>mainlib</artifactId><version>2.0</version>
        \\<!-- do_not_remove: published-with-gradle-metadata -->
        \\</project>
    , "jar", "MAIN-2");
    const mod_p = try std.fmt.allocPrint(gpa, "{s}/org/ex/mainlib/2.0/mainlib-2.0.module", .{repo_dir});
    defer gpa.free(mod_p);
    try fs_util.writeFileAtomic(gpa, io, mod_p,
        \\{
        \\  "formatVersion": "1.1",
        \\  "variants": [
        \\    {
        \\      "name": "runtime",
        \\      "attributes": { "org.gradle.category": "library", "org.gradle.usage": "java-runtime" },
        \\      "dependencyConstraints": [
        \\        { "group": "org.ex", "module": "helper", "version": { "requires": "2.0" } },
        \\        { "group": "org.ex", "module": "unused-proc", "version": { "requires": "2.0" } }
        \\      ],
        \\      "files": [{ "name": "mainlib-2.0.jar", "url": "mainlib-2.0.jar", "size": 6 }]
        \\    }
        \\  ]
        \\}
    );

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "helper", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>helper</artifactId><version>1.0</version></project>
    , "jar", "HELPER-1");
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "helper", "2.0",
        \\<project><groupId>org.ex</groupId><artifactId>helper</artifactId><version>2.0</version></project>
    , "jar", "HELPER-2");
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "unused-proc", "2.0",
        \\<project><groupId>org.ex</groupId><artifactId>unused-proc</artifactId><version>2.0</version></project>
    , "jar", "UNUSED");

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir, .android_build_type = "debug" });
    defer r.deinit();
    var res = try r.resolve(&.{
        .{ .group = "org.ex", .artifact = "mainlib", .version = "2.0" },
        .{ .group = "org.ex", .artifact = "helper", .version = "1.0" },
    }, &repos);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 2), res.artifacts.len);
    for (res.artifacts) |art| {
        try testing.expect(!std.mem.eql(u8, art.coord.artifact, "unused-proc"));
        if (std.mem.eql(u8, art.coord.artifact, "helper")) {
            try testing.expectEqualStrings("2.0", art.coord.version);
        }
    }
}

test "Resolver negative-caches missing .module lookups in CAS mode" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo_dir);
    const cas_dir = try fs_util.path.join(gpa, &.{ base, "cas" });
    defer gpa.free(cas_dir);

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "nomod", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>nomod</artifactId><version>1.0</version></project>
    , "jar", "NOMOD-1");

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    var cas = try cas_mod.CacheStore.init(gpa, io, cas_dir, null);
    defer cas.deinit();

    var r1 = Resolver.init(gpa, io, &cas, .{ .android_build_type = "debug" });
    defer r1.deinit();
    var res1 = try r1.resolve(&.{.{ .group = "org.ex", .artifact = "nomod", .version = "1.0" }}, &repos);
    defer res1.deinit();

    // Negative marker exists in CAS and is recognized by fetchRawToStorageWithClient
    const nomod_coord = try cas.getCoordRef(gpa, "nomod:org/ex/nomod/1.0/nomod-1.0.module");
    try testing.expect(nomod_coord != null);
    var nc = nomod_coord.?;
    nc.deinit(gpa);

    var r2 = Resolver.init(gpa, io, &cas, .{ .android_build_type = "debug" });
    defer r2.deinit();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const err_res = r2.fetchRawToStorageWithClient(gpa, &client, "org/ex/nomod/1.0/nomod-1.0.module", &repos, .pom, false, null);
    try testing.expectError(error.ArtifactNotFound, err_res);
    try testing.expect(r2.isMissingRel("org/ex/nomod/1.0/nomod-1.0.module"));
}

test "Resolver preserves available-at redirected KMP artifacts during conflict pruning" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo_dir);
    const eph_dir = try fs_util.path.join(gpa, &.{ base, "eph" });
    defer gpa.free(eph_dir);

    // plugin depends on kmp-lib:1.0 and shared-dep:2.0 (creating conflict with shared-dep:1.0)
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "plugin", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>plugin</artifactId><version>1.0</version>
        \\  <dependencies>
        \\    <dependency><groupId>org.ex</groupId><artifactId>kmp-lib</artifactId><version>1.0</version><scope>runtime</scope></dependency>
        \\    <dependency><groupId>org.ex</groupId><artifactId>shared-dep</artifactId><version>2.0</version></dependency>
        \\  </dependencies>
        \\</project>
    , "jar", "PLUG");
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "shared-dep", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>shared-dep</artifactId><version>1.0</version></project>
    , "jar", "SH1");
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "shared-dep", "2.0",
        \\<project><groupId>org.ex</groupId><artifactId>shared-dep</artifactId><version>2.0</version></project>
    , "jar", "SH2");

    // kmp-lib has packaging=pom + .module available-at -> kmp-lib-jvm
    const kmp_pom_p = try std.fmt.allocPrint(gpa, "{s}/org/ex/kmp-lib/1.0/kmp-lib-1.0.pom", .{repo_dir});
    defer gpa.free(kmp_pom_p);
    try fs_util.writeFileAtomic(gpa, io, kmp_pom_p,
        \\<project><groupId>org.ex</groupId><artifactId>kmp-lib</artifactId><version>1.0</version>
        \\  <packaging>pom</packaging>
        \\  <!-- do_not_remove: published-with-gradle-metadata -->
        \\  <dependencies><dependency><groupId>org.ex</groupId><artifactId>kmp-lib-jvm</artifactId><version>1.0</version></dependency></dependencies>
        \\</project>
    );
    const kmp_mod = try std.fmt.allocPrint(gpa, "{s}/org/ex/kmp-lib/1.0/kmp-lib-1.0.module", .{repo_dir});
    defer gpa.free(kmp_mod);
    try fs_util.writeFileAtomic(gpa, io, kmp_mod,
        \\{
        \\  "formatVersion": "1.1",
        \\  "variants": [
        \\    {
        \\      "name": "jvmRuntimeElements-published",
        \\      "attributes": { "org.gradle.category": "library", "org.gradle.libraryelements": "jar", "org.gradle.usage": "java-runtime", "org.jetbrains.kotlin.platform.type": "jvm" },
        \\      "available-at": { "group": "org.ex", "module": "kmp-lib-jvm", "version": "1.0" }
        \\    }
        \\  ]
        \\}
    );
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "kmp-lib-jvm", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>kmp-lib-jvm</artifactId><version>1.0</version></project>
    , "jar", "KMP-JVM");

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir, .android_build_type = null });
    defer r.deinit();
    var res = try r.resolve(&.{
        .{ .group = "org.ex", .artifact = "plugin", .version = "1.0" },
        .{ .group = "org.ex", .artifact = "shared-dep", .version = "1.0" },
    }, &repos);
    defer res.deinit();

    var saw_kmp_jvm = false;
    for (res.artifacts) |art| {
        if (std.mem.eql(u8, art.coord.artifact, "kmp-lib-jvm")) saw_kmp_jvm = true;
    }
    try testing.expect(saw_kmp_jvm);
}

test "Resolver upgrades pre-KMP artifact to higher KMP available-at variant and evicts older" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo_dir);
    const eph_dir = try fs_util.path.join(gpa, &.{ base, "eph" });
    defer gpa.free(eph_dir);

    // Pre-KMP room:2.5.0 (direct aar, no available-at)
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "room", "2.5.0",
        \\<project><groupId>org.ex</groupId><artifactId>room</artifactId><version>2.5.0</version>
        \\  <packaging>aar</packaging>
        \\</project>
    , "aar", "ROOM250");

    // KMP umbrella room:2.7.2 redirecting via available-at to room-android:2.7.2
    const room_pom = try std.fmt.allocPrint(gpa, "{s}/org/ex/room/2.7.2/room-2.7.2.pom", .{repo_dir});
    defer gpa.free(room_pom);
    try fs_util.writeFileAtomic(gpa, io, room_pom,
        \\<project><groupId>org.ex</groupId><artifactId>room</artifactId><version>2.7.2</version>
        \\  <packaging>aar</packaging>
        \\  <!-- do_not_remove: published-with-gradle-metadata -->
        \\</project>
    );
    const room_mod = try std.fmt.allocPrint(gpa, "{s}/org/ex/room/2.7.2/room-2.7.2.module", .{repo_dir});
    defer gpa.free(room_mod);
    try fs_util.writeFileAtomic(gpa, io, room_mod,
        \\{
        \\  "formatVersion": "1.1",
        \\  "component": { "group": "org.ex", "module": "room", "version": "2.7.2" },
        \\  "variants": [
        \\    {
        \\      "name": "releaseRuntimeElements-published",
        \\      "attributes": { "org.gradle.category": "library", "org.gradle.jvm.environment": "android", "org.gradle.usage": "java-runtime", "org.jetbrains.kotlin.platform.type": "androidJvm" },
        \\      "available-at": { "group": "org.ex", "module": "room-android", "version": "2.7.2" }
        \\    }
        \\  ]
        \\}
    );

    // Target room-android:2.7.2 with component.url pointing back to umbrella org.ex:room
    const ra_mod = try std.fmt.allocPrint(gpa, "{s}/org/ex/room-android/2.7.2/room-android-2.7.2.module", .{repo_dir});
    defer gpa.free(ra_mod);
    try fs_util.writeFileAtomic(gpa, io, ra_mod,
        \\{
        \\  "formatVersion": "1.1",
        \\  "component": { "url": "../../room/2.7.2/room-2.7.2.module", "group": "org.ex", "module": "room", "version": "2.7.2" },
        \\  "variants": [
        \\    {
        \\      "name": "releaseRuntimeElements-published",
        \\      "attributes": { "org.gradle.category": "library", "org.gradle.jvm.environment": "android", "org.gradle.usage": "java-runtime", "org.jetbrains.kotlin.platform.type": "androidJvm" },
        \\      "files": [ { "name": "room-release.aar", "url": "room-android-2.7.2.aar" } ]
        \\    }
        \\  ]
        \\}
    );
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "room-android", "2.7.2",
        \\<project><groupId>org.ex</groupId><artifactId>room-android</artifactId><version>2.7.2</version>
        \\  <packaging>aar</packaging>
        \\  <!-- do_not_remove: published-with-gradle-metadata -->
        \\</project>
    , "aar", "ROOM272");

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    // Sub-case A: root requests room:2.5.0 and room:2.7.2
    {
        var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir, .android_build_type = "debug" });
        defer r.deinit();
        var res = try r.resolve(&.{
            .{ .group = "org.ex", .artifact = "room", .version = "2.5.0" },
            .{ .group = "org.ex", .artifact = "room", .version = "2.7.2" },
        }, &repos);
        defer res.deinit();

        var saw_250 = false;
        var saw_272 = false;
        for (res.artifacts) |art| {
            if (std.mem.eql(u8, art.coord.artifact, "room") and std.mem.eql(u8, art.coord.version, "2.5.0")) saw_250 = true;
            if (std.mem.eql(u8, art.coord.artifact, "room-android") and std.mem.eql(u8, art.coord.version, "2.7.2")) saw_272 = true;
        }
        try testing.expect(!saw_250);
        try testing.expect(saw_272);
        try testing.expect(res.conflicts.len >= 1);
        try testing.expectEqualStrings("2.7.2", res.conflicts[0].selected_version);
    }

    // Sub-case B: root requests room:2.5.0 directly and room-android:2.7.2 directly
    {
        var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir, .android_build_type = "debug" });
        defer r.deinit();
        var res = try r.resolve(&.{
            .{ .group = "org.ex", .artifact = "room", .version = "2.5.0" },
            .{ .group = "org.ex", .artifact = "room-android", .version = "2.7.2" },
        }, &repos);
        defer res.deinit();

        var saw_250 = false;
        var saw_272 = false;
        for (res.artifacts) |art| {
            if (std.mem.eql(u8, art.coord.artifact, "room") and std.mem.eql(u8, art.coord.version, "2.5.0")) saw_250 = true;
            if (std.mem.eql(u8, art.coord.artifact, "room-android") and std.mem.eql(u8, art.coord.version, "2.7.2")) saw_272 = true;
        }
        try testing.expect(!saw_250);
        try testing.expect(saw_272);
    }
}

test "Resolver ignores unexpanded non-HTTP repo URLs without InvalidFormat" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    try testing.expect(!isHttpRepo(.{ .kind = .maven_url, .url = "$rootDir/../node_modules/react-native/android" }));
    try testing.expect(!isHttpRepo(.{ .kind = .maven_url, .url = "https://example.com/$token/maven" }));
    try testing.expect(!isHttpRepo(.{ .kind = .maven_local, .url = "" }));
    try testing.expect(isHttpRepo(.{ .kind = .google, .url = "https://dl.google.com/dl/android/maven2" }));

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "mock-repo" });
    defer gpa.free(repo_dir);
    const eph_dir = try fs_util.path.join(gpa, &.{ base, "eph" });
    defer gpa.free(eph_dir);

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "solo", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>solo</artifactId><version>1.0</version></project>
    , "jar", "SOLO");

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{
        .{ .kind = .maven_url, .url = "$rootDir/../node_modules/react-native/android" },
        .{ .kind = .maven_url, .url = repo_url },
    };

    var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir, .offline = false });
    defer r.deinit();
    var res = try r.resolve(&.{
        .{ .group = "org.ex", .artifact = "solo", .version = "1.0" },
    }, &repos);
    defer res.deinit();
    try testing.expectEqual(@as(usize, 1), res.artifacts.len);
}

test "Resolver honors enforcedPlatform, strictly, and reject constraints" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const repo_dir = try fs_util.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo_dir);
    const eph_dir = try fs_util.path.join(gpa, &.{ base, "eph" });
    defer gpa.free(eph_dir);

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "target", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>target</artifactId><version>1.0</version></project>
    , "jar", "T1");
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "target", "2.0",
        \\<project><groupId>org.ex</groupId><artifactId>target</artifactId><version>2.0</version></project>
    , "jar", "T2");
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "app-lib", "1.0",
        \\<project><groupId>org.ex</groupId><artifactId>app-lib</artifactId><version>1.0</version>
        \\  <dependencies>
        \\    <dependency><groupId>org.ex</groupId><artifactId>target</artifactId><version>2.0</version></dependency>
        \\  </dependencies>
        \\</project>
    , "jar", "APP");
    const bom_p = try std.fmt.allocPrint(gpa, "{s}/org/ex/ebom/1.0/ebom-1.0.pom", .{repo_dir});
    defer gpa.free(bom_p);
    try fs_util.writeFileAtomic(gpa, io, bom_p,
        \\<project><groupId>org.ex</groupId><artifactId>ebom</artifactId><version>1.0</version>
        \\  <packaging>pom</packaging>
        \\  <dependencyManagement>
        \\    <dependencies>
        \\      <dependency><groupId>org.ex</groupId><artifactId>target</artifactId><version>1.0</version></dependency>
        \\    </dependencies>
        \\  </dependencyManagement>
        \\</project>
    );

    const repo_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo_dir});
    defer gpa.free(repo_url);
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    // 1. enforcedPlatform downgrades transitive target:2.0 -> 1.0
    {
        var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir });
        defer r.deinit();
        var res = try r.resolve(&.{
            .{ .group = "org.ex", .artifact = "ebom", .version = "1.0", .is_platform = true, .is_enforced_platform = true },
            .{ .group = "org.ex", .artifact = "app-lib", .version = "1.0" },
        }, &repos);
        defer res.deinit();
        var found: ?[]const u8 = null;
        for (res.artifacts) |art| {
            if (std.mem.eql(u8, art.coord.artifact, "target")) found = art.coord.version;
        }
        try testing.expectEqualStrings("1.0", found.?);
    }

    // 2. strictly pins target:1.0 over transitive 2.0
    {
        var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir });
        defer r.deinit();
        var res = try r.resolve(&.{
            .{ .group = "org.ex", .artifact = "target", .version = "1.0", .strict_version = "1.0" },
            .{ .group = "org.ex", .artifact = "app-lib", .version = "1.0" },
        }, &repos);
        defer res.deinit();
        var found: ?[]const u8 = null;
        for (res.artifacts) |art| {
            if (std.mem.eql(u8, art.coord.artifact, "target")) found = art.coord.version;
        }
        try testing.expectEqualStrings("1.0", found.?);
    }

    // 3. reject removes 2.0 so 1.0 wins; rejecting all versions returns error.DependencyVersionRejected
    {
        var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir });
        defer r.deinit();
        var res = try r.resolve(&.{
            .{ .group = "org.ex", .artifact = "target", .version = "1.0", .rejected_versions = &.{"2.0"} },
            .{ .group = "org.ex", .artifact = "app-lib", .version = "1.0" },
        }, &repos);
        defer res.deinit();
        var found: ?[]const u8 = null;
        for (res.artifacts) |art| {
            if (std.mem.eql(u8, art.coord.artifact, "target")) found = art.coord.version;
        }
        try testing.expectEqualStrings("1.0", found.?);

        try testing.expectError(error.DependencyVersionRejected, r.resolve(&.{
            .{ .group = "org.ex", .artifact = "target", .version = "1.0", .rejected_versions = &.{"1.0"} },
        }, &repos));
    }
}

test "Wave 4 metadata, snapshot, repo content filter, Ivy pattern, verification metadata, and resolutionStrategy" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. maven-metadata.xml + SNAPSHOT parsing
    const meta_xml =
        \\<metadata>
        \\  <versioning>
        \\    <versions><version>1.0.0</version><version>1.2.0</version><version>2.0.0-SNAPSHOT</version></versions>
        \\  </versioning>
        \\</metadata>
    ;
    const vers = try parseMavenMetadataVersions(a, meta_xml);
    try testing.expectEqual(@as(usize, 3), vers.len);
    try testing.expectEqualStrings("1.2.0", coords.pickBestVersionFromList(vers, "1.+").?);

    const snap_xml =
        \\<metadata>
        \\  <versioning>
        \\    <snapshot><timestamp>20261201.102030</timestamp><buildNumber>7</buildNumber></snapshot>
        \\    <snapshotVersions>
        \\      <snapshotVersion><extension>jar</extension><value>2.0.0-20261201.102030-7</value></snapshotVersion>
        \\    </snapshotVersions>
        \\  </versioning>
        \\</metadata>
    ;
    try testing.expectEqualStrings("demo-2.0.0-20261201.102030-7.jar", (try parseSnapshotMetadata(a, snap_xml, "demo", "2.0.0-SNAPSHOT", "jar", null)).?);
    const snap_fallback =
        \\<metadata><versioning><snapshot><timestamp>20261201.102030</timestamp><buildNumber>8</buildNumber></snapshot></versioning></metadata>
    ;
    try testing.expectEqualStrings("demo-2.0.0-20261201.102030-8.jar", (try parseSnapshotMetadata(a, snap_fallback, "demo", "2.0.0-SNAPSHOT", "jar", null)).?);

    // 2. Repo content filters + Ivy layout
    const filtered_repo: model.RepoSpec = .{
        .kind = .maven_url,
        .url = "https://example.com/maven",
        .content = .{
            .include_group_by_regex = &.{"com\\.acme.*"},
            .exclude_modules = &.{"com.acme:banned"},
            .releases_only = true,
        },
    };
    try testing.expect(repoAllowsCoord(filtered_repo, "com.acme.lib", "ok", "1.0.0"));
    try testing.expect(!repoAllowsCoord(filtered_repo, "com.acme.lib", "ok", "1.0.0-SNAPSHOT"));
    try testing.expect(!repoAllowsCoord(filtered_repo, "com.acme", "banned", "1.0.0"));
    try testing.expect(!repoAllowsCoord(filtered_repo, "org.other", "x", "1.0.0"));

    const ivy_rel = (try formatIvyRelFromMavenRel(gpa, "[organisation]/[module]/[revision]/[artifact]-[revision].[type]", "com/acme/demo/1.2/demo-1.2.jar")).?;
    defer gpa.free(ivy_rel);
    try testing.expectEqualStrings("com.acme/demo/1.2/demo-1.2.jar", ivy_rel);

    // 3. verification-metadata.xml + end-to-end verification + resolutionStrategy
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo_dir = try fs_util.path.join(a, &.{ base, "repo" });
    const eph_dir = try fs_util.path.join(a, &.{ base, "eph" });
    const repo_url = try std.fmt.allocPrint(a, "file://{s}", .{repo_dir});
    const repos = [_]model.RepoSpec{.{ .kind = .maven_url, .url = repo_url }};

    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "lib", "1.0", "<project><groupId>org.ex</groupId><artifactId>lib</artifactId><version>1.0</version></project>", "jar", "JAR1");
    try writeMockArtifact(gpa, io, repo_dir, "org/ex", "lib", "2.0", "<project><groupId>org.ex</groupId><artifactId>lib</artifactId><version>2.0</version></project>", "jar", "JAR2");
    const good_sha = hash.sha256Bytes("JAR1");
    const vm_xml = try std.fmt.allocPrint(a,
        \\<verification-metadata>
        \\  <components>
        \\    <component group="org.ex" name="lib" version="1.0">
        \\      <artifact name="lib-1.0.jar"><sha256 value="{s}"/></artifact>
        \\    </component>
        \\  </components>
        \\</verification-metadata>
    , .{good_sha});
    var vm_map = try parseVerificationMetadataXml(a, vm_xml);
    try testing.expectEqualStrings(&good_sha, vm_map.get("org.ex:lib:1.0:lib-1.0.jar").?);

    {
        var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir, .verification_hashes = &vm_map });
        defer r.deinit();
        var res = try r.resolve(&.{.{ .group = "org.ex", .artifact = "lib", .version = "1.0" }}, &repos);
        res.deinit();
    }
    const bad_sha: [64]u8 = @splat('0');
    try vm_map.put("org.ex:lib:1.0:lib-1.0.jar", &bad_sha);
    {
        var r = Resolver.init(gpa, io, null, .{ .ephemeral_dir = eph_dir, .verification_hashes = &vm_map });
        defer r.deinit();
        try testing.expectError(error.DependencyVerificationFailed, r.resolve(&.{.{ .group = "org.ex", .artifact = "lib", .version = "1.0" }}, &repos));
    }

    // force, fail_on_version_conflict, substitutions, each_dep_rules
    {
        var r = Resolver.init(gpa, io, null, .{
            .ephemeral_dir = eph_dir,
            .resolution_strategy = .{ .fail_on_version_conflict = true },
        });
        defer r.deinit();
        try testing.expectError(error.VersionConflict, r.resolve(&.{
            .{ .group = "org.ex", .artifact = "lib", .version = "1.0" },
            .{ .group = "org.ex", .artifact = "lib", .version = "2.0" },
        }, &repos));
    }
    {
        var r = Resolver.init(gpa, io, null, .{
            .ephemeral_dir = eph_dir,
            .resolution_strategy = .{
                .forced_versions = &.{.{ .group = "org.ex", .artifact = "lib", .version = "1.0" }},
                .fail_on_version_conflict = true,
            },
        });
        defer r.deinit();
        var res = try r.resolve(&.{
            .{ .group = "org.ex", .artifact = "lib", .version = "1.0" },
            .{ .group = "org.ex", .artifact = "lib", .version = "2.0" },
        }, &repos);
        defer res.deinit();
        try testing.expectEqualStrings("1.0", res.artifacts[0].coord.version);
    }
    {
        var r = Resolver.init(gpa, io, null, .{
            .ephemeral_dir = eph_dir,
            .resolution_strategy = .{
                .substitutions = &.{.{
                    .from_ga = "org.ex:old",
                    .to_external = .{ .group = "org.ex", .artifact = "lib", .version = "1.0" },
                }},
                .each_dep_rules = &.{.{ .match_group = "org.ex", .match_name = "lib", .use_version = "2.0" }},
            },
        });
        defer r.deinit();
        var res = try r.resolve(&.{.{ .group = "org.ex", .artifact = "old", .version = "0.1" }}, &repos);
        defer res.deinit();
        try testing.expectEqualStrings("lib", res.artifacts[0].coord.artifact);
        try testing.expectEqualStrings("2.0", res.artifacts[0].coord.version);
    }
}
