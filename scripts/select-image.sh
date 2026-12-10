#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || ! ${1:-} =~ ^[a-z0-9]+([._-][a-z0-9]+)*$ ||
    ! ${2:-} =~ ^[a-z0-9][a-z0-9._-]{0,127}$ ]]; then
    echo "Expected a lowercase image name and an OCI version tag." >&2
    exit 2
fi

image=$1
version=$2
manifest="images/$image/$version.json"
repository="ghcr.io/${GITHUB_REPOSITORY,,}/$image"
if [[ ! -f $manifest ]]; then
    printf 'Manifest not found: %s\n' "$manifest" >&2
    exit 2
fi
if ! jq -e --arg version "$version" --arg repository "$repository" \
    '.version == $version and .repository == $repository' "$manifest" >/dev/null; then
    printf 'Expected manifest version %s and repository %s.\n' "$version" "$repository" >&2
    exit 2
fi

printf '%s\n' "$manifest"
