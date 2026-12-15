// Single-instance benchmark adapter for WAMR's fast interpreter.
#include "wasm_export.h"
#include <stdio.h>
#include <string.h>

extern void hop_record(void *, uint8_t *, size_t, uint32_t, uint32_t, uint32_t, double);

static wasm_module_t module;
static wasm_module_inst_t instance;
static wasm_exec_env_t env;

static void command(wasm_exec_env_t e, uint64_t *args) {
    const uintptr_t tag = (uintptr_t) wasm_runtime_get_function_attachment(e);
    wasm_module_inst_t app = wasm_runtime_get_module_inst(e);
    wasm_memory_inst_t mem = wasm_runtime_get_default_memory(app);
    double value = 0;
    if (tag == 3) value = (uint32_t) args[2];
    if (tag == 4) memcpy(&value, &args[1], sizeof(value));
    hop_record(wasm_runtime_get_custom_data(app), wasm_memory_get_base_address(mem),
               wasm_memory_get_cur_page_count(mem) * wasm_memory_get_bytes_per_page(mem),
               tag, args[0], tag == 2 || tag == 3 ? args[1] : 0, value);
}
static NativeSymbol imports[] = {
    {"window", command, "(i)", (void *) 0},
    {"tray", command, "(i)", (void *) 1},
    {"trayItem", command, "(ii)", (void *) 2},
    {"trayCheckbox", command, "(iii)", (void *) 3},
    {"signal", command, "(iF)", (void *) 4},
};
bool wamr_open(uint8_t *bytes, uint32_t len, void *ctx) {
    char error[256] = {0};
    if (!wasm_runtime_init() || !wasm_runtime_register_natives_raw("hop", imports, 5)) return false;
    module = wasm_runtime_load(bytes, len, error, sizeof(error));
    if (module) instance = wasm_runtime_instantiate(module, 65536, 0, error, sizeof(error));
    if (!instance) { fprintf(stderr, "%s\n",error); return false; }
    wasm_runtime_set_custom_data(instance,ctx);
    env = wasm_runtime_create_exec_env(instance,65536);
    return env != NULL;
}
void wamr_close(void) {
    wasm_runtime_destroy_exec_env(env);
    wasm_runtime_deinstantiate(instance);
    wasm_runtime_unload(module);
    wasm_runtime_destroy();
}
bool wamr_event(const char *name, int32_t *out) {
    wasm_function_inst_t fn = wasm_runtime_lookup_function(instance,name);
    if (!fn) return false;
    uint32_t data[2] = {0};
    wasm_runtime_set_instruction_count_limit(env,50000000);
    if (!wasm_runtime_call_wasm(env,fn,0,data)) {
        fprintf(stderr,"%s\n",wasm_runtime_get_exception(instance));
        return false;
    }
    memcpy(out,data,sizeof(*out));
    return true;
}
