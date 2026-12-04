package config

import (
	"os"
	"reflect"
	"strings"
	"testing"
)

func scalarSections(t reflect.Type, prefix string, out *[]string) {
	scalar := false
	for i := 0; i < t.NumField(); i++ {
		f := t.Field(i)
		name := f.Tag.Get("toml")
		if name == "" || name == "-" {
			continue
		}
		switch f.Type.Kind() {
		case reflect.Struct:
			scalarSections(f.Type, join(prefix, name), out)
		case reflect.Map:
		default:
			scalar = true
		}
	}
	if scalar && prefix != "" {
		*out = append(*out, prefix)
	}
}

func join(prefix, name string) string {
	if prefix == "" {
		return name
	}
	return prefix + "." + name
}

func TestExampleDocumentsEverySection(t *testing.T) {
	data, err := os.ReadFile("../../config.toml.example")
	if err != nil {
		t.Fatal(err)
	}
	var sections []string
	scalarSections(reflect.TypeOf(Config{}), "", &sections)
	if len(sections) == 0 {
		t.Fatal("no sections found")
	}
	for _, s := range sections {
		if !strings.Contains(string(data), "["+s+"]") {
			t.Errorf("config.toml.example has no [%s] section", s)
		}
	}
}
