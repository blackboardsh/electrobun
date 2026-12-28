//go:build cgo && windows

package electrobun

/*
#include <windows.h>

// Capture the thread-local loader error before returning to Go.
static void* eb_load_library(const WCHAR* path, DWORD* failure) {
	HMODULE module = LoadLibraryW(path);
	if (!module) *failure = GetLastError();
	return (void*)module;
}
*/
import "C"

import (
	"syscall"
	"unsafe"
)

func openNativeLibrary(path string) (unsafe.Pointer, error) {
	wide, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	var failure C.DWORD
	lib := C.eb_load_library((*C.WCHAR)(unsafe.Pointer(wide)), &failure)
	if lib == nil {
		return nil, syscall.Errno(failure)
	}
	return lib, nil
}
