// clang -fobjc-arc -framework AppKit macos_installer.test.m -o /tmp/installer-ui-test
#import "macos_uninstall_prompt.m"
#import <assert.h>

int main(void) {
    @autoreleasepool {
        alarm(10);
        assert(electrobun_macos_read_only_volume("/System/Library"));
        assert(!electrobun_macos_read_only_volume(NSTemporaryDirectory().fileSystemRepresentation));
        unsetenv("ELECTROBUN_INSTALLER_UI_AUTOCLOSE");
        [NSApplication sharedApplication];
        ElectrobunInstallerProgressUI *ui = [ElectrobunInstallerProgressUI new];
        ui.phaseLabel = [NSTextField labelWithString:@""];
        electrobun_macos_installer_ui_complete((__bridge void *)ui, 1, "Accepted");
        assert(ui.dismissed && ui.terminal);
        ui = [ElectrobunInstallerProgressUI new];
        ui.phaseLabel = [NSTextField labelWithString:@""];
        __block BOOL waited = NO;
        [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:NO block:^(NSTimer *timer) {
            assert(ui.terminal && !ui.dismissed);
            assert([ui.phaseLabel.stringValue isEqual:@"Launch failed"]);
            waited = YES;
            [ui dismiss:nil];
        }];
        electrobun_macos_installer_ui_complete((__bridge void *)ui, 0, "Launch failed");
        assert(waited && ui.dismissed);
        puts("Installer mount checks and success/error dismissal passed");
    }
}
