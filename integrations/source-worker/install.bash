#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/.cache/jarvis-source-probe}"
if ! command -v cargo >/dev/null; then
    . "$HOME/.cargo/env"
fi
cargo build --release --locked
sudo install -o root -g root -m 755 "$CARGO_TARGET_DIR/release/jarvis-source-probe" /usr/local/bin/jarvis-source-probe
