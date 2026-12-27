#pragma once

#include <Windows.h>
#include <objidl.h>
#include <ole2.h>
#include <wrl.h>
#include <cstring>
#include <string_view>

namespace electrobun {

// Let the stream own its HGLOBAL from creation. Set the logical length
// explicitly: GlobalAlloc may round up, exposing padding to WebView2.
class WindowsAssetStream {
    Microsoft::WRL::ComPtr<IStream> stream;
    HGLOBAL locked = nullptr;

public:
    WindowsAssetStream() = default;
    WindowsAssetStream(const WindowsAssetStream&) = delete;
    WindowsAssetStream& operator=(const WindowsAssetStream&) = delete;
    ~WindowsAssetStream() { if (locked) GlobalUnlock(locked); }

    char* allocate(size_t size) {
        if (!size || stream || FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)) || !stream)
            return nullptr;
        ULARGE_INTEGER length{};
        length.QuadPart = size;
        HGLOBAL memory = nullptr;
        if (FAILED(stream->SetSize(length)) || FAILED(GetHGlobalFromStream(stream.Get(), &memory)) || !memory)
            return nullptr;
        auto* bytes = static_cast<char*>(GlobalLock(memory));
        if (bytes) locked = memory;
        return bytes;
    }

    IStream* detach() {
        if (!locked) return nullptr;
        GlobalUnlock(locked);
        locked = nullptr;
        return stream.Detach();
    }

    static IStream* copy(std::string_view content) {
        WindowsAssetStream buffer;
        char* bytes = buffer.allocate(content.size());
        if (!bytes) return nullptr;
        std::memcpy(bytes, content.data(), content.size());
        return buffer.detach();
    }
};

} // namespace electrobun
