# DPF E2E tests

The tests in this directory validate an already-installed DPF environment on two OpenShift clusters:

- The management cluster owns DPF resources such as `DPUDeployment`, `DPUService`, and `DPUServiceConfiguration`.
- The hosted cluster runs the DPU workloads and their pods.

The suite creates both clients in `e2e_suite_test.go`. Test configuration is loaded from `.env.test` (or the file supplied with `-env-file`), and `KUBECONFIG` must identify the management cluster. The hosted-cluster kubeconfig is extracted from the configured management cluster.

## Test organization

### How an E2E run fits together

```text
Local shell or Prow E2E container
  ↓ runs make test-go-e2e
Makefile → go test ./e2e
  ├─ Go compiles the package with *_test.go files and finds TestXxx(t *testing.T)
  ├─ Go initializes the package, registering Ginkgo groups via var _ = Describe(...)
  ├─ Go runs unit-test functions directly
  └─ Go calls TestE2E in e2e_suite_test.go
       ↓ TestE2E calls RunSpecs
Ginkgo builds the spec tree from Describe and It calls
  ↓ selects specs using -ginkgo.label-filter and runs BeforeSuite
BeforeSuite
  ├─ test/e2e/config.go: LoadConfig() → cfg
  └─ test/utils/cluster.go: NewClusterClients(cfg.Kubeconfig)
       ├─ client-go's clientcmd.BuildConfigFromFlags reads the file → *rest.Config
       │    ├─ controller-runtime's client.New takes *rest.Config → mgmtClient
       │    └─ client-go's kubernetes.NewForConfig takes *rest.Config → mgmtClientset
       └─ mgmtClient reads the hosted kubeconfig Secret
            └─ NewClusterClientsFromBytes(kubeconfigBytes) uses the same setup
                 → hostedClient and hostedClientset
  ↓ Ginkgo runs the selected specs with both sets of clients
Specs reuse helpers.go, test/utils, and test/manifests
  ↓ Ginkgo runs AfterSuite
Diagnostics and cleanup
```

**`cfg.Kubeconfig` is the path to the management cluster kubeconfig.** Locally, set `KUBECONFIG` in the shell or supply it through `.env.test`. In Prow, the load-kubeconfig step publishes the file at `${SHARED_DIR}/kubeconfig`. CI Operator exposes it to the E2E container through `KUBECONFIG`, and the E2E step generates `.env.test` before calling Make. `BeforeSuite` connects to the management API first, then reads the hosted cluster's kubeconfig Secret to create a separate set of clients. It also discovers the workers and prepares the DPF input used by the specs. [Prow load-kubeconfig step](https://github.com/openshift/release/blob/main/ci-operator/step-registry/dpf/hypervisor/load-kubeconfig/dpf-hypervisor-load-kubeconfig-commands.sh) · [Prow E2E step](https://github.com/openshift/release/blob/main/ci-operator/step-registry/dpf/hypervisor/e2e/dpf-hypervisor-e2e-commands.sh) · [CI kubeconfig handoff](https://docs.ci.openshift.org/architecture/step-registry/#a-note-on-kubeconfig)

### Libraries behind the Go E2E suite

Go provides the test runner. Ginkgo and Gomega provide the framework for organizing specs and writing assertions. The Kubernetes and DPF libraries give those specs the clients, resource types, and operations they need.

| Library | What it does in this suite |
| --- | --- |
| `k8s.io/client-go` | Its `clientcmd` package reads each kubeconfig and returns a `*rest.Config` with the API server address, authentication, and TLS settings. Its typed clientsets (`mgmtClientset`, `hostedClientset`) provide API-group methods for built-in resources, such as `CoreV1().Pods(namespace)`. |
| `sigs.k8s.io/controller-runtime` | `cluster.go` passes the `*rest.Config` returned by `client-go` to controller-runtime’s `client.New`, which creates `mgmtClient` or `hostedClient`. Both expose one `Get`, `List`, and `Patch` API for built-in objects like Nodes and for custom resources like `DPUDeployment` registered in the scheme. |
| `k8s.io/kubectl/pkg/...` | Go libraries shared with `kubectl` commands. For example, `test/utils/node.go` uses `pkg/drain` for pod filtering and eviction. |
| `github.com/nvidia/doca-platform/api/...` | Provides typed DPF resources such as `DPUDeployment`, `DPUService`, and `DPFOperatorConfig`. The separate upstream `test/e2e` package supplies reusable validation functions for the suite. |
| Ginkgo and Gomega | Ginkgo provides a behavior-driven testing DSL written in Go. `Describe` groups scenarios, `It` defines a spec, and `By` narrates its steps. Gomega supplies assertions such as `Expect` and `Eventually`. [Ginkgo guide](https://onsi.github.io/ginkgo/) |

### Where code belongs

Add functions to `test/utils/` when they are reusable Kubernetes or cluster primitives that should work independently of a particular E2E scenario. These are exported package APIs used by `test/e2e` (for example, cluster-client creation, node selection, pod exec/ping, and manifest application). Utilities and E2E helpers are both Go functions; the difference is their reuse boundary and dependency on suite/domain state. Keep test-plan assertions and scenario-specific behavior out of `test/utils/`.

Add files to `test/manifests/` when the reusable input is a declarative test fixture: keep the YAML beside a small `go:embed` accessor. The manifest package supplies workload objects; it does not run tests or manage cluster lifecycle.

| Location | Put here | How it differs |
| --- | --- | --- |
| `test/utils/*.go` | Generic test-module plumbing reusable across packages | Exported low-level operations; no Ginkgo spec, test-plan ID, or E2E suite state. Examples: `GetReadyWorkerNodes`, `ExecInPod`, and `ApplyManifests`. |
| `test/manifests/*` | Shared YAML test fixtures and their embed accessors | Describes resources for tests to apply; it is data plus loading, not test behavior. |
| `test/e2e/config.go` | Environment/file/flag parsing and test settings | Supplies `cfg`; it does not create test cases or perform Kubernetes assertions. |
| `test/e2e/helpers.go` | Unexported helpers shared by multiple E2E specs | E2E-aware operations that use suite clients/state or DPF objects, such as discovery, rollout checks, UID snapshots, and health assertions. |
| A specific `test/e2e/*_test.go` | Ginkgo scenario and helpers used only by that scenario | Put the test-plan ID in `Describe` when confirmed, and use suite plus individual labels as listed in [TEST_PLAN_COVERAGE.md](TEST_PLAN_COVERAGE.md). Keep one-off helper code next to its scenario. |
| `test/e2e/e2e_suite_test.go` | Ginkgo suite lifecycle | Creates the management/hosted clients and shared discovered state before specs run. |
| `*_unit_test.go` / `test/utils/*_test.go` | Tests of configuration, helpers, and utilities | These run without the live DPF cluster; a `*_test.go` filename may also contain test-only support code rather than a Ginkgo scenario. |

## Stateful update-test lifecycle

Stateful tests should use an ordered container with this lifecycle:

```text
BeforeAll
  └─ topology skip

preconditions
  └─ deployment, generated resources, pods, and cluster health are ready

mutation
  └─ capture original state, then update the shared configuration

verification
  └─ new generated revision is Ready
  └─ pods have new UIDs and are Ready
  └─ updated settings are visible
  └─ cluster is healthy

AfterAll
  └─ restore original state
  └─ wait for restored revision and pod replacement
  └─ verify original settings and cluster health
```

`AfterAll` must be idempotent. It should return when the original state was never captured or the resource already matches that state. This is important because a failed or skipped `It` must not leave shared DPF configuration modified for later tests.

For generated DPU services, compare resource UIDs captured before and after the update. For pods, capture UIDs per node and require a new Ready pod on every expected DPU worker. Names alone are insufficient because controllers may reuse naming patterns.

## Running checks

From the repository's `test/` directory:

```bash
gofmt -d e2e/
GOCACHE=/tmp/openshift-dpf-go-build GOTOOLCHAIN=auto go test -run '^$' ./e2e/
GOCACHE=/tmp/openshift-dpf-go-build GOTOOLCHAIN=auto go test ./e2e/
GOCACHE=/tmp/openshift-dpf-go-build GOTOOLCHAIN=auto go vet ./e2e/
```

Use `go test -list . ./e2e/` to list the Go test entry points without executing them. The `_unit_test.go` suffix is a naming convention.

To focus a live Ginkgo run, pass the normal Go test flags, for example:

```bash
go test ./e2e -ginkgo.focus 'TC-SVC-002'
```

### Test labels and test-plan coverage

IDs in the form `TC-<SUITE>-<NUM>` are internal test codes for continuous coverage tracking. Use the descriptive Ginkgo labels to select tests.

Use `-ginkgo.label-filter=<label>` or `E2E_GO_LABEL_FILTER=<label> make test-go-e2e` to select tests. A label can select one numbered case, several cases, or supporting checks. The complete mapping, including cases run by CI workflows or another repository, is maintained in [TEST_PLAN_COVERAGE.md](TEST_PLAN_COVERAGE.md).

| Test-plan family | Confirmed case mapping and runner | Notes |
| --- | --- | --- |
| `TC-HCP` | `dpf-hcp-provisioner-operator` E2E suite | Covered outside this repository. |
| `TC-BFB` | Successful DPF deployment and DPU provisioning | Workflow/suite coverage; not an individual local label. |
| `TC-INST` | `/test deploy` workflow | The local `deployment` label selects deployment validation; see the coverage document for the actual Prow job variants. |
| `TC-DPUD` | `dpudeployment-lifecycle` | Shared suite includes TC-DPUD-001–006 in the internal coverage mapping; individual selectors exist for 002, 004, 005, and 006. TC-DPUD-003 has no individual spec/label in this checkout. |
| `TC-SVC` | `dpuservice` | Confirmed mapping is TC-SVC-001–003. TC-SVC-004 has an implementation/label in the tree, but is not part of the confirmed coverage mapping. |
| `TC-MTU` | `mtu` | TC-MTU-003 has both the suite label and `mtu-controlplane`. |
| `TC-RES` | `resiliency` | TC-RES-013 cordons and drains one management DPU host worker and verifies recovery. Select it with `resiliency-worker-cordon-drain`. |
| `TC-LOG` | `dpfctl`, `AfterSuite`, and Prow post steps | Includes local diagnostics and CI artifact collection. |
| `TC-NET` | Prow network-tests job | Current generated commands are platform-specific (`network-doca4`/`network-doca8`). |
| `TC-CONF` | Prow conformance job | TC-CONF-001 is selected with the platform-specific conformance job. |
| Other operational suites | `hosted-upgrade`; `upstream && dpudeployment` | Implementations exist, but the current confirmed mapping does not assign TC-UPG or TC-SVCUPG IDs to them. Do not infer case coverage from these labels or PR #245's matrix. |

### Host-mapping coverage

The synthetic `host-mapping` suite runs in the `dpf-hcp-provisioner-operator` AWS E2E job, not in this repository. It has 45 specs covering explicit BMH association, firmware serial fallback and ambiguity, the customer release step that adds the InfraEnv label, and tenant attribution through Agent, AgentMachine, and Machine. The old doca4 synthetic Prow job was removed.

This repository owns only the `host-mapping-hardware` selector, a separate opt-in hardware suite with four ordered specs against one real BMH/DPU pair and tenant cluster. The specs wait for the real DPU and DPUNode to become Ready, check the BMH mapping before tenant release, release the host and wait for a Ready tenant Node, and verify the final mapping and DPU health. Do not select it during ordinary development or validation. The shared `dpf-hypervisor-e2e` Prow step defaults to `E2E_GO_LABEL_FILTER="!host-mapping && !host-mapping-hardware"`, so ordinary full-suite jobs exclude both mapping labels. No hardware Prow job is defined.

The hardware suite is disabled unless `ZT_ASSISTED_FLOW_HARDWARE_ENABLED=true`. When it is enabled, these variables are required:

| Variable | Purpose |
| --- | --- |
| `ZT_ASSISTED_FLOW_HARDWARE_BMH_NAMESPACE` | Namespace of the real BareMetalHost. |
| `ZT_ASSISTED_FLOW_HARDWARE_BMH_NAME` | Name of the real BareMetalHost. |
| `ZT_ASSISTED_FLOW_HARDWARE_DPU_DEVICE` | DPUDevice that must be Ready and mapped. |
| `ZT_ASSISTED_FLOW_HARDWARE_DPU_NODE` | DPUNode that must be Ready and mapped. |
| `ZT_ASSISTED_FLOW_HARDWARE_EXPECTED_SERIAL` | Required DPUDevice/DPU serial number; the suite fails if the target serial differs. |
| `ZT_ASSISTED_FLOW_HARDWARE_INFRA_ENV` | InfraEnv label value used to release the BMH to Assisted. |
| `ZT_ASSISTED_FLOW_HARDWARE_TENANT_CLUSTER_NAMESPACE` | Tenant Agent namespace, matching the HostedCluster `spec.platform.agent.agentNamespace`. This is not the HostedCluster namespace. |
| `ZT_ASSISTED_FLOW_HARDWARE_TENANT_CLUSTER_NAME` | Tenant HostedCluster name used for Agent binding and the tenant Node check. |

The tenant BMH template sets `host.dpu.hcp.io/dpu-node` to `<DPF_NAMESPACE>/dpu-node-worker-<N>` for each worker.

Optional variables:

- `ZT_ASSISTED_FLOW_HARDWARE_TENANT_KUBECONFIG_SECRET` defaults to `<tenant-cluster-name>-admin-kubeconfig` in the HostedCluster namespace (`CLUSTERS_NAMESPACE`).
- `ZT_ASSISTED_FLOW_HARDWARE_ALLOW_REPROVISION` defaults to `false`.
- `ZT_ASSISTED_FLOW_HARDWARE_TIMEOUT` defaults to `45m`, and `ZT_ASSISTED_FLOW_HARDWARE_INTERVAL` defaults to `10s`.

There are two modes:

- Default (`ZT_ASSISTED_FLOW_HARDWARE_ALLOW_REPROVISION=false`): leaves the existing DPU in place, waits for the DPU, DPUNode, and DPU cluster Node to become Ready, and requires the DPUDeployment to be Ready during preflight.
- `ZT_ASSISTED_FLOW_HARDWARE_ALLOW_REPROVISION=true`: deletes the existing DPU for the configured DPUDevice with a UID precondition, releases the `DPUNodeMaintenance` external-nodeeffect hold, and waits for a replacement DPU UID. Preflight does not require the DPUDeployment to be Ready in this mode.

The suite never deletes the DPUNode, BMH, Agent, Machine, or tenant Node, and it does not roll back after Assisted starts. Once the suite releases the BMH, cleanup leaves the InfraEnv label unchanged and logs that manual cleanup is required. It never removes the label after release, because an Agent may appear after the last check.

Preflight rejects a paused or detached BMH unless it is already `provisioned`, which is the normal Assisted Service terminal state and allows reruns against a completed host.

Run a local shared suite from the repository root with:

```bash
E2E_GO_LABEL_FILTER=dpudeployment-lifecycle make test-go-e2e
```

Or, from the `test/` directory:

```bash
go test ./e2e -ginkgo.label-filter=dpudeployment-lifecycle
```

Run the hardware suite with its target variables set in `.env.test`. The env file is loaded over shell values, so set the hardware target there rather than exporting it. For example:

```bash
E2E_GO_LABEL_FILTER=host-mapping-hardware \
E2E_GO_TIMEOUT=2h \
E2E_GINKGO_TIMEOUT=110m \
E2E_GINKGO_GRACE_PERIOD=10m \
make test-go-e2e
```

### TC-LOG suite

TC-LOG-001 runs the pinned standalone client with dpfctl's documented default `ghcr.io/nvidia/sosreport:latest` image. It executes `sosreport collect --nodes <host>` once for every discovered host and `sosreport collect --target dpu --nodes <dpu>` once for every discovered DPU. Host Jobs use a `4Gi` memory limit and a 30-minute deadline. DPU Jobs use a candidate `6Gi` limit after a confirmed OOM at `4Gi`, and retain their one-hour deadline. Validate the candidate with the `dpfctl` label, retaining successful archives and hosted-cluster memory samples. The all-target spec is skipped with the NVIDIA bug 6439986 reference until that issue is fixed. A missing worker type skips only its corresponding SOS spec; individual host and DPU collection failures remain blocking.

Standalone dpfctl must use the management-cluster kubeconfig even for `--target dpu`: it discovers the `DPUCluster` on the management cluster, reads its hosted-cluster kubeconfig Secret, and injects that hosted kubeconfig into the DPU SOS Job. A missing optional `/etc/dpf-defaults.yaml` warning on stderr does not fail the test; a non-zero command result, reported OOM/init-container failure, or missing/empty archive does. Collection requests `--cleanup=false`, but v26.4.0 can still remove failed Pods. The command log retains the reported failure, and diagnostics capture the SOS init-container output, its resolved image and `imageID`, and `oc describe pods` when available. Every task then runs case-ID-scoped dpfctl cleanup and verifies that no matching Jobs, Pods, or Secrets remain; successful tasks do not create failure-diagnostic artifacts.

TC-LOG-002 runs standalone `dpfctl describe all` from `AfterSuite`, so it also runs when another label is selected or the label filter is empty. It does not depend on worker discovery. Logs and SOS archives are stored under `${ARTIFACT_DIR}/dpfctl/`. Like any `AfterSuite` hook, TC-LOG-002 cannot run if the test process is terminated by a hard timeout or signal.

A compile-only or unit run does not prove that a live update rolled out. Report live E2E results separately and include the cluster/configuration prerequisites used.

## Adding a test

Before opening a change, confirm:

- The test maps each required scenario step to an `It` block or a `By(...)` step.
- Management and hosted resources use the correct client.
- Shared state is captured before mutation and restored in `AfterAll`.
- Put cross-package Kubernetes primitives in `test/utils/`; put shared E2E-specific discovery, UID, readiness, and polling logic in `helpers.go`.
- Generated resources and pods are verified by status and identity, not only by object names.
- The test ends with a meaningful cluster-health assertion.
- Formatting, compile-only tests, unit tests, vet, and `git diff --check` pass.

The `sanity` workload setup creates one replica of each DPU-worker workload per discovered DPU host worker; the control-plane workload stays at one replica.

## HTML execution logs

Each Ginkgo run writes `${ARTIFACT_DIR}/e2e/report.html` (or `artifacts/e2e/report.html`
at the repository root when ARTIFACT_DIR is unset). Open or download it from the
Prow artifacts for a summary grouped by test case, expandable step timelines,
labels, failure locations, and captured output. The status controls work without
JavaScript or external assets. Captured output comes from GinkgoWriter; serial
stdout/stderr remains in the original Prow/terminal log.

The HTML is updated atomically before and after each spec. An interrupted run
retains an explicitly incomplete snapshot that names the active spec and counts
selected specs without a final result as not reported. During parallel runs,
snapshots include process 1 only until Ginkgo aggregates the final result. A
normally completed run also writes `report.json` and `junit_e2e.xml`, including
suite setup and cleanup results. Hook counts are separate from test spec counts;
if suite setup fails, selected specs without results are shown as not run because
setup failed. Report hooks do not change test selection,
assertions, timeouts, or cluster cleanup.
