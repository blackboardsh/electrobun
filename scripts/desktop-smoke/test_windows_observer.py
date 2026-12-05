"""Observer scheduling checks; actual priority changes run only in a child."""
import ctypes
import json
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import windows_observer as observer


class ObserverPriorityTests(unittest.TestCase):
    def setUp(self):
        self.result = {}
        self.app = SimpleNamespace(pid=123)
        self.priorities = {100: observer.BELOW_NORMAL_PRIORITY_CLASS,
                           200: observer.BELOW_NORMAL_PRIORITY_CLASS}
        self.kernel = SimpleNamespace(
            GetCurrentProcess=Mock(return_value=100),
            OpenProcess=Mock(return_value=200),
            GetPriorityClass=Mock(side_effect=self.priorities.__getitem__),
            SetPriorityClass=Mock(side_effect=lambda handle, priority: self.priorities.__setitem__(handle, priority) or 1),
            CloseHandle=Mock(return_value=1),
        )
        self.loader = patch.object(observer, '_load_kernel32', return_value=self.kernel)
        self.loader.start()
        self.addCleanup(self.loader.stop)
        self.error_code = patch.object(ctypes, 'get_last_error', return_value=5, create=True)
        self.error_code.start()
        self.addCleanup(self.error_code.stop)
        self.win_error = patch.object(ctypes, 'WinError', return_value=OSError('Windows error 5: access denied'), create=True)
        self.win_error.start()
        self.addCleanup(self.win_error.stop)

    def normalize(self):
        return observer.normalize_observer_priority(self.app, self.result)

    def test_promotes_only_observer_with_query_only_app_access(self):
        for initial in (observer.IDLE_PRIORITY_CLASS, observer.BELOW_NORMAL_PRIORITY_CLASS):
            with self.subTest(initial=initial):
                self.priorities.update({100: initial, 200: observer.NORMAL_PRIORITY_CLASS})
                self.kernel.SetPriorityClass.reset_mock()
                receipt = self.normalize()
                self.kernel.OpenProcess.assert_called_with(observer.PROCESS_QUERY_LIMITED_INFORMATION, False, self.app.pid)
                self.kernel.SetPriorityClass.assert_called_once_with(100, observer.NORMAL_PRIORITY_CLASS)
                self.assertEqual(self.priorities[200], observer.NORMAL_PRIORITY_CLASS)
                self.assertEqual(receipt['appBefore'], receipt['appAfter'])
                self.assertEqual(receipt['observerBefore'], initial)
                self.assertEqual(receipt['observerAfter'], observer.NORMAL_PRIORITY_CLASS)
                self.assertEqual(receipt['status'], 'normalized')
                self.kernel.CloseHandle.assert_called_with(200)

    def test_normal_and_higher_classes_are_not_changed(self):
        for initial in (observer.NORMAL_PRIORITY_CLASS, observer.ABOVE_NORMAL_PRIORITY_CLASS,
                        observer.HIGH_PRIORITY_CLASS, observer.REALTIME_PRIORITY_CLASS):
            with self.subTest(initial=initial):
                self.priorities[100] = initial
                receipt = self.normalize()
                self.assertEqual(receipt['observerAfter'], initial)
                self.assertFalse(receipt['changed'])
                self.assertEqual(receipt['status'], 'unchanged')
        self.kernel.SetPriorityClass.assert_not_called()

    def test_app_open_failure_has_actionable_error_and_receipt(self):
        self.kernel.OpenProcess.return_value = 0
        with self.assertRaisesRegex(RuntimeError, r'OpenProcess\(app\).*access denied'):
            self.normalize()
        self.assertEqual(self.result['observerPriority']['status'], 'failed')
        self.kernel.SetPriorityClass.assert_not_called()
        self.kernel.CloseHandle.assert_not_called()

    def test_each_priority_query_checks_zero_return(self):
        labels = ('observerBefore', 'appBefore', 'observerAfter', 'appAfter')
        for index, label in enumerate(labels):
            with self.subTest(query=label):
                values = [observer.BELOW_NORMAL_PRIORITY_CLASS, observer.BELOW_NORMAL_PRIORITY_CLASS,
                          observer.NORMAL_PRIORITY_CLASS, observer.BELOW_NORMAL_PRIORITY_CLASS]
                values[index] = 0
                self.kernel.GetPriorityClass.side_effect = values
                with self.assertRaisesRegex(RuntimeError, rf'GetPriorityClass\({label}\).*access denied'):
                    self.normalize()
                self.assertEqual(self.result['observerPriority']['status'], 'failed')
                self.kernel.CloseHandle.assert_called_with(200)

    def test_unknown_priority_is_not_treated_as_numerically_higher(self):
        self.priorities[100] = 0xDEAD
        with self.assertRaisesRegex(RuntimeError, 'unexpected observerBefore priority 0xdead'):
            self.normalize()
        self.kernel.SetPriorityClass.assert_not_called()

    def test_set_failure_is_reported(self):
        self.kernel.SetPriorityClass.side_effect = None
        self.kernel.SetPriorityClass.return_value = 0
        with self.assertRaisesRegex(RuntimeError, r'SetPriorityClass\(observer, NORMAL\).*access denied'):
            self.normalize()
        self.assertFalse(self.result['observerPriority']['changed'])
        self.kernel.CloseHandle.assert_called_once_with(200)

    def test_success_return_requires_observed_priority_change(self):
        self.kernel.SetPriorityClass.side_effect = None
        self.kernel.SetPriorityClass.return_value = 1
        with self.assertRaisesRegex(RuntimeError, 'observer priority verification failed'):
            self.normalize()

    def test_app_priority_change_fails_without_trying_to_correct_app(self):
        self.kernel.GetPriorityClass.side_effect = [observer.BELOW_NORMAL_PRIORITY_CLASS,
            observer.BELOW_NORMAL_PRIORITY_CLASS, observer.NORMAL_PRIORITY_CLASS, observer.HIGH_PRIORITY_CLASS]
        with self.assertRaisesRegex(RuntimeError, 'app priority changed'):
            self.normalize()
        self.kernel.SetPriorityClass.assert_called_once_with(100, observer.NORMAL_PRIORITY_CLASS)
        self.assertEqual(self.result['observerPriority']['appAfter'], observer.HIGH_PRIORITY_CLASS)

    def test_close_failure_does_not_hide_original_error(self):
        self.kernel.CloseHandle.return_value = 0
        self.kernel.GetPriorityClass.return_value = 0
        self.kernel.GetPriorityClass.side_effect = None
        with self.assertRaisesRegex(RuntimeError, 'GetPriorityClass'):
            self.normalize()
        self.assertIn('CloseHandle', self.result['observerPriority']['closeError'])

    def test_close_failure_is_reported_after_success(self):
        self.kernel.CloseHandle.return_value = 0
        with self.assertRaisesRegex(RuntimeError, 'CloseHandle'):
            self.normalize()
        self.assertEqual(self.result['observerPriority']['status'], 'failed')


def process_snapshot():
    """Read-only: also safe to call in the Windows unittest parent."""
    from ctypes import wintypes
    kernel = observer._load_kernel32()
    kernel.GetProcessAffinityMask.argtypes = [wintypes.HANDLE, ctypes.POINTER(ctypes.c_size_t), ctypes.POINTER(ctypes.c_size_t)]
    kernel.GetProcessAffinityMask.restype = wintypes.BOOL
    process_mask, system_mask = ctypes.c_size_t(), ctypes.c_size_t()
    process = kernel.GetCurrentProcess()
    priority = kernel.GetPriorityClass(process)
    if not priority:
        raise ctypes.WinError(ctypes.get_last_error())
    if not kernel.GetProcessAffinityMask(process, ctypes.byref(process_mask), ctypes.byref(system_mask)):
        raise ctypes.WinError(ctypes.get_last_error())
    return {'priority': priority, 'affinity': process_mask.value, 'systemAffinity': system_mask.value}


def run_snapshot_child():
    completed = subprocess.run([sys.executable, str(Path(__file__).resolve()), '--snapshot'],
                               capture_output=True, text=True, check=True, timeout=20)
    return json.loads(completed.stdout)


def run_isolated_observer():
    # Never run this path in the unittest parent: setting its priority could
    # contaminate later tests and scenario launches.
    kernel = observer._load_kernel32()
    if not kernel.SetPriorityClass(kernel.GetCurrentProcess(), observer.BELOW_NORMAL_PRIORITY_CLASS):
        raise ctypes.WinError(ctypes.get_last_error())
    before = process_snapshot()
    app = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), '--app-stub'],
                           stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        app_before = json.loads(app.stdout.readline())
        result = {}
        observer.normalize_observer_priority(app, result)
        after = process_snapshot()
        # This child inherits from the existing app, after the observer changed.
        stdout, stderr = app.communicate('spawn-grandchild\n', timeout=20)
        if app.returncode:
            raise RuntimeError(f'App stub exited {app.returncode}: {stderr}')
        app_after = json.loads(stdout)
        print(json.dumps({'observerBefore': before, 'observerAfter': after,
                          'appBefore': app_before, 'appAfter': app_after['app'],
                          'appGrandchild': app_after['grandchild'], 'ocrChild': run_snapshot_child(),
                          'receipt': result['observerPriority']}))
    finally:
        if app.poll() is None:
            app.kill()
        app.communicate(timeout=5)


@unittest.skipUnless(sys.platform == 'win32', 'Windows scheduling integration')
class WindowsObserverIntegrationTests(unittest.TestCase):
    def test_separate_observer_keeps_app_descendants_and_affinity_unchanged(self):
        parent_before = process_snapshot()
        completed = subprocess.run([sys.executable, str(Path(__file__).resolve()), '--isolated-observer'],
                                   capture_output=True, text=True, check=True, timeout=60)
        values = json.loads(completed.stdout)
        self.assertEqual(values['observerBefore']['priority'], observer.BELOW_NORMAL_PRIORITY_CLASS)
        for key in ('appBefore', 'appAfter', 'appGrandchild'):
            self.assertEqual(values[key]['priority'], observer.BELOW_NORMAL_PRIORITY_CLASS, key)
        for key in ('observerAfter', 'ocrChild'):
            self.assertEqual(values[key]['priority'], observer.NORMAL_PRIORITY_CLASS, key)
        for key in ('observerAfter', 'appBefore', 'appAfter', 'appGrandchild', 'ocrChild'):
            self.assertEqual(values[key]['affinity'], values['observerBefore']['affinity'], key)
            self.assertEqual(values[key]['systemAffinity'], values['observerBefore']['systemAffinity'], key)
        self.assertEqual(process_snapshot(), parent_before)
        # The next scenario still starts from the unchanged parent's scheduling.
        expected = parent_before['priority'] if parent_before['priority'] in (
            observer.IDLE_PRIORITY_CLASS, observer.BELOW_NORMAL_PRIORITY_CLASS) else observer.NORMAL_PRIORITY_CLASS
        self.assertEqual(run_snapshot_child()['priority'], expected)


if __name__ == '__main__':
    if sys.argv[1:] == ['--snapshot']:
        print(json.dumps(process_snapshot()))
    elif sys.argv[1:] == ['--app-stub']:
        print(json.dumps(process_snapshot()), flush=True)
        if sys.stdin.readline().strip() != 'spawn-grandchild':
            raise RuntimeError('Observer did not request the app grandchild')
        print(json.dumps({'app': process_snapshot(), 'grandchild': run_snapshot_child()}), flush=True)
    elif sys.argv[1:] == ['--isolated-observer']:
        run_isolated_observer()
    else:
        unittest.main()
