#pragma once

#include "image_codec.h"
#include <glib/gstdio.h>
#include <mutex>
#include "indicator_api.h"

namespace electrobun::images {

// AppIndicator accepts a name or path, and the panel reads it lazily.
// Keep a private, immutable PNG alive until replacement or tray removal.
// As for file-backed icons, sizing and tinting are controlled by the panel.
class TrayImage {
public:
    TrayImage() = default;
    TrayImage(const TrayImage&) = delete;
    TrayImage& operator=(const TrayImage&) = delete;
    ~TrayImage() { clear(); }

    uint32_t stage(const uint8_t* rgba, uint32_t w, uint32_t h) {
        return encode(rgba, w, h, 2, 0, this, save);
    }

    bool replace(AppIndicator* indicator, TrayImage& next) {
        if (!indicator || !next.path_) return false;
        tray::indicatorApi().app_indicator_set_icon_full(indicator, next.path_, "Electrobun Tray Icon");
        if (g_strcmp0(tray::indicatorApi().app_indicator_get_icon(indicator), next.path_)) return false;
        std::swap(directory_, next.directory_);
        std::swap(path_, next.path_);
        return true;
    }

    void clear() {
        if (!path_) return;
        std::lock_guard<std::mutex> guard(filesMutex_);
        if (!stopped_) {
            files_ = g_slist_remove(files_, path_);
            g_unlink(path_);
            g_rmdir(directory_);
        }
        g_clear_pointer(&path_, g_free);
        g_clear_pointer(&directory_, g_free);
    }

    // forceExit calls _exit and may run off the UI thread. Track stable path
    // allocations, not GTK objects, so cleanup also covers staged images that
    // have not reached the UI yet. Owners still free their own strings.
    static void shutdown() {
        std::lock_guard<std::mutex> guard(filesMutex_);
        stopped_ = true;
        for (auto* node = files_; node; node = node->next) {
            auto* path = static_cast<char*>(node->data);
            g_unlink(path);
            auto* dir = g_path_get_dirname(path);
            g_rmdir(dir);
            g_free(dir);
        }
        g_slist_free(files_);
        files_ = nullptr;
    }

private:
    inline static std::mutex filesMutex_;
    inline static GSList* files_ = nullptr;
    inline static bool stopped_ = false;
    char* directory_ = nullptr;
    char* path_ = nullptr;

    static uint32_t save(void* raw, const uint8_t* data, uint32_t n, uint32_t, uint32_t) {
        auto& self = *static_cast<TrayImage*>(raw);
        // Serialize publication with shutdown. Encoding and AppIndicator
        // operations stay outside the lock.
        std::lock_guard<std::mutex> guard(filesMutex_);
        if (stopped_) return 9;
        self.directory_ = g_dir_make_tmp("electrobun-tray-XXXXXX", nullptr);
        if (!self.directory_) return 4;
        self.path_ = g_build_filename(self.directory_, "icon.png", nullptr);
        files_ = g_slist_prepend(files_, self.path_);
        return g_file_set_contents(self.path_, reinterpret_cast<const char*>(data), n, nullptr) ? 0 : 4;
    }
};
} // namespace electrobun::images
