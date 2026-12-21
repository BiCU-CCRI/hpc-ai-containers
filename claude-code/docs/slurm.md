# Submitting Slurm jobs from the container (`-s`, `-q`, `-m`)

Back to [README](../README.md).

The container has no Slurm access (no `sbatch`, no munge, no cluster network). Instead, Claude Code writes job scripts
into a spool directory and a sidecar on the host submits them. This is optional: without `-s`/`-q` nothing changes.

With `-s`, both `CLAUDE_IMAGE` (a `.tar` archive) and the spool directory must live on a storage **visible to all the
compute nodes** (batch nodes start with empty per-job Podman storage).

```bash
mkdir -p /path/to/slurm_spool
CLAUDE_IMAGE=/path/to/claude_code_cli.tar \
  ./launch_claude_code_cli_image.sh -d ./project_workdir \
  -s /path/to/slurm_spool \
  -q ./slurm_queues.json
```

| Option | Description |
| ------ | ----------- |
| `-s PATH` | Spool directory (must exist on a storage visible to compute nodes). Must not overlap any other mounted path, the state directory, or the scripts directory. |
| `-q FILE` | Queue definitions (JSON), required with `-s`. Mounted read-only at `/mnt/spool/queues.json`. |
| `-m` | Manual mode: the launcher does not start the sidecar; you submit yourself (see [Manual mode](#manual-mode--m)). |

## How it works

- **Spool layout:** `in/` is a flat directory mounted read-write at `/mnt/spool/in` (scripts go directly in
  `in/<name>.sh`). `out/` is mounted **read-only** at `/mnt/spool/out` (`submitted/`, `rejected/`, `jobs/`, `logs/`,
  `done/`, `status.txt`, `available_gpus.txt`, `warning.txt`), and `queues.json` is mounted **read-only** at
  `/mnt/spool/queues.json`. `$CLAUDE_SPOOL=/mnt/spool`. Claude's own instructions are in the "Submitting Slurm jobs"
  section of [`CLAUDE.md`](../CLAUDE.md).
- **Validation & submission:** The launcher validates `queues.json` before starting Podman, then starts
  [`slurm_spool_watcher.sh`](../slurm_spool_watcher.sh) in the background (it stops with the container; submitted jobs
  keep running). It copies each request out of `in/` as a fresh host-owned file (blocking symlinks, FIFOs, and
  post-submission edits), picks the queue, and runs `sbatch --export=NONE`. It accepts only `--time` (required, > 0),
  `--cpus-per-task`, `--mem`, `--gres=gpu...`, `--array`, `--account`, `--image`, and `--job-name`, rejects reused
  names, and caps active jobs (`max_active`) and array tasks (`max_array_tasks`).
- **Execution environment:** Each job runs through [`slurm_job_runner.sh`](../slurm_job_runner.sh) in the **same image
  with the same project mounts, paths, and restrictions** as the interactive session — without write access to `in/` and
  with a clean temporary `/home/claude` (no Claude credentials). Slurm writes the log to `out/logs/` itself
  (`<name>-<jobid>.out`, or `<name>-<jobid>_<taskid>.out` for array jobs), and `SLURM_JOB_ID`, `SLURM_CPUS_PER_TASK`,
  `SLURM_MEM_PER_NODE`, `OMP_NUM_THREADS`/`OPENBLAS_NUM_THREADS`/`MKL_NUM_THREADS`, and `SLURM_ARRAY_*` variables are
  forwarded into the container.
- **Array jobs:** Scripts may include `#SBATCH --array=<spec>` (ranges, lists, steps, and optional `%throttle`, e.g.
  `1-20%4`). Total tasks are capped by `max_array_tasks` (default 100), and concurrent tasks are capped by `max_active`
  (auto-adding or clamping `%<max_active>`). `out/done/<name>` is written once all tasks reach a terminal state via
  `sacct` (including `tasks=<ok>/<total>` and any `failed=<id:STATE,...>` list).
- **Cancellation:** You can cancel jobs with `scancel <jobid>`, or Claude can request cancellation of its own spool jobs
  (or an entire array job) by creating `in/<name>.cancel` (the watcher resolves the job ID from read-only
  `out/jobs/<name>.jobid`, so Claude cannot cancel other Slurm jobs). The watcher notices through `sacct` and writes
  `out/done/<name>` with `state=CANCELLED` (also for jobs cancelled while pending and for time-limit kills), which is
  how Claude Code finds out. This needs Slurm accounting (`sacct`) and a running watcher; in manual mode run the watcher
  again.
- **GPU jobs:** Jobs requesting `--gres=gpu...` (run in a queue with `"gpu": true`) pass Slurm's allocated `/dev/nvidia*`
  devices and `CUDA_VISIBLE_DEVICES` into Podman plus `gpu_podman_args` from the queue file (by default CeMM's read-only
  CUDA driver mounts and `LD_LIBRARY_PATH`, keeping `--read-only` and `--userns=keep-id` intact).

## Running a job in a different `.tar` image

Mount the `.tar` Docker image archive (or a directory of `.tar` archives) read-only with `-r /path/to/images`, then tell Claude in
chat or in `<workdir>/CLAUDE.md` which container path to use (for example, `/path/to/images/seurat.tar`, or
`/mnt/ro/images/seurat.tar` if launched with `-M`).

Claude passes `#SBATCH --image=/path/to/images/seurat.tar`; the watcher maps that container path back to the host `.tar`
(rejecting anything outside mounted paths or symlink escapes) and runs `bash` in the same sandbox with
`--entrypoint ""` and writable `HOME=/home/claude`.

> [!NOTE]
> Because `--entrypoint ""` skips the image's own entrypoint (so tool-only entrypoints like `samtools` or `Rscript`
> don't break `bash`), any environment activation done only by an entrypoint (for example, `micromamba`/conda images)
> will not run automatically. Include the required invocation or `PATH`/env instructions in your project
> `<workdir>/CLAUDE.md` (and make sure the image has `bash`).

## Manual mode (`-m`)

Start the container with `-m`, then review/edit scripts in `slurm_spool/in/` and submit whenever you want from any host
that has `sbatch`:

```bash
./slurm_spool_watcher.sh -s ./slurm_spool -q ./slurm_queues.json -o   # submit what is queued now, then exit
./slurm_spool_watcher.sh -s ./slurm_spool -q ./slurm_queues.json      # keep watching (e.g. from a login node)
```

Once submitted, the script is copied to read-only `out/submitted/`, so Claude cannot alter it while it waits in Slurm.
The same command also works for automatic mode if the watcher stopped.

## Queue file (`slurm_queues.json`)

[`slurm_queues.json`](../slurm_queues.json) (schema: [`slurm_queues.schema.json`](../slurm_queues.schema.json); needs
`python3` on the host that runs the watcher, nothing else):

| Key | Description |
| --- | ----------- |
| `queues[]` | `partition`, `qos`, `max_time` (Slurm time format) and `gpu` (`true` for queues for `--gres=gpu` jobs). Checked in order: a job gets the first queue with the matching `gpu` flag whose `max_time` covers its `--time`; a longer request is rejected. List each kind from shortest to longest. |
| `gpu_gres[]` | Informational catalog of available `--gres=gpu:...` profiles (VRAM, hardware units) so Claude knows which `--gres` value to request (optional). |
| `gpu_podman_args` | Extra Podman arguments for GPU jobs (optional). |
| `max_active` | Maximum pending plus running jobs submitted through the spool; also caps concurrent tasks per `--array` job (optional, default 10). |
| `max_array_tasks` | Maximum total tasks allowed in a single `--array` job submission (optional, default 100). |
| `max_in_gb` | Warn when the container-writable `in/` holds more than this (optional, default 1): the watcher logs it, writes `out/warning.txt`, and rejects new requests until `in/` is cleaned up. |

The shipped file is configured for the CeMM cluster; adjust it if running elsewhere.
