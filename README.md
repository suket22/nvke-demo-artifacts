# NVKE demo artifacts

Customer-owned build definitions for an NVKE and NICo Karpenter proof of concept.
The source commits and tool versions are recorded in [sources.json](sources.json).
These are ordinary POC artifacts; the component workflow does not produce an NVKR release.

The component workflow builds only `linux/amd64`:

| Artifact | GHCR repository | Source |
| --- | --- | --- |
| NVKE controller image | `ghcr.io/suket22/nvke-demo/controller` | NVKE fork at the locked commit |
| NICo Karpenter provider image | `ghcr.io/suket22/nvke-demo/karpenter-provider-nico` | Provider at the locked commit |
| NVKE controller Helm chart | `ghcr.io/suket22/nvke-demo/charts/nvke-controller` | Chart from the same NVKE commit |
| nvkectl executable and checksum | `ghcr.io/suket22/nvke-demo/nvkectl` | CLI from the same NVKE commit |

The workflow publishes no profiles image. The NVKE controller image contains an
empty `/profiles` directory. Node provisioning also needs suitable public or
customer-supplied profiles, release resources, and node images.

## Build and publish components

Run the manual **Publish demo components** workflow:

```sh
gh workflow run publish.yaml --repo suket22/nvke-demo-artifacts
gh run list --repo suket22/nvke-demo-artifacts --workflow publish.yaml
```

GitHub-hosted Ubuntu jobs build the controller and provider images independently.
A third job packages the controller chart and builds `nvkectl` using its maintained
Makefile target. All three use immutable source commits. Publication uses the run's
`GITHUB_TOKEN` with job-scoped package publication permission. The workflow needs
no NVIDIA account or registry credentials.

The version in `sources.json` names the image tags and CLI artifact tag. The
chart uses that version without its leading `v`. Change the version before
publishing changed source or build definitions. The run summary records image
digests; use those digest references for deployments. Downloadable workflow artifacts
preserve image metadata, the packaged chart, CLI bytes, checksums and digest records.
For each new GHCR package, use **Package settings → Change visibility → Public**
before anonymous consumers pull it.

## Retrieve the artifacts

Use Docker, Helm 4.2.4, and ORAS 1.3.3. The current locked version is shown below:

```sh
VERSION=v0.1.0-poc.20261211
ROOT=ghcr.io/suket22/nvke-demo
docker pull "$ROOT/controller:$VERSION"
docker pull "$ROOT/karpenter-provider-nico:$VERSION"
helm pull "oci://$ROOT/charts/nvke-controller" --version "${VERSION#v}"
mkdir -p downloaded-cli
oras pull "$ROOT/nvkectl:$VERSION-linux-amd64" --output downloaded-cli
(cd downloaded-cli && sha256sum -c nvkectl-linux-amd64.sha256)
chmod +x downloaded-cli/nvkectl-linux-amd64
downloaded-cli/nvkectl-linux-amd64 version
```

The CLI executable runs on Linux amd64. The chart's packaged defaults point at
the controller image in this personal GHCR namespace; the source chart is
unchanged. Existing deployments should preserve their resource naming settings
when selecting the matching chart. Setting the chart's `image.repository` and
`image.digest` selects an immutable controller image.

The provider uses Karpenter `v1.13.0`. Install that version's upstream Karpenter
CRDs and the provider CRD from the locked provider source. Its example controller
manifest uses a local image and `imagePullPolicy: Never`; set the published
provider image and a suitable pull policy before using it on a cluster.

The NVKE opt-in integration installs the provider from an operator-supplied
manifest ConfigMap. It still needs NICo credentials, reachable NICo and tenant
API endpoints, and worker images with compatible kubeadm, containerd and CNI
prerequisites.

## Build and publish a node image

The separate local build script invokes the maintained wrapper at the locked
NVKR commit. It needs native Linux amd64, Docker, and access to `/dev/kvm`:

```sh
bash scripts/build-node-image.sh demo-20261211 1
```

The script retains the Ubuntu 26.04 non-FDE QCOW2, its checksum, and a build
record under `.artifacts/node-image/demo-20261211/`. The disk and package source
pins come from NVKR's frozen catalog and can differ from the controller fork.

Upload the QCOW2 and matching `.build.json` record to a GitHub Release in this
repository. Then publish those assets to GHCR using their expected checksum:

```sh
gh workflow run publish-node-image.yaml --repo suket22/nvke-demo-artifacts \
  -f release_tag=NODE_IMAGE_TAG \
  -f filename=nvke-node-image-amd64.qcow2 \
  -f sha256=EXPECTED_SHA256
```

This workflow verifies the checksum and build record, then publishes
`ghcr.io/suket22/nvke-demo/node-image:NODE_IMAGE_TAG` as a downloadable disk
artifact. It does not build the disk on the GitHub-hosted runner. The component
publication workflow runs independently of this optional node-image path.
