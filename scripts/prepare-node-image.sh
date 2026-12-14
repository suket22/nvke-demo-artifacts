#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
umask 077

if [[ $# != 2 ]]; then
  echo "Usage: $0 SOURCE_ARTIFACT_DIR DESTINATION_ARTIFACT_DIR" >&2
  exit 2
fi
for tool in jq sha256sum virt-sysprep virt-sparsify; do
  command -v "$tool" >/dev/null || { echo "Required tool missing: $tool" >&2; exit 1; }
done
source_dir=$(cd "$1" && pwd -P)
destination_dir=$2
filename=nvke-node-image-amd64.qcow2
metadata=$source_dir/$filename.build.json
source_sha256=$(jq -er '.artifact.sha256 | select(test("^[a-f0-9]{64}$"))' "$metadata")
jq -e --arg filename "$filename" '
  .schemaVersion == 1 and .artifact.filename == $filename and
  .artifact.platform == "linux/amd64" and .build.kind == "local-poc"
' "$metadata" >/dev/null
actual_source_sha256=$(sha256sum "$source_dir/$filename")
if [[ ${actual_source_sha256%% *} != "$source_sha256" ||
  $(awk 'NR == 1 {print $1}' "$source_dir/$filename.sha256") != "$source_sha256" ]]; then
  echo 'Source image, checksum file and build metadata must agree.' >&2
  exit 1
fi
if [[ -e $destination_dir ]]; then
  echo 'Destination already exists; choose a new artifact directory.' >&2
  exit 1
fi
mkdir -p "$(dirname "$destination_dir")"
mkdir "$destination_dir"
destination_dir=$(cd "$destination_dir" && pwd -P)
# Keep scratch on the destination filesystem, rather than a memory-backed /tmp.
workspace=$(mktemp -d "$destination_dir/.prepare.XXXXXX")
trap 'rm -rf -- "$workspace"' EXIT
cp --reflink=auto --sparse=always "$source_dir/$filename" "$workspace/input.qcow2"
chmod u+w "$workspace/input.qcow2"

operations=ssh-hostkeys,ssh-userdir,logfiles,bash-history,machine-id,dhcp-client-state,utmp,customize
delete_paths=(/var/log/installer /var/lib/cloud /var/log/journal
  /var/lib/systemd/random-seed /etc/ssl/private/ssl-cert-snakeoil.key
  /etc/ssl/certs/ssl-cert-snakeoil.pem)
delete_args=()
for path in "${delete_paths[@]}"; do delete_args+=(--delete "$path"); done
sysprep_version=$(virt-sysprep --version)
sparsify_version=$(virt-sparsify --version)
# --operations selects only this explicit list. --delete tolerates absent paths.
virt-sysprep --format qcow2 -a "$workspace/input.qcow2" \
  --operations "$operations" "${delete_args[@]}" --truncate /etc/machine-id
virt-sparsify --compress --format qcow2 --convert qcow2 --tmp "$workspace" \
  "$workspace/input.qcow2" "$destination_dir/$filename"

checksum=$(sha256sum "$destination_dir/$filename")
checksum=${checksum%% *}
printf '%s  %s\n' "$checksum" "$filename" > "$destination_dir/$filename.sha256"
deletes_json=$(printf '%s\n' "${delete_paths[@]}" | jq -Rsc 'split("\n")[:-1]')
jq --arg checksum "$checksum" --arg sourceSHA256 "$source_sha256" \
  --arg operations "$operations" --argjson deletes "$deletes_json" \
  --arg sysprep "$sysprep_version" --arg sparsify "$sparsify_version" '
  .artifact.sha256 = $checksum |
  .preparation = {
    kind: "sanitized-derivative", sourceSHA256: $sourceSHA256,
    operations: {virtSysprep: ($operations | split(",")), deletePaths: $deletes,
      truncatePaths: ["/etc/machine-id"],
      virtSparsify: ["--compress", "--format", "qcow2", "--convert", "qcow2"]},
    toolVersions: {"virt-sysprep": $sysprep, "virt-sparsify": $sparsify}
  }
' "$metadata" > "$destination_dir/$filename.build.json"
printf 'Prepared local POC derivative: %s\n' "$destination_dir"
printf 'QCOW2 SHA256: %s\n' "$checksum"
echo 'Audit the prepared disk read-only before uploading; this step does not establish audit results.'
