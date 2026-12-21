# Containerized Claude Code CLI

Scripts to build and run Claude Code CLI in a rootless Podman container on the CeMM cluster. You explicitly choose
which directories Claude Code sees and with what permissions (`rw` or `ro`), "physically" enforcing access boundaries
on the container side instead of Claude Code itself.

The image ships **uv**, **pixi**, and **Miniforge** (`conda`/`mamba`), so Claude Code can install tools in user space
inside your project directory without root, and can optionally submit Slurm batch jobs via a host-side spool watcher.

## How to run

Run an **interactive** Slurm job on the cluster:

```bash
srun --partition=interactiveq --qos=interactiveq --cpus-per-task=1 --mem=20G --time 6:00:00 --job-name claude_code --pty bash
```

Launch Claude Code from a saved `.tar` image archive (or a local Podman tag like `localhost/claude-code:2.1.341-20261221_1132`):

```bash
CLAUDE_IMAGE=/research/lab_ccri_bicu/public/images/docker_images/claude_code_cli-2.1.341-20261221_1132.tar ./launch_claude_code_cli_image.sh \
    -d ./project_workdir -w ./writable_dir -r ./readonly_dir
```

To also let Claude submit Slurm jobs (requires `CLAUDE_IMAGE` as a `.tar` and the spool directory):

```bash
mkdir -p /path/to/slurm_spool
CLAUDE_IMAGE=/research/lab_ccri_bicu/public/images/docker_images/claude_code_cli-2.1.341-20261221_1132.tar \
  ./launch_claude_code_cli_image.sh \
    -d ./project_workdir \
    -s /path/to/slurm_spool \
    -q ./slurm_queues.json
```

By default, `-d`, `-w`, and `-r` paths are mounted at their **resolved host paths** inside the container so paths match
across Claude, Slurm spool jobs, and the cluster host (pass `-M` to mask host paths under `/mnt/rw/<name>` and
`/mnt/ro/<name>` instead; `-w` and `-r` are repeatable). Everything after `--` is passed straight to `claude` (for
example `-- --rc` to enable [Remote Control](./docs/access.md#connecting-from-claude-desktop-or-browser-remote-control)).

Need to build or update the image first? Run `bash build_image_claude_code_cli.sh` (see [docs/building.md](./docs/building.md)).

## Available settings

### Options

| Option | Description |
| ------ | ----------- |
| `-d PATH` | Project working directory, mounted read-write; Claude starts here (required, once). |
| `-w PATH` | Mount `PATH` read-write (repeatable). |
| `-r PATH` | Mount `PATH` read-only (repeatable). |
| `-s PATH` | Slurm spool directory on a storage visible to all compute nodes (requires `-q` and a `.tar` `CLAUDE_IMAGE`). |
| `-q FILE` | Slurm queue definitions JSON (required with `-s`; see [docs/slurm.md](./docs/slurm.md)). |
| `-m` | Manual Slurm mode: do not start the sidecar; submit queued Slurm scripts yourself. |
| `-M` | Mask host paths: mount paths at `/mnt/ro/<name>` and `/mnt/rw/<name>` instead of their resolved host paths. |
| `-V` | Print tooling version (from [`VERSION`](./VERSION)) and exit. |
| `-- ARGS...` | Forward extra arguments directly to `claude` (e.g. `-- --rc` for Remote Control or `-- --append-system-prompt "..."`). |

The launcher automatically passes the repo's [`CLAUDE.md`](./CLAUDE.md) to `claude` via `--append-system-prompt`. Because it is passed as a single command-line argument, Linux limits it (and any manual `--append-system-prompt` string) to 128 KiB (`MAX_ARG_STRLEN`); your project `<workdir>/CLAUDE.md` and personal `~/.claude-code-container/.claude/CLAUDE.md` are read from disk by Claude Code and are not subject to this limit.

### Environment variables

These are optional host-side settings passed right before the launch command. Most defaults work
out of the box on CeMM — typically you only need to set `CLAUDE_IMAGE` (and `GH_TOKEN` for private GitHub repos).

| Variable | Default | What it does & when to change it |
| -------- | ------- | -------------------------------- |
| `CLAUDE_IMAGE` | `localhost/claude-code:stable` | Image `.tar` archive or local Podman tag to run. **Set on CeMM** to a `.tar` archive (`-s` Slurm submission requires a `.tar`), or to test a specific version. |
| `CLAUDE_STATE_DIR` | `~/.claude-code-container` | Host directory mounted at `/home/claude` for Claude login, settings, and history. **Change only** if `~` is not shared/persistent across nodes, or if running concurrent sessions that conflict on history/settings. |
| `GH_TOKEN` | unset | GitHub PAT forwarded for `gh` and HTTPS `git`. **Set only** when Claude needs access to private GitHub repos (pass via `GH_TOKEN="$(gh auth token)"` or a `0600` file; see [docs/access.md](./docs/access.md#github-token-for-private-repositories-gh_token)). |
| `CONTAINER_RUNTIME` | `podman` | Container runtime binary used by the launcher and batch runner. **Leave as default on CeMM**; change only if running elsewhere with a different runtime binary/path. |

> [!NOTE]
> Container `/tmp` is bind-mounted on the job's node-local disk (`${TMPDIR:-/tmp}/claude-<SLURM_JOB_ID>`).

## Main things to consider

- **Avoid overlapping mounts:** An ancestor/descendant pair bypasses read-only restrictions (e.g., `-d project -r project/secrets` still exposes `secrets` read-write via the parent mount).
- **Host paths vs. `-M`:** Default host-path mounts keep paths identical between the container and cluster (and avoid basename collisions), while still isolating the filesystem to only your mounted paths; reserved container system paths (`/etc`, `/opt`, `/usr`, `/home/claude`, `/mnt/spool`, etc.) are rejected. Use `-M` if you prefer hiding host parent directory names under `/mnt/ro/<name>` and `/mnt/rw/<name>`.
- **Sandbox restrictions:** The container runs rootless with `--read-only` rootfs, `--cap-drop ALL`, `no-new-privileges`, and no `sudo`, `apt`, or system compilers. Software is installed per project with `uv`, `pixi`, or `conda`.
- **Project `.gitignore`, quotas, and directory path:** Add `.sandbox/`, `.pixi/`, `.venv/`, `.conda/`, and `.cache/` to `.gitignore`, and watch file/inode quotas on shared storage like `/nobackup` (prune caches safely with `uv cache prune`, `pixi clean cache --yes`, or `conda clean --all --yes`; see [docs/environments.md](./docs/environments.md#cache-housekeeping-and-quotas)). Because `conda`/`pixi`/`uv` embed the container path of `-d`, moving/renaming `-d` or toggling `-M` invalidates existing environment prefixes — Claude will rebuild them from lockfiles per [`CLAUDE.md`](./CLAUDE.md). Do not share `.pixi/`, `.venv/`, or `.conda/` from the host environment because host/container `glibc` ABIs differ and Claude will delete-and-recreate foreign environments instead of patching them in place.
- **Reproducing environments elsewhere:** Environment definitions are saved in `pixi.toml`/`pixi.lock` (`pixi`), `pyproject.toml`/`uv.lock` (`uv`), and `environment.lock.yml` / `environment.yml` / `environment.yaml` (`conda`) so you can recreate them outside the container (see [docs/environments.md](./docs/environments.md#installing-software)).
- **Login persistence & credentials:** Login/history live in `CLAUDE_STATE_DIR` (`~/.claude-code-container`, mode `700`), which must be on shared persistent storage across nodes. Anything inside the container can read it — never share it between users, and use separate `CLAUDE_STATE_DIR` paths if concurrent jobs corrupt history/settings.
- **Instructions (`CLAUDE.md`):** [`CLAUDE.md`](./CLAUDE.md) (`uv`/`pixi`/`conda` and Slurm spool rules) is auto-appended via `--append-system-prompt`. Put project rules in `<workdir>/CLAUDE.md` and personal rules in `~/.claude-code-container/.claude/CLAUDE.md` (host `~/.claude/CLAUDE.md` is not visible).
- **Slurm jobs & custom `.tar` images:** Submitted jobs run in the same sandbox without Claude credentials or write access to `in/`. To run a job in a different local `.tar` Docker image archive, mount it with `-r` and tell Claude the mounted path (e.g., `/path/to/images/seurat.tar`, or `/mnt/ro/images/seurat.tar` with `-M`). Custom images run with `--entrypoint ""`, so if an image relies on its entrypoint to activate an environment (such as `micromamba`/`conda`), document the required invocation/`PATH` in `<workdir>/CLAUDE.md` (see [docs/slurm.md](./docs/slurm.md#running-a-job-in-a-different-tar-image)).
- **Remote Control (`/rc` / `-- --rc`):** Uses outbound HTTPS only (sandbox stays enforced), requires a Claude Pro/Max/Team/Enterprise login (not API keys or ZDR/HIPAA), and stays online only while the interactive job runs.

## Troubleshooting

| Symptom | Cause / fix |
| ------- | ----------- |
| Login is requested every time | `~/.claude-code-container` is not persistent/shared across nodes; set `CLAUDE_STATE_DIR` to a shared path. |
| `conda activate` fails | By design; use `conda run -p ./.conda ...`. |
| `bad interpreter` or moved-env error | `-d` directory was moved/renamed or `-M` was toggled; ask Claude to rebuild from the lockfile (or delete `.pixi/`, `.venv/`, `.conda/`). |
| CUDA solve fails or installs CPU build | Interactive node has no GPU; set `[system-requirements]` `cuda = "12"` (`pixi`) and `CONDA_OVERRIDE_CUDA=12` (`pixi`/`conda`; see [docs/environments.md](./docs/environments.md#gpu--cuda-packages)). |
| Source builds fail (no compiler) | No system compiler in the image; add one via pixi (`pixi add gxx`) and build inside it. |
| Solves or builds hit OOM or are slow | Memory is capped by your Slurm job (`srun --mem` interactively, `#SBATCH --mem` for batch jobs); request more memory there. |

## How it works

The dashed box and arrows are **optional** (enabled only with `-s`); without `-s`, Claude runs solely inside the interactive container.

```mermaid
flowchart TD
    B["build_image_claude_code_cli.sh (once per Claude Code version)"] --> TAR["claude_code_cli.tar"]
    TAR --> L
    SH["/research/lab_ccri_bicu/public/images/docker_images/claude_code_cli-xxx.tar"] --> L

    subgraph interactive["Interactive Slurm job"]
        L["launch_claude_code_cli_image.sh"] --> C["Container sandbox: claude"]
    end

    subgraph slurm["Optional: Slurm batch submission (only with -s)"]
        W["Host sidecar: slurm_spool_watcher.sh (on interactive node)"]
        subgraph batch["Slurm compute node"]
            R["slurm_job_runner.sh"] --> JB["Podman container (same mounts & restrictions)"]
        end
        OUT["spool/out/ (read-only to Claude)"]
        W -. "validates + sbatch" .-> R
        JB -. "logs + done" .-> OUT
        W -. "status + done" .-> OUT
    end

    L -. "starts (-s)" .-> W
    C -. "writes spool/in" .-> W
    OUT -. "reads" .-> C

    style slurm stroke-dasharray: 5 5
```

1. **Image:** Use the current version of shared `.tar` at `/research/lab_ccri_bicu/public/images/docker_images/claude_code_cli-xxx.tar`,
   or build your own once per version with [`build_image_claude_code_cli.sh`](./build_image_claude_code_cli.sh) from
   [`claude_code_cli.Dockerfile`](./claude_code_cli.Dockerfile).
2. **Launch:** [`launch_claude_code_cli_image.sh`](./launch_claude_code_cli_image.sh) loads the `.tar`, starts the spool
   watcher in the background (with `-s`), and runs Claude in the container. Inside,
   [`claude_code_cli_entrypoint.sh`](./claude_code_cli_entrypoint.sh) runs first and redirects package caches into
   `<workdir>/.sandbox`. The watcher stops when the container exits.
3. **Jobs (with `-s`):** Claude writes a job script into the spool's `in/`. The watcher validates and submits it with
   `sbatch`, and [`slurm_job_runner.sh`](./slurm_job_runner.sh) runs it on a compute node in the same sandbox. Logs,
   status, and completion markers appear in the spool's read-only `out/`. See [docs/slurm.md](./docs/slurm.md).

## Detailed documentation

| Document | Contents |
| -------- | -------- |
| [`docs/building.md`](./docs/building.md) | Files overview, building/updating the image, versioning, pinned versions, and installed tools. |
| [`docs/environments.md`](./docs/environments.md) | `.sandbox/` state layout, installing software (`uv`/`pixi`/`conda`), tracked lockfiles, and `CLAUDE.md` precedence. |
| [`docs/slurm.md`](./docs/slurm.md) | Slurm spool architecture, custom `.tar` images & entrypoints, cancellation, GPU jobs, manual mode (`-m`), and `slurm_queues.json` reference. |
| [`docs/access.md`](./docs/access.md) | Remote Control (Claude Desktop / browser / VS Code) and GitHub PAT (`GH_TOKEN`) setup for private repositories. |
| [`CHANGELOG.md`](./CHANGELOG.md) | Release history. |
