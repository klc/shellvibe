#!/usr/bin/env bash
#
# Fills the cask template for a published release, taking the DMG's hash from
# that release's SHA256SUMS. An unsigned DMG has another file name, so it is
# never found here and never reaches Homebrew.
#
# Usage:
#   tool/packaging/homebrew/render_cask.sh <version> <output-file>

set -euo pipefail

version="${1:?usage: render_cask.sh <version> <output-file>}"
output="${2:?usage: render_cask.sh <version> <output-file>}"

[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Not a release version: $version" >&2; exit 1; }

dmg="ShellVibe-${version}-macos.dmg"
sums="$(gh release download "v$version" --repo klc/shellvibe --pattern SHA256SUMS --output -)"
sha256="$(awk -v file="$dmg" '$2 == file { print $1 }' <<<"$sums")"
[[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || { echo "No hash for $dmg in SHA256SUMS." >&2; exit 1; }

mkdir -p "$(dirname "$output")"
sed -e "s/@VERSION@/$version/" -e "s/@SHA256@/$sha256/" \
  "$(dirname "${BASH_SOURCE[0]}")/shellvibe.rb" > "$output"
