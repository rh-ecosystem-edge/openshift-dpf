// Topic: Cordon and drain control-plane nodes hosting HyperShift control-plane pods.
// Description: Cordon, drain, and uncordon one management control-plane node. Verify quick recovery.
// Prerequisites: A healthy DPF deployment with at least three Ready, schedulable management control-plane nodes.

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
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/openshift-dpf/test/utils"
)

const (
	controlPlaneDrainTimeout    = 10 * time.Minute
	controlPlaneRecoveryTimeout = 5 * time.Minute
)

type controlPlaneDrainTarget struct {
	node              *corev1.Node
	controller        drainPodController
	pod               corev1.Pod
	hasRelocationPeer bool
}

type drainPodController struct {
	namespace, kind, name string
	uid                   types.UID
}

// String describes the owning workload controller for diagnostics.
// It returns the controller kind and its namespace-qualified name.
func (owner drainPodController) String() string {
	return fmt.Sprintf("%s %s/%s", owner.kind, owner.namespace, owner.name)
}

type controlPlaneDrainPods struct {
	hosted   map[drainPodController][]corev1.Pod
	dpf      map[drainPodController][]corev1.Pod
	workload []corev1.Pod
}

var _ = Describe("TC-RES-017: Cordon and drain one management control-plane node hosting HyperShift",
	Label("resiliency-control-plane-cordon-drain", "resiliency", "disruptive", "smoke"), Ordered, Serial, func() {
		var (
			target                controlPlaneDrainTarget
			baseline              controlPlaneDrainPods
			management, hosted    []corev1.Node
			daemonPods            []corev1.Pod
			evictedUIDs           map[types.UID]bool
			initialTargetPodCount int
			restoreSchedulability bool
		)

		// waitForRecovery waits for node, workload, and cluster health after uncordon.
		// It fails the spec with the unmet recovery condition.
		waitForRecovery := func(specCtx SpecContext, evicted map[types.UID]bool, phase string) {
			GinkgoHelper()
			By("Verifying management node readiness and baseline Ready pod counts")
			Eventually(specCtx, func(ctx context.Context) error {
				if err := utils.CheckDrainNodeState(ctx, mgmtClient, target.node, false); err != nil {
					return err
				}
				nodes := &corev1.NodeList{}
				if err := mgmtClient.List(ctx, nodes); err != nil {
					return fmt.Errorf("list management nodes: %w", err)
				}
				if err := checkDrainNodesReady("management", management, nodes.Items); err != nil {
					return err
				}
				return baseline.verifyRecovery(ctx, evicted)
			}).WithTimeout(controlPlaneRecoveryTimeout).WithPolling(drainPollInterval).Should(Succeed(),
				"TC-RES-017 %s: management node %s and workloads", phase, target.node.Name)

			By("Verifying DPF health, baseline hosted DPU workers, and both clusters' operators")
			Eventually(specCtx, func() error {
				if failure := dpuReprovisioningPreflightFailure(); failure != "" {
					return fmt.Errorf("DPF and cluster health: %s", failure)
				}
				return checkDrainNodesReady("hosted DPU", hosted, dpuWorkers)
			}).WithTimeout(cfg.ClusterHealthTimeout).WithPolling(30*time.Second).Should(Succeed(),
				"TC-RES-017 %s: cluster health after uncordoning management node %s", phase, target.node.Name)
			logDrainNodes("management baseline after recovery", management)
			logDrainNodes("hosted DPU after recovery", dpuWorkers)
		}

		BeforeAll(func(specCtx SpecContext) {
			By("Checking that at least three management control-plane nodes are Ready and schedulable")
			nodes := &corev1.NodeList{}
			Expect(mgmtClient.List(specCtx, nodes)).To(Succeed(), "TC-RES-017 preflight: list management nodes")
			if ready := countSchedulableControlPlaneNodes(nodes.Items); ready < 3 {
				Skip(fmt.Sprintf("TC-RES-017 requires at least three Ready, schedulable management control-plane nodes, found %d", ready))
			}
			management = nodes.Items
			Expect(checkDrainNodesReady("management", management, nodes.Items)).To(Succeed(),
				"TC-RES-017 preflight: management node readiness")

			By("Finding a management control-plane node with a Ready HyperShift pod and drainable DPF pods")
			var err error
			baseline.hosted, _, err = listDrainControllerPods(specCtx, cfg.HostedControlPlaneNamespace)
			Expect(err).NotTo(HaveOccurred(), "TC-RES-017 preflight: find HyperShift pods in management namespace %s", cfg.HostedControlPlaneNamespace)
			var dpfPods []corev1.Pod
			baseline.dpf, dpfPods, err = listDrainControllerPods(specCtx, cfg.DPFNamespace)
			Expect(err).NotTo(HaveOccurred(), "TC-RES-017 preflight: find DPF pods in management namespace %s", cfg.DPFNamespace)
			target = selectControlPlaneDrainTarget(management, baseline.hosted, dpfPods)
			if target.node == nil {
				Skip(fmt.Sprintf("TC-RES-017 found no eligible management control-plane node with a Ready HyperShift control-plane pod in %s and no preserved DPF pods in %s",
					cfg.HostedControlPlaneNamespace, cfg.DPFNamespace))
			}
			GinkgoWriter.Printf("TC-RES-017 target: management node %s (UID %s), %s pod %s (UID %s)\n",
				target.node.Name, target.node.UID, target.controller, target.pod.Name, target.pod.UID)
			if !target.hasRelocationPeer {
				GinkgoWriter.Printf("TC-RES-017: %s has no available peer while %s is cordoned; checking replica recovery after uncordon\n",
					target.controller, target.node.Name)
			}

			By("Recording Ready management nodes, hosted DPU workers, and baseline workload pods")
			Expect(dpuReprovisioningPreflightFailure()).To(BeEmpty(), "TC-RES-017 preflight: DPF or cluster health before draining %s", target.node.Name)
			hosted = slices.Clone(dpuWorkers)
			logDrainNodes("management", management)
			logDrainNodes("hosted DPU", hosted)
			for owner, pods := range baseline.dpf {
				if len(drainWorkloadUIDs(pods, target.node.Name)) == 0 {
					delete(baseline.dpf, owner)
				}
			}
			for _, groups := range []map[drainPodController][]corev1.Pod{baseline.hosted, baseline.dpf} {
				for owner, pods := range groups {
					Expect(checkDrainControllerPodsReady(owner, pods)).To(Succeed(), "TC-RES-017 preflight: controller pods")
					logDrainPods(owner.String(), pods)
				}
			}
			baseline.workload, err = readyDrainWorkloads(specCtx, mgmtClient, cfg.WorkloadNamespace, false)
			Expect(err).NotTo(HaveOccurred(), "TC-RES-017 preflight: management workload namespace %s", cfg.WorkloadNamespace)
			if len(baseline.workload) == 0 {
				GinkgoWriter.Printf("TC-RES-017 no active workload pods in management namespace %s\n", cfg.WorkloadNamespace)
			} else {
				logDrainPods("management workload namespace "+cfg.WorkloadNamespace, baseline.workload)
			}
		})

		AfterAll(func(cleanupCtx SpecContext) {
			if !restoreSchedulability {
				return
			}
			By(fmt.Sprintf("Restoring schedulability of management control-plane node %s", target.node.Name))
			Eventually(cleanupCtx, func(ctx context.Context) error {
				return utils.RestoreDrainNodeSchedulability(ctx, mgmtClient, target.node)
			}).WithTimeout(drainSchedulabilityTimeout).WithPolling(drainPollInterval).Should(Succeed(),
				"TC-RES-017 cleanup: verify node %s still has UID %s before manual recovery with oc adm uncordon %s",
				target.node.Name, target.node.UID, target.node.Name)
			waitForRecovery(cleanupCtx, nil, "cleanup after interrupted drain")
		})

		It("cordons and drains the control-plane node and verifies DPF eviction and hosted API access", func(specCtx SpecContext) {
			By("Rechecking the control-plane peers, selected pod, and supported eviction API")
			nodes := &corev1.NodeList{}
			Expect(mgmtClient.List(specCtx, nodes)).To(Succeed(), "TC-RES-017 before cordon: list management nodes")
			Expect(countSchedulableControlPlaneNodes(nodes.Items)).To(BeNumerically(">=", 3),
				"TC-RES-017 before cordon: need three Ready, schedulable management control-plane nodes")
			Expect(checkDrainNodesReady("management", management, nodes.Items)).To(Succeed(),
				"TC-RES-017 before cordon: management baseline node readiness")
			Expect(utils.RequirePodEviction(mgmtClientset)).To(Succeed(), "TC-RES-017 before cordon: management eviction API")

			pods, err := utils.ListPodsOnNode(specCtx, mgmtClient, target.node.Name)
			Expect(err).NotTo(HaveOccurred(), "TC-RES-017 before cordon: list pods on management node %s", target.node.Name)
			Expect(preservedDPFPods(pods, cfg.DPFNamespace)).To(BeEmpty(),
				"TC-RES-017 before cordon: management node %s has pods in %s that drain must preserve", target.node.Name, cfg.DPFNamespace)
			var selected *corev1.Pod
			for i := range pods {
				pod := &pods[i]
				if pod.UID == target.pod.UID {
					selected = pod
				}
				if isDaemonSetPod(pod) && pod.Status.Phase != corev1.PodSucceeded && pod.Status.Phase != corev1.PodFailed {
					Expect(utils.PodReadinessProblems(pod)).To(BeEmpty(),
						"TC-RES-017 before cordon: DaemonSet pod %s/%s on management node %s", pod.Namespace, pod.Name, target.node.Name)
					daemonPods = append(daemonPods, *pod)
				}
			}
			Expect(utils.PodReadinessProblems(selected)).To(BeEmpty(),
				"TC-RES-017 before cordon: selected HyperShift pod %s/%s (UID %s) on management node %s",
				target.pod.Namespace, target.pod.Name, target.pod.UID, target.node.Name)
			Expect(daemonPods).NotTo(BeEmpty(), "TC-RES-017 before cordon: no Ready DaemonSet pods on management node %s", target.node.Name)
			initialTargetPodCount = len(pods)
			logDrainPods("management node "+target.node.Name+" before drain", pods)
			evictedUIDs = drainWorkloadUIDs(pods, target.node.Name)

			current, err := utils.GetNodeWithUID(specCtx, mgmtClient, target.node)
			Expect(err).NotTo(HaveOccurred(), "TC-RES-017 before cordon: refresh original node")
			Expect(isSchedulableControlPlaneNode(current)).To(BeTrue(), "TC-RES-017 before cordon: management node %s must still be a Ready, schedulable control-plane node", current.Name)
			By(fmt.Sprintf("Cordoning management control-plane node %s", current.Name))
			restoreSchedulability = true
			cordonCtx, cancel := context.WithTimeout(specCtx, drainSchedulabilityTimeout)
			err = utils.SetNodeUnschedulable(cordonCtx, mgmtClient, current, true)
			cancel()
			if apierrors.IsConflict(err) {
				// An optimistic-lock conflict proves this test did not cordon the node.
				restoreSchedulability = false
			}
			Expect(err).NotTo(HaveOccurred(), "TC-RES-017 cordon: management node %s", current.Name)
			Eventually(specCtx, func(ctx context.Context) error {
				return utils.CheckDrainNodeState(ctx, mgmtClient, target.node, true)
			}).WithTimeout(drainSchedulabilityTimeout).WithPolling(drainPollInterval).Should(Succeed(),
				"TC-RES-017 cordon: verify management node %s is Ready and unschedulable", current.Name)

			By(fmt.Sprintf("Draining management control-plane node %s within %s", current.Name, controlPlaneDrainTimeout))
			Expect(utils.DrainCordonedNode(specCtx, mgmtClientset, current.Name, controlPlaneDrainTimeout, GinkgoWriter)).To(Succeed(),
				"TC-RES-017 drain: management node %s", current.Name)

			verification := fmt.Sprintf("Verifying namespace %s has zero pods on %s and the hosted API responds", cfg.DPFNamespace, current.Name)
			if target.hasRelocationPeer {
				verification += " with a new Ready HyperShift pod on a peer"
			}
			By(verification)
			Eventually(specCtx, func(ctx context.Context) error {
				return verifyControlPlaneDrain(ctx, target, baseline.hosted[target.controller], daemonPods, evictedUIDs)
			}).WithTimeout(controlPlaneRecoveryTimeout).WithPolling(drainPollInterval).Should(Succeed(),
				"TC-RES-017 verify drain: cordoned management node %s", current.Name)
		})

		It("uncordons the original control-plane node and verifies nodes, DPF, and workload recovery", func(specCtx SpecContext) {
			By(fmt.Sprintf("Uncordoning management control-plane node %s", target.node.Name))
			Eventually(specCtx, func(ctx context.Context) error {
				return utils.RestoreDrainNodeSchedulability(ctx, mgmtClient, target.node)
			}).WithTimeout(drainSchedulabilityTimeout).WithPolling(drainPollInterval).Should(Succeed(),
				"TC-RES-017 uncordon: management node %s", target.node.Name)
			restoreSchedulability = false

			waitForRecovery(specCtx, evictedUIDs, "recovery")
			pods, err := utils.ListPodsOnNode(specCtx, mgmtClient, target.node.Name)
			Expect(err).NotTo(HaveOccurred(), "TC-RES-017 recovery: list pods on management node %s", target.node.Name)
			GinkgoWriter.Printf("TC-RES-017 management node %s pod counts: before=%d after=%d\n", target.node.Name, initialTargetPodCount, len(pods))
			logDrainPods("management node "+target.node.Name+" after recovery", pods)
		})
	})

// isSchedulableControlPlaneNode checks the node role, readiness, and schedulability.
// It returns true for a Ready, non-deleting control-plane node that can accept scheduling.
func isSchedulableControlPlaneNode(node *corev1.Node) bool {
	_, controlPlane := node.Labels["node-role.kubernetes.io/control-plane"]
	_, master := node.Labels["node-role.kubernetes.io/master"]
	return (controlPlane || master) && utils.IsNodeReady(*node) && !node.Spec.Unschedulable && node.DeletionTimestamp == nil
}

// countSchedulableControlPlaneNodes checks each node against the control-plane topology requirement.
// It returns the number of Ready, schedulable control-plane nodes.
func countSchedulableControlPlaneNodes(nodes []corev1.Node) int {
	count := 0
	for i := range nodes {
		if isSchedulableControlPlaneNode(&nodes[i]) {
			count++
		}
	}
	return count
}

// selectControlPlaneDrainTarget prefers a Ready HyperShift control-plane pod with a relocation peer.
// It selects by node and pod name within each group and falls back to a pod without a peer.
func selectControlPlaneDrainTarget(nodes []corev1.Node, groups map[drainPodController][]corev1.Pod, dpfPods []corev1.Pod) controlPlaneDrainTarget {
	blocked := make(map[string]bool)
	for i := range dpfPods {
		pod := &dpfPods[i]
		if preservedDrainPod(pod) {
			blocked[pod.Spec.NodeName] = true
		}
	}
	eligible := make(map[string]*corev1.Node)
	nodesByName := make(map[string]*corev1.Node, len(nodes))
	for i := range nodes {
		node := &nodes[i]
		nodesByName[node.Name] = node
		if isSchedulableControlPlaneNode(node) && !blocked[node.Name] {
			eligible[node.Name] = node
		}
	}

	var withPeer, fallback controlPlaneDrainTarget
	for owner, pods := range groups {
		if owner.kind != "Deployment" || (owner.name != "kube-controller-manager" && owner.name != "kube-apiserver" && owner.name != "kube-scheduler") {
			continue
		}
		for i := range pods {
			pod := &pods[i]
			node := eligible[pod.Spec.NodeName]
			if node == nil || !podIsReady(pod) {
				continue
			}
			target := &fallback
			if hasControlPlaneRelocationPeer(pod, pods, nodesByName) {
				target = &withPeer
			}
			if target.node == nil || node.Name < target.node.Name || (node.Name == target.node.Name && pod.Name < target.pod.Name) {
				*target = controlPlaneDrainTarget{node: node, controller: owner, pod: *pod}
			}
		}
	}
	if withPeer.node != nil {
		withPeer.hasRelocationPeer = true
		return withPeer
	}
	return fallback
}

// hasControlPlaneRelocationPeer checks node selectors and required anti-affinity with sibling HyperShift replicas.
func hasControlPlaneRelocationPeer(pod *corev1.Pod, siblings []corev1.Pod, nodes map[string]*corev1.Node) bool {
	var terms []corev1.PodAffinityTerm
	if affinity := pod.Spec.Affinity; affinity != nil && affinity.PodAntiAffinity != nil {
		terms = affinity.PodAntiAffinity.RequiredDuringSchedulingIgnoredDuringExecution
	}
	occupiedDomains := make(map[[2]string]bool)
	for _, term := range terms {
		selector, err := metav1.LabelSelectorAsSelector(term.LabelSelector)
		if err != nil {
			return false
		}
		for _, sibling := range siblings {
			node := nodes[sibling.Spec.NodeName]
			if node == nil || node.Name == pod.Spec.NodeName || !selector.Matches(labels.Set(sibling.Labels)) {
				continue
			}
			if domain, exists := node.Labels[term.TopologyKey]; exists {
				occupiedDomains[[2]string{term.TopologyKey, domain}] = true
			}
		}
	}

	nodeSelector := labels.SelectorFromSet(pod.Spec.NodeSelector)
	for _, peer := range nodes {
		if peer.Name == pod.Spec.NodeName || !isSchedulableControlPlaneNode(peer) || !nodeSelector.Matches(labels.Set(peer.Labels)) {
			continue
		}
		blocked := false
		for _, term := range terms {
			if domain, exists := peer.Labels[term.TopologyKey]; exists && occupiedDomains[[2]string{term.TopologyKey, domain}] {
				blocked = true
				break
			}
		}
		if !blocked {
			return true
		}
	}
	return false
}

// listDrainControllerPods groups active pods by Deployment or StatefulSet and resolves ReplicaSet ownership.
// It returns the controller groups and all namespace pods, or an error if an API read fails.
func listDrainControllerPods(ctx context.Context, namespace string) (map[drainPodController][]corev1.Pod, []corev1.Pod, error) {
	pods := &corev1.PodList{}
	if err := mgmtClient.List(ctx, pods, client.InNamespace(namespace)); err != nil {
		return nil, nil, fmt.Errorf("list pods in management namespace %s: %w", namespace, err)
	}
	replicaSets := &appsv1.ReplicaSetList{}
	if err := mgmtClient.List(ctx, replicaSets, client.InNamespace(namespace)); err != nil {
		return nil, nil, fmt.Errorf("list ReplicaSets in management namespace %s: %w", namespace, err)
	}

	deploymentsByReplicaSet := make(map[types.UID]*metav1.OwnerReference)
	for i := range replicaSets.Items {
		rs := &replicaSets.Items[i]
		owner := metav1.GetControllerOf(rs)
		if owner != nil && owner.APIVersion == appsv1.SchemeGroupVersion.String() && owner.Kind == "Deployment" {
			deploymentsByReplicaSet[rs.UID] = owner
		}
	}

	groups := make(map[drainPodController][]corev1.Pod)
	for i := range pods.Items {
		pod := &pods.Items[i]
		if pod.Status.Phase == corev1.PodSucceeded || pod.Status.Phase == corev1.PodFailed {
			continue
		}
		owner := metav1.GetControllerOf(pod)
		if owner == nil || owner.APIVersion != appsv1.SchemeGroupVersion.String() {
			continue
		}
		if owner.Kind == "ReplicaSet" {
			owner = deploymentsByReplicaSet[owner.UID]
		}
		if owner == nil || (owner.Kind != "Deployment" && owner.Kind != "StatefulSet") {
			continue
		}
		key := drainPodController{namespace: namespace, kind: owner.Kind, name: owner.Name, uid: owner.UID}
		groups[key] = append(groups[key], *pod)
	}
	return groups, pods.Items, nil
}

// checkDrainNodesReady checks the current node inventory against the saved baseline.
// It returns an error if a baseline node is missing, unready, or being deleted.
func checkDrainNodesReady(cluster string, baseline, current []corev1.Node) error {
	live := make(map[string]*corev1.Node, len(current))
	for i := range current {
		node := &current[i]
		live[node.Name] = node
	}
	for _, original := range baseline {
		node := live[original.Name]
		if node == nil {
			return fmt.Errorf("%s node %s is missing", cluster, original.Name)
		}
		if node.DeletionTimestamp != nil || !utils.IsNodeReady(*node) {
			return fmt.Errorf("%s node %s is not Ready or is being deleted", cluster, node.Name)
		}
	}
	return nil
}

// preservedDPFPods finds DPF pods that would be left on the target by drain.
// It returns their sorted names so preflight can explain why the target is unsuitable.
func preservedDPFPods(pods []corev1.Pod, namespace string) []string {
	var names []string
	for i := range pods {
		pod := &pods[i]
		if pod.Namespace == namespace && preservedDrainPod(pod) {
			names = append(names, pod.Name)
		}
	}
	slices.Sort(names)
	return names
}

// verifyNoDPFPodsOnTarget checks all DPF pods assigned to the cordoned node.
// It returns an error with the pod names and count if any remain.
func verifyNoDPFPodsOnTarget(pods []corev1.Pod, namespace, nodeName string) error {
	var names []string
	for _, pod := range pods {
		if pod.Namespace == namespace && pod.Spec.NodeName == nodeName {
			names = append(names, pod.Name)
		}
	}
	if len(names) > 0 {
		slices.Sort(names)
		return fmt.Errorf("expected zero pods in DPF namespace %s on management node %s, found %d: %v", namespace, nodeName, len(names), names)
	}
	return nil
}

// verifyControlPlaneDrain checks the cordoned node, hosted API access, and HyperShift relocation when a peer is available.
// It returns the first unmet drain condition or API error.
func verifyControlPlaneDrain(ctx context.Context, target controlPlaneDrainTarget, original, daemonPods []corev1.Pod, evicted map[types.UID]bool) error {
	if err := utils.CheckDrainNodeState(ctx, mgmtClient, target.node, true); err != nil {
		return err
	}
	pods, err := utils.ListPodsOnNode(ctx, mgmtClient, target.node.Name)
	if err != nil {
		return err
	}
	if err := verifyNoDPFPodsOnTarget(pods, cfg.DPFNamespace, target.node.Name); err != nil {
		return err
	}
	if err := drainedNodePodsHealthy(target.node.Name, pods, daemonPods, evicted); err != nil {
		return err
	}
	if _, err := hostedClientset.CoreV1().Nodes().List(ctx, metav1.ListOptions{Limit: 1}); err != nil {
		return fmt.Errorf("read nodes from hosted API while management node %s is cordoned: %w", target.node.Name, err)
	}
	if !target.hasRelocationPeer {
		return nil
	}
	groups, _, err := listDrainControllerPods(ctx, target.controller.namespace)
	if err != nil {
		return err
	}
	current := groups[target.controller]
	added := podUIDsAbsentFromBaseline(podUIDsByNode(original), podUIDsByNode(current))
	for i := range current {
		pod := &current[i]
		if pod.Spec.NodeName != "" && pod.Spec.NodeName != target.node.Name && added[pod.Spec.NodeName][pod.UID] && podIsReady(pod) {
			return nil
		}
	}
	return fmt.Errorf("%s has no new Ready pod on another node after eviction from %s, current pods: %v",
		target.controller, target.node.Name, workloadPodNames(current))
}

// checkDrainControllerPodsReady checks each tracked pod for the given controller.
// It returns an error that identifies the first pod that is not fully Ready.
func checkDrainControllerPodsReady(owner drainPodController, pods []corev1.Pod) error {
	for i := range pods {
		pod := &pods[i]
		if problems := utils.PodReadinessProblems(pod); len(problems) > 0 {
			return fmt.Errorf("%s pod %s on management node %q is not Ready: %s",
				owner, pod.Name, pod.Spec.NodeName, strings.Join(problems, ", "))
		}
	}
	return nil
}

// verifyRecovery refreshes the workloads and compares them with the pre-drain baseline.
// It returns an error if readiness, pod counts, or eviction identities fail to recover.
func (baseline controlPlaneDrainPods) verifyRecovery(ctx context.Context, evicted map[types.UID]bool) error {
	for _, scope := range []struct {
		namespace string
		groups    map[drainPodController][]corev1.Pod
	}{
		{cfg.HostedControlPlaneNamespace, baseline.hosted},
		{cfg.DPFNamespace, baseline.dpf},
	} {
		if len(scope.groups) == 0 {
			continue
		}
		current, _, err := listDrainControllerPods(ctx, scope.namespace)
		if err != nil {
			return err
		}
		for owner, pods := range scope.groups {
			live := current[owner]
			if err := checkDrainControllerPodsReady(owner, live); err != nil {
				return err
			}
			if err := compareDrainWorkloads(scope.namespace, pods, live, evicted); err != nil {
				return fmt.Errorf("%s: %w", owner, err)
			}
		}
	}
	if len(baseline.workload) > 0 {
		workloads, err := readyDrainWorkloads(ctx, mgmtClient, cfg.WorkloadNamespace, true)
		if err != nil {
			return err
		}
		if err := compareDrainWorkloads(cfg.WorkloadNamespace, baseline.workload, workloads, evicted); err != nil {
			return err
		}
		logDrainPods("management workload namespace "+cfg.WorkloadNamespace+" after recovery", workloads)
	}
	return nil
}

// logDrainNodes sorts the names of the observed Ready nodes.
// It writes the names and count to the Ginkgo run log.
func logDrainNodes(cluster string, nodes []corev1.Node) {
	names := make([]string, 0, len(nodes))
	for _, node := range nodes {
		names = append(names, node.Name)
	}
	slices.Sort(names)
	GinkgoWriter.Printf("TC-RES-017 %s Ready nodes: count=%d nodes=%v\n", cluster, len(names), names)
}

// logDrainPods formats the observed pods by name, UID, and placement.
// It writes the sorted identities and count to the Ginkgo run log.
func logDrainPods(scope string, pods []corev1.Pod) {
	identities := make([]string, 0, len(pods))
	for _, pod := range pods {
		identities = append(identities, fmt.Sprintf("%s/%s uid=%s node=%s", pod.Namespace, pod.Name, pod.UID, pod.Spec.NodeName))
	}
	slices.Sort(identities)
	GinkgoWriter.Printf("TC-RES-017 %s: count=%d pods=%v\n", scope, len(identities), identities)
}
