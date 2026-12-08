#!/bin/bash
set -euo pipefail

repo=pfriedrix/pfxrun
releases="${PFXRUN_RELEASES:-https://github.com/$repo/releases}"
asset=pfxrun.tar.gz
bin="$HOME/bin"
home="$HOME/.local/libexec/pfxrun"
usage="Usage: install.sh [--edge | vX.Y.Z]  (no argument: the latest release)"

want=stable
case "${1:-}" in
  "") ;;
  --edge) want=edge ;;
  v[0-9]*.[0-9]*.[0-9]*) want="$1" ;;
  -h | --help) echo "$usage"; exit 0 ;;
  *) echo "$usage" >&2; exit 1 ;;
esac

if [ "$(uname -sm)" != "Darwin arm64" ]; then
  echo "The released pfxrun runs on a Mac with Apple Silicon. Elsewhere, build it from source: https://github.com/$repo#build-from-source" >&2
  exit 1
fi

from() {
  case "$1" in
    stable) echo "$releases/latest/download" ;;
    edge) echo "$releases/download/latest" ;;
    *) echo "$releases/download/$1" ;;
  esac
}

mkdir -p "$bin" "$home"
staging="$(mktemp -d "$home/.download.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

fetch() {
  curl -fsSL --retry 2 -o "$staging/$2" "$1/$2" < /dev/null
}

base="$(from "$want")"
if ! fetch "$base" "$asset" 2> /dev/null; then
  if [ "$want" != stable ]; then
    echo "There is no $asset at $base." >&2
    exit 1
  fi
  echo "No release yet; installing the latest build of master instead." >&2
  base="$(from edge)"
  fetch "$base" "$asset"
fi
fetch "$base" "$asset.sha256" || { echo "There is no $asset.sha256 at $base, so the download cannot be checked; nothing installed." >&2; exit 1; }
(cd "$staging" && shasum -a 256 -c "$asset.sha256" > /dev/null 2>&1) || { echo "$asset does not match its checksum; nothing installed." >&2; exit 1; }

tar -xzf "$staging/$asset" -C "$staging"
test -x "$staging/pfxrun" || { echo "$asset holds no pfxrun." >&2; exit 1; }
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
      fish) fish -c "fish_add_path $bin" < /dev/null ;;
      zsh) grep -qs 'HOME/bin' "$HOME/.zshrc" || printf '\nexport PATH="$HOME/bin:$PATH"\n' >> "$HOME/.zshrc" ;;
      bash) grep -qs 'HOME/bin' "$HOME/.bash_profile" || printf '\nexport PATH="$HOME/bin:$PATH"\n' >> "$HOME/.bash_profile" ;;
      *) echo "Add $bin to your shell's PATH." >&2 ;;
    esac
    echo "Added $bin to PATH — open a new terminal."
    ;;
esac

echo "Installed pfxrun $("$home/pfxrun" --version < /dev/null) in $home, linked from $bin/pfxrun."
