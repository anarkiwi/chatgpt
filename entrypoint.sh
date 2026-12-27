#!/usr/bin/env bash
# Prepare the session's ~/.codex, /tmp, venv and devices, then exec codex.
set -euo pipefail

# codex is exec'd directly rather than from a login shell, so the image's
# profile.d umask never runs: set it here so writes stay group-writable.
umask 002

# The builder run.sh passed in, written where buildx reads it.
BUILDER=/usr/local/lib/agent-guards/fleet/builder.py
if [[ -x "${BUILDER}" ]]; then
    "${BUILDER}" seed
fi

# ~/.codex is the identity's own, mounted from the host: Codex creates, renames
# and deletes files there (auth.json among them), so only the whole directory
# persists reliably. The global AGENTS.md is the image's, refreshed each start.
CODEX_DIR="${HOME}/.codex"
install -m 0644 /usr/local/share/agent-guards/codex/AGENTS.md "${CODEX_DIR}/AGENTS.md"

# Codex asks before trusting a project and looks a project up by its exact
# directory or git root, never an ancestor, so both are trusted here per
# session, each table added once to the persistent config. jq quotes each path
# as a JSON string, which is a valid TOML string.
PROJECTS=("$(realpath "${AGENT_PROJECT_DIR:-${PWD}}")")
if ROOT="$(git -C "${PROJECTS[0]}" rev-parse --show-toplevel 2>/dev/null)" &&
    [[ "${ROOT}" != "${PROJECTS[0]}" ]]; then
    PROJECTS+=("${ROOT}")
fi
CONFIG="${CODEX_DIR}/config.toml"
touch "${CONFIG}"
for project in "${PROJECTS[@]}"; do
    TABLE="[projects.$(jq -n --arg p "${project}" '$p')]"
    if ! grep -qxF "${TABLE}" "${CONFIG}"; then
        printf '\n%s\ntrust_level = "trusted"\n' "${TABLE}" >>"${CONFIG}"
    fi
done

# /tmp is a host mount so the session's working files are visible from
# outside; empty it so only the live session's state is present, keeping the
# venv. sudo covers root-owned leftovers.
sudo find /tmp -mindepth 1 -maxdepth 1 ! -name venv -exec rm -rf {} +

# The venv persists inside the /tmp mount: recreate it whenever its
# interpreter does not run, then activate it.
VENV="/tmp/venv"
if ! "${VENV}/bin/python" -c '' 2>/dev/null; then
    python3 -m venv --clear "${VENV}"
fi
# shellcheck disable=SC1091
source "${VENV}/bin/activate"
if ! python -c 'import numpy, scipy, sklearn, setuptools, wheel, pylint, pysayme' 2>/dev/null; then
    pip install --quiet setuptools wheel numpy scipy scikit-learn pylint pysayme
fi

# Userspace tooling for whichever host devices are visible (a --privileged host
# config passes the host's /dev), then open up their permissions.
declare -A DEVICE_PACKAGES=(
    [/dev/snd]=alsa-utils
    [/dev/video0]=v4l-utils
    [/dev/bus/usb]=usbutils
)
DEVICE_PKGS=()
for dev in "${!DEVICE_PACKAGES[@]}"; do
    [[ -e "${dev}" ]] && DEVICE_PKGS+=("${DEVICE_PACKAGES[${dev}]}")
done
if [[ ${#DEVICE_PKGS[@]} -gt 0 ]]; then
    sudo apt-get install -y --no-install-recommends "${DEVICE_PKGS[@]}"
fi
for dev in /dev/snd /dev/video0 /dev/ttyACM* /dev/bus/usb; do
    if [[ -e "${dev}" ]]; then
        sudo chmod -R a+rw "${dev}"
    fi
done

exec codex "$@"
