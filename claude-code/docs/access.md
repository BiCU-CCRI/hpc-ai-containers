# Remote Control and GitHub access

Back to [README](../README.md).

## Connecting from Claude Desktop or browser (Remote Control)

You can drive the containerized Claude session from **Claude Desktop** (Code tab), **`claude.ai/code`**, or the Claude
mobile app without weakening the container sandbox:

- Inside a running session, type `/remote-control` (or `/rc`).
- Or enable it at launch by passing `--rc` after `--`:

```bash
CLAUDE_IMAGE=/path/to/claude_code_cli.tar \
  ./launch_claude_code_cli_image.sh -d ./project_workdir -s ./slurm_spool -q ./slurm_queues.json -- --rc
```

Remote Control uses outbound HTTPS only (no inbound ports, compatible with `--network slirp4netns` and
`block-internal-networking=true`), so file access, mounts, and Slurm spool restrictions stay enforced inside the
container. To disconnect without stopping the container, run `/remote-control` again.

Notes:

- Requires a Claude Pro, Max, Team, or Enterprise login (not API keys), and is unavailable if your organization enforces
  Zero Data Retention / HIPAA mode (transcripts sync through Anthropic's servers while connected).
- The remote session stays online only while your interactive Slurm job and container are running.
- For VS Code, open the project over Remote-SSH and run `launch_claude_code_cli_image.sh` in VS Code's integrated
  terminal (the native VS Code Claude extension runs outside Podman unless configured as a Dev Container).

## GitHub token for private repositories (`GH_TOKEN`)

The launcher forwards the host's `GH_TOKEN` into the container (by name, so it stays out of the process list). Inside,
`gh` reads it and git uses it for `https://github.com` URLs; SSH URLs do not work because the container has no SSH key.

Create a fine-grained personal access token limited to the repositories Claude needs (*Contents: read*; add
*Pull requests: write* only if Claude should open PRs) with a short expiry, for example 30 to 90 days. See
[Managing your personal access tokens](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens).
If your organization uses SAML SSO, authorize the token for it.

**Keep the token secure.** Claude can read it, since it is an environment variable inside the container.

- Use a read-only token limited to the repositories you need.
- Never commit it, paste it into chat, or write it into a file in a repository.
- Do not put it directly in a command (`GH_TOKEN=github_pat_... ./launch...`) or in `~/.bashrc`/`~/.zshrc`; both leak
  it through shell history or to every process.
- Revoke it on GitHub if you suspect a leak, and when you no longer need it.

### Option 1: store it with `gh` (system keyring)

Run this on the host, not in the container, and without `GH_TOKEN` set in your shell:

```bash
printf 'PAT: ' && read -rs t && printf '\n' && printf '%s\n' "$t" | gh auth login --hostname github.com --with-token; unset t
gh auth status
```

`gh` uses the system keyring if there is one. On a headless Linux or HPC node it falls back to plain text in
`~/.config/gh/hosts.yml`; restrict it:

```bash
chmod 700 ~/.config/gh && chmod 600 ~/.config/gh/hosts.yml
```

Launch with:

```bash
GH_TOKEN="$(gh auth token)" ./launch_claude_code_cli_image.sh -d ./project_workdir
```

### Option 2: store it in a file only you can read

```bash
mkdir -p ~/.secrets && chmod 700 ~/.secrets
printf 'PAT: ' && read -rs t && printf '\n' && printf '%s' "$t" > ~/.secrets/gh_claude_pat; unset t
chmod 600 ~/.secrets/gh_claude_pat
```

Launch with:

```bash
GH_TOKEN="$(cat ~/.secrets/gh_claude_pat)" ./launch_claude_code_cli_image.sh -d ./project_workdir
```

Make sure `~/.secrets` is not on a world-readable filesystem. Check access inside the container with
`gh repo view <org>/<private-repo>`.
