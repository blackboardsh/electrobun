//go:build cgo

package electrobun

import (
	"fmt"
	"sync"
	"testing"
)

// The ABI lends Go a pointer to a thread-local buffer. No native lock can
// protect that pointer if the goroutine migrates before the error is copied.
const threadFixture = `
#include <stdint.h>
#include <stdio.h>
#if !defined(_WIN32)
#include <unistd.h>
#endif
FIXTURE_EXPORT void setWindowTitle(uint32_t id, const char *value) {
    snprintf(fixture_error, sizeof(fixture_error), "%u/%s", (unsigned)id, value);
#if !defined(_WIN32)
    usleep(100);
#endif
}
FIXTURE_EXPORT void minimizeWindow(uint32_t id) { fixture_error[0] = 0; }
`

func TestCoreErrorOwnership(t *testing.T) {
	core := loadCoreFixture(t, false, threadFixture, "setWindowTitle", "minimizeWindow")
	var group sync.WaitGroup
	for id := range uint32(16) {
		group.Go(func() {
			for seq := range 100 {
				title := fmt.Sprint(seq)
				err := core.SetWindowTitle(id, title)
				if want := fmt.Sprintf("%d/%s", id, title); err == nil || err.Error() != want {
					t.Errorf("got %v; want %s", err, want)
					return
				}
				if err := core.MinimizeWindow(id); err != nil {
					t.Errorf("stale error: %v", err)
					return
				}
			}
		})
	}
	group.Wait()
}

func BenchmarkCoreCheckedCall(b *testing.B) {
	core := loadCoreFixture(b, false, threadFixture, "setWindowTitle", "minimizeWindow")
	b.ReportAllocs()
	for b.Loop() {
		if err := core.MinimizeWindow(1); err != nil {
			b.Fatal(err)
		}
	}
}
