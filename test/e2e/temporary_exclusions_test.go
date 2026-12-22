package e2e

import (
	"strings"
	"testing"

	"github.com/onsi/ginkgo/v2/types"
)

// Remove each entry when its Jira bug is closed.
var temporaryFullSuiteExclusions = []struct {
	label string
	issue string
}{
	{"update-ovn-dpuservice", "NVIDIA-1904"},
	{"installation-mixed-workers", "NVIDIA-1906"},
	{"resiliency-control-plane-cordon-drain", "NVIDIA-1902"},
	{"update-dpuserviceipam", "NVIDIA-1903"},
	{"mtu-controlplane", "NVIDIA-1905"},
}

func temporaryFullSuiteFilter(t *testing.T, preview types.Report) string {
	t.Helper()
	labels := make(map[string]bool)
	for _, spec := range preview.SpecReports.WithLeafNodeType(types.NodeTypeIt) {
		for _, label := range spec.Labels() {
			labels[label] = true
		}
	}

	var filters []string
	for _, exclusion := range temporaryFullSuiteExclusions {
		url := "https://redhat.atlassian.net/browse/" + exclusion.issue
		if !labels[exclusion.label] {
			t.Logf("WARNING: Ginkgo label %q is missing. Skipping this exclusion (%s).", exclusion.label, url)
			continue
		}
		t.Logf("Excluding Ginkgo label %q from the full suite (%s).", exclusion.label, url)
		filters = append(filters, "!"+exclusion.label)
	}
	return strings.Join(filters, " && ")
}
