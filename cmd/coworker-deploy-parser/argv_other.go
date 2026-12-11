//go:build !windows

package main

func decomposeCommandLine(cmdline string) ([]string, error) {
	return nil, fail("windows-required", "native command-line tokenization requires Windows")
}
