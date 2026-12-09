package e2e

import (
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// TestSelectControlPlaneDrainTarget checks topology, pod ownership, and preserved DPF pod filtering.
// It fails if target selection includes an ineligible node or depends on list order.
func TestSelectControlPlaneDrainTarget(t *testing.T) {
	node := func(name, role string) corev1.Node {
		return corev1.Node{
			ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{"node-role.kubernetes.io/" + role: ""}},
			Status:     corev1.NodeStatus{Conditions: []corev1.NodeCondition{{Type: corev1.NodeReady, Status: corev1.ConditionTrue}}},
		}
	}
	nodes := []corev1.Node{
		node("cp-z", "master"),
		node("cp-b", "control-plane"),
		node("cp-a-blocked", "control-plane"),
		node("cp-0-cordoned", "control-plane"),
		node("000-worker", "worker"),
	}
	nodes[3].Spec.Unschedulable = true
	if got := countSchedulableControlPlaneNodes(nodes); got != 3 {
		t.Fatalf("expected three Ready, schedulable control-plane nodes, got %d", got)
	}

	owner := drainPodController{namespace: "configured-hcp", kind: "Deployment", name: "kube-controller-manager", uid: "controller"}
	dpfPod := readyWorkloadPod("preserved", "static", "cp-a-blocked")
	dpfPod.Annotations = map[string]string{corev1.MirrorPodAnnotationKey: "static"}
	pods := []corev1.Pod{
		*readyWorkloadPod("arbitrary-z", "hcp-z", "cp-z"),
		*readyWorkloadPod("arbitrary-b", "hcp-b", "cp-b"),
		*readyWorkloadPod("arbitrary-blocked", "hcp-blocked", "cp-a-blocked"),
		*readyWorkloadPod("arbitrary-cordoned", "hcp-cordoned", "cp-0-cordoned"),
		*readyWorkloadPod("arbitrary-worker", "hcp-worker", "000-worker"),
	}
	groups := map[drainPodController][]corev1.Pod{owner: pods}
	target := selectControlPlaneDrainTarget(nodes, groups, []corev1.Pod{*dpfPod})
	if target.node == nil || target.node.Name != "cp-b" || target.pod.UID != "hcp-b" {
		t.Fatalf("expected the eligible control-plane node cp-b, got %+v", target)
	}

	unrelated := owner
	unrelated.name = "unrelated"
	if target := selectControlPlaneDrainTarget(nodes, map[drainPodController][]corev1.Pod{unrelated: pods}, nil); target.node != nil {
		t.Fatalf("unrelated deployment selected management node %s", target.node.Name)
	}
}

// TestVerifyNoDPFPodsOnTarget checks the namespace and node scope of the empty-node assertion.
// It fails if unrelated pods are counted or a completed DPF pod on the target is missed.
func TestVerifyNoDPFPodsOnTarget(t *testing.T) {
	pod := readyWorkloadPod("a-pod", "still-present", "target")
	pod.Namespace = "configured-dpf"
	pod.Status.Phase = corev1.PodSucceeded
	offTarget := pod.DeepCopy()
	offTarget.Spec.NodeName = "other"
	otherNamespace := pod.DeepCopy()
	otherNamespace.Namespace = "unrelated"

	if err := verifyNoDPFPodsOnTarget([]corev1.Pod{*offTarget, *otherNamespace}, "configured-dpf", "target"); err != nil {
		t.Fatal(err)
	}
	err := verifyNoDPFPodsOnTarget([]corev1.Pod{*pod}, "configured-dpf", "target")
	if err == nil || !strings.Contains(err.Error(), "expected zero pods in DPF namespace configured-dpf on management node target, found 1: [a-pod]") {
		t.Fatalf("expected the completed DPF pod to be reported, got %v", err)
	}
}
