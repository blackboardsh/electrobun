#include "secret.h"
#include <algorithm>
#include <cassert>
#include <string>
#include <thread>

using namespace electrobun::secrets;

// Never call loadKeychain or request a real authentication context.
@interface FakeAuth : NSObject
@property(nonatomic) BOOL interactionNotAllowed;
@end
@implementation FakeAuth
@end

static constexpr char account[] =
    "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
static const std::string service = std::string("Electrobun.v1.") + account;
static OSStatus result;
static int loads, reads, inserts, updates, deletes;
static uint8_t buffer[2048];
static uint8_t sample[] = {0xff, 0, 0x7f, 0};
static uint32_t used;
static id stored;

static NSDictionary *check(CFDictionaryRef attributes) {
  NSDictionary *q = (__bridge NSDictionary *)attributes;
  assert([q[@"class"] isEqual:@"password"] && [q[@"group"] isEqual:@"TEAM.example.app"]);
  assert(!strcmp([q[@"service"] UTF8String], service.c_str()));
  assert(!strcmp([q[@"account"] UTF8String], account));
  assert([q[@"protected"] isEqual:@YES] && [q[@"sync"] isEqual:@NO]);
  assert([q[@"accessible"] isEqual:@"localUnlocked"]);
  assert([(FakeAuth *)q[@"context"] interactionNotAllowed]);
  return q;
}
static OSStatus readItem(CFDictionaryRef attributes, CFTypeRef *out) {
  NSDictionary *q = check(attributes);
  ++reads;
  assert(out && [q[@"return"] isEqual:@YES] && !q[@"value"]);
  *out = CFBridgingRetain(stored);
  return result;
}
static OSStatus insertItem(CFDictionaryRef attributes, CFTypeRef *out) {
  NSDictionary *q = check(attributes);
  ++inserts;
  NSData *value = q[@"value"];
  assert(!out && !q[@"return"] && value.length == sizeof(sample));
  assert(value.bytes == sample); // Borrow the exact input buffer.
  return result;
}
static OSStatus updateItem(CFDictionaryRef attributes, CFDictionaryRef patch) {
  NSDictionary *q = check(attributes);
  ++updates;
  assert(!q[@"return"] && !q[@"value"]);
  NSDictionary *changes = (__bridge NSDictionary *)patch;
  NSData *value = changes[@"value"];
  assert(changes.count == 1 && value.length == sizeof(sample) && value.bytes == sample);
  return errSecSuccess;
}
static OSStatus deleteItem(CFDictionaryRef attributes) {
  NSDictionary *q = check(attributes);
  ++deletes;
  assert(!q[@"return"] && !q[@"value"]);
  return result;
}
static Keychain fake;
static const Keychain &backend() {
  ++loads;
  return fake;
}

static uint32_t get() {
  used = 99;
  memset(buffer, 0xa5, sizeof(buffer));
  uint32_t code = perform(1, service.c_str(), account, buffer, sizeof(buffer), &used, backend);
  if (code) assert(!used);
  assert(used <= sizeof(buffer));
  assert(std::all_of(buffer + used, buffer + sizeof(buffer), [](uint8_t b) { return !b; }));
  return code;
}
static void worker() {
  @autoreleasepool {
    const char *s = service.c_str();
    assert(perform(0, s, account, nullptr, 0, &used, backend) == 5);
    assert(perform(1, s, account, buffer, sizeof(buffer), nullptr, backend) == 5);
    assert(perform(1, s, account, buffer, 2047, &used, backend) == 5);
    assert(perform(2, s, account, sample, 0, &used, backend) == 5);
    assert(perform(2, s, account, sample, 2049, &used, backend) == 5);
    assert(perform(3, s, account, sample, 0, &used, backend) == 5);
    assert(perform(3, s, account + 1, nullptr, 0, &used, backend) == 5);
    assert(perform(3, s + 1, account, nullptr, 0, &used, backend) == 5);
    std::string malformed(account);
    malformed[6] = 'A';
    assert(perform(3, s, malformed.c_str(), nullptr, 0, &used, backend) == 5);
    assert(!loads && !used);
    assert(get() == 1 && loads == 1);
    fake = {readItem, insertItem, updateItem, deleteItem, FakeAuth.class, nil,
            @"class", @"password", @"service", @"account", @"group", @"protected",
            @"context", @"sync", @"accessible", @"localUnlocked", @"return", @"value"};
    assert(get() == 2 && !reads);
    fake.group = @"TEAM.example.app";
    stored = [NSData dataWithBytes:sample length:sizeof(sample)];
    assert(get() == 0 && used == sizeof(sample) && !memcmp(buffer, sample, used));
    assert(reads == 1 && !updates && !inserts && !deletes);
    stored = [NSMutableData dataWithLength:2048];
    assert(get() == 0 && used == 2048);
    stored = [NSMutableData dataWithLength:2049];
    assert(get() == 4);
    stored = [NSData data];
    assert(get() == 4);
    stored = @"not data";
    assert(get() == 4);
    stored = nil;
    assert(get() == 4);

    for (auto [error, expected] : {std::pair<OSStatus, uint32_t>{errSecItemNotFound, 10},
        {errSecInteractionNotAllowed, 11}, {errSecInteractionRequired, 11},
        {errSecNotAvailable, 1}, {errSecAuthFailed, 2}, {errSecMissingEntitlement, 2},
        {errSecUserCanceled, 3}, {errSecInternalComponent, 4}}) {
      result = error;
      assert(get() == expected && !inserts && !updates && !deletes);
    }
    result = errSecSuccess;
    assert(perform(2, s, account, sample, sizeof(sample), &used, backend) == 0);
    assert(!used && inserts == 1 && !updates);
    result = errSecDuplicateItem;
    assert(perform(2, s, account, sample, sizeof(sample), &used, backend) == 0);
    assert(inserts == 2 && updates == 1 && !deletes);
    result = errSecInteractionNotAllowed;
    assert(perform(2, s, account, sample, sizeof(sample), &used, backend) == 11);
    assert(inserts == 3 && updates == 1 && !deletes);
    result = errSecItemNotFound;
    assert(perform(2, s, account, sample, sizeof(sample), &used, backend) == 4);
    assert(perform(3, s, account, nullptr, 0, &used, backend) == 10);
    result = errSecSuccess;
    assert(perform(3, s, account, nullptr, 0, &used, backend) == 0 && deletes == 2 && !used);
    fake = {};
  }
}
int main() {
  assert(get() == 8 && !loads);
  std::thread(worker).join();
  puts("PASS: mocked macOS Keychain isolation, binary secrets and failures");
}
