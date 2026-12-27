// Dedicated single-launch probe. Run the packaged launcher on an unshown
// desktop, with its whole process tree in a private kill-on-close job.
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <psapi.h>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cwchar>
#include <string>

using Clock = std::chrono::steady_clock;
static double ms(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

static void check(bool ok, const char* what) {
    if (!ok) throw what;
}

struct Surface {
    DWORD pid = 0;
    HWND root = nullptr, view = nullptr;

    bool owns(HWND hwnd) const {
        DWORD owner = 0;
        return GetWindowThreadProcessId(hwnd, &owner) && owner == pid;
    }
    bool valid(HWND child) const {
        return owns(child) && GetPropW(child, L"ElectrobunUIView") && IsWindowVisible(child);
    }
    static BOOL CALLBACK child(HWND hwnd, LPARAM data) {
        auto& self = *reinterpret_cast<Surface*>(data);
        if (!self.valid(hwnd)) return TRUE;
        self.view = hwnd;
        return FALSE;
    }
    static BOOL CALLBACK top(HWND hwnd, LPARAM data) {
        auto& self = *reinterpret_cast<Surface*>(data);
        if (self.owns(hwnd)) EnumChildWindows(hwnd, child, data);
        if (!self.view) return TRUE;
        self.root = hwnd;
        return FALSE;
    }
    void send(UINT message, WPARAM key, LPARAM data) const {
        check(valid(view) && owns(root) && IsChild(root, view), "Lost private Spark input target");
        DWORD_PTR result = 0;
        check(SendMessageTimeoutW(view, message, key, data, SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT,
                                  3000, &result) != 0, "Spark input timeout");
    }
    std::wstring title() const {
        wchar_t value[128]{};
        check(owns(root) && GetWindowTextW(root, value, 128), "Read Spark title");
        return value;
    }
};

// Poll only while awaiting launch markers and asynchronous title changes.
// Avoid Sleep(1)'s ~16 ms quantization without changing the system timer.
static void pauseProbe(HANDLE timer) {
    LARGE_INTEGER due{};
    due.QuadPart = -5000; // 0.5 ms nominal
    check(SetWaitableTimer(timer, &due, 0, nullptr, nullptr, FALSE) &&
          WaitForSingleObject(timer, 2000) == WAIT_OBJECT_0, "Probe timer");
}

static void input(const Surface& target, bool editor, HANDLE timer, Clock::time_point start) {
    check(target.title() == L"Spark probe 0", "Unexpected input fixture");
    const LPARAM point = MAKELPARAM(80, 80); // interior of the 410x290 button
    if (editor) {
        // Saturate at the top irrespective of trailing empty-line layout.
        // Ctrl+Home would need global modifier state. Guest validation
        // checks the exact byte offset and surrounding text on every edit.
        for (int i = 0; i <= 2000; ++i) target.send(WM_KEYDOWN, VK_UP, 1);
        for (int i = 0; i < 1000; ++i) target.send(WM_KEYDOWN, VK_DOWN, 1);
        target.send(WM_KEYDOWN, VK_HOME, 1);
        std::printf("caret_ready_ms %.6f\n", ms(start));
    }
    for (int n = 1; n <= 21; ++n) {
        if (n > 1) Sleep(33);
        const auto expected = L"Spark probe " + std::to_wstring(n);
        const auto previous = L"Spark probe " + std::to_wstring(n - 1);
        const auto sent = Clock::now();
        if (editor) {
            // VK_PACKET clears the WM_CHAR suppression from the navigation key.
            target.send(WM_KEYDOWN, VK_PACKET, 1);
            target.send(WM_CHAR, L'x', 1);
            target.send(WM_KEYUP, VK_PACKET, 1);
        } else {
            target.send(WM_LBUTTONDOWN, MK_LBUTTON, point);
            target.send(WM_LBUTTONUP, 0, point);
        }
        for (;;) {
            const auto title = target.title();
            if (title == expected) break;
            check(title == previous, "Guest rejected edit or unexpected reply sequence");
            check(ms(sent) < 3000, "Missing guest acknowledgement");
            pauseProbe(timer);
        }
        const double elapsed = ms(sent);
        std::printf("ack %d %.6f %.6f\n", n, elapsed, ms(start));
    }
}

static unsigned long long ticks(FILETIME value) {
    return (static_cast<unsigned long long>(value.dwHighDateTime) << 32) | value.dwLowDateTime;
}

static unsigned long long cpu(HANDLE process) {
    FILETIME born, exited, user, kernel;
    check(GetProcessTimes(process, &born, &exited, &kernel, &user), "GetProcessTimes");
    return ticks(user) + ticks(kernel);
}

struct Log {
    HANDLE reader = nullptr;
    std::string bytes;
    DWORD pid = 0;
    bool ready = false, bitmap = false, d3d = false;

    void poll(Clock::time_point start, bool late = false) {
        DWORD available;
        check(PeekNamedPipe(reader, nullptr, 0, nullptr, &available, nullptr), "Launcher log closed");
        if (!available) return;
        check(bytes.size() + available <= 1024 * 1024, "Excessive launch output");
        DWORD count;
        const auto offset = bytes.size();
        bytes.resize(offset + available);
        check(ReadFile(reader, bytes.data() + offset, available, &count, nullptr), "Read launcher log");
        bytes.resize(offset + count);
        const double elapsed = ms(start);
        const std::string prefix = "Child process spawned with PID ";
        const auto pos = bytes.find(prefix);
        if (!pid && pos != std::string::npos && bytes.find('\n', pos) != std::string::npos) {
            char* end;
            pid = std::strtoul(bytes.c_str() + pos + prefix.size(), &end, 10);
            check(pid && (*end == '\n' || (*end == '\r' && end[1] == '\n')), "Invalid child PID");
            std::printf("spawn_ms %.6f\n", elapsed);
        }
        auto marker = [&](const std::string& text, bool& seen, const char* key) {
            if (!seen && (bytes.find(text + "\n") != std::string::npos ||
                          bytes.find(text + "\r\n") != std::string::npos)) {
                seen = true;
                if (!late) std::printf("%s %.6f\n", key, elapsed);
            }
        };
        marker("Hop ready", ready, "mount_ms");
        marker("Thunder CPU UI", bitmap, "bitmap_submit_ms");
        marker("[spark-ui] backend=d3d12", d3d, "d3d12_submit_ms");
    }
};

static void run(const std::wstring& bin, const std::wstring& fixture, DWORD idle, DWORD settle, bool forceCpu) {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
    std::wstring name = L"ElectrobunPerf-" + std::to_wstring(GetCurrentProcessId()) +
                        L"-" + std::to_wstring(GetTickCount64());
    HDESK desktop = CreateDesktopW(name.c_str(), nullptr, nullptr, 0, GENERIC_ALL, nullptr);
    check(desktop && SetThreadDesktop(desktop), "Create private desktop");
    HANDLE timer = CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                          TIMER_ALL_ACCESS);
    check(timer != nullptr, "Create high-resolution timer");
    HANDLE job = CreateJobObjectW(nullptr, nullptr);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit{};
    limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    check(job && SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limit, sizeof(limit)),
          "Create private job");

    Log log;
    SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, TRUE};
    HANDLE writer;
    check(CreatePipe(&log.reader, &writer, &sa, 65536) &&
          SetHandleInformation(log.reader, HANDLE_FLAG_INHERIT, 0), "Create launch pipe");
    STARTUPINFOW si{};
    si.cb = sizeof(si);
    si.lpDesktop = name.data();
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                               &sa, OPEN_EXISTING, 0, nullptr);
    check(si.hStdInput != INVALID_HANDLE_VALUE, "Open NUL");
    si.hStdOutput = si.hStdError = writer;
    PROCESS_INFORMATION launcher{};
    const auto path = bin + L"\\launcher.exe";
    auto command = L"\"" + path + L"\"";
    const auto start = Clock::now();
    check(CreateProcessW(path.c_str(), command.data(), nullptr, nullptr, TRUE,
                         CREATE_SUSPENDED | CREATE_NO_WINDOW, nullptr, bin.c_str(), &si, &launcher),
          "Create launcher");
    if (!AssignProcessToJobObject(job, launcher.hProcess) || ResumeThread(launcher.hThread) == DWORD(-1)) {
        TerminateProcess(launcher.hProcess, 1);
        throw "Isolate launcher";
    }
    CloseHandle(writer);
    CloseHandle(si.hStdInput);
    CloseHandle(launcher.hThread);
    Surface target;
    HANDLE child = nullptr;
    double readyAt = -1;
    while (true) {
        check(ms(start) < 20000, "Timeout awaiting Spark PID, mount, window or CPU submission");
        check(WaitForSingleObject(launcher.hProcess, 0) == WAIT_TIMEOUT, "Early launcher exit");
        log.poll(start);
        if (log.pid && !child) {
            child = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ | SYNCHRONIZE, FALSE, log.pid);
            BOOL member = FALSE;
            wchar_t exe[32768];
            DWORD count = 32768;
            check(child && IsProcessInJob(child, job, &member) && member &&
                  QueryFullProcessImageNameW(child, 0, exe, &count) &&
                  !_wcsicmp(exe, (bin + L"\\spark.exe").c_str()), "Unverified Spark child");
            target.pid = log.pid;
        }
        // Older auto-mode devkits may lack the positive D3D12 diagnostic.
        if (log.ready && readyAt < 0) readyAt = ms(start);
        if (child && log.ready && (log.bitmap || (!forceCpu && (log.d3d || ms(start) - readyAt >= 500)))) {
            EnumDesktopWindows(desktop, Surface::top, reinterpret_cast<LPARAM>(&target));
            if (target.view) break;
        }
        pauseProbe(timer);
    }
    std::printf("mounted_view_ms %.6f\n", ms(start));
    if (fixture != L"studio") input(target, fixture == L"editor", timer, start);
    if (settle) Sleep(settle);
    if (idle) {
        const auto before = cpu(child);
        const auto began = Clock::now();
        Sleep(idle);
        const auto after = cpu(child);
        const auto elapsed = ms(began);
        PROCESS_MEMORY_COUNTERS_EX memory{};
        check(GetProcessMemoryInfo(child, reinterpret_cast<PROCESS_MEMORY_COUNTERS*>(&memory), sizeof(memory)),
              "GetProcessMemoryInfo");
        std::printf("cpu_percent %.6f\nrss_bytes %zu\nprivate_commit_bytes %zu\nidle_ms %.6f\n",
                    (after - before) / (100.0 * elapsed), memory.WorkingSetSize, memory.PrivateUsage, elapsed);
    }
    log.poll(start, true);
    std::printf("renderer %s\n", log.bitmap ? (log.d3d ? "mixed" : "cpu") :
                                  (log.d3d ? "d3d12" : "unknown"));
    check(WaitForSingleObject(child, 0) == WAIT_TIMEOUT &&
          WaitForSingleObject(launcher.hProcess, 0) == WAIT_TIMEOUT, "Unexpected Spark exit");
    CloseHandle(job);
    HANDLE processes[] = {child, launcher.hProcess};
    check(WaitForMultipleObjects(2, processes, TRUE, 5000) == WAIT_OBJECT_0, "Spark cleanup timeout");
    // The dedicated probe exits here. On all errors process teardown also
    // closes the job, desktop, pipe, timer and process handles.
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 6) return 2;
    try {
        run(argv[1], argv[2], std::wcstoul(argv[3], nullptr, 10), std::wcstoul(argv[4], nullptr, 10),
            std::wstring(argv[5]) == L"cpu");
    } catch (const char* error) {
        std::fprintf(stderr, "Windows Spark probe: %s (last error %lu)\n", error, GetLastError());
        return 1;
    }
    return 0;
}
