# chatgpt

Containerized [Codex CLI](https://github.com/openai/codex), signed in with a
ChatGPT account, running the shared hooks and directives from
[agent-guards](https://github.com/anarkiwi/agent-guards).

## Use

    ./run.sh                 # build the image, start an interactive codex session
    ./run.sh <codex args>    # extra args go to codex, e.g. resume --last
    ./run.sh login --device-auth   # first run per identity per host

Must be run as the shared `claude` (default) or `ansible` identity. Runs the
latest `codex` release, fetched once for the fleet into
`/scratch/tmp/codex-dist` and verified against its published sha256, as that
user with `/scratch`, `~/.ssh` (ro), `~/.config/gh` and `~/.gitconfig` (ro)
mounted. The ChatGPT login in `~/.codex-auth` is the only read-write host state
in the identity's home; sessions, history and memories are discarded on exit.
Commands run without Codex's sandbox or approval prompts: the container, the
docker socket proxy and the PreToolUse guards are the boundary. Host extras
(`--privileged`, `--gpus`, a CUDA base image) are opt-in via
`hosts/<hostname>.sh`.

See [docs/container.md](docs/container.md).

## Test

    test/smoke.sh    # build the image and check, without a login, that codex loads the guards and directives
