package utils

import (
	"context"
	"fmt"
	"io"
	"syscall"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	utilerrors "k8s.io/apimachinery/pkg/util/errors"
	discoveryfake "k8s.io/client-go/discovery/fake"
	"k8s.io/client-go/kubernetes/fake"
	ktesting "k8s.io/client-go/testing"
	"k8s.io/kubectl/pkg/drain"
)

func TestDrainNodeRetriesOnlyOriginalPods(t *testing.T) {
	pod := func(name string) *corev1.Pod {
		return &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "test", UID: types.UID(name)},
			Spec:       corev1.PodSpec{NodeName: "target"},
		}
	}
	pending, replaced := pod("pending"), pod("replaced")
	replacement := replaced.DeepCopy()
	replacement.UID = "replacement"

	c := fake.NewClientset(pending, replaced)
	c.Discovery().(*discoveryfake.FakeDiscovery).Resources = []*metav1.APIResourceList{{
		GroupVersion: "v1",
		APIResources: []metav1.APIResource{{Name: "pods/eviction", Kind: "Eviction", Group: "policy", Version: "v1"}},
	}}
	attempts := make(map[string]int)
	c.PrependReactor("create", "pods", func(action ktesting.Action) (bool, runtime.Object, error) {
		if action.GetSubresource() != "eviction" {
			return false, nil, nil
		}
		eviction := action.(ktesting.CreateAction).GetObject().(*policyv1.Eviction)
		attempts[eviction.Name]++
		if eviction.Name == pending.Name && attempts[eviction.Name] == 1 {
			return true, nil, syscall.ECONNRESET
		}
		pods := corev1.SchemeGroupVersion.WithResource("pods")
		if err := c.Tracker().Delete(pods, eviction.Namespace, eviction.Name); err != nil {
			return true, nil, err
		}
		if eviction.Name == replaced.Name {
			if err := c.Tracker().Create(pods, replacement, replacement.Namespace); err != nil {
				return true, nil, err
			}
			return true, nil, syscall.ECONNRESET
		}
		return true, nil, nil
	})

	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	if err := DrainNode(ctx, "target", drain.Helper{
		Client: c, Force: true, Timeout: 2 * time.Second, EvictErrorRetryDelay: time.Millisecond,
		Out: io.Discard, ErrOut: io.Discard,
	}); err != nil {
		t.Fatal(err)
	}
	if attempts[pending.Name] != 2 || attempts[replaced.Name] != 1 {
		t.Fatalf("expected a retry only for the original pod still present, got %v", attempts)
	}
}

func TestDrainConnectionResetDoesNotHidePermanentErrors(t *testing.T) {
	reset := fmt.Errorf("error when waiting for pod to terminate: read tcp: %v", syscall.ECONNRESET)
	if !isDrainConnectionReset(utilerrors.NewAggregate([]error{reset, syscall.ECONNRESET})) {
		t.Fatal("expected both kubectl's formatted reset and the original reset to be retryable")
	}
	forbidden := fmt.Errorf("error when evicting pod: eviction is forbidden")
	if isDrainConnectionReset(utilerrors.NewAggregate([]error{reset, forbidden})) {
		t.Fatal("an eviction error other than a connection reset must fail the drain")
	}
}
