#!/bin/sh
# Installs the Elide plugin for Tern from a GitHub release of elide-dev/tern: the latest, or the
# release named by the first argument (`nightly` for the build of the current main).
set -eu

main() {
  tag="${1:-latest}"
  archive="elide-tern-macos-arm64.tar.gz"
  if [ "$tag" = latest ]; then
    release="https://github.com/elide-dev/tern/releases/latest/download"
  else
    release="https://github.com/elide-dev/tern/releases/download/$tag"
  fi
  base="${ELIDE_TERN_RELEASE_URL:-$release}"
  if [ "$(uname -s)/$(uname -m)" != "Darwin/arm64" ]; then
    echo "The Elide plugin for Tern is built for macOS on Apple Silicon only." >&2
    exit 1
  fi
  if ! command -v tern >/dev/null 2>&1; then
    echo "Install Tern and enable its command-line tool before running this installer." >&2
    exit 1
  fi
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  curl -fsSL -o "$work/$archive" "$base/$archive"
  curl -fsSL -o "$work/SHA256SUMS" "$base/SHA256SUMS"
  (cd "$work" && shasum -a 256 -c SHA256SUMS >/dev/null)
  tar -xzf "$work/$archive" -C "$work"
  tern plugin install --force "$work/elide"
  # Pkl highlighting: Tern loads grammars from its Syntaxes folder. Link ours unless the user keeps their own.
  plugins=$(tern plugin dir)
  syntaxes="$(dirname "$plugins")/syntaxes"
  mkdir -p "$syntaxes"
  if [ ! -e "$syntaxes/Pkl.sublime-syntax" ] || [ -L "$syntaxes/Pkl.sublime-syntax" ]; then
    ln -sfn "$plugins/elide/syntaxes/Pkl.sublime-syntax" "$syntaxes/Pkl.sublime-syntax"
  fi
  if ! command -v elide >/dev/null 2>&1; then
    echo "No elide on PATH: install Elide (https://elide.dev), or set \`runtime\` in the plugin's config.json." >&2
  fi
  echo "Installed the Elide plugin ($tag). Restart Tern once to load Pkl highlighting."
}

main "$@"
