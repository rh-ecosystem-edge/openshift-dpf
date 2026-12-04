package e2e

import (
	"context"
	"fmt"

	dpuservicev1 "github.com/nvidia/doca-platform/api/dpuservice/v1alpha1"

	"sigs.k8s.io/controller-runtime/pkg/client"
)

// ipamNetworkConfig is the network-mode (per-node gateway) view of a
// DPUServiceIPAM. DPF 26.11 stores it under spec.network and keeps the
// deprecated spec.ipv4Network alias; both use the same Network type.
type ipamNetworkConfig struct {
	// deprecated is true when the configuration lives in spec.ipv4Network.
	deprecated   bool
	network      string
	gatewayIndex *int32
	prefixSize   int32
}

// getDPUServiceIPAM reads a DPUServiceIPAM from the management cluster.
func getDPUServiceIPAM(ctx context.Context, c client.Client, namespace, name string) (*dpuservicev1.DPUServiceIPAM, error) {
	ipam := &dpuservicev1.DPUServiceIPAM{}
	if err := c.Get(ctx, client.ObjectKey{Namespace: namespace, Name: name}, ipam); err != nil {
		return nil, fmt.Errorf("getting DPUServiceIPAM %s/%s: %w", namespace, name, err)
	}
	return ipam, nil
}

// ipamNetworkConfigFor extracts the network-mode configuration, preferring the
// current spec.network field over the deprecated spec.ipv4Network alias.
func ipamNetworkConfigFor(ipam *dpuservicev1.DPUServiceIPAM) (ipamNetworkConfig, error) {
	if network := ipam.Spec.Network; network != nil {
		return ipamNetworkConfig{
			network:      network.Network,
			gatewayIndex: network.GatewayIndex,
			prefixSize:   network.PrefixSize,
		}, nil
	}
	if network := ipam.Spec.IPV4Network; network != nil {
		return ipamNetworkConfig{
			deprecated:   true,
			network:      network.Network,
			gatewayIndex: network.GatewayIndex,
			prefixSize:   network.PrefixSize,
		}, nil
	}
	return ipamNetworkConfig{}, fmt.Errorf(
		"DPUServiceIPAM %s uses neither spec.network nor the deprecated spec.ipv4Network", ipam.Name)
}

// patchIPAMNetworkGatewayIndex updates gatewayIndex in the field the live
// object uses, leaving the rest of the spec untouched.
func patchIPAMNetworkGatewayIndex(ctx context.Context, c client.Client, ipam *dpuservicev1.DPUServiceIPAM,
	config ipamNetworkConfig, gatewayIndex int32) error {
	patch := client.MergeFrom(ipam.DeepCopy())
	if config.deprecated {
		if ipam.Spec.IPV4Network == nil {
			return fmt.Errorf("DPUServiceIPAM %s no longer uses spec.ipv4Network", ipam.Name)
		}
		ipam.Spec.IPV4Network.GatewayIndex = &gatewayIndex
	} else {
		if ipam.Spec.Network == nil {
			return fmt.Errorf("DPUServiceIPAM %s no longer uses spec.network", ipam.Name)
		}
		ipam.Spec.Network.GatewayIndex = &gatewayIndex
	}
	if err := c.Patch(ctx, ipam, patch); err != nil {
		return fmt.Errorf("patching gatewayIndex of DPUServiceIPAM %s: %w", ipam.Name, err)
	}
	return nil
}
