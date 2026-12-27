#pragma once

#include <stdint.h>

// Trusted host output only. Settings are borrowed for start, encoded data
// for the duration of done. Only Core handles destination paths.
typedef struct EBPageSettings {
  double width, height, marginTop, marginRight, marginBottom, marginLeft;
} EBPageSettings;

typedef void (*EBWebviewOutputDone)(uint64_t token, uint32_t status,
                                    const uint8_t *data, uint32_t length);
