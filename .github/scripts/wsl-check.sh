#!/bin/bash
set -eu

repository=${1:?usage: wsl-check.sh <repository> <sha>}
sha=${2:?usage: wsl-check.sh <repository> <sha>}

export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -q
sudo apt-get install -yq --no-install-recommends \
	build-essential clang llvm-dev lld libclang-rt-dev libpq5 curl git openssl tar ca-certificates

curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
export NVM_DIR="$HOME/.nvm"
. "$NVM_DIR/nvm.sh"
nvm install 22.18.0
nvm use 22.18.0

mkdir -p "$HOME/src"
rm -rf "$HOME/src/Hetianxia"
git clone "$repository" "$HOME/src/Hetianxia"
git -C "$HOME/src/Hetianxia" checkout "$sha"
cd "$HOME/src/Hetianxia"
export LLVM_CONFIG="$(command -v llvm-config)"
./setup
./setup --check
npm ci --no-fund --no-audit
./check --strict hello
