# chatgpt

Containerized [Codex CLI](https://github.com/openai/codex), signed in with a
ChatGPT account, running the shared hooks and directives from
[agent-guards](https://github.com/anarkiwi/agent-guards).

## Use

From the repo to work on, under `/scratch`:

    sudo -u chatgpt /path/to/chatgpt/run.sh login --device-auth   # once per identity per host
    sudo -u chatgpt /path/to/chatgpt/run.sh                       # interactive codex session
    sudo -u chatgpt /path/to/chatgpt/run.sh resume --last         # extra args go to codex

Must be run as one of the agent identities in `CHATGPT_USERS` (default
`chatgpt claude ansible`); the dedicated `chatgpt` account is the intended one. Runs the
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
