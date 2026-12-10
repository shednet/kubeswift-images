#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || ! ${1:-} =~ ^[0-9a-f]{40}$ || ! ${2:-} =~ ^[0-9a-f]{40}$ ]]; then
    echo "Usage: $0 BEFORE_SHA AFTER_SHA" >&2
    exit 2
fi

before=$1
after=$2
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd -- "$(git rev-parse --show-toplevel)"
if [[ $(git rev-parse HEAD) != "$after" ]]; then
    echo "Check out the push's target commit before selecting images." >&2
    exit 1
fi

changes=$(mktemp)
trap 'rm -f -- "$changes"' EXIT

if [[ $before == 0000000000000000000000000000000000000000 ]]; then
    git ls-tree -r -z --name-only "$after" -- images > "$changes"
else
    if ! git cat-file -e "$before^{commit}" 2>/dev/null; then
        git fetch --no-tags origin "$before"
    fi
    git diff --no-renames --name-only --diff-filter=AMT -z "$before" "$after" \
        -- ':(glob)images/*/*.json' > "$changes"
fi

selected=()
while IFS= read -r -d '' path; do
    if [[ $path =~ ^images/([^/]+)/([^/]*)\.json$ ]]; then
        image=${BASH_REMATCH[1]}
        version=${BASH_REMATCH[2]}
        if [[ -L $path ]]; then
            printf 'Manifest must be a regular file: %q\n' "$path" >&2
            exit 1
        fi
        "$script_dir/select-image.sh" "$image" "$version" > /dev/null
        selected+=("$image"$'\t'"$version")
    fi
done < "$changes"
jq -cn '$ARGS.positional | map(split("\t") | {image: .[0], version: .[1]})' --args "${selected[@]}"
