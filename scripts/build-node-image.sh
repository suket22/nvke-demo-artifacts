#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${repo_root}"

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo 'Usage: scripts/build-node-image.sh ATTEMPT [JOBS]' >&2
  echo 'Build one Ubuntu 26.04 non-FDE amd64 QCOW2 on native Linux with Docker/KVM.' >&2
  echo 'NVKR_CHECKOUT optionally selects an existing clean checkout at the locked commit.' >&2
  exit 2
fi
attempt="$1"
jobs="${2:-1}"
if [[ ! "${attempt}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ || ! "${jobs}" =~ ^[1-9][0-9]*$ ]]; then
  echo 'Use an alphanumeric attempt name with optional dots, underscores or hyphens, and positive JOBS.' >&2
  exit 2
fi
if [[ "$(uname -s)" != Linux || "$(uname -m)" != x86_64 ]]; then
  echo 'This build requires native Linux amd64.' >&2
  exit 1
fi
for tool in git jq docker sha256sum; do
  command -v "${tool}" >/dev/null || { echo "Required tool missing: ${tool}" >&2; exit 1; }
done
if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
  echo 'The build user must already have read/write access to /dev/kvm.' >&2
  exit 1
fi

nvkr_repository="$(jq -er '.nvkr.repository' sources.json)"
nvkr_commit="$(jq -er '.nvkr.commit | select(test("^[0-9a-f]{40}$"))' sources.json)"
nvkr_checkout="${NVKR_CHECKOUT:-${repo_root}/.work/nvkr}"
if [[ "${nvkr_checkout}" != /* ]]; then
  nvkr_checkout="${repo_root}/${nvkr_checkout}"
fi
artifact_dir="${repo_root}/artifacts/node-image/${attempt}"
if [[ -e "${artifact_dir}" ]]; then
  echo 'Artifact destination already exists; choose a new attempt name.' >&2
  exit 1
fi

if [[ ! -e "${nvkr_checkout}" ]]; then
  mkdir -p "$(dirname "${nvkr_checkout}")"
  git init "${nvkr_checkout}"
  git -C "${nvkr_checkout}" remote add origin "${nvkr_repository}"
  git -C "${nvkr_checkout}" fetch --depth=1 origin "${nvkr_commit}"
  git -C "${nvkr_checkout}" checkout --detach FETCH_HEAD
fi
if [[ "$(git -C "${nvkr_checkout}" rev-parse HEAD)" != "${nvkr_commit}" ]]; then
  echo 'NVKR_CHECKOUT must already be at the commit locked in sources.json.' >&2
  exit 1
fi
if [[ -n "$(git -C "${nvkr_checkout}" status --porcelain)" ]]; then
  echo 'Use a clean NVKR checkout; the build does not modify source inputs.' >&2
  exit 1
fi

# The maintained wrapper owns resource admission, the source-locked native
# Packer toolchain, complete material selection and immutable attempt capture.
# Its disk/package source pins intentionally differ from the controller fork.
CONTAINER_RUNTIME=docker NVKE_OS_ARCH=amd64 NVKE_OS_UBUNTU_VERSION=26.04 \
  "${nvkr_checkout}/scripts/nvke-os-local.sh" "${attempt}" "${jobs}"

filename=nvke-node-image-amd64.qcow2
disk="${nvkr_checkout}/.nvkr/runs/${attempt}/outputs/${filename}"
if [[ ! -f "${disk}" || -L "${disk}" ]]; then
  echo 'The completed Run did not retain the expected QCOW2.' >&2
  exit 1
fi

# Query the frozen catalog rather than claiming the current controller source
# built the image. This record describes a local POC build, not a signed Release.
runner="${nvkr_checkout}/.nvkr/bootstrap/${attempt}/nvkr"
catalog="${nvkr_checkout}/.nvkr/inputs/${attempt}/inputs/catalogs/node-images"
source_pins='{}'
for source in nvke-os nvke-cni-calico-source nvke-kubeadm-distro-source nvke-doca-ovs-source nvke-spire-agent-source nvidia-workload-identity ovn-kubernetes-diagnostic; do
  pin="$("${runner}" catalog inspect --catalog "${catalog}" --source "${source}" --format json)"
  source_pins="$(jq -cen --argjson pins "${source_pins}" --arg source "${source}" --argjson pin "${pin}" \
    '$pins + {($source): $pin}')"
done
checksum="$(sha256sum "${disk}")"
checksum="${checksum%% *}"
mkdir -p "$(dirname "${artifact_dir}")"
mkdir "${artifact_dir}"
cp "${disk}" "${artifact_dir}/${filename}"
printf '%s  %s\n' "${checksum}" "${filename}" >"${artifact_dir}/${filename}.sha256"
jq -n --arg filename "${filename}" --arg sha256 "${checksum}" \
  --arg repository "${nvkr_repository}" --arg commit "${nvkr_commit}" \
  --arg attempt "${attempt}" --argjson sourcePins "${source_pins}" \
  '{schemaVersion: 1, artifact: {filename: $filename, sha256: $sha256, platform: "linux/amd64"},
    nvkr: {repository: $repository, commit: $commit},
    build: {kind: "local-poc", attempt: $attempt,
      definition: "inputs/definitions/diagnostics/os-amd64.yaml",
      environment: "inputs/environments/local-linux-amd64-kvm.yaml"}, sourcePins: $sourcePins}' \
  >"${artifact_dir}/${filename}.build.json"
(
  cd "${artifact_dir}"
  sha256sum --check "${filename}.sha256"
)
printf 'Local, unqualified QCOW2 and build record: %s\n' "${artifact_dir}"
printf 'Original NVKR Run: %s/.nvkr/runs/%s/lifecycle.json\n' "${nvkr_checkout}" "${attempt}"
