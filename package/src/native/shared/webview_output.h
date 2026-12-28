#pragma once

#include <stdint.h>

// Trusted host output only. Settings are borrowed for start, encoded data
// for the duration of done. Only Core handles destination paths.
typedef struct EBPageSettings {
  double width, height, marginTop, marginRight, marginBottom, marginLeft;
} EBPageSettings;

typedef void (*EBWebviewOutputDone)(uint64_t token, uint32_t status,
                                    const uint8_t *data, uint32_t length);

#ifdef __cplusplus
#include <atomic>

namespace electrobun {
// A replacement view may use a different renderer on a different UI thread.
// Only ticket uniqueness crosses threads. Zero stays reserved, even at wrap.
inline uint64_t nextOutputDocument() {
    static std::atomic<uint64_t> next{1};
    uint64_t ticket = next.load(std::memory_order_relaxed);
    while (ticket && !next.compare_exchange_weak(ticket, ticket + 1, std::memory_order_relaxed)) {}
    return ticket;
}
}
#endif
