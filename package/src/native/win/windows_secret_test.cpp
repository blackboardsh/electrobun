#undef NDEBUG
#include "windows_secret.h"
#include <algorithm>
#include <array>
#include <cassert>
#include <string>

using namespace electrobun::windowsSecret;

// These are the only provider functions linked into this harness. They
// never contact the current account's credential store.
static const std::string service = std::string("Electrobun.v1.") + std::string(64, 'a');
static const std::string account(64, 'b');
static const std::wstring target = L"Electrobun.v1." + std::wstring(64, L'a') + L"." + std::wstring(64, L'b');
static std::array<BYTE, limit + 1> blob{};
static CREDENTIALW sample{};
static DWORD error;
static unsigned reads, writes, deletes, releases;
static BYTE* borrowed;

static BOOL result() {
    SetLastError(error);
    return !error;
}

static BOOL WINAPI readMock(LPCWSTR name, DWORD type, DWORD flags, PCREDENTIALW* out) {
    assert(name == target && type == CRED_TYPE_GENERIC && !flags);
    ++reads;
    if (!error) *out = &sample;
    return result();
}

static BOOL WINAPI writeMock(PCREDENTIALW input, DWORD flags) {
    assert(input->TargetName == target && !flags);
    assert(input->UserName == std::wstring(64, L'b'));
    assert(input->Type == CRED_TYPE_GENERIC && input->Persist == CRED_PERSIST_LOCAL_MACHINE);
    assert(input->CredentialBlob == borrowed && input->CredentialBlobSize <= limit);
    ++writes;
    if (!error) {
        sample.Type = input->Type;
        sample.CredentialBlob = blob.data();
        sample.CredentialBlobSize = input->CredentialBlobSize;
        std::copy_n(borrowed, sample.CredentialBlobSize, blob.begin());
    }
    return result();
}

static BOOL WINAPI deleteMock(LPCWSTR name, DWORD type, DWORD flags) {
    assert(name == target && type == CRED_TYPE_GENERIC && !flags);
    ++deletes;
    return result();
}

static void WINAPI releaseMock(void* allocation) {
    assert(allocation == &sample);
    if (sample.CredentialBlob) {
        for (DWORD i = 0; i < sample.CredentialBlobSize; ++i) assert(blob[i] == 0);
    }
    ++releases;
}

int main() {
    const Provider api{readMock, writeMock, deleteMock, releaseMock};
    std::array<BYTE, limit> input{}, output{};
    for (size_t i = 0; i < limit; ++i) input[i] = static_cast<BYTE>(i);
    const auto original = input;
    borrowed = input.data();
    uint32_t used = 0;
    auto call = [&](uint32_t op, BYTE* bytes, uint32_t size, DWORD ui = 0) {
        used = 999;
        const auto status = perform(api, ui, op, service.c_str(), account.c_str(), bytes, size, &used);
        if (status || op != 1) assert(!used);
        return status;
    };
    auto get = [&](uint32_t status, DWORD ui = 0) {
        output.fill(0xff);
        assert(call(1, output.data(), limit, ui) == status);
        for (size_t i = used; i < output.size(); ++i) assert(output[i] == 0);
    };

    get(8, GetCurrentThreadId());
    assert(call(2, borrowed, 1, GetCurrentThreadId()) == 8);
    assert(call(3, nullptr, 0, GetCurrentThreadId()) == 8);
    assert(call(1, output.data(), limit - 1) == 5 && call(1, nullptr, limit) == 5);
    assert(call(2, nullptr, 1) == 5 && call(2, borrowed, 0) == 5 && call(2, borrowed, limit + 1) == 5);
    assert(call(3, borrowed, 0) == 5 && call(3, nullptr, 1) == 5 && call(4, nullptr, 0) == 5);
    for (const auto& bad : {std::string(), account + "a", std::string(64, 'A'), std::string(64, 'x')}) {
        assert(perform(api, 0, 3, service.c_str(), bad.c_str(), nullptr, 0, &used) == 5);
        assert(perform(api, 0, 3, bad.c_str(), account.c_str(), nullptr, 0, &used) == 5);
    }
    assert(perform(api, 0, 3, service.c_str(), account.c_str(), nullptr, 0, nullptr) == 5);
    assert(!reads && !writes && !deletes && !releases);

    for (uint32_t size : {1u, 7u, limit}) {
        assert(call(2, borrowed, size) == 0 && input == original);
        get(0);
        assert(used == size && std::equal(input.begin(), input.begin() + used, output.begin()));
    }
    assert(call(3, nullptr, 0) == 0);
    sample.CredentialBlobSize = limit + 1;
    blob.fill(0xff);
    get(4);
    sample.CredentialBlobSize = 0;
    get(4);
    sample.CredentialBlobSize = 1;
    sample.CredentialBlob = nullptr;
    get(4);
    assert(reads == 6 && releases == 6 && writes == 3 && deletes == 1);

    for (auto [winError, expected] : std::array<std::pair<DWORD, uint32_t>, 6>{{
        {ERROR_NOT_FOUND, 10}, {ERROR_NO_SUCH_LOGON_SESSION, 1}, {ERROR_ACCESS_DENIED, 2},
        {ERROR_CANCELLED, 3}, {ERROR_ACCOUNT_LOCKED_OUT, 11}, {ERROR_INVALID_DATA, 4},
    }}) {
        error = winError;
        get(expected);
        assert(call(3, nullptr, 0) == expected);
        assert(call(2, borrowed, 1) == (expected == 10 ? 4 : expected));
    }
    assert(releases == 6 && input == original);
}
