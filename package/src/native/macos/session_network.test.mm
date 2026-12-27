#include <initializer_list>
#include "session_network.h"
#include <cassert>

using namespace electrobun;

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    const char *proxy = "http://127.0.0.1:3128";
    for (const char *invalid : {"", "persist:", "default", "persist:system", "private",
                                "Test", "a/b", "-test"}) {
      assert(macOSInstallSessionNetwork(invalid, proxy, 0) == 5);
    }
    for (const char *invalid : {"http://user@proxy:8080", "https://proxy:8080",
                                "http://proxy", "http://proxy:0", "http://proxy:80/"}) {
      assert(macOSInstallSessionNetwork("test", invalid, 0) == 5);
    }
    assert(macOSConfigurablePartition(@"persist:test-2"));
    assert(macOSInstallSessionNetwork("test", proxy, 1) == 1);
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
      auto other = macOSDataStoreForPartition("other");
      assert(macOSInstallSessionNetwork("other", proxy, 0) == 2);
      assert(macOSBeginNetworkPartition("pending", false));
      assert(macOSInstallSessionNetwork("pending", proxy, 0) == 2);
      assert(macOSBeginNetworkPartition("cef", true));
      assert(macOSInstallSessionNetwork("cef", proxy, 0) == 2);
      assert(macOSInstallSessionNetwork("test", proxy, 0) == 0);
      assert(macOSInstallSessionNetwork("test", proxy, 0) == 2);
      assert(!macOSBeginNetworkPartition("test", true));
      assert(macOSBeginNetworkPartition("test", false));
      auto store = macOSDataStoreForPartition("test");
      assert(store != other && !store.persistent);
      assert(!other.proxyConfigurations.count && store.proxyConfigurations.count == 1);
      auto failover = (decltype(&nw_proxy_config_get_failover_allowed))
          dlsym(RTLD_DEFAULT, "nw_proxy_config_get_failover_allowed");
      assert(failover && !failover(store.proxyConfigurations.firstObject));
      clearMacOSPartitionDataStoreRegistry();
      assert(macOSDataStoreForPartition("test") == store);
      assert(macOSDataStoreForPartition("other") != other);
    }
#endif
  }
  return 0;
}
