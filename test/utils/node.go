package utils

import (
	"context"
	"fmt"
	"io"
	"time"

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

// SetNodeUnschedulable changes schedulability using an optimistic lock on the caller's Node snapshot.
// It returns an error when the patch fails or the snapshot is stale.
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

// CheckDrainNodeState verifies that the original node is Ready and has the requested schedulability.
// It returns an error for an API failure, a changed UID, or an unexpected node state.
func CheckDrainNodeState(ctx context.Context, c client.Client, original *corev1.Node, unschedulable bool) error {
	node, err := GetNodeWithUID(ctx, c, original)
	if err != nil {
		return err
	}
	if !IsNodeReady(*node) || node.Spec.Unschedulable != unschedulable {
		return fmt.Errorf("node %s has Ready=%t unschedulable=%t, want Ready=true unschedulable=%t",
			node.Name, IsNodeReady(*node), node.Spec.Unschedulable, unschedulable)
	}
	return nil
}

// DrainCordonedNode uses graceful eviction to drain a cordoned node while retaining DaemonSet pods.
// It returns an error if the drain cannot complete within the given timeout.
func DrainCordonedNode(ctx context.Context, c kubernetes.Interface, nodeName string, timeout time.Duration, output io.Writer) error {
	drainCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	return DrainNode(drainCtx, nodeName, drain.Helper{
		Client:               c,
		IgnoreAllDaemonSets:  true,
		Force:                true,
		DeleteEmptyDirData:   true,
		GracePeriodSeconds:   -1,
		Timeout:              timeout,
		EvictErrorRetryDelay: 5 * time.Second,
		Out:                  output,
		ErrOut:               output,
	})
}

// GetNodeWithUID refreshes the saved Node snapshot by name.
// It returns the current Node or an error if it cannot be read or its UID has changed.
func GetNodeWithUID(ctx context.Context, c client.Client, original *corev1.Node) (*corev1.Node, error) {
	node := &corev1.Node{}
	if err := c.Get(ctx, client.ObjectKey{Name: original.Name}, node); err != nil {
		return nil, fmt.Errorf("read node %s: %w", original.Name, err)
	}
	if node.UID != original.UID {
		return nil, fmt.Errorf("node %s changed identity from UID %s to %s", node.Name, original.UID, node.UID)
	}
	return node, nil
}

// RestoreDrainNodeSchedulability uncordons the original node and verifies the result.
// It returns nil if that node is schedulable, or an error if restoration fails or the UID changes.
func RestoreDrainNodeSchedulability(ctx context.Context, c client.Client, original *corev1.Node) error {
	node, err := GetNodeWithUID(ctx, c, original)
	if err != nil {
		return err
	}
	if !node.Spec.Unschedulable {
		return nil
	}
	if err := SetNodeUnschedulable(ctx, c, node, false); err != nil {
		return err
	}
	node, err = GetNodeWithUID(ctx, c, original)
	if err != nil {
		return err
	}
	if node.Spec.Unschedulable {
		return fmt.Errorf("node %s is still unschedulable after uncordon", node.Name)
	}
	return nil
}

// DrainNode evicts eligible pods from a cordoned node using the caller's drain policy.
// It returns an error if eviction is unavailable or the drain fails.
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
// It returns an error if discovery fails or the server lacks the required API.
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
