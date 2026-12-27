//go:build cgo

package electrobun

/*
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
static uint32_t eb_clipboard_write(void* fn, const char* text, const char* html, const uint8_t* png, uint32_t size, const char* packed, uint32_t count) {
	const char *paths[64];
	for (uint32_t i = 0; i < count; i++) {
		paths[i] = packed;
		packed += strlen(packed) + 1;
	}
	return ((uint32_t (*)(const char*, const char*, const uint8_t*, uint32_t, const char*const*, uint32_t))fn)(
		text, html, png, size, count ? paths : NULL, count);
}
typedef struct { uint32_t status, length; } eb_clipboard_result;
static eb_clipboard_result eb_clipboard_read(void* fn, uint32_t format, uint8_t* dst, uint32_t capacity) {
	eb_clipboard_result r = {0};
	r.status = ((uint32_t (*)(uint32_t, uint8_t*, uint32_t, uint32_t*))fn)(format, dst, capacity, &r.length);
	return r;
}
*/
import "C"

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"unicode/utf8"
	"unsafe"
)

// ClipboardFormat selects exactly one representation for ReadClipboard.
type ClipboardFormat uint32

const (
	ClipboardText ClipboardFormat = 1 << iota
	ClipboardHTML
	ClipboardPNG
	ClipboardFiles
)

const (
	maxClipboardText      = 4 << 20
	maxClipboardImage     = 32 << 20
	maxClipboardFilesJSON = 6 << 20
)

// ClipboardContent contains trusted host clipboard representations. Nil omits a
// format. A pointer to an empty string explicitly publishes empty text.
type ClipboardContent struct {
	Text  *string
	HTML  *string
	PNG   []byte
	Files []string
}

// Reject bad dimensions up front. Core verifies the full PNG structure.
func validClipboardImage(png []byte) bool {
	if len(png) < 33 || len(png) > maxClipboardImage || !bytes.HasPrefix(png, []byte("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")) {
		return false
	}
	w, h := binary.BigEndian.Uint32(png[16:]), binary.BigEndian.Uint32(png[20:])
	return w > 0 && h > 0 && w <= 16384 && h <= 16384 && w*h <= 64<<20
}

// WriteClipboard publishes all formats together. HTML requires Text as a
// fallback. Only pass absolute paths the host is authorized to share. Do
// not expose this operation directly to guest or web content.
func (c *Core) WriteClipboard(data ClipboardContent) error {
	fn := c.symbol("electrobunWriteClipboard")
	if fn == nil {
		return DesktopUnavailable
	}
	if data.Text == nil && (data.HTML != nil || (data.PNG == nil && data.Files == nil)) {
		return DesktopInvalidArgument
	}
	for _, s := range []*string{data.Text, data.HTML} {
		if s != nil && (len(*s) > maxClipboardText || !validLaunchText(*s)) {
			return DesktopInvalidArgument
		}
	}
	if data.PNG != nil && !validClipboardImage(data.PNG) {
		return DesktopInvalidArgument
	}
	var paths []byte
	if data.Files != nil {
		paths = packDesktopPaths(data.Files)
		if paths == nil {
			return DesktopInvalidArgument
		}
	}
	var text, html *C.char
	if data.Text != nil {
		text = C.CString(*data.Text)
		defer C.free(unsafe.Pointer(text))
	}
	if data.HTML != nil {
		html = C.CString(*data.HTML)
		defer C.free(unsafe.Pointer(html))
	}
	return desktopResult(C.eb_clipboard_write(fn, text, html, (*C.uint8_t)(unsafe.SliceData(data.PNG)), C.uint32_t(len(data.PNG)),
		(*C.char)(unsafe.Pointer(unsafe.SliceData(paths))), C.uint32_t(len(data.Files))))
}

// ReadClipboard copies only the requested format into Go-owned memory. Treat
// clipboard contents as untrusted. A missing format returns DesktopUnavailable.
// DesktopWouldBlock may indicate that the clipboard changed repeatedly.
func (c *Core) ReadClipboard(format ClipboardFormat) (ClipboardContent, error) {
	fn := c.symbol("electrobunReadClipboard")
	if fn == nil {
		return ClipboardContent{}, DesktopUnavailable
	}
	var limit int
	switch format {
	case ClipboardText, ClipboardHTML:
		limit = maxClipboardText
	case ClipboardPNG:
		limit = maxClipboardImage
	case ClipboardFiles:
		limit = maxClipboardFilesJSON
	default:
		return ClipboardContent{}, DesktopInvalidArgument
	}
	var buf []byte
	for attempt := 0; attempt < 3; attempt++ {
		r := C.eb_clipboard_read(fn, C.uint32_t(format), (*C.uint8_t)(unsafe.SliceData(buf)), C.uint32_t(len(buf)))
		if DesktopError(r.status) == DesktopBufferTooSmall {
			if r.length <= C.uint32_t(len(buf)) || r.length > C.uint32_t(limit) {
				return ClipboardContent{}, DesktopFailed
			}
			if attempt == 2 {
				break
			}
			buf = make([]byte, int(r.length))
			continue
		}
		if err := desktopResult(r.status); err != nil {
			return ClipboardContent{}, err
		}
		if r.length > C.uint32_t(len(buf)) {
			return ClipboardContent{}, DesktopFailed
		}
		return decodeClipboard(format, buf[:r.length])
	}
	return ClipboardContent{}, DesktopWouldBlock
}

func decodeClipboard(format ClipboardFormat, buf []byte) (ClipboardContent, error) {
	switch format {
	case ClipboardText, ClipboardHTML:
		if !utf8.Valid(buf) || bytes.IndexByte(buf, 0) >= 0 {
			return ClipboardContent{}, DesktopFailed
		}
		text := string(buf)
		if format == ClipboardText {
			return ClipboardContent{Text: &text}, nil
		}
		return ClipboardContent{HTML: &text}, nil
	case ClipboardPNG:
		if validClipboardImage(buf) {
			return ClipboardContent{PNG: buf}, nil
		}
	case ClipboardFiles:
		var files []string
		if utf8.Valid(buf) && json.Unmarshal(buf, &files) == nil {
			if _, ok := desktopPathsSize(files); ok {
				return ClipboardContent{Files: files}, nil
			}
		}
	}
	return ClipboardContent{}, DesktopFailed
}
