package main

import (
	"fmt"
	"os"

	eb "electrobun"
)

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func drain(child *eb.Sidecar, stream eb.SidecarStream, expected string) {
	// Only a few bytes are sent on either output stream by this fixture.
	var data [64]byte
	used := 0
	for {
		n, err := child.ReadOutput(stream, data[used:])
		if err == eb.SidecarWouldBlock {
			// EOF can arrive between a nonblocking read and the wait.
			if ready := child.WaitReady(stream); ready != eb.SidecarClosed {
				check(ready)
			}
			continue
		}
		if err == eb.SidecarClosed {
			break
		}
		check(err)
		used += n
	}
	if string(data[:used]) != expected {
		panic(fmt.Sprintf("unexpected stream %d bytes %x", stream, data[:used]))
	}
}

func exercise(core *eb.Core) {
	if child, err := core.StartSidecar(eb.SidecarOptions{Name: "undeclared"}); err != eb.SidecarDenied {
		if child != nil {
			check(child.Release())
		}
		panic(fmt.Sprintf("unexpected undeclared result %v", err))
	}
	reader, err := core.StartSidecar(eb.SidecarOptions{
		Name: "reader", Args: []string{"text 🐇"}, Env: map[string]string{"READER_MODE": "ok"},
	})
	check(err)
	defer func() { check(reader.Release()) }()
	other, err := core.StartSidecar(eb.SidecarOptions{Name: "reader", Args: []string{"linger"}})
	check(err)
	if reader.ID() == other.ID() {
		panic("duplicate helper ID")
	}
	if _, err := other.Wait(0); err != eb.SidecarWouldBlock {
		panic(fmt.Sprintf("unexpected linger wait %v", err))
	}
	check(other.Cancel())
	check(other.Release())

	check(reader.WaitReady(eb.SidecarStdin))
	n, err := reader.WriteInput([]byte("a\x00b"))
	check(err)
	if n != 3 {
		panic("short write")
	}
	check(reader.CloseInput())
	drain(reader, eb.SidecarStdout, "a\x00b")
	drain(reader, eb.SidecarStderr, "text 🐇ok")
	exit, err := reader.Wait(5000)
	check(err)
	if exit.Kind != eb.SidecarExited || exit.Code != 17 {
		panic(fmt.Sprintf("unexpected exit %+v", exit))
	}
}

func main() {
	core, err := eb.LoadCore()
	check(err)
	done := make(chan struct{})
	go func() {
		exercise(core)
		close(done)
	}()
	<-done
	fmt.Fprintln(os.Stderr, "PASS packaged-parent go")
}
