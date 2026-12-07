# Eldrag Roadmap

## Done

### JVM builds
- [x] Parser for `settings.gradle(.kts)`, `build.gradle(.kts)`, version catalogs and native `eldrag.json`, with compatibility diagnostics.
- [x] Maven resolver (POM and Gradle `.module` metadata, BOMs, exclusions, conflict strategies, lockfiles, checksum verification).
- [x] Task DAG with parallel scheduler; `javac`, `kotlinc` and JUnit drivers; deterministic JAR writer.
- [x] Bounded content-addressable cache with incremental fingerprinting.
- [x] Reproducible benchmark suite against Gradle.

### Android builds
- [x] SDK discovery, `aapt2`, AAR extraction, manifest merging, `BuildConfig`, `google-services.json`.
- [x] Kotlin (including Compose) and KSP, D8/R8 with resource shrinking, NDK/CMake and prefab.
- [x] React Native apps (autolinking, codegen, Hermes).
- [x] APK and `.aab` output, signed from `signingConfigs` or `--keystore`.
- [x] Unsupported tasks and product flavors are refused; ignored `android {}` settings are reported.

### Gradle fallback
- [x] `--use-gradle-bridge` runs the project's own Gradle as a short-lived process.

## Not yet

### Android parity
- Product flavors and custom build types.
- Android unit tests, instrumented tests, lint and install tasks.
- View binding, data binding, AIDL, `kapt` and `annotationProcessor`.
- Warnings for ignored settings outside `android {}` and inside `compileOptions`.

### Release parity
- Baseline profiles.
- DEX size: output has been noticeably larger than Gradle's.
- Crash reporting mapping and native symbol upload.

### Ecosystem
- Third-party Gradle plugins, private Maven repository credentials, library publishing.
- Groovy source compilation.

### Speed
- ABI fingerprinting, so body-only edits do not recompile downstream modules.
- Optional short-lived Kotlin compiler worker.
- Remote build cache.

### Confidence
- CI and a conformance suite that compares output against Gradle on open-source projects.
