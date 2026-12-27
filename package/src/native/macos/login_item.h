#pragma once

#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>
#include <dlfcn.h>
#include <mutex>

namespace electrobun {

// Load only for applications that use login items. Keep the framework loaded
// for the lifetime of its Objective-C classes.
static SMAppService *mainLoginService() {
  NSBundle *bundle = NSBundle.mainBundle;
  if (!bundle.bundleIdentifier.length ||
      ![bundle.bundleURL.pathExtension.lowercaseString isEqualToString:@"app"]) return nil;

  static void *const framework = dlopen(
      "/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement",
      RTLD_LAZY | RTLD_LOCAL);
  if (!framework) return nil;
  Class cls = NSClassFromString(@"SMAppService");
  return [cls respondsToSelector:@selector(mainAppService)] ? [cls mainAppService] : nil;
}

enum class LoginOperation { Query, Enable, Disable };

// Read back the actual state even after an error. The user can change it
// independently in System Settings while a request is in flight.
static uint32_t loginItem(SMAppService *service, LoginOperation operation, uint32_t *state) {
  if (!state) return 5;
  *state = 3;
  if (!service) return 1;
  static std::mutex mutex;
  std::lock_guard<std::mutex> lock(mutex);
  const auto read = [&]() {
    switch (service.status) {
      case SMAppServiceStatusNotRegistered: *state = 0; break;
      case SMAppServiceStatusEnabled: *state = 1; break;
      case SMAppServiceStatusRequiresApproval: *state = 2; break;
      case SMAppServiceStatusNotFound: *state = 3; break;
      default: return false;
    }
    return true;
  };
  if (!read()) return 4;
  if (operation == LoginOperation::Query) return 0;
  const bool enable = operation == LoginOperation::Enable;
  if (*state == 3) return 1;
  if (*state == enable) return 0;
  // Already registered. Only the user can grant approval.
  if (enable && *state == 2) return 2;

  NSError *error = nil;
  BOOL success = enable ? [service registerAndReturnError:&error]
                        : [service unregisterAndReturnError:&error];
  if (!read()) return 4;
  if (*state == enable) return 0;
  if (*state == 3) return 1;
  if (enable && *state == 2) return 2;
  if (!success) {
    switch (error.code) {
      case kSMErrorAuthorizationFailure:
      case kSMErrorLaunchDeniedByUser: return 2;
      case kSMErrorServiceUnavailable: return 1;
    }
  }
  return 4;
}

} // namespace electrobun
