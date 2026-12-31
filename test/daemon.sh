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

initial_id=$(cat "${home}/installation_id" 2>/dev/null || :)
for name in first second; do
    echo ">> starting ${name} daemon" >&2
    agent_daemon_mounts "${home}" "${target}" "${name}"
    id="$(docker run -di --rm --init --network none --entrypoint cat \
        -v "${home}:${target}" "${DAEMON_MOUNTS[@]}" "${image}")"
    containers+=("${id}")
    for dir in sessions archived_sessions thread-writer-locks; do
        docker exec "${id}" sh -ec 'test ! -e "$1/probe"; touch "$1/probe"' _ "${target}/${dir}"
        test -f "${home}/containers/${name}/history/${dir}/probe"
        test ! -e "${home}/${dir}/probe"
    done
    docker exec "${id}" codex app-server daemon start >/dev/null
    test -s "${home}/containers/${name}/history/state_5.sqlite"
    test -s "${home}/containers/${name}/installation_id"
    test "$(docker exec "${id}" hostname)" = "${name}"
done

test "$(cat "${home}/installation_id")" = "${initial_id}"
if cmp -s "${home}"/containers/{first,second}/installation_id; then
    echo "daemons share an installation ID" >&2
    exit 1
fi

echo ">> verifying both managed daemons" >&2
for id in "${containers[@]}"; do
    docker exec "${id}" codex app-server daemon version |
        jq -e '.status == "running" and .backend == "pid"' >/dev/null
done
