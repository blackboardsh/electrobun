//go:build cgo

package electrobun

// Clipboard snapshots and encoded images can change size between a probe
// and a copy. Bound both the allocation and the number of retries.
func readDesktopBytes(limit uint32, exhausted error, read func([]byte) (uint32, DesktopError)) ([]byte, error) {
	var buf []byte
	for attempt := 0; ; attempt++ {
		n, status := read(buf)
		switch status {
		case 0:
			if n > uint32(len(buf)) {
				return nil, DesktopFailed
			}
			return buf[:n:n], nil
		case DesktopBufferTooSmall:
			if n <= uint32(len(buf)) || n > limit {
				return nil, DesktopFailed
			}
			if attempt == 2 {
				return nil, exhausted
			}
			buf = make([]byte, n)
		default:
			return nil, status
		}
	}
}
