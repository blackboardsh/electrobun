#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <shobjidl.h>
#include <initguid.h>
#include <propkey.h>
#include "../native/shared/windows_app_id.h"

// Write the Shell link and its identity together. WScript.Shell cannot
// persist System.AppUserModel.ID and leaves pins grouped by executable.
int electrobun_create_shortcut(const WCHAR *path, const WCHAR *target, const WCHAR *cwd,
                               const char *identifier, const char *channel) {
    WCHAR id[35];
    if (!electrobun_app_id(identifier, channel, id)) return 0;
    HRESULT init = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(init) && init != RPC_E_CHANGED_MODE) return 0;
    IShellLinkW *link = NULL;
    IPropertyStore *store = NULL;
    IPersistFile *file = NULL;
    PROPVARIANT value = {0};
    value.vt = VT_LPWSTR;
    value.pwszVal = id;
    HRESULT hr = CoCreateInstance(&CLSID_ShellLink, NULL, CLSCTX_INPROC_SERVER,
                                  &IID_IShellLinkW, (void **)&link);
    if (SUCCEEDED(hr)) hr = IShellLinkW_SetPath(link, target);
    if (SUCCEEDED(hr)) hr = IShellLinkW_SetWorkingDirectory(link, cwd);
    if (SUCCEEDED(hr)) hr = IShellLinkW_SetIconLocation(link, target, 0);
    if (SUCCEEDED(hr)) hr = IShellLinkW_QueryInterface(link, &IID_IPropertyStore, (void **)&store);
    if (SUCCEEDED(hr)) hr = IPropertyStore_SetValue(store, &PKEY_AppUserModel_ID, &value);
    if (SUCCEEDED(hr)) hr = IPropertyStore_Commit(store);
    if (SUCCEEDED(hr)) hr = IShellLinkW_QueryInterface(link, &IID_IPersistFile, (void **)&file);
    if (SUCCEEDED(hr)) hr = IPersistFile_Save(file, path, TRUE);
    if (file) IPersistFile_Release(file);
    if (store) IPropertyStore_Release(store);
    if (link) IShellLinkW_Release(link);
    if (SUCCEEDED(init)) CoUninitialize();
    return SUCCEEDED(hr);
}
