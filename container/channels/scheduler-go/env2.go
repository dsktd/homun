package main

import "os"

// env2 reads the new environment variable name, else the old one, else "".
func env2(newName, oldName string) string {
	if v := os.Getenv(newName); v != "" {
		return v
	}
	return os.Getenv(oldName)
}
