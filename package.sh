#!/usr/bin/env bash
# Build a release zip that unpacks straight into Interface/AddOns.
# The archive contains a single top-level "Chronicle/" folder (WoW requires the
# addon folder name), with only the files the addon actually needs.
# Version is read from the .toc so it always matches what bump.sh set.
# Usage: ./package.sh
set -euo pipefail
cd "$(dirname "$0")"

name="Chronicle"
version="$(sed -n 's/^## Version:[[:space:]]*//p' "${name}_Mists.toc" | head -n1)"
if [ -z "${version}" ]; then
  echo "could not read version from ${name}_Mists.toc" >&2
  exit 1
fi

out="$(pwd)/Releases/${name}-${version}.zip"
files=("${name}.lua" ./*.toc "README.md")

stage="$(mktemp -d)"
trap 'rm -rf "${stage}"' EXIT
mkdir -p "${stage}/${name}"
cp "${files[@]}" "${stage}/${name}/"

mkdir -p Releases
rm -f "${out}"
( cd "${stage}" && zip -r -q "${out}" "${name}" )

echo "Created ${out}"
unzip -l "${out}"
