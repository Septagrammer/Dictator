import os
import sys
from pathlib import Path
try:
    p = Path(os.path.expandvars(r"%APPDATA%\Dictator")) / "bootstrap.log"
    p.parent.mkdir(parents=True, exist_ok=True)
    with open(p, "a", encoding="utf-8") as f:
        f.write(f"pid={os.getpid()} ppid={os.getppid()} __main__.py enter exe={sys.executable} argv={sys.argv}\n")
except Exception:
    pass

from dictator.app import main

if __name__ == "__main__":
    main()
