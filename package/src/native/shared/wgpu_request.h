#pragma once

#include "dawn/webgpu.h"
#include <chrono>

#if !defined(_WIN32)
#pragma GCC visibility push(hidden)
#endif
namespace electrobun::wgpu {

using Lookup = WGPUProc (*)(const char* name);
using Task = void (*)(void*);
using Dispatch = void (*)(Task task, void* context);
enum class AdapterMode { Default, D3D12Interop };

// Dispatch runs the supplied task once on the UI thread before returning,
// or skips it if submission is unavailable. Never enqueue the task for later.
// The instance and optional surface are borrowed. The caller owns each nonzero
// handle in [adapter, device], including the adapter on a device request error.
// Invalid input, failed dispatch and expiry leave both output slots zero.
void createAdapterDevice(Lookup lookup, Dispatch dispatch, void* instance, void* surface,
                         void* outAdapterDevice, WGPUUncapturedErrorCallback onError,
                         AdapterMode mode = AdapterMode::Default,
                         std::chrono::milliseconds timeout = std::chrono::seconds(30));

// The cube submits on the UI thread and polls once per frame. Each non-null
// request must be consumed once when ready or retired without taking a result.
// No callback depends on the lifetime of the session or the result buffer.
template<typename Handle> struct Request;
using AdapterRequest = Request<WGPUAdapter>;
using DeviceRequest = Request<WGPUDevice>;

AdapterRequest* requestAdapter(WGPUProcInstanceRequestAdapter submit, WGPUProcAdapterRelease release,
                               WGPUInstance instance, const WGPURequestAdapterOptions& options);
DeviceRequest* requestDevice(WGPUProcAdapterRequestDevice submit, WGPUProcDeviceRelease release,
                             WGPUAdapter adapter, const WGPUDeviceDescriptor& descriptor);
template<typename Handle> bool ready(const Request<Handle>* request);
template<typename Handle> Handle consume(Request<Handle>*& request);
template<typename Handle> void retire(Request<Handle>* request);

} // namespace electrobun::wgpu
#if !defined(_WIN32)
#pragma GCC visibility pop
#endif
