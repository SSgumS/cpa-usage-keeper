//go:build windows

package main

import "golang.org/x/sys/windows"

func decomposeCommandLine(cmdline string) ([]string, error) {
	return windows.DecomposeCommandLine(cmdline)
}
