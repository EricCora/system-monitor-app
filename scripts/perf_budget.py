#!/usr/bin/env python3
"""Check the running PulseBar against its idle resource budget.

Run with the dashboard and Settings closed. Exits non-zero if any limit is
exceeded. History flushes once a minute, so use a window of 2 minutes or more
for a fair disk average.
"""
import argparse
import ctypes
import ctypes.util
import subprocess
import sys
import time

CPU_PERCENT_LIMIT = 5.0
WRITE_KB_PER_SECOND_LIMIT = 150.0
FOOTPRINT_MB_LIMIT = 70.0
RUSAGE_INFO_V2 = 2


class RUsage(ctypes.Structure):
    _fields_ = [
        ("uuid", ctypes.c_uint8 * 16),
        ("user_time", ctypes.c_uint64),
        ("system_time", ctypes.c_uint64),
        ("pkg_idle_wkups", ctypes.c_uint64),
        ("interrupt_wkups", ctypes.c_uint64),
        ("pageins", ctypes.c_uint64),
        ("wired_size", ctypes.c_uint64),
        ("resident_size", ctypes.c_uint64),
        ("phys_footprint", ctypes.c_uint64),
        ("proc_start_abstime", ctypes.c_uint64),
        ("proc_exit_abstime", ctypes.c_uint64),
        ("child_user_time", ctypes.c_uint64),
        ("child_system_time", ctypes.c_uint64),
        ("child_pkg_idle_wkups", ctypes.c_uint64),
        ("child_interrupt_wkups", ctypes.c_uint64),
        ("child_pageins", ctypes.c_uint64),
        ("child_elapsed_abstime", ctypes.c_uint64),
        ("diskio_bytesread", ctypes.c_uint64),
        ("diskio_byteswritten", ctypes.c_uint64),
    ]


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=float, default=150)
    parser.add_argument("--pid", type=int)
    args = parser.parse_args()

    pid = args.pid
    if pid is None:
        found = subprocess.run(["pgrep", "-x", "PulseBar"], capture_output=True, text=True).stdout.split()
        if not found:
            print("PulseBar is not running", file=sys.stderr)
            return 2
        pid = int(found[0])

    libproc = ctypes.CDLL(ctypes.util.find_library("proc") or "libproc.dylib")
    libc = ctypes.CDLL(None)
    timebase = Timebase()
    libc.mach_timebase_info(ctypes.byref(timebase))

    def read() -> RUsage:
        usage = RUsage()
        if libproc.proc_pid_rusage(pid, RUSAGE_INFO_V2, ctypes.byref(usage)) != 0:
            raise SystemExit(f"Unable to read process {pid}")
        return usage

    first = read()
    started = time.time()
    time.sleep(args.seconds)
    elapsed = time.time() - started
    last = read()

    ticks = last.user_time + last.system_time - first.user_time - first.system_time
    cpu = ticks * timebase.numer / timebase.denom / 1e9 / elapsed * 100
    writes = (last.diskio_byteswritten - first.diskio_byteswritten) / 1024 / elapsed
    footprint = last.phys_footprint / 1048576

    checks = [
        ("CPU %", cpu, CPU_PERCENT_LIMIT),
        ("Disk writes KB/s", writes, WRITE_KB_PER_SECOND_LIMIT),
        ("Memory MB", footprint, FOOTPRINT_MB_LIMIT),
    ]
    passed = True
    print(f"PulseBar pid {pid}, {elapsed:.0f} s window")
    for name, value, limit in checks:
        ok = value <= limit
        passed = passed and ok
        print(f"{'PASS' if ok else 'FAIL'}  {name:<18}{value:>9.1f}  (limit {limit:g})")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
