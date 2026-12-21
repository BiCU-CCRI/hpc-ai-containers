#!/usr/bin/env bash
#
# Regression suite for claude_code_env.py (/usr/local/bin/claude-env).
#
# Default mode runs fast, offline break-and-restore tests using realistic uv/pixi/conda
# shims that reproduce findings F1-F5 (RECORD/conda-meta drift, missing conda-meta,
# relocated short and >127-char shebangs, relocated .sandbox/uv-python symlinks,
# manifest drift, lockfile drift, manager conflicts, and GPU-less CONDA_OVERRIDE_CUDA).
#
# Pass --live inside the built container image to also run live smoke round-trips
# against the real uv, pixi, and conda binaries.
set -euo pipefail

readonly SCRIPT_DIR="$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")"
readonly CLAUDE_ENV_PY="$(readlink -f -- "${SCRIPT_DIR}/../claude_code_env.py")"
declare -rx PYTHON_BIN="${CLAUDE_ENV_PYTHON:-$(command -v /opt/miniforge3/bin/python3 || command -v python3)}"

LIVE=0
if [[ "${1:-}" == "--live" ]]; then
  LIVE=1
fi

WORK_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/claude-env-test.XXXXXX")"
trap 'rm -rf -- "${WORK_ROOT}"' EXIT

SHIM_BIN="${WORK_ROOT}/shim_bin"
mkdir -p -- "${SHIM_BIN}"

# Launcher shim so `claude-env` runs with PYTHON_BIN even outside the container.
cat >"${SHIM_BIN}/claude-env" <<EOF
#!/usr/bin/env bash
exec "${PYTHON_BIN}" "${CLAUDE_ENV_PY}" "\$@"
EOF
chmod +x "${SHIM_BIN}/claude-env"

# Realistic shims reproducing uv 0.13.x, pixi 0.84.x, and conda 26.9.x on-disk layouts.
cat >"${SHIM_BIN}/uv" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"; shift || true
case "${cmd}" in
  lock)
    [[ "${1:-}" == "--check" ]] || exit 2
    grep -q '^# lock-matches:' uv.lock && grep -q "$(sed -n 's/^# lock-matches: //p' uv.lock)" pyproject.toml
    ;;
  sync)
    [[ "${1:-}" == "--locked" ]] || exit 2
    shift
    grep -q '^# lock-matches:' uv.lock && grep -q "$(sed -n 's/^# lock-matches: //p' uv.lock)" pyproject.toml || exit 1
    spec="$(sed -n 's/^# lock-matches: //p' uv.lock)"
    expected_dist="${spec/==/-}.dist-info"
    if [[ "${1:-}" == "--check" ]]; then
      [[ -d ".venv/lib/python3.12/site-packages/${expected_dist}" ]] || exit 1
      shopt -s nullglob
      dists=(.venv/lib/python3.12/site-packages/*.dist-info)
      [[ "${#dists[@]}" -eq 1 ]] || exit 1
      exit 0
    fi
    [[ -z "${1:-}" ]] || exit 2
    mkdir -p .sandbox/uv-python/bin .sandbox/bin .venv/bin .venv/lib/python3.12/site-packages/demo ".venv/lib/python3.12/site-packages/${expected_dist}"
    if [[ ! -x .sandbox/uv-python/bin/python3 ]]; then
      printf '#!/bin/sh\nexec "%s" "$@"\n' "${PYTHON_BIN}" >.sandbox/uv-python/bin/python3
      chmod +x .sandbox/uv-python/bin/python3
      ln -sfn "$(pwd -P)/.sandbox/uv-python/bin/python3" .sandbox/uv-python/active-python
      ln -sfn "$(pwd -P)/.sandbox/uv-python/bin/python3" .sandbox/bin/python3
    fi
    target_py="$(readlink -f .sandbox/uv-python/active-python)"
    [[ -n "${target_py}" && -x "${target_py}" ]] || exit 1
    ln -sfn "${target_py}" .venv/bin/python
    # Use >127-char style #!/bin/sh + '''exec' wrapper to test HPC long-path relocation too.
    cat >.venv/bin/demo-cli <<SCRIPT
#!/bin/sh
'''exec' "$(pwd -P)/.venv/bin/python" "\$0" "\$@"
' '''
import sys
sys.exit(0)
SCRIPT
    chmod +x .venv/bin/demo-cli
    echo "x = 1" >.venv/lib/python3.12/site-packages/demo/__init__.py
    cat >".venv/lib/python3.12/site-packages/${expected_dist}/RECORD" <<REC
demo/__init__.py,sha256=abc,6
${expected_dist}/RECORD,,
../../../bin/demo-cli,sha256=def,40
REC
    ;;
  run)
    [[ "${1:-}" == "--no-sync" ]] || exit 2
    shift
    exec .venv/bin/"$1" "${@:2}"
    ;;
  *) exit 2 ;;
esac
EOF

cat >"${SHIM_BIN}/pixi" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f pixi.toml ]] && grep -q 'cuda' pixi.toml && [[ ! -e /dev/nvidia0 ]] && [[ -z "${CONDA_OVERRIDE_CUDA:-}" ]]; then
  echo "Error: The current system has a mismatching virtual package (__cuda missing)" >&2
  exit 1
fi
cmd="${1:-}"; shift || true
case "${cmd}" in
  lock)
    [[ "${1:-}" == "--check" ]] || exit 2
    grep -q '^# lock-matches:' pixi.lock && grep -q "$(sed -n 's/^# lock-matches: //p' pixi.lock)" pixi.toml
    ;;
  install)
    [[ "${1:-}" == "--locked" ]] || exit 2
    grep -q '^# lock-matches:' pixi.lock && grep -q "$(sed -n 's/^# lock-matches: //p' pixi.lock)" pixi.toml || exit 1
    mkdir -p .pixi/envs/default/bin .pixi/envs/default/conda-meta .pixi/envs/default/lib/python3.12/site-packages/pip-24.0.dist-info
    # conda-forge python>=3.10 ships lib/python3.1 -> python3.12 symlink.
    ln -sfn python3.12 .pixi/envs/default/lib/python3.1
    printf '#!%s/.pixi/envs/default/bin/jq-interp\n' "$(pwd -P)" >.pixi/envs/default/bin/jq-tool
    printf '#!/bin/sh\nexit 0\n' >.pixi/envs/default/bin/jq-interp
    chmod +x .pixi/envs/default/bin/jq-interp .pixi/envs/default/bin/jq-tool
    # Reproduce conda-forge pip RECORD listing unshipped ../../../bin/pip3.12 while conda-meta omits it.
    cat >.pixi/envs/default/lib/python3.12/site-packages/pip-24.0.dist-info/RECORD <<REC
pip-24.0.dist-info/RECORD,,
../../../bin/pip3.12,sha256=deadbeef,221
REC
    cat >.pixi/envs/default/conda-meta/jq-1.7.1-0.json <<JSON
{"name": "jq", "version": "1.7.1", "files": ["bin/jq-interp", "bin/jq-tool", "lib/python3.1", "lib/python3.12/site-packages/pip-24.0.dist-info/RECORD"]}
JSON
    ;;
  run)
    [[ "${1:-}" == "--as-is" ]] || exit 2
    shift
    PATH="$(pwd -P)/.pixi/envs/default/bin:${PATH}" exec "$@"
    ;;
  *) exit 2 ;;
esac
EOF

cat >"${SHIM_BIN}/conda" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"; shift || true
case "${cmd}" in
  env)
    sub="${1:-}"; shift || true
    [[ "${sub}" == "create" ]] || exit 2
    env_file=""
    while (($#)); do
      case "$1" in
        --file|-f) env_file="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if grep -q 'pytorch-cuda' "${env_file}" && [[ ! -e /dev/nvidia0 ]] && [[ -z "${CONDA_OVERRIDE_CUDA:-}" ]]; then
      echo "LibMambaUnsatisfiableError: nothing provides __cuda" >&2
      exit 1
    fi
    mkdir -p ./.conda/bin ./.conda/conda-meta ./.conda/lib/python3.12/site-packages/pip-24.0.dist-info
    # conda-forge python>=3.10 ships lib/python3.1 -> python3.12 symlink.
    ln -sfn python3.12 ./.conda/lib/python3.1
    printf '#!/bin/sh\nexec "%s" "$@"\n' "${PYTHON_BIN}" >./.conda/bin/python
    printf '#!%s/.conda/bin/python\nimport sys\n' "$(pwd -P)" >./.conda/bin/pip
    chmod +x ./.conda/bin/python ./.conda/bin/pip
    # Reproduce conda-forge pip RECORD listing unshipped ../../../bin/pip3.12 while conda-meta omits it.
    cat >./.conda/lib/python3.12/site-packages/pip-24.0.dist-info/RECORD <<REC
pip-24.0.dist-info/RECORD,,
../../../bin/pip,sha256=abc,30
../../../bin/pip3.12,sha256=deadbeef,221
REC
    printf '==> 2026-12-17 <==\n# cmd: conda env create --prefix %s/.conda --file %s\n' "$(pwd -P)" "${env_file}" >./.conda/conda-meta/history
    cat >./.conda/conda-meta/pip-24.0-0.json <<JSON
{"name": "pip", "version": "24.0", "files": ["bin/python", "bin/pip", "lib/python3.1", "lib/python3.12/site-packages/pip-24.0.dist-info/RECORD"]}
JSON
    while IFS= read -r line; do
      if [[ "${line}" =~ ^[[:space:]]*-[[:space:]]+([A-Za-z0-9_./-]+::)?([A-Za-z0-9_.-]+)=([^=[:space:]]+)[[:space:]]*$ ]]; then
        pkg="${BASH_REMATCH[2]}"
        ver="${BASH_REMATCH[3]}"
        [[ "${pkg}" == "pip" ]] && continue
        [[ "${pkg}" == "python" && "${ver}" == "3.12" ]] && ver="3.12.8"
        printf '{"name": "%s", "version": "%s", "files": []}\n' "${pkg}" "${ver}" >"./.conda/conda-meta/${pkg}-${ver}-0.json"
      fi
    done <"${env_file}"
    ;;
  install)
    for arg in "$@"; do
      if [[ "${arg}" =~ ^([A-Za-z0-9_.-]+)=([^=[:space:]]+)$ ]]; then
        pkg="${BASH_REMATCH[1]}"
        ver="${BASH_REMATCH[2]}"
        rm -f "./.conda/conda-meta/${pkg}-"*.json
        printf '{"name": "%s", "version": "%s", "files": []}\n' "${pkg}" "${ver}" >"./.conda/conda-meta/${pkg}-${ver}-0.json"
        printf '==> 2026-12-17T12:00:00 <==\n# cmd: conda install -p %s/.conda %s=%s\n' "$(pwd -P)" "${pkg}" "${ver}" >>./.conda/conda-meta/history
      fi
    done
    ;;
  run)
    [[ "${1:-}" == "-p" ]] && shift 2
    PATH="$(pwd -P)/.conda/bin:${PATH}" exec "$@"
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "${SHIM_BIN}/uv" "${SHIM_BIN}/pixi" "${SHIM_BIN}/conda"

PASS_COUNT=0
FAIL_COUNT=0

record_result() {
  local name="$1" ok="$2"
  if [[ "${ok}" == "1" ]]; then
    printf 'PASS  %s\n' "${name}"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    printf 'FAIL  %s\n' "${name}" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

expect_rc() {
  local expected="$1"; shift
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  if [[ "${rc}" -ne "${expected}" ]]; then
    echo "  expected rc=${expected}, got rc=${rc} for: $*" >&2
    return 1
  fi
}

sha_of() {
  sha256sum "$1" | awk '{print $1}'
}

make_fixture() {
  local mgr="$1" dir="$2"
  rm -rf -- "${dir}"
  mkdir -p -- "${dir}/.sandbox/cache"
  touch "${dir}/.sandbox/cache/keep.marker"
  case "${mgr}" in
    uv)
      printf '[project]\nname = "demo"\nversion = "0.1.0"\ndependencies = ["demo==1.0.0"]\n' >"${dir}/pyproject.toml"
      printf '# lock-matches: demo==1.0.0\nversion = 1\n' >"${dir}/uv.lock"
      ;;
    pixi)
      printf '[workspace]\nname = "demo"\nplatforms = ["linux-64"]\n[dependencies]\njq = "1.7.*"\n' >"${dir}/pixi.toml"
      printf '# lock-matches: jq = "1.7.*"\nversion = 6\n' >"${dir}/pixi.lock"
      ;;
    conda)
      printf 'channels:\n  - conda-forge\ndependencies:\n  - bioconda::jq=1.8.2\n  - pip=24.0\n  - pip:\n      - pypi-only-stub==0.1.0\n' >"${dir}/environment.lock.yml"
      ;;
  esac
}

lock_file_for() {
  case "$1" in
    uv) echo "uv.lock" ;;
    pixi) echo "pixi.lock" ;;
    conda) echo "environment.lock.yml" ;;
  esac
}

run_shim_suite() {
  local PATH="${SHIM_BIN}:${PATH}"
  local mgr dir lock before_sha

  for mgr in uv pixi conda; do
    dir="${WORK_ROOT}/proj_${mgr}"
    lock="$(lock_file_for "${mgr}")"

    # T1 & T2: missing env -> exit 11 -> restore builds & stamps -> healthy exit 0 (and --job exit 0).
    (
      make_fixture "${mgr}" "${dir}"
      cd "${dir}"
      before_sha="$(sha_of "${lock}")"
      expect_rc 11 claude-env check
      expect_rc 0 claude-env restore
      [[ "$(sha_of "${lock}")" == "${before_sha}" ]]
      [[ -f .sandbox/cache/keep.marker ]]
      expect_rc 0 claude-env check
      expect_rc 0 claude-env check --job
      expect_rc 0 claude-env restore
    ) && record_result "${mgr}: T1/T2 fresh restore, idempotence & --job" 1 || record_result "${mgr}: T1/T2 fresh restore, idempotence & --job" 0

    # T3 (F1/F2): delete unpacked package/binary while keeping metadata -> exit 12 -> restore -> exit 0.
    (
      cd "${dir}"
      before_sha="$(sha_of "${lock}")"
      case "${mgr}" in
        uv) rm -rf .venv/lib/python3.12/site-packages/demo ;;
        pixi) rm -f .pixi/envs/default/bin/jq-tool ;;
        conda) rm -f .conda/bin/pip ;;
      esac
      expect_rc 12 claude-env check
      expect_rc 0 claude-env restore
      [[ "$(sha_of "${lock}")" == "${before_sha}" ]]
      expect_rc 0 claude-env check
    ) && record_result "${mgr}: T3 partial file/binary deletion (F1/F2)" 1 || record_result "${mgr}: T3 partial file/binary deletion (F1/F2)" 0

    # T4 (F3): delete conda-meta (pixi/conda).
    if [[ "${mgr}" != "uv" ]]; then
      (
        cd "${dir}"
        before_sha="$(sha_of "${lock}")"
        if [[ "${mgr}" == "pixi" ]]; then rm -rf .pixi/envs/default/conda-meta; else rm -rf .conda/conda-meta; fi
        expect_rc 12 claude-env check
        expect_rc 0 claude-env restore
        [[ "$(sha_of "${lock}")" == "${before_sha}" ]]
        expect_rc 0 claude-env check
      ) && record_result "${mgr}: T4 missing conda-meta (F3)" 1 || record_result "${mgr}: T4 missing conda-meta (F3)" 0
    fi

    # T5 (F4): copy (cp -a, source still exists) and move (mv) project directory -> check & --job detect
    # path change (11) -> restore fixes shebangs and .sandbox/{uv-python,bin} symlinks.
    (
      copied="${WORK_ROOT}/copied_${mgr}"
      rm -rf -- "${copied}"
      cp -a -- "${dir}" "${copied}"
      cd "${copied}"
      before_sha="$(sha_of "${lock}")"
      expect_rc 11 claude-env check
      expect_rc 11 claude-env check --job
      expect_rc 0 claude-env restore
      [[ "$(sha_of "${lock}")" == "${before_sha}" ]]
      expect_rc 0 claude-env check
      if [[ "${mgr}" == "uv" ]]; then
        [[ "$(readlink -f .venv/bin/python)" == "$(pwd -P)"/* ]]
        [[ "$(readlink -f .sandbox/bin/python3)" == "$(pwd -P)"/* ]]
        # Also test cp -a followed by manual rm -rf .venv before restore.
        rm -rf -- "${copied}"
        cp -a -- "${dir}" "${copied}"
        cd "${copied}"
        rm -rf .venv .sandbox/envstamp
        expect_rc 0 claude-env restore
        [[ "$(readlink -f .venv/bin/python)" == "$(pwd -P)"/* ]]
      fi
      rm -rf -- "${copied}"

      moved="${WORK_ROOT}/moved_${mgr}"
      rm -rf -- "${moved}"
      mv -- "${dir}" "${moved}"
      cd "${moved}"
      before_sha="$(sha_of "${lock}")"
      expect_rc 11 claude-env check
      expect_rc 11 claude-env check --job
      # Even without stamp mismatch (if someone copied without stamp), shebang check catches old path.
      rm -rf .sandbox/envstamp
      expect_rc 11 claude-env check
      expect_rc 0 claude-env restore
      [[ "$(sha_of "${lock}")" == "${before_sha}" ]]
      expect_rc 0 claude-env check
      mv -- "${moved}" "${dir}"
      cd "${dir}"
      expect_rc 0 claude-env restore
    ) && record_result "${mgr}: T5 directory copy/move & shebangs (F4)" 1 || record_result "${mgr}: T5 directory copy/move & shebangs (F4)" 0

    # T10: non-conda PyPI wheel RECORD still verified in pixi/conda; wiped site-packages & version drift caught in uv.
    (
      cd "${dir}"
      if [[ "${mgr}" == "uv" ]]; then
        # Wiped site-packages (both package and .dist-info removed) -> sync check catches (12) -> restore fixes.
        rm -rf .venv/lib/python3.12/site-packages/*
        expect_rc 12 claude-env check
        expect_rc 12 claude-env check --stamp
        expect_rc 0 claude-env restore
        # In-place version drift (demo-2.0.0 installed while uv.lock pins 1.0.0) -> exit 12 -> restore fixes.
        mv .venv/lib/python3.12/site-packages/demo-1.0.0.dist-info .venv/lib/python3.12/site-packages/demo-2.0.0.dist-info
        expect_rc 12 claude-env check
        expect_rc 0 claude-env restore
        expect_rc 0 claude-env check
      else
        if [[ "${mgr}" == "pixi" ]]; then sp=".pixi/envs/default/lib/python3.12/site-packages"; else sp=".conda/lib/python3.12/site-packages"; fi
        mkdir -p "${sp}/pypi_extra" "${sp}/pypi_extra-0.1.0.dist-info"
        echo "y = 2" >"${sp}/pypi_extra/__init__.py"
        printf 'pypi_extra/__init__.py,,\npypi_extra-0.1.0.dist-info/RECORD,,\n' >"${sp}/pypi_extra-0.1.0.dist-info/RECORD"
        expect_rc 0 claude-env check
        rm -f "${sp}/pypi_extra/__init__.py"
        expect_rc 12 claude-env check
        expect_rc 0 claude-env restore
        expect_rc 0 claude-env check
        if [[ "${mgr}" == "conda" ]]; then
          # In-place downgrade (`conda install -p ./.conda --yes jq=1.7.1`, lockfile untouched)
          # -> check, check --job (history_sha256), and check --stamp fail (12) -> restore repairs.
          conda install -p ./.conda --yes jq=1.7.1
          expect_rc 12 claude-env check
          expect_rc 12 claude-env check --job
          expect_rc 12 claude-env check --stamp
          expect_rc 0 claude-env restore
          expect_rc 0 claude-env check
          expect_rc 0 claude-env check --job
          # Extra installed package absent from environment.lock.yml -> exit 12 -> restore repairs.
          conda install -p ./.conda --yes zlib=1.3.1
          expect_rc 12 claude-env check
          expect_rc 0 claude-env restore
          expect_rc 0 claude-env check
          # Unpinned environment.yml (no environment.lock.yml) skips exact version parity so transitive deps pass,
          # while out-of-band `conda install` is still caught via conda-meta/history stamp.
          yml_dir="${WORK_ROOT}/conda_unpinned_yml"
          mkdir -p -- "${yml_dir}"
          printf 'channels:\n  - conda-forge\ndependencies:\n  - python=3.12\n  - jq\n' >"${yml_dir}/environment.yml"
          (
            cd "${yml_dir}"
            expect_rc 0 claude-env restore
            expect_rc 0 claude-env check
            expect_rc 0 claude-env check --job
            conda install -p ./.conda --yes jq=1.7.1
            expect_rc 12 claude-env check
            expect_rc 12 claude-env check --job
            expect_rc 0 claude-env restore
            expect_rc 0 claude-env check
          )
          rm -rf -- "${yml_dir}"
        fi
      fi
    ) && record_result "${mgr}: T10 RECORD boundary & uv/conda sync parity" 1 || record_result "${mgr}: T10 RECORD boundary & uv/conda sync parity" 0

    # T6: manifest drift (uv/pixi) -> check 10, restore --yes refuses, lockfile unchanged.
    if [[ "${mgr}" != "conda" ]]; then
      (
        cd "${dir}"
        if [[ "${mgr}" == "uv" ]]; then
          cp pyproject.toml pyproject.toml.bak
          sed -i 's/demo==1.0.0/demo==2.0.0/' pyproject.toml
        else
          cp pixi.toml pixi.toml.bak
          sed -i 's/1.7.\*/1.8.*/' pixi.toml
        fi
        before_sha="$(sha_of "${lock}")"
        expect_rc 10 claude-env check
        expect_rc 10 claude-env restore --yes
        [[ "$(sha_of "${lock}")" == "${before_sha}" ]]
        if [[ "${mgr}" == "uv" ]]; then mv pyproject.toml.bak pyproject.toml; else mv pixi.toml.bak pixi.toml; fi
        expect_rc 0 claude-env check
      ) && record_result "${mgr}: T6 manifest drift refused (exit 10)" 1 || record_result "${mgr}: T6 manifest drift refused (exit 10)" 0
    fi

    # T8: lockfile edited (e.g. git pull or controlled add) -> check 11, restore without --yes refuses,
    # restore --yes -> 0; check --stamp refreshes stamp after verified controlled update.
    (
      cd "${dir}"
      echo "# harmless lock comment from git pull" >>"${lock}"
      before_sha="$(sha_of "${lock}")"
      expect_rc 11 claude-env check
      expect_rc 11 claude-env restore
      expect_rc 0 claude-env restore --yes
      [[ "$(sha_of "${lock}")" == "${before_sha}" ]]
      expect_rc 0 claude-env check
      echo "# controlled update comment" >>"${lock}"
      expect_rc 11 claude-env check
      expect_rc 0 claude-env check --stamp
      expect_rc 0 claude-env check
    ) && record_result "${mgr}: T8 lockfile change (--yes & --stamp)" 1 || record_result "${mgr}: T8 lockfile change (--yes & --stamp)" 0
  done

  # T7: conflicting managers -> exit 2; unlocked manifest -> exit 10.
  (
    cdir="${WORK_ROOT}/conflict"
    mkdir -p -- "${cdir}"
    cd "${cdir}"
    expect_rc 2 claude-env check
    printf '[project]\nname="x"\nversion="0.1.0"\n' >pyproject.toml
    expect_rc 10 claude-env check
    touch uv.lock pixi.lock
    expect_rc 2 claude-env check
  ) && record_result "all: T7 unlocked manifest (10) & manager conflict (2)" 1 || record_result "all: T7 unlocked manifest (10) & manager conflict (2)" 0

  # T9: CUDA projects on GPU-less nodes auto-receive CONDA_OVERRIDE_CUDA.
  if [[ ! -e /dev/nvidia0 ]]; then
    (
      gdir="${WORK_ROOT}/cuda_pixi"
      make_fixture pixi "${gdir}"
      printf '\n[system-requirements]\ncuda = "12"\n' >>"${gdir}/pixi.toml"
      cd "${gdir}"
      unset CONDA_OVERRIDE_CUDA || true
      expect_rc 0 claude-env restore
      expect_rc 0 claude-env check

      cdir="${WORK_ROOT}/cuda_conda"
      make_fixture conda "${cdir}"
      printf '  - pytorch-cuda=12.4\n' >>"${cdir}/environment.lock.yml"
      cd "${cdir}"
      expect_rc 0 claude-env restore
      expect_rc 0 claude-env check
    ) && record_result "gpu: T9 auto CONDA_OVERRIDE_CUDA on CPU nodes" 1 || record_result "gpu: T9 auto CONDA_OVERRIDE_CUDA on CPU nodes" 0
  fi
}

run_shim_suite

if [[ "${LIVE}" == "1" ]]; then
  echo "--- Running --live container binary checks ---"
  (
    ldir="${WORK_ROOT}/live_uv"
    mkdir -p -- "${ldir}"
    cd "${ldir}"
    export UV_CACHE_DIR="${ldir}/.sandbox/cache/uv"
    export UV_PYTHON_INSTALL_DIR="${ldir}/.sandbox/uv-python"
    uv init --bare --no-workspace >/dev/null
    uv lock >/dev/null
    uv sync --locked >/dev/null
    expect_rc 0 "${PYTHON_BIN}" "${CLAUDE_ENV_PY}" check --stamp
    expect_rc 0 "${PYTHON_BIN}" "${CLAUDE_ENV_PY}" check
  ) && record_result "live: uv init/lock/sync + claude-env check" 1 || record_result "live: uv init/lock/sync + claude-env check" 0
fi

printf '\nSummary: %d passed, %d failed\n' "${PASS_COUNT}" "${FAIL_COUNT}"
((FAIL_COUNT == 0))
