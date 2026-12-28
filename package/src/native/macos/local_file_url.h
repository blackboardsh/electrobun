#pragma once

#import <Foundation/Foundation.h>
#include <cstring>

// Validate the encoded spelling before asking Foundation for a filesystem
// path. Some SDK/OS pairs preserve malformed escapes as literal characters
// or return a path prefix. Neither is the file the sender specified.
static inline NSString *ebLocalFilePath(NSString *value) {
  if (!value.length || [value rangeOfString:@"%00"].location != NSNotFound) return nil;
  // A malformed authority may decode to an absent host. Accept only a
  // literal empty authority or localhost, never credentials or an alias.
  if (value.length < 6 || ![[value substringToIndex:6].lowercaseString isEqualToString:@"file:/"]) return nil;
  if (value.length >= 7 && [value characterAtIndex:6] == '/') {
    NSString *rest = [value substringFromIndex:7];
    NSRange slash = [rest rangeOfString:@"/"];
    if (slash.location == NSNotFound || (slash.location &&
        ![[rest substringToIndex:slash.location].lowercaseString isEqualToString:@"localhost"])) return nil;
  }
  NSURLComponents *url = [[NSURLComponents alloc] initWithString:value encodingInvalidCharacters:NO];
  if (![url.scheme.lowercaseString isEqualToString:@"file"] || url.port ||
      url.percentEncodedUser || url.percentEncodedPassword ||
      url.percentEncodedQuery || url.percentEncodedFragment ||
      (url.encodedHost.length && ![url.encodedHost.lowercaseString isEqualToString:@"localhost"])) return nil;
  NSString *encoded = url.percentEncodedPath;
  if (![encoded hasPrefix:@"/"]) return nil;
  NSString *path = encoded.stringByRemovingPercentEncoding;
  if (!path.length || !path.UTF8String ||
      strlen(path.UTF8String) != [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return nil;
  return path;
}
