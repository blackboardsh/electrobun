//go:build cgo

package electrobun

// Clipboard publication and native drags share the same path budget.
func desktopPathsSize(paths []string) (int, bool) {
	if len(paths) == 0 || len(paths) > 64 {
		return 0, false
	}
	total := 0
	for _, path := range paths {
		if !validDesktopPath(path) || len(path) > 1<<20-total {
			return 0, false
		}
		total += len(path)
	}
	return total, true
}

// One borrowed buffer for all NUL-terminated paths. The pointer array
// lives on the C stack only for the duration of the synchronous call.
func packDesktopPaths(paths []string) []byte {
	total, ok := desktopPathsSize(paths)
	if !ok {
		return nil
	}
	buf := make([]byte, 0, total+len(paths))
	for _, path := range paths {
		buf = append(buf, path...)
		buf = append(buf, 0)
	}
	return buf
}
