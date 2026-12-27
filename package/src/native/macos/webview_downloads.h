#pragma once

#import <WebKit/WebKit.h>
#include <atomic>
#include <sys/stat.h>
#include <unistd.h>

using EBDownloadObserver = uint32_t (*)(uint32_t, uint32_t, uint32_t, uint32_t,
    int64_t, int64_t, const char *, const char *, const char *, const char *);
typedef void (^EBDestination)(NSURL *);

enum : uint32_t { EBRequested, EBStarted, EBProgress, EBCompleted, EBCancelled, EBFailed };

@class EBTransfer;
@interface EBDownloads : NSObject <WKDownloadDelegate>
@property(nonatomic) uint32_t viewId;
@property(nonatomic) EBDownloadObserver observer;
@property(nonatomic, copy) BOOL (^live)(void);
- (uint32_t)control:(uint32_t)identifier action:(uint32_t)action path:(NSString *)path;
- (void)progress:(EBTransfer *)item;
- (void)expire:(uint32_t)identifier;
- (void)close;
@end

@interface EBTransfer : NSObject {
  std::atomic<bool> _queued;
}
@property(nonatomic, weak) EBDownloads *owner;
@property(nonatomic, strong) WKDownload *download;
@property(nonatomic, strong) NSProgress *progress;
@property(nonatomic, copy) EBDestination decide;
@property(nonatomic) uint32_t identifier;
@property(nonatomic) int64_t received, total;
@property(nonatomic, copy) NSString *url, *filename, *target, *staging;
@property(nonatomic) BOOL requesting;
@property(nonatomic, strong) dispatch_source_t expiry;
- (void)cancelExpiry;
@end

@implementation EBTransfer
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
  // KVO may arrive on a worker. Coalesce without calling the host off-main.
  if (_queued.exchange(true)) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    self->_queued.store(false);
    [self.owner progress:self];
  });
}
- (void)cancelExpiry {
  if (_expiry) dispatch_source_cancel(_expiry);
  _expiry = nil;
}
@end

static void cleanupDownloadStage(NSString *stage) {
  if (!stage) return;
  unlink(stage.fileSystemRepresentation);
  rmdir(stage.stringByDeletingLastPathComponent.fileSystemRepresentation);
}

@implementation EBDownloads {
  NSMutableDictionary<NSNumber *, EBTransfer *> *_active;
  uint32_t _last;
  BOOL _closed;
}

- (uint32_t)emit:(EBTransfer *)item phase:(uint32_t)phase error:(const char *)error {
  // WKDownload can cancel, but does not offer immediate pause/resume.
  if (!_observer) return 9;
  return _observer(_viewId, item.identifier, phase, 0, item.received, item.total,
                   item.url.UTF8String, item.filename.UTF8String, item.target.UTF8String, error);
}

- (void)finish:(EBTransfer *)item phase:(uint32_t)phase error:(const char *)error {
  if (!item || item.owner != self) return;
  [_active removeObjectForKey:@(item.identifier)];
  item.owner = nil;
  [item cancelExpiry];
  item.download.delegate = nil;
  [item.progress removeObserver:item forKeyPath:@"completedUnitCount"];
  EBDestination decide = item.decide;
  item.decide = nil;
  if (decide) decide(nil);
  else if (phase == EBCancelled) {
    // The engine can still be opening the file when the host cancels.
    NSString *stage = item.staging;
    [item.download cancel:^(NSData *){ cleanupDownloadStage(stage); }];
  }
  cleanupDownloadStage(item.staging);
  [self emit:item phase:phase error:error];
}

- (void)progress:(EBTransfer *)item {
  if (item.owner != self || !item.progress) return;
  if (!_live()) return [self finish:item phase:EBCancelled error:nullptr];
  item.received = MAX(item.received, item.progress.completedUnitCount);
  if (item.total < 0 && item.progress.totalUnitCount > 0) item.total = item.progress.totalUnitCount;
  if ([self emit:item phase:EBProgress error:nullptr])
    [self finish:item phase:EBCancelled error:nullptr];
}

- (void)expire:(uint32_t)identifier {
  EBTransfer *item = _active[@(identifier)];
  if (item.decide) [self finish:item phase:EBCancelled error:"timeout"];
}

- (void)start:(EBTransfer *)item {
  [item cancelExpiry];
  if (!_live()) return [self finish:item phase:EBCancelled error:nullptr];
  // WebKit requires a nonexistent file. Stage beside the approved target
  // so the final no-replace rename is atomic even on external volumes.
  NSString *directory = [item.target.stringByDeletingLastPathComponent
      stringByAppendingPathComponent:[@".electrobun-" stringByAppendingString:NSUUID.UUID.UUIDString]];
  if (mkdir(directory.fileSystemRepresentation, 0700))
    return [self finish:item phase:EBFailed error:"destination unavailable"];
  item.staging = [directory stringByAppendingPathComponent:@"download"];
  EBDestination decide = item.decide;
  item.decide = nil;
  item.progress = item.download.progress;
  [item.progress addObserver:item forKeyPath:@"completedUnitCount" options:0 context:nullptr];
  decide([NSURL fileURLWithPath:item.staging isDirectory:NO]);
  if (item.owner == self && [self emit:item phase:EBStarted error:nullptr])
    [self finish:item phase:EBCancelled error:nullptr];
}

- (uint32_t)control:(uint32_t)identifier action:(uint32_t)action path:(NSString *)path {
  if (_closed || !_live()) return 9;
  EBTransfer *item = _active[@(identifier)];
  if (!item) return 6;
  if (action == 2) {
    [self finish:item phase:EBCancelled error:nullptr];
    return 0;
  }
  if (action != 1) return 1;
  if (!item.decide || item.target) return 2;
  if (!path.isAbsolutePath || ![path hasPrefix:@"/"] || [path hasSuffix:@"/"] ||
      [path.lastPathComponent isEqual:@"."] || [path.lastPathComponent isEqual:@".."]) return 5;
  struct stat info{};
  if (!lstat(path.fileSystemRepresentation, &info) || errno != ENOENT) return 2;
  item.target = path;
  // A wake may approve reentrantly. Never release the engine's deferral
  // until the authoritative request callback has returned success.
  if (!item.requesting) [self start:item];
  return 0;
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response
    suggestedFilename:(NSString *)filename completionHandler:(EBDestination)decide {
  if (_closed || !_observer || !_live() || _last == UINT32_MAX || _active.count >= 64)
    return decide(nil);
  EBTransfer *item = [EBTransfer new];
  item.owner = self;
  item.identifier = ++_last;
  item.download = download;
  item.url = response.URL.absoluteString ?: download.originalRequest.URL.absoluteString;
  item.filename = filename;
  item.total = MAX(-1LL, response.expectedContentLength);
  item.decide = decide;
  if (!_active) _active = [NSMutableDictionary new];
  _active[@(item.identifier)] = item;
  download.delegate = self;
  item.requesting = YES;
  uint32_t result = [self emit:item phase:EBRequested error:nullptr];
  item.requesting = NO;
  if (item.owner != self) return;
  if (result) return [self finish:item phase:EBCancelled error:nullptr];
  if (item.target) return [self start:item];
  __weak EBDownloads *weakSelf = self;
  uint32_t identifier = item.identifier;
  item.expiry = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  if (!item.expiry) return [self finish:item phase:EBCancelled error:nullptr];
  dispatch_source_set_timer(item.expiry, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC),
                            DISPATCH_TIME_FOREVER, 0);
  dispatch_source_set_event_handler(item.expiry, ^{ [weakSelf expire:identifier]; });
  dispatch_activate(item.expiry);
}

- (EBTransfer *)find:(WKDownload *)download {
  for (NSNumber *key in _active) {
    EBTransfer *item = _active[key];
    if (item.download == download) return item;
  }
  return nil;
}

- (void)downloadDidFinish:(WKDownload *)download {
  EBTransfer *item = [self find:download];
  if (!item) return;
  if (!_live()) return [self finish:item phase:EBCancelled error:nullptr];
  struct stat info{};
  if (!item.staging || lstat(item.staging.fileSystemRepresentation, &info) ||
      !S_ISREG(info.st_mode) || renamex_np(item.staging.fileSystemRepresentation,
          item.target.fileSystemRepresentation, RENAME_EXCL))
    return [self finish:item phase:EBFailed error:"cannot install destination"];
  item.received = info.st_size;
  [self finish:item phase:EBCompleted error:nullptr];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)data {
  BOOL cancelled = [error.domain isEqual:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
  [self finish:[self find:download] phase:cancelled ? EBCancelled : EBFailed
          error:cancelled ? nullptr : "download failed"];
}

- (void)close {
  if (_closed) return;
  _closed = YES;
  for (EBTransfer *item in _active.allValues)
    [self finish:item phase:EBCancelled error:nullptr];
  _observer = nullptr;
  _live = nil;
}
@end
