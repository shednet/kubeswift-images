#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 4 ]]; then
    echo "Usage: $0 MANIFEST WORKDIR OCI_DIGEST RAW_SHA256" >&2
    exit 2
fi

manifest=$1
workdir=$2
digest=$3
expected_raw=$4
registry_token=${GHCR_TOKEN:-}
unset GHCR_TOKEN
export -n registry_token
registry_user=${GHCR_USER:-}

if [[ -n $registry_user && -z $registry_token || -z $registry_user && -n $registry_token ]]; then
    echo "Set both GHCR_USER and GHCR_TOKEN for an authenticated pull." >&2
    exit 2
fi

repository=$(jq -er '.repository | strings' "$manifest")
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
reader=$(jq -er '.reader_image | strings' "$script_dir/../tools.json")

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
trap 'rm -rf -- "$config_dir"' EXIT
printf '%s\n' '{"auths":{}}' > "$config_dir/config.json"
registry_config=$config_dir
reader_auth=()
if [[ -n $registry_token ]]; then
    registry_config="$config_dir/ghcr"
    mkdir -- "$registry_config"
    printf '%s:%s' "$registry_user" "$registry_token" | base64 -w0 |
        jq -Rc '{auths: {"ghcr.io": {auth: .}}}' > "$registry_config/config.json"
    reader_auth=(
        --env DOCKER_CONFIG=/run/ghcr-auth
        --mount "type=bind,source=$registry_config,target=/run/ghcr-auth,readonly"
    )
fi
unset registry_token
case ${CONTAINER_ENGINE:-docker} in
    docker) runtime=(docker --config "$config_dir" run) ;;
    podman) runtime=(podman run --authfile "$config_dir/config.json" --userns=keep-id) ;;
    *) echo "CONTAINER_ENGINE must be docker or podman." >&2; exit 2 ;;
esac
DOCKER_CONFIG="$registry_config" "$script_dir/image-signature.sh" verify "$repository@$digest"
"${runtime[@]}" --rm --platform linux/amd64 --user "$(id -u):$(id -g)" \
    "${reader_auth[@]}" \
    --mount "type=bind,source=$workdir,target=/out" "$reader" \
    --mode=download-image --file=/out/disk.raw --repository="$repository" --digest="$digest"

if [[ ! -s $raw ]]; then
    echo "Reconstructed raw disk is missing or empty." >&2
    exit 1
fi
actual_size=$(stat -c '%s' -- "$raw")
actual_raw=$(sha256sum -- "$raw")
actual_raw=${actual_raw%% *}
if [[ $actual_raw != "$expected_raw" ]]; then
    printf 'Raw SHA-256 mismatch. Expected %s, got %s.\n' "$expected_raw" "$actual_raw" >&2
    exit 1
fi

printf '%s\n' "$actual_raw" > "$workdir/raw.sha256"
printf 'Verified %s@%s\nRaw SHA-256 %s (%s bytes)\n' "$repository" "$digest" "$actual_raw" "$actual_size"
