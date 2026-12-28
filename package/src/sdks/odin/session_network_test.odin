package electrobun

import "core:encoding/json"
import "core:testing"

// Inspect only serialized arguments to a local stub, never open a connection.
network_test_data: [1024]u8
network_test_size, network_test_calls: int
network_test_response: string
network_test_configure :: proc "c" (name, config: cstring) -> u32 {
	network_test_calls += 1
	if string(name) != "persist:fixture" { return 2 }
	network_test_size = copy(network_test_data[:], string(config))
	return 0
}

@(test)
session_network_omits_absent_fields_and_keeps_rule_order :: proc(t: ^testing.T) {
	core := Core{allocator=context.allocator}
	network_test_calls = 0
	config := SessionNetworkConfig{rules={
		{origin="https://app.invalid", method="GET", action=.observe},
		{origin="https://block.invalid", action=.block},
		{origin="https://api.invalid", action=.setHeader, name="X-Electrobun-Client", value="desktop"},
	}}
	testing.expect(t, configureSessionNetwork(&core, "persist:fixture", config) == .Unavailable)
	core.symbols.electrobunConfigureSessionNetwork = network_test_configure
	testing.expect(t, configureSessionNetwork(&core, "bad\x00name", config) == .InvalidArgument)
	testing.expect(t, configureSessionNetwork(&core, "persist:fixture", {}) == .InvalidArgument)
	config.rules[2].name = "X-Unsupported"
	testing.expect(t, configureSessionNetwork(&core, "persist:fixture", config) == .InvalidArgument)
	config.rules[2].name = "X-Electrobun-Client"
	testing.expect_value(t, network_test_calls, 0)
	testing.expect(t, configureSessionNetwork(&core, "persist:fixture", config) == .Ok)
	wire, err := json.parse(network_test_data[:network_test_size], .JSON)
	testing.expect(t, err == .None)
	defer json.destroy_value(wire)
	obj := wire.(json.Object)
	testing.expect(t, "proxy" not_in obj)
	rules := obj["rules"].(json.Array)
	testing.expect(t, len(rules) == 3)
	testing.expect_value(t, rules[0].(json.Object)["action"].(json.String), "observe")
	block := rules[1].(json.Object)
	testing.expect(t, "method" not_in block && "name" not_in block && "value" not_in block)
	testing.expect_value(t, rules[2].(json.Object)["action"].(json.String), "setHeader")
	testing.expect(t, configureSessionNetwork(&core, "used", {proxy="http://127.0.0.1:8080"}) == .Denied)
}

@(test)
session_network_counts_preserve_null_and_zero :: proc(t: ^testing.T) {
	core: Core
	_, old := readSessionNetwork(&core, "fixture")
	testing.expect(t, old == .Unavailable)
	core.symbols.electrobunReadSessionNetwork = proc "c" (name: cstring, dst: [^]u8, capacity: u32, used: ^u32) -> u32 {
		if string(name) != "fixture" || capacity != 2048 { return 5 }
		used^ = u32(copy(dst[:capacity], network_test_response))
		return 0
	}
	network_test_response = `{"matches":[null,0,9007199254740991]}`
	state, read := readSessionNetwork(&core, "fixture")
	testing.expect(t, read == .Ok && state.count == 3 && state.matches[0] == nil)
	testing.expect(t, state.matches[1] != nil && state.matches[1] == u64(0) && state.matches[2] == u64(9007199254740991))
	network_test_response = `{"matches":[]}`
	proxy, ok := readSessionNetwork(&core, "fixture")
	testing.expect(t, ok == .Ok && proxy.count == 0)
	for bad in ([]string{`{"matches":[9007199254740992]}`, `{"matches":[-1]}`, `{"matches":[1,]}`, `{"matches":[false]}`, `{}`}) {
		network_test_response = bad
		_, invalid := readSessionNetwork(&core, "fixture")
		testing.expect(t, invalid == .Failed)
	}
}
