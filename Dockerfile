# syntax=docker/dockerfile:1
FROM ubuntu:24.04

ARG RUNNER_VERSION="2.339.0"
ARG RUNNER_SHA256="f0838d46be1acab720e7d01fdb60ff7b3b5b6c763c3de9d045aadfcbbb4a1599"
# .NET SDK channel(s) to install, space-separated (e.g. "10.0" or "9.0 10.0").
# 10.0 = current LTS (8.0 is EOL since Nov 2026)
ARG DOTNET_CHANNEL="10.0"
ARG DEBIAN_FRONTEND=noninteractive

# Add a user named docker
RUN useradd -m docker

# Install necessary packages (single apt pass, BuildKit cache mounts, no `apt upgrade`)
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    rm -f /etc/apt/apt.conf.d/docker-clean \
    && apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git jq sudo gnupg gosu \
    build-essential libssl-dev libffi-dev \
    python3 python3-venv python3-dev python3-pip \
    openssh-client

# Install Docker CLI + buildx + compose plugin from Docker's official repo
# (client only — the daemon is the host's, via the mounted socket)
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" \
       > /etc/apt/sources.list.d/docker.list \
    && apt-get update && apt-get install -y --no-install-recommends \
    docker-ce-cli docker-buildx-plugin docker-compose-plugin

# Set up the actions runner (with SHA-256 verification of the tarball)
RUN cd /home/docker && mkdir actions-runner && cd actions-runner \
    && curl -fsSL -o runner.tar.gz "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
    && echo "${RUNNER_SHA256}  runner.tar.gz" | sha256sum --check \
    && tar xzf runner.tar.gz && rm runner.tar.gz

# Install runner dependencies and hand ownership to the docker user
# (.nuget and runner-state are pre-created so named volumes mounted there inherit docker:docker ownership)
RUN mkdir -p /home/docker/.nuget /home/docker/runner-state \
    && chown -R docker:docker /home/docker \
    && /home/docker/actions-runner/bin/installdependencies.sh

# Install the .NET SDK(s) system-wide
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh \
    && for ch in ${DOTNET_CHANNEL}; do \
         bash /tmp/dotnet-install.sh --channel "$ch" --install-dir /usr/share/dotnet; \
       done \
    && rm /tmp/dotnet-install.sh

# Optional: workload for Blazor WebAssembly AOT compilation (uncomment if needed)
# RUN /usr/share/dotnet/dotnet workload install wasm-tools

# .NET ergonomics for CI: no telemetry/first-run noise, faster restores
ENV DOTNET_ROOT=/usr/share/dotnet \
    PATH="/usr/share/dotnet:/home/docker/.dotnet/tools:${PATH}" \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1 \
    DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 \
    NUGET_XMLDOC_MODE=skip

# Copy the start script and make it executable
COPY --chmod=+x start.sh /start.sh

# Switch to docker user
USER docker

# Pre-install common .NET global tools for CI (per-user into ~/.dotnet/tools, already on PATH).
# Trim this list to what your pipelines actually use.
RUN dotnet tool install -g dotnet-coverage \
    && dotnet tool install -g dotnet-reportgenerator-globaltool \
    && dotnet tool install -g dotnet-ef

# The entrypoint starts as root only to match the host's Docker socket GID,
# then drops to the docker user with gosu before registering or running jobs.
USER root

# Define the entrypoint
ENTRYPOINT ["/start.sh"]
