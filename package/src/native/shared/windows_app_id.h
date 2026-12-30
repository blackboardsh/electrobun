#pragma once
#include <windows.h>
#include <wincrypt.h>
#include <string.h>

// Match windows_associations.zig. The bounded ASCII ID also works for long
// identifiers, Unicode display names and parallel installs on other channels.
static BOOL electrobun_app_id(const char *identifier, const char *channel, WCHAR id[35]) {
    HCRYPTPROV provider = 0;
    HCRYPTHASH hash = 0;
    BYTE digest[32];
    DWORD size = sizeof(digest);
    static const WCHAR hex[] = L"0123456789abcdef";
    if (!*identifier || !*channel ||
        !CryptAcquireContextW(&provider, NULL, NULL, PROV_RSA_AES, CRYPT_VERIFYCONTEXT)) return FALSE;
    BOOL ok = CryptCreateHash(provider, CALG_SHA_256, 0, 0, &hash) &&
        CryptHashData(hash, (const BYTE *)identifier, (DWORD)strlen(identifier) + 1, 0) &&
        CryptHashData(hash, (const BYTE *)channel, (DWORD)strlen(channel), 0) &&
        CryptGetHashParam(hash, HP_HASHVAL, digest, &size, 0) && size == sizeof(digest);
    if (hash) CryptDestroyHash(hash);
    CryptReleaseContext(provider, 0);
    if (!ok) return FALSE;
    id[0] = L'E';
    id[1] = L'B';
    for (unsigned i = 0; i < 16; ++i) {
        id[2 + 2*i] = hex[digest[i] >> 4];
        id[3 + 2*i] = hex[digest[i] & 15];
    }
    id[34] = 0;
    return TRUE;
}
