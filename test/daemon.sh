#!/usr/bin/env bash
# Usage: test/daemon.sh IMAGE TEST_CODEX_HOME [CONTAINER_CODEX_HOME]
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${REPO}/launcher.sh"

image=${1:?image required}
home=${2:?test Codex home required}
target=${3:-/home/claude/.codex}
containers=()
cleanup() {
    if ((${#containers[@]})); then
        docker rm -f "${containers[@]}" >/dev/null
    fi
}
trap cleanup EXIT

for name in first second; do
    echo ">> starting ${name} daemon" >&2
    agent_daemon_mounts "${home}" "${target}" "${name}"
    id="$(docker run -di --rm --init --network none --entrypoint cat \
        -v "${home}:${target}" "${DAEMON_MOUNTS[@]}" "${image}")"
    containers+=("${id}")
    docker exec "${id}" codex app-server daemon start >/dev/null
done

echo ">> verifying both managed daemons" >&2
for id in "${containers[@]}"; do
    docker exec "${id}" codex app-server daemon version |
        jq -e '.status == "running" and .backend == "pid"' >/dev/null
done
