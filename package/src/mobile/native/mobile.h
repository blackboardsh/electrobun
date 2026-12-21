#pragma once
#ifdef __cplusplus
extern "C" {
#endif

// Serialized dispatch (iOS main thread, Android bridge or lifecycle thread). The caller owns the NUL-terminated
// UTF-8 input. Copy it before returning if needed. Return borrowed UTF-8
// storage that stays valid until at least the next dispatch. Do not unwind.
// Hosts send "start", "pause" and "resume" and ignore their replies.
const char *electrobun_mobile_dispatch(const char *message);

#ifdef __cplusplus
}
#endif
