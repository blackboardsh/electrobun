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

// After launch AppKit may already have created a single, empty application
// submenu. Fill it in place. Desktop skips this fallback when the guest has
// requested a menu, including an intentionally empty one.
extern "C" void hopInstallDefaultMenu() {
    if (!NSApp || !NSThread.isMainThread) return;
    NSMenu *bar = NSApp.mainMenu ?: [[NSMenu alloc] initWithTitle:@""];
    NSString *display = NSBundle.mainBundle.infoDictionary[@"CFBundleDisplayName"];
    NSString *bundle = NSBundle.mainBundle.infoDictionary[@"CFBundleName"];
    NSString *process = NSProcessInfo.processInfo.processName;
    NSString *name = display ?: bundle ?: process;
    NSMenuItem *root;
    if (bar.numberOfItems == 0) {
        root = [bar addItemWithTitle:name action:nil keyEquivalent:@""];
        root.submenu = [[NSMenu alloc] initWithTitle:name];
    } else {
        if (bar.numberOfItems != 1) return;
        root = [bar itemAtIndex:0];
        if (!root.submenu || root.submenu.numberOfItems != 0) return;
        if (![root.title isEqualToString:display] && ![root.title isEqualToString:bundle] &&
            ![root.title isEqualToString:process]) return;
    }
    // Keep Core's applicationShouldTerminate: delegate and quit vetoes.
    NSMenuItem *quit = [root.submenu addItemWithTitle:[@"Quit " stringByAppendingString:name]
                                               action:@selector(terminate:) keyEquivalent:@"q"];
    quit.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    if (!NSApp.mainMenu) NSApp.mainMenu = bar;
}
