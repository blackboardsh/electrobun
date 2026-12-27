//go:build cgo

package electrobun

/*
#include <stdint.h>
typedef struct { uint32_t status,value; } eb_image_result;
static eb_image_result eb_image_create(void* fn,const uint8_t* rgba,uint32_t n,uint32_t w,uint32_t h,uint32_t scale){
	eb_image_result r={0};
	r.status=((uint32_t(*)(const uint8_t*,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t*))fn)(rgba,n,w,h,scale,&r.value);
	return r;
}
static eb_image_result eb_image_decode(void* fn,const uint8_t* data,uint32_t n,uint32_t edge,uint32_t scale){
	eb_image_result r={0};
	r.status=((uint32_t(*)(const uint8_t*,uint32_t,uint32_t,uint32_t,uint32_t*))fn)(data,n,edge,scale,&r.value);
	return r;
}
static uint32_t eb_image_info(void* fn,uint32_t id,uint32_t* info){
	return ((uint32_t(*)(uint32_t,uint32_t*))fn)(id,info);
}
static eb_image_result eb_image_transform(void* fn,uint32_t id,uint32_t op,uint32_t x,uint32_t y,uint32_t w,uint32_t h){
	eb_image_result r={0};
	r.status=((uint32_t(*)(uint32_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t*))fn)(id,op,x,y,w,h,&r.value);
	return r;
}
static eb_image_result eb_image_copy(void* fn,uint32_t id,uint32_t format,uint32_t quality,uint8_t* dst,uint32_t cap){
	eb_image_result r={0};
	r.status=((uint32_t(*)(uint32_t,uint32_t,uint32_t,uint8_t*,uint32_t,uint32_t*))fn)(id,format,quality,dst,cap,&r.value);
	return r;
}
extern uint32_t electrobunGoImageSink(uintptr_t handle, uint8_t* bytes, uint32_t length);
static uint32_t eb_image_sink(void* context,const uint8_t* bytes,uint32_t length){
	if(!context)return 4;
	return electrobunGoImageSink(*(uintptr_t*)context,(uint8_t*)bytes,length);
}
static uint32_t eb_image_copy_to(void* fn,uint32_t id,uint32_t format,uint32_t quality,uintptr_t handle){
	typedef uint32_t (*sink_fn)(void*,const uint8_t*,uint32_t);
	return ((uint32_t(*)(uint32_t,uint32_t,uint32_t,void*,sink_fn))fn)(id,format,quality,&handle,eb_image_sink);
}
static uint32_t eb_image_call(void* fn,uint32_t id){
	return ((uint32_t(*)(uint32_t))fn)(id);
}
static uint32_t eb_image_tray(void* fn,uint32_t tray,uint32_t id){
	return ((uint32_t(*)(uint32_t,uint32_t))fn)(tray,id);
}
*/
import "C"

import (
	"runtime/cgo"
	"sync"
	"sync/atomic"
	"unsafe"
)

type imageAPI struct {
	once                                   sync.Once
	create, decode, info, transform        unsafe.Pointer
	copy, copyTo, release, tray, clipboard unsafe.Pointer
}

func (c *Core) imageAPI() *imageAPI {
	api := &c.images
	api.once.Do(func() {
		if c.lib == nil {
			return
		}
		api.release = lookupLibrarySymbol(c.lib, "electrobunImageRelease")
		if api.release == nil {
			return
		}
		api.create = lookupLibrarySymbol(c.lib, "electrobunImageCreate")
		api.decode = lookupLibrarySymbol(c.lib, "electrobunImageDecode")
		api.info = lookupLibrarySymbol(c.lib, "electrobunImageInfo")
		api.transform = lookupLibrarySymbol(c.lib, "electrobunImageTransform")
		api.copy = lookupLibrarySymbol(c.lib, "electrobunImageCopy")
		api.copyTo = lookupLibrarySymbol(c.lib, "electrobunImageCopyTo")
		api.tray = lookupLibrarySymbol(c.lib, "electrobunSetTrayNativeImage")
		api.clipboard = lookupLibrarySymbol(c.lib, "electrobunWriteClipboardImage")
	})
	return api
}

// NativeImage is an immutable host image. Copies refer to the same resource.
// Release each created, decoded or transformed image once before app shutdown.
// Serialize operations with tray mutations and run heavy work off the UI thread.
type NativeImage struct{ owner *imageOwner }
type imageOwner struct {
	core *Core
	id   atomic.Uint32
}

// ImageInfo reports physical pixels. Scale is in thousandths (1000 means 1x).
type ImageInfo struct{ Width, Height, Scale uint32 }

type ImageFormat uint32

const (
	ImageRGBA ImageFormat = 1 + iota
	ImagePNG
	ImageJPEG
)

const maxEncodedImage = 32 << 20

func validImageSize(w, h uint32) bool {
	return w >= 1 && w <= 8192 && h >= 1 && h <= 8192 && w*h <= 1<<24
}
func validImageScale(scale uint32) bool { return scale >= 1 && scale <= 16000 }

func (c *Core) imageResult(r C.eb_image_result) (NativeImage, error) {
	if err := desktopResult(r.status); err != nil {
		return NativeImage{}, err
	}
	if r.value == 0 {
		return NativeImage{}, DesktopFailed
	}
	owner := &imageOwner{core: c}
	owner.id.Store(uint32(r.value))
	return NativeImage{owner: owner}, nil
}

// CreateNativeImage copies tightly packed top-down straight RGBA8 pixels.
// Scale is in thousandths.
func (c *Core) CreateNativeImage(rgba []byte, width, height, scale uint32) (NativeImage, error) {
	fn := c.imageAPI().create
	if fn == nil {
		return NativeImage{}, DesktopUnavailable
	}
	if !validImageSize(width, height) || !validImageScale(scale) || len(rgba) != int(width*height*4) {
		return NativeImage{}, DesktopInvalidArgument
	}
	return c.imageResult(C.eb_image_create(fn, (*C.uint8_t)(unsafe.SliceData(rgba)), C.uint32_t(len(rgba)), C.uint32_t(width), C.uint32_t(height), C.uint32_t(scale)))
}

// DecodeNativeImage decodes PNG or JPEG bytes. A nonzero maxEdge requests
// an aspect-preserving thumbnail without enlargement.
func (c *Core) DecodeNativeImage(encoded []byte, maxEdge, scale uint32) (NativeImage, error) {
	fn := c.imageAPI().decode
	if fn == nil {
		return NativeImage{}, DesktopUnavailable
	}
	if len(encoded) == 0 || len(encoded) > maxEncodedImage || maxEdge > 8192 || !validImageScale(scale) {
		return NativeImage{}, DesktopInvalidArgument
	}
	return c.imageResult(C.eb_image_decode(fn, (*C.uint8_t)(unsafe.SliceData(encoded)), C.uint32_t(len(encoded)), C.uint32_t(maxEdge), C.uint32_t(scale)))
}

// Keep a single handle across probes and copies. Core pins the image during
// each call and rejects a stale handle if release wins between calls.
func (img NativeImage) handle() C.uint32_t {
	if img.owner == nil {
		return 0
	}
	return C.uint32_t(img.owner.id.Load())
}

func (img NativeImage) Info() (ImageInfo, error) {
	id := img.handle()
	if id == 0 {
		return ImageInfo{}, DesktopInvalidHandle
	}
	fn := img.owner.core.images.info
	if fn == nil {
		return ImageInfo{}, DesktopUnavailable
	}
	var raw [3]C.uint32_t
	if err := desktopResult(C.eb_image_info(fn, id, &raw[0])); err != nil {
		return ImageInfo{}, err
	}
	info := ImageInfo{uint32(raw[0]), uint32(raw[1]), uint32(raw[2])}
	if !validImageSize(info.Width, info.Height) || !validImageScale(info.Scale) {
		return ImageInfo{}, DesktopFailed
	}
	return info, nil
}

func (img NativeImage) transform(op, x, y, w, h uint32) (NativeImage, error) {
	id := img.handle()
	if id == 0 {
		return NativeImage{}, DesktopInvalidHandle
	}
	c := img.owner.core
	fn := c.images.transform
	if fn == nil {
		return NativeImage{}, DesktopUnavailable
	}
	if op == 3 {
		if !validImageScale(w) {
			return NativeImage{}, DesktopInvalidArgument
		}
	} else if !validImageSize(w, h) || x > 8192-w || y > 8192-h {
		return NativeImage{}, DesktopInvalidArgument
	}
	return c.imageResult(C.eb_image_transform(fn, id, C.uint32_t(op), C.uint32_t(x), C.uint32_t(y), C.uint32_t(w), C.uint32_t(h)))
}

// Resize returns a new image with exact physical dimensions.
func (img NativeImage) Resize(width, height uint32) (NativeImage, error) {
	return img.transform(1, 0, 0, width, height)
}

// Crop returns a new image from a rectangle in physical pixels.
func (img NativeImage) Crop(x, y, width, height uint32) (NativeImage, error) {
	return img.transform(2, x, y, width, height)
}

// ScaleVariant resamples at the requested scale while preserving logical size.
func (img NativeImage) ScaleVariant(scale uint32) (NativeImage, error) {
	return img.transform(3, 0, 0, scale, 0)
}

// Only a numeric cgo handle crosses into C. Core calls the sink synchronously
// and the Go-owned copy is published only after the codec reports success.
type imageSink struct {
	limit  uint32
	called bool
	data   []byte
}

//export electrobunGoImageSink
func electrobunGoImageSink(handle C.uintptr_t, data *C.uint8_t, length C.uint32_t) C.uint32_t {
	sink := cgo.Handle(handle).Value().(*imageSink)
	if sink.called || data == nil || length == 0 || uint32(length) > sink.limit {
		sink.called = true
		sink.data = nil
		return C.uint32_t(DesktopFailed)
	}
	sink.called = true
	sink.data = C.GoBytes(unsafe.Pointer(data), C.int(length))
	return 0
}

// Copy returns Go-owned pixels or encoded bytes. Use quality 0 for RGBA
// and PNG. JPEG requires 1..100 and flattens transparency onto white.
func (img NativeImage) Copy(format ImageFormat, quality uint32) ([]byte, error) {
	id := img.handle()
	if id == 0 {
		return nil, DesktopInvalidHandle
	}
	api := &img.owner.core.images
	if api.copy == nil && api.copyTo == nil {
		return nil, DesktopUnavailable
	}
	limit := uint32(maxEncodedImage)
	switch format {
	case ImageRGBA, ImagePNG:
		if quality != 0 {
			return nil, DesktopInvalidArgument
		}
		if format == ImageRGBA {
			limit = 64 << 20
		}
	case ImageJPEG:
		if quality == 0 || quality > 100 {
			return nil, DesktopInvalidArgument
		}
	default:
		return nil, DesktopInvalidArgument
	}
	var buf []byte
	if api.copyTo != nil && (format != ImageRGBA || api.copy == nil) {
		// Avoid encoding once to size a buffer and again to fill it. Raw
		// pixels have no codec cost, so keep the callback-free path for them.
		sink := imageSink{limit: limit}
		handle := cgo.NewHandle(&sink)
		defer handle.Delete()
		status := C.eb_image_copy_to(api.copyTo, id, C.uint32_t(format), C.uint32_t(quality), C.uintptr_t(handle))
		if err := desktopResult(status); err != nil {
			return nil, err
		}
		buf = sink.data
	} else {
		var err error
		buf, err = readDesktopBytes(limit, DesktopFailed, func(buf []byte) (uint32, DesktopError) {
			r := C.eb_image_copy(api.copy, id, C.uint32_t(format), C.uint32_t(quality), (*C.uint8_t)(unsafe.SliceData(buf)), C.uint32_t(len(buf)))
			return uint32(r.value), DesktopError(r.status)
		})
		if err != nil {
			return nil, err
		}
	}
	if len(buf) == 0 || (format == ImageRGBA && len(buf)%4 != 0) {
		return nil, DesktopFailed
	}
	return buf, nil
}

// Release invalidates all Go copies of this image. Separately transformed
// images and successful tray assignments retain their own references.
func (img NativeImage) Release() error {
	if img.owner == nil {
		return DesktopInvalidHandle
	}
	id := img.owner.id.Swap(0)
	if id == 0 {
		return DesktopInvalidHandle
	}
	err := desktopResult(C.eb_image_call(img.owner.core.images.release, C.uint32_t(id)))
	if err != nil && err != DesktopInvalidHandle {
		// Preserve the existing ability to retry a failed release.
		img.owner.id.Store(id)
	}
	return err
}

// SetTrayNativeImage retains the image for the tray on success.
func (c *Core) SetTrayNativeImage(trayID uint32, img NativeImage) error {
	id := img.handle()
	if id == 0 || img.owner.core != c {
		return DesktopInvalidHandle
	}
	if c.images.tray == nil {
		return DesktopUnavailable
	}
	return desktopResult(C.eb_image_tray(c.images.tray, C.uint32_t(trayID), id))
}

// WriteClipboardImage publishes the image as PNG from the trusted host.
func (c *Core) WriteClipboardImage(img NativeImage) error {
	id := img.handle()
	if id == 0 || img.owner.core != c {
		return DesktopInvalidHandle
	}
	if c.images.clipboard == nil {
		return DesktopUnavailable
	}
	return desktopResult(C.eb_image_call(c.images.clipboard, id))
}
