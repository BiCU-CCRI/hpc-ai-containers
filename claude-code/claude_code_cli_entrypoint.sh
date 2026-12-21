#!/bin/bash
# Entrypoint of the Claude Code image.
#
# The root filesystem is read-only at runtime, so everything the package
# managers write goes to <workdir>/.sandbox (per project, same filesystem as
# the project's .pixi/.venv/.conda so hardlinks work). The state volume mounted at
# /home/claude only holds the Claude login and history.
set -euo pipefail

if [[ -w "${PWD}" ]]; then
  sandbox="${PWD}/.sandbox"

  mkdir -p \
    "${sandbox}/bin" \
    "${sandbox}/pixi-home" \
    "${sandbox}/uv-python" \
    "${sandbox}/uv-tools" \
    "${sandbox}/conda/envs" \
    "${sandbox}/cache/xdg" \
    "${sandbox}/cache/pixi" \
    "${sandbox}/cache/uv" \
    "${sandbox}/cache/conda-pkgs"

  export PIXI_HOME="${sandbox}/pixi-home"
  export PIXI_CACHE_DIR="${sandbox}/cache/pixi"
  export UV_CACHE_DIR="${sandbox}/cache/uv"
  export UV_PYTHON_INSTALL_DIR="${sandbox}/uv-python"
  export UV_PYTHON_BIN_DIR="${sandbox}/bin"
  export UV_TOOL_DIR="${sandbox}/uv-tools"
  export UV_TOOL_BIN_DIR="${sandbox}/bin"
  export CONDA_ENVS_PATH="${sandbox}/conda/envs"
  export CONDA_PKGS_DIRS="${sandbox}/cache/conda-pkgs"
  # pip, Hugging Face and torch caches would otherwise grow in the state volume.
  export XDG_CACHE_HOME="${sandbox}/cache/xdg"
  export PATH="${sandbox}/bin:${PIXI_HOME}/bin:${PATH}"
else
  echo "claude-entrypoint: ${PWD} is not writable; tool state not redirected" >&2
fi

exec "$@"
