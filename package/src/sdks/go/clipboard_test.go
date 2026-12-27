//go:build cgo

package electrobun

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"runtime"
	"slices"
	"strings"
	"testing"
)

// Private fixture. No native pasteboard, file I/O or legacy clipboard calls.
const clipboardFixture = `
#include <stdint.h>
#include <string.h>
static uint8_t image[128];
static uint32_t size;
static uint32_t mode;
FIXTURE_EXPORT uint32_t electrobunWriteClipboard(const char* text, const char* html, const uint8_t* png, uint32_t length, const char*const* files, uint32_t count) {
	if (text && html && png && files && length && length <= sizeof(image) && count == 2 &&
	    !strcmp(text, "晴") && !strcmp(html,"<b>晴</b>") && !strcmp(files[0],%q) && !strcmp(files[1],%q)) {
		memcpy(image,png,length);
		size=length;
		mode=1;
		return 0;
	}
	if (!text || html || png || files || length || count) return 1;
	if (!*text) mode=2;
	else if (!strcmp(text,"unstable")) mode=3;
	else if (!strcmp(text,"bad")) mode=4;
	else return 2;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunReadClipboard(uint32_t format, uint8_t* dst, uint32_t cap, uint32_t* len) {
	if (!len || (!dst != !cap)) return 5;
	if (!mode) return 1;
	if (mode==2) { *len=0; return format==1 ? 0 : 1; }
	if (mode==3) { *len=cap+1; return 7; }
	const char *data;
	switch(format) {
	case 1:
		if (mode==4) { *len=UINT32_MAX; return 7; }
		if (!dst) { *len=1; return 7; } // grow between probe and copy
		data="晴"; break;
	case 2:
		if (mode==4) { *len=2; return 0; } // impossible success
		if (!dst) { *len=123; return 7; } // shrink
		data="<b>晴</b>"; break;
	case 4: data=(const char*)image; break;
	case 8: data = mode==4 ? "[\"relative\"]" : %q; break;
	default: return 5;
	}
	*len = format==4 ? size : (uint32_t)strlen(data);
	if (cap<*len) return 7;
	memcpy(dst,data,*len);
	return 0;
}
`

func TestClipboardContent(t *testing.T) {
	paths := []string{"/文書 One", "/b.txt"}
	if runtime.GOOS == "windows" {
		paths = []string{"C:\\文書 One", "C:\\b.txt"}
	}
	files, _ := json.Marshal(paths)
	c := loadCoreFixture(t, false, fmt.Sprintf(clipboardFixture, paths[0], paths[1], string(files)))
	if _, err := c.ReadClipboard(ClipboardFiles); err != DesktopUnavailable {
		t.Fatalf("absent: %v", err)
	}
	png, err := base64.StdEncoding.DecodeString("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
	if err != nil {
		t.Fatal(err)
	}
	all := ClipboardContent{Text: new("晴"), HTML: new("<b>晴</b>"), PNG: png, Files: paths}
	if err := c.WriteClipboard(all); err != nil {
		t.Fatal(err)
	}
	if err := c.WriteClipboard(ClipboardContent{PNG: png}); err != DesktopUnavailable {
		t.Fatalf("unsupported write: %v", err)
	}
	if err := c.WriteClipboard(ClipboardContent{Text: new("denied")}); err != DesktopDenied {
		t.Fatalf("denied: %v", err)
	}
	if got, err := c.ReadClipboard(ClipboardText); err != nil || got.Text == nil || *got.Text != *all.Text || got.Files != nil || got.HTML != nil || got.PNG != nil {
		t.Fatalf("text growth: %v %v", got, err)
	}
	if got, err := c.ReadClipboard(ClipboardHTML); err != nil || got.HTML == nil || *got.HTML != *all.HTML || got.Text != nil {
		t.Fatalf("html shrink: %v %v", got, err)
	}
	if got, err := c.ReadClipboard(ClipboardFiles); err != nil || !slices.Equal(got.Files, paths) {
		t.Fatalf("paths: %q %v", got.Files, err)
	}
	image, err := c.ReadClipboard(ClipboardPNG)
	if err != nil || !bytes.Equal(image.PNG, png) {
		t.Fatalf("image: %x %v", image.PNG, err)
	}
	image.PNG[0] = 0
	if got, err := c.ReadClipboard(ClipboardPNG); err != nil || !bytes.Equal(got.PNG, png) {
		t.Fatalf("owned image: %v", err)
	}
	set := func(text string) {
		t.Helper()
		if err := c.WriteClipboard(ClipboardContent{Text: &text}); err != nil {
			t.Fatal(err)
		}
	}
	set("")
	if got, err := c.ReadClipboard(ClipboardText); err != nil || got.Text == nil || *got.Text != "" {
		t.Fatalf("empty: %v %v", got, err)
	}
	set("unstable")
	if _, err := c.ReadClipboard(ClipboardText); err != DesktopWouldBlock {
		t.Fatalf("unstable: %v", err)
	}
	set("bad")
	for _, format := range []ClipboardFormat{ClipboardText, ClipboardHTML, ClipboardFiles} {
		if _, err := c.ReadClipboard(format); err != DesktopFailed {
			t.Fatalf("bad %d: %v", format, err)
		}
	}
	if _, err := c.ReadClipboard(ClipboardHTML | ClipboardFiles); err != DesktopInvalidArgument {
		t.Fatalf("multiple: %v", err)
	}
	png[16] = 1
	for i, bad := range []ClipboardContent{
		{}, {HTML: new("")}, {Text: new("a\x00b")}, {Text: new("\xff")}, {Text: new(strings.Repeat("x", maxClipboardText+1))},
		{Files: []string{}}, {Files: []string{"relative"}}, {Files: []string{paths[0] + "\x00"}}, {Files: make([]string, 65)}, {PNG: png}, {PNG: []byte{}},
	} {
		if err := c.WriteClipboard(bad); err != DesktopInvalidArgument {
			t.Fatalf("invalid %d: %v", i, err)
		}
	}
}

func TestClipboardContentOptional(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	_, err := c.ReadClipboard(ClipboardText)
	if !errors.Is(err, errors.ErrUnsupported) || !errors.Is(c.WriteClipboard(ClipboardContent{Text: new("text")}), errors.ErrUnsupported) {
		t.Fatal("unexpected legacy fallback")
	}
}
