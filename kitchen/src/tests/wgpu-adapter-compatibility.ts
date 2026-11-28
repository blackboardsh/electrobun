// Shared by the Kitchen runner and the native headless regression probe.
export async function checkWebgpuBrowserCompatibility(device: any) {
  const g = globalThis as any;
  const check = (condition: boolean, message: string) => {
    if (!condition) throw new Error(`WebGPU compatibility: ${message}`);
  };
  check(g.GPUBufferUsage?.UNIFORM === 0x40 && g.GPUShaderStage?.COMPUTE === 4 &&
    g.GPUTextureUsage?.RENDER_ATTACHMENT === 0x10 && g.GPUMapMode?.READ === 1 &&
    g.GPUColorWrite?.ALL === 15, "standard numeric flag globals are installed");
  const resources: Array<() => void> = [];
  const keep = (resource: any, method = "release") => {
    resources.push(() => resource[method]());
    return resource;
  };
  try {
    const initialized = keep(device.createBuffer({ size: 16,
      usage: g.GPUBufferUsage.UNIFORM | g.GPUBufferUsage.COPY_DST, mappedAtCreation: true }), "destroy");
    check(initialized.mapState === "mapped", "mappedAtCreation reports mapped");
    new Uint32Array(initialized.getMappedRange())[0] = 7;
    initialized.unmap();
    check(initialized.mapState === "unmapped", "unmap resets the mapping state");

    const module = keep(device.createShaderModule({ code: `
      @vertex fn generated_vertex(@builtin(vertex_index) index: u32) -> @builtin(position) vec4f {
        var positions = array<vec2f, 3>(vec2f(-1, -1), vec2f(3, -1), vec2f(-1, 3));
        return vec4f(positions[index], 0, 1);
      }
      @fragment fn generated_fragment() -> @location(0) vec4f { return vec4f(1, 0, 0, 1); }
    ` }));
    const render = keep(device.createRenderPipeline({ layout: "auto", vertex: { module },
      fragment: { module, targets: [{ format: "rgba8unorm", writeMask: g.GPUColorWrite.ALL }] } }));
    const computeModule = keep(device.createShaderModule({ code: `
      @group(0) @binding(0) var<storage, read_write> result: array<u32>;
      @compute @workgroup_size(1) fn generated_compute() { result[0] = 42u; }
    ` }));
    const compute = keep(device.createComputePipeline({ layout: "auto", compute: { module: computeModule } }));
    const output = keep(device.createBuffer({ size: 16,
      usage: g.GPUBufferUsage.STORAGE | g.GPUBufferUsage.COPY_SRC }), "destroy");
    const readback = keep(device.createBuffer({ size: 16,
      usage: g.GPUBufferUsage.MAP_READ | g.GPUBufferUsage.COPY_DST }), "destroy");
    const layout = keep(compute.getBindGroupLayout(0));
    const group = keep(device.createBindGroup({ layout, entries: [{ binding: 0, resource: { buffer: output } }] }));
    const texture = keep(device.createTexture({ size: { width: 4, height: 4 }, format: "rgba8unorm",
      usage: g.GPUTextureUsage.RENDER_ATTACHMENT }), "destroy");
    const view = keep(texture.createView());
    const encoder = device.createCommandEncoder();
    const renderPass = encoder.beginRenderPass({ colorAttachments: [{ view,
      clearValue: { r: 0, g: 0, b: 0, a: 1 }, loadOp: "clear", storeOp: "store" }] });
    renderPass.setPipeline(render);
    renderPass.draw(3);
    renderPass.end();
    const computePass = encoder.beginComputePass();
    computePass.setPipeline(compute);
    computePass.setBindGroup(0, group);
    computePass.dispatchWorkgroups(1);
    computePass.end();
    encoder.copyBufferToBuffer(output, 0, readback, 0, 16);
    device.queue.submit([encoder.finish()]);
    await readback.mapAsync(g.GPUMapMode.READ);
    check(readback.mapState === "mapped", "successful mapAsync reports mapped");
    // Render and compute share one command buffer. An invalid inferred entry
    // point in any of the three stages invalidates the entire submission.
    const mappedResult = readback.getMappedRange();
    const result = new Uint32Array(mappedResult)[0];
    check(result === 42, `inferred render and compute stages execute (got ${result}, ${mappedResult.byteLength} mapped bytes)`);
    readback.unmap();
    check(readback.mapState === "unmapped", "readback unmaps after use");
  } finally {
    for (const release of resources.reverse()) release();
  }
}
