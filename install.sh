#!/bin/sh
set -eu

[ "$(uname -s)" = Darwin ] || { echo 'macOS is required.' >&2; exit 1; }
command -v swiftc >/dev/null || { echo 'Install Xcode Command Line Tools with xcode-select --install.' >&2; exit 1; }
codex_cli=$(command -v codex || true)
[ -n "$codex_cli" ] || codex_cli="$HOME/.local/bin/codex"
[ -x "$codex_cli" ] && "$codex_cli" queue --help >/dev/null || {
    echo 'Install a Codex CLI that supports codex queue.' >&2
    exit 1
}
src=$(dirname "$0")/src/astra_bridge.swift
[ -f "$src" ] || { echo 'Run install.sh from a checkout of neon-astra.' >&2; exit 1; }
dest="$HOME/.local/bin"
mkdir -p "$dest"
tmp=$(mktemp -d "$dest/.astra-install.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
swiftc -O "$src" -o "$tmp/astra-bridge"
chmod 755 "$tmp/astra-bridge"
mv -f "$tmp/astra-bridge" "$dest/astra-bridge"
echo 'Installed ~/.local/bin/astra-bridge'
case ":$PATH:" in
    *":$dest:"*) ;;
    *) echo 'Add to your shell profile: export PATH="$HOME/.local/bin:$PATH"' ;;
esac
