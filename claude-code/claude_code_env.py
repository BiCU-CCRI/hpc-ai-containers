#!/opt/miniforge3/bin/python3
"""Independent environment health check and lockfile-only restore for uv, pixi, and conda.

Installed at /usr/local/bin/claude-env inside the Claude Code container (runs on
Miniforge's off-PATH Python 3.12 stdlib so project environments need not contain Python).

Exit codes:
  0   Healthy (or restored cleanly)
  2   Usage error, no project manifest/lockfile, or conflicting lockfiles
  10  Manifest-vs-lockfile drift (or unlocked manifest); restore never re-solves
  11  Environment missing, lags changed lockfile, unstamped, or workdir moved
  12  Environment corrupted (missing RECORD/conda-meta files, unsynced packages, or runner failure)
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

SYSTEM_PREFIXES = ("/bin/", "/sbin/", "/usr/", "/lib/", "/lib64/", "/opt/")
CONDA_FILES = ("environment.lock.yml", "environment.yml", "environment.yaml")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def has_local_gpu() -> bool:
    return (
        Path("/dev/nvidia0").exists() or Path("/opt/nvidia/lib64/libcuda.so.1").exists()
    )


def detect_cuda_override(manager: str, lock_path: Path) -> str | None:
    if os.environ.get("CONDA_OVERRIDE_CUDA") or has_local_gpu():
        return None
    if manager == "pixi":
        for manifest_name in ("pixi.toml", "pyproject.toml"):
            p = Path(manifest_name)
            if p.is_file():
                try:
                    data = tomllib.loads(p.read_text(encoding="utf-8"))
                except Exception:
                    data = {}
                root = (
                    data.get("tool", {}).get("pixi", data)
                    if manifest_name == "pyproject.toml"
                    else data
                )
                cuda = root.get("system-requirements", {}).get("cuda")
                if cuda:
                    return str(cuda)
                for plat in root.get("workspace", root.get("project", {})).get(
                    "platforms", []
                ):
                    if isinstance(plat, dict) and plat.get("cuda"):
                        return str(plat["cuda"])
        if lock_path.is_file() and "__cuda" in lock_path.read_text(
            encoding="utf-8", errors="ignore"
        ):
            return "12"
    elif manager == "conda" and lock_path.is_file():
        text = lock_path.read_text(encoding="utf-8", errors="ignore")
        if re.search(
            r"\b(__cuda|cuda-version|cuda-runtime|cudatoolkit|pytorch-cuda)\b", text
        ):
            return "12"
    return None


def build_sub_env(manager: str, lock_path: Path) -> dict[str, str]:
    env = os.environ.copy()
    cuda = detect_cuda_override(manager, lock_path)
    if cuda:
        env["CONDA_OVERRIDE_CUDA"] = cuda
    return env


def detect_project() -> tuple[str | None, Path | None, Path | None, int, str]:
    """Return (manager, lock_path, env_prefix, err_code, err_msg)."""
    has_pixi_lock = Path("pixi.lock").is_file()
    has_pixi_toml = Path("pixi.toml").is_file()
    has_uv_lock = Path("uv.lock").is_file()
    conda_file = next((Path(f) for f in CONDA_FILES if Path(f).is_file()), None)

    present = [
        m
        for m, ok in (
            ("pixi", has_pixi_lock or has_pixi_toml),
            ("uv", has_uv_lock),
            ("conda", conda_file is not None),
        )
        if ok
    ]
    if len(present) > 1:
        return (
            None,
            None,
            None,
            2,
            f"conflicting environment files present ({', '.join(present)}); keep one manager",
        )

    if has_pixi_lock:
        return "pixi", Path("pixi.lock"), Path(".pixi/envs/default"), 0, ""
    if has_pixi_toml:
        return (
            "pixi",
            None,
            Path(".pixi/envs/default"),
            10,
            "pixi.toml exists without pixi.lock",
        )

    if Path("pyproject.toml").is_file() and not has_uv_lock:
        try:
            pyproj = tomllib.loads(Path("pyproject.toml").read_text(encoding="utf-8"))
        except Exception:
            pyproj = {}
        if "pixi" in pyproj.get("tool", {}):
            if conda_file is not None:
                return (
                    None,
                    None,
                    None,
                    2,
                    "conflicting environment files present (pixi, conda); keep one manager",
                )
            return (
                "pixi",
                None,
                Path(".pixi/envs/default"),
                10,
                "pyproject.toml [tool.pixi] exists without pixi.lock",
            )
        if not conda_file:
            return (
                "uv",
                None,
                Path(".venv"),
                10,
                "pyproject.toml exists without uv.lock",
            )

    if has_uv_lock:
        return "uv", Path("uv.lock"), Path(".venv"), 0, ""
    if conda_file is not None:
        return "conda", conda_file, Path(".conda"), 0, ""

    return (
        None,
        None,
        None,
        2,
        "no pixi.lock, uv.lock, or environment[.lock].yml found in current directory",
    )


def stamp_path(manager: str) -> Path:
    return Path(".sandbox/envstamp") / f"{manager}.json"


def read_stamp(manager: str) -> dict[str, str] | None:
    sp = stamp_path(manager)
    if not sp.is_file():
        return None
    try:
        data = json.loads(sp.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def write_stamp(manager: str, lock_path: Path, real_pwd: str) -> None:
    sp = stamp_path(manager)
    sp.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "manager": manager,
        "lock_file": lock_path.name,
        "lock_sha256": sha256_file(lock_path),
        "workdir": real_pwd,
    }
    hist = Path(".conda/conda-meta/history")
    if manager == "conda" and hist.is_file():
        payload["history_sha256"] = sha256_file(hist)
    tmp = sp.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, sp)


def check_prefix_paths(
    manager: str, env_prefix: Path, real_pwd: str, fast_only: bool = False
) -> str | None:
    """Verify symlinks and bin/* shebangs belong to real_pwd (or system dirs) and exist."""
    real_prefix = real_pwd.rstrip("/") + "/"
    py_bin = env_prefix / "bin" / "python"
    if os.path.lexists(py_bin):
        if not py_bin.exists():
            return f"broken python symlink: {py_bin}"
        resolved_py = os.path.realpath(py_bin)
        if not resolved_py.startswith(real_prefix) and not resolved_py.startswith(
            SYSTEM_PREFIXES
        ):
            return f"python resolves outside workdir ({resolved_py})"

    bin_dir = env_prefix / "bin"
    if not bin_dir.is_dir():
        return f"missing bin directory: {bin_dir}"

    checked = 0
    for entry in sorted(bin_dir.iterdir()):
        if entry.is_symlink() or not entry.is_file():
            continue
        try:
            with entry.open("rb") as f:
                head = f.read(512)
        except OSError as exc:
            return f"unreadable binary {entry.name}: {exc}"
        if not head.startswith(b"#!"):
            continue
        lines = head.decode("utf-8", errors="replace").splitlines()
        first_line = lines[0][2:].strip()
        if not first_line:
            continue
        # Handle paths with spaces before falling back to whitespace-split interpreter + arg.
        interp = (
            first_line if os.path.isfile(first_line) else first_line.split(None, 1)[0]
        )
        # Long HPC paths (>127 chars) use #!/bin/sh + '''exec' "/abs/path/bin/python" "$0" "$@".
        if interp == "/bin/sh" and len(lines) > 1:
            m_exec = re.search(r"exec['\"]?\s+['\"]?(/[^'\"\s]+)", lines[1])
            if m_exec:
                interp = m_exec.group(1)
        if not os.path.isfile(interp):
            return f"broken shebang in {entry}: {interp} missing"
        real_interp = os.path.realpath(interp)
        if not interp.startswith(real_prefix) and not interp.startswith(
            SYSTEM_PREFIXES
        ):
            return f"relocated shebang in {entry}: {interp} is outside {real_pwd}"
        if not real_interp.startswith(real_prefix) and not real_interp.startswith(
            SYSTEM_PREFIXES
        ):
            return f"relocated shebang target in {entry}: {real_interp} is outside {real_pwd}"
        checked += 1
        if fast_only and checked >= 3:
            break

    if manager == "conda":
        hist = env_prefix / "conda-meta" / "history"
        if hist.is_file():
            # Check the initial create command recorded by conda for stale prefix paths.
            for line in hist.read_text(encoding="utf-8", errors="ignore").splitlines()[
                :30
            ]:
                m = re.search(r"(?:--prefix|-p)\s+(\S+)", line)
                if m:
                    rec = m.group(1).strip("'\"")
                    if rec.startswith("/") and os.path.normpath(
                        rec
                    ) != os.path.normpath(str(Path(real_pwd) / ".conda")):
                        return f"conda history prefix ({rec}) differs from {Path(real_pwd) / '.conda'}"
                    break
    return None


def check_conda_meta(env_prefix: Path) -> tuple[str | None, set[str], dict[str, str]]:
    meta_dir = env_prefix / "conda-meta"
    if not meta_dir.is_dir():
        return f"missing {meta_dir}", set(), {}
    records = sorted(meta_dir.glob("*.json"))
    if not records:
        return f"empty {meta_dir} (no package records)", set(), {}
    # Conda recipes (e.g. conda-forge pip) may prune entrypoints or omit RECORD after wheel
    # install; conda-meta is authoritative for conda-installed packages.
    conda_dists: set[str] = set()
    installed: dict[str, str] = {}
    for rec in records:
        try:
            data = json.loads(rec.read_text(encoding="utf-8"))
            installed[str(data["name"]).lower()] = str(data["version"])
        except Exception as exc:
            return f"corrupted {rec.name}: {exc}", set(), {}
        for rel in data.get("files", []):
            full = env_prefix / rel
            if not os.path.lexists(full):
                return f"missing file {rel} (from {rec.name})", set(), {}
            if rel.endswith((".dist-info/RECORD", ".dist-info/METADATA")):
                conda_dists.add(os.path.realpath(full.parent))
    return None, conda_dists, installed


def check_conda_versions(lock_path: Path, installed: dict[str, str]) -> str | None:
    """Compare conda-meta package versions against name=version pins in environment.lock.yml."""
    pins: dict[str, str] = {}
    in_deps = False
    pip_indent: int | None = None
    for raw in lock_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        stripped = line.strip()
        if indent == 0 and not stripped.startswith("-"):
            in_deps = stripped == "dependencies:"
            pip_indent = None
            continue
        if not in_deps or not stripped.startswith("-"):
            continue
        if pip_indent is not None and indent > pip_indent:
            continue
        pip_indent = None
        item = stripped[1:].strip().strip("'\"")
        if item == "pip:":
            pip_indent = indent
            continue
        m = re.match(
            r"^(?:[A-Za-z0-9_.\-/]+::)?([A-Za-z0-9_.\-]+)=([^=\s]+)(?:=[^=\s]+)?$", item
        )
        if m:
            pins[m.group(1).lower()] = m.group(2)
    for name, ver in sorted(pins.items()):
        if name not in installed:
            return f"{name}={ver} pinned in {lock_path.name} is not installed"
        if installed[name] != ver:
            return f"{name}: installed {installed[name]} != {lock_path.name} {ver}"
    for name in sorted(installed.keys() - pins.keys()):
        return f"{name}={installed[name]} installed in conda-meta but absent from {lock_path.name}"
    return None


def check_dist_info_records(
    env_prefix: Path, skip_dists: set[str] | frozenset[str] = frozenset()
) -> str | None:
    raw_dirs = (
        sorted((env_prefix / "lib").glob("python*/site-packages"))
        if (env_prefix / "lib").is_dir()
        else []
    )
    # Deduplicate symlinked python dirs (conda-forge python>=3.10 ships lib/python3.1 -> python3.12).
    site_dirs = list({os.path.realpath(p): p for p in raw_dirs if p.is_dir()}.values())
    if env_prefix == Path(".venv") and not site_dirs:
        return "missing .venv/lib/python*/site-packages"
    for sp in site_dirs:
        for dist in sorted(sp.glob("*.dist-info")):
            if os.path.realpath(dist) in skip_dists:
                continue
            rec_file = dist / "RECORD"
            if not rec_file.is_file():
                return f"missing RECORD in {dist.name}"
            try:
                with rec_file.open(
                    "r", encoding="utf-8", errors="replace", newline=""
                ) as f:
                    for row in csv.reader(f):
                        if not row or not row[0] or row[0].endswith(".pyc"):
                            continue
                        target = os.path.normpath(os.path.join(sp, row[0]))
                        if not os.path.lexists(target):
                            return f"missing file {row[0]} (from {dist.name})"
            except Exception as exc:
                return f"corrupted {rec_file}: {exc}"
    return None


def run_check(
    job_mode: bool = False, write_stamp_flag: bool = False, quiet: bool = False
) -> tuple[int, str]:
    """Run health checks and return (exit_code, reason_tag)."""

    def emit(status: str, step: str, detail: str) -> None:
        if not quiet:
            print(f"{status} [{step}] {detail}")

    manager, lock_path, env_prefix, err_code, err_msg = detect_project()
    if err_code != 0 or manager is None or lock_path is None or env_prefix is None:
        emit("FAIL", "detect", err_msg)
        return err_code, "detect_failed"
    emit(
        "PASS", "detect", f"manager={manager} lock={lock_path.name} prefix={env_prefix}"
    )

    sub_env = build_sub_env(manager, lock_path)

    # Step 2: Manifest-vs-lockfile check (skipped in --job fast mode and for conda).
    if not job_mode and manager in ("uv", "pixi"):
        cmd = (
            ["uv", "lock", "--check"]
            if manager == "uv"
            else ["pixi", "lock", "--check"]
        )
        res = subprocess.run(cmd, env=sub_env, capture_output=True, text=True)
        if res.returncode != 0:
            msg = (res.stderr or res.stdout).strip().splitlines()
            tail = msg[-1] if msg else f"{' '.join(cmd)} failed"
            emit("FAIL", "lock", tail)
            return 10, "manifest_drift"
        emit("PASS", "lock", f"{' '.join(cmd)} ok")

    # Step 3: Environment directory existence, relocation check, and lock/path stamp.
    outer_dir = Path(".pixi") if manager == "pixi" else env_prefix
    if not outer_dir.is_dir() or not env_prefix.is_dir():
        emit("FAIL", "prefix", f"missing environment directory {env_prefix}")
        return 11, "env_missing"

    real_pwd = os.path.realpath(os.getcwd())
    path_err = check_prefix_paths(manager, env_prefix, real_pwd, fast_only=job_mode)
    if path_err:
        emit("FAIL", "prefix", path_err)
        return 11, "workdir_moved"

    current_sha = sha256_file(lock_path)
    stamp: dict[str, str] | None = None
    if not write_stamp_flag:
        stamp = read_stamp(manager)
        if stamp is None:
            emit(
                "FAIL",
                "stamp",
                f"missing {stamp_path(manager)} (run 'claude-env check --stamp' or 'claude-env restore --yes')",
            )
            return 11, "stamp_missing"
        if stamp.get("workdir") != real_pwd:
            emit(
                "FAIL",
                "stamp",
                f"workdir changed ({stamp.get('workdir')} -> {real_pwd})",
            )
            return 11, "workdir_moved"
        if (
            stamp.get("lock_file") != lock_path.name
            or stamp.get("lock_sha256") != current_sha
        ):
            emit(
                "FAIL",
                "stamp",
                f"{lock_path.name} changed since environment was last synced",
            )
            return 11, "lock_changed"
        if job_mode and manager == "conda" and stamp.get("history_sha256"):
            hist = env_prefix / "conda-meta" / "history"
            if not hist.is_file() or sha256_file(hist) != stamp["history_sha256"]:
                emit(
                    "FAIL",
                    "stamp",
                    ".conda/conda-meta/history changed since environment was last synced",
                )
                return 12, "sync_drift"
        emit(
            "PASS",
            "stamp",
            f"{lock_path.name} sha256={current_sha[:12]} workdir={real_pwd}",
        )

    # Step 4: Fast return for compute-node --job mode; full sync + file + runner verification otherwise.
    if job_mode:
        emit("PASS", "job", "fast compute-node check passed")
        return 0, "ok"

    if manager == "uv":
        sync_res = subprocess.run(
            ["uv", "sync", "--locked", "--check"],
            env=sub_env,
            capture_output=True,
            text=True,
        )
        if sync_res.returncode != 0:
            msg = (sync_res.stderr or sync_res.stdout).strip().splitlines()
            tail = msg[-1] if msg else "uv sync --locked --check failed"
            emit("FAIL", "sync", tail)
            return 12, "sync_drift"
        emit("PASS", "sync", "uv sync --locked --check ok")

    conda_dists: set[str] = set()
    if manager in ("pixi", "conda"):
        cm_err, conda_dists, conda_pkgs = check_conda_meta(env_prefix)
        if cm_err:
            emit("FAIL", "files", cm_err)
            return 12, "files_corrupted"
        if manager == "conda":
            if lock_path.name == "environment.lock.yml":
                ver_err = check_conda_versions(lock_path, conda_pkgs)
                if ver_err:
                    emit("FAIL", "sync", ver_err)
                    return 12, "sync_drift"
                emit("PASS", "sync", f"{lock_path.name} package versions ok")
            if stamp and stamp.get("history_sha256"):
                hist = env_prefix / "conda-meta" / "history"
                if not hist.is_file() or sha256_file(hist) != stamp["history_sha256"]:
                    emit(
                        "FAIL",
                        "sync",
                        ".conda/conda-meta/history changed since environment was last synced",
                    )
                    return 12, "sync_drift"
    rec_err = check_dist_info_records(env_prefix, conda_dists)
    if rec_err:
        emit("FAIL", "files", rec_err)
        return 12, "files_corrupted"
    emit("PASS", "files", "all recorded package files present")

    has_py = (env_prefix / "bin" / "python").exists()
    probe = ["python", "-c", "import sys"] if has_py else ["true"]
    if manager == "uv":
        runner_cmd = ["uv", "run", "--no-sync", *probe]
    elif manager == "pixi":
        runner_cmd = ["pixi", "run", "--as-is", *probe]
    else:
        runner_cmd = ["conda", "run", "-p", "./.conda", *probe]

    res = subprocess.run(runner_cmd, env=sub_env, capture_output=True, text=True)
    if res.returncode != 0:
        msg = (res.stderr or res.stdout).strip().splitlines()
        tail = (
            msg[-1] if msg else f"{' '.join(runner_cmd)} failed (rc={res.returncode})"
        )
        emit("FAIL", "runner", tail)
        return 12, "runner_failed"
    emit("PASS", "runner", f"{' '.join(runner_cmd[:3])} ok")

    if write_stamp_flag:
        write_stamp(manager, lock_path, real_pwd)
        emit(
            "PASS", "stamp", f"wrote {stamp_path(manager)} (sha256={current_sha[:12]})"
        )

    return 0, "ok"


def run_restore(assume_yes: bool = False) -> int:
    rc, reason = run_check(job_mode=False, write_stamp_flag=False, quiet=False)
    if rc == 0:
        print("claude-env restore: environment is already healthy; nothing to do")
        return 0
    if rc in (2, 10):
        print(
            f"claude-env restore: refusing to restore ({reason}, exit {rc}); fix manifest/lockfile first",
            file=sys.stderr,
        )
        return rc
    if rc == 11 and reason in ("lock_changed", "stamp_missing") and not assume_yes:
        print(
            f"claude-env restore: environment exists and {reason} — ask the user first, then re-run 'claude-env restore --yes'",
            file=sys.stderr,
        )
        return 11

    manager, lock_path, env_prefix, _, _ = detect_project()
    assert manager is not None and lock_path is not None and env_prefix is not None
    before_sha = sha256_file(lock_path)
    sub_env = build_sub_env(manager, lock_path)
    real_prefix = os.path.realpath(os.getcwd()).rstrip("/") + "/"

    target_dir = Path(".pixi") if manager == "pixi" else env_prefix
    if target_dir.exists() or os.path.lexists(target_dir):
        shutil.rmtree(target_dir)

    if manager == "uv":
        bin_dir = Path(".sandbox/bin")
        if bin_dir.is_dir():
            for entry in bin_dir.iterdir():
                if entry.is_symlink() and (
                    not entry.exists()
                    or not os.path.realpath(entry).startswith(
                        (real_prefix, *SYSTEM_PREFIXES)
                    )
                ):
                    entry.unlink()
        if reason == "workdir_moved":
            shutil.rmtree(Path(".sandbox/uv-python"), ignore_errors=True)
        cmd = ["uv", "sync", "--locked"]
    elif manager == "pixi":
        cmd = ["pixi", "install", "--locked"]
    else:
        cmd = [
            "conda",
            "env",
            "create",
            "--yes",
            "--prefix",
            "./.conda",
            "--format",
            "environment-yaml",
            "--file",
            str(lock_path),
        ]

    print(f"claude-env restore: running {' '.join(cmd)}")
    res = subprocess.run(cmd, env=sub_env)
    # Fallback if .venv was pre-deleted after a directory move/copy while .sandbox/uv-python kept old paths.
    py_bin = Path(".venv/bin/python")
    if (
        manager == "uv"
        and Path(".sandbox/uv-python").is_dir()
        and (
            res.returncode != 0
            or not py_bin.exists()
            or not os.path.realpath(py_bin).startswith((real_prefix, *SYSTEM_PREFIXES))
        )
    ):
        print("claude-env restore: rebuilding relocated .sandbox/uv-python")
        shutil.rmtree(Path(".venv"), ignore_errors=True)
        shutil.rmtree(Path(".sandbox/uv-python"))
        res = subprocess.run(cmd, env=sub_env)

    after_sha = sha256_file(lock_path)
    if after_sha != before_sha:
        print(
            f"claude-env restore: ABORT — {lock_path.name} hash changed during restore!",
            file=sys.stderr,
        )
        return 10
    if res.returncode != 0:
        print(
            f"claude-env restore: rebuild command failed with exit {res.returncode}",
            file=sys.stderr,
        )
        return res.returncode

    post_rc, post_reason = run_check(job_mode=False, write_stamp_flag=True, quiet=False)
    if post_rc != 0:
        print(
            f"claude-env restore: post-restore verification failed ({post_reason}, exit {post_rc})",
            file=sys.stderr,
        )
        return post_rc
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        prog="claude-env",
        description="Verify or deterministically rebuild project uv/pixi/conda environments from lockfiles.",
    )
    sub = parser.add_subparsers(dest="subcmd", required=True)

    p_check = sub.add_parser(
        "check", help="Read-only environment health and lock/path check"
    )
    p_check.add_argument(
        "--job", action="store_true", help="Fast O(1) check for Slurm batch jobs"
    )
    p_check.add_argument(
        "--stamp",
        action="store_true",
        help="Write .sandbox/envstamp/<manager>.json if check passes",
    )

    p_restore = sub.add_parser(
        "restore",
        help="Rebuild environment from lockfile without touching .sandbox/cache",
    )
    p_restore.add_argument(
        "--yes",
        action="store_true",
        help="Confirm rebuilding when lockfile changed or stamp is missing",
    )

    args = parser.parse_args()
    if args.subcmd == "check":
        if args.job and args.stamp:
            print(
                "claude-env check: --job and --stamp cannot be combined",
                file=sys.stderr,
            )
            return 2
        rc, _ = run_check(job_mode=args.job, write_stamp_flag=args.stamp, quiet=False)
        return rc
    return run_restore(assume_yes=args.yes)


if __name__ == "__main__":
    sys.exit(main())
