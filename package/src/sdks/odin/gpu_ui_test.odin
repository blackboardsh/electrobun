package electrobun
import "core:os"
import "core:testing"
@(test)
gpu_ui_test :: proc(t: ^testing.T) {
	path, found := os.lookup_env("ELECTROBUN_UI_TEST_LIB", context.allocator)
	if !found {return}
	defer delete(path)
	ui, err := gpuUIOpen(path, true)
	testing.expect(t, err == .None)
	if err != .None {return}
	defer gpuUIClose(&ui)
	testing.expect(t, gpuUIOn(&ui, "bump", 15))
	testing.expect(t, gpuUISetNumber(&ui,"count",0))
	testing.expect(t, gpuUISetBool(&ui,"hidden",true))
	testing.expect(t, gpuUISetText(&ui,"label","Test"))
	testing.expect(t, gpuUIMount(&ui, `<button id="btn" onclick={bump}>{label} {count}</button><input id="field"><div id="slot" class:hide={hidden}></div>`, "button{display:block;width:90px;height:45px}#slot{width:60px;height:40px}.hide{display:none}") == .None)
	gpuUIResize(&ui,320,240,1)
	gpuUIUpdate(&ui,0)
	testing.expect(t, gpuUISetValue(&ui,"#field","café"))
	value, ok := gpuUIValue(&ui,"#field")
	defer delete(value)
	testing.expect(t, ok && value == "café")
	btn, valid := gpuUIBounds(&ui,"#btn")
	testing.expect(t, valid)
	for kind in u8(1)..=2 {gpuUIPointer(&ui,kind,f32(btn.x+10),f32(btn.y+10))}
	testing.expect(t,gpuUIPollAction(&ui)==15)
	testing.expect(t,gpuUIPollAction(&ui)==0)
	gpuUISetBool(&ui,"hidden",false)
	gpuUIUpdate(&ui,0.1)
	slot, visible := gpuUIBounds(&ui,"#slot")
	testing.expect(t,visible && slot.width==60)
}
