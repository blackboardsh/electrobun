//go:build cgo && !windows

package electrobun

/*
#include <dlfcn.h>
#include <stdlib.h>
*/
import "C"

import (
	"errors"
	"unsafe"
)

func openNativeLibrary(path string) (unsafe.Pointer, error) {
	name := C.CString(path)
	defer C.free(unsafe.Pointer(name))
	// dlerror reports the last loader failure on the calling thread.
	defer pinCoreCall()()
	lib := C.dlopen(name, C.RTLD_NOW|C.RTLD_LOCAL)
	if lib == nil {
		return nil, errors.New(cConstString(C.dlerror()))
	}
	return lib, nil
}
