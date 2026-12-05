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
# A piped shell has no checkout. Fetch only the Swift source needed for a
# missing release asset; never interpret the caller's current directory as one.
case "${0##*/}" in
    sh|bash|zsh|dash|-sh|-bash|-zsh|-dash) source_dir= ;;
    *) source_dir=$(dirname "$0")/src ;;
esac

prepare_bridge() {
    name=$1
    source_name=$2
    stage="$tmp/$name"
    mkdir "$stage"
    url="https://github.com/$repo/releases/latest/download/$name-macos-${arch}.tar.gz"

    if [ "$FROM_SOURCE" -eq 0 ] && command -v curl >/dev/null 2>&1 &&
        curl -fsSL "$url" -o "$stage/archive" 2>/dev/null; then
        if curl -fsSL "$url.sha256" -o "$stage/checksum" 2>/dev/null; then
            expected=$(awk 'NR == 1 {print $1}' "$stage/checksum")
            actual=$(shasum -a 256 "$stage/archive" | awk '{print $1}')
            [ "$expected" = "$actual" ] || { echo "Checksum mismatch for $name." >&2; exit 1; }
        fi
        tar -xzf "$stage/archive" -C "$stage"
        [ -f "$stage/$name" ] && [ ! -L "$stage/$name" ] || { echo "Invalid archive for $name." >&2; exit 1; }
        mode="prebuilt ($arch)"
    else
        command -v swiftc >/dev/null || { echo "Building $name requires Xcode Command Line Tools." >&2; exit 1; }
        if [ -n "$source_dir" ]; then
            src="$source_dir/$source_name"
        else
            src="$stage/$source_name"
            curl -fsSL "https://raw.githubusercontent.com/$repo/main/src/$source_name" -o "$src"
        fi
        swiftc -O "$src" -o "$stage/$name"
        mode="source (swiftc -O)"
    fi
    chmod 755 "$stage/$name"
    echo "$mode" > "$stage/mode"
}

prepare_bridge astra-bridge astra_bridge.swift
prepare_bridge claude-bridge claude_bridge.swift
for name in astra-bridge claude-bridge; do
    [ ! -d "$dest/$name" ] || { echo "Expected a file at $dest/$name." >&2; exit 1; }
done
for name in astra-bridge claude-bridge; do
    mv -f "$tmp/$name/$name" "$dest/$name"
    echo "Installed ~/.local/bin/$name via $(cat "$tmp/$name/mode")"
done
case ":$PATH:" in
    *":$dest:"*) ;;
    *) echo 'Add to your shell profile: export PATH="$HOME/.local/bin:$PATH"' ;;
esac
