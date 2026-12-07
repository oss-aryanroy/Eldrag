# Eldrag — Native Zig Gradle-Compatible Build System

Eldrag is a high-performance, storage-bounded build orchestrator written in **Zig (`0.17.1`)** designed as a native alternative to Gradle for Java, Kotlin and Android projects.

It is experimental: it covers a subset of Gradle (see the [roadmap](docs/ROADMAP.md)).

It keeps Zig in charge of lifecycle, configuration parsing, DAG scheduling, Maven dependency resolution, content-addressable storage, incremental fingerprinting, and deterministic JAR packaging—while delegating compilation (`javac`, `kotlinc`) and test execution (`JUnit`) behind isolated toolchain boundaries with **zero persistent JVM daemons**.

## Key Features

- **Single Native Binary**: Compiles to a `3.1 MiB` standalone executable (`zig-out/bin/eldrag`), with **0 MiB idle memory**.
- **Declarative Gradle Compatibility**: Parses multi-module `settings.gradle(.kts)`, `build.gradle(.kts)` (`plugins`, `subprojects`, `allprojects`, `repositories`, `dependencies`, `java`, `kotlin`, `application`, `tasks.test`), and native `eldrag.json`.
- **Bounded, Deduplicated CAS**: SHA-256 content-addressable store with zero-copy hardlinked `.jar` views, active-build blob pinning, configurable LRU eviction (`--cache-max-bytes`), dangling action pruning, and integrity repair (`eldrag cache verify --repair`).
- **Native Maven Dependency Resolver**: XML POM parsing, parent inheritance, `${...}` property interpolation, BOM imports, exclusions, `highest` / `nearest` conflict resolution, reachability pruning, `.sha256` sidecar verification, and lockfile caching.
- **Parallel Task DAG Engine**: Cycle-checked task graph executed across a native `std.Thread` worker pool with failure propagation and `--continue`.
- **Mtime-Quantum-Safe Incremental Builds & Pure-Zig JAR Writer**: Fast incremental validation (`11.17 ms` on 4-module no-op builds) and deterministic reproducible JAR packing without spawning `jar`.

## Android

```bash
eldrag assembleDebug
eldrag assembleRelease --abi arm64-v8a -o app.apk
eldrag bundleRelease                      # .aab for Play
```

Needs a JDK and the Android SDK (plus NDK and CMake for native code). For React Native, point `-p` at the repository root, not `android/`.

- Native pipeline: `aapt2`, manifest merging, Kotlin and Compose, KSP, D8/R8, NDK/CMake, React Native.
- Signing follows the build type's `signingConfigs`. `--keystore` overrides it. A release fails if its configured key cannot be read; a release with no `signingConfig` is signed with a debug key and says so.
- A computed `buildConfigField` is left out with a warning; supply it with `--build-config-env String:NAME=ENV_VAR`.
- Not supported: product flavors, custom build types, tests, lint, install tasks, view/data binding, AIDL, `kapt`.

## JVM Benchmark Snapshot (4-Module, 53-File Java + Kotlin Workspace)

| Metric | Eldrag (`ReleaseFast`) | Gradle `8.12.1` (Daemon) |
| :--- | ---: | ---: |
| Cold build | **7.14 s** | 45.49 s |
| No-op build (median x5) | **11.17 ms** (0 processes) | 1,602.71 ms |
| Idle memory (3s post-build) | **0.00 MiB** | 409.59 MiB |
| Peak process-tree RSS | **541.84 MiB** (3.97 MiB no-op) | 1,229.61 MiB (520.34 MiB no-op) |
| Total disk usage | **4.54 MiB** | 392.73 MiB |
| Redundant artifact copies | **62 (0.15 MiB)** | 856 (2.47 MiB) |

See [BENCHMARKS.md](docs/BENCHMARKS.md) for the complete 10-metric breakdown, `--no-daemon` numbers, and honest trade-offs.

---

## Building & Testing

```bash
# Run all unit & integration tests (with leak checking)
zig build test

# Build ReleaseFast native binary -> zig-out/bin/eldrag
zig build -Doptimize=ReleaseFast
```

## CLI Quick Reference

```bash
# Build all modules and run tests
eldrag -p examples/multi-module-jvm build --metrics

# Build and run the configured application mainClass
eldrag -p examples/multi-module-jvm run :app -- eldrag

# Inspect resolved dependency graph & conflict resolutions
eldrag -p examples/multi-module-jvm deps :app

# Inspect 3-axis Gradle compatibility & normalized workspace IR
eldrag -p examples/multi-module-jvm inspect --compat
eldrag -p examples/multi-module-jvm inspect --json
eldrag -p examples/multi-module-jvm inspect --graph

# Sign with a key that is not in the build script
eldrag bundleRelease --keystore upload.jks --key-alias upload --ks-pass-env KS_PASS --key-pass-env KEY_PASS

# Manage bounded CAS cache
eldrag cache stats
eldrag cache verify --repair
eldrag cache gc --max-bytes 512M
eldrag cache clean
```

## Documentation

- [ARCHITECTURE.md](docs/ARCHITECTURE.md) — Subsystem designs, Gradle reuse-vs-replace strategy, 3-axis compatibility model, and cache correctness invariants.
- [ROADMAP.md](docs/ROADMAP.md) — What works and what is not done yet.
- [BENCHMARKS.md](docs/BENCHMARKS.md) — Reproducible benchmark methodology and measured Eldrag vs. Gradle results.
