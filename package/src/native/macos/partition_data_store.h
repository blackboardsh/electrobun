#pragma once

#import <CommonCrypto/CommonCrypto.h>
#import <WebKit/WebKit.h>
#include "main_thread.h"

namespace electrobun {

// Preserve the existing persistent identifier mapping. Changing this hash
// would move existing applications to different on-disk WebKit profiles.
static inline NSUUID *macOSPersistentPartitionUUID(NSString *identifier) {
  unsigned char hash[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(identifier.UTF8String, (CC_LONG)identifier.length, hash);
  uuid_t uuid;
  memcpy(uuid, hash, sizeof(uuid));
  return [[NSUUID alloc] initWithUUIDBytes:uuid];
}

static inline NSMutableDictionary<NSString *, WKWebsiteDataStore *> * __strong &macOSPartitionStores() {
  static NSMutableDictionary<NSString *, WKWebsiteDataStore *> *stores = nil;
  return stores;
}

// A named session owns one strong store for its process lifetime, including
// when no view exists. A weak cache or a fresh nonPersistentDataStore per call
// loses cookies between Session.set/get and isolates views of the same session.
static inline WKWebsiteDataStore *macOSDataStoreForPartition(const char *partition) {
  NSString *key = [NSString stringWithUTF8String:partition ?: ""];
  __block WKWebsiteDataStore *result = nil;
  runMacOSMainThread(^{
    auto &stores = macOSPartitionStores();
    if (!stores) stores = [NSMutableDictionary dictionary];
    result = stores[key];
    if (result) return;
    if ([key hasPrefix:@"persist:"]) {
      if (@available(macOS 14.0, *)) {
        result = [WKWebsiteDataStore dataStoreForIdentifier:
            macOSPersistentPartitionUUID([key substringFromIndex:8])];
      } else {
        result = [WKWebsiteDataStore defaultDataStore];
      }
    } else {
      result = [WKWebsiteDataStore nonPersistentDataStore];
    }
    stores[key] = result;
  });
  return result;
}

// Release registry ownership after the native event loop has shut down. This
// does not delete persistent data or invalidate stores still held by views.
static inline void clearMacOSPartitionDataStoreRegistry() {
  runMacOSMainThread(^{ macOSPartitionStores() = nil; });
}

} // namespace electrobun
