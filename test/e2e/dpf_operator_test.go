package e2e

import (
	"strings"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	operatorv1 "github.com/nvidia/doca-platform/api/operator/v1alpha1"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const argoCDTrackingIDAnnotation = "argocd.argoproj.io/tracking-id"

var _ = Describe("DPFOperatorConfig Validation", Label("dpf-operator"), func() {
	Context("Readiness", func() {
		It("DPFOperatorConfig is Ready", func() {
			Eventually(func(g Gomega) {
				config := &operatorv1.DPFOperatorConfig{}
				g.Expect(mgmtClient.Get(ctx, client.ObjectKey{
					Namespace: cfg.DPFNamespace,
					Name:      dpfOperatorConfigName,
				}, config)).To(Succeed())
				g.Expect(isReady(config.Status.Conditions)).To(BeTrue(),
					"DPFOperatorConfig must report Ready")
			}).WithTimeout(5 * time.Minute).WithPolling(time.Second).Should(Succeed())
		})
	})

	Context("DPU Services Running", func() {
		It("expected DPU services are deployed on the DPU cluster", Label("requires-nodes"), func() {
			if len(dpuWorkers) == 0 {
				Skip("No DPU worker nodes available")
			}
			expected := []string{
				operatorv1.MultusName.String(),
				operatorv1.FlannelName.String(),
				operatorv1.SRIOVDevicePluginName.String(),
				operatorv1.NVIPAMControllerName.String(),
				operatorv1.CNIInstallerName.String(),
				operatorv1.SFCControllerName.String(),
			}
			Eventually(func(g Gomega) {
				deployed := argocdTrackedObjects(g, hostedClient, cfg.DPFNamespace)
				for _, name := range expected {
					g.Expect(deployed).To(HaveKey(ContainSubstring(name)),
						"DPUService %s must be deployed in the DPU cluster", name)
				}
			}).WithTimeout(10 * time.Minute).WithPolling(time.Second).Should(Succeed())
		})
	})

	Context("System Pods", func() {
		It("expected DPF system pods are running on the management cluster", func() {
			expectedPods := []string{
				"dpf-provisioning-controller",
				"dpf-operator",
				"dpuservice-controller",
			}
			Eventually(func(g Gomega) {
				pods := &corev1.PodList{}
				g.Expect(mgmtClient.List(ctx, pods, client.InNamespace(cfg.DPFNamespace))).To(Succeed())
				for _, substr := range expectedPods {
					g.Expect(hasRunningPod(pods.Items, substr)).To(BeTrue(),
						"expected a running pod matching %q", substr)
				}
			}).WithTimeout(20 * time.Minute).WithPolling(time.Second).Should(Succeed())
		})
	})
})

// argocdTrackedObjects returns the ArgoCD tracking IDs of the Deployments and
// DaemonSets ArgoCD applied to the DPU cluster.
func argocdTrackedObjects(g Gomega, c client.Client, namespace string) map[string]bool {
	deployed := map[string]bool{}

	deployments := &appsv1.DeploymentList{}
	g.Expect(c.List(ctx, deployments)).To(Succeed())
	for i := range deployments.Items {
		if id := deployments.Items[i].Annotations[argoCDTrackingIDAnnotation]; id != "" {
			deployed[id] = true
		}
	}

	daemonsets := &appsv1.DaemonSetList{}
	g.Expect(c.List(ctx, daemonsets, client.InNamespace(namespace))).To(Succeed())
	for i := range daemonsets.Items {
		if id := daemonsets.Items[i].Annotations[argoCDTrackingIDAnnotation]; id != "" {
			deployed[id] = true
		}
	}

	return deployed
}

// hasRunningPod reports whether a Ready, non-terminating pod matches the name
// substring.
func hasRunningPod(pods []corev1.Pod, substr string) bool {
	for i := range pods {
		pod := &pods[i]
		if !strings.Contains(pod.Name, substr) || pod.DeletionTimestamp != nil {
			continue
		}
		if pod.Status.Phase != corev1.PodRunning {
			continue
		}
		for _, condition := range pod.Status.Conditions {
			if condition.Type == corev1.PodReady && condition.Status == corev1.ConditionTrue {
				return true
			}
		}
	}
	return false
}
