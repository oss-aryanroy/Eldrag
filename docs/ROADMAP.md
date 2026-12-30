# Eldrag Roadmap

## Done

### JVM builds
- [x] Parser for `settings.gradle(.kts)`, `build.gradle(.kts)`, multi-catalog `gradle/*.versions.toml` (including `[bundles]` and `settings` `versionCatalogs {}`), and native `eldrag.json`, with compatibility diagnostics.
- [x] `-P` and `ORG_GRADLE_PROJECT_*` properties, `~/.gradle/init.d/*.gradle(.kts)` and `-I`/`--init-script`, `def`/`val`/`ext` string interpolation, `apply from:`, `includeBuild` composite builds, `java-test-fixtures`, and declarative `tasks.register` (`Exec`, `Copy`, `Sync`, `Delete`, `Zip`, `Tar`, `Jar`, `ProcessResources`, `JavaExec`, `WriteProperties`).
- [x] Maven and Ivy resolver (POM and Gradle `.module` metadata, BOMs, `enforcedPlatform`, `strictly`/`reject`, dynamic versions, `-SNAPSHOT` metadata, `resolutionStrategy`, `verification-metadata.xml`, repository `content {}` filtering, exclusions, conflict strategies, lockfiles with `--refresh-dependencies`/`--write-locks`, checksum verification, `~/.m2/settings.xml`, `~/.netrc`, and HTTP proxy detection).
- [x] Task DAG with parallel scheduler, camelCase task abbreviations, `-x`/`--exclude-task`, `-m`/`--dry-run`, subdirectory launch discovery; JDK toolchain auto-discovery; `javac`, `kotlinc` (including Kotlin Multiplatform `commonMain`/`jvmMain`/`androidMain`), `groovyc` (with APT pass-through) and JUnit drivers (with JUnit XML reports, JUnit 5 `includeTags`/`excludeTags`, and JaCoCo agent); deterministic JAR writer.
- [x] Continuous rebuilds (`--watch` / `--continuous` / `-t`) with macOS `kqueue` `EVFILT_VNODE` watcher and polling fallback.
- [x] CLI project scaffolding (`eldrag init`), wrapper generation (`eldrag wrapper`), and dependency explanation (`eldrag dependencyInsight`).
- [x] KSP, `kapt` and `annotationProcessor`.
- [x] `maven-publish`: `publish` and `publishToMavenLocal` for JVM libraries.

### Android builds
- [x] SDK discovery, `aapt2`, `tools:*` manifest merger with merge report, `BuildConfig`, `resValue`, `sourceSets`, `resConfigs`/`generateLocaleConfig`, `vectorDrawables`, `nonTransitiveRClass`/`nonFinalResIds`, `coreLibraryDesugaringEnabled` + L8, `google-services.json`.
- [x] Kotlin (Compose metrics/stability, serialization, parcelize, `freeCompilerArgs`, `explicitApi`, `optIn`), KSP, `kapt`, `annotationProcessor` (including `project(...)` processors), Hilt.
- [x] D8 and R8 (full mode, as AGP 8) with resource shrinking and baseline profiles; NDK/CMake, `ndkBuild`, `prefabPublishing`, and `android.prefab`.
- [x] Dynamic feature modules, asset packs, fused library AAR (`com.android.fused-library`), `com.android.test`, `java-test-fixtures`.
- [x] Navigation Safe Args, Protobuf, Secrets Gradle Plugin, OSS Licenses.
- [x] React Native and Expo autolinking (codegen, Hermes, with CAS-cached `:rn:config` and `:rn:codegen`).
- [x] APK, `.aab`, and standalone Android library (`.aar`) output, ABI & density splits, full `packaging` (`excludes`, `merges`, `pickFirsts`, `doNotStrip`, `useLegacyPackaging`), V1–V4 signing flags, `signingConfigs`/`--keystore`, `maven-publish` for Android libraries (`.aar`).
- [x] Product flavors and custom build types, in the app and in library modules.
- [x] AIDL, view binding, and data binding (app and library modules).
- [x] Unit tests (`testOptions`, Robolectric, JUnit 5 tags, JaCoCo, `--tests`), instrumented tests, lint (app and library modules, custom `lintChecks` JARs, `lintConfig`, HTML/SARIF/XML reports), and install tasks.
- [x] Crashlytics mapping ID and native symbol upload.

### Publishing
- [x] Gradle Module Metadata (`.module` v1.1).
- [x] Timestamped `-SNAPSHOT` uploads with version-level `maven-metadata.xml`.
- [x] Detached GPG `.asc` signing via `gpg` (`-Psigning.keyId=...`).

### Caching and speed
- [x] Bounded content-addressable cache with incremental fingerprinting, pinning, LRU eviction, and integrity verification/repair.
- [x] Compile avoidance: an edit that leaves a module's ABI alone does not recompile its dependents.
- [x] Incremental single-file Java compilation and ABI-guarded incremental Kotlin compilation inside a module (safe full-compile fallback on deletions, ABI changes, or metadata changes).
- [x] Idle-timeout loopback Kotlin compiler worker (`EldragKotlinWorker`) reusing the JVM across compilations and exiting cleanly after idle timeout (`ELDRAG_KOTLIN_WORKER=0` disables).
- [x] Per-JAR / bucketed parallel D8 pre-dexing + DEX merge (CAS-cached).
- [x] Persistent CMake/Ninja build trees (`build/eldrag/cmake`) with config-hash-guarded reconfigure skip and safe retry.
- [x] Incremental per-file and per-AAR `aapt2 compile` `.flat.zip` cache (`build/eldrag/aapt2-flat`).
- [x] Parallelized Android pipeline stages: `:rn:bundleJs`/`:rn:hermesCompile` overlapped with dependency resolution/AAR extraction; `:app:ndkCmake`/`:app:ndkBuild` overlapped with `aapt2`/compile/D8 (and skipped for host `unitTest`/`lint`).
- [x] Shared HTTP build cache (`buildCache` in settings, or `--remote-cache`).

### IDE & Gradle Bridge
- [x] Build Server Protocol (BSP 2.1) server (`eldrag bsp`) with Android target metadata, `res/` roots, and `workspace/reload` emitting `buildTarget/didChange`, plus `.bsp/eldrag.json` generator (`eldrag bsp-init`).
- [x] CAS-cached Tier 2 Gradle model extraction (including Android metadata) for JVM/Android builds outside the declarative subset.
- [x] `--use-gradle-bridge` runs the project's own Gradle as a short-lived process.

### Confidence & Verification
- [x] CI workflow (Linux and macOS).
- [x] `conformance/run.py` compares Eldrag's output with Gradle's on the examples.
- [x] Optional Blood `0.0.25` formal verification sidecar (`pkg/verify/`) modeling DAG scheduler, CAS pinning/eviction, and Maven version/conflict resolution invariants.

## Not yet

### Gradle's programming model
- Arbitrary third-party plugins executing arbitrary Groovy/Kotlin bytecode in a live Gradle JVM runtime (handled via `--use-gradle-bridge`; built-in plugins listed above run natively).

### Confidence
- Conformance suite across large real-world open-source Android/JVM repositories.
- Full Windows CI execution and runtime verification (cross-platform classpath separator and `/usr/bin/env` guards are in place).
