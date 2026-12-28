// cl /std:c++17 /EHsc /utf-8 save_as_test.cpp user32.lib shell32.lib ole32.lib uuid.lib
#ifndef NOMINMAX
#define NOMINMAX
#endif
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "uuid.lib")
#undef NDEBUG
#include "save_as.h"
#include <cassert>
#include <thread>
#include <cstdio>

namespace electrobun {
struct WindowsSaveAsTest {
    static inline WindowsSaveAs picker;
    static inline HWND owner;
    static inline unsigned calls;
    static inline uint32_t result;
    static constexpr uint64_t token = 0x100000003ULL;

    static void done(uint64_t received, uint32_t status, const char* path) {
        assert(received == token && !path);
        ++calls;
        result = status;
        picker.cancel(received); // Reentry must not deadlock.
    }

    static bool valid(HWND hwnd, uint32_t id) {
        return hwnd == owner && id == 11;
    }

    static void dispatch() {
        MSG msg;
        assert(PeekMessageW(&msg, owner, WindowsSaveAs::message, WindowsSaveAs::message, PM_REMOVE));
        picker.dispatch(msg.wParam, valid);
    }

    // Opt in with --private-desktop. Never show a dialog on the user's desktop.
    static inline int action;
    static inline bool sawDialog;
    static inline ULONGLONG deadline;
    static inline std::string selected;

    static void capture(uint64_t received, uint32_t status, const char* path) {
        assert(received == token && (status == 0) == (path != nullptr));
        result = status;
        selected = path ? path : "";
        ++calls;
    }

    static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
        if (msg == WindowsSaveAs::message) {
            picker.dispatch(w, valid);
            return 0;
        }
        if (msg == WM_TIMER && w == 1 && GetTickCount64() > deadline) {
            std::fprintf(stderr, "Dialog timeout action=%d sawDialog=%d\n", action, sawDialog);
            ExitProcess(1);
        }
        if (msg == WM_TIMER && w == 1 && picker.active && !sawDialog) {
            Microsoft::WRL::ComPtr<IOleWindow> window;
            HWND popup = nullptr;
            if (FAILED(picker.active->QueryInterface(IID_PPV_ARGS(&window))) ||
                FAILED(window->GetWindow(&popup)) || !popup) return 0;
            if (popup != owner && GetWindow(popup, GW_OWNER) == owner && IsWindowVisible(popup)) {
                sawDialog = true;
                if (action == 0) PostMessageW(popup, WM_COMMAND, IDOK, 0);
                if (action == 1) picker.cancel(token);
                if (action == 2) picker.closeOwner(owner, 11);
                if (action == 3) PostMessageW(popup, WM_COMMAND, IDCANCEL, 0);
            }
        }
        return DefWindowProcW(hwnd, msg, w, l);
    }

    static void runDialogs() {
        const auto desktopName = L"ElectrobunSaveTest-" + std::to_wstring(GetCurrentProcessId());
        HDESK desktop = CreateDesktopW(desktopName.c_str(), nullptr, nullptr, 0, GENERIC_ALL, nullptr);
        assert(desktop && SetThreadDesktop(desktop));
        WNDCLASSW wc{};
        wc.hInstance = GetModuleHandleW(nullptr);
        wc.lpszClassName = L"ElectrobunSaveOwner";
        wc.lpfnWndProc = proc;
        assert(RegisterClassW(&wc));
        owner = CreateWindowW(wc.lpszClassName, L"", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                              0, 0, 400, 300, nullptr, nullptr, wc.hInstance, nullptr);
        assert(owner);
        picker.initialize(owner);
        wchar_t cwd[MAX_PATH];
        assert(GetCurrentDirectoryW(MAX_PATH, cwd) < MAX_PATH);
        std::string folder;
        assert(wideToUtf8(cwd, folder));
        assert(SetTimer(owner, 1, 200, nullptr));
        for (action = 0; action < 4; ++action) {
            sawDialog = false;
            deadline = GetTickCount64() + 10000;
            const auto before = calls;
            assert(picker.start(owner, 11, folder.c_str(), "café.md", "md,txt", token, capture) == 0);
            dispatch();
            std::printf("action=%d sawDialog=%d status=%u path=%s folder=%s\n", action, sawDialog, result, selected.c_str(), folder.c_str());
            std::fflush(stdout);
            assert(sawDialog && calls == before + 1);
            if (action == 0) assert(result == 0 && selected == folder + "\\café.md");
            else assert(result == 3 && selected.empty());
        }
        KillTimer(owner, 1);
        picker.shutdown();
        DestroyWindow(owner);
    }

    static void run() {
        assert(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)));
        owner = CreateWindowW(L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, nullptr, nullptr);
        assert(owner);
        assert(picker.start(owner, 11, "", "", "", token, done) == 1);
        picker.initialize(owner);
        for (const char* filter : {"txt,", ".txt", "a..b", "*.txt", "txt;*.exe"})
            assert(picker.start(owner, 11, "", "", filter, token, done) == 5);
        assert(picker.start(owner, 11, "", "\xff", "", token, done) == 5);
        std::thread worker([] {
            std::string filename = "café.md";
            assert(picker.start(owner, 11, "", filename.c_str(), "md,tar.gz", token, done) == 0);
            filename.clear();
        });
        worker.join();
        assert(!calls && picker.start(owner, 11, "", "", "", token + 1, done) == 8);
        // Exercise the actual shell configuration without showing any UI.
        {
            Microsoft::WRL::ComPtr<IFileSaveDialog> dialog;
            assert(SUCCEEDED(CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER,
                                              IID_PPV_ARGS(&dialog))));
            const auto& request = *picker.request;
            assert(request.pattern == L"*.md;*.tar.gz" && request.defaultExtension == L"md");
            assert(SUCCEEDED(request.configure(dialog.Get())));
            DWORD options;
            assert(SUCCEEDED(dialog->GetOptions(&options)));
            assert((options & FOS_OVERWRITEPROMPT) && (options & FOS_FORCEFILESYSTEM));
            PWSTR name = nullptr;
            assert(SUCCEEDED(dialog->GetFileName(&name)));
            assert(std::wstring(name) == L"café.md");
            CoTaskMemFree(name);
        }
        picker.cancel(token);
        dispatch();
        assert(calls == 1 && result == 3);
        assert(picker.start(owner, 12, "", "", "", token, done) == 0);
        picker.cancel(token + 1);
        dispatch();
        assert(calls == 2 && result == 6);
        assert(picker.start(owner, 11, "", "", "", token, done) == 0);
        picker.closeOwner(owner, 11);
        dispatch();
        assert(calls == 3 && result == 3);
        assert(picker.start(owner, 11, "", "", "", token, done) == 0);
        picker.shutdown();
        dispatch();
        assert(calls == 4 && result == 3);
        DestroyWindow(owner);
        CoUninitialize();
    }
};
}

int main(int argc, char** argv) {
    if (argc == 2 && std::string_view(argv[1]) == "--private-desktop")
        electrobun::WindowsSaveAsTest::runDialogs();
    else
        electrobun::WindowsSaveAsTest::run();
}
