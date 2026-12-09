# Eldrag Roadmap

## Done

### JVM builds
- [x] Parser for `settings.gradle(.kts)`, `build.gradle(.kts)`, version catalogs and native `eldrag.json`, with compatibility diagnostics.
- [x] Maven resolver (POM and Gradle `.module` metadata, BOMs, exclusions, conflict strategies, lockfiles, checksum verification, repository credentials).
- [x] Task DAG with parallel scheduler; `javac`, `kotlinc`, `groovyc` and JUnit drivers; deterministic JAR writer.
- [x] KSP, `kapt` and `annotationProcessor`.
- [x] `maven-publish`: `publish` and `publishToMavenLocal` for JVM libraries.
- [x] Reproducible benchmark suite against Gradle.

### Android builds
- [x] SDK discovery, `aapt2`, AAR extraction, manifest merging, `BuildConfig`, `google-services.json`.
- [x] Kotlin (including Compose, serialization, parcelize), KSP, `kapt`, `annotationProcessor`, Hilt.
- [x] D8 and R8 (full mode, as AGP 8) with resource shrinking and baseline profiles; NDK/CMake and prefab.
- [x] React Native apps (autolinking, codegen, Hermes).
- [x] APK and `.aab` output, signed from `signingConfigs` or `--keystore`.
- [x] Product flavors and custom build types, in the app and in library modules.
- [x] AIDL, view binding, data binding (app module).
- [x] Unit tests (`testOptions`, Robolectric, `--tests`), instrumented tests, lint and install tasks.

### Caching and speed
- [x] Bounded content-addressable cache with incremental fingerprinting.
- [x] Compile avoidance: an edit that leaves a module's ABI alone does not recompile its dependents.
- [x] Shared HTTP build cache (`buildCache` in settings, or `--remote-cache`).

### Confidence
- [x] CI workflow (Linux and macOS).
- [x] `conformance/run.py` compares Eldrag's output with Gradle's on the examples.
- [x] `--use-gradle-bridge` runs the project's own Gradle as a short-lived process.

## Not yet

### Gradle's programming model
- Arbitrary third-party plugins: they are written against Gradle's API. The ones listed above are reimplemented one at a time.
- Custom tasks and other build logic in scripts, `buildSrc`, convention plugins and `includeBuild`.
- Kotlin Multiplatform.

### Android
- Data binding and lint in library modules.
- `project(...)` annotation or KSP processors.
- Crash reporting mapping and native symbol upload.

### Publishing
- Android libraries (`.aar`), GPG signing, timestamped snapshots.

### Speed
- Incremental compilation inside a module: one changed file recompiles its module.
- A short-lived Kotlin compiler worker.

### Confidence
- Conformance on real open-source projects, not only the small examples.
- Windows.
