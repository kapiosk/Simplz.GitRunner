#!/bin/bash
set -euo pipefail

RUNNER_USER=docker
RUNNER_DIR=/home/docker/actions-runner
# Registration files are copied here so they survive the container being
# recreated (new image, redeploy) when this path is a volume.
STATE_DIR=/home/docker/runner-state
STATE_FILES=(.runner .credentials .credentials_rsaparams)
SOCK=/var/run/docker.sock
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"

# If the runner still needs registering and no REG_TOKEN was given, request one
# from the GitHub API with GITHUB_PAT. REPO "owner/repo" registers a repository
# runner, a bare "owner" an organization runner.
fetch_reg_token() {
    [ -f "$RUNNER_DIR/.runner" ] && return 0
    [ -f "$STATE_DIR/.runner" ] && [ "${EPHEMERAL:-false}" != "true" ] && return 0
    [ -n "${REG_TOKEN:-}" ] && return 0
    [ -n "${GITHUB_PAT:-}" ] || return 0
    : "${REPO:?REPO env var required}"

    local scope response
    if [[ "$REPO" == */* ]]; then scope="repos/${REPO}"; else scope="orgs/${REPO}"; fi

    echo "Requesting a registration token for ${REPO}..."
    if ! response=$(curl -sS --fail-with-body -X POST \
            -H "Authorization: Bearer ${GITHUB_PAT}" \
            -H "Accept: application/vnd.github+json" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            "${GITHUB_API_URL}/${scope}/actions/runners/registration-token"); then
        echo "Could not get a registration token: $(jq -r '.message? // .' <<<"$response" 2>/dev/null || echo "$response")" >&2
        echo "Check GITHUB_PAT: it needs Administration read/write on the repo (or Self-hosted runners read/write on the org)." >&2
        exit 1
    fi
    REG_TOKEN=$(jq -r '.token // empty' <<<"$response")
    [ -n "$REG_TOKEN" ] || { echo "GitHub returned no registration token." >&2; exit 1; }
    export REG_TOKEN
}

# --- Phase 1 (root): fetch a registration token if needed, grant the runner
# user access to the host's Docker socket, then drop privileges. The socket's
# GID differs from host to host, so it has to be detected at start-up rather
# than baked into the image.
if [ "$(id -u)" = "0" ]; then
    fetch_reg_token

    # A bind mount may arrive owned by root; the runner user writes to it.
    [ -d "$STATE_DIR" ] && chown "$RUNNER_USER:$RUNNER_USER" "$STATE_DIR"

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
    # GITHUB_PAT is dropped here: jobs run as the runner user and could read it
    # from the environment of any process that still had it.
    exec env -u GITHUB_PAT gosu "$RUNNER_USER" "$0" "$@"
fi

# Started directly as the runner user (no root phase): fetch here instead.
fetch_reg_token
unset GITHUB_PAT

# --- Phase 2 (runner user): register if needed, then run.
: "${REPO:?REPO env var required}"
# Default to the container hostname so multiple runners don't collide
NAME="${NAME:-$(hostname)}"

cd "$RUNNER_DIR"

# Ephemeral runners register fresh every time, so saved state would be stale.
if [ "${EPHEMERAL:-false}" = "true" ]; then
    rm -f "${STATE_FILES[@]/#/$STATE_DIR/}" 2>/dev/null || true
# A recreated container starts unregistered: restore the saved registration.
elif [ ! -f .runner ] && [ -f "$STATE_DIR/.runner" ]; then
    for f in "${STATE_FILES[@]}"; do
        [ -f "$STATE_DIR/$f" ] && cp -p "$STATE_DIR/$f" "$f"
    done
    echo "Restored saved registration from ${STATE_DIR}."
    echo "(If this runner was deleted in GitHub, empty that volume to register again.)"
fi

# Skip re-registration if this container is already configured
# (after `docker restart`, or restored above), since REG_TOKEN is single-use and short-lived
if [ ! -f .runner ]; then
    : "${REG_TOKEN:?set GITHUB_PAT (recommended) or REG_TOKEN to register the runner}"

    CONFIG_ARGS=(--url "https://github.com/${REPO}" --token "${REG_TOKEN}" --name "${NAME}" --unattended --replace)

    [ -n "${LABELS:-}" ]                         && CONFIG_ARGS+=(--labels "${LABELS}")
    [ -n "${RUNNER_GROUP:-}" ]                   && CONFIG_ARGS+=(--runnergroup "${RUNNER_GROUP}")
    [ -n "${WORK_DIR:-}" ]                       && CONFIG_ARGS+=(--work "${WORK_DIR}")
    [ "${EPHEMERAL:-false}" = "true" ]           && CONFIG_ARGS+=(--ephemeral)
    [ "${DISABLE_AUTO_UPDATE:-false}" = "true" ] && CONFIG_ARGS+=(--disableupdate)

    ./config.sh "${CONFIG_ARGS[@]}"

    if [ "${EPHEMERAL:-false}" != "true" ]; then
        if mountpoint -q "$STATE_DIR" && [ -w "$STATE_DIR" ]; then
            for f in "${STATE_FILES[@]}"; do
                [ -f "$f" ] && cp -p "$f" "$STATE_DIR/$f"
            done
            echo "Saved registration to ${STATE_DIR}."
        else
            echo "No volume at ${STATE_DIR}: registration will be lost if the container is recreated."
        fi
    fi
else
    echo "Runner already configured — skipping registration."
fi
unset REG_TOKEN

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
