// Standalone Metal query through Thunder's C ABI. All calls run on one thread.
use std::ffi::c_void;
use std::ptr::NonNull;

unsafe extern "C" {
    fn thunderRaySupported() -> i32;
    fn thunderRayCreate(
        xyz: *const f32,
        vertices: u32,
        indices: *const u32,
        count: u32,
        shader: *const u8,
        bytes: u32,
    ) -> *mut c_void;
    fn thunderRayInstances(scene: *mut c_void, matrices: *const f32, count: u32) -> i32;
    fn thunderRayTransfer(scene: *mut c_void, data: *mut c_void, bytes: u32, upload: i32) -> i32;
    fn thunderRayDispatch(scene: *mut c_void, threads: u32) -> i32;
    fn thunderRayDestroy(scene: *mut c_void);
}

struct Scene(NonNull<c_void>);
impl Drop for Scene {
    fn drop(&mut self) {
        unsafe { thunderRayDestroy(self.0.as_ptr()) }
    }
}

pub fn trace() -> Result<[[f32; 8]; 4], &'static str> {
    if unsafe { thunderRaySupported() } == 0 {
        return Err("Use an M3 or newer Mac with Metal ray tracing enabled.");
    }
    let vertices = [[0f32, 0., 0.], [1., 0., 0.], [0., 1., 0.]];
    let indices = [0u32, 1, 2];
    let shader = include_bytes!("query.metal");
    let scene = Scene(
        NonNull::new(unsafe {
            thunderRayCreate(
                vertices.as_ptr().cast(),
                vertices.len() as u32,
                indices.as_ptr(),
                indices.len() as u32,
                shader.as_ptr(),
                shader.len() as u32,
            )
        })
        .ok_or("Cannot build the mesh or shader")?,
    );
    let ptr = scene.0.as_ptr();
    // Column-major basis + translation, one triangle two units in front.
    let transform = [1f32, 0., 0., 0., 1., 0., 0., 0., 1., 0., 0., 2.];
    // query.wgsl uses two vec4<f32> per ray and overwrites the inputs.
    let mut data = [[0f32; 8]; 4];
    for (row, x) in data.iter_mut().zip([-1., 0.25, 0.5, 2.]) {
        row[0] = x;
        row[1] = 0.25;
    }
    let bytes = std::mem::size_of_val(&data) as u32;
    // The bridge borrows each slice only during the synchronous call.
    unsafe {
        if thunderRayInstances(ptr, transform.as_ptr(), 1) == 0
            || thunderRayTransfer(ptr, data.as_mut_ptr().cast(), bytes, 1) == 0
            || thunderRayDispatch(ptr, data.len() as u32) == 0
            || thunderRayTransfer(ptr, data.as_mut_ptr().cast(), bytes, 0) == 0
        {
            return Err("Ray query failed");
        }
    }
    Ok(data)
}
