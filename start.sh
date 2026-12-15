#!/bin/bash
set -euo pipefail

: "${REPO:?REPO env var required}"
: "${REG_TOKEN:?REG_TOKEN env var required}"
# Default to the container hostname so multiple runners don't collide
NAME="${NAME:-$(hostname)}"

if [ -S /var/run/docker.sock ]; then
    DOCKER_GID=$(stat -c '%g' /var/run/docker.sock)
    sudo groupmod -g "$DOCKER_GID" docker 2>/dev/null || true
fi

cd /home/docker/actions-runner || exit

CONFIG_ARGS=(--url "https://github.com/${REPO}" --token "${REG_TOKEN}" --name "${NAME}" --unattended --replace)

[ -n "${LABELS:-}" ]                       && CONFIG_ARGS+=(--labels "${LABELS}")
[ -n "${RUNNER_GROUP:-}" ]                 && CONFIG_ARGS+=(--runnergroup "${RUNNER_GROUP}")
[ -n "${WORK_DIR:-}" ]                     && CONFIG_ARGS+=(--work "${WORK_DIR}")
[ "${EPHEMERAL:-false}" = "true" ]         && CONFIG_ARGS+=(--ephemeral)
[ "${DISABLE_AUTO_UPDATE:-false}" = "true" ] && CONFIG_ARGS+=(--disableupdate)

# Skip re-registration if this container is already configured
# (e.g. after `docker restart`), since REG_TOKEN is single-use and short-lived
if [ ! -f .runner ]; then
    ./config.sh "${CONFIG_ARGS[@]}"
else
    echo "Runner already configured — skipping registration."
fi

cleanup() {
  echo "Removing runner..."
  ./config.sh remove --unattended --token "${REG_TOKEN}" || true
}

trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

./run.sh & wait $!
