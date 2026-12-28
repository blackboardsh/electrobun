package electrobun

import "core:testing"

@(test)
system_appearance_distinguishes_unknown_light_and_false :: proc(t: ^testing.T) {
	core: Core
	_, legacy := getSystemAppearance(&core)
	testing.expect(t, legacy == .Unavailable)
	core.symbols.electrobunGetSystemAppearance = proc "c" (available, flags, accent: ^u32) -> u32 {
		available^, flags^, accent^ = 7, 8, 0
		return 0
	}
	snapshot, ok := getSystemAppearance(&core)
	testing.expect(t, ok == .Ok && snapshot.color_scheme == SystemColorScheme.Light)
	testing.expect(t, snapshot.accent_rgba != nil && snapshot.accent_rgba == u32(0))
	testing.expect(t, snapshot.high_contrast != nil && snapshot.high_contrast == false)
	testing.expect(t, snapshot.reduced_motion == nil)

	core.symbols.electrobunGetSystemAppearance = proc "c" (available, flags, accent: ^u32) -> u32 {
		available^, flags^, accent^ = 15, 13, 0xaabbccdd
		return 9
	}
	empty, failed := getSystemAppearance(&core)
	testing.expect(t, failed == .Closed && empty.color_scheme == nil && empty.accent_rgba == nil)
	testing.expect(t, empty.high_contrast == nil && empty.reduced_motion == nil)
}

appearance_test_handler: SystemAppearanceChangeHandler
appearance_test_snapshot: SystemAppearance
appearance_test_calls: int
appearance_test_set :: proc "c" (handler: SystemAppearanceChangeHandler) -> u32 {
	appearance_test_handler = handler
	return 0
}
appearance_test_change :: proc "c" (available, flags, accent: u32) {
	appearance_test_calls += 1
	appearance_test_snapshot = decodeSystemAppearance(available, flags, accent)
}

@(test)
system_appearance_failed_replacement_keeps_owner_and_detaches_before_close :: proc(t: ^testing.T) {
	first := launch_test_core()
	second := launch_test_core()
	appearance_test_calls = 0
	testing.expect(t, setSystemAppearanceChangeHandler(&first, appearance_test_change) == .Unavailable)
	first.symbols.electrobunSetSystemAppearanceChangeHandler = appearance_test_set
	testing.expect(t, setSystemAppearanceChangeHandler(&first, appearance_test_change) == .Ok)
	second.symbols.electrobunSetSystemAppearanceChangeHandler = proc "c" (_: SystemAppearanceChangeHandler) -> u32 { return 4 }
	testing.expect(t, setSystemAppearanceChangeHandler(&second, appearance_test_change) == .Failed)
	coreClose(&second)
	testing.expect(t, appearance_test_calls == 0 && appearance_test_handler != nil)
	if appearance_test_handler != nil { appearance_test_handler(11, 13, 0x12345680) }
	testing.expect(t, appearance_test_calls == 1 && appearance_test_snapshot.color_scheme == SystemColorScheme.Dark)
	testing.expect(t, appearance_test_snapshot.accent_rgba == u32(0x12345680))
	testing.expect(t, appearance_test_snapshot.high_contrast == nil && appearance_test_snapshot.reduced_motion == true)
	coreClose(&first)
	testing.expect(t, appearance_test_handler == nil)
}
