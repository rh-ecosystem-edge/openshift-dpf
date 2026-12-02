package utils

import (
	"context"
	"fmt"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/kubectl/pkg/drain"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const DPUEnabledLabel = "feature.node.kubernetes.io/dpu-enabled"

func GetReadyNodes(ctx context.Context, c client.Client, matchLabels map[string]string) ([]corev1.Node, error) {
	nodeList := &corev1.NodeList{}
	opts := []client.ListOption{}
	if len(matchLabels) > 0 {
		opts = append(opts, client.MatchingLabels(matchLabels))
	}
	if err := c.List(ctx, nodeList, opts...); err != nil {
		return nil, fmt.Errorf("listing nodes: %w", err)
	}

	var ready []corev1.Node
	for _, node := range nodeList.Items {
		if IsNodeReady(node) {
			ready = append(ready, node)
		}
	}
	return ready, nil
}

func GetWorkerNodes(ctx context.Context, c client.Client) ([]corev1.Node, error) {
	nodeList := &corev1.NodeList{}
	if err := c.List(ctx, nodeList); err != nil {
		return nil, fmt.Errorf("listing worker nodes: %w", err)
	}

	var workers []corev1.Node
	for _, node := range nodeList.Items {
		if _, isCP := node.Labels["node-role.kubernetes.io/control-plane"]; isCP {
			continue
		}
		if _, isWorker := node.Labels["node-role.kubernetes.io/worker"]; !isWorker {
			continue
		}
		workers = append(workers, node)
	}
	return workers, nil
}

func GetReadyWorkerNodes(ctx context.Context, c client.Client) ([]corev1.Node, error) {
	workers, err := GetWorkerNodes(ctx, c)
	if err != nil {
		return nil, err
	}

	var readyWorkers []corev1.Node
	for _, node := range workers {
		if IsNodeReady(node) {
			readyWorkers = append(readyWorkers, node)
		}
	}
	return readyWorkers, nil
}

func GetDPUEnabledNodes(ctx context.Context, c client.Client) ([]corev1.Node, error) {
	return GetReadyNodes(ctx, c, map[string]string{DPUEnabledLabel: ""})
}

// IsNodeReady reports whether the node has a Ready=True condition.
func IsNodeReady(node corev1.Node) bool {
	for _, cond := range node.Status.Conditions {
		if cond.Type == corev1.NodeReady && cond.Status == corev1.ConditionTrue {
			return true
		}
	}
	return false
}

func GetReadyNodeCount(ctx context.Context, c client.Client, matchLabels map[string]string) (int, error) {
	nodes, err := GetReadyNodes(ctx, c, matchLabels)
	if err != nil {
		return 0, fmt.Errorf("counting ready nodes: %w", err)
	}
	return len(nodes), nil
}

// SetNodeUnschedulable changes schedulability using the caller's Node snapshot
// as an optimistic lock, so a stale snapshot cannot change a replacement Node.
func SetNodeUnschedulable(ctx context.Context, c client.Client, node *corev1.Node, unschedulable bool) error {
	if node.Spec.Unschedulable == unschedulable {
		return nil
	}
	updated := node.DeepCopy()
	updated.Spec.Unschedulable = unschedulable
	patch := client.MergeFromWithOptions(node, client.MergeFromWithOptimisticLock{})
	if err := c.Patch(ctx, updated, patch); err != nil {
		return fmt.Errorf("set unschedulable=%t for node %s: %w", unschedulable, node.Name, err)
	}
	return nil
}

// DrainNode evicts eligible pods from a cordoned node using the caller's drain policy.
func DrainNode(ctx context.Context, nodeName string, helper drain.Helper) error {
	helper.Ctx = ctx
	if helper.DisableEviction {
		return fmt.Errorf("cannot drain node %s with pod eviction disabled", nodeName)
	}
	if err := RequirePodEviction(helper.Client); err != nil {
		return fmt.Errorf("drain node %s: %w", nodeName, err)
	}
	if err := drain.RunNodeDrain(&helper, nodeName); err != nil {
		return fmt.Errorf("drain node %s within %s: %w", nodeName, helper.Timeout, err)
	}
	// Controllers can bind replacement infrastructure pods back to the cordoned node.
	// RunNodeDrain waits for the UIDs it originally selected to disappear.
	return nil
}

// RequirePodEviction verifies that the server advertises policy/v1 pod eviction.
func RequirePodEviction(c kubernetes.Interface) error {
	version, err := drain.CheckEvictionSupport(c)
	if err != nil {
		return fmt.Errorf("discover pod eviction API: %w", err)
	}
	if version != policyv1.SchemeGroupVersion {
		return fmt.Errorf("management API does not advertise policy/v1 pod eviction: discovered %q", version.String())
	}
	return nil
}
