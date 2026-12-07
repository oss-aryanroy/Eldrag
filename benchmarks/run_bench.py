#!/usr/bin/env python3
"""
Reproducible benchmark harness comparing Eldrag (ReleaseFast) vs Gradle 8.12.1
(both default daemon mode and --no-daemon mode) on the identical 4-module
Java 21 + Kotlin 2.1.20 project in benchmarks/project/.
"""

import hashlib
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import threading
import time
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJ_SRC = ROOT / "benchmarks" / "project"
ELDRAG_BIN = ROOT / "zig-out" / "bin" / "eldrag"
TMP_ROOT = ROOT / ".bench-tmp"
TOOLS_DIR = TMP_ROOT / "tools"
RESULTS_PATH = ROOT / "benchmarks" / "results.json"

GRADLE_VERSION = "8.12.1"
GRADLE_ZIP_URL = f"https://services.gradle.org/distributions/gradle-{GRADLE_VERSION}-bin.zip"


def ensure_eldrag() -> Path:
    if not ELDRAG_BIN.exists():
        print("[setup] Building eldrag (-Doptimize=ReleaseFast)...")
        subprocess.run(["zig", "build", "-Doptimize=ReleaseFast"], cwd=ROOT, check=True)
    return ELDRAG_BIN


def ensure_gradle() -> Path:
    on_path = shutil.which("gradle")
    if on_path:
        return Path(on_path)

    gradle_home = TOOLS_DIR / f"gradle-{GRADLE_VERSION}"
    gradle_bin = gradle_home / "bin" / "gradle"
    if gradle_bin.exists():
        return gradle_bin

    TOOLS_DIR.mkdir(parents=True, exist_ok=True)
    zip_path = TOOLS_DIR / f"gradle-{GRADLE_VERSION}-bin.zip"
    if not zip_path.exists():
        print(f"[setup] Downloading Gradle {GRADLE_VERSION} from {GRADLE_ZIP_URL}...")
        urllib.request.urlretrieve(GRADLE_ZIP_URL, zip_path)

    print(f"[setup] Extracting Gradle {GRADLE_VERSION} into {TOOLS_DIR}...")
    with zipfile.ZipFile(zip_path, "r") as zf:
        zf.extractall(TOOLS_DIR)
    os.chmod(gradle_bin, 0o755)
    return gradle_bin


def parse_time_l(stderr_text: str) -> dict:
    res = {
        "real_s": 0.0,
        "user_s": 0.0,
        "sys_s": 0.0,
        "max_rss_bytes": 0,
        "peak_footprint_bytes": 0,
        "page_reclaims": 0,
        "page_faults": 0,
        "block_in": 0,
        "block_out": 0,
    }
    m = re.search(r"([0-9.]+)\s+real\s+([0-9.]+)\s+user\s+([0-9.]+)\s+sys", stderr_text)
    if m:
        res["real_s"] = float(m.group(1))
        res["user_s"] = float(m.group(2))
        res["sys_s"] = float(m.group(3))

    patterns = {
        "max_rss_bytes": r"(\d+)\s+maximum resident set size",
        "peak_footprint_bytes": r"(\d+)\s+peak memory footprint",
        "page_reclaims": r"(\d+)\s+page reclaims",
        "page_faults": r"(\d+)\s+page faults",
        "block_in": r"(\d+)\s+block input operations",
        "block_out": r"(\d+)\s+block output operations",
    }
    for key, pat in patterns.items():
        pm = re.search(pat, stderr_text)
        if pm:
            res[key] = int(pm.group(1))
    return res


def parse_ps_cputime_ms(t_str: str) -> float:
    days = 0
    if "-" in t_str:
        d_part, t_str = t_str.split("-", 1)
        days = int(d_part)
    parts = t_str.split(":")
    if len(parts) == 2:
        mins, secs = int(parts[0]), float(parts[1])
        return ((days * 86400) + mins * 60 + secs) * 1000.0
    if len(parts) == 3:
        hrs, mins, secs = int(parts[0]), int(parts[1]), float(parts[2])
        return ((days * 86400) + hrs * 3600 + mins * 60 + secs) * 1000.0
    return 0.0


def sample_matching_processes(match_token: str | None = None, root_pid: int | None = None) -> tuple[int, list[tuple[int, int, float, str]]]:
    """
    Returns (total_rss_bytes, [(pid, rss_bytes, cpu_ms, cmd), ...]) for processes either
    matching `match_token` in their command line OR descending from `root_pid`.
    """
    try:
        out = subprocess.check_output(
            ["ps", "-ax", "-o", "pid=,ppid=,rss=,time=,command="],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return 0, []

    rows = []
    children_by_ppid: dict[int, list[int]] = {}
    info_by_pid: dict[int, tuple[int, float, str]] = {}

    for line in out.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 4)
        if len(parts) < 5:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            rss_bytes = int(parts[2]) * 1024
            cpu_ms = parse_ps_cputime_ms(parts[3])
        except ValueError:
            continue
        cmd = parts[4]
        children_by_ppid.setdefault(ppid, []).append(pid)
        info_by_pid[pid] = (rss_bytes, cpu_ms, cmd)

    selected_pids: set[int] = set()
    if root_pid is not None and root_pid in info_by_pid:
        stack = [root_pid]
        while stack:
            cur = stack.pop()
            if cur in selected_pids:
                continue
            selected_pids.add(cur)
            stack.extend(children_by_ppid.get(cur, []))

    if match_token:
        for pid, (_, _, cmd) in info_by_pid.items():
            if match_token in cmd:
                selected_pids.add(pid)

    total_rss = 0
    for pid in selected_pids:
        if pid in info_by_pid:
            rss, cpu_ms, cmd = info_by_pid[pid]
            total_rss += rss
            rows.append((pid, rss, cpu_ms, cmd))
    return total_rss, rows


def run_timed(cmd: list[str], cwd: Path, env: dict, daemon_token: str | None = None) -> dict:
    full_cmd = ["/usr/bin/time", "-l"] + cmd
    t0 = time.perf_counter()
    proc = subprocess.Popen(
        full_cmd,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

    peak_tree_rss = 0
    stop_flag = threading.Event()

    def poll():
        nonlocal peak_tree_rss
        while not stop_flag.is_set():
            tot, _ = sample_matching_processes(match_token=daemon_token, root_pid=proc.pid)
            if tot > peak_tree_rss:
                peak_tree_rss = tot
            time.sleep(0.05)

    poller = threading.Thread(target=poll, daemon=True)
    poller.start()

    stdout, stderr = proc.communicate()
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    stop_flag.set()
    poller.join(timeout=1.0)

    if proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(cmd)}\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}")

    tinfo = parse_time_l(stderr)
    return {
        "wall_ms": round(elapsed_ms, 2),
        "time_l": tinfo,
        "peak_sampled_tree_rss_bytes": peak_tree_rss,
        "stdout": stdout,
        "stderr": stderr,
    }


def analyze_disk_and_duplicates(dirs: list[Path]) -> dict:
    """
    Computes physical disk usage (deduplicated by (st_dev, st_ino) for hardlinks),
    logical total bytes, regular file count, and redundant artifact duplicates by SHA-256.
    """
    seen_inodes: dict[tuple[int, int], int] = {}
    inode_hashes: dict[tuple[int, int], tuple[str, int]] = {}
    hash_to_inodes: dict[str, set[tuple[int, int]]] = {}
    hash_sizes: dict[str, int] = {}
    total_path_entries = 0
    total_logical_bytes = 0

    for base in dirs:
        if not base.exists():
            continue
        for dirpath, _, filenames in os.walk(base):
            for fn in filenames:
                p = Path(dirpath) / fn
                try:
                    st = p.lstat()
                except OSError:
                    continue
                if not os.path.isfile(p) or os.path.islink(p):
                    continue
                total_path_entries += 1
                total_logical_bytes += st.st_size
                ino_key = (st.st_dev, st.st_ino)
                if ino_key not in seen_inodes:
                    phys = st.st_blocks * 512 if hasattr(st, "st_blocks") else st.st_size
                    seen_inodes[ino_key] = phys
                    h = hashlib.sha256()
                    with open(p, "rb") as f:
                        while True:
                            chunk = f.read(65536)
                            if not chunk:
                                break
                            h.update(chunk)
                    digest = h.hexdigest()
                    inode_hashes[ino_key] = (digest, st.st_size)
                    hash_to_inodes.setdefault(digest, set()).add(ino_key)
                    hash_sizes[digest] = st.st_size

    unique_physical_bytes = sum(seen_inodes.values())
    unique_logical_bytes = sum(sz for _, sz in inode_hashes.values())

    redundant_physical_copies = 0
    redundant_bytes = 0
    for digest, inos in hash_to_inodes.items():
        if len(inos) > 1:
            extra = len(inos) - 1
            redundant_physical_copies += extra
            redundant_bytes += extra * hash_sizes[digest]

    return {
        "file_path_entries": total_path_entries,
        "unique_inodes": len(seen_inodes),
        "unique_physical_bytes": unique_physical_bytes,
        "unique_logical_bytes": unique_logical_bytes,
        "total_logical_bytes": total_logical_bytes,
        "unique_content_blobs": len(hash_to_inodes),
        "redundant_artifact_copies": redundant_physical_copies,
        "redundant_artifact_bytes": redundant_bytes,
    }


def apply_leaf_edit(work_dir: Path, variant: int) -> None:
    p = work_dir / "app/src/main/kotlin/dev/eldrag/bench/app/AppKt01.kt"
    suffix = f"v{variant}"
    p.write_text(
        f"""package dev.eldrag.bench.app

import dev.eldrag.bench.service.Service01

object AppKt01 {{
    fun runPart(input: String): String {{
        val svc = Service01()
        return svc.summarize(input) + ":{suffix}"
    }}
}}
"""
    )


def apply_core_edit(work_dir: Path, variant: int) -> None:
    p = work_dir / "common/src/main/java/dev/eldrag/bench/common/Common01.java"
    mul = 31 + variant
    p.write_text(
        f"""package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common01 {{
    private static final Logger LOG = LoggerFactory.getLogger(Common01.class);

    private Common01() {{}}

    public static long compute(long seed) {{
        long v = (seed * {mul} + 7) ^ (1L * 2654435761L);
        if (LOG.isTraceEnabled()) {{
            LOG.trace("Common01 value={{}}", v);
        }}
        return v;
    }}

    public static String label(String input) {{
        return "Common01:" + input;
    }}
}}
"""
    )


def collect_project_build_dirs(work_dir: Path) -> list[Path]:
    dirs = []
    for mod in ["common", "domain", "service", "app"]:
        bd = work_dir / mod / "build"
        if bd.exists():
            dirs.append(bd)
    for meta in [".eldrag", ".gradle", "build"]:
        mp = work_dir / meta
        if mp.exists():
            dirs.append(mp)
    return dirs


def stop_gradle_daemons(gradle_bin: Path, gradle_home: Path, work_dir: Path) -> None:
    env = os.environ.copy()
    env["GRADLE_USER_HOME"] = str(gradle_home)
    subprocess.run(
        [str(gradle_bin), "--stop"],
        cwd=work_dir,
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def bench_eldrag(eldrag_bin: Path) -> dict:
    work_dir = TMP_ROOT / "work-eldrag"
    cache_dir = TMP_ROOT / "cache-eldrag"
    metrics_json = TMP_ROOT / "eldrag-metrics.json"
    shutil.rmtree(work_dir, ignore_errors=True)
    shutil.rmtree(cache_dir, ignore_errors=True)
    shutil.copytree(PROJ_SRC, work_dir)

    env = os.environ.copy()
    base_cmd = [
        str(eldrag_bin),
        "-p",
        str(work_dir),
        "--cache-dir",
        str(cache_dir),
        "build",
        "--metrics-json",
        str(metrics_json),
    ]

    print("[eldrag] Cold build...")
    cold = run_timed(base_cmd, ROOT, env)
    cold_metrics = json.loads(metrics_json.read_text())

    # Verify application output
    run_out = subprocess.check_output(
        [str(eldrag_bin), "-p", str(work_dir), "--cache-dir", str(cache_dir), "run", ":app", "--", "eldrag"],
        cwd=ROOT,
        text=True,
    )
    assert "Service12(Eldrag" in run_out, f"Unexpected eldrag run output: {run_out}"

    print("[eldrag] No-op builds (x5)...")
    noop_runs = [run_timed(base_cmd, ROOT, env) for _ in range(5)]
    noop_metrics = json.loads(metrics_json.read_text())

    print("[eldrag] Incremental leaf edits (x3)...")
    leaf_runs = []
    for i in range(1, 4):
        apply_leaf_edit(work_dir, i)
        leaf_runs.append(run_timed(base_cmd, ROOT, env))

    print("[eldrag] Incremental core edits (x3)...")
    core_runs = []
    for i in range(1, 4):
        apply_core_edit(work_dir, i)
        core_runs.append(run_timed(base_cmd, ROOT, env))

    time.sleep(3.0)
    idle_rss, _ = sample_matching_processes(match_token=str(cache_dir))

    dep_stats = analyze_disk_and_duplicates([cache_dir])
    total_stats = analyze_disk_and_duplicates([cache_dir] + collect_project_build_dirs(work_dir))

    peak_self_mb = cold_metrics["self_peak_rss_bytes"] / (1024 * 1024)
    peak_child_mb = cold_metrics["children_peak_rss_bytes"] / (1024 * 1024)
    peak_tree_mb = max(
        peak_self_mb,
        peak_child_mb,
        cold["peak_sampled_tree_rss_bytes"] / (1024 * 1024),
    )

    cold_cpu_ms = float(
        cold_metrics["self_user_ms"]
        + cold_metrics["self_sys_ms"]
        + cold_metrics["children_user_ms"]
        + cold_metrics["children_sys_ms"]
    )
    cpu_pct = (cold_cpu_ms / cold["wall_ms"]) * 100.0 if cold["wall_ms"] > 0 else 0.0

    return {
        "tool": "Eldrag 0.1.0 (Zig ReleaseFast)",
        "cold_build_ms": cold["wall_ms"],
        "noop_build_ms_median": round(statistics.median(r["wall_ms"] for r in noop_runs), 2),
        "noop_build_ms_all": [r["wall_ms"] for r in noop_runs],
        "inc_leaf_ms_median": round(statistics.median(r["wall_ms"] for r in leaf_runs), 2),
        "inc_leaf_ms_all": [r["wall_ms"] for r in leaf_runs],
        "inc_core_ms_median": round(statistics.median(r["wall_ms"] for r in core_runs), 2),
        "inc_core_ms_all": [r["wall_ms"] for r in core_runs],
        "peak_orchestrator_rss_mb": round(peak_self_mb, 2),
        "peak_total_rss_mb": round(peak_tree_mb, 2),
        "noop_peak_rss_mb": round(noop_metrics["self_peak_rss_bytes"] / (1024 * 1024), 2),
        "idle_rss_mb": round(idle_rss / (1024 * 1024), 2),
        "cpu_time_cold_ms": round(cold_cpu_ms, 1),
        "cpu_utilization_cold_pct": round(cpu_pct, 1),
        "cold_page_reclaims": cold["time_l"]["page_reclaims"],
        "cold_block_io": cold["time_l"]["block_in"] + cold["time_l"]["block_out"],
        "noop_processes_spawned": noop_metrics["processes_spawned"],
        "dep_cache_disk_mb": round(dep_stats["unique_physical_bytes"] / (1024 * 1024), 2),
        "total_disk_mb": round(total_stats["unique_physical_bytes"] / (1024 * 1024), 2),
        "total_file_entries": total_stats["file_path_entries"],
        "unique_inodes": total_stats["unique_inodes"],
        "redundant_artifacts": total_stats["redundant_artifact_copies"],
        "redundant_mb": round(total_stats["redundant_artifact_bytes"] / (1024 * 1024), 2),
    }


def bench_gradle(gradle_bin: Path, use_daemon: bool) -> dict:
    tag = "daemon" if use_daemon else "nodaemon"
    work_dir = TMP_ROOT / f"work-gradle-{tag}"
    gradle_home = TMP_ROOT / f"cache-gradle-{tag}"
    shutil.rmtree(work_dir, ignore_errors=True)
    shutil.rmtree(gradle_home, ignore_errors=True)
    shutil.copytree(PROJ_SRC, work_dir)
    gradle_home.mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    env["GRADLE_USER_HOME"] = str(gradle_home)
    # Use a distinct token inside GRADLE_USER_HOME so ps matches this isolated Gradle daemon/Kotlin daemon
    flags = ["--console=plain"]
    if not use_daemon:
        flags.append("--no-daemon")
    base_cmd = [str(gradle_bin), "build"] + flags

    try:
        print(f"[gradle:{tag}] Cold build...")
        cold = run_timed(base_cmd, work_dir, env, daemon_token=str(gradle_home))
        _, cold_procs = sample_matching_processes(match_token=str(gradle_home))
        cold_daemon_cpu_ms = sum(p[2] for p in cold_procs)

        print(f"[gradle:{tag}] No-op builds (x5)...")
        noop_runs = [run_timed(base_cmd, work_dir, env, daemon_token=str(gradle_home)) for _ in range(5)]

        print(f"[gradle:{tag}] Incremental leaf edits (x3)...")
        leaf_runs = []
        for i in range(1, 4):
            apply_leaf_edit(work_dir, i)
            leaf_runs.append(run_timed(base_cmd, work_dir, env, daemon_token=str(gradle_home)))

        print(f"[gradle:{tag}] Incremental core edits (x3)...")
        core_runs = []
        for i in range(1, 4):
            apply_core_edit(work_dir, i)
            core_runs.append(run_timed(base_cmd, work_dir, env, daemon_token=str(gradle_home)))

        time.sleep(3.0)
        idle_rss, idle_procs = sample_matching_processes(match_token=str(gradle_home))

        caches_dir = gradle_home / "caches"
        modules2_dir = caches_dir / "modules-2"
        dep_stats = analyze_disk_and_duplicates([caches_dir] if caches_dir.exists() else [gradle_home])
        modules2_stats = analyze_disk_and_duplicates([modules2_dir] if modules2_dir.exists() else [])
        total_stats = analyze_disk_and_duplicates([gradle_home] + collect_project_build_dirs(work_dir))

        all_runs = [cold] + noop_runs + leaf_runs + core_runs
        peak_sampled_mb = max(r["peak_sampled_tree_rss_bytes"] for r in all_runs) / (1024 * 1024)
        peak_time_l_mb = max(r["time_l"]["max_rss_bytes"] for r in all_runs) / (1024 * 1024)
        peak_total_mb = max(peak_sampled_mb, peak_time_l_mb)

        cold_client_cpu_ms = (cold["time_l"]["user_s"] + cold["time_l"]["sys_s"]) * 1000.0
        cold_cpu_ms = (cold_client_cpu_ms + cold_daemon_cpu_ms) if use_daemon else cold_client_cpu_ms
        cpu_pct = (cold_cpu_ms / cold["wall_ms"]) * 100.0 if cold["wall_ms"] > 0 else 0.0

        return {
            "tool": f"Gradle {GRADLE_VERSION} ({'daemon' if use_daemon else '--no-daemon'})",
            "cold_build_ms": cold["wall_ms"],
            "noop_build_ms_median": round(statistics.median(r["wall_ms"] for r in noop_runs), 2),
            "noop_build_ms_all": [r["wall_ms"] for r in noop_runs],
            "inc_leaf_ms_median": round(statistics.median(r["wall_ms"] for r in leaf_runs), 2),
            "inc_leaf_ms_all": [r["wall_ms"] for r in leaf_runs],
            "inc_core_ms_median": round(statistics.median(r["wall_ms"] for r in core_runs), 2),
            "inc_core_ms_all": [r["wall_ms"] for r in core_runs],
            "peak_client_rss_mb": round(peak_time_l_mb, 2),
            "peak_total_rss_mb": round(peak_total_mb, 2),
            "noop_peak_rss_mb": round(max(r["peak_sampled_tree_rss_bytes"] for r in noop_runs) / (1024 * 1024), 2),
            "idle_rss_mb": round(idle_rss / (1024 * 1024), 2),
            "idle_daemon_count": len(idle_procs),
            "cpu_time_cold_ms": round(cold_cpu_ms, 1),
            "cpu_utilization_cold_pct": round(cpu_pct, 1),
            "cold_page_reclaims": cold["time_l"]["page_reclaims"],
            "cold_block_io": cold["time_l"]["block_in"] + cold["time_l"]["block_out"],
            "dep_cache_disk_mb": round(dep_stats["unique_physical_bytes"] / (1024 * 1024), 2),
            "modules2_disk_mb": round(modules2_stats["unique_physical_bytes"] / (1024 * 1024), 2),
            "total_disk_mb": round(total_stats["unique_physical_bytes"] / (1024 * 1024), 2),
            "total_file_entries": total_stats["file_path_entries"],
            "unique_inodes": total_stats["unique_inodes"],
            "redundant_artifacts": total_stats["redundant_artifact_copies"],
            "redundant_mb": round(total_stats["redundant_artifact_bytes"] / (1024 * 1024), 2),
        }
    finally:
        stop_gradle_daemons(gradle_bin, gradle_home, work_dir)


def main() -> int:
    eldrag_bin = ensure_eldrag()
    gradle_bin = ensure_gradle()

    eldrag_res = bench_eldrag(eldrag_bin)
    gradle_daemon_res = bench_gradle(gradle_bin, use_daemon=True)
    gradle_nodaemon_res = bench_gradle(gradle_bin, use_daemon=False)

    env_meta = {
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "os": os.uname().sysname,
        "arch": os.uname().machine,
        "cpu_count": os.cpu_count(),
        "zig_version": subprocess.check_output(["zig", "version"], text=True).strip(),
        "java_version": subprocess.check_output(["javac", "-version"], stderr=subprocess.STDOUT, text=True).strip(),
        "gradle_version": GRADLE_VERSION,
        "project_modules": 4,
        "project_source_files": 53,
    }

    report = {
        "environment": env_meta,
        "eldrag": eldrag_res,
        "gradle_daemon": gradle_daemon_res,
        "gradle_nodaemon": gradle_nodaemon_res,
    }
    RESULTS_PATH.write_text(json.dumps(report, indent=2) + "\n")
    print(f"\nSaved raw benchmark results to {RESULTS_PATH}")
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
