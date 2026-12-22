// Portable Thunder queries. The scene owns its geometry and chooses a backend.
use std::ffi::c_void;
use std::ptr::NonNull;

unsafe extern "C" {
    fn thunderBVHCreate(vertices: *const f32, n: u32, indices: *const u32, m: u32) -> *mut c_void;
    fn thunderBVHInstances(scene: *mut c_void, matrices: *const f32, count: u32) -> i32;
    fn thunderBVHTrace(scene: *mut c_void, rays: *mut f32, count: u32) -> i32;
    fn thunderBVHBackend(scene: *mut c_void) -> i32;
    fn thunderBVHDestroy(scene: *mut c_void);
}

struct Scene(NonNull<c_void>);
impl Drop for Scene {
    fn drop(&mut self) {
        unsafe { thunderBVHDestroy(self.0.as_ptr()) }
    }
}

pub fn trace() -> Result<([[f32; 8]; 4], &'static str), &'static str> {
    let vertices = [[0f32, 0., 0.], [1., 0., 0.], [0., 1., 0.]];
    let indices = [0u32, 1, 2];
    // All calls borrow the buffers only until return.
    let scene = Scene(
        NonNull::new(unsafe { thunderBVHCreate(vertices.as_ptr().cast(), 3, indices.as_ptr(), 3) })
            .ok_or("Cannot create mesh")?,
    );
    let ptr = scene.0.as_ptr();
    let transform = [1f32, 0., 0., 0., 1., 0., 0., 0., 1., 0., 0., 2.];
    // Origin.xyz, min distance, direction.xyz, max distance.
    let mut data = [-1f32, 0.25, 0.5, 2.].map(|x| [x, 0.25, 0., 0.001, 0., 0., 1., 100.]);
    unsafe {
        if thunderBVHInstances(ptr, transform.as_ptr(), 1) == 0
            || thunderBVHTrace(ptr, data.as_mut_ptr().cast(), data.len() as u32) == 0
        {
            return Err("Ray query failed");
        }
        // Check after dispatch in case the GPU failed and Thunder retried on CPU.
        let backend = match thunderBVHBackend(ptr) {
            1 => "CPU",
            2 => "Metal",
            3 => "Metal (Apple family 9+)",
            4 => "Vulkan",
            5 => "DirectX 12",
            _ => "Unknown",
        };
        Ok((data, backend))
    }
}
