#!/usr/bin/env bash
# Build the GitHub Release notes for one Harmony SDK version from the module CHANGELOGs.
#
# flashcat-core must have a section for the version. The other modules are optional: a module
# without a section for the version is left out of the notes. A module that does have a section
# still goes through the fail-closed extraction (duplicate or empty sections fail the run).
set -euo pipefail

version="${1:?usage: harmony-release-notes.sh VERSION OUTPUT}"
output="${2:?usage: harmony-release-notes.sh VERSION OUTPUT}"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

version_re="${version//./\\.}"
included=()

for name in core rum crash trace axios; do
  changelog="flashcat-${name}/CHANGELOG.md"
  if [ "$name" != core ] && ! grep -Eq "^## \[?v?${version_re}([] \t]|$)" "$changelog"; then
    echo "No $version section in $changelog; leaving @flashcatcloud/$name out of the release notes."
    continue
  fi
  if ! bash .github/scripts/extract-release-notes.sh \
    --changelog "$changelog" --version "$version" --level 2 --output "$tmp_dir/$name"; then
    echo "::error::Failed to extract release notes for @flashcatcloud/$name" >&2
    exit 1
  fi
  included+=("$name")
done

: > "$output"
for name in "${included[@]}"; do
  printf '## @flashcatcloud/%s\n\n' "$name" >> "$output"
  cat "$tmp_dir/$name" >> "$output"
  printf '\n' >> "$output"
done
