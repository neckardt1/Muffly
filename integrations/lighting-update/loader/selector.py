"""Service-UID, read-only startup check, installed alongside the fixed gate and release modules."""

import os
from pathlib import Path
import pwd
import sys

ROOT = Path("/Library/Application Support/MufflyLightingUpdater")


def main():
    uid = os.geteuid()
    if not (
        sys.flags.isolated
        and sys.flags.no_site
        and len(sys.argv) == 1
        and Path(__file__).resolve() == ROOT / "selector.py"
        and 400 <= uid < 500
        and pwd.getpwnam("_mufflylighting").pw_uid == uid
        and os.getegid() == uid
    ):
        raise SystemExit("Installed service only")
    sys.path.insert(0, str(ROOT))
    from gate import choose

    print(choose(ROOT))


if __name__ == "__main__":
    main()
