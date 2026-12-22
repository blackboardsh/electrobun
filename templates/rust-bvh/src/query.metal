// language: metal3.1
#include <metal_stdlib>
#include <simd/simd.h>

using metal::uint;
struct DefaultConstructible {
    template<typename T>
    operator T() && {
        return T {};
    }
};

struct type_3 {
    metal::float4 inner[8];
};
struct RayDesc {
    uint flags;
    uint cull_mask;
    float tmin;
    float tmax;
    metal::float3 origin;
    metal::float3 dir;
};
struct RayIntersection {
    uint kind;
    float t;
    uint instance_custom_data;
    uint instance_index;
    uint sbt_record_offset;
    uint geometry_index;
    uint primitive_index;
    metal::float2 barycentrics;
    bool front_face;
    char _pad9[11];
    metal::float4x3 object_to_world;
    metal::float4x3 world_to_object;
};
RayIntersection ray_query_get_intersection_true(metal::raytracing::intersection_query<metal::raytracing::instancing, metal::raytracing::triangle_data> intersector
, uint intersector_tracker
) {
    RayIntersection intersection = RayIntersection {};
    if (((intersector_tracker & 4) == 4)) {
        metal::raytracing::intersection_type ty = intersector.get_committed_intersection_type();
        if (ty == metal::raytracing::intersection_type::triangle) {
            intersection.kind = 1;
            intersection.barycentrics = intersector.get_committed_triangle_barycentric_coord();
            intersection.front_face = intersector.is_committed_triangle_front_facing();
        } else if (ty == metal::raytracing::intersection_type::bounding_box) {
            intersection.kind = 2;
        }
        if (ty != metal::raytracing::intersection_type::none) {
            intersection.t = intersector.get_committed_distance();
            intersection.instance_custom_data = intersector.get_committed_user_instance_id();
            intersection.instance_index = intersector.get_committed_instance_id();
            intersection.geometry_index = intersector.get_committed_geometry_id();
            intersection.primitive_index = intersector.get_committed_primitive_id();
            intersection.object_to_world = intersector.get_committed_object_to_world_transform();
            intersection.world_to_object = intersector.get_committed_world_to_object_transform();
        }
    }
    return intersection;
}

struct traceInput {
};
[[max_total_threads_per_threadgroup(1)]] kernel void trace(
  metal::uint3 gid [[thread_position_in_grid]]
, metal::raytracing::instance_acceleration_structure scene [[buffer(0)]]
, device type_3& hits [[buffer(1)]]
) {
    metal::raytracing::intersection_query<metal::raytracing::instancing, metal::raytracing::triangle_data> q = {};
    uint naga_query_init_tracker_for_q = 0u;
    float naga_query_tmax_tracker_for_q = 0.0;
    uint i = gid.x;
    uint _e4 = 2u * i;
    metal::float4 _e6 = uint(_e4) < 8 ? hits.inner[_e4] : DefaultConstructible();
    metal::float3 origin = _e6.xyz;
    RayDesc _e18 = RayDesc {1u, 255u, 0.001, 100.0, origin, metal::float3(0.0, 0.0, 1.0)};
    {
        RayDesc desc = _e18;
        metal::raytracing::intersection_params params;
        metal::raytracing::opacity_cull_mode cull_mode =
            (desc.flags & 64) != 0 ? metal::raytracing::opacity_cull_mode::opaque : (
                (desc.flags & 128) != 0 ? metal::raytracing::opacity_cull_mode::non_opaque : metal::raytracing::opacity_cull_mode::none
            );
        params.set_opacity_cull_mode(cull_mode);
        bool force_opacity = cull_mode == metal::raytracing::opacity_cull_mode::none;
        if (force_opacity) {
            params.force_opacity(
                (desc.flags & 1) != 0 ? metal::raytracing::forced_opacity::opaque : (
                    (desc.flags & 2) != 0 ? metal::raytracing::forced_opacity::non_opaque : metal::raytracing::forced_opacity::none
                )
            );
        }
        params.accept_any_intersection((desc.flags & 4) != 0);
        metal::raytracing::ray ray = metal::raytracing::ray(desc.origin, desc.dir, desc.tmin, desc.tmax);
        bool invalid_nan_infs = ((as_type<uint>(desc.origin.x) & 2139095040) == 2139095040) || ((as_type<uint>(desc.origin.y) & 2139095040) == 2139095040) || ((as_type<uint>(desc.origin.z) & 2139095040) == 2139095040) || ((as_type<uint>(desc.dir.x) & 2139095040) == 2139095040) || ((as_type<uint>(desc.dir.y) & 2139095040) == 2139095040) || ((as_type<uint>(desc.dir.z) & 2139095040) == 2139095040) || ((as_type<uint>(desc.tmin) & 2139095040) == 2139095040) || (((as_type<uint>(desc.tmax) & 2139095040) == 2139095040) && ((as_type<uint>(desc.tmax) & 0x7fffff) != 0));
        bool invalid_t = (desc.tmin > desc.tmax) || (desc.tmin < 0.0);
        bool invalid_dir = metal::all(metal::abs(desc.dir) == 0.0);
        if (!(invalid_dir || invalid_t || invalid_nan_infs)) {
            q.reset(ray,scene, desc.cull_mask, params);
            naga_query_init_tracker_for_q = 1;
            naga_query_tmax_tracker_for_q = desc.tmax;
        }
    }
    uint2 loop_bound = uint2(4294967295u);
    while(true) {
        if (metal::all(loop_bound == uint2(0u))) { break; }
        loop_bound -= uint2(loop_bound.y == 0u, 1u);
        bool _e19 = false;
        if (((naga_query_init_tracker_for_q & 1) == 1) && !((naga_query_init_tracker_for_q & 4) == 4)) {
            _e19 = q.next();
            naga_query_init_tracker_for_q = naga_query_init_tracker_for_q | (_e19 ? 2: 6);
        }
        if (_e19) {
        } else {
            break;
        }
    }
    RayIntersection hit = ray_query_get_intersection_true(q, naga_query_init_tracker_for_q);
    uint _e23 = 2u * i;
    if (uint(_e23) < 8) {
        hits.inner[_e23] = metal::float4(static_cast<float>(hit.kind), hit.t, static_cast<float>(hit.primitive_index), static_cast<float>(hit.instance_index));
    }
    uint _e37 = (2u * i) + 1u;
    if (uint(_e37) < 8) {
        hits.inner[_e37] = metal::float4(hit.barycentrics, 0.0, 0.0);
    }
    return;
}
