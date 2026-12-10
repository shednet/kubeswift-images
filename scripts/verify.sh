#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 4 ]]; then
    echo "Usage: $0 MANIFEST WORKDIR OCI_DIGEST RAW_SHA256" >&2
    exit 2
fi

manifest=$1
workdir=$2
digest=$3
expected_raw=$4
repository=$(jq -er '.repository | strings' "$manifest")
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
reader=$(jq -er '.reader_image | strings' "$script_dir/../tools.json")
virtual_size=$(jq -er '.virtual_size | numbers | select(. > 0 and floor == .)' "$manifest")

if [[ ! $repository =~ ^ghcr\.io/[a-z0-9._/-]+$ ||
    ! $digest =~ ^sha256:[0-9a-f]{64}$ ||
    ! $expected_raw =~ ^[0-9a-f]{64}$ ||
    ! $reader =~ ^ghcr\.io/kubeswift-io/kubeswift/snapshot-oras@sha256:[0-9a-f]{64}$ ]]; then
    echo "Expected a GHCR repository, an OCI digest, a raw SHA-256, and a reader pinned by digest." >&2
    exit 2
fi

mkdir -p -- "$workdir"
workdir=$(realpath -- "$workdir")
raw="$workdir/disk.raw"
if [[ -e $raw || -L $raw ]]; then
    echo "Choose a work directory without an existing disk.raw." >&2
    exit 2
fi

config_dir=$(mktemp -d)
trap 'rm -- "$config_dir/config.json"; rmdir -- "$config_dir"' EXIT
printf '%s\n' '{"auths":{}}' > "$config_dir/config.json"
case ${CONTAINER_ENGINE:-docker} in
    docker) runtime=(docker --config "$config_dir" run) ;;
    podman) runtime=(podman run --authfile "$config_dir/config.json" --userns=keep-id) ;;
    *) echo "CONTAINER_ENGINE must be docker or podman." >&2; exit 2 ;;
esac
"${runtime[@]}" --rm --platform linux/amd64 --user "$(id -u):$(id -g)" \
    --mount "type=bind,source=$workdir,target=/out" "$reader" \
    --mode=download-image --file=/out/disk.raw --repository="$repository" --digest="$digest"

actual_size=$(stat -c '%s' -- "$raw")
if [[ $actual_size != "$virtual_size" ]]; then
    printf 'Raw size mismatch. Expected %s bytes, got %s.\n' "$virtual_size" "$actual_size" >&2
    exit 1
fi

actual_raw=$(sha256sum -- "$raw")
actual_raw=${actual_raw%% *}
if [[ $actual_raw != "$expected_raw" ]]; then
    printf 'Raw SHA-256 mismatch. Expected %s, got %s.\n' "$expected_raw" "$actual_raw" >&2
    exit 1
fi

printf '%s\n' "$actual_raw" > "$workdir/raw.sha256"
printf 'Verified %s@%s\nRaw SHA-256 %s (%s bytes)\n' "$repository" "$digest" "$actual_raw" "$actual_size"
