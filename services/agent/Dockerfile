FROM node:22-bookworm-slim

# OpenCode V2 is shipped as a self-contained binary, not the npm package.
ARG OPENCODE_VERSION=v2.5.1
ARG TARGETARCH

ENV DEBIAN_FRONTEND=noninteractive
ENV HOME=/home/agent
ENV XDG_CONFIG_HOME=/home/agent/.config

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      git \
      jq \
      gh \
      python3 \
      python3-pip \
      python3-venv \
      ripgrep \
      build-essential \
      openssh-client \
      unzip \
      tmux \
      screen \
      htop \
      procps \
      sudo \
      iputils-ping \
      nano \
      vim \
    && rm -rf /var/lib/apt/lists/* \
    && pip install --no-cache-dir pyjwt cryptography websockets pytest --break-system-packages

RUN set -eux; \
    case "${TARGETARCH:-$(dpkg --print-architecture)}" in \
      arm64|aarch64) OC_ARCH=arm64 ;; \
      *) OC_ARCH=x64 ;; \
    esac; \
    curl -fsSL -o /tmp/opencode.tar.gz \
      "https://github.com/anomalyco/opencode/releases/download/${OPENCODE_VERSION}/opencode-linux-${OC_ARCH}.tar.gz"; \
    tar -xzf /tmp/opencode.tar.gz -C /usr/local/bin; \
    chmod +x /usr/local/bin/opencode; \
    rm /tmp/opencode.tar.gz; \
    opencode --version; \
    curl -fsSL -o /tmp/tmate.tar.xz \
      "https://github.com/tmate-io/tmate/releases/download/2.4.0/tmate-2.4.0-static-linux-amd64.tar.xz"; \
    tar -xJf /tmp/tmate.tar.xz -C /tmp; \
    mv /tmp/tmate-2.4.0-static-linux-amd64/tmate /usr/local/bin/tmate; \
    chmod +x /usr/local/bin/tmate; \
    rm -rf /tmp/tmate*; \
    tmate -V

RUN useradd -m -u 10001 -s /bin/bash agent \
    && echo "agent ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers \
    && mkdir -p /workspace /etc/opencode /home/agent/.config/opencode \
    && chown -R agent:agent /workspace /home/agent

# System-wide OpenCode config (Linux: /etc/opencode) plus the agent instructions.
COPY opencode.json /etc/opencode/opencode.json
COPY opencode.json /home/agent/.config/opencode/opencode.json
COPY AGENTS.md /home/agent/.config/opencode/AGENTS.md
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY terminal_bridge.py /usr/local/bin/terminal_bridge.py
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/terminal_bridge.py \
    && ln -sf /usr/local/bin/entrypoint.sh /usr/local/bin/run-agent \
    && chown -R agent:agent /home/agent/.config/opencode

USER agent
WORKDIR /workspace

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
