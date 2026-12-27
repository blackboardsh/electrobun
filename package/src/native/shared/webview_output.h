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
namespace electrobun {
// UI thread only. A replacement view can reuse an SDK id with a different
// renderer. The two renderers must never issue the same document ticket.
inline uint64_t nextOutputDocument() {
    static uint64_t next = 1;
    return next ? next++ : 0;
}
}
#endif
