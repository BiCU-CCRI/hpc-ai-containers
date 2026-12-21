#!/bin/bash

# Load system environment modules (zsh does not export the module function to bash subshells).
if ! command -v module >/dev/null 2>&1 && [[ -r /etc/profile ]]; then
  source /etc/profile
fi

set -euo pipefail

module load podman/5.8.6-GCCcore-14.3.0
export SLURM_JOBID="${SLURM_JOBID:-${SLURM_JOB_ID:?run inside a Slurm job}}"  # cluster storage.conf uses $SLURM_JOBID

DOCKERFILE="claude_code_cli.Dockerfile"
SCRIPT_DIR="$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")"
# sbatch copies the job script to node-local spool (.../slurm_script) and runs in SLURM_SUBMIT_DIR.
if [[ ! -f "${SCRIPT_DIR}/${DOCKERFILE}" ]]; then
  SCRIPT_DIR="${SLURM_SUBMIT_DIR:-${PWD}}"
fi
[[ -f "${SCRIPT_DIR}/${DOCKERFILE}" && -f "${SCRIPT_DIR}/VERSION" ]] \
    || { echo "run from claude-code/ (missing ${DOCKERFILE} or VERSION in ${SCRIPT_DIR})" >&2; exit 1; }
VERSION="$(tr -d '[:space:]' < "${SCRIPT_DIR}/VERSION")"
[[ "${VERSION}" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] \
    || { echo "invalid SemVer in ${SCRIPT_DIR}/VERSION: ${VERSION}" >&2; exit 1; }

IMAGE_NAME="${DOCKERFILE%.Dockerfile}"
CLAUDE_VERSION="2.1.341" # <specific_version>|stable|latest
MINIFORGE_VERSION="26.9.4-2" # https://github.com/conda-forge/miniforge/releases
PIXI_VERSION="0.84.1"        # without "v" prefix; https://github.com/prefix-dev/pixi/releases
UV_VERSION="0.13.7"          # image tag of ghcr.io/astral-sh/uv
NOW="$(date -u +%s)"
BUILD_DATE="$(date -u -d "@${NOW}" +%Y-%m-%dT%H:%M:%SZ)"
IMAGE_TAG="${CLAUDE_VERSION}-$(date -u -d "@${NOW}" +%Y%m%d_%H%M)"
IMAGE_REF="claude-code:${IMAGE_TAG}"
REVISION="$(git -C "${SCRIPT_DIR}" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
# For reproducible builds pin by digest. Look it up on Docker Hub or with (if installed):
#   skopeo inspect --format '{{.Digest}}' docker://docker.io/library/ubuntu:24.04
BASE_IMAGE="ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b"
BUILD_LOG="${IMAGE_NAME}-${IMAGE_TAG}.log"

podman --cgroup-manager=cgroupfs build \
    --network slirp4netns \
    --format docker -f "${SCRIPT_DIR}/${DOCKERFILE}" \
    -t "${IMAGE_REF}" -t "claude-code:${VERSION/+/-}" -t localhost/claude-code:stable \
    --build-arg CLAUDE_VERSION="${CLAUDE_VERSION}" \
    --build-arg MINIFORGE_VERSION="${MINIFORGE_VERSION}" \
    --build-arg PIXI_VERSION="${PIXI_VERSION}" \
    --build-arg UV_VERSION="${UV_VERSION}" \
    --build-arg IMAGE_VERSION="${VERSION}" \
    --build-arg BUILD_DATE="${BUILD_DATE}" \
    --build-arg REVISION="${REVISION}" \
    --build-arg BASE_IMAGE="${BASE_IMAGE}" \
    "${SCRIPT_DIR}" 2>&1 | tee "${BUILD_LOG}"

podman save -o "${IMAGE_NAME}-${IMAGE_TAG}.tar" "${IMAGE_REF}" \
    2>&1 | tee -a "${BUILD_LOG}"
