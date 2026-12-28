#define COBJMACROS
#include <windows.h>
#include <shobjidl.h>
#include <propsys.h>
#include "../native/shared/windows_app_user_model_id.h"

HRESULT electrobun_set_windows_shortcut_app_id(
    const wchar_t* shortcut, const wchar_t* identifier, const wchar_t* channel) {
    wchar_t app_id[ELECTROBUN_APP_USER_MODEL_ID_CAPACITY];
    if (!electrobun_windows_app_user_model_id(identifier, channel, app_id)) return S_FALSE;

    const HRESULT init = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(init) && init != RPC_E_CHANGED_MODE) return init;

    // PKEY_AppUserModel_ID
    const PROPERTYKEY key = {{0x9f4c2855, 0x9f79, 0x4b39, {0xa8, 0xd0, 0xe1, 0xd4, 0x2d, 0xe1, 0xd5, 0xf3}}, 5};
    IPersistFile* file = NULL;
    IPropertyStore* properties = NULL;
    HRESULT hr = CoCreateInstance(&CLSID_ShellLink, NULL, CLSCTX_INPROC_SERVER, &IID_IPersistFile, (void**)&file);
    if (SUCCEEDED(hr)) hr = IPersistFile_Load(file, shortcut, STGM_READWRITE);
    if (SUCCEEDED(hr)) hr = IPersistFile_QueryInterface(file, &IID_IPropertyStore, (void**)&properties);
    if (SUCCEEDED(hr)) {
        PROPVARIANT value = {0};
        value.vt = VT_LPWSTR;
        value.pwszVal = app_id;
        hr = IPropertyStore_SetValue(properties, &key, &value);
    }
    if (SUCCEEDED(hr)) hr = IPropertyStore_Commit(properties);
    if (SUCCEEDED(hr)) hr = IPersistFile_Save(file, shortcut, TRUE);
    if (properties) IPropertyStore_Release(properties);
    if (file) IPersistFile_Release(file);
    if (SUCCEEDED(init)) CoUninitialize();
    return hr;
}
