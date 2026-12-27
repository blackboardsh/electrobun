//go:build cgo

package electrobun

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

// Isolated ABI stub. Never accesses a system credential store.
const secretFixture = `
#include <stdint.h>
#include <string.h>
static uint8_t slot[2048];
static uint32_t size;
static uint32_t reads;
FIXTURE_EXPORT uint32_t electrobunSecret(uint32_t op, const uint8_t *key, uint32_t n, uint8_t *data, uint32_t len, uint32_t *used) {
	if (!used || !key || !n || n>256 || memchr(key,0,n)) return 4;
	*used=0;
	strcpy(fixture_error,"private fixture message");
	if (op==1) {
		if (!data || len!=2048) return 4;
		memset(data,0xab,len); // even on failure and beyond used
		if (n==1) {
			if (*key=='z') return 0;
			if (*key=='x') { *used=len+1; return 0; }
			return *key;
		}
		if (reads++) return 4;
		if (!size) return 10;
		memcpy(data,slot,size);
		*used=size;
		return 0;
	}
	if (op==2) {
		if (!data || !len || len>2048) return 4;
		if (n==1) { *used=1; return 0; }
		reads=0;
		size=len;
		memcpy(slot,data,len);
		return 0;
	}
	if (op==3) {
		if (data || len) return 4;
		if (!size) return 10;
		memset(slot,0,sizeof(slot));
		reads=size=0;
		return 0;
	}
	return 4;
}
`

func TestSecretBinaryOwnership(t *testing.T) {
	c := loadCoreFixture(t, false, secretFixture)
	key := strings.Repeat("é", 128)
	for _, value := range [][]byte{{0}, {0xff, 0, 1}, bytes.Repeat([]byte{0x80, 0}, 1024)} {
		input := bytes.Clone(value)
		if err := c.SetSecret(key, input); err != nil || !bytes.Equal(input, value) {
			t.Fatal("set failed or changed caller input")
		}
		clear(input)
		got, err := c.GetSecret(key)
		if err != nil || !bytes.Equal(got, value) {
			t.Fatal("binary read failed")
		}
		if err := c.DeleteSecret(key); err != nil || !bytes.Equal(got, value) {
			t.Fatal("delete failed or changed caller result")
		}
		clear(got)
		if err := c.DeleteSecret(key); err != SecretNotFound {
			t.Fatal("missing delete")
		}
		if b, err := c.GetSecret(key); err != SecretNotFound || b != nil {
			t.Fatal("missing get")
		}
	}
}

func TestSecretStatusAndScratch(t *testing.T) {
	c := loadCoreFixture(t, false, secretFixture)
	var scratch, zero [2048]byte
	if err := c.SetSecret("stub", []byte{1}); err != nil {
		t.Fatal("set")
	}
	got, err := c.secret(secretGet, "stub", scratch[:])
	if err != nil || !bytes.Equal(got, []byte{1}) || scratch != zero {
		t.Fatal("successful get did not clear full scratch")
	}
	clear(got)
	for code, want := range map[byte]SecretError{
		1: SecretUnavailable, 2: SecretDenied, 3: SecretCancelled, 4: SecretFailed, 5: SecretInvalidArgument,
		8: SecretWouldBlock, 10: SecretNotFound, 11: SecretLocked, 6: SecretFailed, 127: SecretFailed,
		'z': SecretFailed, 'x': SecretFailed,
	} {
		b, err := c.secret(secretGet, string([]byte{code}), scratch[:])
		if b != nil || err != want || strings.Contains(err.Error(), "private") || scratch != zero {
			t.Fatal("invalid secret status, disclosure, or uncleared scratch")
		}
	}
	if err := c.SetSecret("x", []byte{1}); err != SecretFailed {
		t.Fatal("nonzero used for set")
	}
}

func TestSecretArgumentsAndOlderCore(t *testing.T) {
	c := loadCoreFixture(t, false, "")
	for _, key := range []string{"", "a\x00b", "\xff", strings.Repeat("x", 257)} {
		_, read := c.GetSecret(key)
		if read != SecretInvalidArgument || c.DeleteSecret(key) != SecretInvalidArgument || c.SetSecret(key, []byte{1}) != SecretInvalidArgument {
			t.Fatal("invalid key")
		}
	}
	for _, value := range [][]byte{nil, {}, make([]byte, 2049)} {
		if c.SetSecret("stub", value) != SecretInvalidArgument {
			t.Fatal("invalid length")
		}
	}
	_, read := c.GetSecret("stub")
	for _, err := range []error{read, c.SetSecret("stub", []byte{1}), c.DeleteSecret("stub")} {
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Fatal("unexpected fallback")
		}
	}
}
