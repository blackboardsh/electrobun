#pragma once

#include <stdint.h>

// Core validates and owns these immutable rules for the process lifetime.
// Optional strings are empty. A hit records only a rule index, never a URL.
struct ElectrobunNetworkRule {
    const char* origin;
    const char* method;
    const char* name;
    const char* value;
    uint32_t action; // 1 observe, 2 block, 3 setHeader
};

// During installation only, UINT32_MAX marks counters as unsupported.
using ElectrobunNetworkHit = void (*)(uint32_t token, uint32_t ruleIndex);
