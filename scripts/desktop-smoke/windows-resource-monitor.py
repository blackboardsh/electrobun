"""Bounded, read-only Windows counters for live desktop diagnostics."""
import argparse
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import re
import sys
import time


class ProcessEntry(ctypes.Structure):
    _fields_ = [('dwSize', wintypes.DWORD), ('cntUsage', wintypes.DWORD),
                ('th32ProcessID', wintypes.DWORD), ('th32DefaultHeapID', ctypes.c_size_t),
                ('th32ModuleID', wintypes.DWORD), ('cntThreads', wintypes.DWORD),
                ('th32ParentProcessID', wintypes.DWORD), ('pcPriClassBase', ctypes.c_long),
                ('dwFlags', wintypes.DWORD), ('szExeFile', wintypes.WCHAR * 260)]


class MemoryStatus(ctypes.Structure):
    _fields_ = [('length', wintypes.DWORD), ('load', wintypes.DWORD)] + [
        (name, ctypes.c_ulonglong) for name in ['totalPhysical', 'availablePhysical',
        'totalPageFile', 'availablePageFile', 'totalVirtual', 'availableVirtual', 'extendedVirtual']]


def ticks(value):
    return (value.dwHighDateTime << 32) | value.dwLowDateTime


def bindings():
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    signatures = {
        'GetSystemTimes': ([ctypes.POINTER(wintypes.FILETIME)] * 3, wintypes.BOOL),
        'CreateToolhelp32Snapshot': ([wintypes.DWORD, wintypes.DWORD], wintypes.HANDLE),
        'Process32FirstW': ([wintypes.HANDLE, ctypes.POINTER(ProcessEntry)], wintypes.BOOL),
        'Process32NextW': ([wintypes.HANDLE, ctypes.POINTER(ProcessEntry)], wintypes.BOOL),
        'OpenProcess': ([wintypes.DWORD, wintypes.BOOL, wintypes.DWORD], wintypes.HANDLE),
        'GetProcessTimes': ([wintypes.HANDLE] + [ctypes.POINTER(wintypes.FILETIME)] * 4, wintypes.BOOL),
        'GetProcessAffinityMask': ([wintypes.HANDLE, ctypes.POINTER(ctypes.c_size_t), ctypes.POINTER(ctypes.c_size_t)], wintypes.BOOL),
        'GetPriorityClass': ([wintypes.HANDLE], wintypes.DWORD),
        'IsWow64Process2': ([wintypes.HANDLE, ctypes.POINTER(wintypes.WORD), ctypes.POINTER(wintypes.WORD)], wintypes.BOOL),
        'GlobalMemoryStatusEx': ([ctypes.POINTER(MemoryStatus)], wintypes.BOOL),
        'CloseHandle': ([wintypes.HANDLE], wintypes.BOOL),
    }
    for name, (arguments, result) in signatures.items():
        function = getattr(kernel, name)
        function.argtypes, function.restype = arguments, result
    return kernel


def snapshot(kernel, previous, now, previous_at, cpus):
    idle, system, user = wintypes.FILETIME(), wintypes.FILETIME(), wintypes.FILETIME()
    if not kernel.GetSystemTimes(ctypes.byref(idle), ctypes.byref(system), ctypes.byref(user)):
        raise ctypes.WinError(ctypes.get_last_error())
    totals = {'idle': ticks(idle), 'kernel': ticks(system), 'user': ticks(user)}
    memory = MemoryStatus()
    memory.length = ctypes.sizeof(memory)
    if not kernel.GlobalMemoryStatusEx(ctypes.byref(memory)):
        raise ctypes.WinError(ctypes.get_last_error())
    handle = kernel.CreateToolhelp32Snapshot(0x00000002, 0)
    if handle in (None, ctypes.c_void_p(-1).value):
        raise ctypes.WinError(ctypes.get_last_error())
    records, current, denied = [], {}, 0
    try:
        entry = ProcessEntry()
        entry.dwSize = ctypes.sizeof(entry)
        available = kernel.Process32FirstW(handle, ctypes.byref(entry))
        for _ in range(4096):
            if not available:
                break
            process = kernel.OpenProcess(0x1000, False, entry.th32ProcessID)
            if not process:
                denied += 1
            else:
                try:
                    created, exited, kernel_time, user_time = (wintypes.FILETIME() for _ in range(4))
                    if kernel.GetProcessTimes(process, ctypes.byref(created), ctypes.byref(exited),
                                              ctypes.byref(kernel_time), ctypes.byref(user_time)):
                        identity = f'{entry.th32ProcessID}:{ticks(created)}'
                        cpu = ticks(kernel_time) + ticks(user_time)
                        old = previous.get(identity)
                        cores = (cpu - old) / 10_000_000 / (now - previous_at) if old is not None and previous_at else 0
                        mask, system_mask = ctypes.c_size_t(), ctypes.c_size_t()
                        affinity = bool(kernel.GetProcessAffinityMask(process, ctypes.byref(mask), ctypes.byref(system_mask)))
                        machine, native_machine = wintypes.WORD(), wintypes.WORD()
                        architecture = bool(kernel.IsWow64Process2(process, ctypes.byref(machine), ctypes.byref(native_machine)))
                        records.append({'pid': entry.th32ProcessID, 'parentPid': entry.th32ParentProcessID,
                            'name': entry.szExeFile, 'threads': entry.cntThreads,
                            'cpuSeconds': cpu / 10_000_000, 'cpuCores': cores, 'cpuMachinePercent': cores / cpus * 100,
                            'priorityClass': kernel.GetPriorityClass(process),
                            'affinity': hex(mask.value) if affinity else None,
                            'systemAffinity': hex(system_mask.value) if affinity else None,
                            'processMachine': hex(machine.value) if architecture else None,
                            'nativeMachine': hex(native_machine.value) if architecture else None})
                        current[identity] = cpu
                finally:
                    kernel.CloseHandle(process)
            available = kernel.Process32NextW(handle, ctypes.byref(entry))
    finally:
        kernel.CloseHandle(handle)
    interesting = re.compile(r'hutch|bun|python|tesseract|kitchen|electrobun|cef|chrome', re.I)
    ranked = sorted(records, key=lambda entry: entry['cpuCores'], reverse=True)
    selected = [entry for index, entry in enumerate(ranked) if index < 12 or interesting.search(entry['name'])][:64]
    return {'systemTimes': totals, 'memoryLoadPercent': memory.load,
            'availablePhysicalBytes': memory.availablePhysical, 'totalPhysicalBytes': memory.totalPhysical,
            'processesInspected': len(records), 'processesDenied': denied,
            'processes': selected}, current


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--duration', type=float, default=1800)
    parser.add_argument('--interval', type=float, default=5)
    args = parser.parse_args()
    if sys.platform != 'win32' or not 1 <= args.interval <= 60 or not 1 <= args.duration <= 1800:
        raise ValueError('Expected Windows and bounded sampling parameters')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    kernel = bindings()
    cpus = os.cpu_count() or 1
    start = time.monotonic()
    previous, previous_at, previous_totals = {}, None, None
    with args.output.open('w', encoding='utf-8', buffering=1) as output:
        while time.monotonic() - start < args.duration:
            sample_start = time.monotonic()
            record, current = snapshot(kernel, previous, sample_start, previous_at, cpus)
            if previous_totals:
                total_delta = sum(record['systemTimes'][key] - previous_totals[key] for key in ['kernel', 'user'])
                idle_delta = record['systemTimes']['idle'] - previous_totals['idle']
                record['systemCpuPercent'] = (total_delta - idle_delta) / total_delta * 100 if total_delta else None
            record.update(epochSeconds=time.time(), elapsedSeconds=sample_start - start, cpuCount=cpus,
                          collectorSeconds=time.monotonic() - sample_start)
            output.write(json.dumps(record) + '\n')
            previous, previous_at, previous_totals = current, sample_start, record['systemTimes']
            time.sleep(max(0, args.interval - (time.monotonic() - sample_start)))


if __name__ == '__main__':
    main()
