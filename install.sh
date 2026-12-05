#!/bin/sh
set -eu

[ "$(uname -s)" = Darwin ] || { echo 'macOS is required.' >&2; exit 1; }

FROM_SOURCE=0
for arg in "$@"; do
    case "$arg" in
        --from-source) FROM_SOURCE=1 ;;
    esac
done

codex_cli=$(command -v codex || true)
[ -n "$codex_cli" ] || codex_cli="$HOME/.local/bin/codex"
[ -x "$codex_cli" ] && "$codex_cli" queue --help >/dev/null || {
    echo 'Install a Codex CLI that supports codex queue.' >&2
    exit 1
}

dest="$HOME/.local/bin"
mkdir -p "$dest"
tmp=$(mktemp -d "$dest/.astra-install.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

arch=$(uname -m)
repo="${NEON_ASTRA_REPO:-JamesWeatherhead/neon-astra}"
installed_mode=""

if [ "$FROM_SOURCE" -eq 0 ] && command -v curl >/dev/null 2>&1; then
    url="https://github.com/$repo/releases/latest/download/astra-bridge-macos-${arch}.tar.gz"
    sha_url="${url}.sha256"
    if curl -fsSL "$url" -o "$tmp/release.tar.gz" 2>/dev/null; then
        if curl -fsSL "$sha_url" -o "$tmp/release.tar.gz.sha256" 2>/dev/null; then
            expected=$(awk '{print $1}' "$tmp/release.tar.gz.sha256")
            actual=$(shasum -a 256 "$tmp/release.tar.gz" | awk '{print $1}')
            [ "$expected" = "$actual" ] || { echo 'Checksum mismatch on release binary.' >&2; exit 1; }
        fi
        tar -xzf "$tmp/release.tar.gz" -C "$tmp"
        if [ -f "$tmp/astra-bridge" ]; then
            chmod 755 "$tmp/astra-bridge"
            mv -f "$tmp/astra-bridge" "$dest/astra-bridge"
            installed_mode="prebuilt ($arch)"
        fi
    fi
fi

if [ -z "$installed_mode" ]; then
    case "${0##*/}" in
        sh|bash|zsh|dash|-sh|-bash|-zsh|-dash)
            echo 'Prebuilt unavailable or source requested. Run ./install.sh --from-source from a neon-astra checkout.' >&2
            exit 1 ;;
    esac
    src=$(dirname "$0")/src/astra_bridge.swift
    [ -f "$src" ] || { echo 'Run install.sh from a checkout of neon-astra.' >&2; exit 1; }
    command -v swiftc >/dev/null || { echo 'Install Xcode Command Line Tools with xcode-select --install.' >&2; exit 1; }
    swiftc -O "$src" -o "$tmp/astra-bridge"
    chmod 755 "$tmp/astra-bridge"
    mv -f "$tmp/astra-bridge" "$dest/astra-bridge"
    installed_mode="source (swiftc -O)"
fi

echo "Installed ~/.local/bin/astra-bridge via $installed_mode"
case ":$PATH:" in
    *":$dest:"*) ;;
    *) echo 'Add to your shell profile: export PATH="$HOME/.local/bin:$PATH"' ;;
esac
