package e2e

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"time"

	dpuservicev1 "github.com/nvidia/doca-platform/api/dpuservice/v1alpha1"
	provisioningv1 "github.com/nvidia/doca-platform/api/provisioning/v1alpha1"
	. "github.com/onsi/ginkgo/v2"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/tools/clientcmd"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/openshift-dpf/test/utils"
)

const (
	ztAssistedFlowHardwareBMHDPUNodeAnnotation = "host.dpu.hcp.io/dpu-node"
	ztAssistedFlowHardwareInfraEnvLabel        = "infraenvs.agent-install.openshift.io"

	ztAssistedFlowHardwareBMHPausedAnnotation   = "baremetalhost.metal3.io/paused"
	ztAssistedFlowHardwareBMHDetachedAnnotation = "baremetalhost.metal3.io/detached"

	// The DPUDevice name label is defined in DPF's internal controller utils,
	// which this module cannot import.
	ztAssistedFlowHardwareDPUDeviceNameLabel = "provisioning.dpu.nvidia.com/dpudevice-name"

	ztAssistedFlowHardwareAgentBMHLabel                      = "agent-install.openshift.io/bmh"
	ztAssistedFlowHardwareAgentMachineRefLabel               = "agentMachineRef"
	ztAssistedFlowHardwareAgentMachineRefNamespaceAnnotation = "agentMachineRefNamespace"
	ztAssistedFlowHardwareAgentMachineKind                   = "AgentMachine"
)

// These CRDs are handled as unstructured objects so this suite does not depend
// on unreleased operator or third-party API module revisions.
var (
	ztAssistedFlowHardwareBMHGVK = schema.GroupVersionKind{
		Group: "metal3.io", Version: "v1alpha1", Kind: "BareMetalHost",
	}
	ztAssistedFlowHardwareHFCGVK = schema.GroupVersionKind{
		Group: "metal3.io", Version: "v1alpha1", Kind: "HostFirmwareComponents",
	}
	ztAssistedFlowHardwareAgentGVK = schema.GroupVersionKind{
		Group: "agent-install.openshift.io", Version: "v1beta1", Kind: "Agent",
	}
	ztAssistedFlowHardwareMachineGVK = schema.GroupVersionKind{
		Group: "cluster.x-k8s.io", Version: "v1beta1", Kind: "Machine",
	}
	ztAssistedFlowHardwareMappingGVK = schema.GroupVersionKind{
		Group: "provisioning.dpu.hcp.io", Version: "v1alpha1", Kind: "DPUHostMapping",
	}
	ztAssistedFlowHardwareConfigGVK = schema.GroupVersionKind{
		Group: "provisioning.dpu.hcp.io", Version: "v1alpha1", Kind: "DPFHCPProvisionerConfig",
	}
	ztAssistedFlowHardwareHostedClusterGVK = schema.GroupVersionKind{
		Group: "hypershift.openshift.io", Version: "v1beta1", Kind: "HostedCluster",
	}
)

// ztAssistedFlowHardwareDPFNamespace returns the configured DPF namespace,
// falling back to the same default as LoadConfig when the suite config has not
// been loaded yet.
func ztAssistedFlowHardwareDPFNamespace() string {
	if cfg.DPFNamespace != "" {
		return cfg.DPFNamespace
	}
	return envOrDefault("DPF_NAMESPACE", "dpf-operator-system")
}

// ztAssistedFlowHardwareClusterNamespace returns the namespace that holds
// HostedClusters, falling back to the same default as LoadConfig.
func ztAssistedFlowHardwareClusterNamespace() string {
	if cfg.ClustersNamespace != "" {
		return cfg.ClustersNamespace
	}
	return envOrDefault("CLUSTERS_NAMESPACE", "clusters")
}

// ztAssistedFlowHardwareDeploymentName returns the configured DPUDeployment
// name, falling back to the same default as LoadConfig.
func ztAssistedFlowHardwareDeploymentName() string {
	if cfg.DPUDeploymentName != "" {
		return cfg.DPUDeploymentName
	}
	return envOrDefault("DPU_DEPLOYMENT_NAME", "dpudeployment")
}

// ztAssistedFlowHardwareBMH returns the real BareMetalHost selected by cfg.
func ztAssistedFlowHardwareBMH(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) (*unstructured.Unstructured, error) {
	bmh := &unstructured.Unstructured{}
	bmh.SetGroupVersionKind(ztAssistedFlowHardwareBMHGVK)
	key := client.ObjectKey{Namespace: cfg.bmhNamespace, Name: cfg.bmhName}
	if err := c.Get(ctx, key, bmh); err != nil {
		return nil, fmt.Errorf("get BareMetalHost %s: %w", key, err)
	}
	return bmh, nil
}

// ztAssistedFlowHardwareAgentList returns the Agents in the BMH namespace that
// Assisted created for the configured BMH. Zero Agents is not an error.
func ztAssistedFlowHardwareAgentList(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) ([]unstructured.Unstructured, error) {
	agentList := &unstructured.UnstructuredList{}
	agentList.SetGroupVersionKind(ztAssistedFlowHardwareAgentGVK.GroupVersion().WithKind("AgentList"))
	if err := c.List(ctx, agentList,
		client.InNamespace(cfg.bmhNamespace),
		client.MatchingLabels{ztAssistedFlowHardwareAgentBMHLabel: cfg.bmhName},
	); err != nil {
		return nil, fmt.Errorf("list Agents for BareMetalHost %s/%s: %w", cfg.bmhNamespace, cfg.bmhName, err)
	}
	return agentList.Items, nil
}

// ztAssistedFlowHardwareAgent returns the single Agent for the configured BMH.
func ztAssistedFlowHardwareAgent(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) (*unstructured.Unstructured, error) {
	agents, err := ztAssistedFlowHardwareAgentList(ctx, c, cfg)
	if err != nil {
		return nil, err
	}
	if len(agents) != 1 {
		return nil, fmt.Errorf("expected exactly one Agent for BareMetalHost %s/%s, found %d", cfg.bmhNamespace, cfg.bmhName, len(agents))
	}
	return &agents[0], nil
}

// ztAssistedFlowHardwareMapping returns the DPUHostMapping named after the
// configured DPUDevice. The operator creates one mapping per card.
func ztAssistedFlowHardwareMapping(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) (*unstructured.Unstructured, error) {
	mapping := &unstructured.Unstructured{}
	mapping.SetGroupVersionKind(ztAssistedFlowHardwareMappingGVK)
	key := client.ObjectKey{Namespace: ztAssistedFlowHardwareDPFNamespace(), Name: cfg.dpuDevice}
	if err := c.Get(ctx, key, mapping); err != nil {
		return nil, fmt.Errorf("get DPUHostMapping %s: %w", key, err)
	}
	return mapping, nil
}

// ztAssistedFlowHardwareDPU returns the single DPU that belongs to the
// configured DPUDevice.
func ztAssistedFlowHardwareDPU(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) (*provisioningv1.DPU, error) {
	dpuList := &provisioningv1.DPUList{}
	if err := c.List(ctx, dpuList,
		client.InNamespace(ztAssistedFlowHardwareDPFNamespace()),
		client.MatchingLabels{ztAssistedFlowHardwareDPUDeviceNameLabel: cfg.dpuDevice},
	); err != nil {
		return nil, fmt.Errorf("list DPUs for DPUDevice %s: %w", cfg.dpuDevice, err)
	}
	if len(dpuList.Items) != 1 {
		return nil, fmt.Errorf("expected exactly one DPU for DPUDevice %s, found %d", cfg.dpuDevice, len(dpuList.Items))
	}
	return &dpuList.Items[0], nil
}

// ztAssistedFlowHardwareMachine finds the CAPI Machine that owns the
// AgentMachine referenced by the Agent, then verifies the providerID that
// links the tenant Node back to the Agent.
func ztAssistedFlowHardwareMachine(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig, agent *unstructured.Unstructured) (*unstructured.Unstructured, error) {
	if agent == nil {
		return nil, fmt.Errorf("agent is nil")
	}

	agentMachine := agent.GetLabels()[ztAssistedFlowHardwareAgentMachineRefLabel]
	if agentMachine == "" {
		return nil, fmt.Errorf("Agent %s/%s has no %s label", agent.GetNamespace(), agent.GetName(), ztAssistedFlowHardwareAgentMachineRefLabel)
	}
	machineNamespace := agent.GetAnnotations()[ztAssistedFlowHardwareAgentMachineRefNamespaceAnnotation]
	if machineNamespace == "" {
		return nil, fmt.Errorf("Agent %s/%s has no %s annotation", agent.GetNamespace(), agent.GetName(), ztAssistedFlowHardwareAgentMachineRefNamespaceAnnotation)
	}

	machineList := &unstructured.UnstructuredList{}
	machineList.SetGroupVersionKind(ztAssistedFlowHardwareMachineGVK.GroupVersion().WithKind("MachineList"))
	if err := c.List(ctx, machineList, client.InNamespace(machineNamespace)); err != nil {
		return nil, fmt.Errorf("list Machines in %s for AgentMachine %s: %w", machineNamespace, agentMachine, err)
	}

	var matches []*unstructured.Unstructured
	for i := range machineList.Items {
		machine := &machineList.Items[i]
		refName, _, _ := unstructured.NestedString(machine.Object, "spec", "infrastructureRef", "name")
		if refName != agentMachine {
			continue
		}
		refKind, _, _ := unstructured.NestedString(machine.Object, "spec", "infrastructureRef", "kind")
		if refKind != ztAssistedFlowHardwareAgentMachineKind {
			continue
		}
		refNamespace, _, _ := unstructured.NestedString(machine.Object, "spec", "infrastructureRef", "namespace")
		if refNamespace != "" && refNamespace != machineNamespace {
			continue
		}
		matches = append(matches, machine)
	}
	if len(matches) != 1 {
		return nil, fmt.Errorf("expected exactly one Machine in %s referencing AgentMachine %s, found %d", machineNamespace, agentMachine, len(matches))
	}

	machine := matches[0]
	expectedProviderID := "agent://" + agent.GetName()
	providerID, _, _ := unstructured.NestedString(machine.Object, "spec", "providerID")
	if providerID != expectedProviderID {
		return nil, fmt.Errorf("Machine %s/%s providerID is %q, expected %q", machine.GetNamespace(), machine.GetName(), providerID, expectedProviderID)
	}
	return machine, nil
}

// ztAssistedFlowHardwareCondition reads a condition from either an
// unstructured object or a typed DPF object.
func ztAssistedFlowHardwareCondition(obj any, conditionType string) (status, reason string, found bool) {
	switch typed := obj.(type) {
	case nil:
		return "", "", false
	case *unstructured.Unstructured:
		return ztAssistedFlowHardwareUnstructuredCondition(typed, conditionType)
	case unstructured.Unstructured:
		return ztAssistedFlowHardwareUnstructuredCondition(&typed, conditionType)
	case interface{ GetConditions() []metav1.Condition }:
		for _, condition := range typed.GetConditions() {
			if condition.Type == conditionType {
				return string(condition.Status), condition.Reason, true
			}
		}
	}
	return "", "", false
}

func ztAssistedFlowHardwareUnstructuredCondition(obj *unstructured.Unstructured, conditionType string) (status, reason string, found bool) {
	if obj == nil {
		return "", "", false
	}
	conditions, found, err := unstructured.NestedSlice(obj.Object, "status", "conditions")
	if err != nil || !found {
		return "", "", false
	}
	for _, raw := range conditions {
		condition, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		typeValue, _, _ := unstructured.NestedString(condition, "type")
		if typeValue != conditionType {
			continue
		}
		status, _, _ := unstructured.NestedString(condition, "status")
		reason, _, _ := unstructured.NestedString(condition, "reason")
		return status, reason, true
	}
	return "", "", false
}

// ztAssistedFlowHardwareDPUSetSelects reports whether the DPUSet targets the
// given DPUNode and DPUDevice. Like DPF, a nil DPUNodeSelector matches every
// DPUNode. Nil device selectors also match every DPUDevice.
func ztAssistedFlowHardwareDPUSetSelects(dpuSet *provisioningv1.DPUSet, dpuNode *provisioningv1.DPUNode, dpuDevice *provisioningv1.DPUDevice) (bool, error) {
	nodeSelector := labels.Everything()
	if dpuSet.Spec.DPUNodeSelector != nil {
		var err error
		nodeSelector, err = metav1.LabelSelectorAsSelector(dpuSet.Spec.DPUNodeSelector)
		if err != nil {
			return false, fmt.Errorf("invalid dpuNodeSelector: %w", err)
		}
	}
	if !nodeSelector.Matches(labels.Set(dpuNode.Labels)) {
		return false, nil
	}

	if dpuSet.Spec.DPUDeviceSelector != nil {
		deviceSelector, err := metav1.LabelSelectorAsSelector(dpuSet.Spec.DPUDeviceSelector)
		if err != nil {
			return false, fmt.Errorf("invalid dpuDeviceSelector: %w", err)
		}
		return deviceSelector.Matches(labels.Set(dpuDevice.Labels)), nil
	}

	//nolint:staticcheck // The deprecated map is still honored by DPF.
	if len(dpuSet.Spec.DPUSelector) > 0 {
		return labels.SelectorFromSet(dpuSet.Spec.DPUSelector).Matches(labels.Set(dpuDevice.Labels)), nil
	}

	return true, nil
}

// ztAssistedFlowHardwarePreflight verifies that the configured real hardware
// can run the suite without accepting a different BMH, DPUNode, DPU, serial,
// or tenant cluster.
func ztAssistedFlowHardwarePreflight(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) error {
	dpfNamespace := ztAssistedFlowHardwareDPFNamespace()

	mappingList := &unstructured.UnstructuredList{}
	mappingList.SetGroupVersionKind(ztAssistedFlowHardwareMappingGVK.GroupVersion().WithKind("DPUHostMappingList"))
	if err := c.List(ctx, mappingList, client.InNamespace(dpfNamespace)); err != nil {
		return fmt.Errorf("list DPUHostMappings in %s: %w", dpfNamespace, err)
	}

	bmh, err := ztAssistedFlowHardwareBMH(ctx, c, cfg)
	if err != nil {
		return err
	}
	if bmh.GetDeletionTimestamp() != nil {
		return fmt.Errorf("BareMetalHost %s/%s is being deleted", bmh.GetNamespace(), bmh.GetName())
	}
	annotations := bmh.GetAnnotations()
	provisioningState, _, err := unstructured.NestedString(bmh.Object, "status", "provisioning", "state")
	if err != nil {
		return fmt.Errorf("read BareMetalHost %s/%s status.provisioning.state: %w", bmh.GetNamespace(), bmh.GetName(), err)
	}
	// Assisted Service pauses and detaches a BMH after a successful install.
	// Accept that terminal state so the suite can be rerun against a host that
	// already completed the flow.
	if provisioningState != "provisioned" {
		if _, paused := annotations[ztAssistedFlowHardwareBMHPausedAnnotation]; paused {
			return fmt.Errorf("BareMetalHost %s/%s is paused by annotation %s", bmh.GetNamespace(), bmh.GetName(), ztAssistedFlowHardwareBMHPausedAnnotation)
		}
		if _, detached := annotations[ztAssistedFlowHardwareBMHDetachedAnnotation]; detached {
			return fmt.Errorf("BareMetalHost %s/%s is detached by annotation %s", bmh.GetNamespace(), bmh.GetName(), ztAssistedFlowHardwareBMHDetachedAnnotation)
		}
	}
	errorType, found, err := unstructured.NestedString(bmh.Object, "status", "errorType")
	if err != nil {
		return fmt.Errorf("read BareMetalHost %s/%s status.errorType: %w", bmh.GetNamespace(), bmh.GetName(), err)
	}
	if found && errorType != "" {
		return fmt.Errorf("BareMetalHost %s/%s has status.errorType %q", bmh.GetNamespace(), bmh.GetName(), errorType)
	}
	expectedDPUNode := fmt.Sprintf("%s/%s", dpfNamespace, cfg.dpuNode)
	if actual := annotations[ztAssistedFlowHardwareBMHDPUNodeAnnotation]; actual != expectedDPUNode {
		return fmt.Errorf("BareMetalHost %s/%s annotation %s is %q, expected %q", bmh.GetNamespace(), bmh.GetName(), ztAssistedFlowHardwareBMHDPUNodeAnnotation, actual, expectedDPUNode)
	}

	bmcAddress, _, _ := unstructured.NestedString(bmh.Object, "spec", "bmc", "address")
	if strings.TrimSpace(bmcAddress) == "" {
		return fmt.Errorf("BareMetalHost %s/%s has an empty spec.bmc.address", bmh.GetNamespace(), bmh.GetName())
	}
	credentialsName, _, _ := unstructured.NestedString(bmh.Object, "spec", "bmc", "credentialsName")
	if strings.TrimSpace(credentialsName) == "" {
		return fmt.Errorf("BareMetalHost %s/%s has an empty spec.bmc.credentialsName", bmh.GetNamespace(), bmh.GetName())
	}
	online, found, err := unstructured.NestedBool(bmh.Object, "spec", "online")
	if err != nil {
		return fmt.Errorf("read BareMetalHost %s/%s spec.online: %w", bmh.GetNamespace(), bmh.GetName(), err)
	}
	if !found || !online {
		return fmt.Errorf("BareMetalHost %s/%s must have spec.online=true", bmh.GetNamespace(), bmh.GetName())
	}
	poweredOn, found, err := unstructured.NestedBool(bmh.Object, "status", "poweredOn")
	if err != nil {
		return fmt.Errorf("read BareMetalHost %s/%s status.poweredOn: %w", bmh.GetNamespace(), bmh.GetName(), err)
	}
	if !found || !poweredOn {
		return fmt.Errorf("BareMetalHost %s/%s must have status.poweredOn=true", bmh.GetNamespace(), bmh.GetName())
	}
	if infraEnv, hasInfraEnv := bmh.GetLabels()[ztAssistedFlowHardwareInfraEnvLabel]; hasInfraEnv && infraEnv != cfg.infraEnv {
		return fmt.Errorf("BareMetalHost %s/%s label %s is %q, expected %q", bmh.GetNamespace(), bmh.GetName(), ztAssistedFlowHardwareInfraEnvLabel, infraEnv, cfg.infraEnv)
	}

	dpuDevice := &provisioningv1.DPUDevice{}
	deviceKey := client.ObjectKey{Namespace: dpfNamespace, Name: cfg.dpuDevice}
	if err := c.Get(ctx, deviceKey, dpuDevice); err != nil {
		return fmt.Errorf("get DPUDevice %s: %w", deviceKey, err)
	}
	if dpuDevice.Labels[provisioningv1.DPUDeviceLabelSkipHWProvisioning] == "true" {
		return fmt.Errorf("DPUDevice %s has %s=true", deviceKey, provisioningv1.DPUDeviceLabelSkipHWProvisioning)
	}
	if dpuDevice.Status.SerialNumber == nil || *dpuDevice.Status.SerialNumber != cfg.expectedSerial {
		actualSerial := "<unset>"
		if dpuDevice.Status.SerialNumber != nil {
			actualSerial = *dpuDevice.Status.SerialNumber
		}
		return fmt.Errorf("DPUDevice %s serial is %q, expected %q", deviceKey, actualSerial, cfg.expectedSerial)
	}
	if status, reason, conditionFound := ztAssistedFlowHardwareCondition(dpuDevice, "Ready"); !conditionFound || status != string(metav1.ConditionTrue) {
		return fmt.Errorf("DPUDevice %s is not Ready (status=%q reason=%q)", deviceKey, status, reason)
	}

	dpuNode := &provisioningv1.DPUNode{}
	nodeKey := client.ObjectKey{Namespace: dpfNamespace, Name: cfg.dpuNode}
	if err := c.Get(ctx, nodeKey, dpuNode); err != nil {
		return fmt.Errorf("get DPUNode %s: %w", nodeKey, err)
	}
	deviceListed := false
	for _, dpuRef := range dpuNode.Spec.DPUs {
		if dpuRef.Name == cfg.dpuDevice {
			deviceListed = true
			break
		}
	}
	if !deviceListed {
		return fmt.Errorf("DPUNode %s does not list DPUDevice %s in spec.dpus", nodeKey, cfg.dpuDevice)
	}

	deploymentName := ztAssistedFlowHardwareDeploymentName()
	deployment := &dpuservicev1.DPUDeployment{}
	deploymentKey := client.ObjectKey{Namespace: dpfNamespace, Name: deploymentName}
	if err := c.Get(ctx, deploymentKey, deployment); err != nil {
		return fmt.Errorf("get DPUDeployment %s: %w", deploymentKey, err)
	}
	if !cfg.allowReprovision {
		status, reason, conditionFound := ztAssistedFlowHardwareCondition(deployment, "Ready")
		if !conditionFound || status != string(metav1.ConditionTrue) {
			return fmt.Errorf("DPUDeployment %s is not Ready (status=%q reason=%q)", deploymentKey, status, reason)
		}
	}

	deploymentLabelValue := fmt.Sprintf("%s_%s", dpfNamespace, deploymentName)
	dpuSetList := &provisioningv1.DPUSetList{}
	if err := c.List(ctx, dpuSetList,
		client.InNamespace(dpfNamespace),
		client.MatchingLabels{dpuservicev1.ParentDPUDeploymentNameLabel: deploymentLabelValue},
	); err != nil {
		return fmt.Errorf("list DPUSets for DPUDeployment %s: %w", deploymentKey, err)
	}
	var matchingDPUSets []string
	var invalidDPUSets []string
	for i := range dpuSetList.Items {
		dpuSet := &dpuSetList.Items[i]
		selects, err := ztAssistedFlowHardwareDPUSetSelects(dpuSet, dpuNode, dpuDevice)
		if err != nil {
			invalidDPUSets = append(invalidDPUSets, fmt.Sprintf("%s: %v", dpuSet.Name, err))
			continue
		}
		if selects {
			matchingDPUSets = append(matchingDPUSets, dpuSet.Name)
		}
	}
	if len(matchingDPUSets) == 0 {
		if len(invalidDPUSets) > 0 {
			return fmt.Errorf("no DPUSet for DPUDeployment %s can recreate DPUDevice %s on DPUNode %s; invalid selectors: %s", deploymentKey, cfg.dpuDevice, cfg.dpuNode, strings.Join(invalidDPUSets, "; "))
		}
		return fmt.Errorf("no DPUSet for DPUDeployment %s selects DPUNode %s and DPUDevice %s", deploymentKey, cfg.dpuNode, cfg.dpuDevice)
	}

	allDPUs := &provisioningv1.DPUList{}
	if err := c.List(ctx, allDPUs, client.InNamespace(dpfNamespace)); err != nil {
		return fmt.Errorf("list DPUs in %s: %w", dpfNamespace, err)
	}
	var associatedDPUs []provisioningv1.DPU
	for _, dpu := range allDPUs.Items {
		if dpu.Spec.DPUDeviceName == cfg.dpuDevice || dpu.Labels[ztAssistedFlowHardwareDPUDeviceNameLabel] == cfg.dpuDevice {
			associatedDPUs = append(associatedDPUs, dpu)
		}
	}
	if len(associatedDPUs) > 1 {
		names := make([]string, 0, len(associatedDPUs))
		for _, dpu := range associatedDPUs {
			names = append(names, dpu.Name)
		}
		return fmt.Errorf("multiple DPUs reference DPUDevice %s: %s", cfg.dpuDevice, strings.Join(names, ", "))
	}
	if len(associatedDPUs) == 1 {
		dpu := &associatedDPUs[0]
		if dpu.Spec.DPUNodeName != cfg.dpuNode {
			return fmt.Errorf("DPU %s/%s dpuNodeName is %q, expected %q", dpu.Namespace, dpu.Name, dpu.Spec.DPUNodeName, cfg.dpuNode)
		}
		if dpu.Spec.DPUDeviceName != cfg.dpuDevice {
			return fmt.Errorf("DPU %s/%s dpuDeviceName is %q, expected %q", dpu.Namespace, dpu.Name, dpu.Spec.DPUDeviceName, cfg.dpuDevice)
		}
		if dpu.Spec.SerialNumber != cfg.expectedSerial {
			return fmt.Errorf("DPU %s/%s serialNumber is %q, expected %q", dpu.Namespace, dpu.Name, dpu.Spec.SerialNumber, cfg.expectedSerial)
		}
		if actual := dpu.Labels[ztAssistedFlowHardwareDPUDeviceNameLabel]; actual != cfg.dpuDevice {
			return fmt.Errorf("DPU %s/%s label %s is %q, expected %q", dpu.Namespace, dpu.Name, ztAssistedFlowHardwareDPUDeviceNameLabel, actual, cfg.dpuDevice)
		}
	}

	config := &unstructured.Unstructured{}
	config.SetGroupVersionKind(ztAssistedFlowHardwareConfigGVK)
	configKey := client.ObjectKey{Name: "default"}
	err = c.Get(ctx, configKey, config)
	switch {
	case apierrors.IsNotFound(err):
		// The operator defaults dpuHostMappingEnabled to true when the config
		// does not exist.
	case err != nil:
		return fmt.Errorf("get DPFHCPProvisionerConfig/default: %w", err)
	default:
		enabled, enabledFound, err := unstructured.NestedBool(config.Object, "spec", "dpuHostMappingEnabled")
		if err != nil {
			return fmt.Errorf("read DPFHCPProvisionerConfig/default spec.dpuHostMappingEnabled: %w", err)
		}
		if enabledFound && !enabled {
			return fmt.Errorf("DPU host mapping is disabled in DPFHCPProvisionerConfig/default")
		}
	}

	secret := &corev1.Secret{}
	clusterNamespace := ztAssistedFlowHardwareClusterNamespace()
	secretKey := client.ObjectKey{Namespace: clusterNamespace, Name: cfg.tenantKubeconfigSecret}
	if err := c.Get(ctx, secretKey, secret); err != nil {
		return fmt.Errorf("get tenant kubeconfig Secret %s: %w", secretKey, err)
	}
	kubeconfig, hasKubeconfig := secret.Data["kubeconfig"]
	if !hasKubeconfig {
		return fmt.Errorf("tenant kubeconfig Secret %s does not contain a kubeconfig key", secretKey)
	}
	if err := ztAssistedFlowHardwareTenantIdentity(ctx, c, cfg, kubeconfig); err != nil {
		return err
	}

	return nil
}

// ztAssistedFlowHardwareTenantIdentity proves that the configured tenant
// cluster exists and that the kubeconfig points at its control plane.
func ztAssistedFlowHardwareTenantIdentity(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig, kubeconfig []byte) error {
	clusterNamespace := ztAssistedFlowHardwareClusterNamespace()
	hostedClusters := &unstructured.UnstructuredList{}
	hostedClusters.SetGroupVersionKind(ztAssistedFlowHardwareHostedClusterGVK.GroupVersion().WithKind("HostedClusterList"))
	if err := c.List(ctx, hostedClusters, client.InNamespace(clusterNamespace)); err != nil {
		return fmt.Errorf("list HostedClusters in %s: %w", clusterNamespace, err)
	}

	var matches []unstructured.Unstructured
	for _, hostedCluster := range hostedClusters.Items {
		if hostedCluster.GetName() != cfg.tenantCluster {
			continue
		}
		agentNamespace, _, _ := unstructured.NestedString(hostedCluster.Object, "spec", "platform", "agent", "agentNamespace")
		if agentNamespace != cfg.tenantNamespace {
			continue
		}
		matches = append(matches, hostedCluster)
	}
	if len(matches) != 1 {
		return fmt.Errorf("expected exactly one HostedCluster %s/%s with spec.platform.agent.agentNamespace %q, found %d", clusterNamespace, cfg.tenantCluster, cfg.tenantNamespace, len(matches))
	}

	hostedCluster := &matches[0]
	endpointHost, _, _ := unstructured.NestedString(hostedCluster.Object, "status", "controlPlaneEndpoint", "host")
	endpointPort, _, _ := unstructured.NestedInt64(hostedCluster.Object, "status", "controlPlaneEndpoint", "port")
	if endpointHost == "" || endpointPort == 0 {
		return fmt.Errorf("HostedCluster %s/%s has no status.controlPlaneEndpoint host and port", hostedCluster.GetNamespace(), hostedCluster.GetName())
	}
	expectedHost := strings.TrimRight(fmt.Sprintf("https://%s:%d", endpointHost, endpointPort), "/")

	restConfig, err := clientcmd.RESTConfigFromKubeConfig(kubeconfig)
	if err != nil {
		return fmt.Errorf("parse tenant kubeconfig from Secret %s/%s: %w", clusterNamespace, cfg.tenantKubeconfigSecret, err)
	}
	actualHost := strings.TrimRight(restConfig.Host, "/")
	if actualHost != expectedHost {
		return fmt.Errorf("tenant kubeconfig server is %q, expected %q from HostedCluster %s/%s", actualHost, expectedHost, hostedCluster.GetNamespace(), hostedCluster.GetName())
	}
	return nil
}

// ztAssistedFlowHardwareTenantClient builds a controller-runtime client for
// the configured tenant cluster from its hosted admin kubeconfig.
func ztAssistedFlowHardwareTenantClient(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) (client.Client, error) {
	kubeconfig, err := utils.ExtractHostedKubeconfig(ctx, c, ztAssistedFlowHardwareClusterNamespace(), cfg.tenantKubeconfigSecret)
	if err != nil {
		return nil, fmt.Errorf("extract tenant kubeconfig: %w", err)
	}
	clients, err := utils.NewClusterClientsFromBytes(kubeconfig)
	if err != nil {
		return nil, fmt.Errorf("create tenant client: %w", err)
	}
	return clients.Client, nil
}

// ztAssistedFlowHardwareDiagnostics prints the real objects involved in the
// hardware flow. Secret data is deliberately never read or printed.
func ztAssistedFlowHardwareDiagnostics(ctx context.Context, c client.Client, cfg ztAssistedFlowHardwareConfig) {
	dpfNamespace := ztAssistedFlowHardwareDPFNamespace()
	GinkgoWriter.Printf("\n--- ZT assisted flow hardware diagnostics ---\n")

	if bmh, err := ztAssistedFlowHardwareBMH(ctx, c, cfg); err != nil {
		GinkgoWriter.Printf("BareMetalHost: %v\n", err)
	} else {
		ztAssistedFlowHardwareDump("BareMetalHost", bmh)
	}

	hfc := &unstructured.Unstructured{}
	hfc.SetGroupVersionKind(ztAssistedFlowHardwareHFCGVK)
	if err := c.Get(ctx, client.ObjectKey{Namespace: cfg.bmhNamespace, Name: cfg.bmhName}, hfc); err != nil {
		GinkgoWriter.Printf("HostFirmwareComponents %s/%s: %v\n", cfg.bmhNamespace, cfg.bmhName, err)
	} else {
		ztAssistedFlowHardwareDump("HostFirmwareComponents", hfc)
	}

	dpuDevice := &provisioningv1.DPUDevice{}
	if err := c.Get(ctx, client.ObjectKey{Namespace: dpfNamespace, Name: cfg.dpuDevice}, dpuDevice); err != nil {
		GinkgoWriter.Printf("DPUDevice %s/%s: %v\n", dpfNamespace, cfg.dpuDevice, err)
	} else {
		ztAssistedFlowHardwareDump("DPUDevice", dpuDevice)
	}

	dpuNode := &provisioningv1.DPUNode{}
	if err := c.Get(ctx, client.ObjectKey{Namespace: dpfNamespace, Name: cfg.dpuNode}, dpuNode); err != nil {
		GinkgoWriter.Printf("DPUNode %s/%s: %v\n", dpfNamespace, cfg.dpuNode, err)
	} else {
		ztAssistedFlowHardwareDump("DPUNode", dpuNode)
	}

	if dpu, err := ztAssistedFlowHardwareDPU(ctx, c, cfg); err != nil {
		GinkgoWriter.Printf("DPU: %v\n", err)
	} else {
		ztAssistedFlowHardwareDump("DPU", dpu)
	}

	maintenance := &provisioningv1.DPUNodeMaintenance{}
	maintenanceName := fmt.Sprintf("%s-hold", cfg.dpuNode)
	if err := c.Get(ctx, client.ObjectKey{Namespace: dpfNamespace, Name: maintenanceName}, maintenance); err != nil {
		GinkgoWriter.Printf("DPUNodeMaintenance %s/%s: %v\n", dpfNamespace, maintenanceName, err)
	} else {
		ztAssistedFlowHardwareDump("DPUNodeMaintenance", maintenance)
	}

	if mapping, err := ztAssistedFlowHardwareMapping(ctx, c, cfg); err != nil {
		GinkgoWriter.Printf("DPUHostMapping: %v\n", err)
	} else {
		ztAssistedFlowHardwareDump("DPUHostMapping", mapping)
	}

	agents, err := ztAssistedFlowHardwareAgentList(ctx, c, cfg)
	if err != nil {
		GinkgoWriter.Printf("Agents: %v\n", err)
	} else {
		GinkgoWriter.Printf("Agents for BareMetalHost %s/%s: %d\n", cfg.bmhNamespace, cfg.bmhName, len(agents))
		for i := range agents {
			agent := &agents[i]
			ztAssistedFlowHardwareDump("Agent", agent)
			if machine, err := ztAssistedFlowHardwareMachine(ctx, c, cfg, agent); err != nil {
				GinkgoWriter.Printf("Machine for Agent %s/%s: %v\n", agent.GetNamespace(), agent.GetName(), err)
			} else {
				ztAssistedFlowHardwareDump("Machine", machine)
			}
		}
	}

	ztAssistedFlowHardwareRecentEvents(ctx, c, []string{cfg.bmhNamespace, dpfNamespace, cfg.tenantNamespace})
	GinkgoWriter.Printf("--- end ZT assisted flow hardware diagnostics ---\n\n")
}

func ztAssistedFlowHardwareDump(label string, obj client.Object) {
	obj.SetManagedFields(nil)
	data, err := json.MarshalIndent(obj, "", "  ")
	if err != nil {
		GinkgoWriter.Printf("%s: failed to render: %v\n", label, err)
		return
	}
	GinkgoWriter.Printf("%s:\n%s\n", label, string(data))
}

func ztAssistedFlowHardwareEventTime(event corev1.Event) time.Time {
	switch {
	case !event.LastTimestamp.IsZero():
		return event.LastTimestamp.Time
	case !event.EventTime.IsZero():
		return event.EventTime.Time
	case !event.FirstTimestamp.IsZero():
		return event.FirstTimestamp.Time
	default:
		return event.CreationTimestamp.Time
	}
}

// ztAssistedFlowHardwareRecentEvents prints a bounded, newest-first event
// summary for the namespaces involved in the flow.
func ztAssistedFlowHardwareRecentEvents(ctx context.Context, c client.Client, namespaces []string) {
	seen := make(map[string]bool, len(namespaces))
	var events []corev1.Event
	for _, namespace := range namespaces {
		if namespace == "" || seen[namespace] {
			continue
		}
		seen[namespace] = true
		eventList := &corev1.EventList{}
		// Do not limit before sorting, or the newest events may be omitted.
		if err := c.List(ctx, eventList, client.InNamespace(namespace)); err != nil {
			GinkgoWriter.Printf("Events in %s: %v\n", namespace, err)
			continue
		}
		events = append(events, eventList.Items...)
	}

	sort.Slice(events, func(i, j int) bool {
		return ztAssistedFlowHardwareEventTime(events[i]).After(ztAssistedFlowHardwareEventTime(events[j]))
	})
	if len(events) > 30 {
		events = events[:30]
	}
	GinkgoWriter.Printf("Recent events (%d shown):\n", len(events))
	for _, event := range events {
		GinkgoWriter.Printf("  %s %s %s/%s %s: %s\n",
			ztAssistedFlowHardwareEventTime(event).Format(time.RFC3339),
			event.Type,
			event.InvolvedObject.Kind,
			event.InvolvedObject.Name,
			event.Reason,
			event.Message,
		)
	}
}
