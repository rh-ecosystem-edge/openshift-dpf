package e2e

import (
	"context"
	"maps"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	dpuservicev1 "github.com/nvidia/doca-platform/api/dpuservice/v1alpha1"
	operatorv1 "github.com/nvidia/doca-platform/api/operator/v1alpha1"
	cleanup "github.com/nvidia/doca-platform/test/e2e/cleanup"
	dpftestutils "github.com/nvidia/doca-platform/test/utils"
	nvipamv1 "github.com/nvidia/doca-platform/third_party/api/nvipam/api/v1alpha1"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/utils/ptr"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const (
	dpuServiceName          = "dpu-01"
	hostDPUServiceName      = "host-dpu-service"
	dpuServiceNamespace     = "dpu-test-ns"
	dpuServiceInterfaceName = "net1-service"
)

// These specs mirror the doca-platform suite scenarios that used to be called
// through the upstream test/e2e package. They are kept local so the module can
// import only the DPF API packages.

var _ = Describe("DPUService Operations", Label("upstream", "dpuservice"), func() {
	Context("DPUService IPAM", func() {
		It("rejects invalid DPUServiceIPAM via webhook", func() {
			ipam := &dpuservicev1.DPUServiceIPAM{
				ObjectMeta: metav1.ObjectMeta{
					Name:      "some-name",
					Namespace: cfg.DPFNamespace,
				},
			}
			ipam.SetLabels(cleanup.CleanupLabels.It)
			err := mgmtClient.Create(ctx, ipam)
			Expect(err).To(HaveOccurred())
			Expect(apierrors.IsBadRequest(err) || apierrors.IsInvalid(err)).To(BeTrue(),
				"expected an admission rejection, got: %v", err)
			Expect(err.Error()).To(Or(
				ContainSubstring("exactly one of ipv4Network, ipv4Subnet, network, or subnet must be specified"),
				ContainSubstring("either ipv4Subnet or ipv4Network must be specified"),
			))
		})

		It("creates DPUServiceIPAM with subnet split per node and verifies NVIPAM IPPool", Label("requires-nodes"), func() {
			if len(dpuHostWorkers) == 0 {
				Skip("No DPU nodes available")
			}
			template := findDPUServiceIPAMTemplate(ctx, false)
			dpuServiceIPAM := dpftestutils.GenerateDPUObj("switched-application", cfg.DPFNamespace, template)
			Expect(mgmtClient.Create(ctx, dpuServiceIPAM)).To(Succeed())

			Eventually(func(g Gomega) {
				ipPools := &nvipamv1.IPPoolList{}
				g.Expect(hostedClient.List(ctx, ipPools, client.MatchingLabels{
					"dpu.nvidia.com/dpuserviceipam-name":      dpuServiceIPAM.GetName(),
					"dpu.nvidia.com/dpuserviceipam-namespace": dpuServiceIPAM.GetNamespace(),
				})).To(Succeed())
				g.Expect(ipPools.Items).To(HaveLen(1))
			}).WithTimeout(3 * time.Minute).Should(Succeed())
		})

		It("creates DPUServiceIPAM with CIDR split and verifies NVIPAM CIDRPool", Label("requires-nodes"), func() {
			if len(dpuHostWorkers) == 0 {
				Skip("No DPU nodes available")
			}
			template := findDPUServiceIPAMTemplate(ctx, true)
			dpuServiceIPAM := dpftestutils.GenerateDPUObj("routed-application", cfg.DPFNamespace, template)
			Expect(mgmtClient.Create(ctx, dpuServiceIPAM)).To(Succeed())

			Eventually(func(g Gomega) {
				cidrPools := &nvipamv1.CIDRPoolList{}
				g.Expect(hostedClient.List(ctx, cidrPools, client.MatchingLabels{
					"dpu.nvidia.com/dpuserviceipam-name":      dpuServiceIPAM.GetName(),
					"dpu.nvidia.com/dpuserviceipam-namespace": dpuServiceIPAM.GetNamespace(),
				})).To(Succeed())
				g.Expect(cidrPools.Items).To(HaveLen(1))
			}).WithTimeout(3 * time.Minute).Should(Succeed())
		})
	})

	Context("DPUServiceChain", func() {
		It("creates DPUServiceInterface and verifies mirroring to DPU clusters", Label("requires-nodes"), func() {
			if len(dpuHostWorkers) == 0 {
				Skip("No DPU nodes available")
			}
			namespace := "test-service-interface"
			createTestNamespace(ctx, namespace)

			dpuServiceInterface := dpftestutils.GenerateDPUObj("pf0-vf2", namespace, findDPUServiceInterfaceTemplate(ctx))
			Expect(mgmtClient.Create(ctx, dpuServiceInterface)).To(Succeed())

			Eventually(func(g Gomega) {
				set := &dpuservicev1.ServiceInterfaceSet{ObjectMeta: metav1.ObjectMeta{Name: "pf0-vf2", Namespace: namespace}}
				g.Expect(hostedClient.Get(ctx, client.ObjectKeyFromObject(set), set)).To(Succeed())
			}).WithTimeout(5 * time.Minute).Should(Succeed())
		})

		It("creates DPUServiceChain and verifies mirroring to DPU clusters", Label("requires-nodes"), func() {
			if len(dpuHostWorkers) == 0 {
				Skip("No DPU nodes available")
			}
			namespace := "test-2"
			createTestNamespace(ctx, namespace)

			dpuServiceChain := dpftestutils.GenerateDPUObj("svc-chain-test", namespace, findDPUServiceChainTemplate(ctx))
			Expect(mgmtClient.Create(ctx, dpuServiceChain)).To(Succeed())

			Eventually(func(g Gomega) {
				set := &dpuservicev1.ServiceChainSet{ObjectMeta: metav1.ObjectMeta{Name: "svc-chain-test", Namespace: namespace}}
				g.Expect(hostedClient.Get(ctx, client.ObjectKeyFromObject(set), set)).To(Succeed())
			}).WithTimeout(5 * time.Minute).Should(Succeed())
		})

		It("deletes DPUServiceChain and DPUServiceInterface and verifies cleanup", Label("requires-nodes"), func() {
			if len(dpuHostWorkers) == 0 {
				Skip("No DPU nodes available")
			}
			if cleanupFlags.SkipCleanup {
				Skip("Skip cleanup resources")
			}
			namespace := "test-delete"
			createTestNamespace(ctx, namespace)

			dpuServiceInterface := dpftestutils.GenerateDPUObj("pf0-vf2-delete", namespace, findDPUServiceInterfaceTemplate(ctx))
			Expect(mgmtClient.Create(ctx, dpuServiceInterface)).To(Succeed())
			dpuServiceChain := dpftestutils.GenerateDPUObj("svc-chain-test-delete", namespace, findDPUServiceChainTemplate(ctx))
			Expect(mgmtClient.Create(ctx, dpuServiceChain)).To(Succeed())

			// Wait for the finalizers before deleting, otherwise Delete can race
			// with the finalizer patch and orphan the DPU-cluster objects.
			Eventually(func(g Gomega) {
				dsi := &dpuservicev1.DPUServiceInterface{}
				g.Expect(mgmtClient.Get(ctx, client.ObjectKeyFromObject(dpuServiceInterface), dsi)).To(Succeed())
				g.Expect(dsi.Finalizers).To(ContainElement(dpuservicev1.DPUServiceInterfaceFinalizer))
				dsc := &dpuservicev1.DPUServiceChain{}
				g.Expect(mgmtClient.Get(ctx, client.ObjectKeyFromObject(dpuServiceChain), dsc)).To(Succeed())
				g.Expect(dsc.Finalizers).To(ContainElement(dpuservicev1.DPUServiceChainFinalizer))
			}).WithTimeout(time.Minute).Should(Succeed())

			Expect(mgmtClient.Delete(ctx, dpuServiceInterface)).To(Succeed())
			Expect(mgmtClient.Delete(ctx, dpuServiceChain)).To(Succeed())

			Eventually(func(g Gomega) {
				serviceChainSets := &dpuservicev1.ServiceChainSetList{}
				g.Expect(hostedClient.List(ctx, serviceChainSets, client.InNamespace(namespace))).To(Succeed())
				g.Expect(serviceChainSets.Items).To(BeEmpty())
				serviceInterfaceSets := &dpuservicev1.ServiceInterfaceSetList{}
				g.Expect(hostedClient.List(ctx, serviceInterfaceSets, client.InNamespace(namespace))).To(Succeed())
				g.Expect(serviceInterfaceSets.Items).To(BeEmpty())
			}).WithTimeout(5 * time.Minute).Should(Succeed())
		})
	})

	Context("DPUService Lifecycle", func() {
		It("creates DPUService and verifies mirroring to DPU clusters", Label("requires-nodes"), func() {
			createDPUServiceFixtures(ctx)
		})

		It("deletes DPUService and verifies cleanup", Label("requires-nodes"), func() {
			if cleanupFlags.SkipCleanup {
				Skip("Skip cleanup resources")
			}
			createDPUServiceFixtures(ctx)

			svc := &dpuservicev1.DPUService{}
			Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: dpuServiceNamespace, Name: hostDPUServiceName}, svc)).To(Succeed())
			original := svc.DeepCopy()
			svc.Spec.Paused = ptr.To(true)
			Expect(mgmtClient.Patch(ctx, svc, client.MergeFrom(original))).To(Succeed())

			svcHost := &dpuservicev1.DPUService{}
			Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: dpuServiceNamespace, Name: hostDPUServiceName}, svcHost)).To(Succeed())
			Expect(svcHost.Spec.Paused).NotTo(BeNil())

			By("Delete the DPUServices")
			svc = &dpuservicev1.DPUService{}
			Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: dpuServiceNamespace, Name: dpuServiceName}, svc)).To(Succeed())
			Expect(mgmtClient.Delete(ctx, svc)).To(Succeed())

			svcHost = &dpuservicev1.DPUService{}
			Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: dpuServiceNamespace, Name: hostDPUServiceName}, svcHost)).To(Succeed())
			Expect(mgmtClient.Delete(ctx, svcHost)).To(Succeed())

			By("Verify the DPU-cluster DPUService is deleted")
			Eventually(func(g Gomega) {
				g.Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: svc.Namespace, Name: svc.Name}, &dpuservicev1.DPUService{})).ToNot(Succeed())
			}).WithTimeout(10 * time.Minute).Should(Succeed())

			By("Verify the host DPUService is retained while reconciliation is paused")
			Eventually(func(g Gomega) {
				g.Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: svcHost.Namespace, Name: svcHost.Name}, &dpuservicev1.DPUService{})).To(Succeed())
			}).WithTimeout(10 * time.Minute).Should(Succeed())

			By("Resume reconciliation")
			resumed := &dpuservicev1.DPUService{}
			Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: dpuServiceNamespace, Name: hostDPUServiceName}, resumed)).To(Succeed())
			original = resumed.DeepCopy()
			resumed.Spec.Paused = ptr.To(false)
			Expect(mgmtClient.Patch(ctx, resumed, client.MergeFrom(original))).To(Succeed())

			Eventually(func(g Gomega) {
				g.Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: svcHost.Namespace, Name: svcHost.Name}, &dpuservicev1.DPUService{})).ToNot(Succeed())
			}).WithTimeout(10 * time.Minute).Should(Succeed())

			dpuServiceInterface := &dpuservicev1.DPUServiceInterface{}
			Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: dpuServiceNamespace, Name: dpuServiceInterfaceName}, dpuServiceInterface)).To(Succeed())
			Expect(dpftestutils.CleanupAndWait(ctx, mgmtClient, dpuServiceInterface)).To(Succeed())

			Eventually(func(g Gomega) {
				deployments := &appsv1.DeploymentList{}
				g.Expect(hostedClient.List(ctx, deployments, client.HasLabels{"app", "release"}, client.InNamespace(dpuServiceNamespace))).To(Succeed())
				g.Expect(deployments.Items).To(BeEmpty())
				g.Expect(mgmtClient.List(ctx, deployments, client.HasLabels{"app", "release"}, client.InNamespace(dpuServiceNamespace))).To(Succeed())
				g.Expect(deployments.Items).To(BeEmpty())
			}).WithTimeout(5 * time.Minute).Should(Succeed())
		})
	})
})

// createDPUServiceFixtures creates a DPUServiceInterface, an image pull secret
// and one DPU-cluster and one host-cluster DPUService, then waits for their
// Deployments to be mirrored.
func createDPUServiceFixtures(ctx context.Context) {
	if len(dpuHostWorkers) == 0 {
		Skip("No DPU nodes available")
	}
	pullSecrets := dpfPullSecretNames(ctx)
	if len(pullSecrets) == 0 {
		Skip("No image pull secret configured on the DPFOperatorConfig")
	}
	createTestNamespace(ctx, dpuServiceNamespace)

	secret := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      pullSecrets[0],
			Namespace: dpuServiceNamespace,
			Labels:    cleanupLabels(dpuservicev1.DPFImagePullSecretLabelKey),
		},
	}
	Expect(client.IgnoreAlreadyExists(mgmtClient.Create(ctx, secret))).ToNot(HaveOccurred())

	dpuServiceInterface := dpftestutils.GenerateDPUObj(dpuServiceInterfaceName, dpuServiceNamespace, findDPUServiceInterfaceTemplate(ctx))
	Expect(mgmtClient.Create(ctx, dpuServiceInterface)).To(Succeed())

	template := findDPUServiceTemplate(ctx)

	dpuService := dpftestutils.GenerateDPUObj(dpuServiceName, dpuServiceNamespace, template)
	dpuService.Spec.Interfaces = []string{dpuServiceInterfaceName}
	dpuService.Spec.ServiceID = ptr.To("my-service")
	dpuService.Spec.DeployInCluster = nil
	Expect(mgmtClient.Create(ctx, dpuService)).To(Succeed())

	hostDPUService := dpftestutils.GenerateDPUObj(hostDPUServiceName, dpuServiceNamespace, findDPUServiceTemplate(ctx))
	hostDPUService.Spec.DeployInCluster = ptr.To(true)
	hostDPUService.Spec.Interfaces = nil
	hostDPUService.Spec.ServiceID = nil
	// security.privileged must be unset when deployInCluster=true.
	hostDPUService.Spec.Security = nil
	Expect(mgmtClient.Create(ctx, hostDPUService)).To(Succeed())

	By("Verify the DPU-cluster DPUService deployment and pull secret")
	Eventually(func(g Gomega) {
		deployments := &appsv1.DeploymentList{}
		g.Expect(hostedClient.List(ctx, deployments, client.MatchingLabels{"app.kubernetes.io/name": "hello-world"},
			client.InNamespace(dpuServiceNamespace))).To(Succeed())
		g.Expect(deployments.Items).To(HaveLen(1))
		g.Expect(hostedClient.Get(ctx, client.ObjectKey{Namespace: dpuServiceNamespace, Name: secret.Name}, &corev1.Secret{})).To(Succeed())
	}).WithTimeout(5 * time.Minute).Should(Succeed())

	By("Verify the host-cluster DPUService deployment")
	Eventually(func(g Gomega) {
		deployments := &appsv1.DeploymentList{}
		g.Expect(mgmtClient.List(ctx, deployments, client.MatchingLabels{"app.kubernetes.io/name": "hello-world"},
			client.InNamespace(dpuServiceNamespace))).To(Succeed())
		g.Expect(deployments.Items).To(HaveLen(1))
	}).WithTimeout(5 * time.Minute).Should(Succeed())
}

func findDPUServiceIPAMTemplate(ctx context.Context, networkMode bool) *dpuservicev1.DPUServiceIPAM {
	list := &dpuservicev1.DPUServiceIPAMList{}
	Expect(mgmtClient.List(ctx, list, client.InNamespace(cfg.DPFNamespace))).To(Succeed())
	for i := range list.Items {
		ipam := &list.Items[i]
		hasNetwork := ipam.Spec.Network != nil || ipam.Spec.IPV4Network != nil
		hasSubnet := ipam.Spec.Subnet != nil || ipam.Spec.IPV4Subnet != nil
		if (networkMode && hasNetwork) || (!networkMode && hasSubnet) {
			return objectTemplateFromLive(ipam)
		}
	}
	if networkMode {
		Skip("No network-mode DPUServiceIPAM found")
	}
	Skip("No subnet-mode DPUServiceIPAM found")
	return nil
}

func findDPUServiceInterfaceTemplate(ctx context.Context) *dpuservicev1.DPUServiceInterface {
	list := &dpuservicev1.DPUServiceInterfaceList{}
	Expect(mgmtClient.List(ctx, list, client.InNamespace(cfg.DPFNamespace))).To(Succeed())
	if len(list.Items) == 0 {
		Skip("No DPUServiceInterface found")
	}
	return objectTemplateFromLive(&list.Items[0])
}

func findDPUServiceChainTemplate(ctx context.Context) *dpuservicev1.DPUServiceChain {
	list := &dpuservicev1.DPUServiceChainList{}
	Expect(mgmtClient.List(ctx, list, client.InNamespace(cfg.DPFNamespace))).To(Succeed())
	if len(list.Items) == 0 {
		Skip("No DPUServiceChain found")
	}
	return objectTemplateFromLive(&list.Items[0])
}

func findDPUServiceTemplate(ctx context.Context) *dpuservicev1.DPUService {
	list := &dpuservicev1.DPUServiceList{}
	Expect(mgmtClient.List(ctx, list, client.InNamespace(cfg.DPFNamespace))).To(Succeed())
	if len(list.Items) == 0 {
		Skip("No DPUService found")
	}
	return objectTemplateFromLive(&list.Items[0])
}

func dpfPullSecretNames(ctx context.Context) []string {
	config := &operatorv1.DPFOperatorConfig{}
	Expect(mgmtClient.Get(ctx, client.ObjectKey{Namespace: cfg.DPFNamespace, Name: dpfOperatorConfigName}, config)).To(Succeed())
	return config.Spec.ImagePullSecrets
}

// objectTemplateFromLive returns an independent copy with server-managed
// metadata removed so it can be created under a new name and namespace.
func objectTemplateFromLive[T client.Object](live T) T {
	template := live.DeepCopyObject().(T)
	template.SetResourceVersion("")
	template.SetUID("")
	template.SetGeneration(0)
	template.SetCreationTimestamp(metav1.Time{})
	template.SetDeletionTimestamp(nil)
	template.SetDeletionGracePeriodSeconds(nil)
	template.SetManagedFields(nil)
	template.SetOwnerReferences(nil)
	template.SetFinalizers(nil)
	return template
}

func cleanupLabels(extra ...string) map[string]string {
	labels := make(map[string]string)
	maps.Copy(labels, cleanup.CleanupLabels.Suite)
	maps.Copy(labels, cleanup.CleanupLabels.It)
	for _, key := range extra {
		labels[key] = ""
	}
	return labels
}

func createTestNamespace(ctx context.Context, namespace string) {
	ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: namespace, Labels: cleanupLabels()}}
	Expect(client.IgnoreAlreadyExists(mgmtClient.Create(ctx, ns))).To(Succeed())
}
