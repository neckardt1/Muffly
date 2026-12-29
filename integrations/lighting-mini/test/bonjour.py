"""Use only local macOS Bonjour, a disposable fixture and private OS pipes."""
import json
import os
import pty
import select
import subprocess
import time
import re

child = subprocess.Popen(["./pair-fixture", "--fixture-pipe"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
def snapshot(ticket):
    master, slave = pty.openpty()
    probe = subprocess.Popen(["/usr/bin/dns-sd", "-i", "lo0", "-Z", "_muffin-pair._udp", "local."],
                             stdout=slave,stderr=slave)
    os.close(slave)
    text = ""
    try:
        until = time.monotonic()+1.8
        while time.monotonic()<until and select.select([master],[],[],until-time.monotonic())[0]:
            text += os.read(master,16384).decode("utf8")
            for row in text.splitlines():
                if "TXT" not in row:
                    continue
                txt=dict(re.findall(r'"([a-z0-9]+)=([^"]*)"',row))
                if txt.get("v")!="2" or not txt.get("n","").isdigit():
                    continue
                n=int(txt["n"])
                if n in range(1,17) and "".join(txt.get("t"+str(i),"") for i in range(n))==ticket:
                    assert set(txt)=={"v","n"} | {"t"+str(i) for i in range(n)}
                    return True
        return False
    finally:
        probe.terminate()
        probe.wait(timeout=5)
        os.close(master)

try:
    ticket=json.loads(child.stdout.readline())["ticket"]
    time.sleep(0.5)
    assert snapshot(ticket), "No matching DNS-SD announcement"
    child.stdin.write(b"cancel\n")
    child.stdin.flush()
    time.sleep(0.6)
    assert not snapshot(ticket), "Stale discovery entry"
    print("Local Bonjour discovered the exact ticket and withdrew it on cancel")
finally:
    child.stdin.write(b"quit\n")
    child.stdin.flush()
    child.wait(timeout=5)
