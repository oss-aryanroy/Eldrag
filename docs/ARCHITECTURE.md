# Eldrag Architecture

Eldrag is a native Zig build orchestration system designed as a low-memory, storage-bounded, Gradle-compatible alternative for Java, Kotlin, Groovy, and Android projects. Zig owns the entire application lifecycle, dependency graph scheduling, content-addressable storage, incremental fingerprinting, and deterministic JAR packaging, while isolating JVM-dependent compilers and tooling behind explicit process and contract boundaries.

## 1. Gradle Internals Analysis: Reuse vs. Replace

Standard Gradle builds incur substantial memory, storage, and startup overhead from four main sources:

1. **Permanent JVM Daemons**: Gradle retains a long-lived `GradleDaemon` JVM (and often a `KotlinCompileDaemon`) across builds to amortize Groovy/Kotlin build-script compilation and classloading, consuming hundreds of MiB of idle RSS even between builds.
2. **Dynamic Script Evaluation on Startup**: Evaluating `build.gradle` / `build.gradle.kts` via the Groovy/Kotlin compiler runtime requires hundreds of MiB of classpath and script-cache state before a task graph can even be inspected.
3. **Cache & Artifact Duplication**: Gradle spreads artifacts across `caches/modules-2/files-2.1/`, `caches/transforms-*`, `caches/jars-*`, `caches/build-cache-*`, and per-module `build/` directories without content-addressable hardlink views or strict global byte eviction.
4. **Process-Spawned JAR Archiving**: Standard toolchains frequently incur JVM overhead for operations that have zero JVM dependency (file copying, hashing, ZIP/JAR packing, DAG scheduling).

### Component Reuse vs. Native Replacement Matrix

| Component | Decision | Strategy in Eldrag |
| :--- | :--- | :--- |
| Application lifecycle & CLI | **Replace (Zig)** | Single native executable (`zig-out/bin/eldrag`), 0 MiB idle RSS |
| Declarative config parsing | **Replace (Zig)** | Native lexer/parser for `settings.gradle(.kts)`, `build.gradle(.kts)`, and `eldrag.json` |
| Imperative / custom DSLs (Tier 2) | **Reuse (Gradle Tooling API)** | Ephemeral one-shot JVM exporter cached in CAS by build-script hash (Phase 2) |
| Task DAG & parallel scheduler | **Replace (Zig)** | Native `std.Thread` pool + `Io.Mutex`/`Io.Condition` topo-scheduler |
| Incremental state & CAS | **Replace (Zig)** | SHA-256 CAS with hardlinked `.jar` views, active-build pins, and LRU eviction |
| Maven POM & dependency graph | **Hybrid (Reuse format, native engine)** | Native XML POM parser, `${...}` interpolation, BOM import, conflict resolver, `.sha256` verification against Maven Central / `~/.m2` |
| JAR packaging | **Replace (Zig)** | Deterministic uncompressed ZIP/JAR writer (`Crc32`, DOS epoch `1980-01-01`, sorted entries) |
| Java compilation & tests | **Reuse (`javac`, `java`, JUnit)** | `@argfile` invocation via isolated `JavaToolchain` boundary |
| Kotlin compilation | **Reuse (`kotlinc` / `kotlin-compiler-embeddable`)** | Discovered `kotlinc` or Maven-resolved `K2JVMCompiler` via `KotlinToolchain` boundary |
| Android toolchain (Phase 3) | **Reuse (Android SDK)** | Direct native orchestration of `aapt2`, `d8`, `r8`, `apksigner` from `$ANDROID_HOME` |
| Crashlytics (Android) | **Hybrid (native IDs, reuse upload tool)** | Mapping ID and native build IDs generated in Zig exactly as the Gradle plugin does; after signing, Google's `firebase-crashlytics-buildtools` uploads the R8 mapping and native symbols (`dump_syms` from unstripped copies kept by the NDK step). A failed upload is a `FAILED` task, never a failed build |

---

## 2. High-Level System Architecture

```mermaid
flowchart TD
    CLI["src/main.zig (CLI & Flags)"] --> Config["src/model/ (Gradle DSL + eldrag.json Parser)"]
    CLI --> CAS["src/cache/cas.zig (Bounded SHA-256 CAS)"]
    CLI --> Stat["src/cache/fingerprint.zig (StatCache + Action Keys)"]
    CLI --> Tools["src/toolchain/interface.zig (JVM Isolation Boundary)"]

    Config --> Planner["src/build_planner.zig (Workspace -> TaskGraph)"]
    Planner --> DAG["src/engine/dag.zig (Acyclic Graph & Subgraph Selection)"]
    DAG --> Sched["src/engine/scheduler.zig (Parallel Thread Pool)"]

    Sched --> Deps["src/deps/resolver.zig + lockfile.zig (Maven Resolver)"]
    Sched --> JavaTC["src/toolchain/java.zig (javac & JUnit Runner)"]
    Sched --> KotlinTC["src/toolchain/kotlin.zig (kotlinc / K2JVMCompiler)"]
    Sched --> JarW["src/toolchain/jar_writer.zig (Native Deterministic JAR)"]

    Deps --> CAS
    JavaTC --> CAS
    KotlinTC --> CAS
    JarW --> CAS
```

---

## 3. Core Subsystems

### 3.1 Build Configuration Layer (`src/model/`)

- `build_model.zig` defines the normalized workspace IR (`WorkspaceConfig`, `ProjectConfig`, `PluginSpec`, `RepoSpec`, `DependencyDecl`, `JavaConfig`, `KotlinConfig`, `CustomTaskSpec`, `CompatIssue`).
- `gradle_parser.zig` tokenizes and parses declarative `settings.gradle`, `settings.gradle.kts`, `build.gradle`, and `build.gradle.kts` scripts (`plugins`, `include`, `projectDir`, `dependencyResolutionManagement`, `subprojects`, `allprojects`, `repositories`, `dependencies` with exclusions and `project(...)` / `kotlin(...)` / `platform(...)`, `java`, `kotlin`, `application`, `tasks.test`).
- Any imperative or unrecognized Gradle construct records a structured `CompatIssue` with exact `file:line:col` pointing to Tier 2 Tooling Bridge rather than silently ignoring failures.
- `manifest.zig` auto-discovers Gradle workspaces or native `eldrag.json` manifests, computes script SHA-256 digests (`settings_sha256`, `script_sha256`), and exports normalized Build IR JSON (`eldrag inspect --json`).

### 3.2 Build Execution Engine (`src/engine/`)

- `dag.zig` maintains a typed `TaskGraph` (`resolve_deps`, `process_resources`, `compile_kotlin`, `compile_java`, `classes`, `jar`, `compile_test_kotlin`, `compile_test_java`, `test_run`, `assemble`, `build`, `clean`, `custom_exec`).
- `validateAcyclic` runs a 3-color DFS before execution, surfacing exact cycle chains (`:a:jar -> :b:jar -> :a:jar`) in diagnostics.
- `selectSubgraph` computes the minimal transitive closure for qualified (`:app:jar`) or unqualified (`build`, `compileJava`) selectors.
- `scheduler.zig` runs a lock/condition-variable worker pool (`std.Thread` + `Io.Mutex` + `Io.Condition`), falling back to zero-overhead inline execution when `max_jobs <= 1` or `selected.len <= 1`. On task failure, transitive dependents are immediately marked `.skipped` (with `--continue` support for independent branches).

### 3.3 Dependency Management (`src/deps/`)

- `coords.zig` implements Maven coordinate parsing (`group:artifact:version[:classifier][@ext]`), range checking (`[1.0,2.0)`), and Maven `ComparableVersion` ordering (`alpha < beta < milestone < rc < snapshot < "" / final / ga < sp`).
- `pom.zig` implements a streaming XML POM parser supporting parent POM inheritance, `<properties>` `${...}` interpolation, BOM `<scope>import</scope>`, `<dependencyManagement>`, `<relocation>`, `<optional>`, and `<exclusions>`.
- `resolver.zig` resolves transitive graphs via BFS with cycle tracking, inherited wildcard exclusions, `.sha256` sidecar integrity verification on downloads, local `~/.m2/repository` import, `highest` (Gradle default) vs `nearest` conflict resolution, and post-conflict reachability pruning so transitive dependencies exclusive to evicted versions are dropped.
- `lockfile.zig` persists verified dependency locks under `build/eldrag/locks/<module>_<bucket>.json` keyed by `SHA-256(deps + repos + conflict_strategy)`. On warm builds, `tryLoad` verifies every referenced CAS blob exists and avoids all HTTP calls and POM parsing.

### 3.4 Storage and Cache Engine (`src/cache/`)

Eldrag keeps two stores, both laid out as below. The dependency cache is `<eldrag_home>/cache` (default `~/.eldrag/cache`, shared by every project) and holds blobs, jar views, coordinates and tools. Task results (`actions/` and the blobs they name) live in a second store at `<project>/build/eldrag/cache`, next to the project's `state/`, `locks/` and `stat-cache.json`. `clean` keeps `build/eldrag`. Every cache key includes a hash of the running Eldrag binary, so results from another build are never reused.

Layout under `<cache_root>`:

```text
<cache_root>/
  index.json                   # Bounded LRU metadata, total_bytes, dedup counters
  blobs/sha256/<ab>/<sha256>   # Content-addressed immutable payloads
  jars/<ab>/<sha256>.jar       # Hardlinked .jar view (0 extra disk blocks for javac/kotlinc)
  coords/<sha256(coord)>.json  # Coordinate -> blob mapping
  actions/<action_key>.json    # Action key -> output blob manifest
  tool-cache/<tool>_<h>.json   # Sound toolchain version probe cache
```

#### Correctness & Boundedness Invariants

1. **Atomic Persistence**: Metadata files (`index.json`, `stat-cache.json`, task state, lockfiles) and blobs are written to temporary siblings and atomically renamed (`fs_util.writeFileAtomic`).
2. **Active-Build Pin Safety**: Every blob fetched, stored, or referenced during an active build is inserted into `CacheStore.pinned`. `evictToLimit` skips all pinned hashes, ensuring eviction can never remove inputs or upstream outputs needed by concurrent or downstream tasks in the same build.
3. **Complete Action Verification**: `CacheStore.getAction` verifies every single output blob referenced by the action manifest still exists on disk with matching byte size; if any blob was evicted, the stale action manifest is purged and treated as a clean cache miss.
4. **Dangling Manifest Pruning**: Eviction runs `pruneDanglingActionsLocked()` so action manifests never outlive evicted blobs.
5. **Mtime-Quantum Safety**: `StatCache` never trusts `(size, mtime_ns)` alone for files modified within the last 2 seconds (`mtime_quantum_ns = 2s`); recently touched files are always re-hashed to prevent sub-second edit misses.
6. **Clean-Before-Execute**: Before running `javac`, `kotlinc`, or `processResources`, the output directory is deleted (`deleteTreeIfExists`) so deleted or renamed source files never leave stale `.class` artifacts behind.
7. **Integrity Verification & Repair**: `eldrag cache verify [--repair]` re-hashes all physical blobs on disk, checks sizes against `index.json`, detects missing or orphaned blobs, and optionally repairs the index.

### 3.5 Compilation & Toolchain Integration (`src/toolchain/`)

- `interface.zig` defines the strict JVM isolation boundary (`JavaToolchain`, `KotlinToolchain`, `ToolchainRegistry`). Pure-Java builds never probe Kotlin; Kotlin builds auto-discover CLI `kotlinc` (`--kotlinc`, `$ELDRAG_KOTLINC`, `$KOTLIN_HOME`, `PATH`, Android Studio bundle) or resolve `org.jetbrains.kotlin:kotlin-compiler-embeddable` via Maven.
- Tool probe caching (`tool-cache/`) keys `javac` and `kotlinc` version metadata against compiler binary/JAR `(size, mtime_ns)` (plus `JAVA_HOME` and `/Library/Java/JavaVirtualMachines` mtime on macOS), enabling zero-JVM-spawn no-op builds.
- `java.zig` drives `javac` via `@argfile` and executes test classes via JUnit 5 `ConsoleLauncher`, JUnit 4 `JUnitCore`, or direct `main` invocation using explicit `TestRunnerKind` derived from resolved Maven coordinates.
- `kotlin.zig` drives `kotlinc` (or `K2JVMCompiler`) passing sibling Java source files for joint Java+Kotlin symbol resolution and wiring `kotlin-stdlib`.
- `jar_writer.zig` creates deterministic, reproducible JAR archives (`STORE`, `std.hash.Crc32`, `META-INF/MANIFEST.MF`, normalized DOS timestamps, sorted deduplicated entries) entirely in Zig without spawning `jar`.

---

## 4. Three-Axis Gradle Compatibility Model (`src/toolchain/gradle_bridge.zig`)

Eldrag explicitly separates compatibility along three axes via `eldrag inspect --compat`:

| Axis | Tier 1: Native Zig (Delivered MVP) | Tier 2: Gradle Tooling Bridge (Planned) | Tier 3: JVM Plugin Worker (Planned) |
| :--- | :--- | :--- | :--- |
| **Configuration Compatibility** | Declarative `settings.gradle(.kts)` and `build.gradle(.kts)` (`plugins`, `include`, `subprojects`, `allprojects`, `repositories`, `dependencies`, `java`, `kotlin`, `application`, `tasks.test`) | Ephemeral one-shot Gradle Tooling API JVM extracts full `ToolingModelContract` JSON IR on script change and caches in CAS | Dynamic script-time task mutation & custom plugin extensions |
| **Task Execution Compatibility** | Standard JVM lifecycle (`resolveDeps`, `processResources`, `compileKotlin`, `compileJava`, `classes`, `jar`, `compileTest*`, `test`, `assemble`, `build`, `clean`) + declarative custom exec tasks | Native execution of Tier 1 tasks fed by Tooling Bridge classpath/model IR | Arbitrary Gradle `TaskAction` execution via isolated short-lived JVM worker |
| **Plugin Compatibility** | Built-in native implementations of `java`, `java-library`, `application`, `org.jetbrains.kotlin.jvm` | Android/KMP plugin configuration extracted via Tooling API + native `aapt2`/`d8`/`r8` orchestration | Arbitrary binary JVM Gradle plugins (`Shadow`, `Protobuf`, `Spotless`, etc.) |
