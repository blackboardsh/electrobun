// Resolve only application names discovered in the standard application
// directories. A guest cannot supply a command line or executable path.
static NSDictionary<NSString *, NSURL *> *installedApplications() {
    static NSDictionary<NSString *, NSURL *> *apps;
    if (!apps) {
        NSMutableDictionary *found = [NSMutableDictionary dictionary];
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *root in @[@"/Applications", @"/System/Applications", [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]]) {
            for (NSString *file in [fm contentsOfDirectoryAtPath:root error:nil]) {
                if (![file.pathExtension isEqualToString:@"app"] || [file containsString:@"\n"]) continue;
                NSString *name = file.stringByDeletingPathExtension;
                if (!found[name]) found[name] = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:file]];
            }
        }
        apps = [found copy];
    }
    return apps;
}

extern "C" int32_t hopApplicationNames(uint8_t *out, uint32_t size) {
    @autoreleasepool {
        NSArray *names = [installedApplications().allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        NSData *data = [[names componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        if (data.length > size) return 0;
        memcpy(out, data.bytes, data.length);
        return (int32_t)data.length;
    }
}

extern "C" void hopLaunchApplication(const uint8_t *bytes, size_t count) {
    @autoreleasepool {
        NSString *name = [[NSString alloc] initWithBytes:bytes length:count encoding:NSUTF8StringEncoding];
        NSURL *app = installedApplications()[name];
        if (app) [NSWorkspace.sharedWorkspace openApplicationAtURL:app
            configuration:NSWorkspaceOpenConfiguration.configuration completionHandler:nil];
    }
}

extern "C" void hopSampleColor(void (*callback)(int32_t)) {
    static NSColorSampler *sampler;
    if (!sampler) sampler = [NSColorSampler new];
    [sampler showSamplerWithSelectionHandler:^(NSColor *selection) {
        NSColor *color = [selection colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        if (!color) { callback(-1); return; }
        callback((int32_t(lround(color.redComponent * 255)) << 16) |
                 (int32_t(lround(color.greenComponent * 255)) << 8) |
                  int32_t(lround(color.blueComponent * 255)));
    }];
}
