package main

import "core:testing"
import electrobun "electrobun_sdk:electrobun"

// Each setup or frame allocates A, B, C, D in order. T is the surface
// texture and Q the queue. E records where the pass ended.
probe_handles := [4]u8{'A', 'B', 'C', 'D'}
probe_texture: u8 = 'T'
probe_queue: u8 = 'Q'
probe_created, probe_fail, probe_count: int
probe_trace: [16]u8
probe_status: u32

probe_create :: proc "c" (_: rawptr, _: rawptr) -> rawptr {
	probe_created += 1
	if probe_created == probe_fail { return nil }
	return &probe_handles[probe_created-1]
}

probe_release :: proc "c" (p: rawptr) {
	probe_trace[probe_count] = (^u8)(p)^
	probe_count += 1
}

@(test)
renderer_owns_partial_pipelines_and_frame_handles :: proc(t: ^testing.T) {
	core: electrobun.Core
	core.symbols.electrobun_core_last_error = proc "c" () -> cstring { return "" }
	core.symbols.wgpuSurfaceGetCurrentTextureMainThread = proc "c" (_: rawptr, out: rawptr) {
		surface := (^Wgpu_Surface_Texture)(out)
		surface.texture = &probe_texture
		surface.status = probe_status
	}
	core.symbols.wgpuSurfacePresentMainThread = proc "c" (_: rawptr) -> i32 { return 1 }

	api := Wgpu_Api{
		device_create_shader_module = probe_create,
		device_create_render_pipeline = probe_create,
		device_create_buffer = probe_create,
		texture_create_view = probe_create,
		device_create_command_encoder = probe_create,
		command_encoder_begin_render_pass = probe_create,
		command_encoder_finish = probe_create,
		shader_module_release = probe_release,
		buffer_release = probe_release,
		render_pipeline_release = probe_release,
		queue_release = probe_release,
		texture_release = probe_release,
		texture_view_release = probe_release,
		command_encoder_release = probe_release,
		render_pass_encoder_release = probe_release,
		command_buffer_release = probe_release,
		instance_process_events = proc "c" (_: rawptr) {},
		queue_write_buffer = proc "c" (_: rawptr, _: rawptr, _: u64, _: rawptr, _: u64) {},
		queue_submit = proc "c" (_: rawptr, _: u64, _: rawptr) {},
		render_pass_encoder_set_pipeline = proc "c" (_: rawptr, _: rawptr) {},
		render_pass_encoder_set_vertex_buffer = proc "c" (_: rawptr, _: u32, _: rawptr, _: u64, _: u64) {},
		render_pass_encoder_end = proc "c" (_: rawptr) {
			probe_trace[probe_count] = 'E'
			probe_count += 1
		},
	}

	native: electrobun.WgpuNative
	active := Gpu_Renderer{queue = &probe_queue}
	probe_created, probe_fail, probe_count = 0, 0, 0
	ready, ok := create_particle_pipeline(api, active.ctx, active.queue, DEFAULT_SURFACE_FORMAT)
	testing.expect(t, ok)
	active.pipeline = ready
	testing.expect_value(t, string(probe_trace[:probe_count]), "A")

	// Failed second buffer creation releases the first buffer, pipeline and
	// shader. Retrying a failed replacement must leave the live view usable.
	probe_created, probe_fail, probe_count = 0, 4, 0
	partial, created := create_particle_pipeline(api, active.ctx, active.queue, DEFAULT_SURFACE_FORMAT)
	testing.expect(t, !created && partial == Gpu_Pipeline{})
	testing.expect_value(t, string(probe_trace[:probe_count]), "CBA")

	for want, index in ([]string{"T", "ECBAT", "ECDBAT"}) {
		probe_created, probe_count = 0, 0
		probe_status = index == 0 ? 3 : 1
		probe_fail = index == 1 ? 4 : 0
		presented := render_frame(&core, api, active.ctx, active.pipeline, active.queue, nil, 0)
		testing.expect(t, presented == (index == 2))
		testing.expect_value(t, string(probe_trace[:probe_count]), want)
	}
	probe_count = 0
	release_renderer(&active, &core, &native, api)
	release_renderer(&active, &core, &native, api)
	testing.expect_value(t, string(probe_trace[:probe_count]), "DCBQ")
	testing.expect(t, active == Gpu_Renderer{})
}
