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
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

const templatePath = "templates/cluster-template-windows-calico-vm.yaml"
const maxFileCharacters = 10240

var scripts = []string{"windows-kubelet.ps1", "windows-calico-network.ps1", "windows-calico.ps1"}

func generate(template []byte, sources map[string][]byte) ([]byte, error) {
	text := string(template)
	lines := "\n" + text
	if strings.Count(lines, "\n          # BEGIN ") != len(scripts) || strings.Count(lines, "\n          # END ") != len(scripts) {
		return nil, fmt.Errorf("unexpected number of bootstrap markers")
	}
	last := 0
	var output strings.Builder
	for _, name := range scripts {
		begin := "          # BEGIN " + name + "\n"
		end := "          # END " + name + "\n"
		if strings.Count(lines, "\n"+begin) != 1 || strings.Count(lines, "\n"+end) != 1 {
			return nil, fmt.Errorf("missing or duplicate markers for %s", name)
		}
		start := strings.Index(lines, "\n"+begin)
		finish := strings.Index(lines, "\n"+end)
		if start < last || finish < start+len(begin) {
			return nil, fmt.Errorf("misordered markers for %s", name)
		}
		region := text[start+len(begin) : finish]
		if !strings.HasPrefix(region, "          content: |2\n") {
			return nil, fmt.Errorf("invalid content field for %s", name)
		}
		for _, line := range strings.Split(strings.TrimPrefix(region, "          content: |2\n"), "\n") {
			if line != "" && !strings.HasPrefix(line, "            ") {
				return nil, fmt.Errorf("invalid content indentation for %s", name)
			}
		}
		source, ok := sources[name]
		if !ok || len(source) == 0 || source[len(source)-1] != '\n' || bytes.HasSuffix(source, []byte("\n\n")) {
			return nil, fmt.Errorf("%s must be nonempty with one final newline", name)
		}
		// Cloudbase-Init writes the script without a BOM. Windows PowerShell 5.1 reads it using the system code page.
		if bytes.IndexFunc(source, func(r rune) bool { return r != '\n' && r != '\t' && (r < ' ' || r > '~') }) >= 0 {
			return nil, fmt.Errorf("%s must use ASCII text and LF line endings", name)
		}
		if len(source) > maxFileCharacters {
			return nil, fmt.Errorf("%s exceeds %d characters", name, maxFileCharacters)
		}
		output.WriteString(text[last : start+len(begin)])
		output.WriteString("          content: |2\n")
		for _, line := range strings.SplitAfter(string(source), "\n") {
			if line == "" {
				continue
			}
			if line != "\n" {
				output.WriteString("            ")
			}
			output.WriteString(line)
		}
		output.WriteString(end)
		last = finish + len(end)
	}
	output.WriteString(text[last:])
	return []byte(output.String()), nil
}

func atomicWrite(path string, content io.Reader) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(filepath.Dir(path), ".windows-bootstrap-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if err := file.Chmod(info.Mode().Perm()); err != nil {
		return err
	}
	if _, err := io.Copy(file, content); err != nil {
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

func run(check bool) error {
	template, err := os.ReadFile(templatePath)
	if err != nil {
		return err
	}
	sources := make(map[string][]byte, len(scripts))
	for _, name := range scripts {
		sources[name], err = os.ReadFile(filepath.Join("templates/windows", name))
		if err != nil {
			return err
		}
	}
	generated, err := generate(template, sources)
	if err != nil {
		return err
	}
	if check {
		if !bytes.Equal(template, generated) {
			return fmt.Errorf("%s is out of date; run make generate-windows-template", templatePath)
		}
		return nil
	}
	return atomicWrite(templatePath, bytes.NewReader(generated))
}

func main() {
	check := flag.Bool("check", false, "check that the generated template is current")
	flag.Parse()
	if err := run(*check); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
