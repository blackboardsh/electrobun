// Run with the packaged reader fixture described in ../SIDECARS.md.
package main

import eb ".."
import "core:fmt"
import "core:thread"

main :: proc() {
	core, err := eb.coreLoad()
	if err != .None { fmt.panicf("loading Core failed: %v", err) }
	defer eb.coreClose(&core)
	worker := thread.create_and_start_with_poly_data(&core, exercise)
	if worker == nil { panic("worker unavailable") }
	thread.join(worker)
	thread.destroy(worker)
	fmt.println("Odin sidecar smoke passed")
}

expect :: proc(actual, expected: eb.CoreStatus) {
	if actual != expected { fmt.panicf("expected %v, got %v", expected, actual) }
}

drain :: proc(core: ^eb.Core, id: eb.SidecarHandle, stream: eb.SidecarStream, expected: string) {
	data: [128]u8
	offset := 0
	for {
		used, status := eb.sidecarRead(core, id, stream, data[offset:])
		if status == .WouldBlock {
			status = eb.sidecarReady(core, id, stream)
			if status == .Ok { continue }
		}
		if status == .Closed { break }
		expect(status, .Ok)
		offset += used
	}
	if string(data[:offset]) != expected { panic("unexpected sidecar output") }
}

exercise :: proc(core: ^eb.Core) {
	_, denied := eb.startSidecar(core, {name = "undeclared"})
	expect(denied, .Denied)
	env := make(map[string]string)
	defer delete(env)
	env["READER_MODE"] = "ok"
	// Cancel a child during a 32 MiB stderr transfer without draining its pipe.
	flood, started := eb.startSidecar(core, {name = "reader", args = []string{"flood"}})
	expect(started, .Ok)
	expect(eb.sidecarReady(core, flood, .Stderr), .Ok)
	byte: [1]u8
	first, reading := eb.sidecarRead(core, flood, .Stderr, byte[:])
	expect(reading, .Ok)
	if first != 1 || byte[0] != 'x' { panic("missing flood data") }
	expect(eb.sidecarCancel(core, flood), .Ok)
	expect(eb.sidecarRelease(core, flood), .Ok)

	id, status := eb.startSidecar(core, {name = "reader", args = []string{"text 🐇"}, env = env})
	expect(status, .Ok)
	other, second := eb.startSidecar(core, {name = "reader", args = []string{"linger"}})
	expect(second, .Ok)
	if id == other { panic("helper launches reused the same handle") }
	_, pending := eb.sidecarWait(core, other, 0)
	expect(pending, .WouldBlock)
	expect(eb.sidecarCancel(core, other), .Ok)
	expect(eb.sidecarRelease(core, other), .Ok)

	expect(eb.sidecarReady(core, id, .Stdin), .Ok)
	n, written := eb.sidecarWrite(core, id, []u8{'a', 0, 'b'})
	expect(written, .Ok)
	if n != 3 { panic("partial fixture input") }
	expect(eb.sidecarCloseInput(core, id), .Ok)

	// This fixture produces only a few bytes. Drain arbitrary-volume stdout
	// and stderr concurrently to avoid filling a pipe while reading its peer.
	drain(core, id, .Stdout, "a\x00b")
	drain(core, id, .Stderr, "text 🐇ok")
	exit, done := eb.sidecarWait(core, id, 5000)
	expect(done, .Ok)
	if exit.kind != .Exited || exit.code != 17 { panic("unexpected reader exit") }
	expect(eb.sidecarRelease(core, id), .Ok)
	expect(eb.sidecarRelease(core, id), .InvalidHandle)
}
