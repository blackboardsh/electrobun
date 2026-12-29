package electrobun

import "core:encoding/json"
import "core:testing"

// The stubs use raw C types and values independently of the SDK enums.
SIDECAR_TEST_ID :: 0x20000000000008
sidecar_test_request: [65536]u8
sidecar_test_len: int
sidecar_test_starts: int
sidecar_test_reads: int
sidecar_test_writes: int
sidecar_test_waits: int

sidecar_test_start :: proc "c" (json_bytes: [^]u8, size: u32, id: ^u64) -> u32 {
	sidecar_test_starts += 1
	sidecar_test_len = copy(sidecar_test_request[:], json_bytes[:size])
	id^ = SIDECAR_TEST_ID
	if string(sidecar_test_request[:sidecar_test_len]) == `{"name":"denied"}` { return 2 }
	return 0
}

sidecar_test_ready :: proc "c" (id: u64, stream: u32) -> u32 {
	if id != SIDECAR_TEST_ID { return 6 }
	if stream == 2 { return 9 }
	if stream == 1 { return 3 }
	return 0
}

sidecar_test_read :: proc "c" (id: u64, output: u32, dst: [^]u8, size: u32, used: ^u32) -> u32 {
	sidecar_test_reads += 1
	if id != SIDECAR_TEST_ID { return 6 }
	if output == 2 { return 9 }
	if output != 1 || size < 2 { return 5 }
	dst[0], dst[1], used^ = 0, 255, 2
	return 0
}

sidecar_test_write :: proc "c" (id: u64, src: [^]u8, size: u32, used: ^u32) -> u32 {
	sidecar_test_writes += 1
	if id != SIDECAR_TEST_ID { return 6 }
	if size == 2 && src[0] == 255 && src[1] == 0 { return 8 }
	if size != 4 || src[0] != 0 || src[1] != 1 { return 5 }
	used^ = 2
	return 0
}

sidecar_test_wait :: proc "c" (id: u64, timeout: u32, kind, code: ^u32) -> u32 {
	sidecar_test_waits += 1
	if id != SIDECAR_TEST_ID { return 6 }
	if timeout == 0 { return 8 }
	if timeout == 30 {
		kind^, code^ = 2, 9
		return 0
	}
	if timeout == 100 {
		kind^, code^ = 1, 17
		return 0
	}
	return 3
}

sidecar_test_end :: proc "c" (id: u64) -> u32 {
	if id != SIDECAR_TEST_ID { return 6 }
	return 0
}

sidecar_test_core :: proc() -> Core {
	core := Core{allocator = context.allocator}
	core.symbols.electrobunSidecarStart = sidecar_test_start
	core.symbols.electrobunSidecarReady = sidecar_test_ready
	core.symbols.electrobunSidecarRead = sidecar_test_read
	core.symbols.electrobunSidecarWrite = sidecar_test_write
	core.symbols.electrobunSidecarCloseInput = sidecar_test_end
	core.symbols.electrobunSidecarWait = sidecar_test_wait
	core.symbols.electrobunSidecarCancel = sidecar_test_end
	core.symbols.electrobunSidecarRelease = sidecar_test_end
	return core
}

@(test)
sidecar_start_encodes_argv_and_environment_and_bounds_request :: proc(t: ^testing.T) {
	core := sidecar_test_core()
	sidecar_test_starts = 0
	env := make(map[string]string)
	env["TEXT"] = "✓ \"quoted\""
	defer delete(env)
	args := []string{"", "file with spaces", "$HOME && echo", "line\nbreak"}
	handle, status := startSidecar(&core, {name = "helper", args = args, env = env})
	testing.expect_value(t, status, CoreStatus.Ok)
	testing.expect_value(t, handle, SidecarHandle(SIDECAR_TEST_ID))
	request, err := json.parse_string(string(sidecar_test_request[:sidecar_test_len]), spec = .JSON)
	testing.expect_value(t, err, json.Error.None)
	if err != .None { return }
	defer json.destroy_value(request)
	obj := request.(json.Object)
	testing.expect_value(t, obj["name"].(json.String), "helper")
	testing.expect_value(t, obj["env"].(json.Object)["TEXT"].(json.String), env["TEXT"])
	received := obj["args"].(json.Array)
	testing.expect_value(t, len(received), len(args))
	for arg, i in args { testing.expect_value(t, received[i].(json.String), arg) }

	denied, denied_status := startSidecar(&core, {name = "denied"})
	testing.expect(t, denied_status == .Denied && denied == 0)
	// Both compiler versions must fill the fixed buffer exactly and reject
	// overflow without handing Core a truncated request.
	room := len(sidecar_test_request) - len(`{"name":"helper","args":[""]}`)
	payload := make([]byte, room + 1)
	defer delete(payload)
	for &c in payload { c = 'x' }
	_, exact := startSidecar(&core, {name = "helper", args = []string{string(payload[:room])}})
	testing.expect_value(t, exact, CoreStatus.Ok)
	testing.expect_value(t, sidecar_test_len, len(sidecar_test_request))
	testing.expect_value(t, string(sidecar_test_request[len(sidecar_test_request)-3:]), `"]}`)
	_, overflow := startSidecar(&core, {name = "helper", args = []string{string(payload)}})
	testing.expect_value(t, overflow, CoreStatus.InvalidArgument)
	// Escaping the quotes pushes a valid UTF-8 string over the wire limit.
	large := make([]byte, 33000)
	defer delete(large)
	for &c in large { c = '"' }
	for invalid in ([]string{"\xff", "a\x00b", string(large)}) {
		_, rejected := startSidecar(&core, {name = "helper", args = []string{invalid}})
		testing.expect_value(t, rejected, CoreStatus.InvalidArgument)
	}
	core.symbols.electrobunSidecarRelease = nil
	testing.expect(t, !hasSidecarBindings(&core))
	_, unavailable := startSidecar(&core, {name = "helper"})
	testing.expect_value(t, unavailable, CoreStatus.Unavailable)
	testing.expect_value(t, sidecar_test_starts, 3)
}

@(test)
sidecar_io_returns_partial_progress_and_never_spins :: proc(t: ^testing.T) {
	core := sidecar_test_core()
	id := SidecarHandle(SIDECAR_TEST_ID)
	sidecar_test_reads, sidecar_test_writes = 0, 0
	data := []u8{0, 1, 255, 0}
	n, status := sidecarWrite(&core, id, data)
	testing.expect(t, status == .Ok && n == 2)
	used, blocked := sidecarWrite(&core, id, data[n:])
	testing.expect(t, blocked == .WouldBlock && used == 0)
	testing.expect_value(t, sidecarReady(&core, id, .Stdin), CoreStatus.Ok)
	testing.expect_value(t, sidecarReady(&core, id, .Stdout), CoreStatus.Cancelled)
	testing.expect_value(t, sidecarReady(&core, id, .Stderr), CoreStatus.Closed)
	_, empty := sidecarWrite(&core, id, nil)
	testing.expect_value(t, empty, CoreStatus.InvalidArgument)
	testing.expect_value(t, sidecar_test_writes, 2)
	testing.expect_value(t, sidecarCloseInput(&core, id), CoreStatus.Ok)
	dst := []u8{1, 2, 3}
	got, read := sidecarRead(&core, id, .Stdout, dst)
	testing.expect(t, read == .Ok && got == 2 && dst[0] == 0 && dst[1] == 255 && dst[2] == 3)
	count, eof := sidecarRead(&core, id, .Stderr, dst)
	testing.expect(t, count == 0 && eof == .Closed)
	_, invalid := sidecarRead(&core, id, .Stdin, dst)
	testing.expect_value(t, invalid, CoreStatus.InvalidArgument)
	_, no_space := sidecarRead(&core, id, .Stdout, nil)
	testing.expect_value(t, no_space, CoreStatus.InvalidArgument)
	testing.expect_value(t, sidecar_test_reads, 2)
}

@(test)
sidecar_wait_distinguishes_timeout_exit_and_signal :: proc(t: ^testing.T) {
	core := sidecar_test_core()
	id := SidecarHandle(SIDECAR_TEST_ID)
	sidecar_test_waits = 0
	pending, timeout := sidecarWait(&core, id, 0)
	testing.expect(t, timeout == .WouldBlock && pending.kind == .None)
	signal, signalled := sidecarWait(&core, id, 30)
	testing.expect(t, signalled == .Ok && signal.kind == .Signal && signal.code == 9)
	exit, complete := sidecarWait(&core, id, 100)
	testing.expect(t, complete == .Ok && exit.kind == .Exited && exit.code == 17)
	_, cancelled := sidecarWait(&core, id, 20)
	testing.expect_value(t, cancelled, CoreStatus.Cancelled)
	testing.expect_value(t, sidecar_test_waits, 4)
	testing.expect_value(t, sidecarCancel(&core, id), CoreStatus.Ok)
	testing.expect_value(t, sidecarRelease(&core, id), CoreStatus.Ok)
	testing.expect_value(t, sidecarRelease(&core, 0), CoreStatus.InvalidHandle)
}
