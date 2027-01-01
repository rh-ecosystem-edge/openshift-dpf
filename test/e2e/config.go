package e2e

import (
	"bufio"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

type TestConfig struct {
	EnvFile              string
	Kubeconfig           string
	HostedClusterName    string
	ClustersNamespace    string
	DPFNamespace         string
	WorkloadNamespace    string
	DPUClusterName       string
	DPUDeploymentName    string
	UpgradeReleaseImage  string
	NewBFBURL            string
	NewBFBFileName       string
	NewBFBVersionsBSP    string
	NewBFBVersionsDOCA   string
	NewBFBVersionsUEFI   string
	NewBFBVersionsATF    string
	UpgradeMachineOSURL  string
	PingCount            int
	PingHBNToHBN         bool
	WorkerCount          int
	ExternalRouterIP     string
	ClusterHealthTimeout time.Duration
}

type ztAssistedFlowHardwareConfig struct {
	enabled                bool
	bmhNamespace           string
	bmhName                string
	dpuDevice              string
	dpuNode                string
	expectedSerial         string
	infraEnv               string
	tenantNamespace        string
	tenantCluster          string
	tenantKubeconfigSecret string
	allowReprovision       bool
	timeout                time.Duration
	interval               time.Duration
}

var cfg TestConfig

func init() {
	flag.StringVar(&cfg.EnvFile, "env-file", ".env.test", "path to env file (KEY=VALUE format) with test configuration")
}

// LoadConfig loads the env file pointed to by cfg.EnvFile and populates cfg from env vars.
// Must be called after flag.Parse() runs — i.e., at the start of BeforeSuite.
func LoadConfig() error {
	if err := loadEnvFile(cfg.EnvFile); err != nil {
		return err
	}
	cfg.Kubeconfig = os.Getenv("KUBECONFIG")
	if cfg.Kubeconfig == "" {
		return fmt.Errorf("KUBECONFIG must be set in %q or the process environment", cfg.EnvFile)
	}
	cfg.HostedClusterName = envOrDefault("HOSTED_CLUSTER_NAME", "doca")
	cfg.ClustersNamespace = envOrDefault("CLUSTERS_NAMESPACE", "clusters")
	cfg.DPFNamespace = envOrDefault("DPF_NAMESPACE", "dpf-operator-system")
	cfg.WorkloadNamespace = envOrDefault("SANITY_TESTS_WORKLOAD_NAMESPACE", "workload")
	cfg.DPUClusterName = envOrDefault("DPU_CLUSTER_NAME", "doca")
	cfg.DPUDeploymentName = envOrDefault("DPU_DEPLOYMENT_NAME", "dpudeployment")
	cfg.UpgradeReleaseImage = envOrDefault("UPGRADE_RELEASE_IMAGE", "")
	cfg.NewBFBURL = envOrDefault("NEW_BFB_URL", "")
	cfg.NewBFBFileName = envOrDefault("NEW_BFB_FILENAME", "")
	cfg.NewBFBVersionsBSP = envOrDefault("NEW_BFB_BSP", "")
	cfg.NewBFBVersionsDOCA = envOrDefault("NEW_BFB_DOCA", "")
	cfg.NewBFBVersionsUEFI = envOrDefault("NEW_BFB_UEFI", "")
	cfg.NewBFBVersionsATF = envOrDefault("NEW_BFB_ATF", "")
	cfg.UpgradeMachineOSURL = envOrDefault("UPGRADE_MACHINE_OS_URL", "")
	cfg.PingCount = envOrDefaultInt("SANITY_TESTS_PING_COUNT", 20)
	cfg.PingHBNToHBN = envOrDefaultBool("SANITY_TESTS_PING_HBN_TO_HBN_PODS", false)
	cfg.WorkerCount = envOrDefaultInt("WORKER_COUNT", 0)
	cfg.ExternalRouterIP = envOrDefault("EXTERNAL_ROUTER_IP", "")

	clusterHealthTimeout, err := parsePositiveDuration(
		"CLUSTER_HEALTH_TIMEOUT",
		envOrDefault("CLUSTER_HEALTH_TIMEOUT", "30m"),
	)
	if err != nil {
		return err
	}
	cfg.ClusterHealthTimeout = clusterHealthTimeout
	return nil
}

func loadZTAssistedFlowHardwareConfig() (ztAssistedFlowHardwareConfig, error) {
	cfg := ztAssistedFlowHardwareConfig{
		enabled:          envOrDefaultBool("ZT_ASSISTED_FLOW_HARDWARE_ENABLED", false),
		bmhNamespace:     envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_BMH_NAMESPACE", ""),
		bmhName:          envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_BMH_NAME", ""),
		dpuDevice:        envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_DPU_DEVICE", ""),
		dpuNode:          envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_DPU_NODE", ""),
		expectedSerial:   envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_EXPECTED_SERIAL", ""),
		infraEnv:         envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_INFRA_ENV", ""),
		tenantNamespace:  envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_TENANT_CLUSTER_NAMESPACE", ""),
		tenantCluster:    envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_TENANT_CLUSTER_NAME", ""),
		allowReprovision: envOrDefaultBool("ZT_ASSISTED_FLOW_HARDWARE_ALLOW_REPROVISION", false),
	}
	cfg.tenantKubeconfigSecret = envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_TENANT_KUBECONFIG_SECRET", "")
	if cfg.tenantKubeconfigSecret == "" && cfg.tenantCluster != "" {
		cfg.tenantKubeconfigSecret = cfg.tenantCluster + "-admin-kubeconfig"
	}
	if !cfg.enabled {
		return cfg, nil
	}
	var err error
	cfg.timeout, err = parsePositiveDuration("ZT_ASSISTED_FLOW_HARDWARE_TIMEOUT", envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_TIMEOUT", "45m"))
	if err != nil {
		return cfg, err
	}
	cfg.interval, err = parsePositiveDuration("ZT_ASSISTED_FLOW_HARDWARE_INTERVAL", envOrDefault("ZT_ASSISTED_FLOW_HARDWARE_INTERVAL", "10s"))
	if err != nil {
		return cfg, err
	}
	return cfg, nil
}

func validateZTAssistedFlowHardwareConfig(cfg ztAssistedFlowHardwareConfig) error {
	if !cfg.enabled {
		return nil
	}

	required := []struct {
		key   string
		value string
	}{
		{"ZT_ASSISTED_FLOW_HARDWARE_BMH_NAMESPACE", cfg.bmhNamespace},
		{"ZT_ASSISTED_FLOW_HARDWARE_BMH_NAME", cfg.bmhName},
		{"ZT_ASSISTED_FLOW_HARDWARE_DPU_DEVICE", cfg.dpuDevice},
		{"ZT_ASSISTED_FLOW_HARDWARE_DPU_NODE", cfg.dpuNode},
		{"ZT_ASSISTED_FLOW_HARDWARE_EXPECTED_SERIAL", cfg.expectedSerial},
		{"ZT_ASSISTED_FLOW_HARDWARE_INFRA_ENV", cfg.infraEnv},
		{"ZT_ASSISTED_FLOW_HARDWARE_TENANT_CLUSTER_NAMESPACE", cfg.tenantNamespace},
		{"ZT_ASSISTED_FLOW_HARDWARE_TENANT_CLUSTER_NAME", cfg.tenantCluster},
	}
	for _, field := range required {
		if field.value == "" {
			return fmt.Errorf("%s must be set when ZT_ASSISTED_FLOW_HARDWARE_ENABLED=true", field.key)
		}
	}
	return nil
}

func parsePositiveDuration(key, value string) (time.Duration, error) {
	duration, err := time.ParseDuration(value)
	if err != nil {
		return 0, fmt.Errorf("%s must be a valid Go duration (for example 30m or 1h): %w", key, err)
	}
	if duration <= 0 {
		return 0, fmt.Errorf("%s must be greater than zero, got %q", key, value)
	}
	return duration, nil
}

// loadEnvFile reads a KEY=VALUE file and calls os.Setenv for each entry.
// Lines starting with '#' and blank lines are ignored.
// A missing file is not an error — returns nil.
func loadEnvFile(path string) error {
	f, err := os.Open(path)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("opening env file %q: %w", path, err)
	}
	defer f.Close()

	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		idx := strings.IndexByte(line, '=')
		if idx < 0 {
			continue
		}
		key := strings.TrimSpace(line[:idx])
		value := strings.TrimSpace(line[idx+1:])
		if key != "" {
			if err := os.Setenv(key, value); err != nil {
				return fmt.Errorf("setting %q: %w", key, err)
			}
		}
	}
	return scanner.Err()
}

func envOrDefault(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func envOrDefaultInt(key string, fallback int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return fallback
}

func envOrDefaultBool(key string, fallback bool) bool {
	if v := os.Getenv(key); v != "" {
		if b, err := strconv.ParseBool(v); err == nil {
			return b
		}
	}
	return fallback
}
