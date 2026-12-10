#!/usr/bin/env bash
set -euo pipefail

issuer=https://token.actions.githubusercontent.com
identity=https://github.com/shednet/kubeswift-images/.github/workflows/golden-images.yml@refs/heads/main

if [[ $# != 2 || ! ${2:-} =~ ^ghcr\.io/shednet/kubeswift-images/[a-z0-9._-]+@sha256:[0-9a-f]{64}$ ]]; then
    echo "Usage: $0 {sign|verify} GHCR_REPOSITORY@sha256:DIGEST" >&2
    exit 2
fi

reference=$2
verify_signature() {
    cosign verify --certificate-oidc-issuer "$issuer" \
        --certificate-identity "$identity" "$reference" > /dev/null
    printf 'Verified workflow signature for %s\n' "$reference"
}

case $1 in
    sign)
        if [[ ${GITHUB_SERVER_URL:-}/${GITHUB_WORKFLOW_REF:-} != "$identity" ]]; then
            echo "Signing requires the golden-image workflow on shednet/kubeswift-images main." >&2
            exit 1
        fi
        cosign sign --yes --oidc-provider=github-actions "$reference"
        verify_signature
        ;;
    verify)
        verify_signature
        ;;
    *)
        echo "Expected sign or verify." >&2
        exit 2
        ;;
esac
