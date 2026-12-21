# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-21

### Added

- Optional Slurm batch job submission from inside the container via a host-side spool watcher (`-s`, `-q`, `-m`), including `slurm_spool_watcher.sh`, `slurm_job_runner.sh`, `slurm_queues.json`, `slurm_queues.schema.json`.
- Running Slurm jobs in custom mounted local `.tar` images via `#SBATCH --image=/path/to/file.tar` (resolved safely against `session.conf` mounts and executed with `--entrypoint ""`).
- GPU Slurm job support (`--gres=gpu...`) with `/dev/nvidia*` device passthrough, configurable `gpu_podman_args` driver mounts, `gpu_gres` profile catalog, and `sinfo`-based `out/available_gpus.txt`.
- Spool-scoped job cancellation via `in/<name>.cancel`, enriched `out/status.txt` (`Partition`, `NodeList`, `ReqTRES`, `.batch` `MaxRSS`, and `squeue` pending reasons/start times), and `in/` size guard (`max_in_gb`).
- Automatic appending of technical container instructions (`CLAUDE.md`) via `--append-system-prompt` in `launch_claude_code_cli_image.sh`.
- Documentation for Remote Control (`/remote-control` / `--rc`) and split technical reference docs under `docs/` (`building.md`, `environments.md`, `slurm.md`, `access.md`).
- Semantic Versioning via `VERSION`, `-V`/`--version` in `launch_claude_code_cli_image.sh`, `claude-code:<VERSION>` image tag and `org.opencontainers.image.version` OCI label in `build_image_claude_code_cli.sh`, and this `CHANGELOG.md`.
- `-M` option in `launch_claude_code_cli_image.sh` to mask host paths under `/mnt/ro/<name>` and `/mnt/rw/<name>`.
- Slurm array job support (`#SBATCH --array=<spec>`) with task count cap (`max_array_tasks`, default 100), automatic concurrency throttling to `max_active`, `SLURM_ARRAY_*` environment forwarding, per-task logs (`<name>-<jobid>_<taskid>.out`), and aggregate `out/done/<name>` completion reporting from `sacct`.
- Optional per-job Slurm account selection via `#SBATCH --account=<group>` (omitted by default).
- Built-in `/usr/local/bin/claude-env` (`claude_code_env.py`, plus `tests/test_claude_env.sh`) for read-only environment verification (`check [--job] [--stamp]`: `lock --check`, `uv sync --locked --check`, `environment.lock.yml` version parity, `conda-meta` and non-conda `.dist-info/RECORD` file checks, `<env>/bin/*` shebang/prefix checks, and `.sandbox/envstamp/` lockfile/history SHA-256 stamps) and deterministic lockfile-only rebuilds (`restore [--yes]`).
- `zsh` compatibility in `build_image_claude_code_cli.sh`, `launch_claude_code_cli_image.sh`, and `slurm_job_runner.sh` (sourcing `/etc/profile` when `module` is unavailable without login-shell `exec zsh` conflicts) and `zsh`-compatible PAT prompts in `docs/access.md`.

### Changed

- Mounted `-d`, `-w`, and `-r` paths at their resolved host paths by default (with reserved container system path guards) so paths match across the container, Slurm spool jobs, and the cluster host; pass `-M` for the `/mnt/{ro,rw}/<name>` layout.
- Moved missing/broken environment restoration from the `-R` startup flag into `claude-env` + explicit fallback rules in `CLAUDE.md` so Claude verifies environment integrity and lockfile drift before reusing environments, runs tools with locked/non-syncing flags (`pixi run --locked` / `uv run --locked` interactively; `pixi run --as-is` / `uv run --no-sync` in Slurm batch jobs), and rebuilds corrupted, relocated, or foreign-arch prefixes (`./.pixi`, `./.venv`, `./.conda`) without modifying lockfiles.
- Documented sanctioned PyPI-only package routes (`pixi add --pypi`, `uv add`, conda `pip:` + lock re-export), CPU-node CUDA/GPU package configuration (`[system-requirements]` `cuda = "12"` and `CONDA_OVERRIDE_CUDA=12`), and `.sandbox/cache/` quota housekeeping (`uv cache prune`, `pixi clean cache --yes`, `conda clean --all --yes`) in `CLAUDE.md`, `docs/environments.md`, and `README.md`.
- Lowered default spool `in/` size guard (`max_in_gb`) from 50 GB to 1 GB.
- Switched digest-pinned base image to Ubuntu 24.04 LTS to match Anthropic's cloud VM environment, and updated default `CLAUDE_VERSION` in `build_image_claude_code_cli.sh` from `2.1.311` to `2.1.341`.
- Made `README.md` leaner (quick start, settings, key considerations, troubleshooting) and moved detailed reference material into `docs/`.
- Updated `CLAUDE.md` job-waiting instructions to prefer background polling and treat `out/done/<name>` as authoritative over `out/status.txt`.

### Removed

- Removed `-R` (`CLAUDE_RESTORE`) from `launch_claude_code_cli_image.sh`, `claude_code_cli_entrypoint.sh`, and documentation so lockfile installs/rebuilds run under Claude's normal tool control rather than silently before startup.
- Removed `CLAUDE_MEMORY`, `CLAUDE_PIDS`, and Podman `--memory`/`--pids-limit` flags from `launch_claude_code_cli_image.sh`, `slurm_spool_watcher.sh`, `slurm_job_runner.sh`, and documentation (rootless Podman with `cgroupfs` ignores both flags; memory is enforced by Slurm's `srun --mem` / `#SBATCH --mem`).

### Fixed

- Fixed `build_image_claude_code_cli.sh` when submitted directly with `sbatch` (falls back to `SLURM_SUBMIT_DIR`/`PWD` when Slurm executes its node-local spool copy `slurm_script`).
- Replaced `grep -v '^prefix:'` in the `conda env export` lockfile command (`CLAUDE.md`, `docs/environments.md`) with a multiline-safe `awk` filter stripping both `name:` and `prefix:` (verified at image build time) so long paths wrapped across lines do not produce invalid YAML; aligned `CLAUDE.md` cache guidance with the entrypoint's `./.sandbox/cache/` layout.
- Fixed Slurm spool watcher edge cases: empty `sacct` job IDs, empty `gpu_podman_args`, `scancel` failure retry, and rejecting `-q` paths inside container-writable `spool/in/`.
- Removed stale `CLAUDE_TMP_SIZE` references from documentation (`/tmp` is bind-mounted on per-job node-local disk).

### Security

- Hardened Slurm spool staging against symlink, FIFO, hardlink, and TOCTOU races (`O_NOFOLLOW`/`O_NONBLOCK` staging to host-owned files), mounted `out/` and `queues.json` read-only, submitted with `sbatch --export=NONE`, excluded writable `in/` from batch jobs, and gave batch jobs a clean temporary `/home/claude` without Claude credentials.
- Hardened `launch_claude_code_cli_image.sh` `-s` launch guards to reject mounts overlapping `CLAUDE_STATE_DIR` or `SCRIPT_DIR` and fail fast (`flock -n`) when another active watcher already owns the spool.

## [0.1.0] - 2026-11-20

### Added

- Initial rootless Podman container and scripts (`claude_code_cli.Dockerfile`, `claude_code_cli_entrypoint.sh`, `build_image_claude_code_cli.sh`, `launch_claude_code_cli_image.sh`, `CLAUDE.md`, `README.md`, `.dockerignore`) for running Claude Code CLI on the CeMM HPC cluster.
- Explicit directory mount isolation (`-d`, `-w`, `-r`) with `--read-only` root filesystem, `--cap-drop ALL`, `no-new-privileges`, and CeMM IT networking (`--network slirp4netns`, `block-internal-networking=true`).
- Bundled `uv`, `pixi`, and Miniforge (`conda`/`mamba`) for user-space per-project tool installs under `<workdir>/.sandbox/`, plus lockfile environment restoration (`-R`).
- Persistent login storage via `CLAUDE_STATE_DIR` (`~/.claude-code-container`), per-job node-local `/tmp` bind mount, `SLURM_JOBID` handling, and optional `GH_TOKEN` forwarding for private GitHub repositories.

<!-- Add comparison links below once git tags are published (update base URL when split into its own repo):
[unreleased]: https://github.com/BiCU-CCRI/local-llamas/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/BiCU-CCRI/local-llamas/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/BiCU-CCRI/local-llamas/releases/tag/v0.1.0
-->
