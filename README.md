# Eldrag — Native Zig Gradle-Compatible Build System

Eldrag is a high-performance, storage-bounded build orchestrator written in **Zig (`0.17.1`)** designed as a native alternative to Gradle for Java, Kotlin and Android projects.

It is experimental: it covers a subset of Gradle (see the [roadmap](docs/ROADMAP.md)).

It keeps Zig in charge of lifecycle, configuration parsing, DAG scheduling, Maven dependency resolution, content-addressable storage, incremental fingerprinting, and deterministic JAR packaging—while delegating compilation (`javac`, `kotlinc`) and test execution (`JUnit`) behind isolated toolchain boundaries with **zero persistent JVM daemons**.

## Install

```bash
./install.sh
```

This builds Eldrag (needs Zig `0.17.1`), installs it to `~/.eldrag/bin` and makes `eldrag` available in every terminal: it links into a directory already on your `PATH` (Homebrew's `bin`, `/usr/local/bin`, `~/.local/bin`) or, failing that, adds `~/.eldrag/bin` to your shell profile. Set `ELDRAG_HOME` first to install somewhere else.

## Key Features

- **Single Native Binary**: One standalone executable (`zig-out/bin/eldrag`), with **0 MiB idle memory**.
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
eldrag installPaidDebug                   # build and install one variant on a device
eldrag testDebugUnitTest
eldrag connectedDebugAndroidTest          # instrumented tests on a device or emulator
eldrag lintDebug
```

Needs a JDK and the Android SDK (plus NDK and CMake for native code). For React Native, point `-p` at the repository root, not `android/`.

- Native pipeline: `aapt2`, manifest merging, Kotlin (Compose, serialization, parcelize), KSP, `kapt`, `annotationProcessor`, Hilt, AIDL, view and data binding, D8/R8, baseline profiles, NDK/CMake, React Native.
- Product flavors and custom build types work in app and library modules. As in Gradle, `assembleDebug` builds every flavor's debug variant; unlike Gradle, a bare `build`, `assemble` or `test` means debug only.
- Signing follows the build type's `signingConfigs`. `--keystore` overrides it. A release fails if its configured key cannot be read; a release with no `signingConfig` is signed with a debug key and says so.
- R8 runs in full mode, as in AGP 8. `android.enableR8.fullMode=false` turns it off.
- `if`/`else` around dependencies is read when the condition uses Gradle properties, environment variables, `hasProperty`, `toBoolean()`, `==`/`!=`, `!`, `&&` or `||`, as in `if (hermesEnabled.toBoolean())`. A property that is not set counts as absent, and `-P` flags are not read. Any other condition (a function call, a file check) skips its dependencies with a warning.
- `splits { abi { ... } }` writes one signed APK per ABI (`app-arm64-v8a-release.apk`) plus `app-universal-release.apk` when `universalApk` is set; `--install` puts the one the device runs on it. `packaging` and `packagingOptions` `excludes` (Ant patterns such as `**/libjsc.so` or `/META-INF/{AL2.0,LGPL2.1}`) leave those files out of the APK. A duplicate file keeps its first copy, so `pickFirsts` needs nothing.
- `rootProject.allprojects { repositories { ... } }` in a module script adds those repositories.
- With the Crashlytics plugin, a build does what the Gradle plugin does. A minified release gets a new mapping ID (all zeros otherwise) and, with `nativeSymbolUploadEnabled`, the native libraries' build IDs. After signing, R8's mapping and the native symbols are uploaded with Google's own `firebase-crashlytics-buildtools`, fetched like R8, using the app ID in `google-services.json`. An upload that cannot be made (no network, no app ID) shows as a failed task with the reason and does not fail the build. As with Gradle, the new ID makes each such release APK differ from the last.
- A computed `buildConfigField` is left out with a warning; supply it with `--build-config-env String:NAME=ENV_VAR`.
- Unit tests support `testOptions`, Robolectric and `--tests`. Instrumented tests need an unminified variant. Lint covers the app module and needs the SDK's `cmdline-tools`.
- Not supported: data binding in library modules and `project(...)` processors (the build stops). Ignored settings are printed as warnings.

## Progress output

In a terminal, each task prints as it finishes and a live line below shows what is running now: the step, its time and the total, plus files being downloaded or the native compile count (`[57/113]`). Piped or in CI it prints plain lines. `--console=plain|rich` overrides that, `NO_COLOR` turns colour off, and `-q` leaves only warnings and errors.

## Caching

Eldrag keeps two kinds of data apart, as Gradle does with `~/.gradle` and `build/`:

- `~/.eldrag` (the Eldrag home; `ELDRAG_HOME` or `-g` change it) holds what any project can reuse: downloaded dependencies, extracted AARs, downloaded tools (`cache/`) and the installed binary (`bin/`). `--cache-dir` or `ELDRAG_CACHE_DIR` move just the cache.
- `<project>/build/eldrag` holds that project's task results, state and file hashes. Version control already ignores `build/`. `clean` leaves it alone, so a rebuild after `clean` restores outputs from it; delete the folder to force a full rebuild.

Task results are kept by default for JVM and Android builds. `--ephemeral` keeps nothing between runs (no cache, no intermediates) and `--keep-deps` keeps only downloads. Cached results are tied to the Eldrag build that made them, so upgrading Eldrag rebuilds once. Editing a method body does not recompile dependent modules.

To share results between machines, point at any server that stores what you `PUT` and returns it on `GET`:

```bash
eldrag assembleDebug --remote-cache https://cache.example.com --remote-cache-push
```

The `buildCache { remote(HttpBuildCache) { ... } }` block in the settings script is read too. Without credentials there, set `ELDRAG_REMOTE_CACHE_USERNAME` and `ELDRAG_REMOTE_CACHE_PASSWORD`. Only let trusted machines push: whoever can write to the cache decides what other builds produce. Entries are Eldrag's own, not shared with Gradle.

## Publishing

```bash
eldrag publishToMavenLocal
eldrag publish
```

JVM libraries with the `maven-publish` plugin. Android libraries and GPG signing need `--use-gradle-bridge`.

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

# Compare Eldrag's output with Gradle's on the examples (needs gradle and the Android SDK)
python3 conformance/run.py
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
