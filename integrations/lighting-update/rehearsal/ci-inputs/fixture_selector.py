"""Disposable fixture selector; service UID, exact same trial-lock decision."""
import os
from pathlib import Path
import pwd
import re
import sys

if __name__=="__main__":
    require=(sys.platform=="darwin" and sys.flags.isolated and sys.flags.no_site and
             os.geteuid()!=0 and len(sys.argv)==2)
    if not require:raise SystemExit("fixture selector context required")
    root=Path(sys.argv[1]).resolve(strict=True)
    if (root.parent!=Path("/private/var/tmp") or
        not re.fullmatch(r"muffly-system-integration-[0-9a-f]{32}",root.name) or
        Path(__file__).resolve()!=root/"selector.py" or
        pwd.getpwuid(os.geteuid()).pw_name!="_mufflyrehearsal"):
        raise SystemExit("synthetic guest selector only")
    sys.path.insert(0,str(root/"admin"))
    from gate import choose
    print(choose(root/"admin"))
