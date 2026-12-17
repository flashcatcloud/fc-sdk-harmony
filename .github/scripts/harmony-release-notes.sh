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

included=()

# Same heading rules as extract-release-notes.sh: CRLF stripped, fenced code ignored,
# "v" prefix and "[...]" dropped, version compared literally.
has_section() {
  awk -v want="$version" '
    { sub(/\r$/, "") }
    /^```/ { infence = !infence; next }
    !infence && /^## / {
      v = $0
      sub(/^## +/, "", v); sub(/^\[/, "", v); sub(/^v/, "", v); sub(/[] \t].*$/, "", v)
      if (v == want) found = 1
    }
    END { exit !found }
  ' "$1"
}

for name in core rum crash trace axios session-replay; do
  changelog="flashcat-${name}/CHANGELOG.md"
  [ -f "$changelog" ] || { echo "::error::$changelog does not exist" >&2; exit 1; }
  if [ "$name" != core ] && ! has_section "$changelog"; then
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
