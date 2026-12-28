// Use the same first SetTimer and HWND dispatch path as the Windows Spark host.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include "hop/native/windows_dispatch.h"
#include "native/win/appearance_observer.h"
#include <cstdio>
#include <cstring>
#include <cstdarg>
using Sample = electrobun::WindowsAppearance;
using Observer = electrobun::AppearanceObserver;
using Setter = uint32_t (*)(Observer::Handler);
using Getter = uint32_t (*)(uint32_t*,uint32_t*,uint32_t*);
using Run = int (*)(const char*,const char*,const char*,int);
using Start = void (*)(const char*,const char*,const char*);
using Stop = void (*)();
static ULONGLONG epoch;
static const char *mode;
static HMODULE module;
static Stop stopLoop;
static bool done;
static unsigned calls;

static void note(const char *msg, ...) {
    std::fprintf(stderr, "[%s +%llums tid=%lu] ", mode, GetTickCount64()-epoch, GetCurrentThreadId());
    va_list args;
    va_start(args,msg);
    std::vfprintf(stderr,msg,args);
    va_end(args);
    std::fputc('\n',stderr);
    std::fflush(stderr);
}
[[noreturn]] static void fail(const char *stage, unsigned code) {
    note("FAILED %s code=%lu (0x%08lx)", stage, (unsigned long)code, (unsigned long)code);
    ExitProcess(7);
}
static bool has(const char *s) { return std::strstr(mode,s) != nullptr; }
template<typename T> static T sym(const char *name) {
    auto f=GetProcAddress(module,name);
    if (!f) fail(name,GetLastError());
    return reinterpret_cast<T>(f);
}
static void receive(uint32_t a,uint32_t f,uint32_t c) {
    note("callback %u available=%u flags=%u rgba=%08x",++calls,a,f,c);
}
static void readTwice() {
    for(unsigned i=1;i<=2;i++) {
        note("WindowsAppearance::read %u enter",i);
        auto s=Sample::read();
        note("WindowsAppearance::read %u exit available=%u flags=%u rgba=%08x",i,s.available,s.flags,s.rgba);
    }
}
static void winrtTwice() {
    using namespace winrt::Windows::UI::ViewManagement;
    for(unsigned i=1;i<=2;i++) {
        note("WinRT %u RoInitialize enter",i);
        HRESULT hr=RoInitialize(RO_INIT_SINGLETHREADED);
        note("WinRT %u RoInitialize exit 0x%08lx",i,(unsigned long)hr);
        if (SUCCEEDED(hr)||hr==RPC_E_CHANGED_MODE) {
            try {
                note("UISettings ctor enter");
                {
                    UISettings ui;
                    note("UISettings ctor exit, GetColorValue enter");
                    auto c=ui.GetColorValue(UIColorType::Accent);
                    note("GetColorValue exit rgba=%08x, release enter",Sample::pack(c));
                }
                note("UISettings release exit");
            } catch(const winrt::hresult_error &e) {
                note("UISettings caught HRESULT 0x%08lx",(unsigned long)(HRESULT)e.code());
            } catch(...) { note("UISettings caught exception"); }
        }
        if (SUCCEEDED(hr)) {
            note("RoUninitialize enter");
            RoUninitialize();
            note("RoUninitialize exit");
        }
    }
}
static Sample readLogged() {
    note("local reader enter");
    auto s=Sample::read();
    note("local reader exit available=%u flags=%u",s.available,s.flags);
    return s;
}
static void localObserver() {
    Observer observer{readLogged};
    auto instance=GetModuleHandleW(nullptr);
    note("local observer.set enter");
    auto err=observer.set(instance,receive);
    note("local observer.set exit status=%u",err);
    if (err||!calls) fail("local observer",err);
    readLogged();
    note("local observer detach enter");
    observer.set(instance,nullptr);
    note("local observer detach exit");
}
static void kitRead() {
    const bool core=has("core");
    const auto set=sym<Setter>(core?"electrobunSetSystemAppearanceChangeHandler":"setSystemAppearanceChangeHandler");
    const auto get=sym<Getter>(core?"electrobunGetSystemAppearance":"getSystemAppearance");
    uint32_t a=0,f=0,c=0;
    if (!has("-get")) {
        note("DLL subscribe enter");
        auto status=set(receive);
        note("DLL subscribe exit status=%u baseline_calls=%u",status,calls);
        if (status) fail("register",status);
        // Core consumes the native baseline itself before notifying the SDK.
        if ((!core&&!calls)||(core&&calls)) fail("baseline",calls);
    }
    note("DLL get enter");
    auto status=get(&a,&f,&c);
    note("DLL get exit status=%u available=%u flags=%u rgba=%08x",status,a,f,c);
    if (status||!a) fail("get",status);
}
static void finish(void*) {
    note("DONE, stopping event loop");
    done=true;
    if(stopLoop) stopLoop();
    else PostQuitMessage(0);
}
static void exercise(void*) {
    note("exercise enter");
    HRESULT outer=E_FAIL;
    if (has("outer")) {
        note("outer STA enter");
        outer=RoInitialize(RO_INIT_SINGLETHREADED);
        note("outer STA acquired 0x%08lx",(unsigned long)outer);
    }
    if(has("reader")) readTwice();
    else if(has("local")) localObserver();
    else if(has("winrt")) winrtTwice();
    else kitRead();
    if(SUCCEEDED(outer)) {
        note("outer STA release enter");
        RoUninitialize();
        note("outer STA release exit");
    }
    note("exercise exit, posting finish");
    if(!spark_dispatch::schedule(0,nullptr,finish)) fail("finish post",GetLastError());
}
// Catch a fault before Windows can silently suppress it in a TIMERPROC.
static void guarded(void *p) {
    __try { exercise(p); }
    __except(EXCEPTION_EXECUTE_HANDLER) { fail("structured exception",GetExceptionCode()); }
}
static void begin(void*) {
    note("bootstrap timer fired, dispatcher=%p",spark_dispatch::window);
    if(has("core")) {
        sym<void(*)(bool)>("setExitOnLastWindowClosed")(true);
        note("setExitOnLastWindowClosed complete");
    }
    if(has("posted")) {
        if(!spark_dispatch::schedule(0,nullptr,guarded)) fail("observer post",GetLastError());
    } else guarded(nullptr);
}
int main(int argc,char **argv) {
    if(argc!=2) return 2;
    epoch=GetTickCount64(); mode=argv[1];
    note("starting");
    const char *id="dev.electrobun.hello-spark", *title="Hello Spark", *channel="dev";
    if(has("core")||has("native")) {
        note("loading DLL");
        module=LoadLibraryW(has("core")?L"ElectrobunCore.dll":L"libNativeWrapper.dll");
        if(!module) fail("LoadLibrary",GetLastError());
        stopLoop=sym<Stop>("stopEventLoop");
        // The Zig SDK registers these before posting the initial timer.
        // The quit handler also resolves and loads libNativeWrapper.dll.
        if(has("core")) {
            sym<void(*)(bool)>("setExitOnLastWindowClosed")(true);
            sym<void(*)(Stop)>("setQuitRequestedHandler")(stopLoop);
            note("Core early event handlers installed");
        }
    }
    note("scheduling bootstrap");
    if(!spark_dispatch::schedule(0,nullptr,begin)) fail("schedule",GetLastError());
    note("loop enter");
    if(has("core")) {
        // Core normally calls forceExit(0) after stop, so the driver also checks DONE.
        auto result=sym<Run>("electrobun_core_run_main_thread")(id,title,channel,0);
        note("Core returned %d",result);
        if(result) return result;
    } else if(has("native")) {
        sym<Start>("startEventLoop")(id,title,channel);
    } else {
        MSG msg{};
        while(GetMessageW(&msg,nullptr,0,0)>0) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    note("loop exit");
    return done?0:3;
}
