// @ts-nocheck -- Three r165's experimental renderer has no matching public types.
import { defineTest, expect } from "../test-framework/types";
import { GpuWindow, webgpu } from "electrobun/main";
import { readSubmittedSurfacePixel } from "./wgpu-surface-readback";

export const threeAdapterTests = [
  defineTest({
    name: "Three adapter: upstream WebGPURenderer constructor and native frame",
    category: "WebGPU",
    description: "Load Three r165's renderer entry and read back its native color/depth pass",
    timeout: 20000,
    async run({ log }) {
      const win = new GpuWindow({ title: "Three WebGPURenderer regression", frame: { width: 237, height: 157 } });
      const globals = globalThis as any;
      const previousRequest = globals.requestAnimationFrame;
      const previousCancel = globals.cancelAnimationFrame;
      const pending = new Set<ReturnType<typeof setTimeout>>();
      let renderer: any;
      let device: any;
      try {
        // The main-process runtime has no display-scheduled animation callback.
        // This is the same explicit scheduling shim a library host supplies.
        if (!previousRequest) {
          globals.requestAnimationFrame = (callback: (time: number) => void) => {
            const id = setTimeout(() => { pending.delete(id); callback(performance.now()); }, 16);
            pending.add(id);
            return id;
          };
          globals.cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => {
            pending.delete(id);
            clearTimeout(id);
          };
        }
        webgpu.install();
        const canvas = webgpu.utils.createCanvasShim(win);
        const context = canvas.getContext("webgpu");
        // r165 predates the three/webgpu export. Import its real renderer;
        // the ordinary three entry and Electrobun do not export this class.
        const { default: WebGPURenderer } = await import("three/addons/renderers/webgpu/WebGPURenderer.js");
        expect(typeof WebGPURenderer, "upstream renderer constructor").toBe("function");
        renderer = new WebGPURenderer({ canvas, context, antialias: false, alpha: false });
        renderer.setSize(237, 157, false);
        renderer.setClearColor(0xff0000, 1);
        await renderer.init();
        device = renderer.backend.device;
        const pixel = await readSubmittedSurfacePixel(device, context, 237, 157,
          () => renderer.clearAsync(true, true, false));
        expect(pixel, "Three clear reaches the native BGRA surface").toEqual([0, 0, 255, 255]);
        log("Three r165 WebGPURenderer initialized and rendered a native color/depth frame");
      } finally {
        if (renderer?._initialized) renderer.dispose();
        for (const id of pending) clearTimeout(id);
        if (!previousRequest) {
          delete globals.requestAnimationFrame;
          if (previousCancel === undefined) delete globals.cancelAnimationFrame;
          else globals.cancelAnimationFrame = previousCancel;
        }
        (device ?? renderer?.backend?.device)?.destroy();
        win.close();
      }
    },
  }),
];
