# Zero Trust SNAP storage (VirtioFS over NFS)

The automation can deploy the NVIDIA DOCA SNAP storage stack in **Zero Trust**
mode, exposing an NFS export to the DPU hosts as VirtioFS devices.

This feature is **opt-in** and currently supports the VirtioFS emulation mode
with an external NFS backend. NVMe emulation is not enabled by this path.

> In DPF terminology this is the *non-trusted host* storage scenario: the host
> OS is not managed by DPF, so there is no SNAP CSI plugin, no StorageClass and
> no PVC flow on the host. Volumes are requested with the DPF `DPUVolume` and
> `DPUVolumeAttachment` APIs, and a user-provided script on the host prepares
> and mounts the emulated device.

## What gets deployed

DPU cluster (through the `DPUDeployment`):

| Component | Purpose |
|---|---|
| `doca-snap` | DOCA SNAP service |
| `snap-node-driver` | Exposes/attaches volumes through SNAP on the DPU |
| `fs-storage-dpu-plugin` | NVIDIA filesystem storage vendor plugin |
| `nfs-csi-controller-dpu` | NFS CSI controller and `nfs-csi` StorageClass |

Host cluster (the cluster running the DPF operator):

| Component | Purpose |
|---|---|
| `snap-host-controller` | Reconciles `DPUVolume` / `DPUVolumeAttachment` and the DPU cluster |
| `nfs-csi-controller` | NFS CSI controller; talks to the DPU cluster with the token from the credential request |
| `DPUServiceCredentialRequest` | Creates the `nfs-csi-controller-sa` token secret for the DPU cluster |

Shared objects: `mybrsfc-storage` NAD, `storage-pool` `DPUServiceIPAM`,
`DPUStorageVendor/nfs-csi` and `DPUStoragePolicy/policy-fs`. The SNAP services
attach through an HBN `snap_if` interface (bridge access port in `br_default`,
on the HBN `mybrhbn` network), so the storage chain does not compete with HBN
for the physical `p1` port.

## Hugepages

SNAP runs as a pod, but it needs node-level hugepages and firmware emulation:

| Knob | Meaning | Default |
|---|---|---|
| `OVS_HUGEPAGES_2MI` | 2 Mi pages held for OVS by the HCP operator's hugepages-holder DaemonSet | 250 (500 MiB) |
| `SNAP_HUGEPAGES_2MI` | 2 Mi pages requested by the `doca-snap` pod | 2048 (4 GiB) |
| `DPU_HUGEPAGES_2MI` | Total pages allocated at boot by the `flavor-zt` DPUFlavor | `OVS + SNAP + 518` = 2816 |

The invariant `DPU_HUGEPAGES_2MI >= OVS_HUGEPAGES_2MI + SNAP_HUGEPAGES_2MI` is
validated before deployment, as is an `OVS_HUGEPAGES_2MI` floor of 250 pages.
With SNAP disabled the flavor keeps its original 250 pages.

The SNAP flavor also enables `PCI_SWITCH_EMULATION_*` and
`VIRTIO_FS_EMULATION_*` in the DPU firmware (hot-plugged VirtioFS functions).
Changing the flavor re-provisions the DPUs, which is disruptive.

`OVS_HUGEPAGES_2MI` must match the HCP operator's `ovsHugepagesAmount`, which
defaults to 250 via the CRD. The automation does not change it, so
`OVS_HUGEPAGES_2MI` values below 250 are rejected; if you override the operator
setting, also update `OVS_HUGEPAGES_2MI` and the `DPFHCPProvisionerConfig/default`
CR together.

## Prerequisites

1. An NFS server and export reachable from the DPUs, the nvidia-fs DPU plugin,
   **and the DPF control-plane nodes**, for example
   `10.44.44.100:/srv/nfs/share`.
2. A dedicated storage subnet and gateway for the SNAP service network, for
   example `10.44.44.0/24` / `10.44.44.1`. It must not overlap the DPU host or
   OVN subnets, and it must be routable through HBN to the NFS server. SNAP
   attaches to HBN through `snap_if` in `br_default`, in the same per-host
   tenant VLAN as the other HBN ports.
3. Host-side OS preparation, which DPF does not manage in Zero Trust:
   - kernel parameters `pci=realloc pci=hpiosize=0` (needed for hot-plugged
     function resource windows),
   - the `virtiofs` and `virtio-pci` drivers available on the host,
   - a script that detects the ready `DPUVolumeAttachment`, discovers the
     emulated device and mounts it.
4. `SNAP_ENABLED=true` with `DPF_DEPLOYMENT_MODE=zero-trust`. Enabling SNAP in
   host-trusted mode fails validation.

## Configuration

Add to `.env`:

```bash
SNAP_ENABLED=true
SNAP_NFS_SERVER_IP=10.44.44.100
SNAP_NFS_EXPORT=/srv/nfs/share
SNAP_STORAGE_SUBNET=10.44.44.0/24
SNAP_STORAGE_GATEWAY=10.44.44.1
```

Do not re-run `make generate-env` after adding these lines: that target does not
read `.env`, so regenerating overwrites the file and silently drops the SNAP
values. Only run it once, before the first edit. `make generate-env FORCE=true`
is for picking up new variables from `ci/env.template`; if you use it, re-add the
lines above afterward.

Optional overrides:

```bash
# Images and charts
SNAP_NGC_IMAGE_URL=nvcr.io/nvidia/doca/doca_vfs
SNAP_IMAGE_TAG=1.7.0-doca3.4.0
SNAP_HELM_REPO_URL=https://helm.ngc.nvidia.com/nvidia/doca
# Must be a dpf-storage version published in SNAP_HELM_REPO_URL. It is pinned
# independently of DPF_VERSION, which often carries a development tag that the
# public chart repository does not have.
SNAP_HELM_CHART_VERSION=v30.0.0
SNAP_NFS_CSI_CHART_REPO=oci://ghcr.io/mellanox/dpf-storage-vendors-charts
SNAP_NFS_CSI_CHART_VERSION=v0.2.0
SNAP_NFS_CSI_SECRET_NAME=nfs-csi-controller-dpu-cluster-credentials
SNAP_DPU_CLUSTER_NAME=${HOSTED_CLUSTER_NAME}
SNAP_DPU_CLUSTER_NAMESPACE=dpf-operator-system

# Hugepages
OVS_HUGEPAGES_2MI=250
SNAP_HUGEPAGES_2MI=2048
DPU_HUGEPAGES_2MI=2816
```

Then run the normal Zero Trust flow:

```bash
make prepare-dpu-files
make deploy-dpu-services
make verify-zt-deployment
```

`make deploy-dpu-services` applies the DPU-side objects, installs
`snap-host-controller` and `nfs-csi-controller` on the host cluster and waits
for the services to reconcile.

Everything SNAP-specific lives in `scripts/enable-snap.sh`, which also works as
a standalone command:

```bash
make enable-snap     # validate, apply the SNAP CRs and host controllers, verify
make verify-snap     # SNAP checks only
make disable-snap    # uninstall the host-side controllers
```

### Enabling SNAP on an existing cluster

The DPUFlavor spec is immutable in released DPF versions. Enabling SNAP changes
`flavor-zt` (hugepages and firmware emulation), so `make deploy-dpu-services`
refuses to update it and points at `make redeploy-dpu`. That target deletes the
`DPUDeployment`, BFB and DPUFlavor, waits for the DPUs to be removed, then
re-creates them with the SNAP flavor — the DPUs are reprovisioned and rebooted.
For a fresh cluster, the normal `make all-zt` flow creates the flavor once and
needs no extra step.

`make enable-snap` detects a flavor created without SNAP and stops with that
instruction; pass `SNAP_REPROVISION=true` (`make enable-snap
SNAP_REPROVISION=true`) to let it run the reprovision itself.

Disabling SNAP does not delete the SNAP objects or Helm releases that were
already created. `make disable-snap` uninstalls both host-side charts
(`snap-host-controller`, `nfs-csi-controller`); `make undeploy-dpu-services` does
the same when `SNAP_ENABLED=true`. The SNAP CRs and the reprovisioned flavor stay
in place — `make redeploy-dpu` with `SNAP_ENABLED=false` returns the DPUs to the
standard flavor, and `make clean-all` deletes the whole cluster.

## Verifying

`make verify-zt-deployment` additionally checks, when `SNAP_ENABLED=true`:

- the SNAP `DPUServiceTemplate` / `DPUServiceConfiguration` objects, storage
  vendor/policy, NAD and IPAM exist,
- `snap-host-controller` is available on the host cluster,
- every hosted-cluster node reports `hugepages-2Mi` capacity and allocatable of
  at least `OVS + SNAP` (the pool must hold both the OVS holder and the SNAP
  pod),
- the OVS hugepages reservation DaemonSet holds exactly `OVS_HUGEPAGES_2MI`
  pages.

## Consuming a volume

Create a `DPUVolume` and attach it to a `DPUNode`:

```yaml
apiVersion: storage.dpu.nvidia.com/v1alpha1
kind: DPUVolume
metadata:
  name: example-volume
  namespace: dpf-operator-system
spec:
  dpuStoragePolicyName: policy-fs
  resources:
    requests:
      storage: 1Gi
  accessModes:
    - ReadWriteOnce
  volumeMode: Filesystem
---
apiVersion: storage.dpu.nvidia.com/v1alpha1
kind: DPUVolumeAttachment
metadata:
  name: example-volume-attachment
  namespace: dpf-operator-system
spec:
  dpuNodeName: dpu-node-worker-1
  dpuVolumeName: example-volume
  functionType: pf
  hotplugFunction: true
```

`dpuNodeName` is the `DPUNode` object name (`oc get dpunodes -n
dpf-operator-system`). When the attachment reports `Ready`, the host-side script
must discover and mount the new VirtioFS device.
