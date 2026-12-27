#pragma once

#include <Windows.h>
#include <wincred.h>
#include <cstdint>
#include <cstring>

namespace electrobun::windowsSecret {

// No default backend: the standalone test links only fake providers.
struct Provider {
    decltype(&CredReadW) read;
    decltype(&CredWriteW) write;
    decltype(&CredDeleteW) erase;
    decltype(&CredFree) release;
};

constexpr uint32_t limit = 2048;
constexpr size_t digestLength = 64;
constexpr char prefix[] = "Electrobun.v1.";
constexpr size_t serviceLength = sizeof(prefix) - 1 + digestLength;

inline bool validDigest(const char* digest) {
    if (!digest) return false;
    for (size_t i = 0; i < digestLength; ++i) {
        char c = digest[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return digest[digestLength] == '\0';
}

inline uint32_t status(DWORD error) {
    switch (error) {
        case ERROR_NO_SUCH_LOGON_SESSION:
        case ERROR_SERVICE_DISABLED:
        case ERROR_SERVICE_NOT_ACTIVE:
        case ERROR_NOT_SUPPORTED:
        case ERROR_CALL_NOT_IMPLEMENTED: return 1;
        case ERROR_ACCESS_DENIED:
        case ERROR_ACCESS_DISABLED_BY_POLICY:
        case ERROR_PRIVILEGE_NOT_HELD: return 2;
        case ERROR_OPERATION_ABORTED:
        case ERROR_CANCELLED: return 3;
        case ERROR_ACCOUNT_LOCKED_OUT: return 11;
        default: return 4;
    }
}

inline uint32_t perform(const Provider& api, DWORD uiThread, uint32_t op,
                        const char* service, const char* account, uint8_t* data,
                        uint32_t length, uint32_t* used) {
    if (used) *used = 0;
    if (op == 1 && data && length == limit) SecureZeroMemory(data, limit);
    if (!used || !service || std::strncmp(service, prefix, sizeof(prefix) - 1) != 0 ||
        !validDigest(service + sizeof(prefix) - 1) || !validDigest(account)) return 5;
    switch (op) {
        case 1: if (!data || length != limit) return 5; break;
        case 2: if (!data || length == 0 || length > limit) return 5; break;
        case 3: if (data || length) return 5; break;
        default: return 5;
    }
    if (uiThread == GetCurrentThreadId()) return 8;

    // Generic credentials are keyed by TargetName, not UserName. Both
    // digests are required to isolate keys, package IDs and channels.
    wchar_t target[serviceLength + 1 + digestLength + 1]{};
    for (size_t i = 0; i < serviceLength; ++i) target[i] = service[i];
    target[serviceLength] = L'.';
    wchar_t* user = target + serviceLength + 1;
    for (size_t i = 0; i < digestLength; ++i) user[i] = account[i];

    if (op == 2) {
        CREDENTIALW credential{};
        credential.Type = CRED_TYPE_GENERIC;
        credential.TargetName = target;
        credential.UserName = user;
        credential.Persist = CRED_PERSIST_LOCAL_MACHINE;
        credential.CredentialBlob = data; // Borrow caller bytes during this synchronous call.
        credential.CredentialBlobSize = length;
        if (api.write(&credential, 0)) return 0;
        return status(GetLastError());
    }
    if (op == 3) {
        if (api.erase(target, CRED_TYPE_GENERIC, 0)) return 0;
        const DWORD error = GetLastError();
        return error == ERROR_NOT_FOUND ? 10 : status(error);
    }

    PCREDENTIALW credential = nullptr;
    if (!api.read(target, CRED_TYPE_GENERIC, 0, &credential)) {
        const DWORD error = GetLastError();
        return error == ERROR_NOT_FOUND ? 10 : status(error);
    }
    if (!credential) return 4;
    auto* bytes = credential->CredentialBlob;
    const DWORD size = credential->CredentialBlobSize;
    if (credential->Type == CRED_TYPE_GENERIC && bytes && size && size <= limit) {
        std::memcpy(data, bytes, size);
        *used = size;
    }
    // Credential Manager returns one allocation including the binary blob.
    // Scrub it even if a different client stored a value outside our limits.
    if (bytes && size) SecureZeroMemory(bytes, size);
    api.release(credential);
    return *used ? 0 : 4;
}

} // namespace electrobun::windowsSecret
