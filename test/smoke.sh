#!/usr/bin/env bash
# Build the image from a verified codex release and check, without a ChatGPT
# login, that the guards, hook config, directives and project trust are in
# place and that Codex loads them.
# Usage: test/smoke.sh [image-tag]
# AGENT_GUARDS_IMAGE=<local image> builds against that image in place of the
# pinned agent-guards release, to test an unreleased one.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${1:-codex:smoke}"
OUT="${REPO}/test/out"
mkdir -p "${OUT}/dist" "${OUT}/proj"

step() { printf '[%d/%d] %s\n' "$1" 9 "$2" >&2; }

step 1 "resolve the latest codex release"
TRIPLE=x86_64-unknown-linux-musl
ASSET="codex-package-${TRIPLE}.tar.gz"
api_headers=()
if [[ -n ${GH_TOKEN:-} ]]; then api_headers=(-H "Authorization: Bearer ${GH_TOKEN}"); fi
read -r VERSION SHA < <(curl -fsS "${api_headers[@]}" https://api.github.com/repos/openai/codex/releases/latest |
    python3 -c '
import json, sys
release = json.load(sys.stdin)
digest = next(a["digest"] for a in release["assets"] if a["name"] == sys.argv[1])
print(release["tag_name"].removeprefix("rust-v"), digest.removeprefix("sha256:"))
' "${ASSET}")

step 2 "fetch and verify codex ${VERSION}"
if [[ ! -x "${OUT}/dist/bin/codex" || "$("${OUT}/dist/bin/codex" --version)" != *" ${VERSION}" ]]; then
    curl -fSL --retry 3 --progress-bar -o "${OUT}/${ASSET}" \
        "https://github.com/openai/codex/releases/download/rust-v${VERSION}/${ASSET}"
    echo "${SHA}  ${OUT}/${ASSET}" | sha256sum -c - >/dev/null
    rm -rf "${OUT}/dist" && mkdir -p "${OUT}/dist"
    tar -xzf "${OUT}/${ASSET}" -C "${OUT}/dist"
    rm "${OUT}/${ASSET}"
fi

step 3 "build ${IMAGE}"
GUARDS_OVERRIDE=()
if [[ -n "${AGENT_GUARDS_IMAGE:-}" ]]; then
    PINNED="$(awk '/^FROM ghcr.io\/anarkiwi\/agent-guards:/{print $2}' "${REPO}/Dockerfile.codex")"
    GUARDS_OVERRIDE=(--build-context "${PINNED}=docker-image://${AGENT_GUARDS_IMAGE}")
fi
docker build --build-arg "UID=$(id -u)" --build-arg "GID=$(id -g)" \
    --build-context "codex-dist=${OUT}/dist" "${GUARDS_OVERRIDE[@]}" \
    -t "${IMAGE}" -f "${REPO}/Dockerfile.codex" "${REPO}"

step 4 "check the installed files"
docker run --rm --entrypoint bash "${IMAGE}" -c '
set -e
for tool in codex aplay v4l2-ctl lsusb; do command -v "$tool"; done
test -x /usr/local/bin/pr-wait
agent-wait --help >/dev/null
agent-wait list >/dev/null
/usr/bin/python3 -c "import yaml"
test -x /usr/local/lib/agent-guards/wait_guard.py
test -f /usr/local/lib/agent-guards/commits.py
jq -e ".hooks.PreToolUse | length > 0" /etc/codex/hooks.json >/dev/null
jq -e "[.hooks.PreToolUse[].matcher] | index(\"apply_patch\")" /etc/codex/hooks.json >/dev/null
grep -q "never work in main" /usr/local/share/agent-guards/codex/AGENTS.md
grep -qx "terminal_title = \\[\\]" /etc/codex/config.toml
'

docker run --rm --network none --entrypoint bash "${IMAGE}" -c '
set -eu
source /usr/local/bin/overlay.sh
test "$VIRTUAL_ENV" = /tmp/venv
test ! -w /opt/agent-venv
python -c "import numpy, scipy, sklearn, setuptools, wheel, pylint, pysayme"
pylint --version
pip install --no-index --force-reinstall /usr/share/python-wheels/pip-*.whl
source /usr/local/bin/overlay.sh
python -c "import pip; assert pip.__file__.startswith(\"/tmp/venv/\")"
'

step 5 "deny a commit of unformatted Python through the codex hooks and the git hook"
docker run --rm --entrypoint bash "${IMAGE}" -c '
set -e
cd "$(mktemp -d)" && git init -q && git config user.email t@t && git config user.name t
printf "x  =  1\n" > a.py && git add a.py
cmd="$(jq -r "[.hooks.PreToolUse[] | select(.matcher == \"Bash\") | .hooks[].command] | .[]" /etc/codex/hooks.json)"
payload="$(jq -nc --arg cwd "$PWD" "{session_id:\"s\", turn_id:\"t\", transcript_path:null, cwd:\$cwd,
    hook_event_name:\"PreToolUse\", model:\"m\", permission_mode:\"bypassPermissions\",
    tool_name:\"Bash\", tool_input:{command:\"git commit -m x\"}, tool_use_id:\"u\"}")"
denied=0
for hook in ${cmd}; do
    if "${hook}" <<<"${payload}" | jq -e ".hookSpecificOutput.permissionDecision == \"deny\"" >/dev/null; then
        denied=1
    fi
done
test "${denied}" = 1
! git commit -qm x 2>/dev/null
black -q a.py 2>/dev/null || printf "x = 1\n" > a.py
git add a.py && git commit -qm x
'

step 6 "codex doctor loads the config and hooks"
docker run --rm --entrypoint codex "${IMAGE}" doctor --json >"${OUT}/doctor.json" || true
jq -e '.checks["config.load"].status == "ok"' "${OUT}/doctor.json" >/dev/null

step 7 "the model sees the global AGENTS.md and a project's CLAUDE.md"
rm -rf "${OUT}/proj" && mkdir -p "${OUT}/proj"
git -C "${OUT}/proj" init -q
echo "PROJECT-CLAUDE-MARKER" >"${OUT}/proj/CLAUDE.md"
docker run --rm -e "AGENT_PROJECT_DIR=/proj" -v "${OUT}/proj:/proj" -w /proj \
    "${IMAGE}" debug prompt-input hi >"${OUT}/prompt.json"
grep -q "never work in main" "${OUT}/prompt.json"
grep -q "PROJECT-CLAUDE-MARKER" "${OUT}/prompt.json"

step 8 "a login in the mounted ~/.codex survives fresh containers, logout and re-login"
CODEX_HOME_DIR="${OUT}/codex-home"
rm -rf "${CODEX_HOME_DIR}" && mkdir -p "${CODEX_HOME_DIR}"
codex_run() {
    docker run --rm -i -e AGENT_PROJECT_DIR=/proj -v "${OUT}/proj:/proj" -w /proj \
        -v "${CODEX_HOME_DIR}:/home/claude/.codex" "${IMAGE}" "$@"
}
echo sk-smoke | codex_run login --with-api-key >/dev/null
codex_run login status >/dev/null
codex_run logout >/dev/null
if codex_run login status >/dev/null 2>&1; then
    echo "smoke: still logged in after logout" >&2
    exit 1
fi
echo sk-smoke | codex_run login --with-api-key >/dev/null
codex_run login status >/dev/null
test -f "${CODEX_HOME_DIR}/auth.json" && test ! -L "${CODEX_HOME_DIR}/auth.json"
grep -q "never work in main" "${CODEX_HOME_DIR}/AGENTS.md"

step 9 "the background daemon installs from the packaged CLI and starts"
docker run --rm -e AGENT_PROJECT_DIR=/proj -v "${OUT}/proj:/proj" -w /proj \
    -v "${CODEX_HOME_DIR}:/home/claude/.codex" --entrypoint bash "${IMAGE}" -c '
set -e
codex app-server daemon start >/dev/null
codex app-server daemon version | jq -e ".status == \"running\"" >/dev/null
'
test -x "${CODEX_HOME_DIR}/packages/app-server-daemon/releases/${VERSION}-${TRIPLE}/bin/codex"
echo "smoke: ok" >&2
