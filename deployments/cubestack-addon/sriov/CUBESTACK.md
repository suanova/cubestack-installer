# sriov-network-operator chart (vendored, original tarball)

- Upstream: `k8snetworkplumbingwg/sriov-network-operator`
- Version: `v1.7.0` (chart `1.7.0`, appVersion `v1.7.0`)
- Source: `oci://ghcr.io/k8snetworkplumbingwg/sriov-network-operator-chart:1.7.0`
- OCI manifest digest: `sha256:728f9f4d7d142f52325cd716040275cc883f3b9f8dbcecfb4c7e19f4e907b1ff`
  (recorded in `sriov-network-operator-chart-1.7.0.tgz.digest`, the `Digest:` Helm reports)
- Chart layer / tarball sha256: `sha256:7e5e841809226a80766677e0d297bad2f216992f7f2d1d1a9855bb5a398de529`

The repository keeps the **original chart tarball** only. At deploy time
`32_sriov_passthrough.sh` unpacks it into a temporary directory to pre-apply the
CRDs and writes the image/operator overrides into a temporary `values.yaml`
then runs `helm upgrade --install` against the tarball. No extracted chart YAML
is committed.

Refresh (only on a version bump):

```bash
out="$(helm pull oci://ghcr.io/k8snetworkplumbingwg/sriov-network-operator-chart \
  --version 1.7.0 -d deployments/cubestack-addon/sriov/ 2>&1)"
printf '%s\n' "${out}" | sed -n 's/^Digest:[[:space:]]*//p' \
  > deployments/cubestack-addon/sriov/sriov-network-operator-chart-1.7.0.tgz.digest
# then submit the diff and update SRIOV_VERSION / image tags in versions/base.yaml
```

The chart's `values.yaml` at `1.7.0` already pins the component images
(`sriov-cni:v2.10.0`, `sriov-network-device-plugin:v3.11.0`, ...), but the module
rewrites every image to the in-cluster registry at install time; the pins are
kept only as the upstream reference used by `versions/base.yaml`.
