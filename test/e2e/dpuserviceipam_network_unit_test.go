package e2e

import (
	"testing"

	dpuservicev1 "github.com/nvidia/doca-platform/api/dpuservice/v1alpha1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

func TestIPAMNetworkConfig(t *testing.T) {
	tests := []struct {
		name        string
		spec        dpuservicev1.DPUServiceIPAMSpec
		wantDeprec  bool
		wantNetwork string
		wantGateway *int32
		wantPrefix  int32
		wantErr     bool
	}{
		{
			name:        "spec.network layout",
			spec:        dpuservicev1.DPUServiceIPAMSpec{Network: &dpuservicev1.Network{Network: "10.0.0.0/24", GatewayIndex: int32Ptr(3), PrefixSize: 29}},
			wantNetwork: "10.0.0.0/24",
			wantGateway: int32Ptr(3),
			wantPrefix:  29,
		},
		{
			name:        "deprecated ipv4Network layout",
			spec:        dpuservicev1.DPUServiceIPAMSpec{IPV4Network: &dpuservicev1.Network{Network: "10.0.0.0/24", GatewayIndex: int32Ptr(2), PrefixSize: 29}},
			wantDeprec:  true,
			wantNetwork: "10.0.0.0/24",
			wantGateway: int32Ptr(2),
			wantPrefix:  29,
		},
		{
			name:        "no gateway index",
			spec:        dpuservicev1.DPUServiceIPAMSpec{Network: &dpuservicev1.Network{Network: "10.0.0.0/31", PrefixSize: 31}},
			wantNetwork: "10.0.0.0/31",
			wantPrefix:  31,
		},
		{
			name:    "subnet layout is not network-mode",
			spec:    dpuservicev1.DPUServiceIPAMSpec{Subnet: &dpuservicev1.Subnet{Subnet: "192.168.0.0/20"}},
			wantErr: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ipam := newIPAM("pool1", tt.spec)
			config, err := ipamNetworkConfigFor(&ipam)
			if tt.wantErr {
				if err == nil {
					t.Fatalf("expected an error, got %#v", config)
				}
				return
			}
			if err != nil {
				t.Fatalf("parsing network config: %v", err)
			}
			if config.deprecated != tt.wantDeprec || config.network != tt.wantNetwork || config.prefixSize != tt.wantPrefix {
				t.Fatalf("unexpected network config: %#v", config)
			}
			if tt.wantGateway == nil {
				if config.gatewayIndex != nil {
					t.Fatalf("expected no gatewayIndex, got %d", *config.gatewayIndex)
				}
				return
			}
			if config.gatewayIndex == nil || *config.gatewayIndex != *tt.wantGateway {
				t.Fatalf("unexpected gatewayIndex: %#v", config.gatewayIndex)
			}
		})
	}
}

func int32Ptr(value int32) *int32 {
	return &value
}

func newIPAM(name string, spec dpuservicev1.DPUServiceIPAMSpec) dpuservicev1.DPUServiceIPAM {
	return dpuservicev1.DPUServiceIPAM{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "dpf-operator-system"},
		Spec:       spec,
	}
}
