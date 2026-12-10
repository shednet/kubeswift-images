# KubeSwift images

Build and publish virtual machine disks as KubeSwift golden images in GitHub Container Registry (GHCR). Each image has its own package and each version has its own tag.

## Add an image version

Commit a manifest at `images/IMAGE/VERSION.json`. Use lowercase names and tags. Cosign reserves tags of the form `sha256-<64 hex digits>` for signature discovery. For example, `images/cloud-base/1.0.0.json` would look like this with your real disk URL and SHA-256.

```json
{
  "version": "1.0.0",
  "repository": "ghcr.io/shednet/kubeswift-images/cloud-base",
  "asset_url": "https://example.com/cloud-base-1.0.0.qcow2.xz",
  "asset_sha256": "REPLACE_WITH_THE_SOURCE_FILE_SHA256",
  "format": "qcow2",
  "compression": "xz",
  "os_type": "linux"
}
```

- `format` is `raw` or `qcow2`. The QCOW2 disk must be self-contained.
- `compression` is `none`, `xz`, or `gzip`.
- `os_type` is `linux` or `windows`.
- `asset_sha256` is the SHA-256 of the HTTPS download as served, including compression.

For upstreams that sign checksum lists with Sigstore, add an optional `signature` object with `checksums_url`, `bundle_url`, `certificate_identity`, `certificate_oidc_issuer`, and `asset_name`. The script verifies the signature and checks that the listed SHA-256 matches the manifest.

## Run the workflow

Pushing a new or changed manifest under `images/IMAGE/VERSION.json` to `main` publishes that image version automatically. The job prepares the disk, pushes it to GHCR, signs and verifies the OCI digest, then pulls by digest and checks the reconstructed disk’s SHA-256. It uses the workflow token for the pull, so this check also works for private packages. An existing version tag causes the publish to fail. Use a new version for a different disk.

The workflow also supports manual runs.

1. Open **Publish golden images** in Actions. Enter the image and version, and choose **prepare** to check the source and build a sparse raw disk. The workflow infers the disk size and reports it alongside the raw SHA-256 and sampled disk usage.
2. Choose **publish** with the same image and version to run the same publish pipeline on demand. The workflow serializes runs for each image version and gives the immutable pull reference and checksums in the summary.
3. To repeat the disk check after a publish, choose **verify** with the image, version, OCI digest, and raw SHA-256 from the publish summary. Verification is anonymous for public packages. For a private package, enable **Use the workflow token when verifying a private package**.

Repeat the workflow for each image or version. Keep disk files out of Git. The workflow retains only logs and summaries.

### Retry signing

If the disk upload succeeded but signing or the post-upload tag check failed, choose **retry-signing** with the same image, version, and OCI manifest digest from the original run. Find the digest in the upload summary. If the run failed before writing the summary, copy the `sha256:…` value from the `swiftctl` digest line in the **Publish to GHCR** step log.

The retry checks that the current version tag resolves to that exact digest, then signs and verifies it. It skips disk preparation and upload.

Verification trusts the GitHub Actions issuer `https://token.actions.githubusercontent.com` and the exact workflow identity `https://github.com/shednet/kubeswift-images/.github/workflows/golden-images.yml@refs/heads/main`.

## Run locally

On Linux, use Bash, curl, jq, GNU coreutils, QEMU's `qemu-img`, and the appropriate decompressor. Install Cosign if the manifest declares a signature.

```bash
manifest=images/cloud-base/1.0.0.json
work=$(mktemp -d)
scripts/publish.sh prepare "$manifest" "$work"
```

Set `IMAGE_ASSET` to a local copy to skip downloading the source file. The same SHA-256 check applies.

For a public package, install Cosign v3 and pass the OCI digest and expected raw SHA-256 to the verifier. It uses Docker by default. Set `CONTAINER_ENGINE=podman` for rootless Podman.

```bash
scripts/verify.sh "$manifest" "$(mktemp -d)" "$OCI_DIGEST" "$RAW_SHA256"
```
