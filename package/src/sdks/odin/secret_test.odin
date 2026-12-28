package electrobun

import "core:mem"
import "core:testing"

// Synthetic ABI only. Do not open any system store or packaged application.
secret_test_calls: int
secret_test_code, secret_test_size: u32
secret_test_stub :: proc "c" (operation: u32, key: [^]u8, key_len: u32, data: [^]u8, size: u32, used: ^u32) -> u32 {
	secret_test_calls += 1
	if used == nil || key_len != len("fixture/雪") || string(key[:key_len]) != "fixture/雪" { return 4 }
	switch operation {
	case 1:
		if data == nil || size != 2048 { return 4 }
		data[0], data[1], data[2] = 0xff, 0, 0xa5
		data[size-1] = 0x7f
	case 2:
		if size != 3 || data == nil || data[0] != 0xff || data[1] != 0 || data[2] != 0xa5 { return 4 }
	case 3:
		if data != nil || size != 0 { return 4 }
	case: return 4
	}
	used^ = secret_test_size
	return secret_test_code
}

@(test)
secret_worker_preserves_binary_and_checks_service_results :: proc(t: ^testing.T) {
	secret_test_calls, secret_test_code, secret_test_size = 0, 0, 3
	key :: "fixture/雪"
	// The backing array remains ours so we can inspect the wipe independently.
	backing: [64]u8
	arena: mem.Arena
	mem.arena_init(&arena, backing[:])
	allocator := mem.arena_allocator(&arena)
	value, status := secret_get(secret_test_stub, key, allocator)
	testing.expect(t, status == .Ok && len(value) == 3 && secret_test_calls == 1)
	secret_test_size = 0
	_, saved := secret_call(secret_test_stub, .Set, key, value)
	testing.expect(t, saved == .Ok)
	freeSecret(value, allocator)
	testing.expect(t, backing == [64]u8{})
	_, removed := secret_call(secret_test_stub, .Delete, key, nil)
	testing.expect(t, removed == .Ok)
	secret_test_size = 2048
	full, read := secret_get(secret_test_stub, key, context.allocator)
	defer freeSecret(full)
	testing.expect(t, read == .Ok && len(full) == 2048 && full[2047] == 0x7f)
	for bad_size in ([]u32{0, 2049}) {
		secret_test_size = bad_size
		bad, failed := secret_get(secret_test_stub, key, context.allocator)
		testing.expect(t, bad == nil && failed == .Failed)
	}
	secret_test_size = 0
	for code in ([]u32{1, 2, 3, 4, 5, 8, 10, 11, 6, 7, 9, 99}) {
		secret_test_code = code
		expected := SecretStatus.Failed if code == 6 || code == 7 || code == 9 || code == 99 else SecretStatus(code)
		empty, result := secret_get(secret_test_stub, key, context.allocator)
		testing.expect(t, empty == nil && result == expected)
	}
	before := secret_test_calls
	for malformed in ([]string{"", "a\x00b", "\xff", string(backing[:])}) {
		_, invalid := secret_call(secret_test_stub, .Delete, malformed, nil)
		testing.expect(t, invalid == .InvalidArgument)
	}
	large: [2049]u8
	for &c in large { c = 42 }
	_, long_key := secret_call(secret_test_stub, .Delete, string(large[:257]), nil)
	_, overlap := secret_call(secret_test_stub, .Set, string(large[:3]), large[1:3])
	_, oversized := secret_call(secret_test_stub, .Set, key, large[:])
	_, missing := secret_call(secret_test_stub, .Set, key, nil)
	testing.expect(t, long_key == .InvalidArgument && overlap == .InvalidArgument)
	testing.expect(t, oversized == .InvalidArgument && missing == .InvalidArgument && secret_test_calls == before)
}

@(test)
secret_unavailable_without_core :: proc(t: ^testing.T) {
	core: Core
	bytes, status := getSecret(&core, "synthetic")
	testing.expect(t, status == .Unavailable && bytes == nil)
	testing.expect(t, setSecret(&core, "synthetic", {1}) == .Unavailable)
	testing.expect(t, deleteSecret(&core, "synthetic") == .Unavailable)
}
