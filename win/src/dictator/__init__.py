__version__ = "0.1.0"

import os as _os
import sys as _sys
import site as _site
from pathlib import Path as _Path

def _bs_trace(msg: str) -> None:
    try:
        _bs_dir = _Path(_os.path.expandvars(r"%APPDATA%\Dictator"))
        _bs_dir.mkdir(parents=True, exist_ok=True)
        with open(_bs_dir / "bootstrap.log", "a", encoding="utf-8") as _bs_f:
            _bs_f.write(f"pid={_os.getpid()} ppid={_os.getppid()} {msg}\n")
    except Exception:
        pass


_bs_trace(f"enter __init__ exe={_sys.executable} argv={_sys.argv}")

# Single-instance guard via named Windows mutex. Something in the dependency
# chain spawns a second `python -m dictator` via the base interpreter
# (observed as a phantom child with its own tray icon). OpenMutexW returns a
# non-null handle iff another live process already created the named mutex —
# the second instance exits before any side effects (tray icon, model load).
if _sys.platform == "win32":
    import ctypes as _ctypes
    _MUTEX_NAME = "Dictator-SingleInstance-Mutex-v1"
    _SYNCHRONIZE = 0x00100000
    _kernel32 = _ctypes.windll.kernel32
    _kernel32.OpenMutexW.restype = _ctypes.c_void_p
    _kernel32.CreateMutexW.restype = _ctypes.c_void_p
    _kernel32.CloseHandle.argtypes = [_ctypes.c_void_p]
    _existing = _kernel32.OpenMutexW(_SYNCHRONIZE, False, _MUTEX_NAME)
    if _existing:
        _kernel32.CloseHandle(_existing)
        _bs_trace("mutex already held → exit")
        _sys.exit(0)
    _single_instance_mutex_handle = _kernel32.CreateMutexW(None, False, _MUTEX_NAME)
    _bs_trace(f"mutex acquired handle={_single_instance_mutex_handle}")

# ctranslate2 delay-loads cublas64_12.dll and cudnn64_9.dll via Windows
# LoadLibrary. Pip wheels for nvidia-cublas-cu12 / nvidia-cudnn-cu12 stash
# them in site-packages/nvidia/<lib>/bin — wire those into PATH + the DLL
# search list before any faster_whisper / ctranslate2 import.
if _sys.platform == "win32":
    _bin_dirs: list[str] = []
    for _base in _site.getsitepackages() + [_site.getusersitepackages()]:
        _nvidia = _Path(_base) / "nvidia"
        if not _nvidia.is_dir():
            continue
        for _sub in _nvidia.iterdir():
            _bin = _sub / "bin"
            if _bin.is_dir():
                _bin_dirs.append(str(_bin))
                try:
                    _os.add_dll_directory(str(_bin))
                except OSError:
                    pass
    if _bin_dirs:
        _os.environ["PATH"] = _os.pathsep.join(_bin_dirs) + _os.pathsep + _os.environ.get("PATH", "")
