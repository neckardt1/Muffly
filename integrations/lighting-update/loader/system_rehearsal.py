"""Explicit disposable-VM system launchd rehearsal. Never run on a real Mini."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time

PRODUCTION = [
    Path("/Library/Application Support/MufflyLighting"),
    Path("/Library/Application Support/MufflyLightingUpdater"),
    Path("/private/var/db/muffly-lighting"),
    Path("/Library/LaunchDaemons/com.muffly.lighting.plist"),
    Path("/Library/LaunchDaemons/com.muffly.lighting.supervisor.plist"),
]
WORKER = r'''import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const [root, uid] = process.argv.slice(2);
if(process.getuid()!==Number(uid) || process.getgid()!==Number(uid)) process.exit(30);
if(!existsSync(join(root,"permit"))) process.exit(0);
const status=join(root,"private","ack-"+process.pid);
writeFileSync(status,JSON.stringify({pid:process.pid,uid:process.getuid()}),{mode:0o600,flag:"wx"});
let timer; const stop=()=>{clearInterval(timer);process.exit(0)};
process.once("SIGTERM",stop);
timer=setInterval(()=>{if(!existsSync(join(root,"permit")))stop()},100);
'''
def require(ok, why):
    if not ok: raise RuntimeError(why)

def command(*args):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env={"PATH":"/usr/bin:/bin:/usr/sbin:/sbin"}, timeout=35)

def plist(label, root, gid):
    return plistlib.dumps(dict(
        Label=label, ProgramArguments=[str(root/"node"),str(root/"worker.mjs"),str(root),str(gid)],
        WorkingDirectory=str(root), UserName="_mufflyrehearsal", GroupName="_mufflyrehearsal",
        KeepAlive=True, RunAtLoad=True, ThrottleInterval=2, ExitTimeOut=5, Umask=0o077,
        StandardOutPath="/dev/null", StandardErrorPath="/dev/null",
    ))

def wait_for(fn, seconds=40):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        x=fn()
        if x:return x
        time.sleep(.1)
    raise RuntimeError("Synthetic launchd transition not verified")

def pid(target):
    result=command("/bin/launchctl","print",target)
    require(result.returncode in (0,113),"unexpected launchd return")
    if result.returncode==113:return None
    match=re.search(rb"(?m)^\s*pid = ([1-9][0-9]*)$",result.stdout)
    return int(match[1]) if match and re.search(rb"(?m)^\s*state = running$",result.stdout) else 0

def run(binary, expected):
    require(os.geteuid()==0 and sys.platform=="darwin" and sys.flags.isolated and sys.flags.no_site,
            "private local administrator on disposable VM only")
    require(not any(os.path.lexists(p) for p in PRODUCTION),"production paths present; refuse")
    for label in ("com.muffly.lighting","com.muffly.lighting.supervisor"):
        require(command("/bin/launchctl","print","system/"+label).returncode==113,"production job present")
    account=pwd.getpwnam("_mufflyrehearsal")
    require(400<=account.pw_uid<500 and account.pw_uid==account.pw_gid and
            account.pw_shell=="/usr/bin/false" and set(os.getgrouplist(account.pw_name,account.pw_gid))=={account.pw_gid},
            "dedicated disposable test UID required")
    require(re.fullmatch("[a-f0-9]{64}",expected) and sys.stdout.isatty(),"reviewed Node digest and TTY required")
    with open("/dev/tty") as tty:
        print("Type REHEARSE DISPOSABLE VM to run fake launchd job only.",flush=True)
        require(tty.readline().strip()=="REHEARSE DISPOSABLE VM","cancelled")
    os.umask(0o077)
    label="local.muffly.vm-rehearsal."+secrets.token_hex(16)
    target="system/"+label
    require(pid(target) is None,"test label unexpectedly exists")
    with tempfile.TemporaryDirectory(prefix="muffly-system-fixture-",dir="/private/var/tmp") as scratch:
        root=Path(scratch)
        os.chown(root,0,account.pw_gid);root.chmod(0o750)
        # Read exact pinned bytes once and install only under disposable root folder.
        fd=os.open(binary,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
        with os.fdopen(fd,"rb") as f:
            st=os.fstat(f.fileno())
            require(stat.S_ISREG(st.st_mode) and 0<st.st_size<128*1024*1024,"wrong Node binary")
            data=f.read(128*1024*1024)
        require(hashlib.sha256(data).hexdigest()==expected,"Node digest changed")
        for name,content,mode in [("node",data,0o550),("worker.mjs",WORKER.encode(),0o440),("permit",b"yes",0o440)]:
            p=root/name;p.write_bytes(content);os.chown(p,0,account.pw_gid);p.chmod(mode)
        private=root/"private";private.mkdir(mode=0o700);os.chown(private,account.pw_uid,account.pw_gid)
        job=root/(label+".plist");job.write_bytes(plist(label,root,account.pw_gid));job.chmod(0o600)
        def ack():
            n=pid(target)
            if not n:return False
            path=private/("ack-"+str(n))
            if not path.exists():return False
            data=json.loads(path.read_bytes())
            return n if data=={"pid":n,"uid":account.pw_uid} else False
        try:
            require(command("/bin/launchctl","bootstrap","system",job).returncode==0,"bootstrap failed")
            first=wait_for(ack)
            require(command("/bin/launchctl","kill","SIGTERM",target).returncode==0,"rotation failed")
            second=wait_for(lambda: (n:=ack()) and n!=first and n)
            (root/"permit").unlink()
            # Once consent is withdrawn, a fresh KeepAlive process exits instead of reopening.
            def gone(n):
                status=command("/bin/ps","-ww","-p",str(n),"-o","command=")
                return status.returncode!=0 or str(root).encode() not in status.stdout
            wait_for(lambda:gone(second) and pid(target)!=second)
            # A relaunched process may run briefly and refuse its missing permit;
            # it must not publish a fresh acknowledgment.
            time.sleep(2.5)
            require(not ack(),"withdrawn generation reopened")
            require(command("/bin/launchctl","bootout",target).returncode==0,"bootout failed")
            wait_for(lambda:pid(target) is None)
            for n in (first,second):
                result=command("/bin/ps","-ww","-p",str(n),"-o","command=")
                require(result.returncode!=0 or str(root).encode() not in result.stdout,"fixture child remains")
            print("PASS synthetic system launchd start, PID rotation, withdrawal, bootout and no known child.")
        finally:
            if pid(target) is not None:
                command("/bin/launchctl","bootout",target)
                wait_for(lambda:pid(target) is None)

if __name__=="__main__":
    if sys.argv[1:]==["--describe"]:
        print("Disposable VM only: exact pinned Node, synthetic restricted UID, no production paths, no Matter or network.")
    elif len(sys.argv)==4 and sys.argv[1]=="--disposable-system-domain":
        run(Path(sys.argv[2]),sys.argv[3])
    else:
        raise SystemExit("Use --describe. Do not run on a production Mini.")
