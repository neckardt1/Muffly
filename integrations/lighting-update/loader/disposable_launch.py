"""Opt-in unprivileged, temporary user-domain launchd check on a Mac. Never install a job."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import secrets
import shutil
import subprocess
import sys
import tempfile
import time


def wait_for(predicate):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise RuntimeError("disposable worker timeout")


def check():
    if (
        sys.platform != "darwin"
        or os.getuid() != os.geteuid()
        or os.getuid() == 0
        or sys.argv[1:] != ["--temporary-user-job"]
    ):
        raise SystemExit("Explicit non-root Mac test only")
    domain = "user/" + str(os.getuid())
    label = "local.muffly.loader-test." + secrets.token_hex(16)
    service = domain + "/" + label
    worker = Path(__file__).resolve().with_name("fixture.mjs")
    node = Path(shutil.which("node")).resolve(strict=True)

    def launch(*args):
        return subprocess.run(["/bin/launchctl", *args], capture_output=True, timeout=15)

    if launch("print", service).returncode != 113:
        raise SystemExit("Cannot establish absent user-domain label")
    with tempfile.TemporaryDirectory(prefix="manual-loader-") as scratch:
        root = Path(scratch).resolve()
        (root / "data").mkdir(mode=0o700)
        abi = "macos-arm64/node24.22.3/manual-remote-v3"
        grant = dict(
            abi=abi,
            manager="d860c94061abe0bb23fa24b8d0f091547415d8ba0b1e48945045345d143dee49",
            phase="recovery",
            mode="enabled",
            job=hashlib.sha256(b"fixture job").hexdigest(),
            target="runtime",
            pin="77c3f64809664b72fe7c84bea955a5da67e9bd613b1c2d5f97371834184fb9e6",
            epoch=secrets.token_hex(16),
            nonce=secrets.token_hex(16),
            until=int(time.time() * 1000) + 45000,
        )
        for name, data, mode in [
            ("job", b"fixture job", 0o644),
            ("entry", b"fixture entry", 0o440),
            ("admission.json", json.dumps(grant).encode(), 0o640),
            (
                "release-state.json",
                json.dumps(
                    dict(
                        abi=abi,
                        active="runtime",
                        pending=dict(mode="enabled", target="versions/9-" + "a" * 40),
                    )
                ).encode(),
                0o640,
            ),
        ]:
            (root / name).write_bytes(data)
            (root / name).chmod(mode)
        path = root / (label + ".plist")
        path.write_bytes(
            plistlib.dumps(
                dict(
                    Label=label,
                    ProgramArguments=[str(node), str(worker), str(root)],
                    RunAtLoad=True,
                    KeepAlive=False,
                    ExitTimeOut=6,
                    WorkingDirectory=str(root),
                    Umask=0o077,
                    EnvironmentVariables=dict(PATH="/usr/bin:/bin", TOKIO_WORKER_THREADS="2"),
                    StandardOutPath="/dev/null",
                    StandardErrorPath="/dev/null",
                )
            )
        )
        path.chmod(0o600)
        try:
            result = launch("bootstrap", domain, path)
            if result.returncode:
                raise SystemExit(
                    "Disposable bootstrap failed (%s): %s"
                    % (result.returncode, result.stderr.decode(errors="replace").partition("\n")[0][:180])
                )
            status = root / "data/loader-status.json"
            wait_for(status.is_file)
            record = json.loads(status.read_bytes())
            if record["nonce"] != grant["nonce"] or record["phase"] != "recovery":
                raise RuntimeError("unexpected acknowledgment")
            (root / "job").unlink()
            wait_for(lambda: (root / "exited").exists())
            if status.exists() or (root / "moved").exists():
                raise RuntimeError("child failed closed-state test")
            print(
                "Temporary user launchd loaded the closed loopback worker. Consent withdrawal confirmed exit."
            )
        finally:
            probe = launch("print", service)
            if probe.returncode == 0:
                launch("bootout", service)
            wait_for(lambda: launch("print", service).returncode == 113)
            print("Verified temporary label absent. No persistent agent or daemon path used.")


if __name__ == "__main__":
    check()
