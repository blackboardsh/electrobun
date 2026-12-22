// Preorder tree. Each node has an escape index so traversal needs no stack.
struct Node { lo:vec4<f32>, hi:vec4<f32>, a:vec4<f32>, e:vec4<f32>, f:vec4<f32> }
struct Batch { count:u32, end:u32, pad:vec2<u32>, rays:array<vec4<f32>,32768> }
@group(0) @binding(0) var<storage,read> nodes:array<Node,2097151>;
@group(0) @binding(1) var<storage,read_write> batch:Batch;
@compute @workgroup_size(64)
fn trace(@builtin(global_invocation_id) gid:vec3<u32>) {
    if gid.x>=batch.count {return;}
    let i=gid.x*2u;
    let a=batch.rays[i];
    let b=batch.rays[i+1u];
    var closest=b.w;
    var result=vec4<f32>(0);
    var uv=vec4<f32>(0);
    var j=0u;
    while j<batch.end {
        let n=nodes[j];
        if n.hi.w==0.0 {
            var low=a.w;
            var high=closest;
            for(var k=0u;k<3u;k++) {
                if b[k]==0.0 {
                    if a[k]<n.lo[k] || a[k]>n.hi[k] { high=-1.0; }
                } else {
                    let t=(n.lo[k]-a[k])/b[k];
                    let s=(n.hi[k]-a[k])/b[k];
                    low=max(low,min(t,s));
                    high=min(high,max(t,s));
                }
            }
            j=select(u32(n.lo.w),j+1u,low<=high);
            continue;
        }
        j++;
        let p=cross(b.xyz,n.f.xyz);
        let det=dot(n.e.xyz,p);
        if det==0.0 {continue;}
        let v=a.xyz-n.a.xyz;
        let u=dot(v,p)/det;
        let q=cross(v,n.e.xyz);
        let w=dot(b.xyz,q)/det;
        let t=dot(n.f.xyz,q)/det;
        if u>=0.0 && w>=0.0 && u+w<=1.0 && t>=a.w && t<=closest {
            closest=t;
            result=vec4(1.0,t,n.a.w,n.e.w);
            uv=vec4(u,w,0,0);
        }
    }
    batch.rays[i]=result;
    batch.rays[i+1u]=uv;
}
