FROM debian:bookworm-slim AS base

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl sudo ca-certificates jq python3 \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -m -s /bin/bash agent \
    && echo "agent ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/agent \
    && chmod 0440 /etc/sudoers.d/agent \
    && mkdir -p /workspace /home/agent/mounts /home/agent/.agents/skills \
    && chown -R agent:agent /workspace /home/agent/mounts /home/agent/.agents

USER agent
ENV PATH="/home/agent/.local/bin:$PATH"

# Claude Code
RUN curl -fsSL https://claude.ai/install.sh | bash \
    && test -x /home/agent/.local/bin/claude

# OpenAI Codex (install package outside ~/.codex so mounting ~/.codex never shadows it)
RUN curl -fsSL https://chatgpt.com/codex/install.sh \
    | CODEX_HOME=/home/agent/.local/share/codex CODEX_NON_INTERACTIVE=true sh \
    && test -x /home/agent/.local/bin/codex

# Google Antigravity CLI (agy)
RUN curl -fsSL https://antigravity.google/cli/install.sh | bash \
    && test -x /home/agent/.local/bin/agy

WORKDIR /workspace

# Optional stage: LM Studio headless daemon & CLI (llmster + lms) for Bionic Agent Remote Control
# Kept separate so Claude/Codex/Antigravity stay lightweight (llmster adds ~2.8 GB unpacked).
FROM base AS bionic

USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
    libatomic1 libgomp1 \
    && rm -rf /var/lib/apt/lists/*

USER agent
ENV PATH="/home/agent/.lmstudio/bin:$PATH"

RUN curl -fsSL https://lmstudio.ai/install.sh \
    | PATH="/usr/sbin:/sbin:$PATH" bash -s -- --no-modify-path \
    && test -x /home/agent/.lmstudio/bin/lms \
    && mkdir -p /home/agent/.lmstudio/skills

WORKDIR /workspace
