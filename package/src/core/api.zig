//! Stable status codes for additive Core entry points. Existing functions
//! keep their original return types and error conventions.
pub const Status = enum(u32) {
    ok = 0,
    unavailable = 1,
    denied = 2,
    cancelled = 3,
    failed = 4,
    invalid_argument = 5,
    invalid_handle = 6,
    buffer_too_small = 7,
    would_block = 8,
    closed = 9,
};
