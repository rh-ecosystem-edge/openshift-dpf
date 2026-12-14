# AGENTS.md

This file provides guidance to AI tools when working with code in this repository.

## Opening Pull Requests

Before opening any PR (including drafts), fill in the [PR template](.github/pull_request_template.md). The PR body must explain why the change was needed and what changed in plain language. A reviewer should understand the change without opening the diff or the linked issue. One sentence can be enough for a small change; for a workflow change, include a short before/after or a concrete example.

## What This Repo Is

Automation framework for deploying NVIDIA DPF (DPU Platform Framework) on Red Hat OpenShift clusters with BlueField-3 DPUs. It is primarily shell scripts and YAML manifests, with a Go/Ginkgo E2E suite under `test/e2e/`. The entry point is `make all`, which orchestrates the full lifecycle: cluster creation via Red Hat Assisted Installer, DPF operator deployment, DPU networking setup (OVN-Kubernetes), and worker node provisioning via Bare Metal Operator/Redfish.

## Architecture

### Configuration flow

All runtime configuration flows through a single `.env` file at the repo root (gitignored). It is generated, never hand-edited:

1. `ci/env.defaults` — default value for every optional variable (`${VAR:-default}` syntax)
2. `ci/env.required` — variables with no default; generation fails if unset
3. `ci/env.template` — canonical ordered list; `envsubst` renders it into `.env`

Generate with `make generate-env` (fails if `.env` exists; use `FORCE=true` to overwrite). Validate with `make validate-env-files` (checks defaults ↔ template consistency).

When adding a new variable: add the default to `ci/env.defaults`, add a `${VAR}` line to `ci/env.template`, and if it has no sensible default add a guard to `ci/env.required`.

### Environment variable validation

**Validate once, up front — never per function.** Configuration and environment checks belong in `scripts/validate-env.sh` and run once at the start of a deployment workflow through `make validate-environment`, so a bad `.env` fails before any cluster, VM, or DPU work begins. Do not validate inside operational functions or in scripts that source `env.sh`: a per-function check runs late, only on the path that happens to reach it, and must be duplicated at every consumer.

- Put runtime configuration and environment-variable validation in `scripts/validate-env.sh`. Do not add these checks to `env.sh` or duplicate them across operational functions.
- Add a reusable `validate_*` function to `scripts/validate-env.sh`, then call it from `validate_environment()` for the common preflight or from a focused validation command for workflow-specific settings.
- Run common preflight once at the workflow entry point with `make validate-environment`; do not run it when sourcing `env.sh` or from each consumer of a variable.
- Gate only workflow entry targets that consume the validated settings (`all`, `all-zt`, `create-base-cluster`). Never put preflight behind teardown, cleanup, or diagnostic targets (`clean-all`, `clean`, `*-cleanup`, `*-status`, `dump-system-status`, `help`): they are often run because the configuration or the cluster is already broken, so they must not require a valid `.env`.
- Steps inside a workflow must not re-validate. Give the step an internal `_`-prefixed target for the workflow (for example `_poweron-workers`) and put the focused check on the standalone target (`poweron-workers: validate-worker-power-on`).
- Keep `env.sh` responsible for loading, normalizing, and deriving configuration. Keep required-variable checks used during `.env` generation in `ci/env.required`.

### Script structure

All scripts live in `scripts/` and follow a common pattern:
- Source `env.sh` (loads `.env` and derives runtime configuration; it does not run configuration validation)
- Source `utils.sh` (logging, retry, wait helpers, manifest application, libvirt wrappers)
- Define functions, then dispatch via a `case` block at the bottom when executed directly
- The Makefile calls `scripts/<name>.sh <subcommand>`

Key scripts and their responsibilities:
- `env.sh` — env loading, `.env` generation, computed/conditional variables (OLM workaround catalog, OVN-K image resolution, storage class selection)
- `validate-env.sh` — runtime configuration validation, including the one-time preflight and focused mode/worker checks
- `utils.sh` — shared utilities: `log()`, `retry()`, `wait_for_resource()`, `wait_for_pods()`, `apply_manifest()`, `process_template()`, libvirt helpers (`lvirsh`, `lvirt_install`, `libvirt_host_cmd`)
- `cluster.sh` — Assisted Installer cluster lifecycle (create, install, wait, kubeconfig, ISO handling, day-2 cluster for workers)
- `manifests.sh` — manifest preparation and OVN manifest generation; template processing with variable substitution
- `dpf.sh` — DPF operator deployment (NFD, ArgoCD/GitOps, Maintenance Operator, Helm chart installs)
- `dpf-installer.sh` — external dpf-installer integration (`DPF_INSTALLER_ENABLED=true`): clones the installer (or uses `DPF_INSTALLER_PATH`), generates its `.env` from this repo's `.env` (extras from `DPF_INSTALLER_EXTRA_ENV` appended last), and runs its `make install`/`kata`/`observability`/`verify`. With the option enabled, `make all`/`all-zt` replace their DPF steps with `_deploy-dpf-installer`; `make verify-deployment` routes to the installer's `make verify`
- `post-install.sh` — post-installation manifests (BFB, HBN, DTS, OVN, DPU services, observability)
- `worker.sh` — physical worker provisioning via BMO/Redfish (BareMetalHost CRs, MachineConfig, CSR approval)
- `vm.sh` — libvirt VM management (create/delete cluster VMs and worker VMs, static IP support, remote libvirt via SSH)
- `verify.sh` — deployment verification (worker nodes Ready, DPU nodes Ready in DPUCluster, DPUDeployment status)

### Go E2E tests

The E2E suite lives in `test/e2e/` and uses Ginkgo/Gomega with management-cluster and hosted-cluster clients. Read [`test/e2e/AGENTS.md`](test/e2e/AGENTS.md) before changing or adding an E2E test, and use [`test/e2e/README.md`](test/e2e/README.md) for the suite structure and validation commands.

The tool-neutral implementation workflow for coding agents is documented in [`.agents/skills/e2e-test-implementation/SKILL.md`](.agents/skills/e2e-test-implementation/SKILL.md).

### Manifests

`manifests/` contains YAML templates organized by deployment phase:
- `cluster-installation/` — OpenShift day-1 manifests (MachineConfigs, LSO, LVM, SR-IOV)
- `dpf-installation/` — DPF operator CRs (NFD, DPFOperatorConfig)
- `post-installation/{common,host-trusted,zero-trust}/` — shared and mode-specific DPU service definitions (BFB, HBN, DTS, OVN, DPUDeployment)
- `helm-charts-values/` — Helm values files for OVN and DPF charts
- `worker-provisioning/` — BareMetalHost and Secret templates for physical workers
- `observability/` — Grafana dashboards and monitoring operator manifests

Templates use placeholder strings (e.g., `<CLUSTER_FQDN>`, `<BFB_URL>`) that are substituted at runtime by `process_template()` or `sed`. Generated output goes to `manifests/generated/` (gitignored).

## Key Make Targets

```text
make all                  # Full deployment (logs to logs/)
make generate-env         # Generate .env from ci/ source files
make validate-env-files   # Check env.defaults ↔ env.template consistency
make create-cluster       # Create OpenShift cluster via Assisted Installer
make create-base-cluster  # Cluster through worker provisioning (no DPF)
make deploy-dpf           # Deploy DPF operator
make add-worker-nodes     # Provision physical workers via BMO/Redfish
make deploy-dpu-services  # Deploy DPU services (HBN, DTS, OVN)
make worker-status        # Check worker provisioning status
make run-dpf-sanity       # Run sanity checks
make verify-deployment    # Full verification (host workers joined → DPU CRs → hosted DPU workers → host workers Ready → DPUDeployment → stable COs)
make stress               # Set up OVS monitoring + iperf traffic for stress testing
make clean-all            # Delete cluster, VMs, and all generated files
make help                 # List all targets with descriptions
```

## Conventions

- All scripts use `set -e` and `set -o pipefail`.
- Fail early on bad configuration: validate it once in `scripts/validate-env.sh` through `make validate-environment` before any cluster/VM/DPU work, never inside per-function or per-step code. Teardown, cleanup, and diagnostic targets are exempt so they still run on a broken config (see [Environment variable validation](#environment-variable-validation)).
- Use `log "LEVEL" "message"` (from `utils.sh`) for output — levels: INFO, WARN, ERROR, DEBUG (DEBUG only shown when `DEBUG=true`).
- Use `retry <attempts> <delay> <command>` for operations that may need retries.
- Use `apply_manifest <file>` which skips if the resource already exists (pass `true` as second arg to force apply).
- Use `check_*_exists()` helpers before creating resources (namespaces, CRDs, secrets, Helm releases).
- Sensitive values (API keys, pull secrets) are redacted in logs by `update_file_multi_replace()`.
- Libvirt operations go through `lvirsh`/`lvirt_install` wrappers that handle local vs. remote (`LIBVIRT_HOST`) transparently.
- Use `oc` to interact with the management cluster and `kd` (if available, alias to `oc --kubeconfig ~/.kube/doca.kubeconfig`) to interact with the hosted one.
- **Never use `ovs-ctl` to restart OVS on DPUs.** It wipes the database and can't reinitialize DPDK from inside a container. Instead use:
  ```bash
  oc debug node/<dpu-node-name> --kubeconfig=<hosted-kubeconfig> -- chroot /host systemctl restart ovs-vswitchd
  ```
