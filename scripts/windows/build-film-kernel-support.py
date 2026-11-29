"""Private build support: OS-owned locks and checked, non-link source extraction."""
import contextlib
import hashlib
import os
from pathlib import Path, PurePosixPath
import subprocess
import sys
import tarfile


@contextlib.contextmanager
def locked(path):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a+b") as handle:
        if os.name == "nt":
            import ctypes
            from ctypes import wintypes
            import msvcrt

            class OVERLAPPED(ctypes.Structure):
                _fields_ = [("Internal", ctypes.c_size_t), ("InternalHigh", ctypes.c_size_t),
                            ("Offset", wintypes.DWORD), ("OffsetHigh", wintypes.DWORD),
                            ("hEvent", wintypes.HANDLE)]

            kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel32.LockFileEx.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.DWORD,
                                           wintypes.DWORD, wintypes.DWORD, ctypes.POINTER(OVERLAPPED)]
            kernel32.LockFileEx.restype = wintypes.BOOL
            kernel32.UnlockFileEx.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.DWORD,
                                             wintypes.DWORD, ctypes.POINTER(OVERLAPPED)]
            kernel32.UnlockFileEx.restype = wintypes.BOOL
            overlapped = OVERLAPPED()
            descriptor = msvcrt.get_osfhandle(handle.fileno())
            if not kernel32.LockFileEx(descriptor, 2, 0, 1, 0, ctypes.byref(overlapped)):
                raise ctypes.WinError(ctypes.get_last_error())
        else:
            import fcntl
            fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            if os.name == "nt":
                if not kernel32.UnlockFileEx(descriptor, 0, 1, 0, ctypes.byref(overlapped)):
                    raise ctypes.WinError(ctypes.get_last_error())
            else:
                fcntl.flock(handle, fcntl.LOCK_UN)


def extract(archive, output, expected):
    resolved = os.path.abspath(output)
    destination = Path("\\\\?\\" + resolved if os.name == "nt" and not resolved.startswith("\\\\?\\") else output)
    destination.mkdir(parents=True, exist_ok=False)
    entries = {}
    with tarfile.open(archive, "r:*") as contents:
        for member in contents:
            parts = PurePosixPath(member.name).parts
            if member.name.startswith("/") or any(p in ("..", ".") for p in parts):
                raise ValueError("Unsafe source archive path")
            if len(parts) < 2:
                if not member.isdir():
                    raise ValueError("Source archive must have a top-level directory")
                continue
            relative = "/".join(parts[1:])
            if "\\" in relative or ":" in relative or member.issym() or member.islnk():
                raise ValueError("Source archive contains a link or Windows alias")
            target = destination.joinpath(*parts[1:])
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            if not member.isfile() or relative.casefold() in entries:
                raise ValueError("Source archive contains duplicate or special entries")
            target.parent.mkdir(parents=True, exist_ok=True)
            data = contents.extractfile(member).read()
            target.write_bytes(data)
            target.chmod(0o755 if member.mode & 0o111 else 0o644)
            entries[relative.casefold()] = (relative, data)
    digest = hashlib.sha256()
    for name, data in sorted(entries.values()):
        digest.update(name.encode())
        digest.update(b"\0")
        digest.update(data)
        digest.update(b"\0")
    if digest.hexdigest() != expected:
        raise ValueError("Extracted source tree does not match lock")


if __name__ == "__main__":
    if sys.argv[1] == "lock-run":
        with locked(sys.argv[2]):
            sys.exit(subprocess.call(sys.argv[3:]))
    elif sys.argv[1] == "extract":
        extract(*sys.argv[2:])
    else:
        raise ValueError("Unknown film-kernel support command")
