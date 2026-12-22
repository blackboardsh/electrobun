enable wgpu_ray_query;
@group(0) @binding(0) var scene: acceleration_structure;
@group(0) @binding(1) var<storage,read_write> hits: array<vec4<f32>, 32768>;
@compute @workgroup_size(1)
fn trace(@builtin(global_invocation_id) gid:vec3<u32>) {
    let i = 2u*gid.x;
    let a = hits[i];
    let b = hits[i+1];
    var q:ray_query;
    rayQueryInitialize(&q,scene,RayDesc(1u,255u,a.w,b.w,a.xyz,b.xyz));
    while rayQueryProceed(&q) {}
    let hit = rayQueryGetCommittedIntersection(&q);
    if hit.kind != 0u {
        hits[i]=vec4(1.0,hit.t,f32(hit.primitive_index),f32(hit.instance_index));
        hits[i+1]=vec4(hit.barycentrics,0,0);
    } else {
        hits[i]=vec4(0);
        hits[i+1]=vec4(0);
    }
}
