"""Mask at source and rehearse the mobile browser flow without network or host mounts."""
import datetime
import html
import json
import os
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent
STATE = Path.home() / "db-release-state"
REPORT = STATE / "morning"


def capture():
    cfg = json.loads((STATE / "config.json").read_text())
    member = (STATE / "morning-member").read_text().strip()
    if not re.fullmatch("[A-Za-z]+", member):
        raise ValueError("Missing member")
    env = dict(os.environ, PGHOST=cfg["host"], PGUSER=cfg["user"], PGPORT=str(cfg["port"]),
               PGDATABASE=cfg["database"], PGPASSFILE=cfg["passfile"], PGSSLMODE="verify-full",
               PGSSLROOTCERT=str(STATE / "root.crt"))
    # Session poolers can drop PGOPTIONS. Pin both settings in one transaction.
    sql = "begin read only;\nset local morning.member = :'member';\n"
    sql += (HERE / "masked.sql").read_text() + "\nrollback;\n"
    result = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-v", f"member={member}"],
                            input=sql, text=True, env=env, check=True, capture_output=True, timeout=30)
    classes = json.loads(result.stdout)
    if not isinstance(classes, list) or any(c not in ("focus", "today", "quiet", "other") for c in classes):
        raise ValueError("No unique Household membership")
    return json.dumps(classes)


def render(frames):
    if len(frames) != 7:
        raise ValueError("Missing frames")
    cards = "".join(f'<figure><figcaption>{i}. {html.escape(f["label"])}</figcaption>'
                    f'<img alt="Mobile screen {i}" src="data:image/jpeg;base64,{f["image"]}"></figure>'
                    for i, f in enumerate(frames, 1))
    return """<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Muffly morning rehearsal</title><style>
:root{color-scheme:light dark;font:16px system-ui}body{margin:1.4rem}h1{font-size:1.4rem}
main{display:flex;gap:1.4rem;overflow:auto;scroll-snap-type:x mandatory;padding:0 0 1rem}
figure{margin:0;scroll-snap-align:start}figcaption{font-weight:600;padding:.7rem 0}
img{width:min(85vw,34vh,390px);border:1px solid #8885;border-radius:18px}
</style><h1>Muffly morning rehearsal</h1><p>Mobile web · Disposable accounts · Swipe to follow both paths</p>
<main>""" + cards + "</main>"


def run():
    step = "Read-only capture. Check the member file and Household membership."
    try:
        data = capture()
        step = "Start the isolated Chromium container. Check the rehearsal image and Docker socket."
        result = subprocess.run(["docker", "run", "--rm", "-i", "--network=none", "--memory=2g",
                                 "--cap-drop=ALL", "--security-opt=no-new-privileges",
                                 "muffly-morning:local"], input=data, text=True, capture_output=True, timeout=120)
        if result.returncode:
            match = re.search(r"Rehearsal failed at ([A-Za-z ]+)", result.stderr)
            return match[1] if match else step
        step = "Validate the seven mobile captures."
        report = render(json.loads(result.stdout))
        temporary = REPORT / "next.html"
        temporary.write_text(report)
        temporary.replace(REPORT / "latest.html")
        return None
    except (OSError, ValueError, subprocess.SubprocessError):
        return step


if __name__ == "__main__":
    if sys.argv[1:] == ["--render"]:
        print(render(json.load(sys.stdin)))
        sys.exit()
    os.umask(0o077)
    REPORT.mkdir(mode=0o700, exist_ok=True)
    failure = run()
    if failure:
        retry = run()
        if retry:
            verdict = "Reproduced" if failure == retry else "Two different failures"
            issue = f"{datetime.date.today()} · {verdict} · {failure} · Retry at {retry}"
            (REPORT / "issue.txt").write_text(issue + "\n")
            sys.exit(issue)
    (REPORT / "issue.txt").unlink(missing_ok=True)
