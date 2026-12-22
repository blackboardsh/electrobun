# Experimental Thunder ray queries

A compute shader can trace a ray against instanced triangles and use the
intersection immediately. The moving shadows in [the demo](../../../../../templates/spark-bvh/shadows.wgsl)
are computed on the GPU. A GPU blit snapshots the packed triangles for Thunder's
existing vertex shader. No hit data returns to the CPU during animation.

## Run the demo

For inline queries, use macOS 14 or newer with a device reporting Metal ray tracing. M1 and M2 are supported. Build from this checkout with the repository
Zig compiler, Xcode command line tools, Node, Python 3 and naga-cli 30.0.2.
Install the Spark compiler dependencies in `package/src/browser/hop` first.
From this directory, set `ZIG` and `NAGA` to absolute executable paths if
they aren't on PATH. Point the script at the macOS devkit bin directory
containing libNativeWrapper.dylib and libasar.dylib.

```sh
./run.sh /absolute/path/to/bin
```

Drag horizontally to rotate two triangles between a point light and a floor.
Without inline support the desktop example switches to RayBatch automatically.
For an app built with Hutch, run the following before building with a devkit
containing this runner and SDK. Keep bundleThunder enabled.

```sh
python3 compile.py ../../../../../templates/spark-bvh/shadows.wgsl --spark ../../../../../templates/spark-bvh/shaders.ts
cd ../../../../../templates/spark-bvh
hutch electrobun dev
```

## Portable batches

Use `RayBatch` or `bvh.h` for automatic backend selection and CPU retry.
`generate.py` builds Metal from batch.wgsl and SPIR-V and HLSL from traversal.wgsl.
Compile test_batch.cpp with metal.mm on macOS or bvh.cpp elsewhere.
Pass the expected backend ID to prevent CPU fallback from masking a failure.
Linux can opt into software Vulkan with THUNDER_TEST_SOFTWARE_VK=1.
Compile with THUNDER_TEST_WARP and link dxgi to test DirectX 12 on WARP.
Compile bvh.cpp with THUNDER_CPU_ONLY to test CPU traversal.

## Inline Metal interface

Import `RayScene` from `electrobun/thunder`. Check `RayScene.supported()` first.
Spark OS, UI-only builds, older GPUs and other native platforms report false.
Use the [C ABI](thunder_ray.h) to embed the same Metal implementation in
another native host. Access each scene from one thread.

* `RayScene.create(xyz, indices, shader)` returns a scene or null. Use packed
  float32 positions and uint32 triangle indices. The mesh is opaque. One
  scene per Spark guest, up to 1,048,576 vertices and 1,048,576 triangles.
* `scene.instances(transforms)` takes 12 floats per instance, the three basis
  columns followed by translation. It replaces the instance acceleration
  structure atomically, reusing the original mesh. Maximum 65,536 instances.
* `scene.write(arrayBuffer)` and `scene.read(arrayBuffer)` transfer the full
  fixed-size storage binding, up to 16 MiB. Match the WGSL structure layout.
  Readback is optional.
* `scene.dispatch(n)` launches n one-thread workgroups (up to 1,048,576).
  Build and dispatch wait for completion. This first version favors simple
  ordering over throughput. Size the invocation grid to the shader's data.
* During a standard Thunder frame, `scene.present(vertexCount)` consumes
  triangle-list data from the start of storage, seven floats per vertex
  (x, y, z, w, red, green, blue). Limit 98,304 vertices. Use one presentation
  per frame. This excludes programmable overlay passes and CPU scene output.
* These operations return booleans. Dispose the scene with `scene.dispose()`.
  Disposed handles cannot address subsequent allocations.

Write one `@compute @workgroup_size(1) fn trace` with
`enable wgpu_ray_query;`, an acceleration structure called `scene` at
group 0 binding 0 and fixed-size read_write storage called `hits` at
group 0 binding 1. See [the minimal fixture](query.wgsl).
The pinned Naga CLI emits placeholder Metal bindings. The build script
assigns the two slots and rejects other resource layouts. Name the query
`q` because Naga generates a Metal local named `ray`. The CLI can also
emit SPIR-V 1.4 for translation checks. The portable Vulkan path uses a separate compute shader.
Only compile and load trusted application shaders. This native extension
does not share WebGPU devices, bind groups or browser security guarantees.

## Verification

```sh
./test.sh "$PWD/Inline.gputrace"    # use a new capture path, or omit for no capture
./run.sh /absolute/path/to/bin --test --hardware
# On a VM without ray support
./run.sh /absolute/path/to/bin --test
```

The Metal test exits 77 when unsupported. It checks misses, near/far hits,
IDs, barycentric coordinates, invalid inputs, replacement transforms, BLAS
reuse and the shadow output. The runner test checks browser fallback and
exits after eight frames, asserting the expected capability.

On December 22, 2026 an Apple M4 Max (40 GPU cores, macOS 27.0.1 build
26A434, Metal 4) ran the Metal fixture with API validation and GPU capture.
Both sets of four queries matched the reference. The shadow test counted
8,293 lit and 923 occluded tiles. In one uncaptured run shader compilation
plus mesh construction took 104 ms, the first TLAS build 5.47 ms and
the first dispatch including the wait 16.56 ms. Rebuilding the TLAS and
dispatching again took 0.75 ms and 0.21 ms respectively. These host timings
include synchronization. They are not a throughput benchmark. Metal capture
confirms commands on a capable device. Dedicated traversal-unit utilization
was not independently measured.

The same aarch64 macOS Spark runner completed the eight-frame app smoke
test on the M4 Max with Metal API validation and on an Apple Paravirtual
device through the unsupported branch. The browser guest also selected the
unsupported branch. These checks exercise startup, dispatch and submission.
They do not verify the final display pixels or guarantee frame rate.
