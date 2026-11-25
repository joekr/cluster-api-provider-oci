/*
Copyright (c) 2026, Oracle and/or its affiliates.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package main

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/iotest"
	"unicode/utf8"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/cluster-api/cmd/clusterctl/client/yamlprocessor"
	utilyaml "sigs.k8s.io/cluster-api/util/yaml"
)

func readCandidate(t *testing.T) ([]byte, map[string][]byte) {
	t.Helper()
	root := filepath.Join("..", "..")
	template, err := os.ReadFile(filepath.Join(root, templatePath))
	if err != nil {
		t.Fatal(err)
	}
	sources := make(map[string][]byte, len(scripts))
	for _, name := range scripts {
		sources[name], err = os.ReadFile(filepath.Join(root, "templates/windows", name))
		if err != nil {
			t.Fatal(err)
		}
	}
	return template, sources
}

func TestTrackedTemplateAndRenderedScripts(t *testing.T) {
	template, sources := readCandidate(t)
	generated, err := generate(template, sources)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(generated, template) {
		t.Fatal("tracked template is out of date")
	}
	for _, peerCIDRs := range []string{"", "10.0.0.0/29,10.0.128.0/24"} {
		t.Run(fmt.Sprintf("peerCIDRs=%s", peerCIDRs), func(t *testing.T) {
			variables := func(name string) (string, error) {
				if name == "WINDOWS_CALICO_VXLAN_PEER_CIDRS" {
					return peerCIDRs, nil
				}
				return "1", nil
			}
			processor := yamlprocessor.NewSimpleProcessor()
			rendered, err := processor.Process(template, variables)
			if err != nil {
				t.Fatal(err)
			}
			objects, err := utilyaml.ToUnstructured(rendered)
			if err != nil {
				t.Fatal(err)
			}
			found := false
			for _, object := range objects {
				if object.GetKind() != "KubeadmConfigTemplate" {
					continue
				}
				if found {
					t.Fatal("multiple KubeadmConfigTemplates")
				}
				found = true
				files, ok, err := unstructured.NestedSlice(object.Object, "spec", "template", "spec", "files")
				if err != nil || !ok || len(files) != len(scripts) {
					t.Fatalf("bootstrap files: %v, %v, %d", ok, err, len(files))
				}
				for i, item := range files {
					entry, ok := item.(map[string]interface{})
					if !ok {
						t.Fatalf("invalid file: %v", item)
					}
					if entry["path"] != `C:\Program Files\CAPOCI\`+scripts[i] {
						t.Fatalf("unexpected path: %v", entry["path"])
					}
					content, ok := entry["content"].(string)
					if !ok {
						t.Fatalf("invalid content: %v", entry["content"])
					}
					expected, err := processor.Process(sources[scripts[i]], variables)
					if err != nil {
						t.Fatal(err)
					}
					if content != string(expected) {
						t.Errorf("rendered %s differs from its source", scripts[i])
					}
					if n := utf8.RuneCountInString(content); n > maxFileCharacters {
						t.Errorf("%s has %d characters", scripts[i], n)
					}
				}
			}
			if !found {
				t.Fatal("missing KubeadmConfigTemplate")
			}
		})
	}
}

func TestGenerateDriftAndIdempotence(t *testing.T) {
	template, sources := readCandidate(t)
	sources[scripts[0]] = append(sources[scripts[0]], []byte("Write-Output 'changed'\n")...)
	generated, err := generate(template, sources)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Equal(template, generated) {
		t.Fatal("source change did not produce template drift")
	}
	regenerated, err := generate(generated, sources)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(generated, regenerated) {
		t.Fatal("generation is not idempotent")
	}
}

func TestIndentedFirstLineAndMarkerLikeComment(t *testing.T) {
	template, sources := readCandidate(t)
	sources[scripts[0]] = []byte("  Write-Output 'indented'\n# BEGIN setup\n")
	generated, err := generate(template, sources)
	if err != nil {
		t.Fatal(err)
	}
	regenerated, err := generate(generated, sources)
	if err != nil || !bytes.Equal(generated, regenerated) {
		t.Fatalf("generation is not idempotent: %v", err)
	}
	rendered, err := yamlprocessor.NewSimpleProcessor().Process(generated, func(string) (string, error) { return "1", nil })
	if err != nil {
		t.Fatal(err)
	}
	objects, err := utilyaml.ToUnstructured(rendered)
	if err != nil {
		t.Fatal(err)
	}
	for _, object := range objects {
		if object.GetKind() != "KubeadmConfigTemplate" {
			continue
		}
		files, ok, err := unstructured.NestedSlice(object.Object, "spec", "template", "spec", "files")
		if err != nil || !ok || len(files) == 0 {
			t.Fatalf("bootstrap files: %v, %v", ok, err)
		}
		content := files[0].(map[string]interface{})["content"]
		if content != string(sources[scripts[0]]) {
			t.Fatalf("rendered script = %q", content)
		}
		return
	}
	t.Fatal("missing KubeadmConfigTemplate")
}

func TestGenerateValidation(t *testing.T) {
	template, original := readCandidate(t)
	tests := []struct {
		name      string
		template  []byte
		source    []byte
		wantError bool
	}{
		{"limit", template, []byte(strings.Repeat("a", maxFileCharacters-1) + "\n"), false},
		{"unicode limit", template, []byte(strings.Repeat("界", maxFileCharacters-1) + "\n"), false},
		{"oversize", template, []byte(strings.Repeat("a", maxFileCharacters) + "\n"), true},
		{"unicode oversize", template, []byte(strings.Repeat("界", maxFileCharacters) + "\n"), true},
		{"BOM", template, []byte("\xef\xbb\xbfline\n"), true},
		{"CRLF", template, []byte("line\r\n"), true},
		{"invalid UTF-8", template, []byte{0xff, '\n'}, true},
		{"missing final newline", template, []byte("line"), true},
		{"missing marker", bytes.Replace(template, []byte("# END windows-kubelet.ps1"), []byte("# MISSING windows-kubelet.ps1"), 1), original[scripts[0]], true},
		{"duplicate marker", append(append([]byte{}, template...), []byte("          # BEGIN windows-kubelet.ps1\n")...), original[scripts[0]], true},
		{"misplaced end marker", bytes.Replace(template, []byte("          # END windows-kubelet.ps1\n"), []byte(""), 1), original[scripts[0]], true},
		{"invalid field", bytes.Replace(template, []byte("          content: |2\n"), []byte("          content: >\n"), 1), original[scripts[0]], true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			sources := make(map[string][]byte, len(original))
			for k, v := range original {
				sources[k] = v
			}
			sources[scripts[0]] = tt.source
			_, err := generate(tt.template, sources)
			if (err != nil) != tt.wantError {
				t.Fatalf("error = %v, want error %v", err, tt.wantError)
			}
		})
	}
}

func TestAtomicWrite(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "template.yaml")
	original := []byte("manual content outside generator markers\n")
	if err := os.WriteFile(path, original, 0600); err != nil {
		t.Fatal(err)
	}
	failure := fmt.Errorf("partial read")
	if err := atomicWrite(path, io.MultiReader(strings.NewReader("partial"), iotest.ErrReader(failure))); err != failure {
		t.Fatalf("error = %v, want %v", err, failure)
	}
	got, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(got, original) {
		t.Fatalf("original content = %q, error = %v", got, err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("directory entries = %v, error = %v", entries, err)
	}
	if err := atomicWrite(path, strings.NewReader("updated\n")); err != nil {
		t.Fatal(err)
	}
	got, err = os.ReadFile(path)
	if err != nil || string(got) != "updated\n" {
		t.Fatalf("updated content = %q, error = %v", got, err)
	}
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("updated permissions = %v, error = %v", info, err)
	}
}
