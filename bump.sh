#!/usr/bin/env bash
# Bump the addon version across every .toc manifest at once.
# Usage: ./bump.sh 0.3.0
#
# We deliberately avoid `sed -i`: it writes a temp file and renames it over the
# original, which on this network/overlay mount both warns ("cannot preserve
# permissions") and races with the follow-up read. Instead we rewrite each file
# in place via redirection (same inode, no rename).
set -euo pipefail
cd "$(dirname "$0")"

if [ $# -ne 1 ]; then
  echo "usage: $0 <version>   e.g. $0 0.3.0" >&2
  exit 1
fi

version="$1"
for f in ./*.toc; do
  content="$(sed "s/^## Version:.*/## Version: ${version}/" "$f")"
  printf '%s\n' "${content}" > "$f"
done

echo "Bumped to ${version}:"
grep -H "^## Version:" ./*.toc
