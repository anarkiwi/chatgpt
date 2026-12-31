#!/usr/bin/env bash
# Build and run the Codex CLI interactively in a container that *is* the
# invoking user: one of the agent identities in CHATGPT_USERS ("chatgpt" by
# default), whose UID/GID and home directory path carry into the container
# unchanged.
# /scratch, apt/pip proxy config and the identity's ~/.ssh, ~/.config/gh and
# ~/.gitconfig are mounted in, and docker is reached through a proxy that keeps
# the containers a session starts from binding /home (see DOCKER PROXY below).
# The identity's ~/.codex (ChatGPT login, sessions, history) is mounted
# read-write, as a native install would keep it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/launcher.sh"

# Only the agent identities qualify: they exist with the same UID/GID on every
# host, in the shared "sw" group, so keys, credentials and file ownership
# follow the account.
CONTAINER_USER="$(id -un)"
CHATGPT_USERS="${CHATGPT_USERS:-chatgpt claude ansible}"
if [[ " ${CHATGPT_USERS} " != *" ${CONTAINER_USER} "* ]]; then
    echo "!! run.sh must run as one of: ${CHATGPT_USERS}, not ${CONTAINER_USER}" >&2
    exit 1
fi
CONTAINER_UID="$(id -u)"
# The identity's own home, whatever HOME a sudo left behind: every mount below
# is under it, and none may land in the invoking user's home.
HOME="$(getent passwd "${CONTAINER_USER}" | cut -d: -f6)"
export HOME
CONTAINER_GID="$(getent group sw | cut -d: -f3)"

IMAGE="${IMAGE:-codex:local-${CONTAINER_USER}}"
DOCKER_GID="$(getent group docker | cut -d: -f3)"

# The packaged codex CLI (bin/, codex-package.json, resources) is cached on the
# shared /scratch mount, keyed by platform and version, and handed to the build
# as a named context, so the first host to see a release fetches it and the rest
# copy it over the LAN. The package, not the bare binary, is what the Codex
# background daemon installs itself from.
CODEX_RELEASES=https://api.github.com/repos/openai/codex/releases
case "$(uname -m)" in
x86_64) CODEX_TRIPLE=x86_64-unknown-linux-musl ;;
aarch64) CODEX_TRIPLE=aarch64-unknown-linux-musl ;;
*)
    echo "!! unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac
CODEX_DIST=/scratch/tmp/codex-dist
CODEX_CACHE="${CODEX_DIST}/${CODEX_TRIPLE}"
# Cached releases retained, so an offline host or one on an older image finds
# something to fall back to without the cache growing without bound.
CODEX_KEEP=5
for CACHE_DIR in "${CODEX_DIST}" "${CODEX_CACHE}"; do
    mkdir -p "${CACHE_DIR}"
    # Group-writable and setgid whichever identity creates it; failure means
    # the other identity owns it, in which case it is already correct.
    chgrp sw "${CACHE_DIR}" 2>/dev/null || true
    chmod g+ws "${CACHE_DIR}" 2>/dev/null || true
done

# One API call yields the latest tag and the asset's published sha256 digest.
ASSET="codex-package-${CODEX_TRIPLE}.tar.gz"
RELEASE="$(curl -fsSL --max-time 10 "${CODEX_RELEASES}/latest" 2>/dev/null |
    python3 -I -c '
import json, sys
release = json.load(sys.stdin)
digest = next(a.get("digest") or "" for a in release["assets"] if a["name"] == sys.argv[1])
print(release["tag_name"].removeprefix("rust-v"), digest.removeprefix("sha256:"))
' "${ASSET}" 2>/dev/null || true)"
read -r CODEX_VERSION CODEX_SHA <<<"${RELEASE:-}" || true
if [[ ! "${CODEX_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    # Unreachable or unparseable: fall back to the newest cached release.
    shopt -s nullglob
    CACHED=("${CODEX_CACHE}"/*/codex-package.json)
    shopt -u nullglob
    if [[ ${#CACHED[@]} -eq 0 ]]; then
        echo "!! ${CODEX_RELEASES} unreachable and ${CODEX_CACHE} is empty" >&2
        exit 1
    fi
    CODEX_VERSION="$(printf '%s\n' "${CACHED[@]%/codex-package.json}" | sed 's|.*/||' | sort -V | tail -1)"
    echo "?? version check failed, using cached codex ${CODEX_VERSION}" >&2
fi

if [[ ! -f "${CODEX_CACHE}/${CODEX_VERSION}/codex-package.json" ]]; then
    if [[ ! "${CODEX_SHA:-}" =~ ^[a-f0-9]{64}$ ]]; then
        echo "!! no sha256 digest published for ${ASSET} in codex ${CODEX_VERSION}" >&2
        exit 1
    fi
    LOCK="${CODEX_DIST}/.lock"
    [[ -f "${LOCK}" ]] || install -m 0664 /dev/null "${LOCK}"
    # flock so hosts starting together fetch once between them; the test is
    # repeated inside because the winner populates the cache while others wait.
    (
        flock 9
        if [[ ! -f "${CODEX_CACHE}/${CODEX_VERSION}/codex-package.json" ]]; then
            echo ">> fetching codex ${CODEX_VERSION} (${CODEX_TRIPLE})" >&2
            # Staged in a dot-directory and renamed only once verified, so no
            # host ever sees a version directory holding a partial package.
            STAGE="${CODEX_CACHE}/.stage.$$"
            trap 'rm -rf "${STAGE}"' EXIT
            mkdir -p "${STAGE}"
            curl -fSL --retry 3 --progress-bar -o "${STAGE}/${ASSET}" \
                "https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/${ASSET}"
            echo "${CODEX_SHA}  ${STAGE}/${ASSET}" | sha256sum -c - >/dev/null
            tar -xzf "${STAGE}/${ASSET}" -C "${STAGE}"
            rm "${STAGE}/${ASSET}"
            printf '%s\n' "${CODEX_SHA}" >"${STAGE}/.archive-sha256"
            chmod 2775 "${STAGE}"
            rm -rf "${CODEX_CACHE:?}/${CODEX_VERSION}"
            mv "${STAGE}" "${CODEX_CACHE}/${CODEX_VERSION}"

            # Prune under the lock, only when a new version lands, so a prune
            # never races a fetch or a build copying an older version.
            shopt -s nullglob
            CACHED=("${CODEX_CACHE}"/*/codex-package.json)
            shopt -u nullglob
            printf '%s\n' "${CACHED[@]%/codex-package.json}" | sed 's|.*/||' | sort -V |
                head -n "-${CODEX_KEEP}" |
                while read -r stale; do
                    if [[ -n "${stale}" ]]; then
                        rm -rf "${CODEX_CACHE:?}/${stale}"
                    fi
                done
            for dir in "${CODEX_CACHE}"/*/; do
                if [[ ! -f "${dir}codex-package.json" ]]; then
                    rm -rf "${dir:?}"
                fi
            done
        fi
    ) 9>"${LOCK}"
fi

PACKAGE="${CODEX_CACHE}/${CODEX_VERSION}"
ARCHIVE_SHA=''
if [[ -f "${PACKAGE}/.archive-sha256" ]]; then
    ARCHIVE_SHA=$(<"${PACKAGE}/.archive-sha256")
    if [[ -n ${CODEX_SHA:-} && ${CODEX_SHA} != "${ARCHIVE_SHA}" ]]; then
        echo "!! published digest changed for codex ${CODEX_VERSION}" >&2
        exit 1
    fi
fi
agent_phase release

HOST="$(hostname -s)"
REPO_NAME="$(basename "$(pwd)")"

# codex-<host>-<dir>: the prefix keeps these apart from everything else on a
# host's docker ps, including the containers a session starts.
NAME="codex-${HOST}-${REPO_NAME}"

# The terminal's title is the container name, written here and nowhere else:
# the client's own title updates are switched off in the image, so a window
# always says which container it holds, and "(exited)" once it is gone.
set_title() {
    if [[ -t 1 ]]; then
        printf '\033]0;%s\007' "$1"
    fi
}
set_title "${NAME}"

# Resource caps, overridable per host: threads count against --pids-limit, so
# it scales with cores; memory defaults to host RAM less 1G of headroom.
PIDS_LIMIT="${PIDS_LIMIT:-$(($(nproc) * 128 > 4096 ? $(nproc) * 128 : 4096))}"
HOST_MEM_BYTES="$(free -b | awk '/^Mem:/{print $2}')"
MEMORY_LIMIT="${MEMORY_LIMIT:-$(((HOST_MEM_BYTES - 1073741824) / 1048576))m}"

DNS_SEARCH="${DNS_SEARCH:-finf}"
FLEET_INVENTORY="${FLEET_INVENTORY:-/scratch/claude/anarkiwi/infra/finf-ansible/inventory/hosts.yml}"
FLEET_GROUP="${FLEET_GROUP:-all}"
BASE_IMAGE="${BASE_IMAGE:-ubuntu:24.04}"

# Host-specific docker flags (--privileged, --gpus) and overrides of the
# variables above live in hosts/<hostname>.sh, opt-in per host.
HOST_DOCKER_ARGS=()
HOST_CONFIG="${SCRIPT_DIR}/hosts/${HOST}.sh"
if [[ -f "${HOST_CONFIG}" ]]; then
    # shellcheck disable=SC1090
    source "${HOST_CONFIG}"
fi

AGENT_BASE=${AGENT_BASE:-agent-base}
if [[ ${AGENT_BASE} != agent-base && ! ${AGENT_BASE} =~ ^[^[:space:]]+@sha256:[a-f0-9]{64}$ ]]; then
    echo "!! AGENT_BASE must be pinned by sha256 digest" >&2
    exit 1
fi
# shellcheck disable=SC2034  # read by launcher.sh
IMAGE_FILES=(.dockerignore entrypoint.sh overlay.sh codex-config.toml)
agent_image "${IMAGE}" Dockerfile.codex "${CODEX_TRIPLE}/${CODEX_VERSION}/${ARCHIVE_SHA}" \
    --build-arg "AGENT_BASE=${AGENT_BASE}" \
    --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
    --build-arg "CONTAINER_USER=${CONTAINER_USER}" \
    --build-arg "UID=${CONTAINER_UID}" \
    --build-arg "GID=${CONTAINER_GID}" \
    --build-arg "DOCKER_GID=${DOCKER_GID}" \
    --build-arg "HOME_DIR=${HOME}" \
    --build-context "codex-dist=${PACKAGE}"
agent_phase image

# BUILDER: the identity's remote buildx builder (AGENT_BUILDER, default
# finf-build) as docker run options, from agent-guards' fleet/builder.py in the
# image just built; none where the identity has no such builder. -I keeps the
# host's python from importing out of the project directory.
BUILDER_ARGS=()
mapfile -d '' BUILDER_ARGS < <(
    docker run --rm --network none --entrypoint cat "${IMAGE}" \
        /usr/local/lib/agent-guards/fleet/builder.py 2>/dev/null |
        python3 -I - args ${AGENT_BUILDER+"${AGENT_BUILDER}"})

agent_phase builder

# Host-side /tmp per container name, emptied by the entrypoint at startup.
CONTAINER_DIR="/scratch/tmp/${NAME}"
if [[ ! -d "${CONTAINER_DIR}" ]]; then
    mkdir -p "${CONTAINER_DIR}"
    chgrp sw "${CONTAINER_DIR}"
    chmod g+w "${CONTAINER_DIR}"
fi

# Host keys: GitHub's and the ansible inventory's, rebuilt by the shared
# known_hosts.py in the image into ~/.ssh/fleet, mounted read-only at
# /etc/ssh/fleet. Only the first run waits for the scan.
FLEET_DIR="${HOME}/.ssh/fleet"
install -d -m 0700 "${HOME}/.ssh"
install -d -m 0700 "${FLEET_DIR}"
if [[ -r "${FLEET_INVENTORY}" ]]; then
    SCAN=(docker run --rm --entrypoint python3 --dns-search "${DNS_SEARCH}"
        -v "$(dirname "${FLEET_INVENTORY}"):/fleet/inventory:ro"
        -v "${FLEET_DIR}:/fleet/out"
        "${IMAGE}" /usr/local/lib/agent-guards/fleet/known_hosts.py
        "/fleet/inventory/$(basename "${FLEET_INVENTORY}")" /fleet/out
        --group "${FLEET_GROUP}" --domain "${DNS_SEARCH}")
    if [[ -s "${FLEET_DIR}/known_hosts" ]]; then
        setsid "${SCAN[@]}" </dev/null >"${FLEET_DIR}/scan.log" 2>&1 &
    else
        "${SCAN[@]}" </dev/null || echo "?? fleet host key scan failed" >&2
    fi
else
    echo "?? ${FLEET_INVENTORY} unreadable, keeping ${FLEET_DIR}" >&2
fi

# ~/.codex holds the ChatGPT login, which belongs to the identity on this
# host: its refresh token rotates, so sharing one across hosts or identities
# invalidates it. The whole directory is mounted because Codex deletes and
# recreates auth.json there. It must exist before docker sees it, or docker
# creates it root-owned. A login left in the old ~/.codex-auth is moved in.
CODEX_DIR="${HOME}/.codex"
install -d -m 0700 "${CODEX_DIR}"
agent_daemon_mounts "${CODEX_DIR}" "${CODEX_DIR}" "${NAME}"
if [[ -f "${HOME}/.codex-auth/auth.json" && ! -e "${CODEX_DIR}/auth.json" ]]; then
    mv "${HOME}/.codex-auth/auth.json" "${CODEX_DIR}/auth.json"
fi
rm -rf "${HOME}/.codex-auth"

# A missing bind source becomes a root-owned directory on the host, which for
# ~/.gitconfig breaks every git call for the account: create the gh config
# directory, and mount ~/.gitconfig only when it is a file.
install -d -m 0700 "${HOME}/.config" "${HOME}/.config/gh"
GITCONFIG_MOUNT=()
if [[ -f "${HOME}/.gitconfig" ]]; then
    GITCONFIG_MOUNT=(-v "${HOME}/.gitconfig:${HOME}/.gitconfig:ro")
else
    echo "?? ${HOME}/.gitconfig is not a file, so git in the session has no identity" >&2
fi

APT_PROXY_MOUNTS=()
while IFS= read -r -d '' path; do
    APT_PROXY_MOUNTS+=(-v "${path}:${path}:ro")
done < <(find /etc/apt/apt.conf.d -maxdepth 1 -iname '*proxy*' -print0 2>/dev/null)
if [[ -f /etc/apt/apt.conf ]]; then
    APT_PROXY_MOUNTS+=(-v /etc/apt/apt.conf:/etc/apt/apt.conf:ro)
fi

agent_phase mounts

# DOCKER PROXY: the session sees only a socket-proxy whose bind-mount allowlist
# covers the host filesystem except DENY, expanded only along the ancestors of
# a denied path since the proxy matches binds by prefix. ~/.ssh is re-allowed
# so tools can hand the identity's keys to their own containers.
DENY=(/home /root /proc /var/run /run/docker.sock
    "$(realpath "${HOME}")" "$(realpath /var/run/docker.sock)")
bind_allow() {
    local child deny
    while IFS= read -r -d '' child; do
        for deny in "${DENY[@]}"; do
            [[ "${child}" == "${deny}" ]] && continue 2
        done
        for deny in "${DENY[@]}"; do
            if [[ "${deny}" == "${child}/"* ]]; then
                bind_allow "${child}"
                continue 2
            fi
        done
        printf '%s\n' "${child}"
    done < <(find "$1" -mindepth 1 -maxdepth 1 -print0)
}
PROXY_IMAGE="$(awk '/^FROM/{print $2}' "${SCRIPT_DIR}/Dockerfile.docker-proxy")"
PROXY_NAME="${NAME}.docker"
PROXY_DIR="$(mktemp -d)"
docker rm -f "${PROXY_NAME}" >/dev/null 2>&1 || true
trap 'docker rm -f "${PROXY_NAME}" >/dev/null 2>&1; rm -rf "${PROXY_DIR}"' EXIT
docker run -d --name "${PROXY_NAME}" \
    --user "${CONTAINER_UID}:${DOCKER_GID}" \
    --read-only --cap-drop ALL --security-opt no-new-privileges --network none \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "${PROXY_DIR}:/run/proxy" \
    "${PROXY_IMAGE}" \
    -proxysocketendpoint=/run/proxy/docker.sock \
    -proxysocketendpointfilemode=0600 \
    "-allowbindmountfrom=$(bind_allow / | paste -sd,),$(realpath "${HOME}")/.ssh" \
    '-allowGET=.*' '-allowHEAD=.*' '-allowPOST=.*' '-allowPUT=.*' '-allowDELETE=.*' \
    >/dev/null
for _ in {1..100}; do
    [[ -S "${PROXY_DIR}/docker.sock" ]] && break
    sleep 0.1
done
if [[ ! -S "${PROXY_DIR}/docker.sock" ]]; then
    echo "!! docker proxy did not start:" >&2
    docker logs "${PROXY_NAME}" >&2 || true
    exit 1
fi

agent_phase proxy

# --init reaps orphaned grandchildren; not exec'd, so the trap above stops the
# docker proxy once the session ends. AGENT_PROJECT_DIR tells the guards which
# repo the session belongs to, since Codex has no CLAUDE_PROJECT_DIR.
STATUS=0
docker run --rm -it \
    --name "${NAME}" \
    --init \
    --pids-limit "${PIDS_LIMIT}" \
    --memory "${MEMORY_LIMIT}" \
    --dns-search "${DNS_SEARCH}" \
    "${HOST_DOCKER_ARGS[@]}" \
    "${BUILDER_ARGS[@]}" \
    -e "AGENT_TIMING=${AGENT_TIMING:-0}" \
    -e "AGENT_PROJECT_DIR=$(pwd)" \
    -v "/scratch/tmp/${NAME}:/tmp" \
    -v /scratch:/scratch \
    -v "${PROXY_DIR}:/run/docker-proxy" \
    -v /etc/pip.conf:/etc/pip.conf:ro \
    "${APT_PROXY_MOUNTS[@]}" \
    -v "${CODEX_DIR}:${CODEX_DIR}" \
    "${DAEMON_MOUNTS[@]}" \
    -v "${HOME}/.ssh:${HOME}/.ssh:ro" \
    -v "${FLEET_DIR}:/etc/ssh/fleet:ro" \
    -v "${HOME}/.config/gh:${HOME}/.config/gh" \
    "${GITCONFIG_MOUNT[@]}" \
    -w "$(pwd)" \
    "${IMAGE}" "$@" || STATUS=$?
set_title "${NAME} (exited)"
exit "${STATUS}"
