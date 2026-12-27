#include "windows_hotkeys.h"
#include <atomic>
#include <cassert>
#include <thread>
#include <vector>

namespace electrobun {
struct WindowsHotkeysTest {
    static inline WindowsHotkeys* keys;
    static inline HANDLE started, resume, finished;
    static constexpr UINT mods = MOD_CONTROL | MOD_SHIFT | MOD_ALT;

    static void onKey(const char* accelerator) {
        assert(keys->contains(accelerator));
        assert(keys->remove(accelerator));
        // The callback must retain its input independently of registry removal.
        assert(std::string(accelerator) == "first");
        assert(keys->add("next", mods, VK_F23));
        SetEvent(started);
        assert(WaitForSingleObject(resume, 10000) == WAIT_OBJECT_0);
        SetEvent(finished);
    }

    static void run() {
        WindowsHotkeys owner;
        keys = &owner;
        started = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        resume = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        finished = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        assert(started && resume && finished);
        owner.setCallback(onKey);
        assert(!owner.worker_); // Installing a callback alone must be lazy.

        std::atomic<unsigned> successes = 0;
        std::vector<std::thread> callers;
        for (int i = 0; i < 8; ++i) {
            callers.emplace_back([&] {
                if (owner.add("first", mods, VK_F24)) ++successes;
            });
        }
        for (auto& caller : callers) caller.join();
        assert(successes == 1 && owner.contains("first"));

        // Exercise the actual message loop without synthesizing system input.
        {
            std::lock_guard guard(owner.mutex_);
            assert(PostThreadMessageW(owner.owner_, WM_HOTKEY, owner.ids_.at("first"), 0));
        }
        assert(WaitForSingleObject(started, 10000) == WAIT_OBJECT_0);
        // Blocked callback leaves this command pending until the caller cancels.
        assert(!owner.submit({WindowsHotkeys::Action::add, "late", mods, VK_F22},
            std::chrono::milliseconds(20)));
        SetEvent(resume);
        assert(WaitForSingleObject(finished, 10000) == WAIT_OBJECT_0);
        assert(owner.remove("next"));
        assert(!owner.contains("late"));
        assert(owner.add("retry", mods, VK_F22));
        owner.clear();
        assert(!owner.contains("retry"));
        assert(owner.add("final", mods, VK_F22));
        owner.join();
        assert(!owner.contains("final") && !owner.add("after", mods, VK_F23));
        assert(RegisterHotKey(nullptr, 1, mods, VK_F22));
        assert(UnregisterHotKey(nullptr, 1));
        CloseHandle(finished);
        CloseHandle(resume);
        CloseHandle(started);
    }
};
}

void runWindowsHotkeysTests() {
    electrobun::WindowsHotkeysTest::run();
}
