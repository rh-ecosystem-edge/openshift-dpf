package e2e

import (
	"context"
	"fmt"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	provisioningv1 "github.com/nvidia/doca-platform/api/provisioning/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const ztAssistedFlowHardwareHoldAnnotation = "provisioning.dpu.nvidia.com/wait-for-external-nodeeffect"

var _ = Describe("ZT assisted flow hardware", Label("host-mapping-hardware"), Ordered, func() {
	var (
		testCfg        ztAssistedFlowHardwareConfig
		tenantClient   client.Client
		releasedByTest bool
		tenantNodeName string
		setupComplete  bool
		specFailed     bool
	)

	BeforeAll(func() {
		Expect(LoadConfig()).To(Succeed())
		var err error
		testCfg, err = loadZTAssistedFlowHardwareConfig()
		Expect(err).NotTo(HaveOccurred())
		if !testCfg.enabled {
			Skip("ZT assisted flow hardware is disabled; set ZT_ASSISTED_FLOW_HARDWARE_ENABLED=true to run it")
		}
		Expect(validateZTAssistedFlowHardwareConfig(testCfg)).To(Succeed())

		tenantClient, err = ztAssistedFlowHardwareTenantClient(ctx, mgmtClient, testCfg)
		Expect(err).NotTo(HaveOccurred())
		Expect(ztAssistedFlowHardwarePreflight(ctx, mgmtClient, testCfg)).To(Succeed())
		setupComplete = true

		GinkgoWriter.Printf("ZT assisted flow hardware target: DPF namespace %s, BareMetalHost %s/%s, DPUNode %s, DPUDevice %s, tenant cluster %s/%s\n",
			ztAssistedFlowHardwareDPFNamespace(), testCfg.bmhNamespace, testCfg.bmhName,
			testCfg.dpuNode, testCfg.dpuDevice, testCfg.tenantNamespace, testCfg.tenantCluster)
	})

	AfterEach(func() {
		if CurrentSpecReport().Failed() {
			specFailed = true
		}
	})

	AfterAll(func() {
		if !testCfg.enabled {
			return
		}
		if !setupComplete || specFailed {
			ztAssistedFlowHardwareDiagnostics(ctx, mgmtClient, testCfg)
		}
		if !releasedByTest {
			return
		}
		GinkgoWriter.Printf("Manual cleanup required: BareMetalHost %s/%s was released to Assisted; leaving the InfraEnv label unchanged\n",
			testCfg.bmhNamespace, testCfg.bmhName)
	})

	It("makes the real DPU Ready", func() {
		dpfNamespace := ztAssistedFlowHardwareDPFNamespace()

		var deletedDPUUID types.UID
		if testCfg.allowReprovision {
			existing, err := ztAssistedFlowHardwareFindDPU(ctx, mgmtClient, testCfg)
			Expect(err).NotTo(HaveOccurred())
			if existing == nil {
				GinkgoWriter.Printf("No existing DPU for DPUDevice %s; waiting for DPF to create one\n", testCfg.dpuDevice)
			} else {
				deletedDPUUID = existing.UID
				By(fmt.Sprintf("Deleting DPU %s/%s with UID %s to force reprovisioning", existing.Namespace, existing.Name, deletedDPUUID))
				err := mgmtClient.Delete(ctx, existing, &client.DeleteOptions{
					Preconditions: &metav1.Preconditions{UID: &deletedDPUUID},
				})
				Expect(err == nil || apierrors.IsNotFound(err)).To(BeTrue(),
					"failed to delete DPU %s/%s: %v", existing.Namespace, existing.Name, err)
			}
		}

		releaseHold := func(g Gomega) {
			maintenance := &provisioningv1.DPUNodeMaintenance{}
			key := client.ObjectKey{Namespace: dpfNamespace, Name: testCfg.dpuNode + "-hold"}
			err := mgmtClient.Get(ctx, key, maintenance)
			if apierrors.IsNotFound(err) {
				return
			}
			g.Expect(err).NotTo(HaveOccurred())
			if maintenance.GetAnnotations()[ztAssistedFlowHardwareHoldAnnotation] != "true" {
				return
			}
			patch := client.MergeFrom(maintenance.DeepCopy())
			maintenance.Annotations[ztAssistedFlowHardwareHoldAnnotation] = "false"
			g.Expect(mgmtClient.Patch(ctx, maintenance, patch)).To(Succeed())
			GinkgoWriter.Printf("Released DPUNodeMaintenance hold %s/%s\n", key.Namespace, key.Name)
		}

		By("Waiting for the DPU and DPUNode to be Ready")
		Eventually(func(g Gomega) {
			if testCfg.allowReprovision {
				releaseHold(g)
			}

			dpu, err := ztAssistedFlowHardwareDPU(ctx, mgmtClient, testCfg)
			g.Expect(err).NotTo(HaveOccurred())
			if testCfg.allowReprovision {
				g.Expect(dpu.UID).NotTo(Equal(deletedDPUUID), "waiting for the replacement DPU UID")
			}
			g.Expect(dpu.Status.Phase).To(Equal(provisioningv1.DPUReady))

			dpuNode := &provisioningv1.DPUNode{}
			g.Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: dpfNamespace, Name: testCfg.dpuNode}, dpuNode)).To(Succeed())
			ready := meta.FindStatusCondition(dpuNode.Status.Conditions, string(provisioningv1.DPUNodeConditionReady))
			g.Expect(ready).NotTo(BeNil(), "DPUNode %s has no Ready condition", testCfg.dpuNode)
			g.Expect(ready.Status).To(Equal(metav1.ConditionTrue), "DPUNode %s is not Ready", testCfg.dpuNode)
		}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())

		By("Waiting for the DPU cluster Node to be Ready")
		Eventually(func(g Gomega) {
			nodes := &corev1.NodeList{}
			g.Expect(hostedClient.List(ctx, nodes,
				client.MatchingLabels{provisioningv1.DPUNodeNameLabel: testCfg.dpuNode},
			)).To(Succeed())
			g.Expect(nodes.Items).To(HaveLen(1),
				"expected one DPU cluster Node for DPUNode %s", testCfg.dpuNode)
			ready := ztAssistedFlowHardwareNodeCondition(&nodes.Items[0], corev1.NodeReady)
			g.Expect(ready).NotTo(BeNil(), "DPU cluster Node %s has no Ready condition", nodes.Items[0].Name)
			g.Expect(ready.Status).To(Equal(corev1.ConditionTrue),
				"DPU cluster Node %s is not Ready", nodes.Items[0].Name)
		}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())
	})

	It("maps the real BMH before tenant release", func() {
		agents, err := ztAssistedFlowHardwareAgentList(ctx, mgmtClient, testCfg)
		Expect(err).NotTo(HaveOccurred())

		if len(agents) > 0 {
			By("Waiting for the existing Agent to be mapped")
			Eventually(func(g Gomega) {
				mapping, err := ztAssistedFlowHardwareMapping(ctx, mgmtClient, testCfg)
				g.Expect(err).NotTo(HaveOccurred())
				status, reason, found := ztAssistedFlowHardwareCondition(mapping, "Mapped")
				g.Expect(found).To(BeTrue(), "DPUHostMapping has no Mapped condition")
				g.Expect(status).To(Equal(string(metav1.ConditionTrue)))
				g.Expect(reason).To(Equal("Synced"))
			}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())
			return
		}

		By("Waiting for DPUHostMapping to reference the BMH with AgentMissing")
		Eventually(func(g Gomega) {
			mapping, err := ztAssistedFlowHardwareMapping(ctx, mgmtClient, testCfg)
			g.Expect(err).NotTo(HaveOccurred())
			bmhNamespace, _, _ := unstructured.NestedString(mapping.Object, "status", "bareMetalHostRef", "namespace")
			g.Expect(bmhNamespace).To(Equal(testCfg.bmhNamespace))
			bmhName, _, _ := unstructured.NestedString(mapping.Object, "status", "bareMetalHostRef", "name")
			g.Expect(bmhName).To(Equal(testCfg.bmhName))
			status, reason, found := ztAssistedFlowHardwareCondition(mapping, "Mapped")
			g.Expect(found).To(BeTrue(), "DPUHostMapping has no Mapped condition")
			g.Expect(status).To(Equal(string(metav1.ConditionFalse)))
			g.Expect(reason).To(Equal("AgentMissing"))
		}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())
	})

	It("releases the real host and reaches a Ready tenant Node", func() {
		bmh, err := ztAssistedFlowHardwareBMH(ctx, mgmtClient, testCfg)
		Expect(err).NotTo(HaveOccurred())
		if current, found := bmh.GetLabels()[ztAssistedFlowHardwareInfraEnvLabel]; found {
			Expect(current).To(Equal(testCfg.infraEnv),
				"BareMetalHost %s/%s has an unexpected InfraEnv label", bmh.GetNamespace(), bmh.GetName())
			GinkgoWriter.Printf("BareMetalHost %s/%s already has InfraEnv label %s=%s\n",
				bmh.GetNamespace(), bmh.GetName(), ztAssistedFlowHardwareInfraEnvLabel, current)
		} else {
			By("Releasing the host to Assisted with the InfraEnv label")
			labels := bmh.GetLabels()
			if labels == nil {
				labels = make(map[string]string)
			}
			labels[ztAssistedFlowHardwareInfraEnvLabel] = testCfg.infraEnv
			patch := client.MergeFrom(bmh.DeepCopy())
			bmh.SetLabels(labels)
			Expect(mgmtClient.Patch(ctx, bmh, patch)).To(Succeed())
			releasedByTest = true
		}

		var agent *unstructured.Unstructured
		By("Waiting for the Assisted Agent and its tenant binding")
		Eventually(func(g Gomega) {
			current, err := ztAssistedFlowHardwareAgent(ctx, mgmtClient, testCfg)
			g.Expect(err).NotTo(HaveOccurred())
			clusterName, _, _ := unstructured.NestedString(current.Object, "spec", "clusterDeploymentName", "name")
			g.Expect(clusterName).To(Equal(testCfg.tenantCluster))
			clusterNamespace, _, _ := unstructured.NestedString(current.Object, "spec", "clusterDeploymentName", "namespace")
			g.Expect(clusterNamespace).To(Equal(testCfg.tenantNamespace))
			agent = current
		}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())

		By("Waiting for the tenant Machine and its Node reference")
		Eventually(func(g Gomega) {
			machine, err := ztAssistedFlowHardwareMachine(ctx, mgmtClient, testCfg, agent)
			g.Expect(err).NotTo(HaveOccurred())
			nodeName, _, _ := unstructured.NestedString(machine.Object, "status", "nodeRef", "name")
			g.Expect(nodeName).NotTo(BeEmpty(),
				"Machine %s/%s has no status.nodeRef.name", machine.GetNamespace(), machine.GetName())
			tenantNodeName = nodeName
		}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())

		By("Waiting for the tenant Node to be Ready")
		Eventually(func(g Gomega) {
			node := &corev1.Node{}
			g.Expect(tenantClient.Get(ctx, client.ObjectKey{Name: tenantNodeName}, node)).To(Succeed())
			ready := ztAssistedFlowHardwareNodeCondition(node, corev1.NodeReady)
			g.Expect(ready).NotTo(BeNil(), "tenant Node %s has no Ready condition", tenantNodeName)
			g.Expect(ready.Status).To(Equal(corev1.ConditionTrue),
				"tenant Node %s is not Ready", tenantNodeName)
		}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())
	})

	It("reports the real mapping and DPU as healthy", func() {
		By("Waiting for the DPUHostMapping to report Synced")
		Eventually(func(g Gomega) {
			mapping, err := ztAssistedFlowHardwareMapping(ctx, mgmtClient, testCfg)
			g.Expect(err).NotTo(HaveOccurred())

			status, reason, found := ztAssistedFlowHardwareCondition(mapping, "Mapped")
			g.Expect(found).To(BeTrue(), "DPUHostMapping has no Mapped condition")
			g.Expect(status).To(Equal(string(metav1.ConditionTrue)))
			g.Expect(reason).To(Equal("Synced"))

			bmhNamespace, _, _ := unstructured.NestedString(mapping.Object, "status", "bareMetalHostRef", "namespace")
			g.Expect(bmhNamespace).To(Equal(testCfg.bmhNamespace))
			bmhName, _, _ := unstructured.NestedString(mapping.Object, "status", "bareMetalHostRef", "name")
			g.Expect(bmhName).To(Equal(testCfg.bmhName))
			cluster, _, _ := unstructured.NestedString(mapping.Object, "status", "cluster")
			g.Expect(cluster).To(Equal(testCfg.tenantCluster))
			nodeName, _, _ := unstructured.NestedString(mapping.Object, "status", "tenantNodeName")
			g.Expect(nodeName).To(Equal(tenantNodeName))
			dpuName, _, _ := unstructured.NestedString(mapping.Object, "status", "dpuName")
			g.Expect(dpuName).NotTo(BeEmpty())
			dpuPhase, _, _ := unstructured.NestedString(mapping.Object, "status", "dpuPhase")
			g.Expect(dpuPhase).To(Equal(string(provisioningv1.DPUReady)))

			for _, conditionType := range []string{"RebootRequired", "ProvisioningOnHold", "ReprovisionPending"} {
				conditionStatus, _, conditionFound := ztAssistedFlowHardwareCondition(mapping, conditionType)
				g.Expect(conditionFound).To(BeTrue(), "%s condition is missing", conditionType)
				g.Expect(conditionStatus).To(Equal(string(metav1.ConditionFalse)),
					"%s should be False", conditionType)
			}

			dpu, err := ztAssistedFlowHardwareDPU(ctx, mgmtClient, testCfg)
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(dpu.Name).To(Equal(dpuName))
			g.Expect(dpu.Status.Phase).To(Equal(provisioningv1.DPUReady))
		}).WithTimeout(testCfg.timeout).WithPolling(testCfg.interval).Should(Succeed())
	})
})

// ztAssistedFlowHardwareFindDPU returns the DPU for the configured DPUDevice,
// or nil when DPF has not created it yet. Multiple matches are an error so a
// reprovision never deletes an ambiguous target.
func ztAssistedFlowHardwareFindDPU(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) (*provisioningv1.DPU, error) {
	dpuList := &provisioningv1.DPUList{}
	if err := c.List(ctx, dpuList,
		client.InNamespace(ztAssistedFlowHardwareDPFNamespace()),
		client.MatchingLabels{ztAssistedFlowHardwareDPUDeviceNameLabel: cfg.dpuDevice},
	); err != nil {
		return nil, fmt.Errorf("list DPUs for DPUDevice %s: %w", cfg.dpuDevice, err)
	}
	switch len(dpuList.Items) {
	case 0:
		return nil, nil
	case 1:
		return &dpuList.Items[0], nil
	default:
		return nil, fmt.Errorf("expected at most one DPU for DPUDevice %s, found %d", cfg.dpuDevice, len(dpuList.Items))
	}
}

func ztAssistedFlowHardwareNodeCondition(node *corev1.Node, conditionType corev1.NodeConditionType) *corev1.NodeCondition {
	for i := range node.Status.Conditions {
		if node.Status.Conditions[i].Type == conditionType {
			return &node.Status.Conditions[i]
		}
	}
	return nil
}
