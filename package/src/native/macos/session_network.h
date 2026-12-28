#pragma once

#include "partition_data_store.h"
#include <dlfcn.h>
#import <Network/Network.h>

struct ElectrobunNetworkRule;
using ElectrobunNetworkHit = void (*)(uint32_t, uint32_t);

namespace electrobun {

static inline bool macOSConfigurablePartition(NSString *key) {
  NSString *name = [key hasPrefix:@"persist:"] ? [key substringFromIndex:8] : key;
  if (!name.length || name.length > 48 || [name isEqual:@"default"] ||
      [name isEqual:@"system"] || [name isEqual:@"private"]) return false;
  for (NSUInteger i = 0; i < name.length; ++i) {
    unichar c = [name characterAtIndex:i];
    if (c >= 'a' && c <= 'z') continue;
    if (i && ((c >= '0' && c <= '9') || c == '-' || c == '_')) continue;
    return false;
  }
  return true;
}

// Match Core's bounded prior-use history. Retain one overflow entry to
// disable further installations without restricting normal view creation.
static constexpr NSUInteger maxPriorNetworkPartitions = 256;

// View creation can precede deferred WK store creation. Record use at the
// synchronous entry point, including CEF views without a cached context.
static inline NSMutableSet<NSString *> *macOSUsedNetworkPartitions() {
  static NSMutableSet *used = [NSMutableSet set];
  return used;
}

static inline bool macOSBeginNetworkPartition(const char *partition, bool cef) {
  if (!partition || !*partition) return true;
  NSString *key = [NSString stringWithUTF8String:partition];
  if (!macOSConfigurablePartition(key)) return true;
  if (macOSConfiguredStores()[key]) return !cef;
  auto used = macOSUsedNetworkPartitions();
  if (used.count <= maxPriorNetworkPartitions) [used addObject:key];
  return true;
}

// WebKit has a per-store proxy API but no complete request observation or
// header rewriting API. Reject mixed requests before creating a data store.
static inline uint32_t macOSInstallSessionNetwork(const char *partition, const char *proxy,
                                                 uint32_t count) {
  if (count) return 1;
  if (!partition || !proxy || !*proxy) return 5;
  NSString *key = [NSString stringWithUTF8String:partition];
  if (!macOSConfigurablePartition(key)) return 5;
  NSString *value = [NSString stringWithUTF8String:proxy];
  NSURLComponents *url = value ? [NSURLComponents componentsWithString:value] : nil;
  NSString *host = url.host;
  NSNumber *port = url.port;
  if (!host.length || !port || port.integerValue < 1 || port.integerValue > 65535 ||
      ![value isEqual:[NSString stringWithFormat:@"http://%@:%@", host, port]]) return 5;
  for (NSUInteger i = 0; i < host.length; ++i) {
    unichar c = [host characterAtIndex:i];
    if (!(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '.' && c != '-') return 5;
  }

#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
  if (@available(macOS 14.0, *)) {
    static void *network = dlopen("/System/Library/Frameworks/Network.framework/Network",
                                  RTLD_LAZY | RTLD_LOCAL);
    if (!network) return 1;
    auto endpoint = (decltype(&nw_endpoint_create_host))dlsym(network, "nw_endpoint_create_host");
    auto connect = (decltype(&nw_proxy_config_create_http_connect))
        dlsym(network, "nw_proxy_config_create_http_connect");
    auto failover = (decltype(&nw_proxy_config_set_failover_allowed))
        dlsym(network, "nw_proxy_config_set_failover_allowed");
    if (!endpoint || !connect || !failover) return 1;
    nw_endpoint_t target = endpoint(host.UTF8String, port.stringValue.UTF8String);
    if (!target) return 4;
    nw_proxy_config_t config = connect(target, nullptr);
    if (!config) return 4;
    failover(config, false);
    __block uint32_t status = 2;
    runMacOSMainThread(^{
      auto used = macOSUsedNetworkPartitions();
      if (used.count > maxPriorNetworkPartitions || [used containsObject:key] || macOSPartitionStores()[key] ||
          macOSConfiguredStores()[key] || macOSConfiguredStores().count >= 32) return;
      WKWebsiteDataStore *store = macOSNewPartitionStore(key);
      store.proxyConfigurations = @[config];
      if (store.proxyConfigurations.count != 1) { status = 4; return; }
      macOSConfiguredStores()[key] = store;
      status = 0;
    });
    return status;
  }
#endif
  return 1;
}

} // namespace electrobun
