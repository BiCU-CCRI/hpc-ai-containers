# syntax=docker/dockerfile:1.7
#
# Claude Code in a minimal, non-root container (Ubuntu 24.04 LTS to match Anthropic's cloud VM
# https://code.claude.com/docs/en/cloud-environments#what%E2%80%99s-available-in-cloud-sessions) with
# Miniforge (conda), pixi and uv for user-space tool installs.
#
# Build:
#   Use the provided build_image_claude_code_cli.sh script
#   or build manually with podman (run in the directory holding this file and
#   claude_code_cli_entrypoint.sh):
#   podman build -f claude_code_cli.Dockerfile -t claude-code:stable \
#     --build-arg CLAUDE_VERSION=stable \
#     --build-arg MINIFORGE_VERSION=<x.y.z-n> \
#     --build-arg PIXI_VERSION=<x.y.z> \
#     --build-arg UV_VERSION=<x.y.z> \
#     --build-arg BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" .
#
# Runtime layout (see the launcher): read-only root filesystem, so everything
# the tools write lands in <workdir>/.sandbox (see claude_code_cli_entrypoint.sh)
# or in the /home/claude state volume (Claude login only).

# For reproducible builds pin by digest. Look it up on Docker Hub or with (if installed):
#   skopeo inspect --format '{{.Digest}}' docker://docker.io/library/ubuntu:24.04
# and pass:
#   --build-arg BASE_IMAGE=ubuntu:24.04@sha256:<digest>
ARG BASE_IMAGE=ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
# uv is copied from its official image; ARGs used in FROM must be declared here.
ARG UV_VERSION=0.13.7

FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

FROM ${BASE_IMAGE} AS installer

ARG CLAUDE_VERSION=stable
ARG MINIFORGE_VERSION=26.9.4-2
ARG PIXI_VERSION=0.84.1
ARG DEBIAN_FRONTEND=noninteractive

RUN echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/99-no-sandbox \
    && apt-get update \
    && apt-get install --yes --no-install-recommends bzip2 ca-certificates curl \
    && mkdir -p /opt/claude \
    && curl -fsSL -o /tmp/install.sh https://claude.ai/install.sh \
    && HOME=/opt/claude bash /tmp/install.sh "${CLAUDE_VERSION}" \
    && chmod -R a+rX /opt/claude

# Miniforge: the base environment is root-owned and read-only at runtime;
# environments are created in the project via CONDA_ENVS_PATH (entrypoint).
RUN curl -fsSL -o /tmp/miniforge.sh \
    "https://github.com/conda-forge/miniforge/releases/download/${MINIFORGE_VERSION}/Miniforge3-${MINIFORGE_VERSION}-Linux-$(uname -m).sh" \
    && bash /tmp/miniforge.sh -b -p /opt/miniforge3 \
    && /opt/miniforge3/bin/conda clean --all --yes \
    && chmod -R a+rX /opt/miniforge3

# pixi: pinned release binary downloaded directly (release tags carry a "v" prefix).
RUN mkdir -p /opt/pixi/bin \
    && curl -fsSL -o /tmp/pixi.tar.gz \
    "https://github.com/prefix-dev/pixi/releases/download/v${PIXI_VERSION}/pixi-$(uname -m)-unknown-linux-musl.tar.gz" \
    && tar --no-same-owner -xzf /tmp/pixi.tar.gz -C /opt/pixi/bin \
    && chmod -R a+rX /opt/pixi \
    && /opt/pixi/bin/pixi --version

FROM ${BASE_IMAGE}

# ARGs declared before FROM are out of scope afterwards; redeclare what is used.
ARG BASE_IMAGE
ARG CLAUDE_VERSION=stable
ARG IMAGE_VERSION=unknown
ARG BUILD_DATE=unknown
ARG REVISION=unknown
ARG DEBIAN_FRONTEND=noninteractive

LABEL org.opencontainers.image.title="claude-code_${CLAUDE_VERSION}" \
    org.opencontainers.image.description="Claude Code CLI in a restricted, non-root container" \
    org.opencontainers.image.authors="jan.oppelt@ccri.at" \
    org.opencontainers.image.vendor="St. Anna CCRI Bioinformatics Core Unit" \
    org.opencontainers.image.version="${IMAGE_VERSION}" \
    org.opencontainers.image.created="${BUILD_DATE}" \
    org.opencontainers.image.revision="${REVISION}" \
    org.opencontainers.image.base.name="${BASE_IMAGE}"

USER root

# Tools Claude Code expects (git, ripgrep) plus gh for interacting with github.
RUN echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/99-no-sandbox \
    && apt-get update \
    && apt-get install --yes --no-install-recommends \
    ca-certificates \
    git \
    ripgrep \
    gh \
    && rm /etc/apt/apt.conf.d/99-no-sandbox \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

# Only the installed trees and binaries are copied; installer leftovers stay behind.
COPY --from=installer /opt/claude/.local /opt/claude/.local
COPY --from=installer /opt/miniforge3 /opt/miniforge3
COPY --from=installer /opt/pixi/bin/pixi /usr/local/bin/pixi
COPY --from=uv /uv /uvx /usr/local/bin/
COPY claude_code_cli_entrypoint.sh /usr/local/bin/claude-entrypoint
COPY claude_code_env.py /usr/local/bin/claude-env

RUN ln -s /opt/claude/.local/bin/claude /usr/local/bin/claude \
    && chmod 0755 /usr/local/bin/claude-entrypoint /usr/local/bin/claude-env \
    && mkdir -p /home/claude \
    && chmod 1777 /home/claude \
    && id ubuntu > /dev/null \
    && HOME=/tmp/smoke claude --version \
    && HOME=/tmp/smoke /opt/miniforge3/condabin/conda --version \
    && HOME=/tmp/smoke pixi --version \
    && HOME=/tmp/smoke uv --version \
    && claude-env --help > /dev/null \
    && git --version \
    && rg --version \
    && gh --version \
    && test "$(printf 'name: a\n  b\nchannels:\n  - c\nprefix: /x\n  /y\n' | awk '/^(name|prefix):/{skip=1; next} skip && /^[[:space:]]/{next} {skip=0; print}')" = "$(printf 'channels:\n  - c')" \
    && rm -rf /tmp/* /var/tmp/*

# git over HTTPS authenticates through gh, which reads GH_TOKEN from the environment
# (passed in by the launcher); nothing is written to disk.
ENV GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="credential.https://github.com.helper" \
    GIT_CONFIG_VALUE_0="!gh auth git-credential" \
    GIT_AUTHOR_NAME="Claude" \
    GIT_AUTHOR_EMAIL="noreply@anthropic.com" \
    GIT_COMMITTER_NAME="Claude" \
    GIT_COMMITTER_EMAIL="noreply@anthropic.com"

# Pinned binary: updates happen by rebuilding the image, not in place.
# conda is on PATH via condabin only (no base python on PATH, no activation).
ENV HOME=/home/claude \
    DISABLE_AUTOUPDATER=1 \
    PATH="/opt/miniforge3/condabin:${PATH}"

USER ubuntu

# Sets up per-project tool state under <workdir>/.sandbox, then runs the command.
ENTRYPOINT ["/usr/local/bin/claude-entrypoint"]
CMD ["claude"]
