#!/usr/bin/env python3
"""Builds each example with Gradle and with Eldrag and compares what comes out.

    python3 conformance/run.py [--gradle PATH] [--eldrag PATH] [example ...]

JVM examples: the same class files in each jar, and the same output from `run`.
Android examples: the same package details, resource names and DEX classes.
"""
import argparse
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXAMPLES = ["java-simple", "multi-module-jvm", "android-hello"]
# Known difference: Eldrag always writes these two; AGP 8 only on request.
EXTRA_CLASSES = re.compile(r"/(BuildConfig|Manifest(\$permission)?)$")


def run(argv, cwd):
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, errors="replace")
    if done.returncode != 0:
        raise RuntimeError(f"{' '.join(map(str, argv))} failed:\n{done.stdout[-3000:]}{done.stderr[-3000:]}")
    return done.stdout


def jars(project):
    return {
        str(jar.relative_to(project)): {n for n in zipfile.ZipFile(jar).namelist() if n.endswith(".class")}
        for jar in project.glob("**/build/libs/*.jar")
    }


def build_tool(name):
    sdk = os.environ.get("ANDROID_HOME") or os.path.expanduser(
        "~/Library/Android/sdk" if sys.platform == "darwin" else "~/Android/Sdk")
    found = sorted(pathlib.Path(sdk, "build-tools").glob("*/" + name))
    if not found:
        raise RuntimeError(f"no {name} under {sdk}/build-tools; set ANDROID_HOME")
    return found[-1]


def apk_facts(apk):
    badging = run([build_tool("aapt2"), "dump", "badging", apk], apk.parent)
    package = re.search(r"package: name='([^']*)' versionCode='([^']*)' versionName='([^']*)'", badging)
    keep = ("sdkVersion", "targetSdkVersion", "uses-permission", "launchable-activity", "application-label:")
    resources = run([build_tool("aapt2"), "dump", "resources", apk], apk.parent)
    dex = run([build_tool("dexdump"), apk], apk.parent)
    classes = set(re.findall(r"Class descriptor +: 'L([^;]+);'", dex))
    return {
        "manifest": {" ".join(package.groups())} | {l for l in badging.splitlines() if l.startswith(keep)},
        "resources": set(re.findall(r"^ *resource 0x[0-9a-f]+ (\S+)", resources, re.M)),
        # D8 names its helper classes differently from run to run of different drivers.
        "classes": {c for c in classes if "$$" not in c and not c.endswith("-IA") and not re.search(r"/R(\$|$)", c)},
    }


def compare(label, gradle, eldrag):
    problems = []
    for key, items in (("only from Gradle", gradle - eldrag), ("only from Eldrag", eldrag - gradle)):
        if items:
            shown = ", ".join(sorted(items)[:8])
            problems.append(f"{label}: {len(items)} {key}: {shown}")
    return problems


def check(name, work, gradle, eldrag):
    source = ROOT / "examples" / name
    skip = shutil.ignore_patterns("build", ".gradle", ".eldrag")
    g = shutil.copytree(source, work / "gradle" / name, ignore=skip)
    e = shutil.copytree(source, work / "eldrag" / name, ignore=skip)
    if (source / "app/src/main/AndroidManifest.xml").exists():
        run([gradle, "--no-daemon", "-q", "assembleDebug"], g)
        run([eldrag, "-q", "assembleDebug"], e)
        apk = "app/build/outputs/apk/debug/app-debug.apk"
        theirs, ours = apk_facts(g / apk), apk_facts(e / apk)
        ours["classes"] -= {c for c in ours["classes"] - theirs["classes"] if EXTRA_CLASSES.search(c)}
        return [p for key in theirs for p in compare(key, theirs[key], ours[key])]

    run([gradle, "--no-daemon", "-q", "build"], g)
    run([eldrag, "-q", "build"], e)
    theirs, ours = jars(g), jars(e)
    problems = compare("jars", set(theirs), set(ours))
    for jar in sorted(set(theirs) & set(ours)):
        problems += compare(jar, theirs[jar], ours[jar])
    app = ":app" if (source / "app").is_dir() else None
    expected = run([gradle, "--no-daemon", "-q", f"{app}:run" if app else "run"], g)
    actual = run([eldrag, "-q", "run"] + ([app] if app else []), e)
    if expected.strip() != actual.strip():
        problems.append(f"run output differs:\n  Gradle: {expected.strip()}\n  Eldrag: {actual.strip()}")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--gradle", default=shutil.which("gradle"))
    parser.add_argument("--eldrag", default=str(ROOT / "zig-out/bin/eldrag"))
    parser.add_argument("examples", nargs="*", default=EXAMPLES)
    args = parser.parse_args()
    if not args.gradle:
        parser.error("no gradle on PATH; pass --gradle")
    failed = False
    with tempfile.TemporaryDirectory(prefix="eldrag-conformance-") as tmp:
        for name in args.examples:
            try:
                problems = check(name, pathlib.Path(tmp), args.gradle, args.eldrag)
            except RuntimeError as err:
                problems = [str(err)]
            failed |= bool(problems)
            print(f"{'FAIL' if problems else 'PASS'} {name}")
            for problem in problems:
                print("  " + problem)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
