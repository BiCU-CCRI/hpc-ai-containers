#!/bin/bash
#
# Slurm batch payload of slurm_spool_watcher.sh: runs one spooled job script inside
# the same sandbox as Claude Code (same image, same mounts, same restrictions),
# so a job can do nothing the interactive session could not. Slurm writes the log
# itself (outside the container); this script writes the exit code to the done file (the watcher does for killed jobs).
#
# Usage (set by the watcher): slurm_job_runner.sh RUN_ENV_FILE
# The env file is written by the watcher on the host and defines IMAGE, WORKDIR,
# SCRIPT, DONE_FILE and the PODMAN_ARGS array (mounts, and GPU arguments for gpu jobs).

# Load system environment modules without sourcing user login profiles (e.g. ~/.bash_profile -> exec zsh).
if ! command -v module >/dev/null 2>&1 && [[ -r /etc/profile ]]; then
  source /etc/profile
fi

set -euo pipefail
export SLURM_JOBID="${SLURM_JOBID:-${SLURM_JOB_ID:?run inside a Slurm job}}"  # cluster storage.conf uses $SLURM_JOBID

# Keep the module version and the podman flags in sync with launch_claude_code_cli_image.sh.
module load podman/5.8.6-GCCcore-14.3.0

source "${1:?env file}"
readonly RUNTIME="${RUNTIME:-${CONTAINER_RUNTIME:-podman}}"

job_tmp="${TMPDIR:-/tmp}/claude-${SLURM_JOB_ID}${SLURM_ARRAY_TASK_ID:+_${SLURM_ARRAY_TASK_ID}}"
mkdir -p -- "${job_tmp}/tmp" "${job_tmp}/home"
chmod 700 -- "${job_tmp}" "${job_tmp}/tmp" "${job_tmp}/home"
trap 'rm -rf -- "${job_tmp}"' EXIT

# Per-job container storage is wiped between jobs, so an archive is loaded again.
if [[ -f "${IMAGE}" ]]; then
  IMAGE="$("${RUNTIME}" load --quiet --input "${IMAGE}" \
    | sed -E 's/^Loaded image(\(s\))?: //' | tail -n 1)"
  if [[ -z "${IMAGE}" ]]; then
    echo "could not load image archive" >&2
    exit 1
  fi
fi

cpus="${SLURM_CPUS_PER_TASK:-1}"
env_args=(
  --env "HOME=/home/claude"
  --env "SLURM_JOB_ID=${SLURM_JOB_ID}"
  --env "SLURM_CPUS_PER_TASK=${cpus}"
  --env "OMP_NUM_THREADS=${cpus}"
  --env "OPENBLAS_NUM_THREADS=${cpus}"
  --env "MKL_NUM_THREADS=${cpus}"
)
if [[ -n "${SLURM_MEM_PER_NODE:-}" ]]; then
  env_args+=(--env "SLURM_MEM_PER_NODE=${SLURM_MEM_PER_NODE}")
fi
for var in SLURM_ARRAY_JOB_ID SLURM_ARRAY_TASK_ID SLURM_ARRAY_TASK_COUNT SLURM_ARRAY_TASK_MIN SLURM_ARRAY_TASK_MAX; do
  if [[ -n "${!var:-}" ]]; then
    env_args+=(--env "${var}=${!var}")
  fi
done
if [[ "${CUSTOM_IMAGE:-0}" == "1" ]]; then
  PODMAN_ARGS+=(--entrypoint "")
fi
if [[ "${GPU:-0}" == "1" ]]; then
  for dev in /dev/nvidia*; do
    if [[ -c "${dev}" ]]; then
      PODMAN_ARGS+=(--device "${dev}")
    fi
  done
  if [[ -n "${CUDA_VISIBLE_DEVICES:-}" ]]; then
    env_args+=(--env "CUDA_VISIBLE_DEVICES=${CUDA_VISIBLE_DEVICES}")
  fi
fi

rc=0
"${RUNTIME}" \
  --cgroup-manager=cgroupfs --runtime=crun \
  run --rm --init \
  --user "$(id -u):$(id -g)" \
  --group-add keep-groups \
  --userns=keep-id \
  --annotation block-internal-networking=true \
  --network slirp4netns \
  --sysctl "net.ipv4.ping_group_range=$(id -g) $(id -g)" \
  --read-only \
  --mount "type=bind,src=${job_tmp}/tmp,dst=/tmp" \
  --mount "type=bind,src=${job_tmp}/home,dst=/home/claude" \
  --cap-drop ALL \
  --security-opt no-new-privileges \
  --umask=0027 \
  ${PODMAN_ARGS[@]+"${PODMAN_ARGS[@]}"} \
  "${env_args[@]}" \
  --workdir "${WORKDIR}" \
  "${IMAGE}" bash "${SCRIPT}" || rc=$?

# rc > 128 means a signal (scancel, time limit, out of memory): Slurm knows the real
# state (CANCELLED, TIMEOUT, ...), so the watcher writes the done file from sacct.
# For array jobs, the watcher aggregates all tasks from sacct before writing DONE_FILE.
# Otherwise write it here, last and atomically.
if [[ "${ARRAY:-0}" != "1" ]] && ((rc <= 128)); then
  state=COMPLETED
  ((rc == 0)) || state=FAILED
  printf 'state=%s exit=%s signal=0\n' "${state}" "${rc}" >"${DONE_FILE}.tmp"
  mv -f -- "${DONE_FILE}.tmp" "${DONE_FILE}"
fi
exit "${rc}"
