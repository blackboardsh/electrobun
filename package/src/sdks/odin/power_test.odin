package electrobun

import "core:testing"

// Pure mock symbols. No observers or sleep assertions reach the OS.
power_test_handler: PowerEventHandler
power_test_state: PowerState
power_test_event: PowerEvent
power_test_count: int
power_test_live: u64
power_test_acquires, power_test_cleanups: int
POWER_TEST_TOKEN :: 0x1_1234_5678

power_test_set :: proc "c" (handler: PowerEventHandler) -> u32 {
	power_test_handler = handler
	return 0
}
power_test_receive :: proc "c" (event: PowerEvent, available, flags, percent: u32) {
	power_test_state = decodePowerState(available, flags, percent)
	power_test_event = event
	power_test_count += 1
}
power_test_acquire :: proc "c" (kind: u32, reason: cstring, token: ^u64) -> u32 {
	power_test_acquires += 1
	if kind == 1 { return 1 }
	if kind != 2 || string(reason) != "fixture 雪" { return 5 }
	power_test_live = POWER_TEST_TOKEN
	token^ = power_test_live
	return 0
}
power_test_release :: proc "c" (token: u64) -> u32 {
	if token != power_test_live { return 6 }
	power_test_live = 0
	return 0
}
power_test_cleanup :: proc "c" () -> u32 {
	if power_test_handler != nil { return 4 }
	power_test_live = 0
	power_test_cleanups += 1
	return 0
}

@(test)
power_availability_distinguishes_false_unknown_and_zero :: proc(t: ^testing.T) {
	core: Core
	_, old := getPowerState(&core)
	testing.expect(t, old == .Unavailable)
	core.symbols.electrobunGetPowerState = proc "c" (available, flags, percent: ^u32) -> u32 {
		available^, flags^, percent^ = 47, 18, 0
		return 0
	}
	state, ok := getPowerState(&core)
	testing.expect(t, ok == .Ok && state.battery_percent != nil && state.battery_percent == u32(0))
	testing.expect(t, state.on_external_power == false && state.battery_present == true && state.charging == false)
	testing.expect(t, state.locked == nil && state.supports_sleep_events)
	core.symbols.electrobunGetPowerState = proc "c" (available, _: ^u32, percent: ^u32) -> u32 {
		available^, percent^ = 8, 101
		return 0
	}
	invalid, failed := getPowerState(&core)
	testing.expect(t, failed == .Failed && invalid.battery_percent == nil)
}

@(test)
power_observer_and_inhibitor_cleanup_follow_ownership :: proc(t: ^testing.T) {
	core := launch_test_core()
	other := launch_test_core()
	power_test_acquires, power_test_cleanups, power_test_count = 0, 0, 0
	testing.expect(t, setPowerEventHandler(&core, power_test_receive) == .Unavailable)
	core.symbols.electrobunSetPowerEventHandler = power_test_set
	testing.expect(t, setPowerEventHandler(&core, power_test_receive) == .Ok)
	other.symbols.electrobunSetPowerEventHandler = proc "c" (_: PowerEventHandler) -> u32 { return 4 }
	testing.expect(t, setPowerEventHandler(&other, power_test_receive) == .Failed)
	testing.expect(t, power_test_count == 0 && power_test_handler != nil)
	if power_test_handler != nil { power_test_handler(.DidWake, 48, 16, 100) }
	testing.expect(t, power_test_count == 1 && power_test_event == .DidWake)
	testing.expect(t, power_test_state.locked == true && power_test_state.battery_percent == nil)
	core.symbols.electrobunAcquireSleepInhibitor = power_test_acquire
	core.symbols.electrobunReleaseSleepInhibitor = power_test_release
	_, partial := acquireSleepInhibitor(&core, .IdleSystem, "fixture")
	testing.expect(t, partial == .Unavailable)
	core.symbols.electrobunReleaseAllSleepInhibitors = power_test_cleanup
	for reason in ([]string{"", "bad\x00reason", "\xff"}) {
		_, bad := acquireSleepInhibitor(&core, .IdleSystem, reason)
		testing.expect(t, bad == .InvalidArgument)
	}
	testing.expect_value(t, power_test_acquires, 0)
	_, unsupported := acquireSleepInhibitor(&core, .IdleSystem, "fixture")
	testing.expect(t, unsupported == .Unavailable)
	token, acquired := acquireSleepInhibitor(&core, .IdleSystemAndDisplay, "fixture 雪")
	testing.expect(t, acquired == .Ok && token == POWER_TEST_TOKEN)
	testing.expect(t, releaseSleepInhibitor(&core, token) == .Ok)
	testing.expect(t, releaseSleepInhibitor(&core, token) == .InvalidHandle)
	_, again := acquireSleepInhibitor(&core, .IdleSystemAndDisplay, "fixture 雪")
	testing.expect(t, again == .Ok)
	other.symbols.electrobunReleaseAllSleepInhibitors = power_test_cleanup
	coreClose(&other)
	testing.expect(t, power_test_handler != nil && power_test_live != 0 && power_test_cleanups == 0)
	coreClose(&core)
	testing.expect(t, power_test_handler == nil && power_test_live == 0 && power_test_cleanups == 1)
}
