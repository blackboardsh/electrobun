// @ts-nocheck
import { defineTest, expect, sleep } from "../test-framework/types";
import * as babylon from "@babylonjs/core";
import { BrowserWindow, GpuWindow, WGPUView, webgpu } from "electrobun/main";
import { readSubmittedSurfacePixel } from "./wgpu-surface-readback";

const TextureUsage = {
  RenderAttachment: 0x10,
};


export const babylonAdapterTests = [
  defineTest({
    name: "Babylon adapter: embedded view renders before and after resize",
    category: "Babylon",
    description: "Read back real Babylon color/depth passes from a non-window-sized WGPU surface",
    timeout: 20000,
    async run({ log }) {
      const win = new BrowserWindow({
        title: "Embedded Babylon regression",
        frame: { width: 420, height: 320 },
        html: `<!doctype html><html><body style="margin:0"><electrobun-wgpu id="gpu" style="display:block;position:absolute;left:12px;top:18px;width:217px;height:113px"></electrobun-wgpu>
          <script>setInterval(() => {
            const tag = document.getElementById("gpu");
            if (tag.wgpuViewId == null) return;
            const r = tag.getBoundingClientRect();
            window.__electrobunSendToHost({ gpuTagFrame: { id: tag.wgpuViewId,
              frame: { x: r.x, y: r.y, width: r.width, height: r.height } } });
          }, 25);</script></body></html>`,
      });
      let view: WGPUView | undefined;
      let engine: babylon.WebGPUEngine | undefined;
      let device: any;
      let tagFrame: { id: number; frame: { x: number; y: number; width: number; height: number } } | undefined;
      win.webview.on("host-message", (event: any) => {
        tagFrame = event.data.detail.gpuTagFrame ?? tagFrame;
      });
      try {
        webgpu.install();
        const waitForTagFrame = async (width: number, height: number) => {
          const deadline = Date.now() + 10000;
          while (Date.now() < deadline) {
            if (tagFrame?.frame.width === width && tagFrame.frame.height === height) {
              // The core owns tag-created native views. Adopt the ID and frame
              // reported by the real DOM element, as the playground does.
              const current = WGPUView.adoptExisting(tagFrame.id, {
                windowId: win.id, autoResize: false, frame: tagFrame.frame,
              });
              if (current?.ptr) {
                current.frame = { ...tagFrame.frame };
                return current;
              }
            }
            await sleep(25);
          }
          throw new Error(`DOM WGPU tag did not reach ${width}x${height}`);
        };
        view = await waitForTagFrame(217, 113);
        const canvas = webgpu.utils.createCanvasShim(view);
        const context = canvas.getContext("webgpu");
        engine = new babylon.WebGPUEngine(canvas as any, { antialias: false });
        await engine.initAsync();
        device = (engine as any)._device;
        for (const [width, height] of [[217, 113], [389, 191]]) {
          win.webview.executeJavascript(`Object.assign(document.getElementById("gpu").style, { width: "${width}px", height: "${height}px" })`);
          await waitForTagFrame(width, height);
          engine.setSize(width, height);
          expect(engine.getRenderWidth()).toBe(width);
          expect(engine.getRenderHeight()).toBe(height);
          const pixel = await readSubmittedSurfacePixel(device, context, width, height, () => {
            engine!.beginFrame();
            // Includes Babylon's depth attachment, the original #305 mismatch.
            engine!.clear(new babylon.Color4(1, 0, 0, 1), true, true, true);
            engine!.endFrame();
          });
          expect(pixel, "Babylon clear reaches the native BGRA surface").toEqual([0, 0, 255, 255]);
          log(`Babylon rendered and read back embedded ${width}x${height}`);
        }
      } finally {
        const liveDevice = device ?? (engine as any)?._device;
        try {
          // Babylon dispose assumes initialization reached its helper setup.
          if (device) engine?.dispose();
        } finally {
          try {
            view?.remove();
          } finally {
            try { liveDevice?.destroy(); } finally { win.close(); }
          }
        }
      }
    },
  }),
  defineTest({
    name: "Babylon adapter: textured quad",
    category: "Babylon",
    description: "Initialize Babylon WebGPU and render a textured quad",
    timeout: 20000,
    async run({ log }) {
      if (!webgpu?.createContext) {
        log("WebGPU adapter not available; skipping test");
        return;
      }

      const win = new GpuWindow({
        title: "Babylon Adapter Test",
        frame: { width: 360, height: 240, x: 160, y: 160 },
        titleBarStyle: "default",
        transparent: false,
      });

      try {
        webgpu.install();
        const canvas = webgpu.utils.createCanvasShim(win);
        const engine = new babylon.WebGPUEngine(canvas as any, { antialias: false });
        await engine.initAsync();

        const scene = new babylon.Scene(engine);
        scene.clearColor = new babylon.Color4(0.05, 0.05, 0.08, 1);

        const camera = new babylon.FreeCamera(
          "camera",
          new babylon.Vector3(0, 0, -3),
          scene,
        );
        camera.inputs.clear();
        camera.setTarget(babylon.Vector3.Zero());

        const light = new babylon.HemisphericLight(
          "light",
          new babylon.Vector3(0, 1, 0),
          scene,
        );
        light.intensity = 0.9;

        const width = 64;
        const height = 4;
        const data = new Uint8Array(width * height * 4);
        for (let i = 0; i < data.length; i += 4) {
          data[i] = 220;
          data[i + 1] = 140;
          data[i + 2] = 40;
          data[i + 3] = 255;
        }

        const texture = new babylon.RawTexture(
          data,
          width,
          height,
          babylon.Engine.TEXTUREFORMAT_RGBA,
          scene,
          false,
          false,
          babylon.Texture.NEAREST_SAMPLINGMODE,
          babylon.Engine.TEXTURETYPE_UNSIGNED_INT,
        );

        const material = new babylon.StandardMaterial("mat", scene);
        material.diffuseTexture = texture;
        material.emissiveColor = new babylon.Color3(1, 1, 1);
        material.specularColor = babylon.Color3.Black();

        const quad = babylon.MeshBuilder.CreatePlane("quad", { size: 1.5 }, scene);
        quad.material = material;

        engine.runRenderLoop(() => {
          scene.render();
        });

        await sleep(250);
        expect(scene.meshes.length).toBeGreaterThan(0);
        log(`Babylon rendered ${scene.meshes.length} meshes`);
        engine.stopRenderLoop();
        engine.dispose();
      } finally {
        win.close();
      }
    },
  }),
];
