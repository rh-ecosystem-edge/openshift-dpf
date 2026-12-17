package e2e

import (
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	"github.com/openshift-dpf/test/utils"
)

func TestSelectWorkerDrainTarget(t *testing.T) {
	node := func(name string) corev1.Node {
		return corev1.Node{
			ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{
				"node-role.kubernetes.io/worker": "", utils.DPUEnabledLabel: "",
			}},
			Status: corev1.NodeStatus{Conditions: []corev1.NodeCondition{{Type: corev1.NodeReady, Status: corev1.ConditionTrue}}},
		}
	}
	controlPlane := node("a-control-plane")
	controlPlane.Labels["node-role.kubernetes.io/control-plane"] = ""
	legacyMaster := node("a-master")
	legacyMaster.Labels["node-role.kubernetes.io/master"] = ""
	cordoned := node("a-cordoned")
	cordoned.Spec.Unschedulable = true
	notReady := node("a-not-ready")
	notReady.Status.Conditions = nil
	nonDPU := node("a-non-dpu")
	delete(nonDPU.Labels, utils.DPUEnabledLabel)
	unsuitable := []corev1.Node{controlPlane, legacyMaster, cordoned, notReady, nonDPU}

	for _, test := range []struct {
		name      string
		eligible  []corev1.Node
		workloads []corev1.Pod
		want      string
	}{
		{name: "zero"},
		{name: "one", eligible: []corev1.Node{node("worker-b")}, want: "worker-b"},
		{name: "two", eligible: []corev1.Node{node("worker-c"), node("worker-b")}, want: "worker-b"},
		{name: "more than two", eligible: []corev1.Node{node("worker-d"), node("worker-c"), node("worker-b")}, want: "worker-b"},
		{
			name:      "workload only on later worker",
			eligible:  []corev1.Node{node("worker-b"), node("worker-c")},
			workloads: []corev1.Pod{*readyWorkloadPod("arbitrary-name", "workload", "worker-c")},
			want:      "worker-c",
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			target := selectWorkerDrainTarget(append(append([]corev1.Node(nil), unsuitable...), test.eligible...), test.workloads)
			if test.want == "" {
				if target != nil {
					t.Fatalf("selected ineligible node %s", target.Name)
				}
				return
			}
			if target == nil || target.Name != test.want {
				t.Fatalf("want target %s, got %v", test.want, target)
			}
		})
	}
}

// TestDrainWorkloadDiscoveryDiagnostics exercises workload discovery in the configured namespace.
// It fails if Ready pods are miscounted or missing and unready workloads lose their diagnostics.
func TestDrainWorkloadDiscoveryDiagnostics(t *testing.T) {
	ready := readyWorkloadPod("arbitrary-deployment-78d", "original", "worker-test")
	pending := ready.DeepCopy()
	pending.Status.Phase = corev1.PodPending
	otherNamespace := ready.DeepCopy()
	otherNamespace.Namespace = "unrelated"
	completed := ready.DeepCopy()
	completed.Name = "completed-job"
	completed.Status.Phase = corev1.PodSucceeded

	for _, test := range []struct {
		name    string
		objects []client.Object
		wantErr string
	}{
		{"unrelated namespace", []client.Object{otherNamespace}, "no active workload pods exist in management namespace custom-workload"},
		{"pending", []client.Object{pending}, "workload pod custom-workload/arbitrary-deployment-78d on management node \"worker-test\" is not Ready: phase=Pending"},
		{"one workload with arbitrary name", []client.Object{ready, completed}, ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			c := fake.NewClientBuilder().WithObjects(test.objects...).Build()
			pods, err := readyDrainWorkloads(t.Context(), c, "custom-workload", true)
			if test.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), test.wantErr) {
					t.Fatalf("want %q, got %v", test.wantErr, err)
				}
				return
			}
			if err != nil || len(pods) != 1 || pods[0].Name != ready.Name {
				t.Fatalf("expected only the running workload, got %v, err=%v", workloadPodNames(pods), err)
			}
		})
	}
}

func TestCompareDrainWorkloads(t *testing.T) {
	original := readyWorkloadPod("arbitrary-deployment-old", "original", "worker-test")
	replacement := readyWorkloadPod("replacement-with-new-name", "replacement", "other-worker")
	unaffected := readyWorkloadPod("untouched", "unaffected", "other-worker")
	baseline := []corev1.Pod{*original, *unaffected}
	evicted := drainWorkloadUIDs(baseline, "worker-test")

	for _, test := range []struct {
		name    string
		pods    []corev1.Pod
		wantErr string
	}{
		{"renamed and rescheduled", []corev1.Pod{*replacement, *unaffected}, ""},
		{"lost pod", []corev1.Pod{*unaffected}, "expected 2 Ready pods [arbitrary-deployment-old untouched], found 1 Ready pods [untouched]"},
		{"original UID remains", baseline, "arbitrary-deployment-old on management node worker-test still has pre-drain UID original"},
	} {
		t.Run(test.name, func(t *testing.T) {
			err := compareDrainWorkloads("custom-workload", baseline, test.pods, evicted)
			if test.wantErr == "" {
				if err != nil {
					t.Fatal(err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), test.wantErr) {
				t.Fatalf("want %q, got %v", test.wantErr, err)
			}
		})
	}
}

func readyWorkloadPod(name string, uid types.UID, node string) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "custom-workload", UID: uid},
		Spec:       corev1.PodSpec{NodeName: node},
		Status: corev1.PodStatus{
			Phase:             corev1.PodRunning,
			Conditions:        []corev1.PodCondition{{Type: corev1.PodReady, Status: corev1.ConditionTrue}},
			ContainerStatuses: []corev1.ContainerStatus{{Name: "application", Ready: true}},
		},
	}
}

// TestRestoreDrainNodeSchedulability exercises repeated uncordon requests and a replacement node.
// It fails if the original node stays cordoned or the replacement is uncordoned.
func TestRestoreDrainNodeSchedulability(t *testing.T) {
	for _, test := range []struct {
		name    string
		liveUID types.UID
		wantErr bool
	}{
		{"restore original", "original", false},
		{"preserve replacement", "replacement", true},
	} {
		t.Run(test.name, func(t *testing.T) {
			original := &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "worker-test", UID: "original"}}
			live := original.DeepCopy()
			live.UID = test.liveUID
			live.Spec.Unschedulable = true
			c := fake.NewClientBuilder().WithObjects(live).Build()

			for range 2 {
				err := utils.RestoreDrainNodeSchedulability(t.Context(), c, original)
				if (err != nil) != test.wantErr {
					t.Fatalf("restore: got %v, want error=%t", err, test.wantErr)
				}
			}
			if err := c.Get(t.Context(), client.ObjectKey{Name: live.Name}, live); err != nil {
				t.Fatal(err)
			}
			if live.Spec.Unschedulable != test.wantErr {
				t.Fatalf("unexpected unschedulable state %t", live.Spec.Unschedulable)
			}
		})
	}
}
