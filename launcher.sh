#!/usr/bin/env bash
# Shared launcher functions. The caller sets SCRIPT_DIR and IMAGE_FILES.

agent_started=${EPOCHREALTIME/./}
agent_last=${agent_started}
agent_phase() {
    if [[ ${AGENT_TIMING:-0} == 1 ]]; then
        local now=${EPOCHREALTIME/./}
        printf '>> %s: %d ms (%d ms total)\n' "$1" "$(((now - agent_last) / 1000))" \
            "$(((now - agent_started) / 1000))" >&2
        agent_last=${now}
    fi
}

# Keep the daemon, enrollment database and installation ID together.
agent_daemon_mounts() {
    local home=$1 target=$2 state="$1/containers/$3" dir
    install -d -m 0700 "${home}/containers" "${state}"
    install -d -m 0700 "${state}/history"
    for dir in "${home}" "${state}"; do
        (umask 077; : >>"${dir}/installation_id")
    done
    DAEMON_MOUNTS=(
        --hostname "${3//_/-}"
        -e "CODEX_SQLITE_HOME=${target}/containers/$3/history"
        -v "${state}/installation_id:${target}/installation_id"
    )
    for dir in sessions archived_sessions thread-writer-locks; do
        install -d -m 0700 "${home}/${dir}" "${state}/history/${dir}"
        DAEMON_MOUNTS+=(-v "${state}/history/${dir}:${target}/${dir}")
    done
    for dir in app-server-daemon app-server-control; do
        install -d -m 0700 "${home}/${dir}" "${state}/${dir}"
        DAEMON_MOUNTS+=(-v "${state}/${dir}:${target}/${dir}")
    done
}

# Pin the ID for all session commands, even if another launch retags the image.
agent_image() {
    local tag=$1 dockerfile=$2 client=$3
    shift 3
    local key cached id label built dir hours=${AGENT_REFRESH_HOURS:-24}
    if [[ ! ${hours} =~ ^(0|[1-9][0-9]*)$ ]]; then
        echo '!! AGENT_REFRESH_HOURS must be a nonnegative integer' >&2
        return 1
    fi
    key=$(
        cd "${SCRIPT_DIR}" || exit 1
        {
            printf '%s\0' "${client}" "${DOCKER_DEFAULT_PLATFORM:-}" "$@"
            sha256sum -- "${dockerfile}" "${IMAGE_FILES[@]}"
        } | sha256sum
    )
    key=${key%% *}
    if [[ ${AGENT_REBUILD:-0} != 1 && ${hours} != 0 ]]; then
        cached=$(docker image inspect --format \
            '{{.Id}} {{index .Config.Labels "io.anarkiwi.agent.inputs"}} {{index .Config.Labels "io.anarkiwi.agent.built"}}' \
            "${tag}" 2>/dev/null || true)
        read -r id label built <<<"${cached}"
        if [[ ${id} =~ ^sha256:[a-f0-9]{64}$ && ${label} == "${key}" && ${built} =~ ^[1-9][0-9]*$ ]] &&
            ((built <= EPOCHSECONDS && EPOCHSECONDS - built < hours * 3600)); then
            IMAGE=${id}
            return
        fi
    fi

    dir=$(mktemp -d)
    if ! docker build --pull --iidfile "${dir}/id" --label "io.anarkiwi.agent.inputs=${key}" \
        --label "io.anarkiwi.agent.built=${EPOCHSECONDS}" "$@" \
        -t "${tag}" -f "${SCRIPT_DIR}/${dockerfile}" "${SCRIPT_DIR}"; then
        rm -rf "${dir}"
        return 1
    fi
    IMAGE=$(<"${dir}/id")
    rm -rf "${dir}"
    [[ ${IMAGE} =~ ^sha256:[a-f0-9]{64}$ ]]
}
