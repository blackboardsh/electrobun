package main

import (
	"testing"

	"electrobun"
	"gomazewgpu.electrobun.dev/src/go/internal/wgpuprobe"
)

func TestMazeRendererOwnsPartialAndCompletePipelines(t *testing.T) {
	create, release := wgpuprobe.Create(), wgpuprobe.Release()
	api := wgpuAPI{
		deviceCreateShaderModule: create, deviceCreateRenderPipeline: create, deviceCreateBuffer: create,
		shaderModuleRelease: release, renderPipelineRelease: release, bufferRelease: release, queueRelease: release,
	}
	core, native := &electrobun.Core{}, &electrobun.WgpuNative{}
	wgpuprobe.Reset(0)
	pipeline, err := createMazePipeline(api, electrobun.WgpuContext{}, 27)
	if err != nil || wgpuprobe.Trace() != "S" {
		t.Fatalf("expected a ready pipeline and a released shader: %v, %q", err, wgpuprobe.Trace())
	}
	active := mazeRenderer{viewID: 1, queue: wgpuprobe.Queue(), pipeline: pipeline}
	// A failed replacement releases its queue and any partial pipeline,
	// leaving the complete renderer intact.
	for i, want := range []string{"Q", "SQ", "PSQ"} {
		wgpuprobe.Reset(i + 1)
		next := mazeRenderer{viewID: 2, queue: wgpuprobe.Queue()}
		next.pipeline, err = createMazePipeline(api, next.context, 27)
		if err == nil {
			t.Fatalf("creation %d unexpectedly succeeded", i+1)
		}
		next.release(core, native, api)
		if next != (mazeRenderer{}) || wgpuprobe.Trace() != want {
			t.Fatalf("creation %d released %q, want %q", i+1, wgpuprobe.Trace(), want)
		}
	}
	wgpuprobe.Reset(0)
	active.release(core, native, api)
	active.release(core, native, api)
	if active != (mazeRenderer{}) || wgpuprobe.Trace() != "BPQ" {
		t.Fatalf("expected one buffer, pipeline and queue release, got %q", wgpuprobe.Trace())
	}
}
