#pragma once

#include <stdbool.h>
#include <wchar.h>

enum { ELECTROBUN_APP_USER_MODEL_ID_CAPACITY = 129 };

// Keep stable installs on the configured identifier and distinguish other channels.
static inline bool electrobun_windows_app_user_model_id(
    const wchar_t* identifier, const wchar_t* channel,
    wchar_t result[ELECTROBUN_APP_USER_MODEL_ID_CAPACITY]) {
    const size_t identifier_length = wcslen(identifier);
    const size_t channel_length = wcscmp(channel, L"stable") == 0 ? 0 : wcslen(channel);
    const size_t suffix_length = channel_length ? channel_length + 1 : 0;
    if (!identifier_length || identifier_length + suffix_length >= ELECTROBUN_APP_USER_MODEL_ID_CAPACITY ||
        wcschr(identifier, L' ') || (channel_length && wcschr(channel, L' '))) {
        return false;
    }

    wmemcpy(result, identifier, identifier_length);
    if (channel_length) {
        result[identifier_length] = L'.';
        wmemcpy(result + identifier_length + 1, channel, channel_length);
    }
    result[identifier_length + suffix_length] = L'\0';
    return true;
}
