# hpc-ai-containers

Container definitions and launchers for running AI coding agents (Claude Code, etc.) safely on Slurm-based HPC clusters.

## Overview

Each tool in this repository is packaged as a container with a host-side launcher designed for shared HPC environments.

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
