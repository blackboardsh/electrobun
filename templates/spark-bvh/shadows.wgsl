// Each lane shades a floor tile. One ray per tile tests occlusion toward a
// warm point light. The storage buffer doubles as a Thunder vertex stream.
enable wgpu_ray_query;
@group(0) @binding(0) var scene: acceleration_structure;
@group(0) @binding(1) var<storage,read_write> hits: array<f32, 387072>;

@compute @workgroup_size(1)
fn trace(@builtin(global_invocation_id) gid: vec3<u32>) {
    let tile = gid.x;
    let base = vec2<f32>(f32(tile % 128u), f32(tile / 128u));
    let size = vec2<f32>(128,72);
    let p = ((base + 0.5) / size - 0.5) * vec2(8.0,4.5);
    let origin = vec3(p,0.0);
    let light = vec3(-1.2,0.9,3.0) - origin;
    var q: ray_query;
    rayQueryInitialize(&q, scene, RayDesc(5u,255u,0.001,length(light),origin,normalize(light)));
    while rayQueryProceed(&q) {}
    let hit = rayQueryGetCommittedIntersection(&q);
    let lit = vec3(1.0,0.67,0.36) * pow(3.0 / length(light),3.0);
    let color = vec3(0.08,0.09,0.19) + select(lit,vec3(0.0),hit.kind != 0u);
    let corners = array<vec2<f32>,6>(vec2(0,0),vec2(1,0),vec2(1,1),vec2(0,0),vec2(1,1),vec2(0,1));
    for(var j=0u;j<6u;j++) {
        let pos = (base+corners[j])/size*2.0-1.0;
        let k = (6u*tile+j)*7u;
        hits[k] = pos.x;
        hits[k+1] = pos.y;
        hits[k+2] = 0.5;
        hits[k+3] = 1.0;
        hits[k+4] = color.r;
        hits[k+5] = color.g;
        hits[k+6] = color.b;
    }
}
