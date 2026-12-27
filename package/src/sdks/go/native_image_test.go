//go:build cgo

package electrobun

import (
	"bytes"
	"errors"
	"testing"
)

// Private handle table with simulated codecs. Neither the clipboard nor
// a system tray is opened. Encoded test bytes are opaque sentinels.
const imageFixture = `
#include <stdint.h>
#include <string.h>
#define BASE UINT32_C(0xFFFFFF00)
static bool live[8];
static uint32_t info[8][3];
static uint8_t pixels[8];
static uint32_t assign(uint32_t id,uint32_t w,uint32_t h,uint32_t scale,uint32_t* out) {
	if(live[id] || !out)return 4;
	live[id]=true;
	info[id][0]=w;info[id][1]=h;info[id][2]=scale;
	*out=BASE+id;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunImageCreate(const uint8_t* rgba,uint32_t len,uint32_t w,uint32_t h,uint32_t scale,uint32_t* out){
	if(len!=8||!rgba||w!=2||h!=1||scale!=1000)return 4;
	memcpy(pixels,rgba,8);
	return assign(1,w,h,scale,out);
}
FIXTURE_EXPORT uint32_t electrobunImageDecode(const uint8_t* bytes,uint32_t len,uint32_t edge,uint32_t scale,uint32_t* out){
	if(!bytes||len!=2||scale!=2000)return 4;
	if(bytes[0]==0)return 0;
	if(bytes[0]==1)return assign(6,9100,1,scale,out);
	if(edge!=1 || bytes[0]!=0xff || bytes[1]!=0xd8)return 4;
	return assign(2,1,1,scale,out);
}
static bool active(uint32_t id){return id>BASE && id<BASE+8 && live[id-BASE];}
FIXTURE_EXPORT uint32_t electrobunImageInfo(uint32_t id,uint32_t* out){
	if(!active(id))return 6;
	memcpy(out,info[id-BASE],sizeof(info[0]));
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunImageTransform(uint32_t id,uint32_t op,uint32_t x,uint32_t y,uint32_t w,uint32_t h,uint32_t* out){
	if(id!=BASE+1 || !active(id))return 6;
	if(op==1 && !x && !y && w==5 && h==3)return assign(3,w,h,1000,out);
	if(op==2 && x==1 && !y && w==1 && h==1)return assign(4,w,h,1000,out);
	if(op==3 && !x && !y && w==2000 && !h)return assign(5,4,2,2000,out);
	return 5;
}
FIXTURE_EXPORT uint32_t electrobunImageCopy(uint32_t id,uint32_t format,uint32_t quality,uint8_t *dst,uint32_t cap,uint32_t *n){
	if(!active(id))return 6;
	if(!n || (!dst != !cap))return 5;
	if(id==BASE+6){*n=UINT32_MAX;return 7;}
	const uint8_t* bytes=0;
	if(format==1&&!quality){*n=8;bytes=pixels;}
	else if(format==2&&!quality){*n=cap?4:2;bytes=(const uint8_t*)"P\0NG";}
	else if(format==3&&quality==87){*n=cap?4:6;bytes=(const uint8_t*)"JPEG";}
	else return 4;
	if(cap<*n)return 7;
	memcpy(dst,bytes,*n);
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunImageRelease(uint32_t id){
	if(!active(id))return 6;
	live[id-BASE]=false;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunSetTrayNativeImage(uint32_t tray,uint32_t id){return tray==7 && id==BASE+1 && active(id)?0:6;}
FIXTURE_EXPORT uint32_t electrobunWriteClipboardImage(uint32_t id){return id==BASE+2 && active(id)?0:6;}
`

func TestNativeImageLifetime(t *testing.T) {
	c := loadCoreFixture(t, false, imageFixture)
	want := []byte{255, 0, 1, 10, 0, 31, 80, 0}
	input := bytes.Clone(want)
	img, err := c.CreateNativeImage(input, 2, 1, 1000)
	if err != nil {
		t.Fatal(err)
	}
	clear(input)
	for _, test := range []struct {
		format  ImageFormat
		quality uint32
		data    []byte
	}{{ImageRGBA, 0, want}, {ImagePNG, 0, []byte("P\x00NG")}, {ImageJPEG, 87, []byte("JPEG")}} {
		buf, err := img.Copy(test.format, test.quality)
		if err != nil || !bytes.Equal(buf, test.data) {
			t.Fatalf("copy %d: %x %v", test.format, buf, err)
		}
		clear(buf)
	}
	if _, err := img.Copy(ImagePNG, 2); err != DesktopInvalidArgument {
		t.Fatalf("PNG quality: %v", err)
	}
	if _, err := img.Copy(ImageJPEG, 0); err != DesktopInvalidArgument {
		t.Fatalf("JPEG quality: %v", err)
	}
	if _, err := img.Resize(8192, 8192); err != DesktopInvalidArgument {
		t.Fatalf("pixel budget: %v", err)
	}
	if _, err := img.Crop(^uint32(0), 0, 1, 1); err != DesktopInvalidArgument {
		t.Fatalf("crop: %v", err)
	}
	if _, err := img.ScaleVariant(16001); err != DesktopInvalidArgument {
		t.Fatalf("scale: %v", err)
	}
	decoded, err := c.DecodeNativeImage([]byte{255, 216}, 1, 2000)
	if err != nil {
		t.Fatal(err)
	}
	resized, err := img.Resize(5, 3)
	if err != nil {
		t.Fatal(err)
	}
	cropped, err := img.Crop(1, 0, 1, 1)
	if err != nil {
		t.Fatal(err)
	}
	variant, err := img.ScaleVariant(2000)
	if err != nil {
		t.Fatal(err)
	}
	if c.SetTrayNativeImage(7, img) != nil || c.SetTrayNativeImage(8, img) != DesktopInvalidHandle || c.WriteClipboardImage(decoded) != nil {
		t.Fatal("host image delivery")
	}
	if (&Core{}).WriteClipboardImage(decoded) != DesktopInvalidHandle {
		t.Fatal("wrong core")
	}
	alias := img
	if img.Release() != nil || alias.Release() != DesktopInvalidHandle || c.SetTrayNativeImage(7, img) != DesktopInvalidHandle {
		t.Fatal("retired alias")
	}
	if _, err := alias.Copy(ImageRGBA, 0); err != DesktopInvalidHandle {
		t.Fatal("released copy")
	}
	for _, test := range []struct {
		image NativeImage
		want  ImageInfo
	}{
		{decoded, ImageInfo{1, 1, 2000}}, {resized, ImageInfo{5, 3, 1000}}, {cropped, ImageInfo{1, 1, 1000}}, {variant, ImageInfo{4, 2, 2000}},
	} {
		if got, err := test.image.Info(); err != nil || got != test.want {
			t.Fatalf("metadata: %+v %v", got, err)
		}
		if err := test.image.Release(); err != nil {
			t.Fatal(err)
		}
	}
}

func TestNativeImageLimits(t *testing.T) {
	c := loadCoreFixture(t, false, imageFixture)
	if _, err := c.CreateNativeImage([]byte{1}, 2, 1, 1000); err != DesktopInvalidArgument {
		t.Fatal("stride")
	}
	if _, err := c.DecodeNativeImage([]byte{1}, 8193, 1000); err != DesktopInvalidArgument {
		t.Fatal("thumbnail")
	}
	if _, err := c.DecodeNativeImage([]byte{0, 0}, 0, 2000); err != DesktopFailed {
		t.Fatal("zero handle")
	}
	img, err := c.DecodeNativeImage([]byte{1, 1}, 0, 2000)
	if err != nil {
		t.Fatal(err)
	}
	defer img.Release()
	if _, err := img.Info(); err != DesktopFailed {
		t.Fatal("bad dimensions")
	}
	if _, err := img.Copy(ImagePNG, 0); err != DesktopFailed {
		t.Fatal("oversize")
	}
}

func TestNativeImageOlderCore(t *testing.T) {
	for _, extra := range []string{"", `
#include <stdint.h>
FIXTURE_EXPORT uint32_t electrobunImageCreate(const uint8_t* p,uint32_t n,uint32_t w,uint32_t h,uint32_t scale,uint32_t* out){return 4;}
`} {
		c := loadCoreFixture(t, false, extra)
		_, create := c.CreateNativeImage([]byte{1, 0, 3, 4}, 1, 1, 1000)
		_, decode := c.DecodeNativeImage([]byte{1}, 0, 1000)
		if !errors.Is(create, errors.ErrUnsupported) || !errors.Is(decode, errors.ErrUnsupported) {
			t.Fatal("incomplete core")
		}
	}
}

// The old and new mock codecs return distinct bytes. Invalidate the source
// before returning so retaining the callback's borrowed data cannot pass.
const imageSinkFixture = `
typedef uint32_t (*Emit)(void*,const uint8_t*,uint32_t);
static uint32_t png_calls;
FIXTURE_EXPORT uint32_t electrobunImageCopyTo(uint32_t id,uint32_t format,uint32_t quality,void* ctx,Emit emit){
	if(!active(id)||!ctx||!emit)return 6;
	uint8_t bytes[]={0xff,0,1,2};
	if(format==1)return emit(ctx,bytes,sizeof(bytes));
	if(format==2){
		if(quality || ++png_calls!=1)return 5;
		bytes[0]=0x89;
	}else if(format==3){
		switch(quality){
			case 80:return 0; // malformed success without emission
			case 81:return emit(ctx,bytes,0);
			case 82:return emit(ctx,0,4);
			case 83:return emit(ctx,bytes,33554433);
			case 84:emit(ctx,bytes,4);emit(ctx,bytes,4);return 0;
			case 85:return 1; // codec unavailable before emission
			case 87:emit(ctx,bytes,4);return 2; // rejected after emission
			case 90:break;
			default:return 5;
		}
	}else return 5;
	uint32_t status=emit(ctx,bytes,sizeof(bytes));
	memset(bytes,0,sizeof(bytes));
	return status;
}
`

func TestNativeImageOnePass(t *testing.T) {
	c := loadCoreFixture(t, false, imageFixture+imageSinkFixture)
	pixels := []byte{1, 2, 3, 4, 5, 6, 7, 8}
	img, err := c.CreateNativeImage(pixels, 2, 1, 1000)
	if err != nil {
		t.Fatal(err)
	}
	defer img.Release()
	if b, err := img.Copy(ImageRGBA, 0); err != nil || !bytes.Equal(b, pixels) {
		t.Fatalf("raw fallback: %x %v", b, err)
	}
	png, err := img.Copy(ImagePNG, 0)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		quality uint32
		want    error
	}{
		{80, DesktopFailed}, {81, DesktopFailed}, {82, DesktopFailed}, {83, DesktopFailed}, {84, DesktopFailed},
		{85, DesktopUnavailable}, {87, DesktopDenied},
	} {
		if b, err := img.Copy(ImageJPEG, tc.quality); err != tc.want || b != nil {
			t.Fatalf("fixture %d: %x %v", tc.quality, b, err)
		}
	}
	jpeg, err := img.Copy(ImageJPEG, 90)
	if err != nil || !bytes.Equal(jpeg, []byte{255, 0, 1, 2}) || !bytes.Equal(png, []byte{137, 0, 1, 2}) {
		t.Fatalf("ownership: %x %x %v", png, jpeg, err)
	}
}

func TestNativeImageSinkOnly(t *testing.T) {
	const noLegacy = `#define electrobunImageCopy hiddenImageCopy
`
	c := loadCoreFixture(t, false, noLegacy+imageFixture+imageSinkFixture)
	img, err := c.CreateNativeImage(make([]byte, 8), 2, 1, 1000)
	if err != nil {
		t.Fatal(err)
	}
	defer img.Release()
	for _, format := range []ImageFormat{ImageRGBA, ImagePNG} {
		if b, err := img.Copy(format, 0); err != nil || len(b) != 4 {
			t.Fatalf("sink-only %d: %x %v", format, b, err)
		}
	}
}

// Invoke a Go test hook between probe and copy through the existing display
// callback ABI. No OS APIs, shared mutable C handles or timing assumptions.
const imageRaceFixture = `
#include <stdint.h>
static void (*between)(void);
FIXTURE_EXPORT uint32_t electrobunSetDisplayChangeHandler(void (*wake)(void)){
	between=wake;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunImageCreate(const uint8_t* data,uint32_t len,uint32_t w,uint32_t h,uint32_t scale,uint32_t* id){
	*id=len==8?101:100;
	return 0;
}
FIXTURE_EXPORT uint32_t electrobunImageCopy(uint32_t id,uint32_t fmt,uint32_t quality,uint8_t* dst,uint32_t cap,uint32_t* n){
	if(id!=100)return 5;
	if(!dst){
		if(fmt==1 && between)between();
		*n=4;
		return 7;
	}
	return 6; // Core retired the original ID between calls.
}
FIXTURE_EXPORT uint32_t electrobunImageRelease(uint32_t id){
	static int attempts;
	if(id==101)return attempts++ ? 0:4;
	// Deliberately accept every release of the original ID to detect duplicate dispatch.
	return id==100?0:5;
}
`

func TestNativeImageReleaseDuringCopy(t *testing.T) {
	c := loadCoreFixture(t, false, imageRaceFixture)
	img, err := c.CreateNativeImage(make([]byte, 4), 1, 1, 1000)
	if err != nil {
		t.Fatal(err)
	}
	alias := img
	entered, resume := make(chan struct{}), make(chan struct{})
	if err := c.SetDisplayChangeHandler(func() { close(entered); <-resume }); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.SetDisplayChangeHandler(nil) })
	copied := make(chan error, 1)
	go func() { _, err := img.Copy(ImageRGBA, 0); copied <- err }()
	select {
	case <-entered:
	case err := <-copied:
		t.Fatalf("no probe: %v", err)
	}
	// Race a fresh copy and two releases while the original probe is
	// suspended. Only one release may reach Core.
	start := make(chan struct{})
	released := make(chan error, 2)
	concurrent := make(chan error, 1)
	go func() { <-start; _, err := alias.Copy(ImagePNG, 0); concurrent <- err }()
	for range 2 {
		go func() { <-start; released <- alias.Release() }()
	}
	close(start)
	a, b := <-released, <-released
	close(resume)
	raced := <-concurrent
	if err := <-copied; err != DesktopInvalidHandle {
		t.Fatalf("stale probe: %v", err)
	}
	if raced != DesktopInvalidHandle {
		t.Fatalf("concurrent copy: %v", raced)
	}
	if !(a == nil && b == DesktopInvalidHandle || b == nil && a == DesktopInvalidHandle) {
		t.Fatalf("releases: %v %v", a, b)
	}
	if _, err := img.Copy(ImageRGBA, 0); err != DesktopInvalidHandle {
		t.Fatalf("retired image: %v", err)
	}
}

func TestNativeImageRetryFailedRelease(t *testing.T) {
	c := loadCoreFixture(t, false, imageRaceFixture)
	img, err := c.CreateNativeImage(make([]byte, 8), 2, 1, 1000)
	if err != nil {
		t.Fatal(err)
	}
	alias := img
	if img.Release() != DesktopFailed || alias.Release() != nil || img.Release() != DesktopInvalidHandle {
		t.Fatal("failed release lost ownership")
	}
}
