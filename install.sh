#!/bin/sh
# Builds Eldrag and installs it into its home directory (default ~/.eldrag), then makes the
# `eldrag` command available from any terminal.
#
#   ./install.sh
#   ELDRAG_HOME=/opt/eldrag ./install.sh
set -eu

home_dir="${ELDRAG_HOME:-$HOME/.eldrag}"
bin_dir="$home_dir/bin"
cd "$(dirname "$0")"

if ! command -v zig >/dev/null 2>&1; then
    echo "install.sh: zig 0.17 is required (https://ziglang.org/download)" >&2
    exit 1
fi

zig build -Doptimize=ReleaseFast --prefix "$home_dir"
echo "Installed $bin_dir/eldrag"

on_path() { case ":$PATH:" in *":$1:"*) return 0 ;; esac; return 1; }

if on_path "$bin_dir"; then
    echo "$bin_dir is already on your PATH."
    exit 0
fi

# A directory that is already on PATH makes the command work at once, in every open terminal.
for dir in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin" "$HOME/bin"; do
    on_path "$dir" && [ -d "$dir" ] && [ -w "$dir" ] || continue
    # Never replace a different program that happens to be called eldrag.
    if [ -e "$dir/eldrag" ] && [ ! -L "$dir/eldrag" ]; then continue; fi
    ln -sf "$bin_dir/eldrag" "$dir/eldrag"
    echo "Linked $dir/eldrag; run 'eldrag help' to get started."
    exit 0
done

# Otherwise put the folder on PATH for new terminals.
case "$(basename "${SHELL:-sh}")" in
    zsh) profile="$HOME/.zshrc"; line="export PATH=\"$bin_dir:\$PATH\"" ;;
    bash) profile="$HOME/.bashrc"; [ "$(uname)" = Darwin ] && profile="$HOME/.bash_profile"; line="export PATH=\"$bin_dir:\$PATH\"" ;;
    fish) profile="$HOME/.config/fish/conf.d/eldrag.fish"; line="fish_add_path \"$bin_dir\"" ;;
    *) profile="$HOME/.profile"; line="export PATH=\"$bin_dir:\$PATH\"" ;;
esac
mkdir -p "$(dirname "$profile")"
if grep -qF "$bin_dir" "$profile" 2>/dev/null; then
    echo "$profile already puts $bin_dir on PATH. Open a new terminal, or run: $line"
else
    printf '\n# Eldrag\n%s\n' "$line" >> "$profile"
    echo "Added $bin_dir to PATH in $profile. Open a new terminal, or run: $line"
fi
