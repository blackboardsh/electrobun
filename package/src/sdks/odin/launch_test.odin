package electrobun

import "core:dynlib"
import "core:encoding/json"
import "core:testing"

launch_test_payload: [2048]u8
launch_test_size: int
launch_test_primary: u32
launch_test_status: u32
launch_test_claims, launch_test_releases: int

launch_test_claim :: proc "c" (data: [^]u8, len: u32, primary: ^u32) -> u32 {
	launch_test_claims += 1
	launch_test_size = copy(launch_test_payload[:], data[:len])
	primary^ = launch_test_primary
	return launch_test_status
}

launch_test_release :: proc "c" () -> u32 {
	launch_test_releases += 1
	return 0
}

launch_test_core :: proc() -> Core {
	// Load a real reference for the normal coreClose path, stubbing only
	// the launch ABI rather than registering with the operating system.
	library_name := "libc.so.6"
	when ODIN_OS == .Darwin { library_name = "/usr/lib/libSystem.B.dylib" }
	when ODIN_OS == .Windows { library_name = "kernel32.dll" }
	library, loaded := dynlib.load_library(library_name)
	assert(loaded)
	core := Core{allocator = context.allocator}
	core.symbols.__handle = library
	return core
}

@(test)
instance_claim_preserves_arguments_and_releases_only_primary :: proc(t: ^testing.T) {
	core := launch_test_core()
	core.symbols.electrobunClaimInstance = launch_test_claim
	launch_test_claims, launch_test_releases = 0, 0
	launch_test_primary, launch_test_status = 0, 0
	options := InstanceOptions{identifier = "com.test.reader", channel = "dev"}
	_, unavailable := claimInstance(&core, options)
	testing.expect_value(t, unavailable, CoreStatus.Unavailable)
	testing.expect_value(t, launch_test_claims, 0)

	core.symbols.electrobunReleaseInstance = launch_test_release
	owner := launch_test_core()
	owner.symbols.electrobunClaimInstance = launch_test_claim
	owner.symbols.electrobunReleaseInstance = launch_test_release
	launch_test_primary = 1
	primary, ok := claimInstance(&owner, options)
	testing.expect(t, ok == .Ok && primary)
	payload, err := json.parse_string(string(launch_test_payload[:launch_test_size]), spec = .JSON)
	testing.expect_value(t, err, json.Error.None)
	defer json.destroy_value(payload)
	obj := payload.(json.Object)
	testing.expect(t, "cwd" not_in obj && "profile" not_in obj)
	testing.expect_value(t, obj["identifier"].(json.String), options.identifier)
	testing.expect_value(t, obj["channel"].(json.String), options.channel)
	testing.expect_value(t, len(obj["argv"].(json.Array)), 0)

	// A rejected request may leave any value in primary. Ignore that value.
	launch_test_status = 8
	failed_primary, failed := claimInstance(&core, options)
	testing.expect(t, failed == .WouldBlock && !failed_primary)
	launch_test_primary, launch_test_status = 0, 0
	options.argv = []string{"--", "two words", "", "two words", "🐇"}
	options.cwd, options.profile = "/tmp/test folder 🐇", "profile 2"
	second, forwarded := claimInstance(&core, options)
	testing.expect(t, forwarded == .Ok && !second)
	args_json, args_err := json.parse_string(string(launch_test_payload[:launch_test_size]), spec = .JSON)
	testing.expect_value(t, args_err, json.Error.None)
	defer json.destroy_value(args_json)
	received := args_json.(json.Object)
	testing.expect_value(t, received["cwd"].(json.String), options.cwd)
	testing.expect_value(t, received["profile"].(json.String), options.profile)
	argv := received["argv"].(json.Array)
	testing.expect_value(t, len(argv), len(options.argv))
	for arg, index in options.argv {
		testing.expect_value(t, argv[index].(json.String), arg)
	}

	for invalid in ([]string{"invalid\x00tail", "\xff"}) {
		options.argv = []string{invalid}
		_, invalid_status := claimInstance(&core, options)
		testing.expect_value(t, invalid_status, CoreStatus.InvalidArgument)
	}
	large := make([]byte, 256 * 1024)
	defer delete(large)
	for &b in large { b = 'x' }
	options.argv = []string{string(large)}
	_, too_large := claimInstance(&core, options)
	testing.expect_value(t, too_large, CoreStatus.InvalidArgument)
	testing.expect_value(t, launch_test_claims, 3)
	coreClose(&core)
	testing.expect_value(t, launch_test_releases, 0)
	coreClose(&owner)
	testing.expect_value(t, launch_test_releases, 1)
}

launch_test_wakes, launch_test_events: int
launch_test_handler: LaunchWakeHandler
launch_test_wake :: proc "c" () { launch_test_wakes += 1 }
launch_test_attach :: proc "c" (wake: LaunchWakeHandler) -> u32 {
	launch_test_handler = wake
	if wake != nil && launch_test_events != 0 { wake() }
	return 0
}

LAUNCH_TEST_EVENT :: `{"kind":"url","url":"reader://open/a%20b"}`

launch_test_read :: proc "c" (bytes: [^]u8, capacity: u32, size: ^u32) -> u32 {
	if launch_test_events == 0 { return 8 }
	size^ = len(LAUNCH_TEST_EVENT)
	if capacity < size^ { return 7 }
	copy(bytes[:capacity], LAUNCH_TEST_EVENT)
	launch_test_events -= 1
	return 0
}

@(test)
launch_wake_drains_repeated_events_with_caller_owned_buffers :: proc(t: ^testing.T) {
	first := launch_test_core()
	second := launch_test_core()
	launch_test_wakes, launch_test_events = 0, 2
	_, missing := readLaunchEvent(&first, nil)
	testing.expect_value(t, missing, CoreStatus.Unavailable)
	first.symbols.electrobunSetLaunchWakeHandler = launch_test_attach
	testing.expect_value(t, setLaunchWakeHandler(&first, launch_test_wake), CoreStatus.Unavailable)
	first.symbols.electrobunReadLaunchEvent = launch_test_read
	testing.expect_value(t, setLaunchWakeHandler(&first, launch_test_wake), CoreStatus.Ok)
	testing.expect_value(t, launch_test_wakes, 1)
	required, probe := readLaunchEvent(&first, nil)
	testing.expect(t, probe == .BufferTooSmall && required == len(LAUNCH_TEST_EVENT))
	data: [128]byte
	count, short := readLaunchEvent(&first, data[:3])
	testing.expect(t, short == .BufferTooSmall && count == required && launch_test_events == 2)
	for _ in 0..<2 {
		data[required] = 255
		n, read := readLaunchEvent(&first, data[:])
		testing.expect(t, read == .Ok && n == required && data[n] == 255)
		testing.expect_value(t, string(data[:n]), LAUNCH_TEST_EVENT)
	}
	n, empty := readLaunchEvent(&first, data[:])
	testing.expect(t, empty == .WouldBlock && n == 0)
	second.symbols.electrobunSetLaunchWakeHandler = launch_test_attach
	second.symbols.electrobunReadLaunchEvent = launch_test_read
	testing.expect_value(t, setLaunchWakeHandler(&second, launch_test_wake), CoreStatus.Ok)
	coreClose(&first)
	testing.expect(t, launch_test_handler != nil)
	coreClose(&second)
	testing.expect(t, launch_test_handler == nil)
}
