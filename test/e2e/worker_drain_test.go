package e2e

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/kubectl/pkg/drain"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/openshift-dpf/test/utils"
)

const (
	workerDrainTimeout          = 5 * time.Minute
	workerRecoveryTimeout       = 5 * time.Minute
	workerSchedulabilityTimeout = 2 * time.Minute
	workerDrainPollInterval     = 5 * time.Second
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
		baselineWorkloads, err = readyDrainWorkloads(specCtx, mgmtClient, cfg.WorkloadNamespace)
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
			return restoreWorkerSchedulability(ctx, mgmtClient, target)
		}).WithTimeout(workerSchedulabilityTimeout).WithPolling(workerDrainPollInterval).Should(Succeed(),
			"TC-RES-013 cleanup failed for management node %s. Verify its UID %s before manual recovery with oc adm uncordon %s",
			target.Name, target.UID, target.Name)

		By(fmt.Sprintf("Checking workload recovery after the interrupted drain of management node %s", target.Name))
		Eventually(cleanupCtx, func(ctx context.Context) error {
			return workerDrainRecovery(ctx, target, baselineWorkloads, nil)
		}).WithTimeout(workerRecoveryTimeout).WithPolling(workerDrainPollInterval).Should(Succeed(),
			"TC-RES-013 cleanup: workloads did not recover on management node %s", target.Name)
	})

	It("cordons the selected management worker, evicts workloads and preserves Ready DaemonSet pods", func(specCtx SpecContext) {
		By(fmt.Sprintf("Confirming management node %s is eligible and has a supported eviction API", target.Name))
		current, err := getDrainTarget(specCtx, mgmtClient, target)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 cordon: refresh target")
		Expect(selectWorkerDrainTarget([]corev1.Node{*current}, nil)).NotTo(BeNil(),
			"TC-RES-013 cordon: management node %s is no longer a Ready, schedulable DPU-enabled worker", target.Name)
		Expect(utils.RequirePodEviction(mgmtClientset)).To(Succeed(), "TC-RES-013 preflight: management node %s", target.Name)

		By(fmt.Sprintf("Rechecking baseline workload pods on management node %s before cordon", target.Name))
		workloads, err := readyDrainWorkloads(specCtx, mgmtClient, cfg.WorkloadNamespace)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 before cordon: recheck namespace %s", cfg.WorkloadNamespace)
		Expect(podUIDsByNode(workloads)).To(Equal(podUIDsByNode(baselineWorkloads)),
			"TC-RES-013 before cordon: workloads in namespace %s changed before eviction (baseline pods: %v, current pods: %v)",
			cfg.WorkloadNamespace, workloadPodNames(baselineWorkloads), workloadPodNames(workloads))

		By(fmt.Sprintf("Cordoning management node %s and confirming it is unschedulable", target.Name))
		restoreSchedulability = true
		cordonCtx, cancel := context.WithTimeout(specCtx, workerSchedulabilityTimeout)
		err = utils.SetNodeUnschedulable(cordonCtx, mgmtClient, current, true)
		cancel()
		if apierrors.IsConflict(err) {
			// The optimistic lock rejected the patch without changing the node.
			restoreSchedulability = false
		}
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 cordon: management node %s", target.Name)
		Eventually(specCtx, func(ctx context.Context) error {
			current, err := getDrainTarget(ctx, mgmtClient, target)
			if err != nil {
				return err
			}
			if !current.Spec.Unschedulable || !utils.IsNodeReady(*current) {
				return fmt.Errorf("management node %s after cordon: Ready=%t unschedulable=%t, want both true",
					target.Name, utils.IsNodeReady(*current), current.Spec.Unschedulable)
			}
			return nil
		}).WithTimeout(workerSchedulabilityTimeout).WithPolling(workerDrainPollInterval).Should(Succeed(),
			"TC-RES-013 verify cordon: management node %s", target.Name)

		By(fmt.Sprintf("Draining management node %s within %s while retaining DaemonSet pods", target.Name, workerDrainTimeout))
		drainCtx, cancel := context.WithTimeout(specCtx, workerDrainTimeout)
		err = utils.DrainNode(drainCtx, target.Name, drain.Helper{
			Client:               mgmtClientset,
			IgnoreAllDaemonSets:  true,
			Force:                true,
			DeleteEmptyDirData:   true,
			GracePeriodSeconds:   -1,
			Timeout:              workerDrainTimeout,
			EvictErrorRetryDelay: workerDrainPollInterval,
			Out:                  GinkgoWriter,
			ErrOut:               GinkgoWriter,
		})
		cancel()
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 drain: management node %s", target.Name)

		By(fmt.Sprintf("Verifying evicted workload UIDs are gone and DaemonSet pods remain Ready on management node %s", target.Name))
		pods, err := utils.ListPodsOnNode(specCtx, mgmtClient, target.Name)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 verify drain")
		Expect(drainedWorkerPodsHealthy(target.Name, pods, daemonPods, workloadUIDs)).To(Succeed(), "TC-RES-013 verify drain")
	})

	It("uncordons the management worker and verifies workload and cluster recovery", func(specCtx SpecContext) {
		By(fmt.Sprintf("Uncordoning management node %s", target.Name))
		Eventually(specCtx, func(ctx context.Context) error {
			return restoreWorkerSchedulability(ctx, mgmtClient, target)
		}).WithTimeout(workerSchedulabilityTimeout).WithPolling(workerDrainPollInterval).Should(Succeed(),
			"TC-RES-013 uncordon: management node %s", target.Name)
		restoreSchedulability = false

		By(fmt.Sprintf("Waiting for the workload namespace pod count to recover after uncordoning management node %s", target.Name))
		Eventually(specCtx, func(ctx context.Context) error {
			return workerDrainRecovery(ctx, target, baselineWorkloads, workloadUIDs)
		}).WithTimeout(workerRecoveryTimeout).WithPolling(workerDrainPollInterval).Should(Succeed(),
			"TC-RES-013 recovery within %s: management node %s", workerRecoveryTimeout, target.Name)

		By("Confirming DPUDeployment, DPU, hosted network, and cluster health after recovery")
		Eventually(specCtx, dpuReprovisioningPreflightFailure).WithTimeout(cfg.ClusterHealthTimeout).
			WithPolling(30*time.Second).Should(BeEmpty(), "TC-RES-013 cluster recovery after draining management node %s", target.Name)
		pods, err := utils.ListPodsOnNode(specCtx, mgmtClient, target.Name)
		Expect(err).NotTo(HaveOccurred(), "TC-RES-013 recovery: count pods on management node %s", target.Name)
		GinkgoWriter.Printf("TC-RES-013 management node %s pod counts: before=%d after=%d\n", target.Name, initialPodCount, len(pods))
	})
})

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

func getDrainTarget(ctx context.Context, c client.Client, original *corev1.Node) (*corev1.Node, error) {
	node := &corev1.Node{}
	if err := c.Get(ctx, client.ObjectKey{Name: original.Name}, node); err != nil {
		return nil, fmt.Errorf("read management node %s: %w", original.Name, err)
	}
	if node.UID != original.UID {
		return nil, fmt.Errorf("management node %s changed identity from UID %s to %s", node.Name, original.UID, node.UID)
	}
	return node, nil
}

func restoreWorkerSchedulability(ctx context.Context, c client.Client, original *corev1.Node) error {
	node, err := getDrainTarget(ctx, c, original)
	if err != nil {
		return err
	}
	if !node.Spec.Unschedulable {
		return nil
	}
	if err := utils.SetNodeUnschedulable(ctx, c, node, false); err != nil {
		return err
	}
	node, err = getDrainTarget(ctx, c, original)
	if err != nil {
		return err
	}
	if node.Spec.Unschedulable {
		return fmt.Errorf("management node %s is still unschedulable after uncordon", node.Name)
	}
	return nil
}

func drainedWorkerPodsHealthy(nodeName string, current, daemonPods []corev1.Pod, workloadUIDs map[types.UID]bool) error {
	podsByUID := make(map[types.UID]*corev1.Pod, len(current))
	for i := range current {
		pod := &current[i]
		if workloadUIDs[pod.UID] {
			return fmt.Errorf("evicted workload pod %s/%s (UID %s) is still on management node %s", pod.Namespace, pod.Name, pod.UID, nodeName)
		}
		podsByUID[pod.UID] = pod
	}
	for _, daemon := range daemonPods {
		pod := podsByUID[daemon.UID]
		if problems := utils.PodReadinessProblems(pod); len(problems) != 0 {
			return fmt.Errorf("DaemonSet pod %s/%s (UID %s) did not remain Ready on management node %s: %s",
				daemon.Namespace, daemon.Name, daemon.UID, nodeName, strings.Join(problems, ", "))
		}
	}
	return nil
}

func isDaemonSetPod(pod *corev1.Pod) bool {
	owner := metav1.GetControllerOf(pod)
	return owner != nil && owner.Kind == "DaemonSet" && owner.APIVersion == appsv1.SchemeGroupVersion.String()
}

func drainWorkloadUIDs(pods []corev1.Pod, nodeName string) map[types.UID]bool {
	uids := make(map[types.UID]bool)
	for i := range pods {
		pod := &pods[i]
		_, mirror := pod.Annotations[corev1.MirrorPodAnnotationKey]
		if pod.Spec.NodeName == nodeName && !mirror && !isDaemonSetPod(pod) {
			uids[pod.UID] = true
		}
	}
	return uids
}

func readyDrainWorkloads(ctx context.Context, c client.Client, namespace string) ([]corev1.Pod, error) {
	pods := &corev1.PodList{}
	if err := c.List(ctx, pods, client.InNamespace(namespace)); err != nil {
		return nil, fmt.Errorf("list workload pods in management namespace %s: %w", namespace, err)
	}

	active := make([]corev1.Pod, 0, len(pods.Items))
	for i := range pods.Items {
		pod := &pods.Items[i]
		if pod.Status.Phase == corev1.PodSucceeded {
			continue
		}
		if problems := utils.PodReadinessProblems(pod); len(problems) != 0 {
			return nil, fmt.Errorf("workload pod %s/%s on management node %q is not Ready: %s",
				pod.Namespace, pod.Name, pod.Spec.NodeName, strings.Join(problems, ", "))
		}
		active = append(active, *pod)
	}
	if len(active) == 0 {
		return nil, fmt.Errorf("no active workload pods exist in management namespace %s", namespace)
	}
	return active, nil
}

func workloadPodNames(pods []corev1.Pod) []string {
	names := make([]string, 0, len(pods))
	for _, pod := range pods {
		names = append(names, pod.Name)
	}
	slices.Sort(names)
	return names
}

func compareDrainWorkloads(namespace string, baseline, current []corev1.Pod, evictedUIDs map[types.UID]bool) error {
	if len(current) != len(baseline) {
		return fmt.Errorf("workload pods in namespace %s: expected %d Ready pods %v, found %d Ready pods %v",
			namespace, len(baseline), workloadPodNames(baseline), len(current), workloadPodNames(current))
	}
	for _, pod := range current {
		if evictedUIDs[pod.UID] {
			return fmt.Errorf("workload pod %s/%s on management node %s still has pre-drain UID %s",
				namespace, pod.Name, pod.Spec.NodeName, pod.UID)
		}
	}
	return nil
}

func workerDrainRecovery(ctx context.Context, target *corev1.Node, baseline []corev1.Pod, evictedUIDs map[types.UID]bool) error {
	node, err := getDrainTarget(ctx, mgmtClient, target)
	if err != nil {
		return err
	}
	if !utils.IsNodeReady(*node) || node.Spec.Unschedulable {
		return fmt.Errorf("management node %s has Ready=%t unschedulable=%t, want Ready and schedulable",
			node.Name, utils.IsNodeReady(*node), node.Spec.Unschedulable)
	}

	namespace := cfg.WorkloadNamespace
	workloads, err := readyDrainWorkloads(ctx, mgmtClient, namespace)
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
