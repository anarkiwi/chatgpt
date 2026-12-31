#!/usr/bin/env bash
# Run run.sh and entrypoint.sh in a container with docker and the network
# stubbed, checking the hand-off of agent-guards' fleet/builder.py: its options
# reach the session, an image without it adds nothing, nothing is imported from
# the project directory, and the entrypoint seeds the builder.
# Usage: test/builder.sh
# The quoted heredocs are written out as scripts, so nothing expands here.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" != --inside ]]; then
    exec docker run --rm --network none --tmpfs /scratch:mode=1777,exec -v "${ROOT}:/repo:ro" \
        python:3.12-slim bash /repo/test/builder.sh --inside
fi

STEPS=6
step() { printf '[%d/%d] %s\n' "$1" "${STEPS}" "$2"; }
fail() {
    echo "!! $1" >&2
    cat /tmp/run.log >&2 || true
    exit 1
}

groupadd -g 3001 sw
groupadd -g 998 docker
useradd -m -u 3001 -g sw chatgpt
cat >/usr/local/bin/docker <<'STUB'
#!/usr/local/bin/python3
import os, socket, sys

argv = sys.argv[1:]
image = "sha256:" + "f" * 64
if argv[0] == "build":
    assert "--pull" in argv
    label = [a.split("=", 1)[1] for a in argv if a.startswith("io.anarkiwi.agent.")]
    with open("/tmp/labels", "w", encoding="utf-8") as out:
        print(image, *label, file=out)
    with open("/tmp/builds", "a", encoding="utf-8") as out:
        print(argv[argv.index("-t") + 1], file=out)
    with open(argv[argv.index("--iidfile") + 1], "w", encoding="utf-8") as out:
        print(image, file=out)
elif argv[:2] == ["image", "inspect"]:
    if not os.path.exists("/tmp/labels"):
        sys.exit(1)
    print(open("/tmp/labels", encoding="utf-8").read())
elif "cat" in argv:
    if not os.path.exists("/tmp/builder.py"):
        sys.exit("cat: no such file")
    sys.stdout.write(open("/tmp/builder.py", encoding="utf-8").read())
elif argv[:2] == ["run", "-d"]:
    proxy = next(a for a in argv if a.endswith(":/run/proxy")).split(":")[0]
    socket.socket(socket.AF_UNIX).bind(proxy + "/docker.sock")
elif argv[:3] == ["run", "--rm", "-it"]:
    with open("/tmp/session.args", "w", encoding="utf-8") as out:
        out.write("\0".join(argv))
STUB
printf '#!/bin/sh\nexit 7\n' >/usr/local/bin/curl
printf '#!/bin/sh\necho "Mem: 8589934592 8589934592"\n' >/usr/local/bin/free
chmod +x /usr/local/bin/docker /usr/local/bin/curl /usr/local/bin/free
for triple in x86_64-unknown-linux-musl aarch64-unknown-linux-musl; do
    install -D /dev/null "/scratch/tmp/codex-dist/${triple}/1.2.3/codex-package.json"
done
chmod -R a+rwX /scratch
install -d -m 0777 /tmp/project
mkdir /tmp/launcher
cp /repo/{*.sh,Dockerfile.*,.dockerignore,codex-config.toml} /tmp/launcher/
echo 'open("/tmp/imported", "w")' >/tmp/project/json.py

session() {
    rm -f /tmp/session.args
    (cd /tmp/project && runuser -u chatgpt -- env HOME=/home/chatgpt "$@" /tmp/launcher/run.sh) \
        >/tmp/run.log 2>&1 || fail "run.sh $* failed"
    tr '\0' '\n' </tmp/session.args
}
# The options run.sh put on the session, as consecutive lines.
has() { [[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]; }

step 1 "an image without fleet/builder.py adds nothing"
args="$(session)"
home=/home/chatgpt/.codex
for dir in app-server-daemon app-server-control; do
    mount="${home}/containers/codex-$(hostname -s)-project/${dir}:${home}/${dir}"
    has "${args}" $'-v\n'"${mount}" || fail "missing daemon mount: ${mount}"
done
if grep -q BUILDER_STUB <<<"${args}" || grep -qi builder /tmp/run.log; then
    fail "a builder appeared from an image without the script"
fi

cat >/tmp/builder.py <<'STUB'
import json
import sys

options = ["-e", "BUILDER_STUB=" + json.dumps(sys.argv[1:]), "-v", "/a b:/a b:ro"]
sys.stdout.write("".join(option + "\0" for option in options))
STUB

step 2 "its options reach the session"
args="$(session)"
has "${args}" $'-e\nBUILDER_STUB=["args"]\n-v\n/a b:/a b:ro' || fail "options missing: ${args}"
[[ ! -e /tmp/imported ]] || fail "the host python imported from the project directory"

step 3 "AGENT_BUILDER names another builder, or none"
has "$(session AGENT_BUILDER=other)" 'BUILDER_STUB=["args", "other"]' || fail "name not passed"
has "$(session AGENT_BUILDER=)" 'BUILDER_STUB=["args", ""]' || fail "empty name not passed"

step 4 "reuse the immutable image only while its build inputs match"
[[ $(cat /tmp/builds) == codex:local-chatgpt ]] || fail "expected one identity build"
has "${args}" "sha256:$(printf 'f%.0s' {1..64})" || fail "session lost the image ID"
session AGENT_TIMING=1 >/dev/null
grep -q 'image: .* ms' /tmp/run.log || fail "missing phase timings"
session BASE_IMAGE=ubuntu:changed >/dev/null
session BASE_IMAGE=ubuntu:changed AGENT_REBUILD=1 >/dev/null
sed -i 's/ [0-9]*$/ 1/' /tmp/labels
session BASE_IMAGE=ubuntu:changed >/dev/null
[[ $(wc -l </tmp/builds) == 4 ]] || fail "incorrect refresh count"

step 5 "client release and base digest invalidate the image"
for triple in x86_64-unknown-linux-musl aarch64-unknown-linux-musl; do
    install -D /dev/null "/scratch/tmp/codex-dist/${triple}/1.2.4/codex-package.json"
done
session BASE_IMAGE=ubuntu:changed >/dev/null
session BASE_IMAGE=ubuntu:changed AGENT_BASE="base@sha256:$(printf 'a%.0s' {1..64})" >/dev/null
echo '# changed' >>/tmp/launcher/entrypoint.sh
session BASE_IMAGE=ubuntu:changed AGENT_BASE="base@sha256:$(printf 'a%.0s' {1..64})" >/dev/null
[[ $(wc -l </tmp/builds) == 7 ]] || fail "stale image"

step 6 "the entrypoint seeds the builder"
install -d /usr/local/lib/agent-guards/fleet
printf '#!/bin/sh\necho "$@" >/tmp/seeded\n' >/usr/local/lib/agent-guards/fleet/builder.py
chmod +x /usr/local/lib/agent-guards/fleet/builder.py
# The rest of the entrypoint needs the built image, so only its start is run.
runuser -u chatgpt -- env HOME=/home/chatgpt timeout 60 /repo/entrypoint.sh >/tmp/run.log 2>&1 || true
[[ "$(cat /tmp/seeded)" == seed ]] || fail "entrypoint.sh did not seed the builder"
echo ">> builder hand-off ok"
