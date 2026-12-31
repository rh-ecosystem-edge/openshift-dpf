package e2e

import (
	"context"
	"fmt"
	"testing"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	dpuservicev1 "github.com/nvidia/doca-platform/api/dpuservice/v1alpha1"
	"github.com/nvidia/doca-platform/test/e2e/cleanup"
	dpftestutils "github.com/nvidia/doca-platform/test/utils"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/openshift-dpf/test/utils"
)

var (
	ctx context.Context

	mgmtClient    client.Client
	mgmtClientset *kubernetes.Clientset
	mgmtConfig    *rest.Config

	hostedClient          client.Client
	hostedClientset       *kubernetes.Clientset
	hostedConfig          *rest.Config
	hostedKubeconfigBytes []byte

	dpuHostWorkers []corev1.Node
	dpuWorkers     []corev1.Node

	cleanupFlags   *cleanup.CleanupFlags
	cleanupTracker *cleanup.Tracker
)

const (
	dpuDeploymentReadyTimeout = 75 * time.Minute
	dpfOperatorConfigName     = "dpfoperatorconfig"
)

func init() {
	cleanupFlags = cleanup.NewCleanupFlagsFromCLI()
}

func TestE2E(t *testing.T) {
	RegisterFailHandler(Fail)
	ctrl.SetLogger(GinkgoLogr)
	RunSpecs(t, "DPF E2E Suite")
}

var _ = BeforeSuite(func() {
	ctx = context.Background()
	Expect(LoadConfig()).To(Succeed())

	By("Creating management cluster clients")
	mgmt, err := utils.NewClusterClients(cfg.Kubeconfig)
	Expect(err).NotTo(HaveOccurred(), "failed to create management cluster clients")
	mgmtClient = mgmt.Client
	mgmtClientset = mgmt.Clientset
	mgmtConfig = mgmt.Config

	By("Extracting hosted cluster kubeconfig")
	secretName := fmt.Sprintf("%s-admin-kubeconfig", cfg.HostedClusterName)
	kubeconfigBytes, err := utils.ExtractHostedKubeconfig(ctx, mgmtClient, cfg.ClustersNamespace, secretName)
	Expect(err).NotTo(HaveOccurred(), "failed to extract hosted cluster kubeconfig")
	hostedKubeconfigBytes = append([]byte(nil), kubeconfigBytes...)

	By("Creating hosted cluster clients")
	hosted, err := utils.NewClusterClientsFromBytes(kubeconfigBytes)
	Expect(err).NotTo(HaveOccurred(), "failed to create hosted cluster clients")
	hostedClient = hosted.Client
	hostedClientset = hosted.Clientset
	hostedConfig = hosted.Config

	By("Initializing cleanup tracker")
	cleanupFlags.Init()
	resourcesToDelete := []client.ObjectList{
		&dpuservicev1.DPUDeploymentList{},
		&dpuservicev1.DPUServiceList{},
		&dpuservicev1.DPUServiceChainList{},
		&dpuservicev1.DPUServiceInterfaceList{},
		&dpuservicev1.DPUServiceIPAMList{},
		&dpuservicev1.DPUServiceTemplateList{},
		&dpuservicev1.DPUServiceConfigurationList{},
		&corev1.NamespaceList{},
	}
	cleanupTracker = cleanup.NewTracker(
		dpftestutils.CleanupWithLabelAndWait,
		cleanupFlags,
		ctx, mgmtClient, resourcesToDelete,
	)

	By("Discovering DPU-enabled host worker nodes")
	dpuHostWorkers, err = utils.GetDPUEnabledNodes(ctx, mgmtClient)
	Expect(err).NotTo(HaveOccurred())
	GinkgoWriter.Printf("Found %d DPU-enabled host worker nodes\n", len(dpuHostWorkers))
	for _, n := range dpuHostWorkers {
		GinkgoWriter.Printf("  - %s\n", n.Name)
	}

	By("Discovering DPU worker nodes in hosted cluster")
	dpuWorkers, err = utils.GetReadyWorkerNodes(ctx, hostedClient)
	Expect(err).NotTo(HaveOccurred())
	GinkgoWriter.Printf("Found %d DPU worker nodes in hosted cluster\n", len(dpuWorkers))
	for _, n := range dpuWorkers {
		GinkgoWriter.Printf("  - %s\n", n.Name)
	}
})

var _ = ReportBeforeEach(func(spec SpecReport) {
	if cleanupTracker != nil {
		cleanupTracker.HandleScopeLifecycle(&spec, cleanup.GinkgoHook.BeforeEach)
	}
})

var _ = ReportAfterEach(func(spec SpecReport) {
	if cleanupTracker != nil {
		cleanupTracker.HandleScopeLifecycle(&spec, cleanup.GinkgoHook.AfterEach)
	}
})

var _ = AfterSuite(func() {
	defer cleanupStandaloneDPFCTLBinary()

	By("Running TC-LOG-002 end-of-suite standalone dpfctl describe all")
	describeErr := runStandaloneDPFCTLDescribeAll(ctx, osCommandRunner{}, cfg.Kubeconfig)

	if cleanupTracker != nil {
		By("Performing final suite cleanup")
		cleanupTracker.HandleScopeLifecycle(nil, cleanup.GinkgoHook.AfterSuite)
	}

	Expect(describeErr).NotTo(HaveOccurred(), "TC-LOG-002 end-of-suite standalone dpfctl describe all failed")
})
