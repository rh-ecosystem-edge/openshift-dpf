package e2e

import (
	"context"
	"fmt"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/types"

	"github.com/openshift-dpf/test/utils"
)

const (
	workerDrainTimeout    = 5 * time.Minute
	workerRecoveryTimeout = 5 * time.Minute
)

var _ = Describe("TC-RES-013: Cordon and drain one DPU-enabled management worker", Label("resiliency-worker-cordon-drain", "resiliency", "disruptive", "smoke"), Ordered, Serial, func() {
	var (
		target                *corev1.Node
		daemonPods            []corev1.Pod
		baselineWorkloads     []corev1.Pod
		workloadUIDs          map[types.UID]bool
		initialPodCount       int
		restoreSchedulability bool
	)

	BeforeAll(func(specCtx SpecContext) {
		By("Finding Ready, schedulable DPU-enabled workers on the management cluster")
		workers, err := utils.GetReadyWorkerNodes(specCtx, mgmtClient)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 preflight: list Ready management worker nodes")
		if selectWorkerDrainTarget(workers, nil) == nil {
			Skip("TC-RES-013 requires at least one Ready, schedulable DPU-enabled management worker")
		}
		By("Recording the names and count of Ready pods in the configured workload namespace")
		baselineWorkloads, err = readyDrainWorkloads(specCtx, mgmtClient, cfg.WorkloadNamespace, true)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 preflight: read management workloads")
		target = selectWorkerDrainTarget(workers, baselineWorkloads)
		Expect(target).NotTo(BeNil(),
			"TC-RES-013 preflight: no evictable workload pods in namespace %s run on an eligible management worker (namespace pods: %v)",
			cfg.WorkloadNamespace, workloadPodNames(baselineWorkloads))
		workloadUIDs = drainWorkloadUIDs(baselineWorkloads, target.Name)
		GinkgoWriter.Printf("TC-RES-013 selected management worker %s\n", target.Name)
		GinkgoWriter.Printf("TC-RES-013 workload baseline in namespace %s: count=%d pods=%v\n",
			cfg.WorkloadNamespace, len(baselineWorkloads), workloadPodNames(baselineWorkloads))

		By("Checking DPF health and recording the management node's infrastructure pods")
		Expect(dpuReprovisioningPreflightFailure()).To(BeEmpty(), "TC-RES-013 preflight: DPF or cluster health before draining management node %s", target.Name)
		pods, err := utils.ListPodsOnNode(specCtx, mgmtClient, target.Name)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 preflight: capture pod baseline")
		initialPodCount = len(pods)
		for i := range pods {
			pod := &pods[i]
			if pod.Status.Phase == corev1.PodSucceeded || pod.Status.Phase == corev1.PodFailed {
				continue
			}
			Expect(utils.PodReadinessProblems(pod)).To(BeEmpty(),
				"TC-RES-013 preflight: management node %s pod %s/%s is not Ready", target.Name, pod.Namespace, pod.Name)
			if isDaemonSetPod(pod) {
				daemonPods = append(daemonPods, *pod)
			}
		}
		Expect(daemonPods).NotTo(BeEmpty(), "TC-RES-013 preflight: no Ready DaemonSet pods found on management node %s", target.Name)
		GinkgoWriter.Printf("TC-RES-013 management node %s had %d pods before drain, including %d Ready DaemonSet pods\n", target.Name, initialPodCount, len(daemonPods))
	})

	AfterAll(func(cleanupCtx SpecContext) {
		if !restoreSchedulability {
			return
		}

		By(fmt.Sprintf("Restoring schedulability of management node %s", target.Name))
		Eventually(cleanupCtx, func(ctx context.Context) error {
			return utils.RestoreDrainNodeSchedulability(ctx, mgmtClient, target)
		}).WithTimeout(drainSchedulabilityTimeout).WithPolling(drainPollInterval).Should(Succeed(),
			"TC-RES-013 cleanup failed for management node %s. Verify its UID %s before manual recovery with oc adm uncordon %s",
			target.Name, target.UID, target.Name)

		By(fmt.Sprintf("Checking workload recovery after the interrupted drain of management node %s", target.Name))
		Eventually(cleanupCtx, func(ctx context.Context) error {
			return workerDrainRecovery(ctx, target, baselineWorkloads, nil)
		}).WithTimeout(workerRecoveryTimeout).WithPolling(drainPollInterval).Should(Succeed(),
			"TC-RES-013 cleanup: workloads did not recover on management node %s", target.Name)
	})

	It("cordons the selected management worker, evicts workloads and preserves Ready DaemonSet pods", func(specCtx SpecContext) {
		By(fmt.Sprintf("Confirming management node %s is eligible and has a supported eviction API", target.Name))
		current, err := utils.GetNodeWithUID(specCtx, mgmtClient, target)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 cordon: refresh target")
		Expect(selectWorkerDrainTarget([]corev1.Node{*current}, nil)).NotTo(BeNil(),
			"TC-RES-013 cordon: management node %s is no longer a Ready, schedulable DPU-enabled worker", target.Name)
		Expect(utils.RequirePodEviction(mgmtClientset)).To(Succeed(), "TC-RES-013 preflight: management node %s", target.Name)

		By(fmt.Sprintf("Rechecking baseline workload pods on management node %s before cordon", target.Name))
		workloads, err := readyDrainWorkloads(specCtx, mgmtClient, cfg.WorkloadNamespace, true)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 before cordon: recheck namespace %s", cfg.WorkloadNamespace)
		Expect(podUIDsByNode(workloads)).To(Equal(podUIDsByNode(baselineWorkloads)),
			"TC-RES-013 before cordon: workloads in namespace %s changed before eviction (baseline pods: %v, current pods: %v)",
			cfg.WorkloadNamespace, workloadPodNames(baselineWorkloads), workloadPodNames(workloads))

		By(fmt.Sprintf("Cordoning management node %s and confirming it is unschedulable", target.Name))
		restoreSchedulability = true
		cordonCtx, cancel := context.WithTimeout(specCtx, drainSchedulabilityTimeout)
		err = utils.SetNodeUnschedulable(cordonCtx, mgmtClient, current, true)
		cancel()
		if apierrors.IsConflict(err) {
			// The optimistic lock rejected the patch without changing the node.
			restoreSchedulability = false
		}
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 cordon: management node %s", target.Name)
		Eventually(specCtx, func(ctx context.Context) error {
			return utils.CheckDrainNodeState(ctx, mgmtClient, target, true)
		}).WithTimeout(drainSchedulabilityTimeout).WithPolling(drainPollInterval).Should(Succeed(),
			"TC-RES-013 verify cordon: management node %s", target.Name)

		By(fmt.Sprintf("Draining management node %s within %s while retaining DaemonSet pods", target.Name, workerDrainTimeout))
		err = utils.DrainCordonedNode(specCtx, mgmtClientset, target.Name, workerDrainTimeout, GinkgoWriter)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 drain: management node %s", target.Name)

		By(fmt.Sprintf("Verifying evicted workload UIDs are gone and DaemonSet pods remain Ready on management node %s", target.Name))
		pods, err := utils.ListPodsOnNode(specCtx, mgmtClient, target.Name)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 verify drain")
		Expect(drainedNodePodsHealthy(target.Name, pods, daemonPods, workloadUIDs)).To(Succeed(), "TC-RES-013 verify drain")
	})

	It("uncordons the management worker and verifies workload and cluster recovery", func(specCtx SpecContext) {
		By(fmt.Sprintf("Uncordoning management node %s", target.Name))
		Eventually(specCtx, func(ctx context.Context) error {
			return utils.RestoreDrainNodeSchedulability(ctx, mgmtClient, target)
		}).WithTimeout(drainSchedulabilityTimeout).WithPolling(drainPollInterval).Should(Succeed(),
			"TC-RES-013 uncordon: management node %s", target.Name)
		restoreSchedulability = false

		By(fmt.Sprintf("Waiting for the workload namespace pod count to recover after uncordoning management node %s", target.Name))
		Eventually(specCtx, func(ctx context.Context) error {
			return workerDrainRecovery(ctx, target, baselineWorkloads, workloadUIDs)
		}).WithTimeout(workerRecoveryTimeout).WithPolling(drainPollInterval).Should(Succeed(),
			"TC-RES-013 recovery within %s: management node %s", workerRecoveryTimeout, target.Name)

		By("Confirming DPUDeployment, DPU, hosted network, and cluster health after recovery")
		Eventually(specCtx, dpuReprovisioningPreflightFailure).WithTimeout(cfg.ClusterHealthTimeout).
			WithPolling(30*time.Second).Should(BeEmpty(), "TC-RES-013 cluster recovery after draining management node %s", target.Name)
		pods, err := utils.ListPodsOnNode(specCtx, mgmtClient, target.Name)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 recovery: count pods on management node %s", target.Name)
		GinkgoWriter.Printf("TC-RES-013 management node %s pod counts: before=%d after=%d\n", target.Name, initialPodCount, len(pods))
	})
})

// selectWorkerDrainTarget finds a Ready, schedulable management DPU worker that can be drained.
// It returns the first eligible worker by name, or nil when no worker qualifies.
func selectWorkerDrainTarget(nodes []corev1.Node, workloadPods []corev1.Pod) *corev1.Node {
	var selected *corev1.Node
	for i := range nodes {
		node := &nodes[i]
		_, worker := node.Labels["node-role.kubernetes.io/worker"]
		_, controlPlane := node.Labels["node-role.kubernetes.io/control-plane"]
		_, master := node.Labels["node-role.kubernetes.io/master"]
		if !worker || controlPlane || master || !hasDPUEnabledLabel(*node) || !utils.IsNodeReady(*node) ||
			node.Spec.Unschedulable || node.DeletionTimestamp != nil ||
			(workloadPods != nil && len(drainWorkloadUIDs(workloadPods, node.Name)) == 0) {
			continue
		}
		if selected == nil || node.Name < selected.Name {
			selected = node
		}
	}
	return selected
}

// workerDrainRecovery verifies the original worker and its workload namespace after uncordon.
// It returns an error if node readiness, workload count, or eviction identity differs from the expected state.
func workerDrainRecovery(ctx context.Context, target *corev1.Node, baseline []corev1.Pod, evictedUIDs map[types.UID]bool) error {
	if err := utils.CheckDrainNodeState(ctx, mgmtClient, target, false); err != nil {
		return err
	}

	namespace := cfg.WorkloadNamespace
	workloads, err := readyDrainWorkloads(ctx, mgmtClient, namespace, true)
	if err != nil {
		return err
	}
	if err := compareDrainWorkloads(namespace, baseline, workloads, evictedUIDs); err != nil {
		return err
	}
	GinkgoWriter.Printf("TC-RES-013 workload pods in namespace %s: before=%d %v, after=%d %v\n",
		namespace, len(baseline), workloadPodNames(baseline), len(workloads), workloadPodNames(workloads))
	return nil
}
