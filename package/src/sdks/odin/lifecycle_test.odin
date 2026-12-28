package electrobun

import "core:testing"
import "core:encoding/json"

lifecycle_get :: proc "c" (state: ^u32) -> u32 {
	state^ = 3
	return 0
}

lifecycle_set :: proc "c" (enabled: bool, state: ^u32) -> u32 {
	state^ = enabled ? 2 : 0
	return enabled ? 2 : 0
}

@(test)
login_item_preserves_pending_approval :: proc(t: ^testing.T) {
	core: Core
	_, missing := getLoginItem(&core)
	testing.expect_value(t, missing, CoreStatus.Unavailable)
	_, missing_set := setLoginItem(&core, true)
	testing.expect_value(t, missing_set, CoreStatus.Unavailable)
	core.symbols.electrobunGetLoginItem = lifecycle_get
	core.symbols.electrobunSetLoginItem = lifecycle_set
	current, query := getLoginItem(&core)
	testing.expect(t, query == .Ok && current == .NotFound)
	pending, denied := setLoginItem(&core, true)
	testing.expect(t, denied == .Denied && pending == .RequiresApproval)
	after, disabled := setLoginItem(&core, false)
	testing.expect(t, disabled == .Ok && after == .Disabled)
	core.symbols.electrobunGetLoginItem = proc "c" (_: ^u32) -> u32 { return 0 }
	_, invalid := getLoginItem(&core)
	testing.expect(t, invalid == .Failed)
}

lifecycle_payload: [256]u8
lifecycle_size, lifecycle_calls, lifecycle_checks: int
lifecycle_launch :: proc "c" (data: [^]u8, size: u32) -> u32 {
	lifecycle_calls += 1
	lifecycle_size = copy(lifecycle_payload[:], data[:size])
	return 4
}

@(test)
relaunch_veto_and_argument_boundaries :: proc(t: ^testing.T) {
	core := Core{allocator = context.allocator}
	lifecycle_calls, lifecycle_checks = 0, 0
	approve :: proc() -> bool { lifecycle_checks += 1; return true }
	veto :: proc() -> bool { lifecycle_checks += 1; return false }
	testing.expect(t, relaunch(&core, nil, approve) == .Unavailable)
	core.symbols.electrobunRelaunchApproved = lifecycle_launch
	testing.expect(t, relaunch(&core, nil, nil) == .InvalidArgument)
	testing.expect(t, relaunch(&core, {"\x00"}, approve) == .InvalidArgument)
	testing.expect(t, relaunch(&core, {"\xff"}, approve) == .InvalidArgument)
	many: [4097]string
	testing.expect(t, relaunch(&core, many[:], approve) == .InvalidArgument)
	escaped: [34000]u8
	for &c in escaped { c = '\n' }
	testing.expect(t, relaunch(&core, {string(escaped[:])}, approve) == .InvalidArgument)
	testing.expect(t, relaunch(&core, nil, veto) == .Cancelled)
	testing.expect(t, lifecycle_calls == 0 && lifecycle_checks == 1)
	testing.expect(t, relaunch(&core, nil, approve) == .Failed)
	testing.expect_value(t, string(lifecycle_payload[:lifecycle_size]), "[]")
	args := []string{"", "--", "--x", "--x", "雪 🐇"}
	testing.expect(t, relaunch(&core, args, approve) == .Failed)
	testing.expect(t, lifecycle_calls == 2 && lifecycle_checks == 3)
	payload, err := json.parse_string(string(lifecycle_payload[:lifecycle_size]), spec = .JSON)
	testing.expect_value(t, err, json.Error.None)
	defer json.destroy_value(payload)
	actual := payload.(json.Array)
	testing.expect_value(t, len(actual), len(args))
	for arg, i in actual { testing.expect_value(t, arg.(json.String), args[i]) }
}
