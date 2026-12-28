//go:build cgo && windows

package electrobun

import (
	"errors"
	"path/filepath"
	"syscall"
	"testing"
)

func TestWindowsLibraryOpenError(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "Missing 雪.dll")
	if _, err := loadWgpuNativeAt(missing); !errors.Is(err, syscall.ERROR_MOD_NOT_FOUND) {
		t.Fatalf("expected a missing DLL error, got %v", err)
	}
	if _, err := loadGPUUI(missing + "\x00suffix"); !errors.Is(err, syscall.EINVAL) {
		t.Fatalf("expected an invalid path error, got %v", err)
	}
}

// Windows holds loaded DLLs open. Release the fixture before TempDir cleanup.
// No fixture functions execute after this cleanup; the fixture has no worker.
func releaseUpdaterFixture(t testing.TB, core *Core) {
	t.Helper()
	if err := syscall.FreeLibrary(syscall.Handle(uintptr(core.lib))); err != nil {
		t.Errorf("release updater fixture DLL: %v", err)
	}
}
