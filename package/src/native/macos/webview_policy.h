#pragma once

#import <WebKit/WebKit.h>

// Custom scripts never enter the page world or the policy ticket world.
// As with ordinary preloads this applies only to the main frame.
static inline WKUserScript *EBIsolatedPreload(NSString *source) {
  return [[WKUserScript alloc] initWithSource:source
      injectionTime:WKUserScriptInjectionTimeAtDocumentStart
      forMainFrameOnly:YES inContentWorld:[WKContentWorld worldWithName:@"electrobun.user.preload"]];
}

using EBCurrentDocument = uint64_t (*)(uint32_t, const char *, bool);
using EBGrant = uint32_t (*)(uint32_t, uint64_t, const char *, bool, const char *);
using EBRequest = uint32_t (*)(uint32_t, uint64_t, const char *, bool, uint64_t,
                               const char *, const char *);
typedef void (^EBPolicyReply)(id, NSString *);

// WKFrameInfo is a snapshot, not a persistent document identifier. On commit,
// send a fresh challenge into a private world in the main document. Only that
// world can bootstrap or issue tickets. The page endpoint independently checks
// WebKit's frame and security origin and consumes one ticket per request.
// No authority comes from document.URL, message-provided origins or JS IDs.
@interface EBWebviewPolicy : NSObject <WKScriptMessageHandlerWithReply>
@property(nonatomic, weak) WKWebView *view;
@property(nonatomic) uint32_t viewId;
@property(nonatomic, copy) NSString *origin;
@property(nonatomic) EBCurrentDocument current;
@property(nonatomic) EBRequest request;
@property(nonatomic, copy) BOOL (^live)(void);
- (void)attach:(WKWebView *)view;
- (void)commit;
- (void)revoke;
- (void)detach;
- (uint32_t)reply:(uint64_t)identifier epoch:(uint64_t)epoch
          success:(BOOL)success result:(NSString *)json;
@end

@implementation EBWebviewPolicy {
  WKContentWorld *_isolated;
  NSString *_challenge;
  BOOL _bootstrapped;
  uint64_t _epoch, _next;
  NSMutableSet<NSString *> *_tickets;
  NSMutableDictionary<NSNumber *, EBPolicyReply> *_pending;
}

- (void)attach:(WKWebView *)view {
  _view = view;
  _isolated = [WKContentWorld worldWithName:NSUUID.UUID.UUIDString];
  _tickets = [NSMutableSet new];
  _pending = [NSMutableDictionary new];
  WKUserContentController *controller = view.configuration.userContentController;
  [controller addScriptMessageHandlerWithReply:self contentWorld:_isolated name:@"ebDocument"];
  [controller addScriptMessageHandlerWithReply:self contentWorld:WKContentWorld.pageWorld name:@"ebRequest"];

  // Only a one-use ticket crosses the document-local event channel. Neither
  // the private challenge nor the host's result is exposed through DOM events.
  NSString *isolated = @R"JS((() => {
    const handler = window.webkit.messageHandlers.ebDocument;
    let active, waiting = [];
    const issue = async id => {
      const challenge = active;
      let ticket = null;
      try {
        if (challenge) ticket = await handler.postMessage({challenge, kind: "ticket"});
      } catch {}
      if (active === challenge)
        document.dispatchEvent(new CustomEvent("eb:ticket", {detail: JSON.stringify([id, ticket])}));
    };
    document.addEventListener("eb:request", e => {
      if (typeof e.detail !== "string" || e.detail.length > 20) return;
      if (active !== undefined) issue(e.detail);
      else if (waiting.length < 64) waiting.push(e.detail);
    });
    addEventListener("pagehide", () => { active = undefined; waiting = []; });
    globalThis.ebCommit = async challenge => {
      let allowed = false;
      try { allowed = await handler.postMessage({challenge, kind: "commit"}); } catch {}
      active = allowed ? challenge : null;
      for (const id of waiting.splice(0)) issue(id);
    };
  })())JS";
  NSString *page = @R"JS((() => {
    const handler = window.webkit.messageHandlers.ebRequest;
    const pending = new Map();
    let sequence = 0;
    document.addEventListener("eb:ticket", e => {
      const [id, ticket] = JSON.parse(e.detail);
      const entry = pending.get(id);
      if (!entry) return;
      pending.delete(id);
      if (!ticket) return entry.reject(new Error("Denied"));
      handler.postMessage({ticket, method: entry.method, params: entry.params}).then(reply => {
        const value = JSON.parse(reply.json);
        if (!reply.success) throw value;
        return value;
      }).then(entry.resolve, entry.reject);
    });
    addEventListener("pagehide", () => {
      for (const entry of pending.values()) entry.reject(new Error("Document closed"));
      pending.clear();
    });
    window.electrobunPolicy = Object.freeze({
      request(method, params = null) {
        return new Promise((resolve, reject) => {
          if (pending.size >= 64) throw new Error("Busy");
          const json = JSON.stringify(params);
          if (typeof method !== "string" || !method || method.length > 64 ||
              typeof json !== "string" || json.length > 32768) throw new Error("Invalid request");
          const id = String(++sequence);
          pending.set(id, {resolve, reject, method, params: json});
          document.dispatchEvent(new CustomEvent("eb:request", {detail: id}));
        });
      }
    });
  })())JS";
  [controller addUserScript:[[WKUserScript alloc] initWithSource:isolated
      injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES inContentWorld:_isolated]];
  [controller addUserScript:[[WKUserScript alloc] initWithSource:page
      injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES inContentWorld:WKContentWorld.pageWorld]];
}

- (void)revoke {
  _challenge = nil;
  _epoch = 0;
  _bootstrapped = NO;
  [_tickets removeAllObjects];
  NSArray<EBPolicyReply> *replies = _pending.allValues;
  [_pending removeAllObjects];
  for (EBPolicyReply reply in replies) reply(nil, @"Document closed");
}

- (void)detach {
  [self revoke];
  WKUserContentController *controller = _view.configuration.userContentController;
  [controller removeScriptMessageHandlerForName:@"ebDocument" contentWorld:_isolated];
  [controller removeScriptMessageHandlerForName:@"ebRequest" contentWorld:WKContentWorld.pageWorld];
  _view = nil;
  _live = nil;
}

- (void)commit {
  [self revoke];
  if (!_view || !_live || !_live()) return;
  _challenge = NSUUID.UUID.UUIDString;
  [_view callAsyncJavaScript:@"return globalThis.ebCommit(challenge)"
                   arguments:@{@"challenge": _challenge} inFrame:nil inContentWorld:_isolated
           completionHandler:nil];
}

- (BOOL)verified:(WKScriptMessage *)message {
  WKFrameInfo *frame = message.frameInfo;
  if (!_live || !_live() || !_view || message.webView != _view ||
      frame.webView != _view || !frame.isMainFrame) return NO;
  WKSecurityOrigin *origin = frame.securityOrigin;
  if (!origin.host.length || !origin.protocol.length) return NO;
  NSString *value = [NSString stringWithFormat:@"%@://%@", origin.protocol, origin.host];
  if (origin.port && !([origin.protocol isEqual:@"https"] && origin.port == 443))
    value = [value stringByAppendingFormat:@":%ld", (long)origin.port];
  return [_origin isEqual:value];
}

- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message replyHandler:(EBPolicyReply)reply {
  if (![message.body isKindOfClass:NSDictionary.class] || ![self verified:message])
    return reply(nil, @"Denied");
  NSDictionary *body = message.body;
  if (message.world == _isolated && [message.name isEqual:@"ebDocument"]) {
    if (![_challenge isEqual:body[@"challenge"]]) return reply(nil, @"Stale document");
    if ([body[@"kind"] isEqual:@"commit"] && !_bootstrapped) {
      _bootstrapped = YES;
      _epoch = _current(_viewId, _origin.UTF8String, true);
      return reply(@(_epoch != 0), nil);
    }
    if (!_epoch || ![body[@"kind"] isEqual:@"ticket"] || _tickets.count >= 64)
      return reply(nil, @"Denied");
    NSString *ticket = NSUUID.UUID.UUIDString;
    [_tickets addObject:ticket];
    return reply(ticket, nil);
  }
  NSString *ticket = body[@"ticket"];
  if (!_epoch || message.world != WKContentWorld.pageWorld || ![message.name isEqual:@"ebRequest"] ||
      ![ticket isKindOfClass:NSString.class] || ![_tickets containsObject:ticket])
    return reply(nil, @"Denied");
  [_tickets removeObject:ticket];
  NSString *method = body[@"method"], *params = body[@"params"];
  if (![method isKindOfClass:NSString.class] || ![params isKindOfClass:NSString.class] ||
      !method.length || method.length > 64 || params.length > 32768 ||
      _pending.count >= 64 || _next == UINT64_MAX)
    return reply(nil, @"Invalid request");
  const char *name = method.UTF8String, *json = params.UTF8String;
  if (!name || !json || strlen(name) != [method lengthOfBytesUsingEncoding:NSUTF8StringEncoding] ||
      strlen(json) != [params lengthOfBytesUsingEncoding:NSUTF8StringEncoding] ||
      strlen(json) > 32768)
    return reply(nil, @"Invalid request");
  uint64_t identifier = ++_next;
  _pending[@(identifier)] = [reply copy];
  uint32_t status = _request(_viewId, _epoch, _origin.UTF8String, true, identifier, name, json);
  if (status && _pending[@(identifier)]) {
    [_pending removeObjectForKey:@(identifier)];
    reply(nil, @"Denied");
  }
}

- (uint32_t)reply:(uint64_t)identifier epoch:(uint64_t)epoch
          success:(BOOL)success result:(NSString *)json {
  if (!_live || !_live() || !epoch || epoch != _epoch) return 9;
  EBPolicyReply reply = _pending[@(identifier)];
  if (!reply) return 6;
  [_pending removeObjectForKey:@(identifier)];
  reply(@{@"success": @(success), @"json": json}, nil);
  return 0;
}
@end
