#pragma once

#import <Foundation/Foundation.h>
#import <LocalAuthentication/LAContext.h>
#import <Security/SecItem.h>
#import <Security/SecTask.h>
#include <cstring>
#include <dlfcn.h>
#include <pthread.h>

namespace electrobun::secrets {

// No security framework imports in the app's load commands. Resolve only
// from the OS frameworks, once, after rejecting UI-thread and invalid calls.
struct Keychain {
  decltype(&SecItemCopyMatching) read;
  decltype(&SecItemAdd) add;
  decltype(&SecItemUpdate) update;
  decltype(&SecItemDelete) remove;
  Class contextClass;
  NSString *group;
  NSString *itemClass, *genericPassword, *service, *account, *accessGroup;
  NSString *protectedStore, *authContext, *sync, *accessible, *localUnlocked;
  NSString *returnData, *valueData;
};

static Keychain loadKeychain() {
  void *security = dlopen("/System/Library/Frameworks/Security.framework/Security",
                          RTLD_LAZY | RTLD_LOCAL);
  if (!security || !dlopen("/System/Library/Frameworks/LocalAuthentication.framework/LocalAuthentication",
                           RTLD_LAZY | RTLD_LOCAL)) return {};
  Keychain api{};
  api.contextClass = NSClassFromString(@"LAContext");
  if (![api.contextClass instancesRespondToSelector:@selector(setInteractionNotAllowed:)]) return {};
  decltype(&SecTaskCreateFromSelf) create;
  decltype(&SecTaskCopyValueForEntitlement) entitlement;
#define EB_SEC_FN(field, name) \
  field = reinterpret_cast<decltype(field)>(dlsym(security, #name)); \
  if (!field) return {}
  EB_SEC_FN(create, SecTaskCreateFromSelf);
  EB_SEC_FN(entitlement, SecTaskCopyValueForEntitlement);
  EB_SEC_FN(api.read, SecItemCopyMatching);
  EB_SEC_FN(api.add, SecItemAdd);
  EB_SEC_FN(api.update, SecItemUpdate);
  EB_SEC_FN(api.remove, SecItemDelete);
#undef EB_SEC_FN
#define EB_SEC_KEY(field, name) do { \
  auto address = static_cast<const CFStringRef *>(dlsym(security, #name)); \
  if (!address || !*address) return {}; \
  api.field = (__bridge NSString *)*address; \
} while (0)
  EB_SEC_KEY(itemClass, kSecClass);
  EB_SEC_KEY(genericPassword, kSecClassGenericPassword);
  EB_SEC_KEY(service, kSecAttrService);
  EB_SEC_KEY(account, kSecAttrAccount);
  EB_SEC_KEY(accessGroup, kSecAttrAccessGroup);
  EB_SEC_KEY(protectedStore, kSecUseDataProtectionKeychain);
  EB_SEC_KEY(authContext, kSecUseAuthenticationContext);
  EB_SEC_KEY(sync, kSecAttrSynchronizable);
  EB_SEC_KEY(accessible, kSecAttrAccessible);
  EB_SEC_KEY(localUnlocked, kSecAttrAccessibleWhenUnlockedThisDeviceOnly);
  EB_SEC_KEY(returnData, kSecReturnData);
  EB_SEC_KEY(valueData, kSecValueData);
#undef EB_SEC_KEY

  // A query with no explicit group could match a shared keychain group.
  SecTaskRef task = create(nullptr);
  if (task) {
    id group = CFBridgingRelease(entitlement(task, CFSTR("com.apple.application-identifier"), nullptr));
    CFRelease(task);
    if ([group isKindOfClass:NSString.class] && ![group containsString:@"*"]) api.group = group;
  }
  return api;
}

static const Keychain &systemKeychain() {
  static const Keychain api = loadKeychain();
  return api;
}

static uint32_t status(OSStatus result) {
  switch (result) {
    case errSecSuccess: return 0;
    case errSecNotAvailable:
    case errSecNoSuchKeychain:
    case errSecNoDefaultKeychain:
    case errSecUnimplemented: return 1;
    case errSecAuthFailed:
    case errSecMissingEntitlement:
    case errSecRestrictedAPI:
    case errSecReadOnly:
    case errSecWrPerm: return 2;
    case errSecUserCanceled: return 3;
    case errSecItemNotFound: return 10;
    case errSecInteractionNotAllowed:
    case errSecInteractionRequired:
    case errSecInDarkWake: return 11;
    default: return 4;
  }
}

static bool digest(const char *value) {
  if (!value || strnlen(value, 65) != 64) return false;
  for (int i = 0; i < 64; ++i) {
    char c = value[i];
    if (!(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f')) return false;
  }
  return true;
}

static uint32_t perform(uint32_t op, const char *service, const char *account,
                        uint8_t *data, uint32_t length, uint32_t *used,
                        const Keychain &(*backend)() = systemKeychain) {
  constexpr char prefix[] = "Electrobun.v1.";
  if (used) *used = 0;
  if (op == 1 && data && length == 2048) memset(data, 0, length);
  if (pthread_main_np()) return 8;
  if (!used || op < 1 || op > 3 || !service ||
      strncmp(service, prefix, sizeof(prefix) - 1) ||
      !digest(service + sizeof(prefix) - 1) || !digest(account) ||
      (op == 1 && (!data || length != 2048)) ||
      (op == 2 && (!data || !length || length > 2048)) ||
      (op == 3 && (data || length))) return 5;

  @autoreleasepool {
    const Keychain &api = backend();
    if (!api.contextClass) return 1;
    if (!api.group.length) return 2;
    LAContext *auth = [[api.contextClass alloc] init];
    auth.interactionNotAllowed = YES;
    if (!auth.interactionNotAllowed) return 1;
    NSMutableDictionary *query = [@{
      api.itemClass: api.genericPassword,
      api.service: [NSString stringWithUTF8String:service],
      api.account: [NSString stringWithUTF8String:account],
      api.accessGroup: api.group,
      api.protectedStore: @YES,
      api.sync: @NO,
      api.authContext: auth,
      api.accessible: api.localUnlocked,
    } mutableCopy];
    CFDictionaryRef attributes = (__bridge CFDictionaryRef)query;
    if (op == 3) return status(api.remove(attributes));
    if (op == 2) {
      // Borrow the caller's bytes only for the synchronous operation. Never
      // encode the value into an NSString or create an intermediate buffer.
      NSData *value = [[NSData alloc] initWithBytesNoCopy:data length:length freeWhenDone:NO];
      if (!value) return 4;
      query[api.valueData] = value;
      OSStatus result = api.add(attributes, nullptr);
      if (result == errSecDuplicateItem) {
        [query removeObjectForKey:api.valueData];
        NSDictionary *changes = @{api.valueData: value};
        result = api.update(attributes, (__bridge CFDictionaryRef)changes);
      }
      return result == errSecItemNotFound ? 4 : status(result);
    }

    query[api.returnData] = @YES;
    CFTypeRef result = nullptr;
    uint32_t outcome = status(api.read(attributes, &result));
    if (!outcome) {
      if (result && CFGetTypeID(result) == CFDataGetTypeID()) {
        CFDataRef bytes = (CFDataRef)result;
        CFIndex size = CFDataGetLength(bytes);
        if (size > 0 && size <= length) {
          CFDataGetBytes(bytes, CFRangeMake(0, size), data);
          *used = (uint32_t)size;
        }
      }
      if (!*used) outcome = 4;
    }
    // The immutable SecItem result belongs to Security. Release it promptly;
    // the only writable copy is the caller's already-cleared destination.
    if (result) CFRelease(result);
    return outcome;
  }
}

} // namespace electrobun::secrets
