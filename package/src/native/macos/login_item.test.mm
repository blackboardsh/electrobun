#include "login_item.h"
#include <cassert>
#include <cstdio>

@interface FakeLoginService : NSObject
@property(nonatomic) SMAppServiceStatus status;
@property(nonatomic) SMAppServiceStatus nextStatus;
@property(nonatomic) NSUInteger registrations;
@property(nonatomic) NSUInteger removals;
@property(nonatomic) NSInteger failure;
@end

@implementation FakeLoginService
- (BOOL)apply:(NSError **)error {
  self.status = self.nextStatus;
  if (!self.failure) return YES;
  *error = [NSError errorWithDomain:@"SMAppServiceErrorDomain" code:self.failure userInfo:nil];
  return NO;
}
- (BOOL)registerAndReturnError:(NSError **)error {
  self.registrations++;
  return [self apply:error];
}
- (BOOL)unregisterAndReturnError:(NSError **)error {
  self.removals++;
  return [self apply:error];
}
@end

int main() {
  @autoreleasepool {
    using namespace electrobun;
    using enum LoginOperation;
    // The fixture is a standalone command. Never mutate system login items.
    assert(mainLoginService() == nil);
    uint32_t state = 42;
    assert(loginItem(nil, Query, &state) == 1 && state == 3);
    FakeLoginService *fake = [FakeLoginService new];
    SMAppService *service = (SMAppService *)fake;
    assert(loginItem(service, Enable, nullptr) == 5);
    assert(loginItem(service, Query, &state) == 0 && state == 0);
    assert(loginItem(service, Disable, &state) == 0 && state == 0);

    fake.nextStatus = SMAppServiceStatusEnabled;
    assert(loginItem(service, Enable, &state) == 0 && state == 1);
    assert(loginItem(service, Enable, &state) == 0 && state == 1);
    assert(fake.registrations == 1 && fake.removals == 0);

    fake.status = SMAppServiceStatusRequiresApproval;
    assert(loginItem(service, Query, &state) == 0 && state == 2);
    assert(loginItem(service, Enable, &state) == 2 && state == 2);
    assert(fake.registrations == 1);
    fake.nextStatus = SMAppServiceStatusNotRegistered;
    assert(loginItem(service, Disable, &state) == 0 && state == 0);
    assert(fake.removals == 1);

    fake.failure = kSMErrorLaunchDeniedByUser;
    assert(loginItem(service, Enable, &state) == 2 && state == 0);
    fake.failure = kSMErrorServiceUnavailable;
    assert(loginItem(service, Enable, &state) == 1 && state == 0);
    fake.failure = kSMErrorInternalFailure;
    assert(loginItem(service, Enable, &state) == 4 && state == 0);
    fake.failure = 0;
    assert(loginItem(service, Enable, &state) == 4 && state == 0);
    fake.nextStatus = SMAppServiceStatusRequiresApproval;
    assert(loginItem(service, Enable, &state) == 2 && state == 2);

    fake.status = SMAppServiceStatusNotFound;
    assert(loginItem(service, Query, &state) == 0 && state == 3);
    assert(loginItem(service, Disable, &state) == 1 && state == 3);
    assert(fake.removals == 1);
    fake.status = static_cast<SMAppServiceStatus>(99);
    assert(loginItem(service, Query, &state) == 4);
  }
  puts("macOS login item tests passed");
}
