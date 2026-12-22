enable wgpu_ray_query;
@group(0) @binding(0) var scene: acceleration_structure;
@group(0) @binding(1) var<storage,read_write> hits: array<vec4<f32>, 8>;

@compute @workgroup_size(1)
fn trace(@builtin(global_invocation_id) gid: vec3<u32>) {
    let i = gid.x;
    let origin = hits[2*i].xyz;
    var q: ray_query;
    rayQueryInitialize(&q, scene, RayDesc(1u, 255u, 0.001, 100.0, origin, vec3(0,0,1)));
    while rayQueryProceed(&q) {}
    let hit = rayQueryGetCommittedIntersection(&q);
    hits[2*i] = vec4(f32(hit.kind), hit.t, f32(hit.primitive_index), f32(hit.instance_index));
    hits[2*i+1] = vec4(hit.barycentrics, 0, 0);
}
