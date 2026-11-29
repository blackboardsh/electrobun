import { ptr } from "bun:ffi";
import { WGPU } from "electrobun/main";
import { expect } from "../test-framework/types";

function encodeTexturePixelCopy(device: any, texture: any, readback: any, x: number, y: number) {
  const native = WGPU.native.symbols;
  expect((Number(native.wgpuTextureGetUsage(texture.ptr)) & 0x01) !== 0,
    "texture supports COPY_SRC readback").toBe(true);
  // Read one pixel with a WebGPU-aligned row stride.
  const source = new ArrayBuffer(32);
  const sourceView = new DataView(source);
  sourceView.setBigUint64(0, BigInt(texture.ptr), true);
  sourceView.setUint32(12, x, true);
  sourceView.setUint32(16, y, true);
  sourceView.setUint32(24, 1, true); // WGPUTextureAspect_All
  const destination = new ArrayBuffer(24);
  const destinationView = new DataView(destination);
  destinationView.setUint32(8, 256, true);
  destinationView.setUint32(12, 1, true);
  destinationView.setBigUint64(16, BigInt(readback.ptr), true);
  const extent = new Uint32Array([1, 1, 1]);
  const copy = device.createCommandEncoder();
  native.wgpuCommandEncoderCopyTextureToBuffer(copy.ptr, ptr(source), ptr(destination), ptr(extent));
  return copy.finish();
}

/** Read a retained offscreen texture after its rendering commands were submitted. */
export async function readTexturePixel(device: any, texture: any, x: number, y: number): Promise<number[]> {
  const readback = device.createBuffer({ size: 256, usage: 0x01 | 0x08 });
  try {
    device.queue.submit([encodeTexturePixelCopy(device, texture, readback, x, y)]);
    await readback.mapAsync(1);
    return Array.from(new Uint8Array(readback.getMappedRange()).slice(0, 4));
  } finally {
    readback.destroy();
  }
}

/** Copy the library's submitted surface before the adapter presents it.
 * A successful readback proves the real render/depth attachments validated;
 * counting meshes or inspecting JS dimensions alone misses a rejected pass.
 */
export async function readSubmittedSurfacePixel(
  device: any,
  context: any,
  width: number,
  height: number,
  render: () => void | Promise<void>,
): Promise<number[]> {
  const native = WGPU.native.symbols;
  const readback = device.createBuffer({ size: 256, usage: 0x01 | 0x08 });
  const originalSubmit = device.queue.submit;
  const originalGetTexture = context.getCurrentTexture;
  let surfaceAcquired = false;
  let copied = false;
  try {
    context.getCurrentTexture = function () {
      surfaceAcquired = true;
      return originalGetTexture.call(this);
    };
    device.queue.submit = function (buffers: any[]) {
      // Three may first submit an offscreen tone-mapping/color-space pass.
      if (copied || !surfaceAcquired) return originalSubmit.call(this, buffers);
      const texture = context.getCurrentTexture();
      expect(Number(native.wgpuTextureGetWidth(texture.ptr)), "library surface width").toBe(width);
      expect(Number(native.wgpuTextureGetHeight(texture.ptr)), "library surface height").toBe(height);
      const command = encodeTexturePixelCopy(device, texture, readback,
        Math.floor(width / 2), Math.floor(height / 2));
      copied = true;
      return originalSubmit.call(this, [...buffers, command]);
    };
    await render();
    expect(copied, "library submitted a frame").toBe(true);
    await readback.mapAsync(1);
    return Array.from(new Uint8Array(readback.getMappedRange()).slice(0, 4));
  } finally {
    device.queue.submit = originalSubmit;
    context.getCurrentTexture = originalGetTexture;
    readback.destroy();
  }
}
