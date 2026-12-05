"""Keep Windows desktop observation responsive without reprioritizing the app."""
import ctypes
import os
import sys
import time


NORMAL_PRIORITY_CLASS = 0x20
IDLE_PRIORITY_CLASS = 0x40
HIGH_PRIORITY_CLASS = 0x80
REALTIME_PRIORITY_CLASS = 0x100
BELOW_NORMAL_PRIORITY_CLASS = 0x4000
ABOVE_NORMAL_PRIORITY_CLASS = 0x8000
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
_VALID_PRIORITIES = {
    NORMAL_PRIORITY_CLASS, IDLE_PRIORITY_CLASS, HIGH_PRIORITY_CLASS,
    REALTIME_PRIORITY_CLASS, BELOW_NORMAL_PRIORITY_CLASS, ABOVE_NORMAL_PRIORITY_CLASS,
}


def _load_kernel32():
    from ctypes import wintypes
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    kernel.GetCurrentProcess.argtypes = []
    kernel.GetCurrentProcess.restype = wintypes.HANDLE
    kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel.OpenProcess.restype = wintypes.HANDLE
    kernel.GetPriorityClass.argtypes = [wintypes.HANDLE]
    kernel.GetPriorityClass.restype = wintypes.DWORD
    kernel.SetPriorityClass.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    kernel.SetPriorityClass.restype = wintypes.BOOL
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel.CloseHandle.restype = wintypes.BOOL
    return kernel


def _api_error(operation):
    error = ctypes.WinError(ctypes.get_last_error())
    return RuntimeError(f'Windows desktop observer setup: {operation} failed: {error}')


def normalize_observer_priority(app_process, result):
    """Call after app spawn, once in each scenario's separate observer process.

    The app keeps its original launch priority. Only the observer is promoted
    from idle/below-normal, so later OCR children can also run at normal priority.
    Higher existing priorities are left alone; these constants are not ordered.
    """
    receipt = {
        'observerPid': os.getpid(), 'appCommandPid': app_process.pid,
        'startedAtEpochSeconds': time.time(), 'changed': False,
    }
    result['observerPriority'] = receipt
    app = None
    try:
        kernel = _load_kernel32()
        observer = kernel.GetCurrentProcess()
        # A query-only app handle cannot change its priority or CPU affinity.
        app = kernel.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, app_process.pid)
        if not app:
            raise _api_error('OpenProcess(app)')

        def read_priority(handle, label):
            priority = kernel.GetPriorityClass(handle)
            if not priority:
                raise _api_error(f'GetPriorityClass({label})')
            if priority not in _VALID_PRIORITIES:
                raise RuntimeError(f'Windows desktop observer setup: unexpected {label} priority {priority:#x}')
            receipt[label] = priority
            return priority

        before = read_priority(observer, 'observerBefore')
        app_before = read_priority(app, 'appBefore')
        if before in (IDLE_PRIORITY_CLASS, BELOW_NORMAL_PRIORITY_CLASS):
            if not kernel.SetPriorityClass(observer, NORMAL_PRIORITY_CLASS):
                raise _api_error('SetPriorityClass(observer, NORMAL)')
            receipt['changed'] = True
        after = read_priority(observer, 'observerAfter')
        app_after = read_priority(app, 'appAfter')
        expected = NORMAL_PRIORITY_CLASS if receipt['changed'] else before
        if after != expected:
            raise RuntimeError('Windows desktop observer setup: observer priority verification failed')
        if app_after != app_before:
            raise RuntimeError('Windows desktop observer setup: app priority changed during observer setup')
        receipt['status'] = 'normalized' if receipt['changed'] else 'unchanged'
        return receipt
    except Exception as error:
        receipt.update(status='failed', error=str(error))
        raise
    finally:
        if app and not kernel.CloseHandle(app):
            error = _api_error('CloseHandle(app)')
            receipt['closeError'] = str(error)
            if sys.exc_info()[0] is None:
                receipt.update(status='failed', error=str(error))
                raise error
