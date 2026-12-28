// Stable numeric Core status ABI. Unknown codes are treated as failures.
export const statuses = [
	"ok", "unavailable", "denied", "cancelled", "failed", "invalid_argument",
	"invalid_handle", "buffer_too_small", "would_block", "closed",
] as const;
