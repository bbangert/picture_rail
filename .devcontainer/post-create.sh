#!/usr/bin/env bash
# Runs once when the container is created: the tools from mise (Erlang and
# Elixir from mise.toml, gh and claude from the container's own config), a
# plugin for Claude Code, then what the README's "Building" section asks for.
set -euo pipefail

mise install
eval "$(mise activate bash --shims)"

mix local.hex --force
mix local.rebar --force
mix archive.install hex nerves_bootstrap --force
mix deps.get

# Claude Code's Elixir/Phoenix plugin (/phx:review and the rest). Claude's
# state is in a volume, so after a rebuild it's still there. The container is
# usable without it, so a failure here doesn't stop the setup.
if ! claude plugin list 2>/dev/null | grep -q 'elixir-phoenix@oliver-kriska'; then
  claude plugin marketplace add https://github.com/oliver-kriska/claude-elixir-phoenix.git \
    && claude plugin install elixir-phoenix@oliver-kriska \
    || echo "Couldn't install Claude Code's Elixir/Phoenix plugin; see .devcontainer/post-create.sh" >&2
fi

# The frame's Nerves system, used from a checkout (see mix.exs).
if [ ! -d "$FRAME156_SYSTEM_PATH/.git" ]; then
  git clone https://github.com/bbangert/nerves_system_rk3326_frame156 "$FRAME156_SYSTEM_PATH"
fi

# config/target.exs needs an SSH public key to authorize on the device, and
# looks for these.
if compgen -G "$HOME/.ssh/id_rsa.pub" > /dev/null \
  || compgen -G "$HOME/.ssh/id_ecdsa.pub" > /dev/null \
  || compgen -G "$HOME/.ssh/id_ed25519.pub" > /dev/null \
  || compgen -G ".ssh/*.pub" > /dev/null; then
  MIX_TARGET=frame156 mix deps.get
else
  cat <<'MSG'

No SSH key for the device yet. Before building firmware, make one:

  mkdir -p -m 700 .ssh
  ssh-keygen -t ed25519 -N '' -f .ssh/picture_rail_ed25519
  MIX_TARGET=frame156 mix deps.get
MSG
fi
