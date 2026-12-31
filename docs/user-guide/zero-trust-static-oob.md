# Zero Trust static OOB networking

The Zero Trust deployment uses a `DPUFlavorTemplate` for its DPU flavor. By
default, devices use DHCPv4 on `oob_net0`. When DHCP is not available, set
per-DPUDevice values to give each DPU a static OOB address instead. Devices
without static values keep the DHCP fallback.

This uses the per-DPUDevice values rendered by DPF into a `DPUFlavor`. The
provisioner-side keyfile handling is implemented in
[dpf-hcp-provisioner-operator PR 432](https://github.com/rh-ecosystem-edge/dpf-hcp-provisioner-operator/pull/432),
so use a provisioner build that contains that change.

## What gets generated

`make prepare-dpu-files` renders
`manifests/post-installation/zero-trust/dpuflavortemplate.yaml` into
`manifests/generated/post-install/dpuflavortemplate.yaml`. The normal
post-install apply creates the `DPUFlavorTemplate`, and the `DPUDeployment`
references it as `flavor-zt-template`.

The template contains the complete Zero Trust flavor. DPF does not merge it
with another flavor. `dpuflavor.yaml` is kept as the reference used by the
manifest test.

## Configure the DPUDevices

DPU discovery creates the `DPUDevice` objects. Set the static values on each
device before the `DPUDeployment` provisions them:

```bash
oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system

oc patch dpudevices.provisioning.dpu.nvidia.com <device-name> \
  -n dpf-operator-system --type=merge -p '{
    "spec": {
      "values": {
        "oobNetwork": {
          "static": {
            "ip": "192.0.2.150",
            "prefixLength": 24,
            "gateway": "192.0.2.1",
            "nameservers": {
              "addresses": ["192.0.2.53"]
            }
          }
        }
      }
    }
  }'
```

To find the device name for a DPU BMC address:

```bash
oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system -o json | \
  jq -r --arg ip "192.0.2.10" \
    '.items[] | select(.spec.bmcIp == $ip) | .metadata.name'
```

Devices without `oobNetwork.static` values render no OOB config file and keep
the common DHCPv4 profile. The static profile keeps OOB as the default route.

## Validation

Run the manifest test to compare the template against the reference
`dpuflavor.yaml`:

```bash
make test-manifest
```

The test renders the template with empty values and compares the complete
`DPUFlavor` spec and annotations with `dpuflavor.yaml`. It also renders static
values and verifies that the only added field is the OOB config file.

## Verify

```bash
oc get dpuflavortemplate flavor-zt-template -n dpf-operator-system
oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.values}{"\n"}{end}'
oc get dpuflavors.provisioning.dpu.nvidia.com -n dpf-operator-system
```

The generated `DPUFlavor` for a device with static values contains the
`oob_net0.nmconnection` config file. Devices without values do not.

## IPv6 and dual-stack

The keyfile is passed through unchanged, so IPv6 and dual-stack are supported
by changing the `raw` block in the template. For example, an IPv6-only device
uses `method=manual` under `[ipv6]` and `method=disabled` under `[ipv4]`, with
`ipv6` values under `oobNetwork.static`:

```yaml
spec:
  values:
    oobNetwork:
      static:
        ipv6:
          ip: 2001:db8:10:6:135::150
          prefixLength: 64
          gateway: 2001:db8:10:6:135::1
          nameservers:
            addresses: [2001:db8::53]
```

The template in this repository is IPv4-only; add the IPv6 block before using
these values.