// This example doubles as a smoke test. Build into a native Electrobun
// executable directory with the WGPU and UI libraries beside main.
package main

import (
	"crypto/rand"
	"electrobun"
	"fmt"
	"time"
)

func check(err error) {
	if err != nil {
		panic(err)
	}
}
func main() {
	core, err := electrobun.LoadCore()
	check(err)
	go func() {
		time.Sleep(200 * time.Millisecond)
		paths, err := electrobun.ResolveBundlePaths()
		check(err)
		check(core.ConfigureWebviewRuntimeFromExecutableDir(paths, 0))
		frame := electrobun.NewRect(0, 0, 480, 320)
		id, err := core.CreateWindow(electrobun.NewWindowOptions("Native GPU UI", electrobun.NewRect(120, 120, 480, 320)))
		check(err)
		view, err := core.CreateWGPUView(electrobun.NewWGPUViewOptions(id, frame))
		check(err)
		ui, err := electrobun.NewGPUUI()
		check(err)
		count := 0
		ui.SetNumber("count", 0)
		ui.On("bump", func() { count++; ui.SetNumber("count", float64(count)) })
		check(ui.Mount(`<button id="btn" onclick={bump}>Count: {count}</button><input id="message"><div id="slot"></div>`, "#slot{width:380px;height:100px}body{background:#24242b}button{width:160px;height:50px;display:block}"))
		check(ui.Attach(core, view))
		check(core.ShowWindow(id, false))
		timeout := time.Now().Add(8 * time.Second)
		for ui.Frames() == 0 && time.Now().Before(timeout) {
			time.Sleep(20 * time.Millisecond)
		}
		if ui.Frames() == 0 {
			panic("no native frame")
		}
		btn, ok := ui.Bounds("#btn")
		if !ok {
			panic("no layout")
		}
		frames := ui.Frames()
		ui.Pointer(1, float32(btn.X+10), float32(btn.Y+10))
		ui.Pointer(2, float32(btn.X+10), float32(btn.Y+10))
		ui.Dispatch()
		if count != 1 {
			panic("action not delivered")
		}
		ui.SetValue("#message", "Native input")
		value, ok := ui.Value("#message")
		if !ok || value != "Native input" {
			panic("input round trip failed")
		}
		for ui.Frames() == frames && time.Now().Before(timeout) {
			time.Sleep(20 * time.Millisecond)
		}
		if ui.Frames() == frames {
			panic("no reactive redraw")
		}
		options := electrobun.NewWebviewOptions(id, "about:blank", electrobun.NewRect(0, 0, 1, 1))
		options.Sandbox = true
		var key [32]byte
		_, err = rand.Read(key[:])
		check(err)
		for i, b := range key {
			if i > 0 {
				options.SecretKey += ","
			}
			options.SecretKey += fmt.Sprint(b)
		}
		options.AutoResize = false
		ready := make(chan struct{}, 1)
		options.Callbacks.DecideNavigation = electrobun.AllowAllNavigation
		options.Callbacks.Event = func(_ uint32, name, data string) {
			fmt.Println("web event", name)
			if name == "did-navigate" || name == "did-finish-load" {
				select {
				case ready <- struct{}{}:
				default:
				}
			}
		}
		web, err := core.CreateWebview(options)
		check(err)
		check(ui.PositionWebview(core, web, "#slot", "[]"))
		select {
		case <-ready:
		case <-time.After(4 * time.Second):
			panic("no webview navigation")
		}
		check(core.RemoveWebview(web))
		fmt.Println("GPU UI native smoke passed", ui.Frames(), value, count)
		ui.Close()
		check(core.RemoveWGPUView(view))
		check(core.CloseWindow(id))
		check(core.StopEventLoop())
	}()
	check(core.RunMainThread(electrobun.AppInfo{Name: "GPU UI", Identifier: "dev.electrobun.native-ui-test", Channel: "dev"}))
}
