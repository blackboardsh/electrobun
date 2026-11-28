#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include "cookie_properties.h"
#include "partition_data_store.h"

#include <arpa/inet.h>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <mutex>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

static int failures = 0;
#define CHECK(condition, message) do { \
  if (!(condition)) { std::fprintf(stderr, "FAIL: %s\n", message); ++failures; } \
} while (false)

static bool waitUntil(bool (^ready)(void)) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
  while (!ready() && deadline.timeIntervalSinceNow > 0)
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                           beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  return ready();
}

// Two distinct sites (localhost and 127.0.0.1) on one loopback-only server.
// Top-level navigations avoid third-party-storage policy masking SameSite.
class CookieServer {
  int listener = -1;
  std::thread worker;
  std::atomic<bool> running{true};
  std::mutex mutex;
  std::map<std::string, std::string> requests;
public:
  unsigned port = 0;
  CookieServer() {
    listener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (listener < 0 || bind(listener, reinterpret_cast<sockaddr *>(&address), sizeof(address)) || listen(listener, 8))
      std::abort();
    socklen_t length = sizeof(address);
    if (getsockname(listener, reinterpret_cast<sockaddr *>(&address), &length)) std::abort();
    port = ntohs(address.sin_port);
    worker = std::thread([this] {
      while (running) {
        const int client = accept(listener, nullptr, nullptr);
        if (client < 0) break;
        int enabled = 1;
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
        timeval timeout{3, 0};
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        std::string request;
        char buffer[4096];
        while (request.find("\r\n\r\n") == std::string::npos && request.size() < 65536) {
          const auto size = recv(client, buffer, sizeof(buffer), 0);
          if (size <= 0) break;
          request.append(buffer, size);
        }
        const auto firstSpace = request.find(' ');
        const auto secondSpace = request.find(' ', firstSpace + 1);
        if (firstSpace != std::string::npos && secondSpace != std::string::npos) {
          const auto path = request.substr(firstSpace + 1, secondSpace - firstSpace - 1);
          {
            std::lock_guard lock(mutex);
            requests[path] = request;
          }
          const std::string body = "<!doctype html><title>Cookie integration</title><body>Cookie integration</body>";
          const std::string response = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nContent-Length: " + std::to_string(body.size()) + "\r\n\r\n" + body;
          size_t offset = 0;
          while (offset < response.size()) {
            const auto written = send(client, response.data() + offset, response.size() - offset, 0);
            if (written <= 0) break;
            offset += written;
          }
        }
        close(client);
      }
    });
  }
  ~CookieServer() {
    running = false;
    shutdown(listener, SHUT_RDWR);
    close(listener);
    worker.join();
  }
  NSURL *url(NSString *host, NSString *path) {
    return [NSURL URLWithString:[NSString stringWithFormat:@"http://%@:%u%@", host, port, path]];
  }
  std::string request(const char *path) {
    std::lock_guard lock(mutex);
    return requests[path];
  }
};

@interface CookieProbe : NSObject <WKNavigationDelegate>
@property(nonatomic) NSUInteger finished;
@property(nonatomic, strong) NSError *error;
@end
@implementation CookieProbe
- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
  ++self.finished;
}
- (void)webView:(WKWebView *)view didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
  self.error = error;
}
- (void)webView:(WKWebView *)view didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
  self.error = error;
}
@end

static bool navigate(WKWebView *view, CookieProbe *probe, NSURL *url) {
  const NSUInteger count = probe.finished;
  probe.error = nil;
  [view loadRequest:[NSURLRequest requestWithURL:url]];
  const bool complete = waitUntil(^{ return probe.finished > count || probe.error != nil; });
  if (probe.error) NSLog(@"Navigation failed: %@", probe.error);
  return complete && !probe.error;
}

static id evaluate(WKWebView *view, NSString *script) {
  __block bool done = false;
  __block id value = nil;
  [view evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
    if (error) NSLog(@"JavaScript failed: %@", error);
    CHECK(!error, "JavaScript evaluation succeeds");
    value = result;
    done = true;
  }];
  CHECK(waitUntil(^{ return done; }), "JavaScript evaluation completes");
  return value;
}

static NSDictionary *cookieInput(NSString *name, NSString *sameSite, BOOL httpOnly = NO) {
  return @{ @"name": name, @"value": @"secret", @"domain": @"127.0.0.1", @"path": @"/",
            @"sameSite": sameSite, @"httpOnly": @(httpOnly) };
}

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    CookieServer server;
    CookieProbe *probe = [[CookieProbe alloc] init];
    const char *partition = "cookie-security-regression";
    const char *siblingPartition = "cookie-security-regression-sibling";
    WKWebsiteDataStore *sessionStore = electrobun::macOSDataStoreForPartition(partition);
    CHECK(sessionStore == electrobun::macOSDataStoreForPartition(partition), "same named ephemeral session retains its store without a view");
    CHECK(sessionStore != electrobun::macOSDataStoreForPartition(siblingPartition), "different ephemeral session names are isolated");
    CHECK(!sessionStore.persistent, "ephemeral session remains nonpersistent");
    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = sessionStore;
    // Deliberately set/get cookies before constructing the first WKWebView.

    for (id invalid in @[@[], @{}, @{ @"name": @"x", @"value": @"v" },
                         @{ @"name": @"x", @"value": @"v", @"url": @"not a URL" },
                         @{ @"name": @"x", @"value": @"v", @"domain": @"example.com", @"httpOnly": @"true" },
                         cookieInput(@"invalid", @"strcit")]) {
      CHECK(electrobunCookieFromDictionary(invalid) == nil, "invalid cookie input is rejected without an exception");
    }
    NSHTTPCookie *derived = electrobunCookieFromDictionary(@{ @"name": @"empty", @"value": @"", @"url": @"https://example.com/path", @"secure": @YES, @"expirationDate": @(NSDate.date.timeIntervalSince1970 + 3600) });
    CHECK(derived && [derived.domain isEqualToString:@"example.com"] && derived.secure && derived.expiresDate, "URL-derived domain, empty value, secure and expiration survive");
    NSHTTPCookie *quoted = electrobunCookieFromDictionary(@{ @"name": @"quoted", @"value": @"\"quoted=abc\"\\value", @"domain": @"example.com", @"httpOnly": @YES });
    CHECK([quoted.value isEqualToString:@"\"quoted=abc\"\\value"] && quoted.HTTPOnly, "cookie values are not reparsed as response headers");

    for (NSDictionary *input in @[cookieInput(@"hidden", @"lax", YES), cookieInput(@"visible", @"lax"),
                                   cookieInput(@"strict", @"STRICT"), cookieInput(@"unrestricted", @"no_restriction"),
                                   @{ @"name": @"sdk-private", @"value": @"\"quoted=value\"", @"domain": @"example.com",
                                      @"path": @"/", @"secure": @YES, @"httpOnly": @YES, @"sameSite": @"strict" }]) {
      NSHTTPCookie *cookie = electrobunCookieFromDictionary(input);
      CHECK(cookie != nil, "valid cookie can be constructed");
      if (!cookie) continue;
      __block bool done = false;
      [electrobun::macOSDataStoreForPartition(partition).httpCookieStore
          setCookie:cookie completionHandler:^{ done = true; }];
      CHECK(waitUntil(^{ return done; }), "cookie store accepts cookie");
    }
    __block NSArray<NSHTTPCookie *> *stored = nil;
    [electrobun::macOSDataStoreForPartition(partition).httpCookieStore
        getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) { stored = cookies; }];
    CHECK(waitUntil(^{ return stored != nil; }), "cookie store read completes");
    CHECK(stored.count == 5, "all five cookies round-trip through repeated session lookup before any view");
    for (NSHTTPCookie *cookie in stored) {
      if ([cookie.name isEqualToString:@"sdk-private"]) CHECK(cookie.HTTPOnly && cookie.secure &&
          [cookie.value isEqualToString:@"\"quoted=value\""] && [cookie.sameSitePolicy isEqualToString:@"strict"],
          "secure quoted SDK cookie keeps its attributes before the first view");
      if ([cookie.name isEqualToString:@"hidden"]) CHECK(cookie.HTTPOnly, "HttpOnly survives WK store round-trip");
      if ([cookie.name isEqualToString:@"visible"]) CHECK(!cookie.HTTPOnly, "ordinary cookie remains script-accessible");
      if ([cookie.name isEqualToString:@"strict"]) CHECK([electrobunCookieSameSite(cookie) isEqualToString:@"strict"], "Strict survives WK store round-trip");
      if ([cookie.name isEqualToString:@"visible"]) CHECK([electrobunCookieSameSite(cookie) isEqualToString:@"lax"], "Lax survives WK store round-trip");
      if ([cookie.name isEqualToString:@"unrestricted"]) CHECK([electrobunCookieSameSite(cookie) isEqualToString:@"no_restriction"], "unrestricted maps back to the SDK spelling");
    }
    __block bool siblingSet = false;
    [electrobun::macOSDataStoreForPartition(siblingPartition).httpCookieStore
        setCookie:electrobunCookieFromDictionary(cookieInput(@"sibling", @"lax"))
        completionHandler:^{ siblingSet = true; }];
    CHECK(waitUntil(^{ return siblingSet; }), "sibling cookie store accepts independent cookie");
    WKWebView *view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 640, 480) configuration:configuration];
    view.navigationDelegate = probe;
    CHECK(navigate(view, probe, server.url(@"127.0.0.1", @"/same-site")), "initial cookie-site navigation succeeds");
    NSString *visible = evaluate(view, @"document.cookie");
    CHECK([visible containsString:@"visible=secret"], "ordinary cookie is visible to page scripts");
    CHECK(![visible containsString:@"hidden="], "HttpOnly cookie is hidden from page scripts");
    const auto sameSite = server.request("/same-site");
    CHECK(sameSite.find("hidden=secret") != std::string::npos, "HttpOnly cookie still travels in HTTP requests");
    CHECK(sameSite.find("strict=secret") != std::string::npos, "Strict cookie travels in same-site requests");

    CHECK(navigate(view, probe, server.url(@"localhost", @"/source-get")), "cross-site GET source loads");
    NSUInteger before = probe.finished;
    [view evaluateJavaScript:[NSString stringWithFormat:@"location.href='%@'", server.url(@"127.0.0.1", @"/cross-get").absoluteString] completionHandler:nil];
    CHECK(waitUntil(^{ return probe.finished > before; }), "cross-site GET finishes");
    const auto crossGet = server.request("/cross-get");
    CHECK(crossGet.find("visible=secret") != std::string::npos, "Lax cookie travels on cross-site top-level GET");
    CHECK(crossGet.find("strict=secret") == std::string::npos, "Strict cookie is withheld on cross-site GET");

    CHECK(navigate(view, probe, server.url(@"localhost", @"/source-post")), "cross-site POST source loads");
    before = probe.finished;
    [view evaluateJavaScript:[NSString stringWithFormat:@"var f=document.createElement('form');f.method='POST';f.action='%@';document.body.appendChild(f);f.submit()", server.url(@"127.0.0.1", @"/cross-post").absoluteString] completionHandler:nil];
    CHECK(waitUntil(^{ return probe.finished > before; }), "cross-site POST finishes");
    const auto crossPost = server.request("/cross-post");
    CHECK(crossPost.find("visible=secret") == std::string::npos, "Lax cookie is withheld on cross-site POST");
    CHECK(crossPost.find("strict=secret") == std::string::npos, "Strict cookie is withheld on cross-site POST");
    CHECK(crossPost.find("unrestricted=secret") != std::string::npos, "unrestricted cookie travels on cross-site POST");
    __block bool cleared = false;
    [electrobun::macOSDataStoreForPartition(partition)
        removeDataOfTypes:[NSSet setWithObject:WKWebsiteDataTypeCookies]
        modifiedSince:[NSDate dateWithTimeIntervalSince1970:0]
        completionHandler:^{ cleared = true; }];
    CHECK(waitUntil(^{ return cleared; }), "storage clear targets the retained session store");
    __block NSArray<NSHTTPCookie *> *afterClear = nil;
    [electrobun::macOSDataStoreForPartition(partition).httpCookieStore
        getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) { afterClear = cookies; }];
    CHECK(waitUntil(^{ return afterClear != nil; }) && afterClear.count == 0, "repeated lookup sees cleared cookies");
    __block NSArray<NSHTTPCookie *> *siblingCookies = nil;
    [electrobun::macOSDataStoreForPartition(siblingPartition).httpCookieStore
        getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) { siblingCookies = cookies; }];
    CHECK(waitUntil(^{ return siblingCookies != nil; }) && siblingCookies.count == 1 &&
        [siblingCookies.firstObject.name isEqualToString:@"sibling"], "clearing one session preserves its sibling");
    [view stopLoading];
    view.navigationDelegate = nil;
    electrobun::clearMacOSPartitionDataStoreRegistry();
    CHECK(sessionStore != electrobun::macOSDataStoreForPartition(partition), "shutdown releases the registry's ownership");
    electrobun::clearMacOSPartitionDataStoreRegistry();
    if (!failures) std::puts("PASS: cookie attributes, WK store, HttpOnly page isolation and cross-site SameSite requests");
    return failures ? EXIT_FAILURE : EXIT_SUCCESS;
  }
}
