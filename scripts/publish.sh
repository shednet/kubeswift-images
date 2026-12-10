#!/usr/bin/env bash
set -euo pipefail
umask 077

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

[[ $# == 3 && ( $1 == prepare || $1 == push ) ]] ||
    die 'Usage: publish.sh {prepare|push} MANIFEST WORKDIR'
operation=$1
tools_file="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/tools.json"
manifest=$(jq -cesS '
    if length == 1 and (.[0] | type) == "object" then .[0]
    else error("Expected one JSON image manifest") end
' "$2") || die 'Invalid image manifest'
manifest_sha256=$(sha256sum <<< "$manifest" | cut -d ' ' -f 1)

validate_manifest() {
    jq -e '
        def hex: type == "string" and test("^[a-f0-9]{64}$");
        def https: type == "string" and test("^https://[^[:space:][:cntrl:]]+$");
        def nonempty: type == "string" and length > 0;
        (.version | type == "string" and test("^[a-z0-9][a-z0-9._-]{0,127}$"))
        and (.asset_url | https)
        and (.asset_sha256 | hex)
        and (.virtual_size | type == "number" and . > 0 and . <= 9007199254740991 and . == floor)
        and (.repository | type == "string" and test("^ghcr\\.io/[a-z0-9]+([._-]+[a-z0-9]+)*(/[a-z0-9]+([._-]+[a-z0-9]+)*)+$"))
        and (.format == "raw" or .format == "qcow2")
        and (.compression == "none" or .compression == "xz" or .compression == "gzip")
        and (.os_type == "linux" or .os_type == "windows")
        and (.signature | . == null or (
            type == "object"
            and (.checksums_url | https)
            and (.bundle_url | https)
            and (.certificate_identity | nonempty and test("^[^[:space:][:cntrl:]]+$"))
            and (.certificate_oidc_issuer | https)
            and (.asset_name | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._+-]*$"))
        ))
    ' <<< "$manifest" >/dev/null || die 'Invalid image manifest'
}

file_sha256() {
    sha256sum < "$1" | cut -d ' ' -f 1
}

get_https() {
    curl --disable --globoff --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' "$@"
}

download() {
    get_https --retry 3 --output "$2" -- "$1"
}

sample_disk() {
    local allocated available
    allocated=$(du -s --block-size=1 -- "$workdir" | cut -f 1)
    available=$(df --block-size=1 --output=avail -- "$workdir" | awk 'NR == 2 { print $1 }')
    printf '%s\t%s\t%s\n' "$1" "$allocated" "$available" >> "$measurements"
}

finish() {
    local status=$?
    if [[ -n ${sampler_pid:-} ]]; then
        kill "$sampler_pid" 2>/dev/null || true
        wait "$sampler_pid" 2>/dev/null || true
    fi
    if [[ -n ${auth_dir:-} ]]; then
        rm -rf -- "$auth_dir"
    fi
    if [[ -n ${measurements:-} ]]; then
        sample_disk end || true
        awk -F '\t' '
            NR == 2 || $2 > peak { peak = $2 }
            NR == 2 || $3 < minimum { minimum = $3 }
            END {
                if (NR > 1)
                    printf "Disk usage peak: %s allocated bytes, %s minimum filesystem bytes available (sampled)\n", peak, minimum
            }
        ' "$measurements"
    fi
    exit "$status"
}

start_disk_monitor() {
    measurements="$workdir/$operation.disk.tsv"
    trap finish EXIT
    printf 'stage\tallocated_bytes\tavailable_bytes\n' > "$measurements"
    sample_disk start
    (
        while sleep 1; do
            sample_disk periodic
        done
    ) &
    sampler_pid=$!
    mkdir -p -- "$workdir/tmp"
    export TMPDIR="$workdir/tmp"
}

verify_signature() {
    local checksums="$workdir/SHA256SUMS"
    local bundle="$workdir/SHA256SUMS.sigstore.json"
    local signature asset_name signed_sha256
    signature=$(jq -c '.signature' <<< "$manifest")
    asset_name=$(jq -r '.asset_name' <<< "$signature")

    download "$(jq -r '.checksums_url' <<< "$signature")" "$checksums"
    download "$(jq -r '.bundle_url' <<< "$signature")" "$bundle"
    cosign verify-blob --bundle "$bundle" \
        --certificate-identity "$(jq -r '.certificate_identity' <<< "$signature")" \
        --certificate-oidc-issuer "$(jq -r '.certificate_oidc_issuer' <<< "$signature")" \
        "$checksums"
    signed_sha256=$(awk -v name="$asset_name" '
        $2 == name || $2 == "*" name { print $1; matches++ }
        END { if (matches != 1) exit 1 }
    ' "$checksums") || die "Expected one signed checksum for $asset_name"
    [[ $signed_sha256 == "$asset_sha256" ]] || die 'Signed checksum differs from the image manifest'
}

fetch_asset() {
    local path=$1
    if [[ -n ${IMAGE_ASSET:-} ]]; then
        cp --reflink=auto --sparse=always -- "$IMAGE_ASSET" "$path"
    elif [[ $path == "$raw_disk" ]]; then
        get_https -- "$asset_url" | write_sparse "$path"
    else
        download "$asset_url" "$path"
    fi
}

decompress() {
    case $compression in
        xz) xz --decompress --stdout -- "$1" ;;
        gzip) gzip --decompress --stdout -- "$1" ;;
    esac
}

write_sparse() {
    dd of="$1" bs=64K iflag=fullblock conv=sparse status=none
}

convert_qcow2() {
    local qcow2=$1
    qemu-img info -f qcow2 --output=json "$qcow2" | jq -e --argjson size "$virtual_size" '
        .format == "qcow2"
        and .["virtual-size"] == $size
        and .["backing-filename"] == null
        and .["format-specific"].data["data-file"] == null
    ' >/dev/null || die 'Expected a standalone QCOW2 disk of the declared virtual size'

    qemu-img convert -f qcow2 -O raw -S 4096 "$qcow2" "$raw_disk"
    sample_disk converted
    qemu-img compare -f qcow2 -F raw "$qcow2" "$raw_disk"
}

prepare() {
    local asset="$workdir/source.asset"
    local qcow2

    [[ -z $(find "$workdir" -mindepth 1 -maxdepth 1 -print -quit) ]] ||
        die 'Prepare requires an empty work directory'
    start_disk_monitor

    if jq -e '.signature != null' <<< "$manifest" >/dev/null; then
        verify_signature
    fi
    if [[ $format == raw && $compression == none ]]; then
        asset=$raw_disk
    fi
    fetch_asset "$asset"
    [[ $(file_sha256 "$asset") == "$asset_sha256" ]] || die 'Source asset SHA-256 mismatch'
    sample_disk asset-verified

    if [[ $format == qcow2 ]]; then
        qcow2=$asset
        if [[ $compression != none ]]; then
            qcow2="$workdir/source.qcow2"
            decompress "$asset" > "$qcow2"
            sample_disk decompressed
        fi
        convert_qcow2 "$qcow2"
    elif [[ $compression != none ]]; then
        decompress "$asset" | write_sparse "$raw_disk"
        sample_disk decompressed
    fi

    [[ $(stat --format=%s -- "$raw_disk") == "$virtual_size" ]] ||
        die 'Raw disk size differs from the declared virtual size'
    if cmp -s -n 4 -- "$raw_disk" <(printf 'QFI\373'); then
        die 'Expected a raw disk, but its header would be treated as QCOW2 by swiftctl'
    fi
    file_sha256 "$raw_disk" > "$workdir/raw.sha256"
    printf '%s\n' "$manifest_sha256" > "$workdir/prepared-manifest.sha256"
    printf 'Source asset SHA-256: %s\nRaw SHA-256: %s\nRaw logical size: %s bytes\n' \
        "$asset_sha256" "$(< "$workdir/raw.sha256")" "$virtual_size"
}

registry_manifest_status() {
    local token
    local media_types='application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.artifact.manifest.v1+json'
    token=$(
        printf 'user = "%s:%s"\n' "$GHCR_USER" "$ghcr_secret" |
            curl --disable --config - --fail --silent --show-error --get \
                --data-urlencode 'service=ghcr.io' \
                --data-urlencode "scope=repository:${repository#ghcr.io/}:pull,push" \
                https://ghcr.io/token |
            jq -er '(.token // .access_token) | select(type == "string" and test("^[A-Za-z0-9_./~+=-]+$"))'
    ) || die 'Could not obtain an authenticated GHCR token'
    printf 'Authorization: Bearer %s\n' "$token" > "$auth_dir/header"
    curl --disable --silent --show-error --header "@$auth_dir/header" \
        --header "Accept: $media_types" --output "$auth_dir/manifest.json" \
        --write-out '%{http_code}' "https://ghcr.io/v2/${repository#ghcr.io/}/manifests/$version"
}

push() {
    local status swift_version swift_sha256
    local swiftctl="$workdir/swiftctl"
    local declared_raw_sha256 reported_digest registry_digest

    ghcr_secret=${GHCR_TOKEN:-}
    unset GHCR_TOKEN
    [[ ${GHCR_USER:-} =~ ^[A-Za-z0-9-]+$ && $ghcr_secret =~ ^[A-Za-z0-9_.-]+$ ]] ||
        die 'Set GHCR_USER and GHCR_TOKEN to the workflow credentials'
    [[ ! -e $workdir/manifest.digest ]] || die 'Work directory already contains a published manifest digest'
    [[ -f $workdir/prepared-manifest.sha256 &&
       $(< "$workdir/prepared-manifest.sha256") == "$manifest_sha256" ]] ||
        die 'Prepare this manifest before publishing'
    [[ -f $raw_disk && -f $workdir/raw.sha256 ]] || die 'Prepared raw disk or its checksum is missing'
    declared_raw_sha256=$(< "$workdir/raw.sha256")
    [[ $declared_raw_sha256 =~ ^[a-f0-9]{64}$ ]] || die 'Invalid prepared raw checksum'
    start_disk_monitor
    [[ $(stat --format=%s -- "$raw_disk") == "$virtual_size" &&
       $(file_sha256 "$raw_disk") == "$declared_raw_sha256" ]] ||
        die 'Prepared raw disk differs from the verified disk'

    swift_version=$(jq -er '.swiftctl.version | strings | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' "$tools_file") ||
        die 'Invalid swiftctl version in tools.json'
    swift_sha256=$(jq -er '.swiftctl.sha256 | strings | select(test("^[a-f0-9]{64}$"))' "$tools_file") ||
        die 'Invalid swiftctl SHA-256 in tools.json'
    download "https://github.com/kubeswift-io/kubeswift/releases/download/v$swift_version/swiftctl-linux-amd64" "$swiftctl"
    [[ $(file_sha256 "$swiftctl") == "$swift_sha256" ]] || die 'swiftctl SHA-256 mismatch'
    chmod u+x -- "$swiftctl"

    auth_dir=$(mktemp -d "$workdir/ghcr.XXXXXX")
    status=$(registry_manifest_status) || die 'Could not determine whether the version tag exists'
    case $status in
        200) die "Version tag already exists: $repository:$version" ;;
        404) jq -e '
            .errors | type == "array" and length > 0
                and all(.[]; .code == "MANIFEST_UNKNOWN" or .code == "NAME_UNKNOWN")
        ' "$auth_dir/manifest.json" >/dev/null ||
            die 'GHCR returned an ambiguous 404 when checking the version tag' ;;
        *) die "GHCR returned HTTP $status when checking the version tag" ;;
    esac

    # Give swiftctl only the release credentials via its ORAS Docker config.
    printf '%s:%s' "$GHCR_USER" "$ghcr_secret" | base64 -w0 |
        jq -Rc '{auths: {"ghcr.io": {auth: .}}}' > "$auth_dir/config.json"
    sample_disk before-push
    DOCKER_CONFIG="$auth_dir" "$swiftctl" image publish "$raw_disk" \
        --to "$repository" --tag "$version" --os-type "$os_type" | tee "$workdir/swiftctl.log"
    sample_disk uploaded

    reported_digest=$(awk '$1 == "digest:" { print $2 }' "$workdir/swiftctl.log")
    [[ $reported_digest =~ ^sha256:[a-f0-9]{64}$ ]] || die 'Could not read the OCI digest from swiftctl output'
    status=$(registry_manifest_status) || die 'Could not resolve the published version tag'
    [[ $status == 200 ]] || die "Published version tag returned HTTP $status"
    registry_digest="sha256:$(file_sha256 "$auth_dir/manifest.json")"
    [[ $registry_digest == "$reported_digest" ]] || die 'GHCR manifest differs from the digest reported by swiftctl'
    printf '%s\n' "$registry_digest" > "$workdir/manifest.digest"
    printf 'Published %s@%s\n' "$repository" "$registry_digest"
}

validate_manifest
version=$(jq -r '.version' <<< "$manifest")
asset_url=$(jq -r '.asset_url' <<< "$manifest")
asset_sha256=$(jq -r '.asset_sha256' <<< "$manifest")
virtual_size=$(jq -r '.virtual_size' <<< "$manifest")
repository=$(jq -r '.repository' <<< "$manifest")
format=$(jq -r '.format' <<< "$manifest")
compression=$(jq -r '.compression' <<< "$manifest")
os_type=$(jq -r '.os_type' <<< "$manifest")
mkdir -p -- "$3"
workdir=$(cd -- "$3" && pwd -P)
raw_disk="$workdir/disk.raw"
"$operation"
