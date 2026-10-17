# syntax=docker/dockerfile:1.7
# Sandbox templates, built and loaded by build.sh. Every version is pinned and recorded in VERSIONS.txt.
#   target pi-base   : sbx shell-docker + Node 24 + pi + pi-claude-bridge + Claude Code + workspace skill
#   target pi-dotnet : pi-base + .NET SDK 8 and 10 + warm NuGet cache

ARG BASE_IMAGE=docker/sandbox-templates:shell-docker@sha256:1560168ac5fb9ce23d413c878349334c5845c07e264cd675d7867f0c78ad1761
ARG NODE_IMAGE=node:24.22.0-trixie-slim
ARG DOTNET8_SDK=8.0.426
ARG DOTNET10_SDK=10.0.402

FROM ${NODE_IMAGE} AS node
FROM mcr.microsoft.com/dotnet/sdk:${DOTNET8_SDK} AS sdk8
FROM mcr.microsoft.com/dotnet/sdk:${DOTNET10_SDK} AS sdk10

FROM ${BASE_IMAGE} AS pi-base
ARG BASE_IMAGE
ARG PI_VERSION=1.3.0
ARG BRIDGE_VERSION=0.9.3
ARG CLAUDE_CODE_VERSION=2.1.292
# The operator's pi packages, pinned to the host's versions (see VERSIONS.txt).
ARG PI_PACKAGES="pi-subagents@0.79.0 context-mode@1.0.169 @juicesharp/rpiv-todo@2.13.9 @danielmarbach/pi-tgrep@0.5.0 pi-web-search@1.7.0"
ARG TGREP_VERSION=1.2.2
ARG SKILLSHARE_VERSION=0.25.13

USER root
# fd: pi's find tool downloads it from GitHub otherwise. tmux: one pi per sandbox, attachable from anywhere.
RUN apt-get update && \
    apt-get install -y --no-install-recommends fd-find tmux && \
    rm -rf /var/lib/apt/lists/* && \
    ln -sf "$(command -v fdfind)" /usr/local/bin/fd

# Node 24 in /usr/local shadows the template's apt Node 22 in /usr/bin (PATH order).
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
    ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx && \
    node --version && npm --version

COPY tmux.conf /etc/tmux.conf
COPY --chmod=755 bin/pi-session bin/web-search /usr/local/bin/

# tgrep backs pi-tgrep's indexed grep; skillshare syncs the operator's read-only-mounted skills source.
ADD --checksum=sha256:e50fe0803779af0b642075d2ee9a1a9882dc6f1bb0243bbfe2e5101131ff74e1 \
    https://github.com/microsoft/tgrep/releases/download/v${TGREP_VERSION}/tgrep-v${TGREP_VERSION}-aarch64-unknown-linux-musl.tar.gz /tmp/tgrep.tgz
ADD --checksum=sha256:19e41c7c38c0f77cdc4f2a351ca7d35b83d8d7a2555efa31869f05f2b804666a \
    https://github.com/runkids/skillshare/releases/download/v${SKILLSHARE_VERSION}/skillshare_${SKILLSHARE_VERSION}_linux_arm64.tar.gz /tmp/skillshare.tgz
RUN tar xzf /tmp/tgrep.tgz -C /usr/local/bin ./tgrep && \
    tar xzf /tmp/skillshare.tgz -C /usr/local/bin skillshare && \
    rm /tmp/tgrep.tgz /tmp/skillshare.tgz && \
    tgrep --version && skillshare version

# pi's TUI calls pi.dev for the latest version; blocked by policy anyway, so don't try.
ENV LANG=C.UTF-8 \
    PI_SKIP_VERSION_CHECK=1 \
    PI_TELEMETRY=0 \
    DISABLE_AUTOUPDATER=1 \
    DISABLE_TELEMETRY=1 \
    DISABLE_ERROR_REPORTING=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1

# The template sets NPM_CONFIG_PREFIX but does not create it; agent must own it so pi install/update work.
RUN mkdir -p /usr/local/share/npm-global && chown -R agent:agent /usr/local/share/npm-global

USER agent
RUN npm install -g "@earendil-works/pi-coding-agent@${PI_VERSION}" "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" && \
    pi --version && claude --version

USER root
RUN ln -sf /usr/local/share/npm-global/bin/pi /usr/local/bin/pi && \
    ln -sf /usr/local/share/npm-global/bin/claude /usr/local/bin/claude

USER agent
COPY --chown=agent:agent pi/settings.json /home/agent/.pi/agent/settings.json
COPY --chown=agent:agent pi/claude-bridge.json pi/web-search.json /home/agent/.pi/agent/
RUN pi install "npm:pi-claude-bridge@${BRIDGE_VERSION}" && \
    for p in ${PI_PACKAGES}; do pi install "npm:$p"; done && \
    pi --list-models claude-bridge | grep -q claude-bridge

COPY --chown=agent:agent skills/ /home/agent/.pi/agent/skills/

LABEL com.docker.sandboxes.start-docker="true" \
      com.docker.sandboxes.flavor="pi-base" \
      com.docker.sandboxes.base="${BASE_IMAGE}"

WORKDIR /home/agent/workspace
CMD ["bash"]


FROM pi-base AS pi-dotnet
USER root
RUN apt-get update && \
    apt-get install -y --no-install-recommends libicu78 && \
    rm -rf /var/lib/apt/lists/*

# Copy 8 first so the newer muxer and hostfxr from 10 win where files overlap.
COPY --from=sdk8 /usr/share/dotnet /usr/share/dotnet
COPY --from=sdk10 /usr/share/dotnet /usr/share/dotnet
RUN ln -sf /usr/share/dotnet/dotnet /usr/local/bin/dotnet

ENV DOTNET_ROOT=/usr/share/dotnet \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1 \
    DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 \
    DOTNET_GENERATE_ASPNET_CERTIFICATE=false \
    NUGET_PACKAGES=/home/agent/.nuget/packages

USER agent
COPY --chown=agent:agent warmup/ /tmp/warmup/
RUN cd /tmp/warmup && dotnet restore SandboxTrial.slnx && \
    rm -rf /tmp/warmup && dotnet --list-sdks

LABEL com.docker.sandboxes.flavor="pi-dotnet"
WORKDIR /home/agent/workspace
CMD ["bash"]
