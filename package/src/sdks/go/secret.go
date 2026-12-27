//go:build cgo

package electrobun

/*
#include <stdint.h>
typedef struct { uint32_t status, used; } eb_secret_result;
static eb_secret_result eb_secret(void* fn, uint32_t op, const uint8_t* key, uint32_t keylen, uint8_t* data, uint32_t size) {
	eb_secret_result r = {0};
	r.status = ((uint32_t (*)(uint32_t, const uint8_t*, uint32_t, uint8_t*, uint32_t, uint32_t*))fn)(
		op, key, keylen, data, size, &r.used);
	return r;
}
*/
import "C"

import (
	"bytes"
	"errors"
	"unsafe"
)

// SecretError is specific to the credential store. Errors contain no key,
// value, native error text, or application identity.
type SecretError uint32

const (
	SecretUnavailable     SecretError = 1
	SecretDenied          SecretError = 2
	SecretCancelled       SecretError = 3
	SecretFailed          SecretError = 4
	SecretInvalidArgument SecretError = 5
	SecretWouldBlock      SecretError = 8
	SecretNotFound        SecretError = 10
	SecretLocked          SecretError = 11
)

var secretMessages = [...]string{
	SecretUnavailable:     "secret store unavailable",
	SecretDenied:          "secret access denied",
	SecretCancelled:       "secret access cancelled",
	SecretFailed:          "secret operation failed",
	SecretInvalidArgument: "invalid secret argument",
	SecretWouldBlock:      "secret operation requires a worker",
	SecretNotFound:        "secret not found",
	SecretLocked:          "secret store locked",
}

func (e SecretError) Error() string {
	if e >= SecretError(len(secretMessages)) || secretMessages[e] == "" {
		return secretMessages[SecretFailed]
	}
	return secretMessages[e]
}

func (e SecretError) Is(target error) bool {
	return e == SecretUnavailable && target == errors.ErrUnsupported
}

const (
	secretGet      = 1
	secretSet      = 2
	secretDelete   = 3
	maxSecretBytes = 2048
)

// GetSecret synchronously reads a binary value scoped to this packaged app
// and channel. Call only on a trusted host worker goroutine. The caller owns
// the returned bytes and should clear them as soon as they are no longer needed.
func (c *Core) GetSecret(key string) ([]byte, error) {
	return c.secret(secretGet, key, make([]byte, maxSecretBytes))
}

// SetSecret synchronously stores 1..2048 binary bytes. Call only on a trusted
// host worker goroutine. The caller retains ownership and should clear value
// after use. Keys must be 1..256 UTF-8 bytes without NUL.
func (c *Core) SetSecret(key string, value []byte) error {
	if len(value) == 0 || len(value) > maxSecretBytes {
		return SecretInvalidArgument
	}
	_, err := c.secret(secretSet, key, value)
	return err
}

// DeleteSecret synchronously removes one key. Call only on a trusted host
// worker goroutine. An absent key returns SecretNotFound.
func (c *Core) DeleteSecret(key string) error {
	_, err := c.secret(secretDelete, key, nil)
	return err
}

func (c *Core) secret(op uint32, key string, data []byte) ([]byte, error) {
	if op == secretGet {
		defer clear(data)
	}
	if len(key) == 0 || len(key) > 256 || !validLaunchText(key) {
		return nil, SecretInvalidArgument
	}
	if c.lib == nil {
		return nil, SecretUnavailable
	}
	fn := lookupLibrarySymbol(c.lib, "electrobunSecret")
	if fn == nil {
		return nil, SecretUnavailable
	}

	// Borrow the input key and set value without C string copies. Only get
	// writes into data, and its entire scratch buffer is wiped on all exits.
	r := C.eb_secret(fn, C.uint32_t(op), (*C.uint8_t)(unsafe.Pointer(unsafe.StringData(key))), C.uint32_t(len(key)),
		(*C.uint8_t)(unsafe.SliceData(data)), C.uint32_t(len(data)))
	if op == secretGet && r.status == 0 {
		if r.used == 0 || r.used > maxSecretBytes {
			return nil, SecretFailed
		}
		return bytes.Clone(data[:r.used]), nil
	}
	status := SecretError(r.status)
	if r.used != 0 || status >= SecretError(len(secretMessages)) {
		return nil, SecretFailed
	}
	if status == 0 {
		return nil, nil
	}
	if secretMessages[status] == "" {
		return nil, SecretFailed
	}
	return nil, status
}
