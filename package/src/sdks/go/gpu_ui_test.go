package electrobun

import (
	"os"
	"testing"
)

func TestNativeGPUUI(t *testing.T) {
	path := os.Getenv("ELECTROBUN_UI_TEST_LIB")
	if path == "" {
		t.Skip("set ELECTROBUN_UI_TEST_LIB to a built libElectrobunUI")
	}
	u, err := openGPUUI(path, true)
	if err != nil {
		t.Fatal(err)
	}
	defer u.Close()
	n := 0
	if !u.SetNumber("count", 0) || !u.SetBool("hidden", true) || !u.SetText("label", "Test") || !u.On("bump", func() { n++; u.SetNumber("count", float64(n)); u.SetBool("hidden", false) }) {
		t.Fatal("binding failed")
	}
	if err = u.Mount(`<button id="btn" onclick={bump}>{label} {count}</button><input id="field"><div id="slot" class:hide={hidden}></div>`, `button{display:block;width:90px;height:45px}#slot{width:60px;height:40px}.hide{display:none}`); err != nil {
		t.Fatal(err)
	}
	u.Resize(320, 240, 1)
	u.Update(0)
	if !u.SetValue("#field", "café") {
		t.Fatal("missing field")
	}
	if value, ok := u.Value("#field"); !ok || value != "café" {
		t.Fatal(value)
	}
	btn, ok := u.Bounds("#btn")
	if !ok {
		t.Fatal("missing button")
	}
	for i := 0; i < 2; i++ {
		u.Pointer(1, float32(btn.X+10), float32(btn.Y+10))
		u.Pointer(2, float32(btn.X+10), float32(btn.Y+10))
	}
	if u.Dispatch() != 2 || n != 2 || u.Dispatch() != 0 {
		t.Fatal(n)
	}
	u.Update(0.1)
	if rect, ok := u.Bounds("#slot"); !ok || rect.Width != 60 {
		t.Fatal(rect)
	}
}
