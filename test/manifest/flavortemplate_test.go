package manifest

import (
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"text/template"

	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
)

const zeroTrustManifests = "../../manifests/post-installation/zero-trust"

func readManifest(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(zeroTrustManifests, name))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func renderFlavorTemplate(t *testing.T, values map[string]interface{}) map[string]interface{} {
	t.Helper()
	var tmpl struct {
		Spec struct {
			Template string `json:"template"`
		} `json:"spec"`
	}
	if err := utilyaml.Unmarshal(readManifest(t, "dpuflavortemplate.yaml"), &tmpl); err != nil {
		t.Fatalf("parse DPUFlavorTemplate: %v", err)
	}

	parsed, err := template.New("flavor").Option("missingkey=error").Parse(tmpl.Spec.Template)
	if err != nil {
		t.Fatalf("parse template body: %v", err)
	}
	var out bytes.Buffer
	if err := parsed.Execute(&out, values); err != nil {
		t.Fatalf("render template: %v", err)
	}

	rendered := map[string]interface{}{}
	if err := utilyaml.Unmarshal(out.Bytes(), &rendered); err != nil {
		t.Fatalf("parse rendered DPUFlavor: %v", err)
	}
	return rendered
}

func loadDPUFlavor(t *testing.T) map[string]interface{} {
	t.Helper()
	flavor := map[string]interface{}{}
	if err := utilyaml.Unmarshal(readManifest(t, "dpuflavor.yaml"), &flavor); err != nil {
		t.Fatalf("parse DPUFlavor: %v", err)
	}
	return flavor
}

func annotations(t *testing.T, object map[string]interface{}) map[string]interface{} {
	t.Helper()
	metadata, ok := object["metadata"].(map[string]interface{})
	if !ok {
		t.Fatal("object has no metadata")
	}
	result, _ := metadata["annotations"].(map[string]interface{})
	return result
}

func configFiles(t *testing.T, object map[string]interface{}) []interface{} {
	t.Helper()
	spec, ok := object["spec"].(map[string]interface{})
	if !ok {
		t.Fatal("object has no spec")
	}
	files, _ := spec["configFiles"].([]interface{})
	return files
}

func withoutOOBConfigFile(files []interface{}) []interface{} {
	result := make([]interface{}, 0, len(files))
	for _, file := range files {
		entry, ok := file.(map[string]interface{})
		if ok && entry["path"] == "/etc/NetworkManager/system-connections/oob_net0.nmconnection" {
			continue
		}
		result = append(result, file)
	}
	return result
}

func TestZeroTrustFlavorTemplateMatchesDPUFlavor(t *testing.T) {
	rendered := renderFlavorTemplate(t, map[string]interface{}{})
	expected := loadDPUFlavor(t)

	if !reflect.DeepEqual(rendered["spec"], expected["spec"]) {
		t.Fatal("rendered DPUFlavor spec differs from dpuflavor.yaml")
	}
	if !reflect.DeepEqual(annotations(t, rendered), annotations(t, expected)) {
		t.Fatal("rendered DPUFlavor annotations differ from dpuflavor.yaml")
	}
}

func TestZeroTrustFlavorTemplateAddsOnlyStaticOOB(t *testing.T) {
	values := map[string]interface{}{
		"oobNetwork": map[string]interface{}{
			"static": map[string]interface{}{
				"ip":           "192.0.2.150",
				"prefixLength": 24,
				"gateway":      "192.0.2.1",
				"nameservers": map[string]interface{}{
					"addresses": []interface{}{"192.0.2.53"},
				},
			},
		},
	}
	rendered := renderFlavorTemplate(t, values)
	expected := loadDPUFlavor(t)
	renderedFiles := configFiles(t, rendered)
	expectedFiles := configFiles(t, expected)

	if len(renderedFiles) != len(expectedFiles)+1 {
		t.Fatalf("rendered configFiles = %d, want %d", len(renderedFiles), len(expectedFiles)+1)
	}
	var oob map[string]interface{}
	for _, file := range renderedFiles {
		entry := file.(map[string]interface{})
		if entry["path"] == "/etc/NetworkManager/system-connections/oob_net0.nmconnection" {
			oob = entry
		}
	}
	if oob == nil {
		t.Fatal("static OOB configFile was not rendered")
	}
	raw, _ := oob["raw"].(string)
	for _, want := range []string{
		"address1=192.0.2.150/24,192.0.2.1",
		"dns=192.0.2.53;",
		"method=disabled",
	} {
		if !strings.Contains(raw, want) {
			t.Fatalf("OOB keyfile does not contain %q:\n%s", want, raw)
		}
	}

	rendered["spec"].(map[string]interface{})["configFiles"] = withoutOOBConfigFile(renderedFiles)
	if !reflect.DeepEqual(rendered["spec"], expected["spec"]) {
		t.Fatal("static values changed fields outside the OOB configFile")
	}
}