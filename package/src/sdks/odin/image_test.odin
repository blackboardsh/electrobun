package electrobun

import "core:testing"

// Pure ABI fixtures. No native codecs, tray, clipboard, files or network.
image_test_live: [6]bool
image_test_retained: bool

image_test_release :: proc "c" (id: u32) -> u32 {
	if id >= len(image_test_live) || !image_test_live[id] { return 6 }
	image_test_live[id] = false
	return 0
}

image_test_transform :: proc "c" (id, op, x, y, w, h: u32, out: ^u32) -> u32 {
	if id != 1 || !image_test_live[id] { return 6 }
	switch op {
	case 1: if x != 0 || y != 0 || w != 2 || h != 3 { return 5 }
	case 2: if x != 1 || y != 0 || w != 1 || h != 1 { return 5 }
	case 3: if x != 0 || y != 0 || w != 2000 || h != 0 { return 5 }
	case: return 5
	}
	out^ = 2 + op
	image_test_live[out^] = true
	return 0
}

@(test)
image_operations_require_release_and_produce_independent_handles :: proc(t: ^testing.T) {
	core: Core
	_, missing := loadImageAPI(&core)
	testing.expect(t, missing == .Unavailable)
	api: ImageAPI
	image_test_live = {}
	image_test_retained = false
	api.electrobunImageCreate = proc "c" (data: [^]u8, size, w, h, scale: u32, out: ^u32) -> u32 {
		if size != 8 || w != 2 || h != 1 || scale != 1000 || data[3] != 128 { return 5 }
		out^ = 1
		image_test_live[1] = true
		return 0
	}
	rgba := []u8{255, 0, 12, 128, 0, 50, 0, 255}
	_, partial := imageCreate(&api, rgba, 2, 1)
	testing.expect(t, partial == .Unavailable && !image_test_live[1])
	api.electrobunImageRelease = image_test_release
	_, short := imageCreate(&api, rgba[:7], 2, 1)
	testing.expect(t, short == .InvalidArgument)
	original, made := imageCreate(&api, rgba, 2, 1)
	testing.expect(t, made == .Ok && original == 1)
	api.electrobunImageDecode = proc "c" (_: [^]u8, size, edge, scale: u32, out: ^u32) -> u32 {
		if size != 3 || edge != 128 || scale != 1500 { return 5 }
		out^ = 2
		image_test_live[2] = true
		return 0
	}
	thumbnail, decoded := imageDecode(&api, {1, 2, 3}, 128, 1500)
	testing.expect(t, decoded == .Ok && thumbnail == 2)
	api.electrobunImageInfo = proc "c" (id: u32, out: [^]u32) -> u32 {
		if id != 2 { return 6 }
		out[0], out[1], out[2] = 128, 64, 1500
		return 0
	}
	info, valid := imageInfo(&api, thumbnail)
	testing.expect(t, valid == .Ok && info == ImageInfo{128, 64, 1500})
	api.electrobunImageTransform = image_test_transform
	resized, resize := imageResize(&api, original, 2, 3)
	cropped, crop := imageCrop(&api, original, 1, 0, 1, 1)
	variant, scale := imageScaleVariant(&api, original, 2000)
	testing.expect(t, resize == .Ok && crop == .Ok && scale == .Ok)
	_, bad := imageCrop(&api, original, max(u32), 0, 1, 1)
	testing.expect(t, bad == .InvalidArgument)
	api.electrobunSetTrayNativeImage = proc "c" (tray, image: u32) -> u32 {
		if tray != 8 || image != 1 { return 6 }
		image_test_retained = true
		return 0
	}
	api.electrobunWriteClipboardImage = proc "c" (image: u32) -> u32 {
		return 0 if image == 5 else 6
	}
	testing.expect(t, setTrayNativeImage(&api, 8, original) == .Ok)
	testing.expect(t, writeClipboardImage(&api, variant) == .Ok)
	for image in ([]ImageHandle{original, thumbnail, resized, cropped, variant}) {
		testing.expect(t, imageRelease(&api, image) == .Ok)
	}
	testing.expect(t, image_test_retained && image_test_live == [6]bool{})
	testing.expect(t, imageRelease(&api, original) == .InvalidHandle)
}

@(test)
image_copy_bounds_encoding_and_quality :: proc(t: ^testing.T) {
	api: ImageAPI
	api.electrobunImageCopy = proc "c" (id, format, quality: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
		if id != 1 { size^ = 33554433; return 7 }
		if format != 3 || quality != 92 { return 4 }
		size^ = 3
		if capacity < 3 { return 7 }
		copy(dst[:3], "abc")
		return 0
	}
	_, invalid := imageCopy(&api, 1, .PNG, nil, 90)
	_, quality := imageCopy(&api, 1, .JPEG, nil)
	testing.expect(t, invalid == .InvalidArgument && quality == .InvalidArgument)
	n, probe := imageCopy(&api, 1, .JPEG, nil, 92)
	testing.expect(t, n == 3 && probe == .BufferTooSmall)
	buffer: [4]u8
	written, copied := imageCopy(&api, 1, .JPEG, buffer[:], 92)
	testing.expect(t, written == n && copied == .Ok && string(buffer[:written]) == "abc")
	_, rejected := imageCopy(&api, 2, .PNG, nil)
	testing.expect(t, rejected == .Failed)
}
