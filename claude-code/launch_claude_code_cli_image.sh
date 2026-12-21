#!/bin/bash
#
# Run Claude Code in a rootless Podman container that sees only the given paths.
#
# Usage: CLAUDE_IMAGE=/path/to/claude_code_cli.tar launch_claude_code_cli_image.sh -d WORKDIR [-r PATH]... [-w PATH]... [-s PATH -q FILE [-m]] [-M] [-V] [-- CLAUDE_ARGS...]
#   -d PATH  working directory, mounted read-write; Claude starts here (required, once)
#   -r PATH  mount PATH read-only   (repeatable)
#   -w PATH  mount PATH read-write  (repeatable)
#   -s PATH  Slurm spool directory (once; needs -q and a .tar CLAUDE_IMAGE). Claude writes job
#            scripts to PATH/in; a sidecar submits them to Slurm and writes results (and the
#            immutable accepted scripts) to PATH/out (mounted read-only). Jobs run in this same
#            sandbox without write access to PATH/in. Seen in the container as $CLAUDE_SPOOL=/mnt/spool.
#            Must not overlap any other mounted path, the state dir, or this script directory.
#   -q FILE  Slurm queue definitions (JSON, see slurm_queues.json); required with -s.
#            Mounted read-only in the container at /mnt/spool/queues.json.
#   -m       manual Slurm mode: do not start the sidecar; submit with
#            slurm_spool_watcher.sh -s PATH -q FILE [-o] yourself (see its header).
#   -M       mask host paths: mount each path at /mnt/ro/<name> or /mnt/rw/<name> instead of
#            its resolved host path (hides parent directory names from the container).
#   -V       print tooling version (from VERSION) and exit
# By default each path appears inside the container at its own resolved host path so paths
# match across the container, Slurm spool jobs, and the cluster host (reserved container
# system paths like /etc, /opt, /usr, /home/claude, /mnt/spool are rejected). Pass -M to
# mask host paths under /mnt/ro/<name> or /mnt/rw/<name> (<name> = last path component;
# different paths with the same <name> are rejected by podman). The same path given twice
# (also across -d/-r/-w) is rejected here.
#
# Tool state: conda/pixi/uv caches, uv Pythons and global tools go to
# WORKDIR/.sandbox (add it, .pixi/, .venv/, .conda/, and .cache/ to .gitignore). Conda/pixi/uv environments
# embed the container path of WORKDIR; if WORKDIR is moved/renamed or -M is toggled, Claude
# rebuilds the broken environment from its lockfile per CLAUDE.md (or delete .pixi/, .venv/, .conda/).
#
# Must run inside a Slurm job. The container's /tmp is a private (0700) directory
# on the job's node-local tmp (${TMPDIR:-/tmp}/claude-<SLURM_JOB_ID>), so Claude's
# cache survives container restarts within the same job and is removed by Slurm
# when the job ends. It is bind-mounted from disk, not RAM, and has no size limit.
#
# Environment overrides:
#   CONTAINER_RUNTIME  default podman
#   CLAUDE_IMAGE       image reference or archive path (see below)
#   CLAUDE_STATE_DIR   host directory mounted at /home/claude; holds the Claude login and
#                      history (default: ~/.claude-code-container). Keep it on persistent,
#                      shared storage: Podman volumes are lost when per-job storage is wiped.
#   GH_TOKEN           if set, forwarded so git/gh can reach private GitHub repos
#                      (use a read-only fine-grained token limited to the needed repos)
#
# Example: CLAUDE_IMAGE is either an image reference in local storage or the path
# to an image archive (e.g. made with `podman save`/`docker save`).
# To use an archive, run:
#   CLAUDE_IMAGE=/path/to/claude_code_cli.tar ./launch_claude_code_cli_image.sh -d ./project_workdir -w ./writable_dir -r ./readonly_dir
# To use a local image reference (`podman image list`), run:
#   CLAUDE_IMAGE=localhost/claude-code:stable ./launch_claude_code_cli_image.sh -d ./project_workdir -w ./writable_dir -r ./readonly_dir
#

readonly SCRIPT_DIR="$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")"
if [[ "${1:-}" == "-V" || "${1:-}" == "--version" ]]; then
  set -euo pipefail
  echo "${0##*/} $(tr -d '[:space:]' < "${SCRIPT_DIR}/VERSION")"
  exit 0
fi

# Load system environment modules (zsh does not export the module function to bash subshells).
if ! command -v module >/dev/null 2>&1 && [[ -r /etc/profile ]]; then
  source /etc/profile
fi

set -euo pipefail

export SLURM_JOBID="${SLURM_JOBID:-${SLURM_JOB_ID:?run inside a Slurm job}}"  # cluster storage.conf uses $SLURM_JOBID

module load podman/5.8.6-GCCcore-14.3.0

# https://cemmat.sharepoint.com/sites/IT-Resources/SitePages/Advanced-Podman-Usage.aspx # Podman usage on CeMM HPC cluster
# https://cemmat.sharepoint.com/sites/IT-Resources/SitePages/AI-on-the-CeMM-HPC-Cluster.aspx # AI on CeMM HPC cluster
readonly RUNTIME="${CONTAINER_RUNTIME:-podman}"
readonly IMAGE="${CLAUDE_IMAGE:-localhost/claude-code:stable}"
readonly STATE_DIR="${CLAUDE_STATE_DIR:-${HOME:?HOME is not set}/.claude-code-container}"
readonly USAGE="usage: ${0##*/} -d WORKDIR [-r PATH]... [-w PATH]... [-s SPOOL -q QUEUES [-m]] [-M] [-V] [-- CLAUDE_ARGS...]"

main() {
  local -a mounts=()
  local -a job_mounts=()
  local -a ro_paths=()
  local -a rw_paths=()
  local -a add_dirs=()
  local -a env_args=()
  local -A seen=()
  local workdir="" workdir_src=""
  local spool="" queues="" manual=0 mask_paths=0
  local image
  local opt path dst state_dir job_tmp image_ref

  while getopts ":r:w:d:s:q:mMV" opt; do
    case "${opt}" in
      r | w | d)
        path="$(realpath -e -- "${OPTARG}")"
        if [[ "${path}" == "/" || "${path}" == *,* ]]; then
          echo "invalid path: ${path}" >&2
          return 1
        fi
        if [[ -n "${seen[${path}]:-}" ]]; then
          echo "duplicate path given: ${path}" >&2
          return 1
        fi
        seen["${path}"]=1
        if [[ "${opt}" == "r" ]]; then
          ro_paths+=("${path}")
        else
          rw_paths+=("${path}")
        fi
        if [[ "${opt}" == "d" ]]; then
          if [[ -n "${workdir_src}" ]]; then
            echo "only one -d allowed" >&2
            return 2
          fi
          workdir_src="${path}"
        fi
        ;;
      s | q)
        path="$(realpath -e -- "${OPTARG}")"
        if [[ "${path}" == "/" || "${path}" == *,* ]]; then
          echo "invalid path: ${path}" >&2
          return 1
        fi
        if [[ "${opt}" == "s" ]]; then spool="${path}"; else queues="${path}"; fi
        ;;
      m)
        manual=1
        ;;
      M)
        mask_paths=1
        ;;
      V)
        echo "${0##*/} $(tr -d '[:space:]' < "${SCRIPT_DIR}/VERSION")"
        return 0
        ;;
      *)
        echo "${USAGE}" >&2
        return 2
        ;;
    esac
  done
  shift $((OPTIND - 1))

  # Forward the host's GH_TOKEN by name only, so it never shows up in the process list.
  if [[ -n "${GH_TOKEN:-}" ]]; then
    env_args+=(--env GH_TOKEN)
  fi

  if [[ -z "${workdir_src}" ]]; then
    echo "missing -d WORKDIR" >&2
    echo "${USAGE}" >&2
    return 2
  fi

  if ((mask_paths == 0)); then
    # Host-path mounts must not shadow container system trees, /home/claude, or /mnt/spool.
    for path in "${!seen[@]}"; do
      case "${path}" in
        / | /bin | /bin/* | /sbin | /sbin/* | /lib | /lib/* | /lib64 | /lib64/* \
          | /usr | /usr/* | /etc | /etc/* | /var | /var/* | /opt | /opt/* \
          | /dev | /dev/* | /proc | /proc/* | /sys | /sys/* | /run | /run/* \
          | /tmp | /home | /home/claude | /home/claude/* | /mnt/spool | /mnt/spool/*)
          echo "path collides with container system path: ${path} (use -M to mask paths)" >&2
          return 1
          ;;
      esac
    done
  fi

  for path in ${ro_paths[@]+"${ro_paths[@]}"}; do
    dst="${path}"
    ((mask_paths == 0)) || dst="/mnt/ro/${path##*/}"
    mounts+=(--mount "type=bind,src=${path},dst=${dst},readonly")
    add_dirs+=(--add-dir "${dst}")
  done
  for path in "${rw_paths[@]}"; do
    dst="${path}"
    ((mask_paths == 0)) || dst="/mnt/rw/${path##*/}"
    mounts+=(--mount "type=bind,src=${path},dst=${dst}")
    add_dirs+=(--add-dir "${dst}")
    if [[ "${path}" == "${workdir_src}" ]]; then
      workdir="${dst}"
    fi
  done

  # Login/history live in a plain directory (not a Podman volume) so they survive
  # when container storage is per-job or node-local. It holds credentials: 0700.
  mkdir -p -- "${STATE_DIR}"
  chmod 700 -- "${STATE_DIR}" || echo "warning: could not chmod 700 ${STATE_DIR}" >&2
  state_dir="$(realpath -e -- "${STATE_DIR}")"
  if [[ "${state_dir}" == "/" || "${state_dir}" == *,* ]]; then
    echo "invalid state dir: ${state_dir}" >&2
    return 1
  fi

  if [[ -n "${spool}" || -n "${queues}" || "${manual}" == 1 ]]; then
    [[ -n "${spool}" && -n "${queues}" ]] || { echo "-s and -q must be given together (-m needs both)" >&2; return 2; }
    [[ -d "${spool}" ]] || { echo "-s must be a directory: ${spool}" >&2; return 1; }
    [[ -f "${queues}" ]] || { echo "-q must be a regular file: ${queues}" >&2; return 1; }
    # Batch nodes start with empty per-job storage, so a shared .tar archive is required.
    [[ -f "${IMAGE}" ]] || { echo "with -s, CLAUDE_IMAGE must be a .tar archive on shared storage (got: ${IMAGE})" >&2; return 1; }
    if [[ "${queues}" == "${spool}/in/"* ]]; then
      echo "-q must not be inside ${spool}/in (container-writable)" >&2
      return 1
    fi
    # Neither the spool nor the trusted queues file may overlap any mounted path or state dir.
    for path in "${!seen[@]}" "${state_dir}"; do
      if [[ "${spool}/" == "${path}/"* || "${path}/" == "${spool}/"* \
        || "${queues}" == "${path}" || "${queues}" == "${path}/"* ]]; then
        echo "-s/-q overlap with ${path}; use separate directories" >&2
        return 1
      fi
    done
    # Batch jobs inherit user mounts and must not see Claude credentials from state_dir.
    for path in "${!seen[@]}"; do
      if [[ "${state_dir}/" == "${path}/"* || "${path}/" == "${state_dir}/"* ]]; then
        echo "mount ${path} overlaps state directory ${state_dir}; refusing -s" >&2
        return 1
      fi
    done
    # Host runner/watcher scripts must not be writable from inside the container.
    for path in "${rw_paths[@]}" "${state_dir}"; do
      if [[ "${SCRIPT_DIR}/" == "${path}/"* || "${path}/" == "${SCRIPT_DIR}/"* ]]; then
        echo "writable mount ${path} overlaps script directory ${SCRIPT_DIR}; refusing -s" >&2
        return 1
      fi
    done
    # Fail fast before loading the image or overwriting session.conf if another watcher owns this spool.
    # shortcut: check-then-start leaves a tiny sub-second race on simultaneous launches; pass an inherited lock fd if concurrent starts become common.
    if [[ -e "${spool}/run/watcher.lock" ]] && ! flock -n "${spool}/run/watcher.lock" true; then
      echo "spool ${spool} is already in use by an active watcher; use a separate -s directory" >&2
      return 1
    fi
    # Batch jobs get user mounts + read-only out/ (never writable in/).
    job_mounts=("${mounts[@]}" --mount "type=bind,src=${spool}/out,dst=/mnt/spool/out,readonly")
    # Fixed container paths: flat in/ is writable for Claude; out/ and queues.json are read-only.
    mkdir -p -- "${spool}/in" "${spool}"/out/{submitted,rejected,jobs,logs,done} "${spool}/run"
    chmod 700 -- "${spool}"
    mounts+=(
      --mount "type=bind,src=${spool}/in,dst=/mnt/spool/in"
      --mount "type=bind,src=${spool}/out,dst=/mnt/spool/out,readonly"
      --mount "type=bind,src=${queues},dst=/mnt/spool/queues.json,readonly"
    )
    add_dirs+=(--add-dir /mnt/spool)
    env_args+=(--env "CLAUDE_SPOOL=/mnt/spool")
  fi

  # Per-job /tmp on node-local disk: survives container restarts within this job,
  # removed by Slurm at job end. Private subdir, not the shared /tmp itself.
  job_tmp="${TMPDIR:-/tmp}/claude-${SLURM_JOB_ID:?run inside a Slurm job}"
  mkdir -p -- "${job_tmp}"
  chmod 700 -- "${job_tmp}"
  job_tmp="$(realpath -e -- "${job_tmp}")"
  if [[ "${job_tmp}" == *,* ]]; then
    echo "invalid tmp dir: ${job_tmp}" >&2
    return 1
  fi
  if ((mask_paths == 0)); then
    for path in "${!seen[@]}"; do
      if [[ "${path}/" == "${job_tmp}/"* || "${job_tmp}/" == "${path}/"* ]]; then
        echo "mount ${path} overlaps container temp dir ${job_tmp} (use -M to mask paths)" >&2
        return 1
      fi
    done
  fi

  # An existing regular file is treated as an image archive: load it and use
  # the reference that `load` reports (the last line if the archive has several).
  image="${IMAGE}"
  image_ref="${IMAGE}"
  if [[ -f "${IMAGE}" ]]; then
    image_ref="$(realpath -- "${IMAGE}")"
    image="$("${RUNTIME}" load --quiet --input "${IMAGE}" \
      | sed -E 's/^Loaded image(\(s\))?: //' | tail -n 1)"
    if [[ -z "${image}" ]]; then
      echo "could not load image archive: ${IMAGE}" >&2
      return 1
    fi
  fi

  # Do not use --net=host; it exposes the full host network to the container and is NOT recommended by CeMM IT.
  local -a run_args=(
    --cgroup-manager=cgroupfs
    --runtime=crun
    run --rm -it --init
    --user "$(id -u):$(id -g)"
    --group-add keep-groups
    --userns=keep-id
    --annotation block-internal-networking=true
    --network slirp4netns
    --sysctl "net.ipv4.ping_group_range=$(id -g) $(id -g)"
    --read-only
    --mount "type=bind,src=${job_tmp},dst=/tmp"
    --cap-drop ALL
    --security-opt no-new-privileges
    --umask=0027
    --mount "type=bind,src=${state_dir},dst=/home/claude"
    "${mounts[@]}"
    ${env_args[@]+"${env_args[@]}"}
    --workdir "${workdir}"
  )

  # The sidecar learns image, workdir and mounts from session.conf in the spool root,
  # which is never mounted into the container, so Claude cannot widen them.
  if [[ -n "${spool}" ]]; then
    {
      printf 'IMAGE=%q\nWORKDIR=%q\nSPOOL_MOUNT=/mnt/spool\n' "${image_ref}" "${workdir}"
      printf 'RUNTIME=%q\n' "${RUNTIME}"
      printf 'MOUNTS=('
      printf '%q ' "${job_mounts[@]}"
      printf ')\n'
    } >"${spool}/session.conf"
    chmod 600 -- "${spool}/session.conf"
    # Validate queues.json and python3 synchronously before starting the container.
    "${SCRIPT_DIR}/slurm_spool_watcher.sh" -s "${spool}" -q "${queues}" -c || return 1
    if [[ "${manual}" == 1 ]]; then
      echo "Slurm manual mode: submit queued jobs with: ${SCRIPT_DIR}/slurm_spool_watcher.sh -s ${spool} -q ${queues} [-o]" >&2
    else
      # Watches this shell's PID, which the exec below keeps, so it ends with the container.
      "${SCRIPT_DIR}/slurm_spool_watcher.sh" -s "${spool}" -q "${queues}" -p "$$" \
        </dev/null >>"${spool}/watcher.log" 2>&1 &
    fi
  fi

  local -a claude_args=()
  if [[ -f "${SCRIPT_DIR}/CLAUDE.md" ]]; then
    # Appended to Claude's system prompt alongside any project CLAUDE.md in WORKDIR.
    claude_args+=(--append-system-prompt "$(<"${SCRIPT_DIR}/CLAUDE.md")")
  fi

  exec "${RUNTIME}" "${run_args[@]}" "${image}" claude ${claude_args[@]+"${claude_args[@]}"} "${add_dirs[@]}" "$@"
}

main "$@"
