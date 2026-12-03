"""Compare one real click using the unchanged desktop preflight assertions.

Each invocation owns one fresh Tk window and sends exactly one click. Variants
only change focus setup or the mouse-down duration; callback, pixel, geometry,
and deadline checks remain in scripts/desktop-smoke/preflight.py.
"""

import argparse
import ctypes
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import sys
import time
import traceback


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--variant', required=True,
                        choices=('baseline', 'focus', 'hold', 'focus-hold'))
    parser.add_argument('--output-dir', required=True, type=Path)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        raise RuntimeError('This probe requires macOS')
    args.output_dir.mkdir(parents=True, exist_ok=True)
    source = Path(__file__).resolve().parents[1] / 'desktop-smoke' / 'preflight.py'
    report = {'variant': args.variant, 'status': 'failed', 'clickAttempts': 0,
              'preflightSourceSha256': hashlib.sha256(source.read_bytes()).hexdigest(),
              'events': []}
    started = time.monotonic()
    root = None

    def record(phase, **fields):
        report['events'].append({'phase': phase,
                                 'elapsedSeconds': time.monotonic() - started,
                                 **fields})

    try:
        import tkinter as tk
        import pyautogui as gui
        import AppKit
        import Quartz

        application_services = ctypes.CDLL(
            '/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices')
        application_services.AXIsProcessTrusted.argtypes = []
        application_services.AXIsProcessTrusted.restype = ctypes.c_bool

        def window_state(window):
            if window is None:
                return None
            frame = window.frame()
            return {'number': int(window.windowNumber()), 'title': str(window.title()),
                    'key': bool(window.isKeyWindow()), 'main': bool(window.isMainWindow()),
                    'visible': bool(window.isVisible()),
                    'frame': {'x': frame.origin.x, 'y': frame.origin.y,
                              'width': frame.size.width, 'height': frame.size.height}}

        def snapshot():
            # These calls observe this Python process's permissions and its own
            # windows. They do not request permission, activate, or send events.
            app = AppKit.NSApplication.sharedApplication()
            foreground = AppKit.NSWorkspace.sharedWorkspace().frontmostApplication()
            state = {'axTrusted': bool(application_services.AXIsProcessTrusted()),
                     'postEventAccess': bool(Quartz.CGPreflightPostEventAccess()),
                     'applicationActive': bool(app.isActive()),
                     'keyWindow': window_state(app.keyWindow()),
                     'mainWindow': window_state(app.mainWindow()),
                     'windows': [window_state(window) for window in app.windows()],
                     'frontmostPid': int(foreground.processIdentifier()) if foreground else None,
                     'pid': os.getpid(),
                     'cursor': list(gui.position())}
            try:
                state['tkFocus'] = str(root.focus_get()) if root is not None else None
                state['tclPatchlevel'] = str(root.tk.call('info', 'patchlevel')) if root is not None else None
                state['tkPatchlevel'] = str(root.tk.call('package', 'provide', 'Tk')) if root is not None else None
            except Exception as error:
                state['tkError'] = str(error)
            return state

        spec = importlib.util.spec_from_file_location('namespace_original_preflight', source)
        preflight = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(preflight)
        original_tk = tk.Tk
        original_ready_target = preflight.ready_target
        original_click = gui.click
        focus_requested = False

        def create_root(*positional, **keywords):
            nonlocal root
            root = original_tk(*positional, **keywords)
            return root

        def ready_target(geometry, screen, failsafe_points):
            nonlocal focus_requested
            target = original_ready_target(geometry, screen, failsafe_points)
            if target is not None and args.variant in ('focus', 'focus-hold') and not focus_requested:
                focus_requested = True
                record('before-focus', state=snapshot())
                app = AppKit.NSApplication.sharedApplication()
                candidates = [window for window in app.windows()
                              if str(window.title()) == root.title()]
                if len(candidates) != 1:
                    raise AssertionError('Expected exactly one native window for our Tk probe')
                # Request focus once during the preflight's existing layout
                # wait, before its unchanged three-second compositing period
                # ends. No extra deadline or click is added.
                app.activateIgnoringOtherApps_(True)
                candidates[0].makeKeyAndOrderFront_(None)
                root.focus_force()
                record('focus-requested', state=snapshot())
            return target

        def click_once(*positional, **keywords):
            report['clickAttempts'] += 1
            if report['clickAttempts'] != 1:
                raise AssertionError('The diagnostic must never retry input')
            if len(positional) != 2 or keywords:
                raise AssertionError('Expected the original single positional click target')
            record('before-click', target=list(positional), state=snapshot())
            if args.variant in ('hold', 'focus-hold'):
                # Same physical gesture as desktop.py:click_control. Keep the
                # original preflight's response deadline and callback checks.
                gui.moveTo(*positional)
                gui.mouseDown()
                try:
                    time.sleep(0.15)
                finally:
                    gui.mouseUp()
            else:
                original_click(*positional)
            record('after-click', state=snapshot())

        tk.Tk = create_root
        preflight.ready_target = ready_target
        gui.click = click_once
        try:
            preflight.main([str(args.output_dir)])
            if report['clickAttempts'] != 1:
                raise AssertionError('The original preflight must exercise exactly one click')
            report['status'] = 'passed'
        finally:
            tk.Tk = original_tk
            preflight.ready_target = original_ready_target
            gui.click = original_click
    except Exception:
        report['error'] = traceback.format_exc()
        raise
    finally:
        report['elapsedSeconds'] = time.monotonic() - started
        (args.output_dir / 'input-diagnostic.json').write_text(json.dumps(report, indent=2) + '\n')
        print(json.dumps(report, sort_keys=True), flush=True)


if __name__ == '__main__':
    main()
