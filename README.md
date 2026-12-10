# KubeSwift images

Build and publish virtual machine disks as KubeSwift golden images in GitHub Container Registry (GHCR). Each image has its own package and each version has its own tag.

## Add an image version

Commit a manifest at `images/IMAGE/VERSION.json`. Use lowercase names and tags. For example, `images/cloud-base/1.0.0.json` would look like this with your real disk URL, SHA-256, and logical disk size.

```json
{
  "version": "1.0.0",
  "repository": "ghcr.io/shednet/kubeswift-images/cloud-base",
  "asset_url": "https://example.com/cloud-base-1.0.0.qcow2.xz",
  "asset_sha256": "REPLACE_WITH_THE_SOURCE_FILE_SHA256",
  "virtual_size": 8589934592,
  "format": "qcow2",
  "compression": "xz",
  "os_type": "linux"
}
```

- `format` is `raw` or `qcow2`. The QCOW2 disk must be self-contained.
- `compression` is `none`, `xz`, or `gzip`.
- `virtual_size` is the uncompressed disk capacity in bytes, as reported by `qemu-img info`.
- `os_type` is `linux` or `windows`.
- `asset_sha256` is the SHA-256 of the HTTPS download as served, including compression.

For upstreams that sign checksum lists with Sigstore, add an optional `signature` object with `checksums_url`, `bundle_url`, `certificate_identity`, `certificate_oidc_issuer`, and `asset_name`. The script verifies the signature and checks that the listed SHA-256 matches the manifest.

## Run the workflow

1. Open **Publish golden images** in Actions. Enter the image and version, and choose **prepare** to check the source and build a sparse raw disk. The job summary shows the raw SHA-256 and sampled disk usage.
2. Choose **publish** with the same image and version to push to GHCR. The summary gives the immutable pull reference and both checksums. The workflow serializes publishes for each image, refuses existing tags, and uses the repository’s workflow token.
3. For public access, set the package visibility to **Public** in GitHub. Then choose **verify** with the image, version, OCI digest, and raw SHA-256 from the publish summary. The reader pulls anonymously and checks the reconstructed disk.

Repeat the workflow for each image or version. Keep disk files out of Git. The workflow retains only logs and summaries.

## Run locally

On Linux, use Bash, curl, jq, GNU coreutils, QEMU's `qemu-img`, and the appropriate decompressor. Install Cosign if the manifest declares a signature.

```bash
manifest=images/cloud-base/1.0.0.json
work=$(mktemp -d)
scripts/publish.sh prepare "$manifest" "$work"
```

Set `IMAGE_ASSET` to a local copy to skip downloading the source file. The same SHA-256 check applies.

For a public package, pass its OCI digest and expected raw SHA-256 to the verifier. It uses Docker by default. Set `CONTAINER_ENGINE=podman` for rootless Podman.

```bash
scripts/verify.sh "$manifest" "$(mktemp -d)" "$OCI_DIGEST" "$RAW_SHA256"
```
