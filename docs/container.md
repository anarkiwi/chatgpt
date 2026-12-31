# Container

`run.sh` builds or reuses the image from `Dockerfile.codex` and runs the Codex CLI in a container that
is the invoking identity, with the same docker proxy, ssh host-key handling,
`/tmp` mount, venv, device setup, resource caps and per-host config as the
[claude](https://github.com/anarkiwi/claude) container; its
`docs/container.md` covers those in full. This page covers what differs.

## Identity

`run.sh` runs as the invoking user, which must be listed in `CHATGPT_USERS`
(default `chatgpt claude ansible`): accounts that exist with the same UID on
every host in the shared `sw` group, so ownership and keys follow the account.
`chatgpt` is the dedicated account (finf-ansible's `chatgpt_user` role). `HOME`
is taken from the account database rather than the environment, so a
`sudo -u` that keeps the caller's `HOME` still mounts the identity's own files.
`~/.config/gh` is created if missing and `~/.gitconfig` is mounted only when it
is a file, since docker turns a missing bind source into a root-owned
directory. The container works in the directory `run.sh` is started from, so
start it from a repo the identity can read, under `/scratch`.

## Startup

The default tag is `codex:local-<user>`. The launcher checks image labels for
the build arguments, Dockerfile, copied files, platform and client release.
It runs every session command with the selected immutable image ID. A changed
input or an image older than `AGENT_REFRESH_HOURS` (default 24) triggers
`docker build --pull`. Set `AGENT_REBUILD=1` to request that build immediately.
Docker can reuse unchanged layers. Set `AGENT_TIMING=1` for phase timings.

The `agent-base` stage includes the compiler toolchains, device utilities and
Python dependencies. Set `AGENT_BASE` to a compatible image pinned by
`@sha256:<digest>` to use a prebuilt stage. GPU hosts require a matching
CUDA base. The session activates a writable `/tmp/venv` that persists between
launches. Packages installed there take precedence over the root-owned
`/opt/agent-venv` packages. Startup needs no package downloads in the container.

## Codex package

`run.sh` asks the GitHub API for the latest `openai/codex` release and its
`codex-package-<arch>-unknown-linux-musl.tar.gz` asset, whose `digest` is the
sha256 the download is checked against. The unpacked package (`bin/`,
`codex-package.json`, `codex-resources/`, `codex-path/`) is cached under

    /scratch/tmp/codex-dist/<triple>/<version>/

staged in a dot-directory and renamed into place only once verified, under an
`flock`, keeping the newest five. If the API is unreachable the newest cached
version is used. The directory is passed to the build as the `codex-dist`
context, copied to `/opt/codex` and linked as `/usr/local/bin/codex`.

The package rather than the bare binary is needed by Codex's background
daemon, which the TUI starts by default: it installs itself from the package
into `~/.codex/packages` (one copy per Codex version, pruned by Codex).

## Background server and remote control

Launch with `run.sh` and enable remote control with `/rc` in the intended
session. Select its container hostname in ChatGPT Remote. A new name requires
its own opt-in. Existing containers pick up launcher changes on recreation.
The first normal prompt saves a conversation for the mobile list.

Each container name keeps its daemon settings, installation ID, database,
active and archived conversations and writer locks in
`~/.codex/containers/<container-name>/`. The launcher sets
`CODEX_SQLITE_HOME` to its `history` subdirectory and mounts the matching
conversation directories. The login and packages stay shared. This separates
project lists in Remote. It is not a security boundary between projects.

Sessions created before isolation remain in the account home. To migrate a
thread, first exit the old session and check that its entire family is idle.
Move its rollout files under the new `history` directory, preserving their
paths relative to `~/.codex` (including `sessions/` or `archived_sessions/`).
Run `run.sh resume <thread-id>` from the same project. Recheck pins, queues
and goals because moving rollouts does not transfer SQLite-only metadata.

## Shared guards and directives

The `guards` stage is `ghcr.io/anarkiwi/agent-guards:<version>`, which
dependabot bumps. From it the image takes:

| Source in agent-guards | Installed at |
| --- | --- |
| `/usr/local/lib/agent-guards/` | same path (guards, `commits.py`, `fleet/known_hosts.py`) |
| `/usr/local/bin/pr-wait`, `/usr/local/bin/agent-wait` | same paths |
| `/usr/local/share/agent-guards/codex/hooks.json` | `/etc/codex/hooks.json` |
| `/usr/local/share/agent-guards/codex/AGENTS.md` | same path, copied to `~/.codex/AGENTS.md` at each start |

`/etc/codex` is Codex's system config layer, which it treats as managed, so the
hooks run without the per-user `/hooks` trust review. Codex sends file edits as
`apply_patch` with the patch text in `tool_input.command`; the guards parse it.
Codex sets no `CLAUDE_PROJECT_DIR`, so `run.sh` passes `AGENT_PROJECT_DIR`, the
directory it was started in, which the guards use as the session's repo.

## Config

`codex-config.toml` is installed as `/etc/codex/config.toml`:

- `sandbox_mode = "danger-full-access"`, `approval_policy = "never"`: Codex's
  own Linux sandbox cannot nest inside the container, which is the boundary.
- `project_doc_fallback_filenames = ["CLAUDE.md"]`: a repo with only a
  `CLAUDE.md` still gives Codex its directives.
- `cli_auth_credentials_store = "file"`, `check_for_update_on_startup = false`.

Codex trusts a project only by its exact directory or git root, so the
entrypoint adds `AGENT_PROJECT_DIR` and its git root to `~/.codex/config.toml`
as trusted projects, once each.

## Login

`run.sh` mounts the identity's whole `~/.codex` read-write, as a native install
keeps it. Codex deletes `auth.json` before a ChatGPT login and writes it anew,
so a single-file mount or a symlink to a file elsewhere does not keep the
login. A login left in an older `~/.codex-auth` is moved into `~/.codex` and
that directory removed.

Each identity on each host keeps its own login, for the same reason as the
claude container's credentials: the refresh token rotates, so two containers
sharing one file invalidate each other. Log in once with

    ./run.sh login --device-auth

which needs device code login enabled in the ChatGPT account's security
settings.

## Remote builder

`run.sh` hands the session the identity's remote buildx builder, `finf-build`
unless `AGENT_BUILDER` (environment or `hosts/<hostname>.sh`) names another, an
empty value passing none. It runs agent-guards' `fleet/builder.py` from the
image it has just built (0.23.0 or later), which passes in the builder
definition, its TLS directories, the client key's group and each endpoint's
address as the host resolves it; the entrypoint writes the definition into the
container's buildx state. An identity or image without it is unaffected.

The default builder is unchanged: build on the remote one with

    docker buildx build --builder finf-build ...

or set `BUILDX_BUILDER=finf-build`. A result is loaded into the host daemon
only with `--load`. `test/builder.sh` checks the hand-off.

## Smoke test

`test/smoke.sh` fetches and verifies the latest release, builds the image, and
checks without a login that the guards and hook config are installed, that a
`Bash` hook payload committing unformatted Python is denied, that
`codex doctor` loads the config, and that `codex debug prompt-input` shows the
model the global `AGENTS.md` and a project's `CLAUDE.md`. Its downloads and
reports go to `test/out/` (gitignored). CI runs it.

To test an unreleased agent-guards, build it locally and pass it in place of
the pinned release:

    AGENT_GUARDS_IMAGE=agent-guards:dev test/smoke.sh
