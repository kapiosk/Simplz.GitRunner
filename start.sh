#!/bin/bash
set -euo pipefail

RUNNER_USER=docker
SOCK=/var/run/docker.sock

# --- Phase 1 (root): grant the runner user access to the host's Docker socket,
# then drop privileges. The socket's GID differs from host to host, so it has to
# be detected at start-up rather than baked into the image.
if [ "$(id -u)" = "0" ]; then
    if [ -S "$SOCK" ]; then
        SOCK_GID=$(stat -c '%g' "$SOCK")
        SOCK_GROUP=$(getent group "$SOCK_GID" | cut -d: -f1 || true)
        if [ -z "$SOCK_GROUP" ]; then
            SOCK_GROUP=docker-host
            groupadd -g "$SOCK_GID" "$SOCK_GROUP"
        fi
        usermod -aG "$SOCK_GROUP" "$RUNNER_USER"
        echo "Docker socket: GID ${SOCK_GID} (${SOCK_GROUP}) granted to ${RUNNER_USER}."
    else
        echo "No Docker socket at ${SOCK} — jobs will not be able to use Docker."
    fi
    # gosu re-reads group membership, so the new group applies to the runner.
    exec gosu "$RUNNER_USER" "$0" "$@"
fi

# --- Phase 2 (runner user): register if needed, then run.
: "${REPO:?REPO env var required}"
# Default to the container hostname so multiple runners don't collide
NAME="${NAME:-$(hostname)}"

cd /home/docker/actions-runner

# Skip re-registration if this container is already configured
# (e.g. after `docker restart`), since REG_TOKEN is single-use and short-lived
if [ ! -f .runner ]; then
    : "${REG_TOKEN:?REG_TOKEN env var required for first registration}"

    CONFIG_ARGS=(--url "https://github.com/${REPO}" --token "${REG_TOKEN}" --name "${NAME}" --unattended --replace)

    [ -n "${LABELS:-}" ]                         && CONFIG_ARGS+=(--labels "${LABELS}")
    [ -n "${RUNNER_GROUP:-}" ]                   && CONFIG_ARGS+=(--runnergroup "${RUNNER_GROUP}")
    [ -n "${WORK_DIR:-}" ]                       && CONFIG_ARGS+=(--work "${WORK_DIR}")
    [ "${EPHEMERAL:-false}" = "true" ]           && CONFIG_ARGS+=(--ephemeral)
    [ "${DISABLE_AUTO_UPDATE:-false}" = "true" ] && CONFIG_ARGS+=(--disableupdate)

    ./config.sh "${CONFIG_ARGS[@]}"
else
    echo "Runner already configured — skipping registration."
fi

# On stop, shut the listener down gracefully but keep the registration, so the
# container can come back after `docker stop`/`restart` without a new token.
# (A runner that's gone for good shows as offline in GitHub; remove it there,
# or re-register under the same NAME — --replace takes over the old entry.)
./run.sh &
RUN_PID=$!

shutdown() {
    echo "Stopping runner..."
    kill -INT "$RUN_PID" 2>/dev/null || true
    wait "$RUN_PID" || true
    exit 0
}
trap shutdown INT TERM

wait "$RUN_PID"
