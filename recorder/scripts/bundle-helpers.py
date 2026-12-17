#!/usr/bin/env python3
"""Bundle standalone CLI helpers (uv, whisper-cli, whisper-server, ffmpeg, ffprobe) and their non-system dylibs
into `MeetRecorder.app/Contents/Helpers` and `Contents/Frameworks`, rewriting all load paths to `@loader_path`.

Verifies with `otool -L` that zero `/opt/homebrew`, `/usr/local`, `/Users`, or `/Volumes` paths remain,
signs every dylib and helper binary, and smoke-tests the relocated binaries.
"""

from __future__ import annotations

import argparse
import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path

HELPERS = ("uv", "whisper-cli", "whisper-server", "ffmpeg", "ffprobe")
SEARCH_DIRS = (Path("/opt/homebrew/bin"), Path("/usr/local/bin"), Path.home() / ".local/bin")
EXTERNAL_PREFIXES = ("/opt/homebrew", "/usr/local", "/Users/", "/Volumes/")


def find_binary(name: str) -> Path:
    found = shutil.which(name)
    if found:
        return Path(found)
    for d in SEARCH_DIRS:
        cand = d / name
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand
    raise SystemExit(f"error: required helper binary not found: {name}")


def otool_deps(path: Path) -> list[str]:
    out = subprocess.check_output(["otool", "-L", str(path)], text=True)
    deps: list[str] = []
    for line in out.splitlines()[1:]:
        line = line.strip()
        if not line:
            continue
        dep = line.split(" (compatibility version", 1)[0].strip()
        deps.append(dep)
    return deps


def otool_rpaths(path: Path) -> list[str]:
    out = subprocess.check_output(["otool", "-l", str(path)], text=True)
    rpaths: list[str] = []
    lines = out.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 6, len(lines))):
                if "path " in lines[j]:
                    val = lines[j].split("path ", 1)[1].split(" (offset", 1)[0].strip()
                    rpaths.append(val)
                    break
    return rpaths


def is_system_lib(dep: str) -> bool:
    return dep.startswith("/usr/lib/") or dep.startswith("/System/Library/")


def resolve_dep(dep: str, owner_real: Path, owner_rpaths: list[str]) -> Path | None:
    if is_system_lib(dep):
        return None
    if dep.startswith("/"):
        p = Path(dep)
        if p.exists():
            return p.resolve()
        raise SystemExit(f"error: missing dylib {dep} referenced by {owner_real}")
    if dep.startswith("@loader_path/"):
        rel = dep[len("@loader_path/"):]
        p = (owner_real.parent / rel).resolve()
        if p.exists():
            return p
    if dep.startswith("@executable_path/"):
        rel = dep[len("@executable_path/"):]
        p = (owner_real.parent / rel).resolve()
        if p.exists():
            return p
    if dep.startswith("@rpath/"):
        rel = dep[len("@rpath/"):]
        for rp in owner_rpaths:
            if rp.startswith("@loader_path/"):
                base = owner_real.parent / rp[len("@loader_path/"):]
            elif rp.startswith("@executable_path/"):
                base = owner_real.parent / rp[len("@executable_path/"):]
            elif rp.startswith("/"):
                base = Path(rp)
            else:
                continue
            cand = (base / rel).resolve()
            if cand.exists():
                return cand
        # Fallback: check sibling ../lib and /opt/homebrew/lib
        for base in (owner_real.parent.parent / "lib", Path("/opt/homebrew/lib"), Path("/usr/local/lib")):
            cand = (base / rel).resolve()
            if cand.exists():
                return cand
    raise SystemExit(f"error: cannot resolve {dep} from {owner_real} (rpaths={owner_rpaths})")


def copy_writable(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists():
        dst.unlink()
    shutil.copy2(src, dst)
    mode = dst.stat().st_mode
    dst.chmod(mode | stat.S_IWUSR | stat.S_IRUSR | stat.S_IXUSR)


def codesign(path: Path, identity: str) -> None:
    cmd = ["codesign", "--force", "--sign", identity]
    if identity.startswith("Developer ID Application:"):
        cmd += ["--options", "runtime", "--timestamp"]
    cmd.append(str(path))
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def run_install_name_tool(args: list[str]) -> None:
    subprocess.run(["install_name_tool", *args], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def bundle(app_dir: Path, identity: str) -> None:
    helpers_dir = app_dir / "Contents" / "Helpers"
    frameworks_dir = app_dir / "Contents" / "Frameworks"
    if helpers_dir.exists():
        shutil.rmtree(helpers_dir)
    if frameworks_dir.exists():
        shutil.rmtree(frameworks_dir)
    helpers_dir.mkdir(parents=True, exist_ok=True)
    frameworks_dir.mkdir(parents=True, exist_ok=True)

    # Map real dylib path -> target filename in Contents/Frameworks/
    real_to_name: dict[Path, str] = {}
    # Queue of (original_real_path, dest_path, is_helper)
    queue: list[tuple[Path, Path, bool]] = []
    copied_helpers: list[tuple[Path, Path]] = []

    for name in HELPERS:
        src = find_binary(name).resolve()
        dst = helpers_dir / name
        copy_writable(src, dst)
        copied_helpers.append((src, dst))
        queue.append((src, dst, True))

    # BFS over all non-system dylib dependencies
    processed_reals: set[Path] = set()
    all_targets: list[tuple[Path, Path, bool]] = []

    while queue:
        orig_real, dst, is_helper = queue.pop(0)
        all_targets.append((orig_real, dst, is_helper))
        rpaths = otool_rpaths(orig_real)
        deps = otool_deps(orig_real)
        # Skip self-id on dylibs (first entry of otool -L is the dylib's own install name)
        dep_entries = deps if is_helper else deps[1:]
        for dep in dep_entries:
            resolved = resolve_dep(dep, orig_real, rpaths)
            if resolved is None or resolved == orig_real:
                continue
            if resolved not in real_to_name:
                lib_name = Path(dep).name if not dep.startswith("@") else dep.split("/")[-1]
                # Avoid name collisions while preferring the SONAME referenced by dependents
                if lib_name in real_to_name.values():
                    lib_name = resolved.name
                real_to_name[resolved] = lib_name
                lib_dst = frameworks_dir / lib_name
                copy_writable(resolved, lib_dst)
                if resolved not in processed_reals:
                    processed_reals.add(resolved)
                    queue.append((resolved, lib_dst, False))

    # Rewrite install names and dependency paths
    for orig_real, dst, is_helper in all_targets:
        rpaths = otool_rpaths(orig_real)
        deps = otool_deps(orig_real)
        dep_entries = deps if is_helper else deps[1:]
        args: list[str] = []
        if not is_helper:
            args += ["-id", f"@loader_path/{dst.name}"]
        seen_changes: set[tuple[str, str]] = set()
        for dep in dep_entries:
            resolved = resolve_dep(dep, orig_real, rpaths)
            if resolved is None or resolved == orig_real:
                continue
            target_name = real_to_name[resolved]
            new_ref = f"@loader_path/../Frameworks/{target_name}" if is_helper else f"@loader_path/{target_name}"
            if dep != new_ref and (dep, new_ref) not in seen_changes:
                seen_changes.add((dep, new_ref))
                args += ["-change", dep, new_ref]
        if args:
            run_install_name_tool(args + [str(dst)])
        # Strip any leftover absolute Homebrew rpaths
        for rp in otool_rpaths(dst):
            if any(rp.startswith(p) for p in EXTERNAL_PREFIXES):
                run_install_name_tool(["-delete_rpath", rp, str(dst)])

    # Verify zero external paths remain anywhere
    all_files = sorted(frameworks_dir.iterdir()) + sorted(helpers_dir.iterdir())
    leaks: list[str] = []
    for f in all_files:
        for dep in otool_deps(f):
            if any(dep.startswith(p) for p in EXTERNAL_PREFIXES):
                leaks.append(f"{f.name}: {dep}")
        for rp in otool_rpaths(f):
            if any(rp.startswith(p) for p in EXTERNAL_PREFIXES):
                leaks.append(f"{f.name} rpath: {rp}")
    if leaks:
        raise SystemExit("error: external library references remain:\n  " + "\n  ".join(leaks))

    # Sign frameworks first, then helper binaries
    for f in sorted(frameworks_dir.iterdir()):
        codesign(f, identity)
    for f in sorted(helpers_dir.iterdir()):
        codesign(f, identity)

    # Smoke-test the relocated binaries so we know they actually load cleanly
    for cmd in (
        [str(helpers_dir / "uv"), "--version"],
        [str(helpers_dir / "whisper-cli"), "--help"],
        [str(helpers_dir / "ffmpeg"), "-version"],
        [str(helpers_dir / "ffprobe"), "-version"],
    ):
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        if res.returncode != 0:
            raise SystemExit(f"error: smoke test failed for {cmd}: {res.stderr[:300]}")

    total_bytes = sum(f.stat().st_size for f in all_files)
    print(f"Bundled {len(HELPERS)} helpers + {len(list(frameworks_dir.iterdir()))} dylibs "
          f"({total_bytes / 1_000_000:.1f} MB) into {app_dir}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Bundle standalone helpers + relocated dylibs into MeetRecorder.app")
    parser.add_argument("app", type=Path)
    parser.add_argument("--sign", default="-", help="codesign identity (default: ad-hoc '-')")
    args = parser.parse_args()
    bundle(args.app, args.sign)
    return 0


if __name__ == "__main__":
    sys.exit(main())
