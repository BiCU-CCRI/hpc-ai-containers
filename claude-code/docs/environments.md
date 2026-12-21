# Environments, tool state, and `CLAUDE.md`

Back to [README](../README.md).

## `.gitignore`

Add these to each project's `.gitignore`:

```gitignore
.sandbox/
.pixi/
.venv/
.conda/
.cache/
```

## Where tool state lives

The root filesystem is read-only, so the entrypoint redirects everything the package managers write into the project
working directory (`-d`):

| Location (inside `-d` directory) | Content |
| -------------------------------- | ------- |
| `.venv/`, `.pixi/`, `.conda/` | Project environments created by uv, pixi, and conda. |
| `.sandbox/cache/` | pixi, uv, conda package caches and `XDG_CACHE_HOME` (pip, Hugging Face, torch). |
| `.sandbox/uv-python/`, `.sandbox/uv-tools/` | uv-managed Pythons and tools. |
| `.sandbox/pixi-home/` | `pixi global` environments and manifest. |
| `.sandbox/conda/envs/` | Named conda environments (`-n`); not used by default. |
| `.sandbox/bin/` | Executables from `uv tool` and uv-managed Pythons (on `PATH`). |
| `.sandbox/envstamp/` | Lockfile SHA-256 and resolved working-directory stamps written by `claude-env`. |

Caches are per project (nothing is shared between projects), and cache and environments live on the same filesystem, so
hardlinks work and packages are not stored twice. Installs survive container restarts.

> [!IMPORTANT]
> The container path of `-d` (the resolved host path by default, or `/mnt/rw/<name>` with `-M`) is embedded in `conda`,
> `pixi`, and `uv` environments. If you move/rename the work directory or switch between default host paths and `-M`,
> Claude rebuilds the affected environment from its lockfile per [`CLAUDE.md`](../CLAUDE.md) (or you can delete
> `.pixi/`, `.venv/`, and `.conda/` beforehand). Do not share `.pixi/`, `.venv/`, or `.conda/` with environments created
> on the host (different `glibc`/ABI even when paths match), and avoid `-march=native` source builds if jobs run across
> mixed CPU generations.

### Cache housekeeping and quotas

Per-project caches in `.sandbox/cache/` keep rebuilds fast (and hardlink into `.pixi/`, `.venv/`, and `.conda/` without
doubling disk blocks), yet unpacked packages and metadata still consume file/inode quotas on shared cluster filesystems
(such as `/nobackup`) and retain old package versions after upgrades.

Pruning caches is safe once no install or job is running—hardlinked files inside live environments stay intact:

```bash
uv cache prune
pixi clean cache --yes
conda clean --all --yes
```

You can also remove unused model/pip downloads under `.sandbox/cache/xdg/` when needed.

## Installing software

Claude Code is not root and cannot use `apt`, `sudo`, or `npm -g`. It installs tools with:

- `pixi add <pkg>` (and `pixi add --pypi <pkg>` for PyPI-only packages once `python` is in `pixi.toml`): CLI tools,
  compilers, R, Node, and mixed conda/Python projects, executed interactively with `pixi run --locked ...` and in Slurm
  batch jobs with `pixi run --as-is ...`.
- `uv add <pkg>`: pure-Python projects (including PyPI-only packages), executed interactively with `uv run --locked ...`
  and in Slurm batch jobs with `uv run --no-sync ...` (synced explicitly via `uv sync --locked`).
- `conda run -p ./.conda ...`: fallback only when a project already uses `environment.yml` or `pixi` cannot solve a
  legacy channel (`conda activate` does not work; `mamba` is also available). Put PyPI-only packages under `pip:` in
  `environment.yml` (or run `./.conda/bin/pip install --no-input <pkg>`).

Commands that update `pyproject.toml`/`uv.lock` or `pixi.toml`/`pixi.lock` pin exact package hashes and fail loudly on
manifest drift when run with `--locked`. `uv pip install` and `pixi global install` leave no record in the project's
tracked files. For conda, Claude keeps a pinned export as a substitute lock file:

```bash
conda env export --prefix ./.conda --no-builds \
  | awk '/^(name|prefix):/{skip=1; next} skip && /^[[:space:]]/{next} {skip=0; print}' \
  > environment.lock.yml
```

This pins versions (not build strings or hashes, so rebuilds can drift if channels change; prefer `pixi` where possible)
and must be re-run after every `conda create/install/update/remove` or `./.conda/bin/pip install`. Use one environment
per project.

If you need to recreate an environment outside the container (for example on the host or another machine — never reuse
`.pixi/`, `.venv/`, or `.conda/` directly across OSes), use those saved project files: `pixi.toml` + `pixi.lock`
(pixi), `pyproject.toml` + `uv.lock` (uv), or `environment.lock.yml` / `environment.yml` / `environment.yaml` (conda).

### GPU / CUDA packages

Interactive Claude sessions typically run on CPU-only `interactiveq` nodes (no `/dev/nvidia*` or CUDA driver), while
batch jobs forbid installing software. When building CUDA environments interactively for `--gres=gpu...` Slurm jobs:

- **Pixi:** declare `[system-requirements]` `cuda = "12"` in `pixi.toml` so the lockfile resolves CUDA builds, **and**
  set `CONDA_OVERRIDE_CUDA=12` on interactive commands on GPU-less nodes (`CONDA_OVERRIDE_CUDA=12 pixi add ...`,
  `CONDA_OVERRIDE_CUDA=12 pixi install --locked`) so virtual-package checks pass without a local driver.
- **Conda:** prefix `conda create/install/update` on GPU-less nodes with `CONDA_OVERRIDE_CUDA=12` so `__cuda` does not
  fail or fall back to CPU builds.
- **uv:** Linux PyPI wheels (such as `torch`) bundle CUDA 12 libraries automatically even on CPU nodes; record any
  custom wheel index in `pyproject.toml` (`[tool.uv.index]` / `[tool.uv.sources]`).

### Verifying and restoring environments (`claude-env`)

Package-manager `"Checked N packages"` or `"up-to-date"` messages do not detect partially deleted unpacked files, missing
`conda-meta`, or relocated `<env>/bin/*` shebangs. The image ships `/usr/local/bin/claude-env`
([`claude_code_env.py`](../claude_code_env.py)):

- `claude-env check`: read-only check verifying manifest-vs-lock parity (`uv lock --check` / `pixi lock --check`),
  `<env>/bin/*` shebang and symlink prefix paths, `.sandbox/envstamp/<manager>.json` (lockfile SHA-256, `pwd -P`, and
  `.conda/conda-meta/history` SHA-256), `uv sync --locked --check` and `environment.lock.yml` package version parity,
  every unpacked file in `conda-meta/*.json` and non-conda `.dist-info/RECORD`, and runner execution. Exits `0`
  (healthy), `10` (manifest/lock drift), `11` (missing env, lockfile changed, unstamped, or workdir moved), `12`
  (corrupted/unsynced files or runner failure), or `2` (no/conflicting manager).
- `claude-env check --stamp`: runs the full check and writes `.sandbox/envstamp/<manager>.json` on pass (used after
  controlled `uv add` / `pixi add` / `conda` updates).
- `claude-env check --job`: fast `O(1)` check for Slurm batch jobs (prefix + stamp only; avoids parallel `stat()` storms
  across array tasks).
- `claude-env restore [--yes]`: rebuilds a missing, corrupted, or relocated environment by deleting only that environment
  directory and reinstalling from the lockfile (keeping `.sandbox/cache/` and verifying the lockfile SHA-256 does not
  change). Requires `--yes` when an existing valid-path environment lags a changed lockfile, and refuses on exit `10`.

## Instructions for Claude Code (`CLAUDE.md`)

The technical container instructions in [`CLAUDE.md`](../CLAUDE.md) (software installs with uv/pixi/conda and Slurm job
submission via the spool) are **automatically appended** by `launch_claude_code_cli_image.sh` via
`--append-system-prompt`. You do **not** need to copy them into your project or bake them into the image.

Project- and user-specific `CLAUDE.md` files continue to load normally alongside those technical instructions:

| Location | Scope |
| -------- | ----- |
| [`claude-code/CLAUDE.md`](../CLAUDE.md) (auto-appended) | Technical container runtime rules (environment setup and Slurm submission) via `--append-system-prompt`. |
| `<workdir>/CLAUDE.md` or `<workdir>/.claude/CLAUDE.md` | The project: the directory you pass with `-d`. |
| `~/.claude-code-container/.claude/CLAUDE.md` (host path) | Personal instructions across all projects, shared via the state directory (`/home/claude/.claude/CLAUDE.md`). |

Notes:

- Only the `-d` directory counts for project `CLAUDE.md` files. `CLAUDE.md` files in directories passed with `-r`/`-w`
  are **not** loaded by default, and `CLAUDE.md` files in parent directories on the host are not visible in the container.
- Your host `~/.claude/CLAUDE.md` is **not** used; the container only knows the state directory.
- More specific files take precedence: project instructions override user instructions.
- To load `CLAUDE.md` files from `-r`/`-w` directories as well, add `--env CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1`
  to `env_args` in [`launch_claude_code_cli_image.sh`](../launch_claude_code_cli_image.sh).
- Create the user-level directory first if you want personal rules across projects:
  `mkdir -p ~/.claude-code-container/.claude`.
