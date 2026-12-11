#!/usr/bin/env bash
# Publish an operator-supplied local POC build, not an official or signed NVKR release.
set +x
set -euo pipefail

if [[ $# != 3 ]]; then
  echo "Usage: $0 RELEASE_TAG QCOW2_FILENAME SHA256" >&2
  exit 2
fi

release_tag=$1
filename=$2
expected_sha256=$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')
[[ $release_tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || { echo 'Invalid release/OCI tag' >&2; exit 2; }
[[ $filename =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*\.qcow2$ ]] || { echo 'Expected a qcow2 filename without a directory' >&2; exit 2; }
[[ $expected_sha256 =~ ^[a-f0-9]{64}$ ]] || { echo 'Expected a SHA256 with 64 hexadecimal characters' >&2; exit 2; }

: "${GH_TOKEN:?Use the workflow built-in GITHUB_TOKEN as GH_TOKEN}"
: "${GITHUB_ACTOR:?GITHUB_ACTOR is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GITHUB_SHA:?GITHUB_SHA is required}"

image=ghcr.io/suket22/nvke-demo/node-image
metadata_filename=$filename.build.json
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
export DOCKER_CONFIG=$workspace/docker-config
mkdir -m 700 "$DOCKER_CONFIG"

gh release download "$release_tag" --repo "$GITHUB_REPOSITORY" \
  --pattern "$filename*" --dir "$workspace"

# Release assets must each stay under 2 GiB. Accept a direct disk or the
# zero-padded parts produced by `split -b 1900M -d -a 3` on the build host.
python3 - "$workspace" "$filename" <<'PY'
from pathlib import Path
import shutil
import sys

directory, filename = sys.argv[1:]
directory = Path(directory)
disk = directory / filename
if not disk.is_file():
    parts = sorted(directory.glob(f"{filename}.part-*"))
    if not parts:
        raise SystemExit("Release contains neither the qcow2 nor its numbered parts")
    for index, part in enumerate(parts):
        if part.name != f"{filename}.part-{index:03d}":
            raise SystemExit("Expected contiguous, zero-padded parts starting at part-000")
    with disk.open("wb") as target:
        for part in parts:
            with part.open("rb") as source:
                shutil.copyfileobj(source, target, length=1024 * 1024)
            part.unlink()  # Reclaim each downloaded part as the disk is assembled.
PY

actual_sha256=$(shasum -a 256 "$workspace/$filename" | awk '{print $1}')
if [[ $actual_sha256 != "$expected_sha256" ]]; then
  echo 'qcow2 checksum mismatch; no image was published' >&2
  exit 1
fi

# Validate the accompanying build record before authenticating to the registry.
# This records supplied provenance; it is not a signature or build attestation.
python3 - "$workspace" "$filename" "$expected_sha256" "$release_tag" <<'PY'
import datetime
import json
import os
from pathlib import Path
import re
import sys

directory, filename, checksum, tag = sys.argv[1:]
directory = Path(directory)
with (directory / f"{filename}.build.json").open(encoding="utf-8") as source:
    metadata = json.load(source)
if metadata.get("schemaVersion") != 1:
    raise SystemExit("Unsupported build metadata schema")
artifact = metadata["artifact"]
if artifact != {"filename": filename, "sha256": checksum, "platform": "linux/amd64"}:
    raise SystemExit("Build metadata filename, checksum or platform does not match")
nvkr = metadata["nvkr"]
if nvkr["repository"] != "https://github.com/dsx-ai-factory/nvkr.git":
    raise SystemExit("Expected the public NVKR source repository")
if not re.fullmatch(r"[a-f0-9]{40}", nvkr["commit"]):
    raise SystemExit("Expected a pinned NVKR source commit")
if metadata["build"]["kind"] != "local-poc":
    raise SystemExit("Expected a local POC build record")

repository = os.environ["GITHUB_REPOSITORY"]
source_url = f"https://github.com/{repository}"
annotations = {
    "org.opencontainers.image.title": filename,
    "org.opencontainers.image.description": "Locally NVKR-built amd64 qcow2 for a personal POC; not an official NVKR release or signed artifact.",
    "org.opencontainers.image.source": source_url,
    "org.opencontainers.image.revision": os.environ["GITHUB_SHA"],
    "org.opencontainers.image.version": tag,
    "org.opencontainers.image.created": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "org.opencontainers.image.url": f"{source_url}/releases/tag/{tag}",
    "io.nvke-demo.node-image.sha256": checksum,
    "io.nvke-demo.node-image.platform": "linux/amd64",
    "io.nvke-demo.nvkr.source": nvkr["repository"],
    "io.nvke-demo.nvkr.revision": nvkr["commit"],
    "io.nvke-demo.provenance.kind": "operator-supplied-local-poc-build-record",
}
if os.environ.get("GITHUB_RUN_ID"):
    annotations["io.nvke-demo.publish.run"] = f"{source_url}/actions/runs/{os.environ['GITHUB_RUN_ID']}"
(directory / "annotations.json").write_text(json.dumps({"$manifest": annotations}) + "\n", encoding="utf-8")
(directory / f"{filename}.sha256").write_text(f"{checksum}  {filename}\n", encoding="utf-8")
PY

printf '%s' "$GH_TOKEN" | oras login ghcr.io --username "$GITHUB_ACTOR" --password-stdin
cd "$workspace"
oras push "$image:$release_tag" \
  --artifact-type application/vnd.nvke-demo.node-image.v1 \
  --artifact-platform linux/amd64 \
  --annotation-file annotations.json \
  "$filename:application/x-qemu-disk" \
  "$filename.sha256:text/plain" \
  "$metadata_filename:application/json"

digest=$(oras resolve "$image:$release_tag")
[[ $digest =~ ^sha256:[a-f0-9]{64}$ ]] || { echo 'Registry returned an invalid OCI digest' >&2; exit 1; }
immutable_reference=$image@$digest
echo "Published $image:$release_tag (qcow2 SHA256: $expected_sha256)"
echo "Immutable OCI reference: $immutable_reference"
if [[ -n ${GITHUB_OUTPUT:-} ]]; then
  {
    printf 'manifest_digest=%s\n' "$digest"
    printf 'image_reference=%s\n' "$immutable_reference"
  } >> "$GITHUB_OUTPUT"
fi
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    echo '### Local POC node image'
    echo
    echo "Reference: \`$image:$release_tag\`"
    echo "Immutable OCI reference: \`$immutable_reference\`"
    echo "qcow2 SHA256: \`$expected_sha256\`"
    echo
    echo 'The OCI artifact includes the qcow2, checksum and operator-supplied build record. It is not an official NVKR release or signed artifact.'
    echo 'New personal GHCR packages default to private; use package Settings → Change visibility → Public before anonymous pulls.'
  } >> "$GITHUB_STEP_SUMMARY"
fi
