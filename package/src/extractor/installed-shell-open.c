// Invoke the fixture's registered ProgID, never a user's chosen default.
// Keep the process handle so the test can uninstall after the launcher exits.
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>

int wmain(int argc, wchar_t **argv) {
    if (argc != 3 || wcsncmp(argv[1], L"EB", 2) != 0) return 2;
    if (FAILED(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE))) return 5;
    SHELLEXECUTEINFOW open = {0};
    open.cbSize = sizeof(open);
    open.fMask = SEE_MASK_CLASSNAME | SEE_MASK_NOASYNC | SEE_MASK_NOCLOSEPROCESS | SEE_MASK_FLAG_NO_UI;
    open.lpClass = argv[1];
    open.lpVerb = L"open";
    open.lpFile = argv[2];
    open.nShow = SW_SHOWNORMAL;
    if (!ShellExecuteExW(&open) || !open.hProcess) {
        fprintf(stderr, "ShellExecuteExW failed (%lu)\n", GetLastError());
        CoUninitialize();
        return 3;
    }
    DWORD code = 0;
    BOOL exited = WaitForSingleObject(open.hProcess, 60000) == WAIT_OBJECT_0 &&
                  GetExitCodeProcess(open.hProcess, &code);
    CloseHandle(open.hProcess);
    CoUninitialize();
    return exited ? (int)code : 4;
}
