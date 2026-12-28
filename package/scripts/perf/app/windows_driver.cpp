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
    std::wstring title(UINT timeout) const {
        // The remote caption cache can tear as SetWindowTextW grows the
        // string (e.g. probe 9 -> 10). Serialize with the owner's window proc.
        check(owns(root) && valid(view) && IsChild(root, view), "Lost private Spark title target");
        wchar_t value[128]{};
        DWORD_PTR copied = 0;
        if (!SendMessageTimeoutW(root, WM_GETTEXT, 128, reinterpret_cast<LPARAM>(value),
                                 SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT, timeout, &copied) || copied >= 128) {
            std::fprintf(stderr, "Spark WM_GETTEXT failed pid=%lu timeout_ms=%u error=%lu\n",
                         pid, timeout, GetLastError());
            return {}; // empty also fails the strict sequence check
        }
        return std::wstring(value, copied);
    }
};

// Poll only while awaiting launch markers and asynchronous title changes.
// Avoid Sleep(1)'s ~16 ms quantization without changing the system timer.
static void pauseProbe(HANDLE timer, int halfMilliseconds = 1) {
    LARGE_INTEGER due{};
    due.QuadPart = -5000LL * halfMilliseconds;
    check(SetWaitableTimer(timer, &due, 0, nullptr, nullptr, FALSE) &&
          WaitForSingleObject(timer, 2000) == WAIT_OBJECT_0, "Probe timer");
}

// Escape control characters in diagnostic output.
static std::string caption(const std::wstring& text) {
    std::string result;
    for (wchar_t c : text) {
        if (c >= 32 && c < 127 && c != '\\' && c != '"') {
            result += static_cast<char>(c);
        } else {
            char escaped[7];
            std::snprintf(escaped, sizeof(escaped), "\\u%04x", static_cast<unsigned>(c));
            result += escaped;
        }
    }
    return result;
}

[[noreturn]] static void failReply(const Surface& target, bool editor, int sequence,
                                   const std::wstring& previous, const std::wstring& expected,
                                   const std::wstring& observed, double elapsed) {
    std::fprintf(stderr, "Spark %s pid=%lu sequence=%d elapsed_ms=%.6f previous=\"%s\" "
                         "expected=\"%s\" observed=\"%s\"\n",
                 editor ? "editor" : "button", target.pid, sequence, elapsed,
                 caption(previous).c_str(), caption(expected).c_str(), caption(observed).c_str());
    throw observed == previous ? "Missing guest acknowledgement" : "Unexpected guest acknowledgement";
}

// Hop ready proves the guest is mounted, but the native scheduler can still
// be waiting for its first WM_PAINT. Wait for hit testing on the real target.
// Never resend a click, key, or edit, even if its acknowledgement is late.
static void awaitHit(const Surface& target, HANDLE timer, Clock::time_point start) {
    const auto began = Clock::now();
    for (unsigned i = 0; ; ++i) {
        check(ms(began) < 3000, "Timed out waiting for first hit test");
        target.send(WM_MOUSEMOVE, 0, MAKELPARAM(80 + (i & 1), 80));
        const double remaining = 3000 - ms(began);
        check(remaining >= 1, "Timed out dispatching first hit test");
        const auto title = target.title(static_cast<UINT>(remaining));
        check(ms(began) < 3000, "Timed out reading first hit test");
        if (title == L"Spark pointer ready") break;
        check(title == L"Spark probe 0", "Unexpected reply during first hit test");
        pauseProbe(timer, 8); // 4 ms nominal, no system timer changes
    }
    std::printf("hit_ready_ms %.6f\n", ms(start));
}

static void input(const Surface& target, bool editor, bool forceCpu, HANDLE timer, Clock::time_point start) {
    constexpr UINT deadlineMs = 3000;
    std::puts("ack_method wm-gettext-v1");
    // The owner can still be drawing its first frame on a software adapter.
    const auto initial = target.title(deadlineMs);
    if (initial != L"Spark probe 0") failReply(target, editor, 0, L"", L"Spark probe 0", initial, ms(start));
    if (!forceCpu) awaitHit(target, timer, start);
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
        const std::wstring previous = n == 1 && !forceCpu ? L"Spark pointer ready" :
                                      L"Spark probe " + std::to_wstring(n - 1);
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
        bool polled = false;
        double elapsed;
        for (;;) {
            const double remaining = deadlineMs - ms(sent);
            if (remaining < 1)
                failReply(target, editor, n, previous, expected, polled ? previous : L"<unread>", ms(sent));
            // Allow one slow message dispatch to use the remaining budget.
            // Reading the previous title never starts another deadline.
            const auto title = target.title(static_cast<UINT>(remaining));
            elapsed = ms(sent);
            if (title == expected && elapsed < deadlineMs) break;
            if (title != previous || elapsed >= deadlineMs)
                failReply(target, editor, n, previous, expected, title, elapsed);
            polled = true;
            pauseProbe(timer);
        }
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

// KILL_ON_JOB_CLOSE alone is asynchronous. On exceptions the Python parent
// can otherwise start deleting the bundle before Windows unmaps its DLLs.
struct Trial {
    HANDLE job, launcher;
    HANDLE spark = nullptr;

    bool stop() {
        bool ok = TerminateJobObject(job, 1) != FALSE;
        if (ok) {
            // A launch failure may precede the PID log. Also account for
            // descendants for which the driver never obtained a handle.
            const auto deadline = GetTickCount64() + 5000;
            while (ok) {
                JOBOBJECT_BASIC_ACCOUNTING_INFORMATION info{};
                ok = QueryInformationJobObject(job, JobObjectBasicAccountingInformation,
                                               &info, sizeof(info), nullptr) != FALSE;
                if (!ok || !info.ActiveProcesses) break;
                if (GetTickCount64() >= deadline) ok = false;
                else Sleep(10);
            }
        }
        CloseHandle(job); // also enforces kill-on-close if termination failed
        job = nullptr;
        HANDLE processes[] = {launcher, spark};
        return WaitForMultipleObjects(spark ? 2 : 1, processes, TRUE, 5000) == WAIT_OBJECT_0 && ok;
    }

    ~Trial() {
        const DWORD error = GetLastError();
        if (job && !stop()) std::fprintf(stderr, "Spark cleanup failed while unwinding trial\n");
        SetLastError(error);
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
    if (!AssignProcessToJobObject(job, launcher.hProcess)) {
        check(TerminateProcess(launcher.hProcess, 1) &&
              WaitForSingleObject(launcher.hProcess, 5000) == WAIT_OBJECT_0, "Stop suspended launcher");
        throw "Isolate launcher";
    }
    Trial trial{job, launcher.hProcess};
    check(ResumeThread(launcher.hThread) != DWORD(-1), "Resume launcher");
    CloseHandle(writer);
    CloseHandle(si.hStdInput);
    CloseHandle(launcher.hThread);
    Surface target;
    HANDLE child = nullptr;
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
            trial.spark = child;
            target.pid = log.pid;
        }
        // Automatic mode must reach the same boundary on kits with and
        // without renderer diagnostics. Forced CPU also verifies submission.
        if (child && log.ready && (!forceCpu || log.bitmap)) {
            EnumDesktopWindows(desktop, Surface::top, reinterpret_cast<LPARAM>(&target));
            if (target.view) break;
        }
        pauseProbe(timer);
    }
    std::printf("mounted_view_ms %.6f\n", ms(start));
    if (!forceCpu) std::puts("mount_method visible-hwnd-v1");
    if (fixture != L"studio") input(target, fixture == L"editor", forceCpu, timer, start);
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
    check(trial.stop(), "Spark cleanup failed");
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 6) return 2;
    try {
        run(argv[1], argv[2], std::wcstoul(argv[3], nullptr, 10), std::wcstoul(argv[4], nullptr, 10),
            std::wstring(argv[5]) == L"cpu");
    } catch (const char* error) {
        std::fprintf(stderr, "Windows Spark probe: %s (last error %lu)\n", error, GetLastError());
        return 1;
    } catch (...) {
        std::fprintf(stderr, "Windows Spark probe: unexpected exception\n");
        return 1;
    }
    return 0;
}
