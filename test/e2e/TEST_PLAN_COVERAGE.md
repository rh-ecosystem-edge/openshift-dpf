# DPF test-plan coverage

IDs in the form `TC-<SUITE>-<NUM>` are internal test codes for continuous coverage tracking. This document maps them to descriptive Ginkgo selectors and public implementation references.

A test-case ID can be covered by a shared suite or by a workflow outside the local Go E2E labels:

- An **individual label** selects one numbered test case.
- A **shared label** groups multiple test cases or related specs. The notes identify cases without an individual selector.
- An **operational label** groups tests by component, prerequisite, or behavior and has no test-plan ID assigned here.
- Deployment, Prow, and external-repository coverage is listed separately from local labels.

## Confirmed test-case labels

| Label filter | Confirmed test-plan coverage | Scope | Coverage notes and implementation evidence |
| --- | --- | --- | --- |
| `dpudeployment-lifecycle` | `TC-DPUD-001`–`TC-DPUD-006` | Shared suite | The internal coverage mapping groups all six cases under this label. Cases `002`, `004`, `005`, and `006` have the individual labels below. `001` can be focused by Ginkgo test name; `003` is suite membership only and has no individual case label/spec name in this checkout. [PR #245 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/4c5c64873090de2dca4fc506ccbc73b93d99fa76) |
| `dpudeployment-bfb-update` | `TC-DPUD-002` | Individual | Changes the BFB referenced by a DPUDeployment. The PR commit subject names `TC-DPUD-002`. [PR #250 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/a2ca5427653b852b8be21e53465104ad78ce7ea7) |
| `dpudeployment-child-recovery` | `TC-DPUD-004` | Individual | Covers recovery of controller-managed child objects. The PR commit subject names `TC-DPUD-004`. [PR #253 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/5975a5a1fcded225f2ecc830fc602d9cfe917791) |
| `dpudeployment-child-immutability` | `TC-DPUD-005` | Individual | Covers reconciliation of unauthorized child-object changes. The PR commit subject names `TC-DPUD-005`. [PR #276 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/33461775de9016f1b62449e1eddfc323cf205a4d) |
| `dpudeployment-selector-scaling` | `TC-DPUD-006` | Individual | Covers scaling DPUs down and up through selector changes. The PR commit subject names `TC-DPUD-006`. [PR #280 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/752bb87265cb3577e9987a31de8941257f586441) |
| `dpuservice` | `TC-SVC-001`, `TC-SVC-002`, `TC-SVC-003` | Shared suite | The confirmed mapping is limited to these three cases. The PRs for `TC-SVC-001`–`003` are listed below. Do not infer `TC-SVC-004` or `TC-SVC-005` coverage from the shared label or from PR #245's claims. |
| `update-hbn-dpuservice` | `TC-SVC-001` | Individual | Updates the HBN DPUService configuration. The PR commit subject names `TC-SVC-001`. [PR #301 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/cf170168d351a55ee4176af8716ded8ec8530d74) |
| `update-ovn-dpuservice` | `TC-SVC-002` | Individual | Updates the OVN DPUService configuration. The PR commit subject names `TC-SVC-002`. [PR #411 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/d5bc5d0e3dd82767ff7b7f87de3005412f24f30b) |
| `service-chain-path-update` | `TC-SVC-003` | Individual | Changes and restores the DPU service-chain path. The PR commit subject names `TC-SVC-003`. [PR #304 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/e3812e5b1aeec42ef17b5a939031d266344cf7b0) |
| `mtu` | `TC-MTU-003` | Shared suite (one confirmed case) | Selects the confirmed MTU case. [PR #308 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/ce27c74525aebd9346a482719c9a3c846c9fcab0) |
| `mtu-controlplane` | `TC-MTU-003` | Individual | Changes `controlPlaneMTU` before recreating the DPUDeployment. [PR #308 commit](https://github.com/rh-ecosystem-edge/openshift-dpf/commit/ce27c74525aebd9346a482719c9a3c846c9fcab0) |
| `resiliency` | `TC-RES-013` | Shared suite | Selects the worker drain case. |
| `resiliency-worker-cordon-drain` | `TC-RES-013` | Individual | Cordons and drains one management DPU host worker, verifies DaemonSet readiness, and validates workload recovery after uncordon. |
| `dpfctl` | `TC-LOG-001` | Individual | Collects standalone SOS reports from discovered host and DPU workers. [PR #428](https://github.com/rh-ecosystem-edge/openshift-dpf/pull/428) |

`TC-DPUD-001` has no individual label; focus its Ginkgo test name if you need to select it separately:

```bash
cd test
go test ./e2e -ginkgo.focus 'TC-DPUD-001'
```

`TC-DPUD-003` is tracked under the shared `dpudeployment-lifecycle` selector and has no individual selector in this checkout.

## Workflow and external-repository coverage

These confirmed mappings do not have a dedicated local Ginkgo label.

| Test-plan coverage | Owner / runner | How to run and scope |
| --- | --- | --- |
| `TC-INST-001`, `TC-INST-002`, `TC-INST-003` | `openshift-dpf` deploy workflow | Covered by the deploy workflow. Prow variants are `/test deploy-cluster-doca4` and `/test deploy-cluster-doca8`; the daily and biweekly pipelines run the `dpf-hypervisor-deploy-cluster` step. |
| `TC-NET-003` | `openshift-dpf` network-tests Prow job | The network test step is `dpf-hypervisor-network-tests`. Prow variants are `/test network-doca4` and `/test network-doca8` (the exact job names have a platform suffix). |
| `TC-CONF-001` | `openshift-dpf` conformance Prow job | Prow variants are `/test conformance-doca4` and `/test conformance-doca8`; they run the `openshift-e2e-test` step. |
| `TC-BFB` suite | DPF deployment and provisioning workflow | Covered by successful deployment and DPU provisioning through the BFB/provisioning operator flow. This is suite-level deployment coverage, not a claim that each BFB scenario has an individual local label. |
| `TC-HCP` suite | [`dpf-hcp-provisioner-operator`](https://github.com/rh-ecosystem-edge/dpf-hcp-provisioner-operator/) | The suite is owned by that repository, not this repo. Its OCP/HyperShift E2E workflow is run with `make test-e2e`; the repository's `test-e2e-kind` target is the Kind-compatible coverage. |
| `TC-LOG-002` | Go E2E `AfterSuite` | `dpfctl describe all` runs after a normally completed Go E2E invocation, independent of the selected label. A hard timeout or process termination can prevent `AfterSuite` from running. |
| `TC-LOG-003` | `openshift/release` Prow post steps | `gather-extra` and `gather-must-gather` collect diagnostics into Prow artifacts, including after test failures. [openshift/release PR #84698](https://github.com/openshift/release/pull/84698) |

The Prow `/test` commands are platform-specific job variants; `/test network-tests`, `/test deploy`, and `/test conformance` are useful shorthand, not the literal generated command names in the current Prow configuration.

## Operational labels without confirmed test-plan IDs

These selectors exist to organize execution but are not assigned test-plan IDs by the confirmed mappings above.

| Label | Relationship between selected tests |
| --- | --- |
| `cluster-health` | Reusable pre/post validation of cluster and DPU-worker health. Generic health checks alone do not establish coverage of a specific resilience test case. |
| `sanity` | Baseline deployment, workload, pod-readiness, and connectivity smoke checks. |
| `hbn` | Cross-node HBN connectivity checks inside the sanity suite at standard and jumbo MTU. |
| `upstream` | Checks implemented with helpers imported from the `doca-platform` E2E library. Combine with a component selector to narrow the implementation, but do not infer a test-plan ID from the combination unless it is confirmed above. |
| `dpf-operator` | Component selector for imported DPFOperatorConfig checks; use with `upstream`. |
| `leader-election` | Component selector for the imported provisioning-controller leader-failover check; it is not `TC-RES-015` coverage. |
| `dpudeployment` | Component selector for imported readiness and disruptive-upgrade checks; distinct from `dpudeployment-lifecycle`. |
| `requires-nodes` | Modifier for imported checks that require discovered DPU nodes. |
| `disruptive` | Modifier for tests that intentionally exercise upgrade, drain, hold, or recovery behavior. |
| `host-mapping-hardware` | Four ordered hardware specs: real DPU/DPUNode readiness, BMH mapping before tenant release, host release through a Ready tenant Node, and final mapping/DPU health. Operational coverage only; disabled unless explicitly enabled and not selected during ordinary validation. |

Synthetic `host-mapping` coverage runs in the `dpf-hcp-provisioner-operator` AWS E2E job. No new `TC-*` test-plan ID is assigned to it. The `host-mapping-hardware` selector is owned by this repository and is reserved for the separate opt-in hardware suite. No test-plan ID is assigned to that operational coverage.

## Smoke selection

The `smoke` label selects Sanity, TC-RES-013, TC-LOG-001, TC-DPUD-002, TC-DPUD-004, TC-DPUD-005, TC-DPUD-006, TC-SVC-001, TC-SVC-003, and TC-INST-003. TC-LOG-002 runs through the existing `AfterSuite` hook.

TC-RES-013 also carries `disruptive`. Populate the configured management workload namespace before running the filter. Use `smoke && !disruptive` to exclude the worker drain.

## Prow daily and biweekly E2E pipelines

The authoritative job definitions are in [`openshift/release`](https://github.com/openshift/release), not this repository's Makefile. The periodic job configuration points to the named test target, and the target lists its ordered deployment and test steps.

| Pipeline | Schedule and cluster profile | Ordered test steps | Prow evidence |
| --- | --- | --- | --- |
| Daily `daily-e2e-doca4` (main) | Daily at `00:30 UTC`; `metal-dpf-doca4` cluster profile | Deploy cluster → load kubeconfig → sanity → network tests → node-density CNI → DPF E2E | [main job target](https://github.com/openshift/release/blob/main/ci-operator/config/rh-ecosystem-edge/openshift-dpf/rh-ecosystem-edge-openshift-dpf-main.yaml#L28-L62); [generated periodic Prow job](https://github.com/openshift/release/blob/main/ci-operator/jobs/rh-ecosystem-edge/openshift-dpf/rh-ecosystem-edge-openshift-dpf-main-periodics.yaml#L1-L47) |
| Biweekly `biweekly-e2e-doca8` (release-4.22) | Mondays and Wednesdays at `00:30 UTC` (`30 0 * * 1,3`); `metal-dpf-doca8` cluster profile | Deploy cluster → load kubeconfig → sanity → network tests → DPF E2E | [release-4.22 job target](https://github.com/openshift/release/blob/main/ci-operator/config/rh-ecosystem-edge/openshift-dpf/rh-ecosystem-edge-openshift-dpf-release-4.22.yaml#L28-L58); [generated periodic Prow job](https://github.com/openshift/release/blob/main/ci-operator/jobs/rh-ecosystem-edge/openshift-dpf/rh-ecosystem-edge-openshift-dpf-release-4.22-periodics.yaml#L1-L47) |

Both periodic pipelines run the ordinary full DPF Go E2E suite. The shared `dpf-hypervisor-e2e` step defaults `E2E_GO_LABEL_FILTER` to `"!host-mapping && !host-mapping-hardware"`, so these jobs exclude both mapping suites. The release step definition and command are documented in [`dpf-hypervisor-e2e-ref.yaml`](https://github.com/openshift/release/blob/main/ci-operator/step-registry/dpf/hypervisor/e2e/dpf-hypervisor-e2e-ref.yaml#L15-L24) and [`dpf-hypervisor-e2e-commands.sh`](https://github.com/openshift/release/blob/main/ci-operator/step-registry/dpf/hypervisor/e2e/dpf-hypervisor-e2e-commands.sh#L10-L14). Both jobs also attach `gather-extra` and `gather-must-gather` post steps for artifacts.

## Host-mapping coverage

Synthetic `host-mapping` coverage runs in the `dpf-hcp-provisioner-operator` AWS E2E job, not in an openshift-dpf Prow job. The 45-spec suite moved there from openshift-dpf, and the old doca4 synthetic job was removed. No `TC-*` test-plan ID is assigned to it.

The `host-mapping-hardware` selector belongs to this repository's separate opt-in hardware suite. It is operational coverage with four ordered specs against a configured real BMH/DPU pair and tenant cluster, and no test-plan ID is assigned. The suite is disabled unless `ZT_ASSISTED_FLOW_HARDWARE_ENABLED=true`. No hardware Prow job is defined, so ordinary periodic jobs do not run it.

## Updating this matrix

1. Add a test-plan ID to the Ginkgo `Describe` name when the test has a one-to-one case mapping.
2. Add an individual label when a case must be independently selectable; otherwise identify its shared suite and make the grouping explicit.
3. Verify the behavior against the documented manual scenario. A PR title or test-matrix entry alone is not enough to claim full scenario coverage.
4. Record deployment, Prow, post-job, and external-repository coverage in the workflow section instead of inventing a local label.
5. Link the implementation commit or authoritative job definition so each mapping can be audited later.
