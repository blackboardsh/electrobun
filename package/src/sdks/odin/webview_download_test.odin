package electrobun

import "core:testing"
import "core:encoding/json"

// All inputs are synthetic. No network or destination files are involved.
download_test_signal: u32
download_test_payload: []u8
download_test_calls: int

download_test_install :: proc "c" (view: u32, wake: WebviewDownloadWakeHandler) -> u32 {
	if wake == nil { return 5 }
	wake(view)
	return 0
}
download_test_read :: proc "c" (_: u32, dst: [^]u8, capacity: u32, size: ^u32) -> u32 {
	if len(download_test_payload) == 0 { return 8 }
	size^ = u32(len(download_test_payload))
	if capacity < size^ { return 7 }
	copy(dst[:size^], download_test_payload)
	download_test_payload = nil
	return 0
}
download_test_control :: proc "c" (view, id, action: u32, path: cstring) -> u32 {
	download_test_calls += 1
	if view != 45 || id != max(u32) { return 6 }
	if action == 1 { return 2 if string(path) == DRAG_TEST_PATH else 4 }
	if path != nil { return 5 }
	return action - 2
}

@(test)
webview_download_control_sends_only_approved_host_paths :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	download_test_calls, download_test_signal = 0, 0
	wake :: proc "c" (view: u32) { download_test_signal = view }
	testing.expect(t, configureWebviewDownloads(&core, 45, wake) == .Unavailable)
	core.symbols.electrobunConfigureWebviewDownloads = download_test_install
	core.symbols.electrobunReadWebviewDownload = download_test_read
	testing.expect(t, configureWebviewDownloads(&core, 45, wake) == .Unavailable && download_test_signal == 0)
	core.symbols.electrobunControlWebviewDownload = download_test_control
	testing.expect(t, configureWebviewDownloads(&core, 45, nil) == .InvalidArgument)
	testing.expect(t, configureWebviewDownloads(&core, 45, wake) == .Ok && download_test_signal == 45)
	id := max(u32)
	for path in ([]string{"", "remote-name", DRAG_TEST_PATH+"\x00x"}) {
		testing.expect(t, controlWebviewDownload(&core, 45, id, .Accept, path) == .InvalidArgument)
	}
	testing.expect(t, controlWebviewDownload(&core, 45, id, .Cancel, DRAG_TEST_PATH) == .InvalidArgument)
	testing.expect(t, download_test_calls == 0)
	testing.expect(t, controlWebviewDownload(&core, 45, id, .Accept, DRAG_TEST_PATH) == .Denied)
	testing.expect(t, controlWebviewDownload(&core, 45, id, .Cancel) == .Ok)
	testing.expect(t, controlWebviewDownload(&core, 45, id, .Pause) == .Unavailable)
	testing.expect(t, controlWebviewDownload(&core, 45, id, .Resume) == .Denied)
}

@(test)
webview_download_decodes_all_phases_without_rounding :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	core.symbols.electrobunReadWebviewDownload = download_test_read
	Wire :: struct {
		webviewId, downloadId: u32,
		phase: string,
		canPause, canResume: bool,
		receivedBytes, totalBytes: i64,
		url, filename, destinationPath, errorMessage: string,
	}
	phases := [WebviewDownloadPhase]string{
		.Requested="requested", .Started="started", .Progress="progress", .Completed="completed",
		.Cancelled="cancelled", .Failed="failed", .Paused="paused",
	}
	dst: [1024]u8
	for name, phase in phases {
		wire := Wire{
			webviewId=45, downloadId=max(u32), phase=name,
			canPause=phase == .Progress, canResume=phase == .Paused,
			receivedBytes=9007199254740993, totalBytes=-1, url="https://example.invalid/item",
			filename="雪\".txt", destinationPath="" if phase == .Requested else DRAG_TEST_PATH,
		}
		data, err := json.marshal(wire, {spec=.JSON})
		testing.expect(t, err == nil)
		defer delete(data)
		download_test_payload = data
		_, size, probe := readWebviewDownload(&core, 45, nil)
		testing.expect(t, probe == .BufferTooSmall && size == len(data))
		event, n, status := readWebviewDownload(&core, 45, dst[:])
		testing.expect(t, status == .Ok && n == size && event.phase == phase)
		testing.expect(t, event.download_id == max(u32) && event.webview_id == 45)
		testing.expect(t, event.received_bytes == wire.receivedBytes && event.total_bytes == -1)
		testing.expect(t, event.filename == wire.filename && event.destination_path == wire.destinationPath)
		testing.expect(t, event.can_pause == wire.canPause && event.can_resume == wire.canResume)
		_, _, drained := readWebviewDownload(&core, 45, dst[:])
		testing.expect(t, drained == .WouldBlock)
		if phase != .Completed { continue }
		wire.destinationPath = ""
		bad, _ := json.marshal(wire, {spec=.JSON})
		defer delete(bad)
		download_test_payload = bad
		_, _, invalid := readWebviewDownload(&core, 45, dst[:])
		testing.expect(t, invalid == .Failed)
	}
}
