# Eldrag Implementation Roadmap

## Phase 1: Native Zig MVP (Complete)

- [x] Core Zig `0.17.1` project layout, atomic filesystem helpers, streaming SHA-256 hashing, structured diagnostics, and `getrusage`/task telemetry (`--metrics`, `--metrics-json`).
- [x] Bounded Content-Addressable Artifact Store (`CacheStore`) with SHA-256 deduplication, zero-copy hardlinked `.jar` views, active-build blob pinning, LRU eviction, dangling action pruning, and `verify --repair`.
- [x] Mtime-quantum-safe `StatCache` and canonical action-key fingerprinting with clean-before-execute stale-output elimination.
- [x] Declarative parser for `settings.gradle(.kts)`, `build.gradle(.kts)`, and native `eldrag.json`, with multi-module `subprojects`/`allprojects` inheritance and 3-axis compatibility diagnostics.
- [x] Native Maven POM parser (`parent`, `${...}` property interpolation, BOM imports, exclusions, relocation, ranges) + transitive resolver (`highest` / `nearest` conflict strategies, reachability pruning, lockfiles, HTTPS + `.sha256` verification + `~/.m2` reuse).
- [x] Acyclic task DAG and multi-threaded `std.Thread` scheduler with failure propagation and `--continue`.
- [x] Isolated Java & Kotlin compiler drivers (`javac`, `kotlinc` / `kotlin-compiler-embeddable`, JUnit 4/5/main test execution) + pure-Zig deterministic JAR writer (`jar_writer.zig`).
- [x] Reproducible Eldrag vs. Gradle `8.12.1` benchmark suite and verified multi-module Java + Kotlin examples.

---

## Phase 2: Gradle Tooling Bridge & Incremental Speedups

- **ABI Classfile Fingerprinting**: Extract public Java/Kotlin class ABI hashes (ignoring method bodies and private members) so body-only edits in upstream modules like `:common` do not trigger full downstream recompilation in `:domain`, `:service`, and `:app`.
- **Gradle Module Metadata (`.module`)**: Parse `.module` JSON alongside `.pom` files to support Gradle variant-aware dependency attributes (`jvm-api`, `jvm-runtime`, Kotlin multiplatform coordinates).
- **Tier 2 Ephemeral Tooling API Bridge**: Bundle a minimal JVM extractor (`ToolingModelContract` v1) spawned only when `build.gradle(.kts)` changes and Tier 1 reports `partial_with_bridge` (e.g., version catalogs `libs.toml`, custom plugins). Cache the resulting Build IR in CAS and terminate the extractor JVM immediately.
- **Groovy Compiler Integration**: Add `groovyc` toolchain driver (`CompileGroovy`) and joint Groovy+Java support behind the `ToolchainRegistry` boundary.
- **Opt-In Short-Lived Compiler Worker**: Optional idle-TTL-bounded (e.g., 30s auto-exit) compiler worker socket for `kotlinc` to eliminate cold JVM JIT startup during rapid edit-compile loops while preserving `0 MiB` long-term idle RSS.

---

## Phase 3: Android Build Pipeline

- **Android SDK Toolchain Discovery**: Auto-discover `compileSdk`, `build-tools` (`aapt2`, `d8`, `r8`, `zipalign`, `apksigner`), and `platform-tools` (`adb`) from `$ANDROID_HOME` / `~/Library/Android/sdk`.
- **Native Resource & Dex Pipeline**:
  - Orchestrate `aapt2 compile` (per-resource incremental flat files cached in CAS) and `aapt2 link` (`R.jar` + `resources.ap_`).
  - Extract `.aar` dependencies once into content-addressed CAS directories (eliminating Gradle's duplicated `transforms-4` explosion across variants/projects).
  - Run `d8` (debug) / `r8` (release shrinking) per-module/dependency dexing cached by input SHA-256, followed by native ZIP/APK alignment and `apksigner`.

---

## Phase 4: Remote CAS & Ecosystem Conformance

- **Remote Build Cache Protocol**: Optional HTTP/CAS push-pull client compatible with Bazel/Gradle remote cache semantics, sharing pre-hashed blobs directly with local CAS.
- **Tier 3 Ephemeral Plugin Sandbox**: Isolated JVM worker pool for running incompatible third-party binary Gradle plugins on demand when native alternatives do not exist.
- **Real-World OSS Conformance Suite**: Automated CI matrix testing real open-source Java, Kotlin, Groovy, and Android Gradle repositories with strict output and test parity checks.
