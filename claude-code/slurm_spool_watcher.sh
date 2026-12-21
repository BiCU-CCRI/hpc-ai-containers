#!/usr/bin/env bash
#
# Host-side sidecar: turns job scripts that the sandboxed Claude Code drops into a
# spool directory into Slurm jobs. The container itself has no Slurm access.
#
# Usage: slurm_spool_watcher.sh -s SPOOL -q QUEUES [-p PID] [-o] [-c]
#   -s  spool directory created by launch_claude_code_cli_image.sh -s (holds session.conf)
#   -q  queue definitions (JSON, see slurm_queues.json)
#   -p  stop when this PID is gone (the launcher uses it for the automatic mode)
#   -o  process the queue once and exit (manual mode, see below)
#   -c  validate session.conf and the queues file, then exit (preflight check)
#
# Automatic mode: the launcher starts this script in the background (-p).
# Manual mode: launch with -m (no watcher), then run this script yourself, for
# example `slurm_spool_watcher.sh -s SPOOL -q QUEUES -o` whenever you want the
# queued scripts submitted, or without -o from a login node to keep watching.
#
# Spool layout. Only flat in/ is writable for the container; out/ and queues.json
# are mounted read-only, so Claude Code cannot tamper with submitted scripts or fake results.
#   in/NAME.sh               request written by Claude: #SBATCH header + commands
#   in/NAME.cancel           empty marker written by Claude to scancel spool job NAME
#   out/submitted/NAME.sh    immutable copy of accepted scripts (the job runs these)
#   out/rejected/NAME.sh     copy of rejected scripts
#   out/jobs/NAME.jobid      Slurm job id; or out/jobs/NAME.rejected with the reason
#   out/logs/NAME-JOBID.out  job stdout and stderr (NAME-JOBID_TASKID.out for array jobs)
#   out/done/NAME            "state=COMPLETED exit=0 signal=0" once the job is over, also when it
#                            was cancelled with scancel (state=CANCELLED) or hit its time limit
#                            (for array jobs, written once all tasks finish with tasks=<ok>/<total>)
#   out/warning.txt          present while in/ is over max_in_gb; new requests are rejected then
#   out/status.txt           sacct summary (with Partition, NodeList, ReqTRES, MaxRSS) + squeue pending reasons
#   out/available_gpus.txt   GPU node availability from sinfo (CPUs/RAM/GRES used) or available_gpus.sh
#   run/, session.conf, watcher.log   host only, never mounted
#
# Allowed #SBATCH directives (--key=value form): time (required), cpus-per-task,
# mem, gres (gpu only), array (e.g. 1-10 or 1-20%4), account, image (mounted container .tar path), job-name.
# Partition, qos and the GPU podman arguments come from the queues file according to time and gres.
#
# Env overrides: POLL (5 s), STATUS_EVERY (30 s).
set -euo pipefail
shopt -s nullglob

readonly SELF_DIR="$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")"
readonly RUNNER="${SELF_DIR}/slurm_job_runner.sh"
readonly POLL="${POLL:-5}"
readonly STATUS_EVERY="${STATUS_EVERY:-30}"
readonly COMMENT="claude-spool"
readonly NAME_RE='^[A-Za-z0-9_-]{1,64}$'
readonly TERMINAL_RE='^(COMPLETED|FAILED|CANCELLED.*|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL|BOOT_FAIL|DEADLINE|PREEMPTED)$'
readonly MAX_SCRIPT_BYTES=$((1024 * 1024))

# Slurm --time formats to positive seconds. Returns 1 on 0 or anything else.
to_seconds() {
  local t="$1" d=0 h=0 m=0 s=0 secs
  if [[ "${t}" =~ ^([0-9]+)-([0-9]+)(:([0-9]+))?(:([0-9]+))?$ ]]; then
    d="${BASH_REMATCH[1]}" h="${BASH_REMATCH[2]}"
    m="${BASH_REMATCH[4]:-0}" s="${BASH_REMATCH[6]:-0}"
  elif [[ "${t}" =~ ^([0-9]+):([0-9]+):([0-9]+)$ ]]; then
    h="${BASH_REMATCH[1]}" m="${BASH_REMATCH[2]}" s="${BASH_REMATCH[3]}"
  elif [[ "${t}" =~ ^([0-9]+):([0-9]+)$ ]]; then
    m="${BASH_REMATCH[1]}" s="${BASH_REMATCH[2]}"
  elif [[ "${t}" =~ ^[0-9]+$ ]]; then
    m="${t}"
  else
    return 1
  fi
  secs=$(((((10#${d} * 24 + 10#${h}) * 60 + 10#${m}) * 60) + 10#${s}))
  ((secs > 0)) || return 1
  echo "${secs}"
}

# Reads the queues file into Q_SECS/Q_PART/Q_QOS/Q_GPU, GPU_ARGS, MAX_ACTIVE, MAX_ARRAY_TASKS, MAX_IN_GB.
# Fails at startup instead of rejecting every job later.
load_queues() {
  local out tag a b c d secs
  Q_SECS=() Q_PART=() Q_QOS=() Q_GPU=() GPU_ARGS=() MAX_ACTIVE=10 MAX_ARRAY_TASKS=100 MAX_IN_GB=1
  command -v python3 >/dev/null || { echo "python3 is needed to read ${QUEUES}" >&2; return 1; }
  out="$(python3 - "${QUEUES}" <<'PY'
import json
import re
import sys

NAME = re.compile(r"^[A-Za-z0-9_.-]+$")
TOKEN = re.compile(r"^\S+$")


def fail(msg):
    sys.exit("queues file: " + msg)


try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        cfg = json.load(fh)
except (OSError, ValueError) as err:
    fail(str(err))
if not isinstance(cfg, dict) or set(cfg) - {"max_active", "max_array_tasks", "max_in_gb", "gpu_podman_args", "gpu_gres", "queues"}:
    fail("top level must be an object with only max_active, max_array_tasks, max_in_gb, gpu_podman_args, gpu_gres, queues")
max_active = cfg.get("max_active", 10)
if not isinstance(max_active, int) or isinstance(max_active, bool) or max_active < 1:
    fail("max_active must be an integer >= 1")
max_array_tasks = cfg.get("max_array_tasks", 100)
if not isinstance(max_array_tasks, int) or isinstance(max_array_tasks, bool) or max_array_tasks < 1:
    fail("max_array_tasks must be an integer >= 1")
max_in_gb = cfg.get("max_in_gb", 1)
if not isinstance(max_in_gb, int) or isinstance(max_in_gb, bool) or max_in_gb < 1:
    fail("max_in_gb must be an integer >= 1")
gpu_args = cfg.get("gpu_podman_args", [])
if not isinstance(gpu_args, list) or not all(
    isinstance(a, str) and TOKEN.match(a) for a in gpu_args
):
    fail("gpu_podman_args must be a list of strings without whitespace")
gpu_gres = cfg.get("gpu_gres", [])
if not isinstance(gpu_gres, list):
    fail("gpu_gres must be a list")
queues = cfg.get("queues")
if not isinstance(queues, list) or not queues:
    fail("queues must be a non-empty list")
print("max_active\t%d" % max_active)
print("max_array_tasks\t%d" % max_array_tasks)
print("max_in_gb\t%d" % max_in_gb)
for arg in gpu_args:
    print("gpu_arg\t" + arg)
for i, q in enumerate(queues, 1):
    if not isinstance(q, dict) or set(q) != {"partition", "qos", "max_time", "gpu"}:
        fail("queue %d needs exactly partition, qos, max_time, gpu" % i)
    for key in ("partition", "qos"):
        if not isinstance(q[key], str) or not NAME.match(q[key]):
            fail("queue %d: bad %s" % (i, key))
    if not isinstance(q["max_time"], str) or not TOKEN.match(q["max_time"]):
        fail("queue %d: bad max_time" % i)
    if not isinstance(q["gpu"], bool):
        fail("queue %d: gpu must be true or false" % i)
    print("queue\t%s\t%s\t%s\t%d" % (q["max_time"], q["partition"], q["qos"], q["gpu"]))
PY
)" || return 1
  while IFS=$'\t' read -r tag a b c d; do
    case "${tag}" in
      max_active) MAX_ACTIVE="${a}" ;;
      max_array_tasks) MAX_ARRAY_TASKS="${a}" ;;
      max_in_gb) MAX_IN_GB="${a}" ;;
      gpu_arg) GPU_ARGS+=("${a}") ;;
      queue)
        secs="$(to_seconds "${a}")" || { echo "queues file: bad max_time ${a}" >&2; return 1; }
        Q_SECS+=("${secs}") Q_PART+=("${b}") Q_QOS+=("${c}") Q_GPU+=("${d}")
        ;;
      *) ;;
    esac
  done <<<"${out}"
}

# Sets PICK_PART/PICK_QOS from the first queue with the right gpu flag (0/1) that covers SECONDS.
pick_queue() {
  local want="$1" gpu="$2" i
  for i in "${!Q_SECS[@]}"; do
    if [[ "${Q_GPU[i]}" == "${gpu}" ]] && ((want <= Q_SECS[i])); then
      PICK_PART="${Q_PART[i]}" PICK_QOS="${Q_QOS[i]}"
      return 0
    fi
  done
  return 1
}

# Maps a container .tar path back to a host file using MOUNTS from session.conf
# (works for both host-path mounts and -M masked /mnt/ro or /mnt/rw mounts).
# Rejects traversal and symlinks that escape the mounted host source.
resolve_container_image() { # resolve_container_image CONTAINER_PATH
  python3 - "$1" "${MOUNTS[@]}" <<'PY'
import os
import sys

cpath = sys.argv[1]
args = sys.argv[2:]
parts = [p for p in cpath.split("/") if p]
if ".." in parts or "." in parts:
    print(f"bad --image path (traversal not allowed): {cpath}")
    sys.exit(1)

mounts = []
for i, arg in enumerate(args):
    if arg == "--mount" and i + 1 < len(args):
        spec = {}
        for item in args[i + 1].split(","):
            if "=" in item:
                k, v = item.split("=", 1)
                spec[k] = v
        src, dst = spec.get("src", ""), spec.get("dst", "")
        if src and dst and dst != "/mnt/spool" and not dst.startswith("/mnt/spool/"):
            mounts.append((dst.rstrip("/"), src))

# Match the most specific mount destination.
mounts.sort(key=lambda m: len(m[0]), reverse=True)
for dst, src in mounts:
    if cpath == dst:
        candidate = src
    elif cpath.startswith(dst + "/"):
        rel = cpath[len(dst) + 1:]
        candidate = os.path.join(src, rel)
    else:
        continue
    real_src = os.path.realpath(src)
    real_target = os.path.realpath(candidate)
    if real_target != real_src and not real_target.startswith(real_src + os.sep):
        print(f"--image escapes mount boundary: {cpath}")
        sys.exit(1)
    if not os.path.isfile(real_target):
        print(f"--image archive not found: {cpath}")
        sys.exit(1)
    print(real_target)
    sys.exit(0)

print(f"--image is not under any mounted path: {cpath}")
sys.exit(1)
PY
}

# Validates a Slurm --array spec against MAX_TASKS and caps concurrency to MAX_CONCURRENT.
# On success prints "<effective_spec>\t<count>\t<comma_sorted_ids>"; on error prints reason and returns 1.
parse_array_spec() { # parse_array_spec SPEC MAX_TASKS MAX_CONCURRENT
  python3 - "$1" "$2" "$3" <<'PY'
import re
import sys

spec, max_tasks, max_conc = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
if "%" in spec:
    parts = spec.split("%")
    if len(parts) != 2 or not re.fullmatch(r"[1-9][0-9]*", parts[1]):
        print(f"bad --array throttle: {spec}")
        sys.exit(1)
    idx_spec, throttle = parts[0], int(parts[1])
else:
    idx_spec, throttle = spec, None

if not idx_spec:
    print(f"bad --array: {spec}")
    sys.exit(1)

ranges = []
total = 0
for item in idx_spec.split(","):
    m_single = re.fullmatch(r"([0-9]+)", item)
    m_range = re.fullmatch(r"([0-9]+)-([0-9]+)(?::([1-9][0-9]*))?", item)
    if m_single:
        start = end = int(m_single.group(1))
        step = 1
    elif m_range:
        start, end = int(m_range.group(1)), int(m_range.group(2))
        step = int(m_range.group(3) or "1")
        if start > end:
            print(f"bad --array range (start > end): {item}")
            sys.exit(1)
    else:
        print(f"bad --array item: {item}")
        sys.exit(1)
    count = ((end - start) // step) + 1
    total += count
    if total > max_tasks:
        print(f"--array requests {total}+ tasks (max {max_tasks})")
        sys.exit(1)
    ranges.append((start, end, step))

seen = set()
for start, end, step in ranges:
    for tid in range(start, end + 1, step):
        if tid in seen:
            print(f"duplicate --array task index: {tid}")
            sys.exit(1)
        seen.add(tid)

if throttle is not None:
    eff = f"{idx_spec}%{min(throttle, max_conc)}"
elif total > max_conc:
    eff = f"{idx_spec}%{max_conc}"
else:
    eff = idx_spec

print(f"{eff}\t{total}\t{','.join(str(x) for x in sorted(seen))}")
PY
}

# Reads the #SBATCH header of $1 into REQ_TIME/REQ_CPUS/REQ_MEM/REQ_GRES/REQ_ARRAY/REQ_ACCOUNT/REQ_NAME/REQ_IMAGE.
# On a problem sets REQ_ERR and returns 1 (no subshell, so the REQ_* values survive).
# Like sbatch, it stops at the first command.
parse_request() {
  local line key val
  REQ_TIME="" REQ_CPUS=1 REQ_MEM=4G REQ_GRES="" REQ_ARRAY="" REQ_ACCOUNT="" REQ_NAME="" REQ_IMAGE="" REQ_ERR=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*$ ]] && continue
    if [[ "${line}" =~ ^#SBATCH[[:space:]]+(.+)$ ]]; then
      line="${BASH_REMATCH[1]}"
    elif [[ "${line}" == \#* ]]; then
      continue
    else
      break
    fi
    if [[ ! "${line}" =~ ^[[:space:]]*--([a-z-]+)=([^[:space:]]+)[[:space:]]*$ ]]; then
      REQ_ERR="unsupported directive (use --key=value): ${line}"
      return 1
    fi
    key="${BASH_REMATCH[1]}" val="${BASH_REMATCH[2]}"
    case "${key}" in
      time) REQ_TIME="${val}" ;;
      cpus-per-task) [[ "${val}" =~ ^[1-9][0-9]*$ ]] && REQ_CPUS="${val}" || { REQ_ERR="bad cpus-per-task: ${val}"; return 1; } ;;
      mem) [[ "${val}" =~ ^[1-9][0-9]*[KMGT]?$ ]] && REQ_MEM="${val}" || { REQ_ERR="bad mem: ${val}"; return 1; } ;;
      gres) [[ "${val}" =~ ^gpu(:[A-Za-z][A-Za-z0-9_]*)?(:[1-9][0-9]*)?$ ]] && REQ_GRES="${val}" || { REQ_ERR="only gres=gpu[:type][:n] is allowed: ${val}"; return 1; } ;;
      array) [[ "${val}" =~ ^[0-9,:%-]+$ ]] && REQ_ARRAY="${val}" || { REQ_ERR="bad --array: ${val}"; return 1; } ;;
      account) [[ "${val}" =~ ^[A-Za-z0-9_.-]+$ ]] && REQ_ACCOUNT="${val}" || { REQ_ERR="bad --account: ${val}"; return 1; } ;;
      job-name) [[ "${val}" =~ ${NAME_RE} ]] && REQ_NAME="${val}" || { REQ_ERR="bad job-name: ${val}"; return 1; } ;;
      image) [[ "${val}" =~ ^/[A-Za-z0-9_.+@-]+(/[A-Za-z0-9_.+@-]+)*\.tar$ ]] && REQ_IMAGE="${val}" || { REQ_ERR="bad --image (must be an absolute mounted .tar path): ${val}"; return 1; } ;;
      *) REQ_ERR="directive not allowed: --${key} (partition and qos are chosen from the time limit)"; return 1 ;;
    esac
  done <"$1"
  [[ -n "${REQ_TIME}" ]] || { REQ_ERR="missing #SBATCH --time=..."; return 1; }
}

# Copies a regular, non-symlink, <= MAX_SCRIPT_BYTES file from in/ into host-only run/
# as a fresh inode (prevents symlink escape, FIFO hangs, TOCTOU, and hardlink tampering).
# Exit codes: 0 copied, 1 rejected (reason on stdout), 2 vanished.
stage_script() { # stage_script SRC DST
  python3 - "$1" "$2" "${MAX_SCRIPT_BYTES}" <<'PY'
import errno
import os
import stat
import sys

src, dst, limit = sys.argv[1], sys.argv[2], int(sys.argv[3])
flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
try:
    fd = os.open(src, flags)
except FileNotFoundError:
    sys.exit(2)
except OSError as err:
    if err.errno in (errno.ELOOP, errno.EISDIR, errno.ENXIO):
        print("not a regular file")
    else:
        print(f"cannot read script: {err.strerror}")
    sys.exit(1)

try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        print("not a regular file")
        sys.exit(1)
    if st.st_size > limit:
        print(f"script exceeds {limit} bytes")
        sys.exit(1)
    chunks = []
    total = 0
    while True:
        buf = os.read(fd, 65536)
        if not buf:
            break
        total += len(buf)
        if total > limit:
            print(f"script exceeds {limit} bytes")
            sys.exit(1)
        chunks.append(buf)
finally:
    os.close(fd)

tmp = f"{dst}.{os.getpid()}.tmp"
with open(tmp, "wb") as out:
    for chunk in chunks:
        out.write(chunk)
os.chmod(tmp, 0o644)
os.replace(tmp, dst)
PY
}

# Atomic, so a reader never sees a half-written file.
write_file() { # write_file PATH CONTENT
  printf '%s\n' "$2" >"$1.$$.tmp" && mv -f -- "$1.$$.tmp" "$1"
}

reject() { # reject SRC STAGED NAME REASON
  local src="$1" staged="$2" name="$3" reason="$4"
  write_file "${SPOOL}/out/jobs/${name}.rejected" "${reason}"
  if [[ -n "${staged}" && -f "${staged}" ]]; then
    mv -f -- "${staged}" "${SPOOL}/out/rejected/${name}.sh" 2>/dev/null || true
  fi
  if [[ -n "${src}" && ( ! -d "${src}" || -L "${src}" ) ]]; then
    rm -f -- "${src}" 2>/dev/null || true
  fi
  echo "rejected ${name}: ${reason}" >&2
}

# Writes the host-only file the runner sources: image, workdir, script, done file
# and the podman arguments (the session's mounts, plus the GPU ones for a gpu queue).
write_run_env() { # write_run_env NAME GPU IMAGE_PATH CUSTOM_IMAGE ARRAY
  local name="$1" gpu="$2" img_path="$3" custom_img="$4" arr="$5" env_file="${SPOOL}/run/$1.env"
  {
    printf 'IMAGE=%q\nWORKDIR=%q\n' "${img_path}" "${WORKDIR}"
    printf 'SCRIPT=%q\n' "${SPOOL_MOUNT}/out/submitted/${name}.sh"
    printf 'DONE_FILE=%q\n' "${SPOOL}/out/done/${name}"
    printf 'RUNTIME=%q\nGPU=%q\nCUSTOM_IMAGE=%q\nARRAY=%q\n' \
      "${RUNTIME:-podman}" "${gpu}" "${custom_img}" "${arr}"
    printf 'PODMAN_ARGS=('
    printf '%q ' "${MOUNTS[@]}"
    if [[ "${gpu}" == 1 && ${#GPU_ARGS[@]} -gt 0 ]]; then
      printf '%q ' "${GPU_ARGS[@]}"
    fi
    printf ')\n'
  } >"${env_file}"
}

# Handles one request file. Returns 0 even for rejected jobs; returns 1 only to
# leave the file in in/ for a retry (Slurm unreachable).
submit() {
  local f="$1" name staged err_file err_msg secs gpu=0 active id rc=0
  local job_image="${IMAGE}" custom_image=0
  local array_flag=0 eff_array="" array_count=0 array_tasks="" array_parsed="" log_tpl
  local -a sbatch_args
  name="${f##*/}"
  name="${name%.sh}"

  # Never use an unvalidated filename in host output paths.
  if [[ ! "${name}" =~ ${NAME_RE} ]]; then
    echo "rejected invalid filename: ${f##*/} (must match ${NAME_RE})" >&2
    if [[ ! -d "${f}" || -L "${f}" ]]; then
      rm -f -- "${f}" 2>/dev/null || true
    fi
    return 0
  fi

  # Leave directories in in/ untouched after reporting once.
  if [[ -d "${f}" && ! -L "${f}" ]]; then
    [[ -e "${SPOOL}/out/jobs/${name}.rejected" ]] || reject "" "" "${name}" "not a regular file"
    return 0
  fi

  rm -f -- "${SPOOL}/out/jobs/${name}.rejected"
  [[ ! -e "${SPOOL}/out/jobs/${name}.jobid" ]] || { reject "${f}" "" "${name}" "name already used, pick a new one"; return 0; }
  if [[ -e "${SPOOL}/out/warning.txt" ]]; then
    err_msg="$(<"${SPOOL}/out/warning.txt")" || err_msg="in/ is over size limit"
    reject "${f}" "" "${name}" "${err_msg}"
    return 0
  fi

  staged="${SPOOL}/run/${name}.sh"
  err_msg="$(stage_script "${f}" "${staged}")" || rc=$?
  if ((rc == 2)); then
    return 0
  elif ((rc != 0)); then
    reject "${f}" "" "${name}" "${err_msg:-not a regular file}"
    return 0
  fi

  parse_request "${staged}" || { reject "${f}" "${staged}" "${name}" "${REQ_ERR}"; return 0; }
  if [[ -n "${REQ_IMAGE}" ]]; then
    if ! job_image="$(resolve_container_image "${REQ_IMAGE}")"; then
      reject "${f}" "${staged}" "${name}" "${job_image}"
      return 0
    fi
    custom_image=1
  fi
  if [[ -n "${REQ_ARRAY}" ]]; then
    if ! array_parsed="$(parse_array_spec "${REQ_ARRAY}" "${MAX_ARRAY_TASKS}" "${MAX_ACTIVE}")"; then
      reject "${f}" "${staged}" "${name}" "${array_parsed}"
      return 0
    fi
    IFS=$'\t' read -r eff_array array_count array_tasks <<<"${array_parsed}"
    array_flag=1
  fi
  secs="$(to_seconds "${REQ_TIME}")" || { reject "${f}" "${staged}" "${name}" "bad --time: ${REQ_TIME}"; return 0; }
  [[ -z "${REQ_GRES}" ]] || gpu=1
  pick_queue "${secs}" "${gpu}" \
    || { reject "${f}" "${staged}" "${name}" "no $([[ ${gpu} == 1 ]] && echo gpu || echo cpu) queue allows --time=${REQ_TIME} (see ${SPOOL_MOUNT}/queues.json)"; return 0; }

  if ! active="$(squeue -u "${USER:-$(id -un)}" -h -o %k)"; then
    rm -f -- "${staged}"
    return 1
  fi
  active="$(grep -cx "${COMMENT}" <<<"${active}" || true)"
  ((active < MAX_ACTIVE)) || { reject "${f}" "${staged}" "${name}" "already ${active} active jobs (max ${MAX_ACTIVE}); wait for some to finish"; return 0; }

  mv -f -- "${staged}" "${SPOOL}/out/submitted/${name}.sh"
  if [[ ! -d "${f}" || -L "${f}" ]]; then
    rm -f -- "${f}" 2>/dev/null || true
  fi
  write_run_env "${name}" "${gpu}" "${job_image}" "${custom_image}" "${array_flag}"

  log_tpl="${SPOOL}/out/logs/${name}-%j.out"
  if ((array_flag == 1)); then
    log_tpl="${SPOOL}/out/logs/${name}-%A_%a.out"
  fi
  sbatch_args=(
    --parsable --export=NONE --comment="${COMMENT}"
    --job-name="${REQ_NAME:-${name}}"
    --partition="${PICK_PART}" --qos="${PICK_QOS}"
    --time="${REQ_TIME}" --cpus-per-task="${REQ_CPUS}" --mem="${REQ_MEM}"
    --chdir="${SPOOL}" --output="${log_tpl}"
  )
  [[ -z "${REQ_ACCOUNT}" ]] || sbatch_args+=(--account="${REQ_ACCOUNT}")
  [[ -z "${REQ_GRES}" ]] || sbatch_args+=(--gres="${REQ_GRES}")
  ((array_flag == 0)) || sbatch_args+=(--array="${eff_array}")

  err_file="${SPOOL}/run/${name}.sbatch.err"
  if ! id="$(sbatch "${sbatch_args[@]}" "${RUNNER}" "${SPOOL}/run/${name}.env" 2>"${err_file}")" \
    || [[ ! "${id%%;*}" =~ ^[0-9]+$ ]]; then
    err_msg="$(<"${err_file}")"
    rm -f -- "${err_file}" "${SPOOL}/run/${name}.env"
    reject "" "${SPOOL}/out/submitted/${name}.sh" "${name}" "sbatch failed: ${err_msg:-${id}}"
    return 0
  fi
  rm -f -- "${err_file}"
  if ((array_flag == 1)); then
    write_file "${SPOOL}/run/${name}.tasks" "${array_tasks}"
  fi
  write_file "${SPOOL}/out/jobs/${name}.jobid" "${id%%;*}"
  echo "submitted ${name} as ${id%%;*} (${PICK_PART}/${PICK_QOS}, ${REQ_TIME}${REQ_ACCOUNT:+, account=${REQ_ACCOUNT}}${eff_array:+, array=${eff_array}}${REQ_IMAGE:+, image=${REQ_IMAGE}})" >&2
}

# Cancels a spool job by name using host-owned out/jobs/NAME.jobid (never a raw ID from in/).
cancel_job() {
  local f="$1" name id
  name="${f##*/}"
  name="${name%.cancel}"
  if [[ ! -f "${f}" || -L "${f}" ]]; then
    if [[ ! -d "${f}" || -L "${f}" ]]; then
      rm -f -- "${f}" 2>/dev/null || true
    fi
    return 0
  fi
  if [[ ! "${name}" =~ ${NAME_RE} ]]; then
    rm -f -- "${f}" 2>/dev/null || true
    echo "ignored invalid cancel request: ${f##*/}" >&2
    return 0
  fi
  if [[ -e "${SPOOL}/out/done/${name}" ]]; then
    rm -f -- "${f}" 2>/dev/null || true
    return 0
  fi
  if [[ ! -f "${SPOOL}/out/jobs/${name}.jobid" ]]; then
    rm -f -- "${f}" 2>/dev/null || true
    echo "cancel ignored for unknown job ${name}" >&2
    return 0
  fi
  id="$(<"${SPOOL}/out/jobs/${name}.jobid")"
  if [[ ! "${id}" =~ ^[0-9]+$ ]]; then
    rm -f -- "${f}" 2>/dev/null || true
    return 0
  fi
  if scancel "${id}"; then
    rm -f -- "${f}" 2>/dev/null || true
    echo "cancelled ${name} (${id})" >&2
  else
    echo "scancel failed for ${name} (${id}), will retry" >&2
  fi
}

# Warns (out/warning.txt, watcher log) while the container-writable in/ holds more than
# MAX_IN_GB, and stops accepting requests until Claude or the user cleans it up.
check_in_size() {
  local bytes
  bytes="$(du -sb -- "${SPOOL}/in" | cut -f1)" || return 0
  if ((bytes > MAX_IN_GB * 1024 * 1024 * 1024)); then
    if [[ ! -e "${SPOOL}/out/warning.txt" ]]; then
      echo "in/ holds $((bytes / 1024 / 1024 / 1024)) GB (limit ${MAX_IN_GB} GB)" >&2
    fi
    write_file "${SPOOL}/out/warning.txt" "WARNING: ${SPOOL_MOUNT}/in holds $((bytes / 1024 / 1024 / 1024)) GB, over the limit of ${MAX_IN_GB} GB. New job requests are rejected until it is cleaned up (delete stray files in ${SPOOL_MOUNT}/in)."
  else
    rm -f -- "${SPOOL}/out/warning.txt"
  fi
}

# Checks unfinished array jobs against sacct output (stdin) and emits "<name>\t<done_line>"
# for each array whose expected tasks (from run/<name>.tasks) have all reached a terminal state.
summarize_array_done() { # summarize_array_done SPOOL TERMINAL_RE BASE_ID:NAME ...
  python3 -c '
import os, re, sys

spool, term_re = sys.argv[1], re.compile(sys.argv[2])
arrays = [arg.split(":", 1) for arg in sys.argv[3:]]
rows = []
for line in sys.stdin:
    parts = line.rstrip("\n").split("|")
    if len(parts) >= 7:
        rows.append((parts[0], parts[4], parts[6]))

def expand_range(expr):
    expr = re.sub(r"%[0-9]+$", "", expr)
    out = []
    for item in expr.split(","):
        m1 = re.fullmatch(r"([0-9]+)", item)
        m2 = re.fullmatch(r"([0-9]+)-([0-9]+)(?::([1-9][0-9]*))?", item)
        if m1:
            out.append(int(m1.group(1)))
        elif m2:
            s, e, st = int(m2.group(1)), int(m2.group(2)), int(m2.group(3) or "1")
            out.extend(range(s, e + 1, st))
    return out

for base_id, name in arrays:
    tasks_file = os.path.join(spool, "run", f"{name}.tasks")
    try:
        with open(tasks_file, encoding="utf-8") as fh:
            expected = [int(x) for x in fh.read().strip().split(",") if x]
    except OSError:
        continue
    if not expected:
        continue
    exp_set = set(expected)
    collapsed = {}
    individual = {}
    for jid, state, code in rows:
        if "." in jid:
            continue
        if jid == base_id:
            for tid in expected:
                collapsed[tid] = (state, code)
        elif jid.startswith(base_id + "_"):
            suf = jid[len(base_id) + 1:]
            if suf.isdigit():
                tid = int(suf)
                if tid in exp_set:
                    individual[tid] = (state, code)
            elif suf.startswith("[") and suf.endswith("]"):
                for tid in expand_range(suf[1:-1]):
                    if tid in exp_set:
                        collapsed[tid] = (state, code)
    merged = {**collapsed, **individual}
    if not all(tid in merged and term_re.match(merged[tid][0]) for tid in expected):
        continue

    ok = 0
    bad = []
    for tid in expected:
        st_raw, code = merged[tid]
        st = st_raw.split()[0] if st_raw else "FAILED"
        ex, _, sig = code.partition(":")
        ex = ex or "0"
        sig = sig or "0"
        if st == "COMPLETED" and ex == "0" and sig == "0":
            ok += 1
        else:
            bad.append((tid, st, ex, sig))

    total = len(expected)
    if not bad:
        print(f"{name}\tstate=COMPLETED exit=0 signal=0 tasks={ok}/{total}")
    else:
        non_cancel = [b for b in bad if b[1] != "CANCELLED"]
        first = non_cancel[0] if non_cancel else bad[0]
        summary = ",".join(f"{t}:{s}" for t, s, _, _ in bad[:10])
        if len(bad) > 10:
            summary += f",+{len(bad) - 10}more"
        print(f"{name}\tstate={first[1]} exit={first[2]} signal={first[3]} tasks={ok}/{total} failed={summary}")
' "$@"
}

# Writes out/available_gpus.txt (via sinfo on GPU partitions, falling back to available_gpus.sh),
# out/status.txt (sacct with Partition/NodeList/ReqTRES/MaxRSS + squeue pending reasons), and
# out/done/<name> from sacct for jobs that ended without the runner reporting (and all array jobs).
refresh_status() {
  local -A name_of=() maxrss=() seen_part=()
  local -a pending_arrays=()
  local f ids="" id name out jid base jname part node state elapsed code tres rss sig i
  local gpu_parts="" status_buf q_out q_buf="" line arr_done arr_name arr_line
  for i in "${!Q_PART[@]}"; do
    if [[ "${Q_GPU[i]}" == "1" && -z "${seen_part[${Q_PART[i]}]:-}" ]]; then
      seen_part["${Q_PART[i]}"]=1
      gpu_parts+="${gpu_parts:+,}${Q_PART[i]}"
    fi
  done
  if [[ -n "${gpu_parts}" ]] && command -v sinfo >/dev/null 2>&1 \
    && out="$(sinfo -N -p "${gpu_parts}" -O "NodeList:14,StateLong:12,Gres:32,GresUsed:32,CPUsState:16,Memory:10,AllocMem:10" 2>/dev/null)" \
    && [[ -n "${out}" ]]; then
    write_file "${SPOOL}/out/available_gpus.txt" "${out}"
  elif command -v available_gpus.sh >/dev/null 2>&1 && out="$(available_gpus.sh 2>/dev/null)"; then
    write_file "${SPOOL}/out/available_gpus.txt" "${out}"
  fi

  for f in "${SPOOL}"/out/jobs/*.jobid; do
    id="$(<"${f}")"
    [[ "${id}" =~ ^[0-9]+$ ]] || continue
    name="${f##*/}"
    name="${name%.jobid}"
    name_of["${id}"]="${name}"
    ids+="${ids:+,}${id}"
    if [[ -f "${SPOOL}/run/${name}.tasks" && ! -e "${SPOOL}/out/done/${name}" ]]; then
      pending_arrays+=("${id}:${name}")
    fi
  done
  [[ -n "${ids}" ]] || return 0

  out="$(sacct --array -n -P -j "${ids}" -o JobID,JobName,Partition,NodeList,State,Elapsed,ExitCode,ReqTRES,MaxRSS 2>/dev/null)" || return 0
  # Slurm records MaxRSS on the .batch step rather than the top-level allocation row.
  while IFS='|' read -r jid _ _ _ _ _ _ _ rss; do
    [[ "${jid}" == *.batch && -n "${rss}" ]] && maxrss["${jid%.batch}"]="${rss}"
  done <<<"${out}"

  status_buf="JobID|JobName|Partition|NodeList|State|Elapsed|ExitCode|ReqTRES|MaxRSS"
  while IFS='|' read -r jid jname part node state elapsed code tres rss; do
    [[ -n "${jid}" && "${jid}" != *.* ]] || continue
    base="${jid%%_*}"
    [[ -n "${name_of[${base}]:-}" ]] || continue
    rss="${rss:-${maxrss[${jid}]:-}}"
    status_buf+=$'\n'"${jid}|${jname}|${part}|${node}|${state}|${elapsed}|${code}|${tres}|${rss}"
    if [[ ! -f "${SPOOL}/run/${name_of[${base}]}.tasks" && "${state}" =~ ${TERMINAL_RE} ]]; then
      sig="${code#*:}"
      [[ -e "${SPOOL}/out/done/${name_of[${base}]}" ]] \
        || write_file "${SPOOL}/out/done/${name_of[${base}]}" "state=${state%% *} exit=${code%%:*} signal=${sig:-0}"
    fi
  done <<<"${out}"

  if ((${#pending_arrays[@]} > 0)); then
    arr_done="$(summarize_array_done "${SPOOL}" "${TERMINAL_RE}" "${pending_arrays[@]}" <<<"${out}" || true)"
    while IFS=$'\t' read -r arr_name arr_line; do
      [[ -n "${arr_name}" && -n "${arr_line}" ]] || continue
      [[ -e "${SPOOL}/out/done/${arr_name}" ]] || write_file "${SPOOL}/out/done/${arr_name}" "${arr_line}"
    done <<<"${arr_done}"
  fi

  # Include live pending reasons and estimated start times for this spool's active jobs only.
  q_out="$(squeue -u "${USER:-$(id -un)}" -h -o "%i|%j|%P|%T|%M|%S|%R" 2>/dev/null || true)"
  while IFS= read -r line; do
    jid="${line%%|*}"
    base="${jid%%_*}"
    [[ -n "${jid}" && -n "${name_of[${base}]:-}" ]] && q_buf+=$'\n'"${line}"
  done <<<"${q_out}"
  if [[ -n "${q_buf}" ]]; then
    status_buf+=$'\n\n'"# Active queue (squeue)"$'\n'"JobID|JobName|Partition|State|Time|StartTime|Reason${q_buf}"
  fi

  write_file "${SPOOL}/out/status.txt" "${status_buf}"
}

main() {
  local opt f last once=0 check=0
  local -a queued cancels
  SPOOL="" QUEUES="" PARENT=""
  while getopts ":s:q:p:oc" opt; do
    case "${opt}" in
      s) SPOOL="$(realpath -e -- "${OPTARG}")" ;;
      q) QUEUES="$(realpath -e -- "${OPTARG}")" ;;
      p) PARENT="${OPTARG}" ;;
      o) once=1 ;;
      c) check=1 ;;
      *) echo "usage: ${0##*/} -s SPOOL -q QUEUES [-p PID] [-o] [-c]" >&2; return 2 ;;
    esac
  done
  [[ -n "${SPOOL}" && -n "${QUEUES}" ]] || { echo "usage: ${0##*/} -s SPOOL -q QUEUES [-p PID] [-o] [-c]" >&2; return 2; }
  [[ -f "${SPOOL}/session.conf" ]] || { echo "${SPOOL}/session.conf missing: start the container with the launcher first" >&2; return 1; }
  # Written by the launcher on the host; defines IMAGE, WORKDIR, SPOOL_MOUNT and MOUNTS.
  source "${SPOOL}/session.conf"
  load_queues
  ((!check)) || return 0

  mkdir -p -- "${SPOOL}/in" "${SPOOL}"/out/{submitted,rejected,jobs,logs,done} "${SPOOL}/run"
  [[ -d "${SPOOL}/in" && ! -L "${SPOOL}/in" ]] || { echo "${SPOOL}/in must be a regular directory" >&2; return 1; }

  # Prevent two watchers from racing on the same spool.
  exec 9>"${SPOOL}/run/watcher.lock"
  flock -n 9 || { echo "another watcher is already running for ${SPOOL}" >&2; return 1; }

  echo "watching ${SPOOL} (queues: ${QUEUES})" >&2
  last=$(( -STATUS_EVERY ))

  while [[ -z "${PARENT}" ]] || kill -0 "${PARENT}" 2>/dev/null; do
    cancels=("${SPOOL}"/in/*.cancel)
    if ((${#cancels[@]} > 0)); then
      for f in "${cancels[@]}"; do
        cancel_job "${f}"
      done
      last=$(( -STATUS_EVERY ))
    fi
    queued=("${SPOOL}"/in/*.sh)
    # Check before accepting anything, not only on the periodic refresh below.
    if ((${#queued[@]} > 0)); then
      check_in_size || echo "warning: check_in_size failed" >&2
    fi
    for f in "${queued[@]}"; do
      submit "${f}" || echo "slurm unreachable, will retry ${f##*/}" >&2
    done
    if ((once)) || ((SECONDS - last >= STATUS_EVERY)); then
      check_in_size || echo "warning: check_in_size failed" >&2
      refresh_status || echo "warning: refresh_status failed" >&2
      last="${SECONDS}"
    fi
    ((!once)) || break
    sleep "${POLL}"
  done
}

main "$@"
