# Configuration Guide

Environment variable reference for the OpenShift DPF and NNO automation. All configuration is done through the `.env` file.

## Quick Start Configuration

```bash
# Start with the example
cp .env.example .env

# Edit essential settings
nano .env

# Most common settings to change (DPF is the default profile):
CLUSTER_NAME=my-dpf-cluster
BASE_DOMAIN=example.com
OPENSHIFT_VERSION=4.20.0
```

**💡 Essential Setup**: Only these settings are required for basic deployment. Advanced options are documented below for customization.

## Essential Configuration

### Deployment Profile

```bash
DEPLOYMENT_PROFILE=dpf  # dpf or nno; defaults to dpf
```

The `dpf` profile retains the complete existing deployment. The `nno` profile
creates a base OpenShift cluster while skipping the DPF pull secret, DPU
network inputs, NFD operator, cert-manager, DPU worker manifests, and DPF
hosted-cluster storage. See [NNO Base Cluster](nno-base-cluster.md).

### Cluster Settings (Required)

```bash
# Cluster Identity
CLUSTER_NAME=my-dpf-cluster              # Must be DNS-safe, unique
BASE_DOMAIN=example.com                  # Your registered domain
OPENSHIFT_VERSION=4.20.0                 # Supported versions: 4.20.x

# Credentials (Required)
OPENSHIFT_PULL_SECRET=openshift_pull.json   # Red Hat pull secret
DPF_PULL_SECRET=pull-secret.txt             # NGC registry credentials (dpf only)
SSH_KEY=~/.ssh/id_ed25519                   # SSH key for access
```

### VM Resources (Adjust for your hardware)

```bash
# VM Configuration
VM_COUNT=3                    # 1 for SNO, 3+ for multi-node
RAM=41984                     # RAM per VM (MB) - 32GB minimum
VCPUS=14                      # CPU cores per VM
DISK_SIZE1=120                # Primary disk (GB)
DISK_SIZE2=80                 # Secondary disk (GB)
```

### Remote Libvirt Host (Optional)

Run the automation locally while hosting VMs on a remote machine:

```bash
LIBVIRT_HOST=root@192.168.1.100   # Remote libvirt host (SSH user@host)
```

When set, the automation will:
- Connect to libvirt via `qemu+ssh://` URI
- Download ISOs directly on the remote host (via SSH + curl)
- Create and manage the network bridge on the remote host
- `DISK_PATH` and `ISO_FOLDER` refer to paths on the remote host

**Prerequisites**: SSH key-based authentication must be configured to the remote host, and `libvirtd` must be running there.

### Network Settings (Usually keep defaults)

```bash
# Cluster Network
API_VIP=10.1.150.100         # Cluster API IP
INGRESS_VIP=10.1.150.101     # Ingress IP
POD_CIDR=10.128.0.0/14       # Pod network range
SERVICE_CIDR=172.30.0.0/16   # Service network range
```

## DPF Configuration

### Basic DPF Settings

```bash
# DPF Operator
DPF_VERSION=v25.7.1                    # DPF version
DPF_HELM_REPO_URL=https://helm.ngc.nvidia.com/nvidia/doca/dpf-operator

# OVN Chart (oci://ghcr.io/mellanox/charts/ovn-kubernetes-chart)
OVN_CHART_VERSION=v26.4.1-ocp-release-v4.22   # Align with DPF 26.4.x on OCP 4.22
```

### DPU Network Configuration

```bash
# DPU Interface Settings
DPU_INTERFACE=ens7f0np0               # Physical DPU interface
NUM_VFS=46                            # Number of SR-IOV VFs
DPU_HOST_CIDR=10.6.130.0/24          # DPU host network
VTEP_CIDR=10.6.150.0/27              # OVN-Kubernetes VTEPs on the high-speed fabric
```

## Worker Provisioning

### Worker Node Configuration

```bash
# Number of workers to provision
WORKER_COUNT=0                        # 0 = no workers, 1+ = provision workers

# Worker 1 Example (copy pattern for additional workers)
WORKER_1_NAME=worker-01               # Unique hostname
WORKER_1_BMC_IP=192.168.1.101         # BMC IP address
WORKER_1_BMC_USER=admin               # BMC username (secure credentials!)
WORKER_1_BMC_PASSWORD=your_password   # BMC password
WORKER_1_BOOT_MAC=aa:bb:cc:dd:ee:01   # PXE boot interface MAC
WORKER_1_ROOT_DEVICE=/dev/sda         # Installation disk (optional)

# CSR Auto-Approval (deploy CronJobs to approve certificates)
AUTO_APPROVE_WORKER_CSR=false         # Host cluster workers (recommended: false)

# BareMetalHost inspection (skip by default to shorten CI/lab worker provisioning)
BMH_ENABLE_INSPECTION=false           # true = agent-based hardware discovery before install
```

## Deployment Scenarios

### Single-Node OpenShift (SNO)

```bash
# Minimal resource setup
VM_COUNT=1
RAM=32768                             # 32GB minimum for SNO
VCPUS=8
ISO_TYPE=minimal
```

### Multi-Node Production

```bash
# Production-ready cluster
VM_COUNT=5                            # 3 control + 2 workers
RAM=65536                             # 64GB for production nodes
VCPUS=16
```

### Development Environment

```bash
# Resource-optimized for development
VM_COUNT=1
RAM=32768
VCPUS=8
AUTO_APPROVE_WORKER_CSR=true          # Skip manual steps in dev
```

## Advanced Configuration

### Performance Tuning

```bash
# Network Optimization
NODES_MTU=9000                        # Enable jumbo frames
BRIDGE_NAME=br-dpf                    # Custom bridge name

# Storage Optimization
ISO_TYPE=minimal                      # Faster boot with minimal ISO
```

### Hypershift Settings

```bash
# Hosted Cluster Configuration
HYPERSHIFT_IMAGE=quay.io/hypershift/hypershift-operator:latest
HOSTED_CLUSTER_NAME=doca              # Hosted cluster name
CLUSTERS_NAMESPACE=clusters           # Management namespace
OCP_RELEASE_IMAGE=quay.io/openshift-release-dev/ocp-release:4.20.0-multi
```

### Delete a Zero Trust tenant

Run the target from a shell where `oc get hostedcontrolplane -A` lists the hosted control planes on the management cluster.

```bash
make delete-zt-tenant-cluster TENANT_NAME=tenant2
```

The target uses the current `oc` context and requires a unique Agent HostedCluster with the supplied name. It protects DPF provisioner-owned HostedClusters regardless of their name. Deletion deprovisions the named tenant's physical workers. The target waits for the tenant's NodePools and BareMetalHosts to be removed before deleting its HostedCluster. For an early failure before Assisted configures a BareMetalHost, the target verifies its name, BMC address, boot MAC, and InfraEnv label against the tenant's saved worker plan and expected InfraEnv.

After deleting the HostedCluster, the target waits for the dedicated control-plane namespace and the HostedCluster's worker reservations to clear. If the HostedCluster is already absent, the target reports identifiable leftover resources for inspection. Resolve any reported resource error before rerunning the command or deploying a new tenant with the same name.

When Cluster API reports that the `migrator` PodDisruptionBudget is blocking the drain of the tenant's only worker, the target uses the tenant's admin kubeconfig Secret to allow eviction of that pod. The budget adjustment applies to the tenant being deleted.

### Custom Registry

```bash
# Private Registry Support
PRIVATE_REGISTRY=registry.example.com
# Update pull secrets with your registry credentials
```

## Configuration Validation

### Verify Your Configuration

```bash
# Check for common issues
make validate-environment

# Verify required variables
grep -E "CLUSTER_NAME|BASE_DOMAIN|OPENSHIFT_VERSION" .env

# Check for syntax errors
bash -n .env
```

### Common Configuration Issues

| Issue | Symptom | Fix |
|-------|---------|-----|
| Trailing spaces in values | "Invalid parameter" errors | Remove spaces: `CLUSTER_NAME=value` |
| Empty required variables | Missing configuration errors | Set all required variables |
| Invalid IP ranges | Network conflicts | Use non-overlapping network ranges |
| Wrong pull secret format | Image pull failures | Re-download pull secrets |

## Environment Variables Reference

### Required Variables

| Variable | Description | Example |
|----------|-------------|---------|
| `CLUSTER_NAME` | Cluster identifier | `my-dpf-cluster` |
| `BASE_DOMAIN` | DNS domain | `example.com` |
| `OPENSHIFT_VERSION` | OpenShift version | `4.20.0` |
| `OPENSHIFT_PULL_SECRET` | Red Hat pull secret file | `openshift_pull.json` |
| `DPF_PULL_SECRET` | NGC registry credentials (`dpf` only) | `pull-secret.txt` |

### Commonly Changed Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `VM_COUNT` | Number of VMs | `3` |
| `RAM` | RAM per VM (MB) | `41984` |
| `VCPUS` | CPU cores per VM | `14` |
| `DPF_VERSION` | DPF operator version | `v25.7.1` |
| `WORKER_COUNT` | Number of workers | `0` |

### Optional Variables (Keep defaults unless needed)

All other variables in `.env.example` have sensible defaults. Only change them if you need specific customization.

## Version Compatibility

| OpenShift | DPF | Status |
|-----------|-----|--------|
| 4.20.x | v25.7.1 | ✅ Only supported version |

## Configuration Examples

### Production Example

```bash
CLUSTER_NAME=prod-dpf-cluster
BASE_DOMAIN=company.com
OPENSHIFT_VERSION=4.20.0
VM_COUNT=5
RAM=65536
VCPUS=16
WORKER_COUNT=2
AUTO_APPROVE_WORKER_CSR=false
```

### Lab/Development Example

```bash
CLUSTER_NAME=dev-dpf-cluster
BASE_DOMAIN=lab.internal
OPENSHIFT_VERSION=4.20.0
VM_COUNT=1
RAM=32768
VCPUS=8
WORKER_COUNT=0
AUTO_APPROVE_WORKER_CSR=true
```

## Next Steps

- **New Users**: Start with [Getting Started](getting-started.md)
- **Deployment**: Choose your scenario in [Deployment Scenarios](deployment-scenarios.md)
- **Workers**: Add worker nodes with [Worker Provisioning](worker-provisioning.md)
- **Optimization**: Advanced settings in [Advanced Topics](advanced-topics.md)

**Remember**: Start with the defaults in `.env.example` and only change what
you need. Most deployments work with minimal configuration changes.
