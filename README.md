# hpc-ai-containers

Container definitions and launchers for running AI coding agents (Claude Code, etc.) safely on Slurm-based HPC clusters.

## Overview

Each tool in this repository is packaged as a rootless container (Podman) with a host-side launcher designed for shared HPC environments:

- **Explicit filesystem isolation:** You choose which directories the agent can access and whether each is mounted read-write (`rw`) or read-only (`ro`), enforcing boundaries at the container layer rather than relying on agent-level permissions.
- **Rootless & unprivileged:** Containers run without root privileges, with read-only root filesystems and dropped Linux capabilities.
- **User-space project environments:** Dependencies stay inside project directories so agents can install tools reproducibly without touching system paths.
- **HPC-ready workflows:** Designed for interactive Slurm sessions, with optional sandboxed Slurm batch job submission where supported.

## Available containers

| Tool | Directory | Description |
| --- | --- | --- |
| Claude Code CLI | [`claude-code/`](./claude-code/README.md) | Rootless Podman image and launcher for Claude Code CLI with `uv`, `pixi`, Miniforge (`conda`/`mamba`), and optional Slurm spool job submission. |

## Getting started

Each subdirectory is self-contained with its own containerfile, build/launch scripts, versioning, and docs. See the tool's `README.md` (starting with [`claude-code/README.md`](./claude-code/README.md)) for build and usage instructions.

### General prerequisites

- A Linux HPC cluster with **Slurm** and rootless **Podman**
- Credentials/access for the AI coding agent you plan to run

## Adding a new tool

Keep each containerized agent in its own top-level directory (with its own `README.md`, build/launch scripts, and `VERSION`/`CHANGELOG.md`) so tools can be built, documented, and versioned independently.
