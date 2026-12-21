# Building the Claude Code CLI image

Back to [README](../README.md).

## Files overview

| File | Description |
| ---- | ----------- |
| [`claude_code_cli.Dockerfile`](../claude_code_cli.Dockerfile) | Dockerfile installing the native Claude Code CLI, uv, pixi, Miniforge, `claude-env`, and supporting tools. |
| [`claude_code_cli_entrypoint.sh`](../claude_code_cli_entrypoint.sh) | Image entrypoint: redirects package-manager state and caches to `<workdir>/.sandbox`. |
| [`claude_code_env.py`](../claude_code_env.py) | Container helper (`/usr/local/bin/claude-env`) for read-only environment verification (`check`) and lockfile-only rebuilds (`restore`). |
| [`build_image_claude_code_cli.sh`](../build_image_claude_code_cli.sh) | Builds a version-tagged Claude Code CLI image and exports a `.tar` archive with build logs. |
| [`launch_claude_code_cli_image.sh`](../launch_claude_code_cli_image.sh) | Launches Claude Code with explicit mounts, persistent login, container restrictions, and optional Slurm spool. |
| [`CLAUDE.md`](../CLAUDE.md) | Technical container instructions (software installs and Slurm spool usage) auto-appended via `--append-system-prompt`. |
| [`slurm_spool_watcher.sh`](../slurm_spool_watcher.sh) | Host-side watcher that validates spool requests, submits Slurm jobs, tracks status, and handles cancellation. |
| [`slurm_job_runner.sh`](../slurm_job_runner.sh) | Host-side batch job wrapper executed by Slurm to run each job inside the sandboxed container. |
| [`slurm_queues.json`](../slurm_queues.json) | Default CeMM cluster queue, GPU GRES catalog, and spool limits configuration (schema: [`slurm_queues.schema.json`](../slurm_queues.schema.json)). |
| [`tests/test_claude_env.sh`](../tests/test_claude_env.sh) | Break-and-restore regression suite for `claude-env` across `uv`, `pixi`, and `conda`. |
| [`VERSION`](../VERSION) | Current version. |
| [`CHANGELOG.md`](../CHANGELOG.md) | Release history. |
| [`.dockerignore`](../.dockerignore) | Limits the build context to the Dockerfile, entrypoint, and `claude_code_env.py` (keeps saved `*.tar` images out of the build). |

## Build a Claude Code CLI image

Run the build script in an interactive job (or submit it with `sbatch`) from `claude-code/` (the directory containing the Dockerfile, entrypoint script, and `.dockerignore`):

```bash
bash build_image_claude_code_cli.sh
```

The script uses a digest-pinned version of Ubuntu 24.04 LTS as the base image and installs Claude Code (version specified
in `build_image_claude_code_cli.sh` -> `CLAUDE_VERSION`). The versions of Miniforge (`MINIFORGE_VERSION`), pixi (`PIXI_VERSION`,
without the `v` prefix), and uv (`UV_VERSION`) are pinned in the same way. You can change the base image and/or any of the versions
in the variables at the top of [`build_image_claude_code_cli.sh`](../build_image_claude_code_cli.sh). The rest of the
requirements live in [`claude_code_cli.Dockerfile`](../claude_code_cli.Dockerfile). Updates (for example, updating Claude
Code) happen by rebuilding the image with updated versions, never inside a running container.

The build produces:

- Local tags `claude-code:<claude_version>-<timestamp>`, `claude-code:<VERSION>`, and `localhost/claude-code:stable` (with OCI label `org.opencontainers.image.version=<VERSION>`)
- Archive `claude_code_cli-<claude_version>-<timestamp>.tar`
- Build log `claude_code_cli-<claude_version>-<timestamp>.log`

## Installed tools

| Tool | Notes |
| ---- | ----- |
| Claude Code | Native binary, pinned, auto-update disabled. |
| uv | Copied from the official image. |
| pixi | Pinned release binary. |
| Miniforge | `conda` and `mamba` (conda-forge), installed read-only in `/opt/miniforge3`. Only `conda` and `mamba` are on `PATH`, not the base Python. |
| `claude-env` | Environment integrity check (`check [--job] [--stamp]`) and deterministic lockfile restore (`restore [--yes]`) using `/opt/miniforge3/bin/python3` stdlib. |
| git, ripgrep | Tools Claude Code expects. |
| gh | Lets Claude Code work with GitHub issues, PRs, and CI runs directly. |

The image deliberately has **no** system Python, pip, curl, wget, compilers, `make`, or `sudo`. Everything beyond the
table is installed by Claude Code in user space with uv, pixi, or conda (see [Environments and `CLAUDE.md`](./environments.md#installing-software)).

## Versioning

This directory follows [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html) and records notable changes in
[`CHANGELOG.md`](../CHANGELOG.md) using [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/).

- [`VERSION`](../VERSION) is the single source of truth for the current version (read by `build_image_claude_code_cli.sh`
  and `launch_claude_code_cli_image.sh -V`).
- Bump `PATCH` for bug fixes or documentation/image pin updates that keep behavior compatible, `MINOR` for backwards-compatible
  features, and `MAJOR` for breaking changes to CLI flags, mount layout, or `slurm_queues.json` schema.
- When releasing, move entries from `[Unreleased]` to `[X.Y.Z] - YYYY-MM-DD` in [`CHANGELOG.md`](../CHANGELOG.md),
  update [`VERSION`](../VERSION), and tag `vX.Y.Z`.
