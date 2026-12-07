# Eldrag vs. Gradle Benchmarks

All measurements below were captured on identical hardware and an identical 4-module Java + Kotlin project using the reproducible script in [run_bench.py](../benchmarks/run_bench.py), with raw structured output saved in [results.json](../benchmarks/results.json).

## 1. Test Environment & Project Configuration

- **Hardware**: Apple Silicon (`arm64`), 10 CPUs, 16 GiB RAM, Darwin (`macOS`)
- **Toolchains**: Zig `0.17.1` (`-Doptimize=ReleaseFast`), OpenJDK Temurin `21.0.13.1` (`javac 21.0.13.1`), `kotlinc` `2.3.10` (for Eldrag) / Kotlin Gradle Plugin `2.1.20` (for Gradle `8.12.1`)
- **Benchmark Workspace** (`benchmarks/project/`, 53 source files across 4 modules):
  - `:common` — Java 21 library (15 classes + `common.properties`, `org.slf4j:slf4j-api:2.0.16`)
  - `:domain` — Java 21 library (15 classes depending on `:common`, `com.google.code.gson:gson:2.11.0`)
  - `:service` — Kotlin 21 library (12 `.kt` files depending on `:domain`, `org.apache.commons:commons-lang3:3.17.0`)
  - `:app` — Mixed Java + Kotlin application (5 `.java` + 5 `.kt` + `AppTest.java` using `junit:junit:4.13.2`)

## 2. Measurement Methodology

Each tool runs against a freshly copied project directory and a completely empty isolated cache (`--cache-dir` for Eldrag; `GRADLE_USER_HOME` for Gradle daemon and Gradle `--no-daemon`):

- **Peak & Idle RSS**: Measured via `/usr/bin/time -l` (`maximum resident set size`), Eldrag `--metrics-json` (`getrusage`), and 50 ms `ps -ax -o pid=,ppid=,rss=,time=,command=` polling across all descendant and daemon JVM processes matching the isolated `GRADLE_USER_HOME` / cache path. Idle RSS is measured 3 seconds after build completion.
- **Disk Usage & Redundant Artifacts**: Measured by walking the cache and project `build/` directories, deduplicating physical disk blocks by `(st_dev, st_ino)` (so CAS hardlinks count once) and hashing every distinct inode's contents via SHA-256 to count exact duplicate copies.
- **Durations**: Cold build (1 run from empty cache), no-op build (median of 5 runs), leaf edit in `:app/AppKt01.kt` (median of 3 runs), core edit in `:common/Common01.java` (median of 3 runs).

---

## 3. Measured Comparison Results

| Metric | Eldrag `0.1.0` (`ReleaseFast`) | Gradle `8.12.1` (Daemon) | Gradle `8.12.1` (`--no-daemon`) | Eldrag vs. Gradle (Daemon) |
| :--- | ---: | ---: | ---: | :--- |
| **Cold Build Duration** | **7,143.6 ms** | 45,492.7 ms | 62,755.3 ms | **6.37x faster** |
| **No-op Build Duration** (median x5) | **11.17 ms** | 1,602.71 ms | 8,523.60 ms | **143.5x faster** |
| **Incremental Leaf Edit** (`AppKt01.kt`, median x3) | **2,389.13 ms** | 2,479.48 ms | 12,634.35 ms | **1.04x faster** |
| **Incremental Core Edit** (`Common01.java`, median x3) | 5,299.73 ms | **2,432.81 ms** | 9,394.91 ms | 2.18x slower vs. daemon (1.77x faster vs. `--no-daemon`) |
| **Idle Memory (3s post-build)** | **0.00 MiB** | 409.59 MiB | 0.00 MiB | **Zero lingering daemon RAM** |
| **Peak Orchestrator / Client RSS** | **20.03 MiB** (3.97 MiB no-op) | 107.06 MiB (client only) | 544.80 MiB | **5.3x–27.2x lower** |
| **Peak Total Process-Tree RSS** | **541.84 MiB** (3.97 MiB no-op) | 1,229.61 MiB (520.34 MiB no-op) | 1,204.62 MiB (570.61 MiB no-op) | **2.27x lower cold / 131x lower no-op** |
| **Total Disk Usage** (cache + outputs) | **4.54 MiB** | 392.73 MiB | 392.61 MiB | **86.5x smaller** |
| **Dependency / Tool Cache Size** | **4.11 MiB** | 384.05 MiB (`modules-2`: 100.26 MiB) | 383.68 MiB (`modules-2`: 99.75 MiB) | **93.4x smaller** (24.4x vs. `modules-2`) |
| **File Count / Unique Inodes** | **252 entries / 245 inodes** | 1,902 entries / 1,902 inodes | 1,919 entries / 1,919 inodes | **7.5x fewer files** |
| **Redundant Artifact Copies** | **62 copies (0.15 MiB)** | 856 copies (2.47 MiB) | 862 copies (2.48 MiB) | **13.8x fewer duplicates** |
| **Cold CPU Time (self + children)** | **10,452.0 ms** (146.3% util) | 12,460.0 ms (27.4% util) | *1,290.0 ms client only\** | **16.1% lower CPU, 5.3x higher parallelism** |
| **Cold Page Reclaims / Block I/O** | 157,049 reclaims / 0 block ops | 15,992 client reclaims | 12,351 client reclaims | Client vs. full-tree `time -l` |
| **No-op Processes Spawned** | **0** | Persistent daemon RPC | Spawns single-use JVM | **Zero JVM startup** |

> \*Note on `--no-daemon` CPU & `time -l` client counters: Under `/usr/bin/time -l`, Gradle spawns detached daemon child processes (`GradleDaemon --foreground` in `--no-daemon` mode and persistent daemons in default mode). For `gradle_daemon`, `run_bench.py` captured daemon CPU time via `ps` before stopping the daemon (`12,460.0 ms` total). For `gradle_nodaemon`, the short-lived foreground daemon exited before post-build `ps` sampling, so `/usr/bin/time -l` recorded only the launcher client's `1,290.0 ms` CPU time and `12,351` page reclaims.

---

## 4. Analysis & Engineering Takeaways

### Where Eldrag Wins Decisively

1. **Zero Idle Memory & Dramatic Peak Memory Reduction**: Eldrag releases 100% of its memory upon exit (`0.00 MiB` idle vs. `409.59 MiB` lingering daemon). Even during a full cold multi-module Java+Kotlin build, total peak RSS across Eldrag + compilers (`541.84 MiB`) is less than half of Gradle's (`1,229.61 MiB`).
2. **Storage Efficiency (86.5x Smaller Disk Footprint)**: Eldrag stores `4.54 MiB` total (`4.11 MiB` CAS + `0.43 MiB` project outputs) with hardlinked `.jar` views (`245` unique inodes for `252` paths) and zero redundant dependency JAR copies. Gradle occupies `392.73 MiB` across plugin resolution artifacts, `modules-2`, wrapper metadata, generated script caches, and `856` duplicate files.
3. **Instant No-op & Cold Builds**: Cached toolchain probes and `StatCache` allow Eldrag to validate all 33 tasks across 4 modules in **11.17 ms** with **0 spawned processes** and **3.97 MiB** peak RSS — over **140x faster** than warm Gradle daemon no-op builds (`1,602.71 ms`). Cold builds finish **6.37x faster** (`7.14s` vs. `45.49s`) because Eldrag avoids downloading/compiling Gradle plugins, script caches, and daemon startup.

### Honest Trade-Offs (And Why Phase 2 Addresses Them)

- **Core-Module Incremental Edits (`5.30s` vs. `2.43s` on warm Gradle daemon)**: When `Common01.java`'s method body changes, Gradle's warm JVM daemon leverages classpath ABI snapshots to skip downstream recompilation and avoids cold `kotlinc` JVM JIT startup. Eldrag's MVP uses whole-JAR SHA-256 invalidation and spawns fresh `javac`/`kotlinc` processes, paying ~1.7s per cold `kotlinc` invocation across `:service` and `:app` (while still beating `--no-daemon` Gradle's `9.39s`).
- **Planned Phase 2 Solution**: Implementing bytecode ABI fingerprinting in `src/cache/` will allow downstream modules to remain `UP-TO-DATE` across implementation-only edits, and an opt-in idle-timeout-bounded compiler worker will amortize `kotlinc` JIT overhead without permanent idle RAM consumption.

---

## 5. Reproducing Locally

```bash
zig build -Doptimize=ReleaseFast
python3 benchmarks/run_bench.py
```

Raw measurements are written to `benchmarks/results.json`.
