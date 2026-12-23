/* Linked directly to one wasm2c-compiled Spark module. Each window owns its
 * own Wasm instance. Calls on a single instance must be externally serialized. */
#include "app.h"
#include "wasm-rt-exceptions.h"
#include "wasm-rt-impl.h"
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define API __declspec(dllexport)
#else
#define API __attribute__((visibility("default")))
#endif
#if WASM_RT_INSTALL_SIGNAL_HANDLER || WASM_RT_USE_SEGUE || !WASM_RT_STACK_DEPTH_COUNT || !WASM_RT_MEMCHECK_BOUNDS_CHECK
#error "Spark requires explicit stack and bounds checks and thread-local traps"
#endif
struct entry { const char *module, *name, *signature; };
struct guest;
struct w2c_env { struct guest *guest; };
struct w2c_hop { struct guest *guest; };
typedef uint64_t (*host_call)(void*, uint32_t, uint8_t*, size_t, const uint64_t*);
struct guest {
    w2c_spark module;
    struct w2c_env env;
    struct w2c_hop hop;
    void *context;
    host_call invoke;
    int aborted;
};
/* WABT uses one jump target per thread. Do not overwrite it on reentry. */
static WASM_RT_THREAD_LOCAL int busy;

/* Spark traps synchronously, never from a signal handler (required above).
 * Use WABT's no-signal-mask jump path, preserving the same initialized,
 * thread-local trap target and depth restoration as wasm_rt_impl_try().
 * On Windows both paths use setjmp. Keep the checkpoint inside the caller. */
#define SPARK_TRY() \
    (WASM_RT_SAVE_STACK_DEPTH(), wasm_rt_set_unwind_target(&g_wasm_rt_jmp_buf), \
     WASM_RT_SETJMP_EXN(g_wasm_rt_jmp_buf))

static inline uint64_t pack_u32(u32 x) { return x; }
static inline uint64_t pack_u64(u64 x) { return x; }
static inline uint64_t pack_f32(f32 x) { u32 v; memcpy(&v, &x, 4); return v; }
static inline uint64_t pack_f64(f64 x) { u64 v; memcpy(&v, &x, 8); return v; }
static inline u32 unpack_u32(uint64_t x) { return (u32)x; }
static inline u64 unpack_u64(uint64_t x) { return x; }
static inline f32 unpack_f32(uint64_t x) { u32 v = (u32)x; f32 f; memcpy(&f, &v, 4); return f; }
static inline f64 unpack_f64(uint64_t x) { f64 f; memcpy(&f, &x, 8); return f; }
#include "bridge.inc"

API const struct entry* spark_aot_v1_entries(int incoming, uint32_t *count) {
    *count = incoming ? import_count : export_count;
    return incoming ? imports : exports;
}
API uint8_t* spark_aot_v1_memory(struct guest *g, size_t *size) {
    wasm_rt_memory_t *memory = w2c_spark_memory(&g->module);
    *size = memory->size;
    return memory->data;
}
API void spark_aot_v1_close(struct guest *g) {
    wasm2c_spark_free(&g->module);
    wasm_rt_free();
    free(g);
}
API struct guest* spark_aot_v1_open(void *ctx, host_call invoke) {
    if (busy || !invoke) return NULL;
    struct guest *g = calloc(1, sizeof(*g));
    if (!g) return NULL;
    g->env.guest = g;
    g->hop.guest = g;
    g->context = ctx;
    g->invoke = invoke;
    busy = 1;
    wasm_rt_init();
    if (SPARK_TRY()) {
        spark_aot_v1_close(g);
        busy = 0;
        return NULL;
    }
    instantiate(g);
    busy = 0;
    return g;
}
API int spark_aot_v1_call(struct guest *g, uint32_t index, const uint64_t *args, size_t count, uint64_t *result) {
    if (busy) return 4;
    if (index >= export_count || count + 1 != strlen(exports[index].signature)) return 3;
    busy = 1;
    if (SPARK_TRY()) {
        busy = 0;
        return g->aborted ? 1 : 2;
    }
    *result = 0;
    dispatch(g, index, args, result);
    busy = 0;
    return 0;
}
