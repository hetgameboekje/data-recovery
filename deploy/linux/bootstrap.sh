#!/usr/bin/env bash
# Runs ON the Raspberry Pi (sent over ssh by deploy/pi-bootstrap.ps1). Safe to run again.
# Installs: git, build tools, .NET 10 SDK, Claude Code. Then clones or updates the repo.
# Reads nothing from and writes nothing to any data disk.
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/hetgameboekje/data-recovery.git}"
BRANCH="${BRANCH:-web-linux}"
TARGET="${TARGET:-$HOME/data-recovery}"

echo "== Packages =="
sudo apt-get update -y
sudo apt-get install -y git curl ca-certificates unzip util-linux ntfs-3g exfatprogs btrfs-progs xfsprogs smartmontools gh 2>/dev/null \
  || sudo apt-get install -y git curl ca-certificates unzip util-linux ntfs-3g exfatprogs btrfs-progs xfsprogs smartmontools

echo "== .NET SDK 10 =="
if ! command -v dotnet >/dev/null 2>&1 && [ ! -x "$HOME/.dotnet/dotnet" ]; then
  curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  bash /tmp/dotnet-install.sh --channel 10.0 --install-dir "$HOME/.dotnet"
fi
grep -q 'DOTNET_ROOT' "$HOME/.bashrc" || cat >> "$HOME/.bashrc" <<'RC'
export DOTNET_ROOT="$HOME/.dotnet"
export PATH="$PATH:$HOME/.dotnet:$HOME/.local/bin"
export DOTNET_CLI_TELEMETRY_OPTOUT=1
RC
export DOTNET_ROOT="$HOME/.dotnet"; export PATH="$PATH:$HOME/.dotnet:$HOME/.local/bin"
dotnet --version

echo "== Claude Code =="
if ! command -v claude >/dev/null 2>&1; then
  curl -fsSL https://claude.ai/install.sh | bash
fi
claude --version || echo "claude installed; open a new shell if it is not found"

echo "== Repository =="
if [ -d "$TARGET/.git" ]; then
  git -C "$TARGET" fetch origin
  git -C "$TARGET" checkout "$BRANCH"
  git -C "$TARGET" pull --ff-only origin "$BRANCH"
else
  if ! git clone --branch "$BRANCH" "$REPO_URL" "$TARGET"; then
    echo
    echo "Clone failed. If the repository is private, log in once and run this script again:"
    echo "  gh auth login      (choose HTTPS, then 'Login with a web browser' or paste a token)"
    echo "  gh auth setup-git"
    exit 1
  fi
fi

# Commits made on the Pi must carry Timo's own identity, never Claude's.
if [ -z "$(git -C "$TARGET" config user.name || true)" ]; then
  echo "NOTE: set your git identity once:"
  echo "  git -C $TARGET config user.name  \"<your name>\""
  echo "  git -C $TARGET config user.email \"<your email>\""
fi

echo
echo "Done. Next:  ssh in, then:  cd $TARGET && claude"
