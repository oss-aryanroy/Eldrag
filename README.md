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
- **Declarative Gradle Compatibility**: Parses multi-module `settings.gradle(.kts)`, `build.gradle(.kts)` (`plugins`, `subprojects`, `allprojects`, `repositories`, `ivy {}`, `content {}`/`mavenContent {}`, `flatDir`, `dependencies`, `configurations.all`/`configureEach { resolutionStrategy { ... } }`, `java`, `kotlin` (including Kotlin Multiplatform `commonMain`/`jvmMain`/`androidMain`), `application`, `tasks.test` (including JUnit 5 `includeTags`/`excludeTags` & JaCoCo), `apply from:`, `includeBuild`, declarative `tasks.register` for `Exec`/`Copy`/`Sync`/`Delete`/`Zip`/`Tar`/`Jar`/`ProcessResources`/`JavaExec`/`WriteProperties`, multi-catalog `gradle/*.versions.toml` with `[bundles]` and `settings.gradle(.kts)` `versionCatalogs {}`, `~/.gradle/init.d/*.gradle(.kts)` & `-I`/`--init-script`, `-P` and `ORG_GRADLE_PROJECT_*` properties, `def`/`val`/`ext` interpolation), and native `eldrag.json`, with CAS-cached Tier 2 Gradle model extraction for JVM builds that fall outside the declarative subset.
- **Bounded, Deduplicated CAS**: SHA-256 content-addressable store with zero-copy hardlinked `.jar` views, active-build blob pinning, configurable LRU eviction (`--cache-max-bytes`), dangling action pruning, and integrity repair (`eldrag cache verify --repair`).
- **Native Maven Dependency Resolver**: XML POM and Gradle `.module` parsing, parent inheritance, `${...}` property interpolation, BOM and `enforcedPlatform` imports, `strictly`/`reject`/dynamic versions (`+`, `latest.release`, `latest.integration`, Maven ranges), `-SNAPSHOT` metadata lookup, `resolutionStrategy` (`force`, `eachDependency`, `substitute`, `failOnVersionConflict`), `verification-metadata.xml` SHA-256 verification, Ivy repositories & `content {}` filtering, exclusions, `highest` / `nearest` conflict resolution, `~/.m2/settings.xml`, `~/.netrc` and HTTP proxy auth, reachability pruning, `.sha256` sidecar verification, and lockfile caching (`--refresh-dependencies`, `--write-locks`).
- **Parallel Task DAG, Testing & Continuous Builds**: Cycle-checked task graph with camelCase abbreviations (`cJ`, `aR`), `-x`/`--exclude-task`, `-m`/`--dry-run`, subdirectory launch discovery, native `std.Thread` worker pool with failure propagation and `--continue`, JDK toolchain auto-discovery, idle-timeout loopback Kotlin compiler worker (`ELDRAG_KOTLIN_WORKER=0` disables), incremental single-file Java and ABI-guarded incremental Kotlin compilation with safe full-compile fallback, JUnit XML test reports (`TEST-*.xml`), and `--watch` / `--continuous` / `-t` rebuilds (macOS `kqueue` `EVFILT_VNODE` with polling fallback).
- **IDE Integration (BSP 2.1)**: Built-in Build Server Protocol server (`eldrag bsp`) with Android target metadata (`namespace`, `applicationId`, `compileSdk`, `minSdk`, `targetSdk`), `res/` resource discovery, `workspace/reload` emitting `buildTarget/didChange`, and config generator (`eldrag bsp-init`).
- **Project Scaffolding & CLI Ergonomics**: `eldrag init --type <java-application|java-library|kotlin-application|android-app>`, `eldrag wrapper` (`eldragw` + `gradle/wrapper/eldrag-wrapper.properties`), and `eldrag dependencyInsight <query>`.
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

- Native pipeline: `aapt2` (incremental per-file and per-AAR `.flat.zip` cache), `tools:*` manifest merger with merge report, Kotlin (Compose compiler metrics/stability, serialization, parcelize, `freeCompilerArgs`, `explicitApi`, `optIn`), KSP, `kapt`, `annotationProcessor` (including `project(...)` processors), Hilt, AIDL, view binding and data binding (app and library modules), `coreLibraryDesugaringEnabled` + L8, `nonTransitiveRClass`/`nonFinalResIds`, `resValue`, `sourceSets`, `resConfigs`/`generateLocaleConfig`, `vectorDrawables`, D8 (CAS-cached per-JAR/bucketed parallel pre-dexing + merge) / R8, baseline profiles, NDK/CMake (persistent `build/eldrag/cmake` tree) + `ndkBuild` + `prefabPublishing`, parallelized RN bundling and NDK stages, dynamic features, asset packs, fused library AAR, `com.android.test`, `java-test-fixtures`, Navigation Safe Args, Protobuf, Secrets Gradle Plugin, OSS Licenses, standalone Android library `.aar` packaging (`android.publishing`), React Native & Expo autolinking (with CAS-cached `:rn:config` and `:rn:codegen`).
- Product flavors and custom build types work in app and library modules. As in Gradle, `assembleDebug` builds every flavor's debug variant; unlike Gradle, a bare `build`, `assemble` or `test` means debug only.
- Signing follows the build type's `signingConfigs` (including `enableV1..V4Signing` flags). `--keystore` overrides it. A release fails if its configured key cannot be read; a release with no `signingConfig` is signed with a debug key and says so.
- R8 runs in full mode, as in AGP 8. `android.enableR8.fullMode=false` turns it off.
- `if`/`else` around dependencies is read when the condition uses Gradle properties (including `-Pkey=value` CLI properties), environment variables, `hasProperty`, `toBoolean()`, `==`/`!=`, `!`, `&&` or `||`, as in `if (hermesEnabled.toBoolean())`. A property that is not set counts as absent. Any other condition (a function call, a file check) skips its dependencies with a warning.
- `splits { abi { ... }; density { ... } }` writes one signed APK per split (`app-arm64-v8a-release.apk`, density splits) plus `app-universal-release.apk` when `universalApk` is set; `--install` puts the one the device runs on it. `packaging` and `packagingOptions` support `excludes`, `merges`, `pickFirsts`, `doNotStrip`, and `useLegacyPackaging`.
- `rootProject.allprojects { repositories { ... } }` in a module script adds those repositories.
- With the Crashlytics plugin, a build does what the Gradle plugin does. A minified release gets a new mapping ID (all zeros otherwise) and, with `nativeSymbolUploadEnabled`, the native libraries' build IDs. After signing, R8's mapping and the native symbols are uploaded with Google's own `firebase-crashlytics-buildtools`, fetched like R8, using the app ID in `google-services.json`. An upload that cannot be made (no network, no app ID) shows as a failed task with the reason and does not fail the build. As with Gradle, the new ID makes each such release APK differ from the last.
- A computed `buildConfigField` is left out with a warning; supply it with `--build-config-env String:NAME=ENV_VAR`.
- Unit tests support `testOptions`, Robolectric, JUnit 5 `includeTags`/`excludeTags`, JaCoCo agent, and `--tests`. Instrumented tests need an unminified variant. Lint covers app and library modules, supports `lintConfig`, `checkOnly`/`enable`/`error`/`warning`/`fatal`, custom `lintChecks` rule JARs, and HTML/SARIF/XML reports, and needs the SDK's `cmdline-tools`.
- Ignored settings are printed as warnings; arbitrary third-party Gradle plugins executing custom JVM bytecode require `--use-gradle-bridge`.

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

JVM libraries and standalone Android libraries (`.aar`) with the `maven-publish` plugin, including Gradle Module Metadata (`.module` v1.1), timestamped `-SNAPSHOT` uploads with version-level `maven-metadata.xml`, and optional detached GPG `.asc` signing via `gpg` when `-Psigning.keyId=...` is set.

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

## Formal Verification (Optional Blood Sidecar)

Eldrag's runtime binary and `zig build` have **no dependency on Blood**. An optional verification sidecar in [`pkg/verify/`](pkg/verify/) uses Blood `0.0.25` and its pure `verify` package to formally check models of Eldrag's core invariants (DAG scheduler ordering and failure propagation, CAS pinning/LRU eviction/dangling action cleanup, and Maven version comparator ordering and conflict resolution):

```bash
cd pkg/verify && blood test
```

## CLI Quick Reference

```bash
# Build all modules and run tests (with -P properties or --watch / -t)
eldrag -p examples/multi-module-jvm build --metrics -Penv=dev
eldrag -p examples/multi-module-jvm build --watch

# Generate BSP 2.1 config and run the Build Server Protocol server over stdio
eldrag -p examples/multi-module-jvm bsp-init
eldrag -p examples/multi-module-jvm bsp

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
