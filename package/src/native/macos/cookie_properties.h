#pragma once

#import <Foundation/Foundation.h>
#include <cmath>

// NSHTTPCookie does not publish an HttpOnly key constant. Its properties
// dictionary uses this exact spelling (the HTTPOnly accessor uses different
// capitalization). Keep cookie data in properties instead of interpolating a
// Set-Cookie header, which would reinterpret semicolons and newlines in values.
static inline NSHTTPCookie *electrobunCookieFromDictionary(id input) {
  if (![input isKindOfClass:[NSDictionary class]]) return nil;
  NSDictionary *cookie = input;
  for (NSString *key in @[@"name", @"value", @"domain", @"url", @"path", @"sameSite"]) {
    if (cookie[key] && ![cookie[key] isKindOfClass:[NSString class]]) return nil;
  }
  for (NSString *key in @[@"secure", @"httpOnly", @"expirationDate"]) {
    if (cookie[key] && ![cookie[key] isKindOfClass:[NSNumber class]]) return nil;
  }
  if (![cookie[@"name"] length] || !cookie[@"value"]) return nil;

  NSString *domain = cookie[@"domain"];
  if (!domain && cookie[@"url"]) domain = [NSURL URLWithString:cookie[@"url"]].host;
  if (!domain.length) return nil;
  NSString *path = cookie[@"path"] ?: @"/";
  if (![path hasPrefix:@"/"]) return nil;

  NSMutableDictionary *properties = [@{
    NSHTTPCookieName: cookie[@"name"],
    NSHTTPCookieValue: cookie[@"value"],
    NSHTTPCookieDomain: domain,
    NSHTTPCookiePath: path,
  } mutableCopy];
  if ([cookie[@"secure"] boolValue]) properties[NSHTTPCookieSecure] = @"TRUE";
  if ([cookie[@"httpOnly"] boolValue]) properties[@"HttpOnly"] = @"TRUE";
  if (cookie[@"expirationDate"]) {
    const double expiration = [cookie[@"expirationDate"] doubleValue];
    if (!std::isfinite(expiration)) return nil;
    properties[NSHTTPCookieExpires] = [NSDate dateWithTimeIntervalSince1970:expiration];
  }

  NSString *sameSite = [cookie[@"sameSite"] lowercaseString];
  if ([sameSite isEqualToString:@"lax"]) {
    properties[NSHTTPCookieSameSitePolicy] = NSHTTPCookieSameSiteLax;
  } else if ([sameSite isEqualToString:@"strict"]) {
    properties[NSHTTPCookieSameSitePolicy] = NSHTTPCookieSameSiteStrict;
  } else if (sameSite && ![sameSite isEqualToString:@"no_restriction"] &&
             ![sameSite isEqualToString:@"none"]) {
    // Do not silently downgrade a misspelled restriction to unrestricted.
    return nil;
  }
  // Foundation represents unrestricted cookies by the absence of SameSite.
  return [NSHTTPCookie cookieWithProperties:properties];
}

static inline NSString *electrobunCookieSameSite(NSHTTPCookie *cookie) {
  return cookie.sameSitePolicy ?: @"no_restriction";
}
