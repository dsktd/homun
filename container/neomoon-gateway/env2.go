package main

import (
	"os"
	"strings"
)

// legacyName is the old HOMUN_ spelling of a NEOMOON_ variable.
func legacyName(n string) string { return "HOMUN_" + strings.TrimPrefix(n, "NEOMOON_") }

// env2 reads the new environment variable name, else the old one, else def.
func env2(newName, oldName, def string) string {
	if v := os.Getenv(newName); v != "" {
		return v
	}
	if v := os.Getenv(oldName); v != "" {
		return v
	}
	return def
}
