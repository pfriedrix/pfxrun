#!/bin/bash
set -euo pipefail

repo=pfriedrix/pfxrun
asset=pfxrun.tar.gz
bin="$HOME/bin"
home="$HOME/.local/libexec/pfxrun"

if [ "$(uname -sm)" != "Darwin arm64" ]; then
  echo "The released pfxrun runs on a Mac with Apple Silicon. Elsewhere, build it from source: https://github.com/$repo#build" >&2
  exit 1
fi
command -v gh > /dev/null || { echo "install.sh downloads through gh: brew install gh, then gh auth login." >&2; exit 1; }

mkdir -p "$bin" "$home"
staging="$(mktemp -d "$home/.download.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

built="$(gh release view latest -R "$repo" --json assets --jq ".assets[] | select(.name == \"$asset\") | .label" < /dev/null)"
gh release download latest -R "$repo" -p "$asset" -D "$staging" < /dev/null
tar -xzf "$staging/$asset" -C "$staging"
test -x "$staging/pfxrun" || { echo "$asset on the latest release has no pfxrun." >&2; exit 1; }
mv -f "$staging/pfxrun" "$home/pfxrun"
ln -sfn "$home/pfxrun" "$bin/pfxrun"

case ":$PATH:" in
  *":$bin:"*)
    found="$(command -v pfxrun || true)"
    if [ "$found" != "$bin/pfxrun" ]; then
      echo "Another pfxrun comes before $bin on PATH: $found. \`pfxrun\` still runs that one until you remove it or put $bin first." >&2
    fi
    ;;
  *)
    case "$(basename "${SHELL:-}")" in
      fish) fish -c "fish_add_path $bin" ;;
      zsh) grep -qs 'HOME/bin' "$HOME/.zshrc" || printf '\nexport PATH="$HOME/bin:$PATH"\n' >> "$HOME/.zshrc" ;;
      bash) grep -qs 'HOME/bin' "$HOME/.bash_profile" || printf '\nexport PATH="$HOME/bin:$PATH"\n' >> "$HOME/.bash_profile" ;;
      *) echo "Add $bin to your shell's PATH." >&2 ;;
    esac
    echo "Added $bin to PATH — open a new terminal."
    ;;
esac

echo "Installed ${built:-pfxrun} in $home, linked from $bin/pfxrun."
