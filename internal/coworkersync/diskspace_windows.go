//go:build windows

package coworkersync

import (
	"os"
	"path/filepath"

	"golang.org/x/sys/windows"
)

// freeBytes reports the space available to the caller's process on the
// volume holding path.
func freeBytes(path string) (uint64, error) {
	target := path
	if info, err := os.Stat(target); err != nil || !info.IsDir() {
		target = filepath.Dir(target)
	}
	ptr, err := windows.UTF16PtrFromString(target)
	if err != nil {
		return 0, err
	}
	var available, total, totalFree uint64
	if err := windows.GetDiskFreeSpaceEx(ptr, &available, &total, &totalFree); err != nil {
		return 0, err
	}
	return available, nil
}
