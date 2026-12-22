#!/usr/bin/env bash
set -euo pipefail

# Override these if hosting on a different Git URL or branch:
#   REPO_URL="https://github.com/OWNER/REPO.git" REPO_BRANCH="main" curl -fsSL ... | sudo -E bash
REPO_URL="${REPO_URL:-https://github.com/YOUR_USERNAME/pasarguard-node-tls.git}"
REPO_BRANCH="${REPO_BRANCH:-main}"
INSTALL_DIR="${INSTALL_DIR:-/opt/pasarguard-node-tls}"
BIN_LINK="/usr/local/bin/pasarguard-node-tls"

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null || fail 'Run this installer as root or with sudo.'
  exec sudo -E bash "$0" "$@"
fi

if [[ "$REPO_URL" == *"YOUR_USERNAME"* ]]; then
  fail 'Update REPO_URL in install.sh (or pass REPO_URL=https://github.com/<user>/<repo>.git) before running.'
fi

if ! command -v git >/dev/null; then
  command -v apt-get >/dev/null || fail 'git is required. Install git first and re-run.'
  printf 'Installing git...\n'
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y git ca-certificates
fi

if [[ -d "$INSTALL_DIR/.git" ]]; then
  printf 'Updating %s...\n' "$INSTALL_DIR"
  git -C "$INSTALL_DIR" fetch --depth 1 origin "$REPO_BRANCH"
  git -C "$INSTALL_DIR" checkout -q -B "$REPO_BRANCH" FETCH_HEAD
  git -C "$INSTALL_DIR" reset --hard FETCH_HEAD
else
  if [[ -e "$INSTALL_DIR" ]]; then
    fail "$INSTALL_DIR already exists and is not a git repository. Remove it or set INSTALL_DIR."
  fi
  printf 'Cloning %s into %s...\n' "$REPO_URL" "$INSTALL_DIR"
  git clone --depth 1 --branch "$REPO_BRANCH" "$REPO_URL" "$INSTALL_DIR"
fi

chmod 0755 "$INSTALL_DIR/pasarguard-node-tls.sh" "$INSTALL_DIR/pasarguard-node-panel.js"
if [[ -f "$INSTALL_DIR/install.sh" ]]; then
  chmod 0755 "$INSTALL_DIR/install.sh"
fi

ln -sf "$INSTALL_DIR/pasarguard-node-tls.sh" "$BIN_LINK"
printf 'Installed command: %s\n\n' "$BIN_LINK"

if [[ -t 0 ]]; then
  exec bash "$INSTALL_DIR/pasarguard-node-tls.sh" "$@"
elif [[ -r /dev/tty ]]; then
  exec bash "$INSTALL_DIR/pasarguard-node-tls.sh" "$@" </dev/tty
else
  exec bash "$INSTALL_DIR/pasarguard-node-tls.sh" "$@"
fi
