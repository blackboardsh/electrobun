#include "../webkit_partition_context.h"
#include <cassert>
#include <cstring>

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    assert(argc == 3);
    const bool enabled = std::strcmp(argv[1], "enabled") == 0;
    const bool ephemeral = std::strcmp(argv[2], "ephemeral") == 0;
    auto* defaultContext = webkit_web_context_get_default();
    webkit_web_context_set_sandbox_enabled(defaultContext, enabled);
    auto* manager = ephemeral
        ? webkit_website_data_manager_new_ephemeral()
        : webkit_website_data_manager_new(nullptr);
    auto* context = electrobun::createPartitionWebKitContext(manager);
    assert(context != defaultContext);
    assert(webkit_web_context_get_sandbox_enabled(context) == enabled);
    assert(webkit_web_context_is_ephemeral(context) == ephemeral);
    assert(webkit_web_context_get_website_data_manager(context) == manager);
    assert(webkit_web_context_get_sandbox_enabled(defaultContext) == enabled);
    // Construct a real view only after the context configuration is complete.
    auto* view = webkit_web_view_new_with_context(context);
    g_object_ref_sink(view);
    assert(webkit_web_view_get_context(WEBKIT_WEB_VIEW(view)) == context);
    gtk_widget_destroy(view);
    g_object_unref(view);
    g_object_unref(context);
    g_object_unref(manager);
}
