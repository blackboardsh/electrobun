// Package wgpuprobe exposes C function pointers to the maze renderer tests.
// Go's test files cannot import "C" directly. The app never imports this package.
package wgpuprobe

/*
static char handles[] = "SPBQ"; // Shader, pipeline, buffer, queue
static char trace[32];
static int attempts, failure, count;
static void reset(int fail) {
	attempts = count = 0;
	trace[0] = 0;
	failure = fail;
}
static void *create(void *device, void *descriptor) {
	int id = attempts++;
	if (!descriptor || attempts == failure || id >= 3) return 0;
	return handles + id;
}
static void release(void *ptr) {
	if (count >= (int)sizeof(trace) - 1) return;
	trace[count++] = ptr ? *(char *)ptr : '!';
	trace[count] = 0;
}
static void *create_ptr(void) { return (void *)create; }
static void *release_ptr(void) { return (void *)release; }
static void *queue_ptr(void) { return handles + 3; }
static const char *releases(void) { return trace; }
*/
import "C"

import "unsafe"

func Reset(fail int)          { C.reset(C.int(fail)) }
func Create() unsafe.Pointer  { return C.create_ptr() }
func Release() unsafe.Pointer { return C.release_ptr() }
func Queue() unsafe.Pointer   { return C.queue_ptr() }
func Trace() string           { return C.GoString(C.releases()) }
