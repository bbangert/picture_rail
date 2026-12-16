# For developing Picture Rail and building its firmware on an x86-64 host.
# Ubuntu, so mise can install a precompiled Erlang instead of building it.
FROM mcr.microsoft.com/devcontainers/base:ubuntu-24.04

ARG FWUP_VERSION=1.17.2

RUN install -dm 755 /etc/apt/keyrings \
    && curl -fsSL https://mise.jdx.dev/gpg-key.pub -o /etc/apt/keyrings/mise-archive-keyring.pub \
    && echo "deb [signed-by=/etc/apt/keyrings/mise-archive-keyring.pub arch=$(dpkg --print-architecture)] https://mise.jdx.dev/deb stable main" \
        > /etc/apt/sources.list.d/mise.list \
    && apt-get update \
    && export DEBIAN_FRONTEND=noninteractive \
    && apt-get install -y --no-install-recommends \
        mise \
        # Ports and NIFs in the deps (libmnl: nerves_uevent, as in CI)
        build-essential pkg-config libmnl-dev \
        # In case mise has to build Erlang from source
        autoconf automake libncurses-dev libssl-dev \
        # mix firmware
        squashfs-tools xz-utils unzip \
        # Building the Nerves system from source (Buildroot)
        bc bison cmake cpio file flex gawk git jq python3 rsync wget \
        help2man texinfo libconfuse-dev libarchive-dev \
    && curl -fsSL -o /tmp/fwup.deb \
        "https://github.com/fwup-home/fwup/releases/download/v${FWUP_VERSION}/fwup_${FWUP_VERSION}_$(dpkg --print-architecture).deb" \
    && apt-get install -y --no-install-recommends /tmp/fwup.deb \
    && rm -rf /tmp/fwup.deb /var/lib/apt/lists/* \
    # A volume is mounted here (see devcontainer.json); created now so it
    # starts out owned by the vscode user.
    && install -d -o vscode -g vscode /workspaces/nerves_system_rk3326_frame156

# So are these.
USER vscode
RUN mkdir -p /home/vscode/.local/share/mise /home/vscode/.claude /home/vscode/.nerves /home/vscode/.config/mise \
    # Tools for the container only; Erlang and Elixir come from the
    # project's mise.toml.
    && printf '[tools]\ngh = "latest"\nclaude = "latest"\n' > /home/vscode/.config/mise/config.toml \
    && echo 'eval "$(mise activate bash)"' >> /home/vscode/.bashrc \
    && echo 'eval "$(mise activate zsh)"' >> /home/vscode/.zshrc
