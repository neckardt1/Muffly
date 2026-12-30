"""Fixture-only real system-domain launchd port for the reviewed Supervisor.

Not a production launcher, installer or standalone command. A separate reviewed
VM driver must seal all dependencies, provision the synthetic UID and supply the
fixed root plus job file. Import *only* in an independently authenticated
root-owned test packet inside a disposable guest.
"""
import fcntl
import grp
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import select
import stat
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def command(*args, timeout=35):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, timeout=timeout,
                          env={"PATH":"/usr/bin:/bin:/usr/sbin:/sbin", "HOME":"/var/empty", "LC_ALL":"C"},
                          cwd="/private/var/empty")


def restricted_group_set(uid, groups, daemon_groups, names, direct, excluded=None):
    # macOS grants intrinsic groups even to a newly disabled local identity.
    # Accept only the same known inherent groups as the stock daemon account,
    # never direct extra memberships, admin/wheel/staff or the Lighting GID.
    forbidden = {0, 20, 80}
    if excluded is not None:
        forbidden.add(excluded)
    if uid not in groups or groups & forbidden or not direct <= {uid}:
        return False
    inherited = groups - {uid}
    if not inherited <= daemon_groups:
        return False
    for gid in inherited:
        name = names.get(gid, "")
        if (gid, name) in {(12, "everyone"), (61, "localaccounts"), (100, "_lpoperator")}:
            continue
        if 700 <= gid < 800 and re.fullmatch(r"com\.apple\.sharepoint\.group\.[1-9][0-9]*", name):
            continue
        return False
    return True


def restricted_memberships(name, uid, excluded=None):
    daemon = pwd.getpwnam("daemon")
    groups = set(os.getgrouplist(name, uid))
    common = set(os.getgrouplist(daemon.pw_name, daemon.pw_gid)) - {daemon.pw_gid}
    names = {gid: grp.getgrgid(gid).gr_name for gid in groups}
    direct = {g.gr_gid for g in grp.getgrall() if name in g.gr_mem}
    return restricted_group_set(uid, groups, common, names, direct, excluded)


def vm_gate():
    """One-way fixture guard. A developer host or production Mini is ineligible."""
    require(sys.platform == "darwin" and os.geteuid() == 0 and
            sys.flags.isolated and sys.flags.no_site, "isolated local VM administrator required")
    model = command("/usr/sbin/sysctl", "-n", "hw.model")
    require(model.returncode == 0 and re.fullmatch(rb"VirtualMac[0-9]+,[0-9]+\s*",model.stdout),
            "not a verified Apple virtual Mac")
    # Refusal-only metadata checks. Never read any production path.
    for path in ("/Library/Application Support/MufflyLighting",
                 "/Library/Application Support/MufflyLightingUpdater",
                 "/private/var/db/muffly-lighting",
                 "/Library/LaunchDaemons/com.muffly.lighting.plist",
                 "/Library/LaunchDaemons/com.muffly.lighting.supervisor.plist"):
        require(not os.path.lexists(path), "production-path sentinel exists")
    for label in ("com.muffly.lighting","com.muffly.lighting.supervisor"):
        result=command("/bin/launchctl","print","system/"+label)
        require(result.returncode == 113,"production-label sentinel exists")
    account=pwd.getpwnam("_mufflyrehearsal")
    group=grp.getgrnam("_mufflyrehearsal")
    # Log only disposable guest's synthetic account policy metadata.
    groups = set(os.getgrouplist(account.pw_name, account.pw_gid))
    print("Fixture account uid/gid", account.pw_uid, account.pw_gid,
          "group IDs", sorted(groups), "disabled shell", account.pw_shell == "/usr/bin/false", flush=True)
    try:
        pwd.getpwnam("_mufflylighting")
    except KeyError:
        pass
    else:
        raise RuntimeError("production identity sentinel exists")
    require(400 <= account.pw_uid < 500 and account.pw_uid == account.pw_gid == group.gr_gid and
            account.pw_shell == "/usr/bin/false" and account.pw_dir == "/var/empty" and
            not group.gr_mem and restricted_memberships(account.pw_name,account.pw_gid),
            "separate synthetic, non-login UID required")
    return account.pw_uid


def sealed(path, owner=0, mode=None, limit=512*1024):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(fd,"rb") as stream:
        st=os.fstat(stream.fileno())
        require(stat.S_ISREG(st.st_mode) and st.st_uid==owner and st.st_nlink==1 and
                st.st_size<=limit and not st.st_mode&0o022 and
                (mode is None or stat.S_IMODE(st.st_mode)==mode),"unsealed fixture input")
        result=stream.read(limit+1)
        require(len(result)==st.st_size,"fixture input length changed")
        return result


def hash_bytes(data):return hashlib.sha256(data).hexdigest()


def canonical(data):return json.dumps(data,sort_keys=True,separators=(",",":")).encode()


def write(path,data,gid=0,mode=0o400):
    fd,tmp=tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd,"wb") as stream:
            stream.write(data);stream.flush();os.fchown(stream.fileno(),0,gid)
            os.fchmod(stream.fileno(),mode);os.fsync(stream.fileno())
        os.replace(tmp,path)
        sync(path.parent)
    finally:Path(tmp).unlink(missing_ok=True)


def sync(path):
    fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:os.fsync(fd)
    finally:os.close(fd)


def classify(raw,returncode):
    """Concrete launchd parser; tests must compare real observed outputs."""
    require(returncode in (0,113),"unconfirmed synthetic launchd state")
    if returncode==113:return None
    if not re.search(rb"(?m)^\s*state = running$",raw):return 0
    ids=re.findall(rb"(?m)^\s*pid = ([1-9][0-9]*)$",raw)
    require(len(ids)==1,"ambiguous synthetic running PID")
    return int(ids[0])


def process_context(raw,uid,argv):
    # Match the complete UID plus complete fixed argv, allowing only normal
    # column separator and trailing whitespace. No prefix or partial match.
    expected=" ".join(argv).encode()
    return re.fullmatch(rb"[ \t]*"+str(uid).encode()+rb"[ \t]+"+
                        re.escape(expected)+rb"[ \t]*(?:\r?\n)?",raw) is not None


def launch_summary(raw, returncode):
    # Strictly bounded allowlist: no environment, arbitrary path or argument
    # logging. This is diagnostic only, never an identity/stop decision.
    result={"print_rc":returncode}
    for key,pattern in (
        ("state",rb"[a-zA-Z -]{1,40}"),
        ("pid",rb"[1-9][0-9]{0,9}"),
        ("runs",rb"[0-9]{1,10}"),
        ("last exit code",rb"-?[0-9]{1,10}(?:: [A-Z_]{1,32})?"),
        ("last terminating signal",rb"[0-9]{1,3}(?:: [A-Z][A-Z ]{1,30})?"),
    ):
        rows=re.findall(rb"(?m)^[ \t]*"+key.encode()+rb" = ("+pattern+rb")[ \t]*$",raw)
        if len(rows)==1:result[key]=rows[0].decode("ascii")
    return result


def label_log(label):
    # Only exact disposable label, on the already-gated VM; no arbitrary
    # process, environment or production data. Limit both time and printed
    # output; this is diagnostics only, never an authority decision.
    require(re.fullmatch(r"local\.muffly\.vm-integration\.[a-f0-9]{32}",label),
            "unknown synthetic diagnostic label")
    pred='process == "launchd" AND eventMessage CONTAINS[c] "'+label+'"'
    raw=command("/usr/bin/log","show","--last","3m","--style","compact",
                "--predicate",pred,timeout=20)
    tail=raw.stdout[-8192:].decode(errors="replace")
    for line in [x for x in tail.splitlines() if label in x][-10:]:
        line=re.sub(r"[A-Fa-f0-9]{32,}","[synthetic id]",line)
        print("Synthetic launchd log:","".join(c if c.isprintable() else " " for c in line)[:320],flush=True)
    print("Synthetic launchd log rc:",raw.returncode,flush=True)


class SystemPort:
    """Actual launchd and separate-user probes; fixture-only Operator protocol."""
    def __init__(self,root,label,approval,fixed,change,verified_pins):
        self.uid=vm_gate()
        self.root=root.resolve(strict=True)
        require(self.root.parent==Path("/private/var/tmp") and
                re.fullmatch(r"muffly-system-integration-[0-9a-f]{32}",self.root.name),
                "unique synthetic VM root only")
        st=self.root.lstat()
        require(stat.S_ISDIR(st.st_mode) and st.st_uid==0 and st.st_gid==self.uid and
                stat.S_IMODE(st.st_mode)==0o750,"unsealed synthetic fixture root")
        self.label=label
        require(label=="local.muffly.vm-integration."+self.root.name.rsplit("-",1)[1],
                "unique fixture label only")
        self.target="system/"+label
        self.admin=self.root/"admin"
        self.job=self.root/"worker.plist"
        self.worker=self.root/"worker.mjs"
        self.node=self.root/"node"
        self.probe_script=self.root/"probe.mjs"
        self.processes=set()
        self.fixed,self.change=tuple(fixed),tuple(change)
        self.pins=verified_pins
        self.approved=approval
        self.phases=[]
        self._verify_descriptor()

    def _verify_descriptor(self):
        import plistlib
        raw=sealed(self.job,mode=0o644,limit=16384)
        p=plistlib.loads(raw)
        argv=[str(self.node),str(self.worker),str(self.root)]
        require(p["Label"]==self.label and p["ProgramArguments"]==argv and
                p["UserName"]==p["GroupName"]=="_mufflyrehearsal" and
                p["KeepAlive"] is True and p["RunAtLoad"] is True and
                p.get("StandardOutPath")=="/dev/null" and
                p.get("StandardErrorPath")==str(self.root/"worker.stderr"),
                "fixture descriptor drift")
        log=(self.root/"worker.stderr").lstat()
        require(stat.S_ISREG(log.st_mode) and log.st_uid==0 and log.st_gid==self.uid
                and log.st_nlink==1 and stat.S_IMODE(log.st_mode)==0o660,"unsealed synthetic stderr")
        require(hash_bytes(raw)==self.approved.job and hash_bytes(sealed(self.worker))==self.approved.entry,
                "fixture approval pins differ")
        self.argv=argv

    def boot(self):
        self._verify_descriptor()
        require(self.pid() is None,"fixture label already exists")
        require(self.approval()==self.approved,"no fixture approval")
        result=command("/bin/launchctl","bootstrap","system",self.job)
        require(result.returncode==0,"synthetic system launchd bootstrap failed")

    def approval(self):
        try:
            self._verify_descriptor()
            data=json.loads(sealed(self.admin/"generation.json",mode=0o400,limit=256))
            require(data=={"mode":self.approved.mode,"epoch":self.approved.epoch},"fixture consent revoked")
        except (OSError,ValueError,RuntimeError):
            return None
        return self.approved

    def journal(self):
        return json.loads(sealed(self.admin/"release-state.json",mode=0o640,limit=4096))

    def _loaded(self):
        result=command("/bin/launchctl","print",self.target)
        return result,classify(result.stdout,result.returncode)

    def _process(self,pid):
        return command("/bin/ps","-ww","-p",str(pid),"-o","uid=,command=")

    def _same_process(self,pid):
        result=self._process(pid)
        return result.returncode==0 and process_context(result.stdout,self.uid,self.argv)

    def _raced(self,pid,proc):
        _,current=self._loaded()
        return current!=pid or (proc.returncode==1 and not proc.stdout.strip())

    def diagnostic(self,reason,proc=None):
        # Disposable synthetic data only. Never print argv of a different
        # UID, inherited environment, full output, or arbitrary filesystem.
        print("Synthetic launchd diagnostic:",reason,flush=True)
        try:
            result=command("/bin/launchctl","print",self.target)
            summary=launch_summary(result.stdout,result.returncode)
            print("Synthetic launchd state:",json.dumps(summary,sort_keys=True),flush=True)
            if proc is None and "pid" in summary:proc=self._process(int(summary["pid"]))
        except (OSError,subprocess.SubprocessError):
            print("Synthetic launchd state unavailable",flush=True)
        print("Synthetic readiness metadata:",
              {name:os.path.lexists(self.root/"data"/name)
               for name in ("endpoint.json","loader-status.json")},flush=True)
        if proc is not None:
            row=re.match(rb"[ \t]*(\d+)[ \t]+",proc.stdout)
            print("ps return",proc.returncode,"observed uid",
                  int(row[1]) if row else "none",flush=True)
            if row and int(row[1])==self.uid:
                line=proc.stdout[:512].decode(errors="replace")
                print("Synthetic argv:", "".join(c if c.isprintable() else " " for c in line),flush=True)
        try:label_log(self.label)
        except (OSError,RuntimeError,subprocess.SubprocessError):
            print("Synthetic launchd log unavailable",flush=True)
        fd=None
        try:
            fd=os.open(self.root/"worker.stderr",os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
            st=os.fstat(fd)
            require(stat.S_ISREG(st.st_mode) and st.st_uid==0 and st.st_gid==self.uid
                    and st.st_nlink==1 and stat.S_IMODE(st.st_mode)==0o660,"unknown synthetic log")
            print("Synthetic stderr bytes:",st.st_size,flush=True)
            os.lseek(fd,max(0,st.st_size-4096),os.SEEK_SET)
            raw=os.read(fd,4096).decode(errors="replace")
            for line in raw.splitlines()[-12:]:
                line=re.sub(r"[A-Fa-f0-9]{32,}","[synthetic id]",line)
                print("Synthetic stderr:","".join(c if c.isprintable() else " " for c in line)[:240],flush=True)
        except (OSError,RuntimeError):
            print("Synthetic stderr unavailable",flush=True)
        finally:
            if fd is not None:os.close(fd)

    def pid(self):
        _,pid=self._loaded()
        if pid:
            proc=self._process(pid)
            if not (proc.returncode==0 and process_context(proc.stdout,self.uid,self.argv)):
                if self._raced(pid,proc):return 0
                self.diagnostic("stable unverified worker",proc)
                raise RuntimeError("stable fixture launchd PID belongs to another process")
            self.processes.add(pid)
        return pid

    def verified_pin(self,target):
        require(target=="runtime" or re.fullmatch(r"versions/[1-9][0-9]{0,15}-[a-f0-9]{40}",target),
                "invalid synthetic runtime target")
        folder=self.admin/target
        require(folder.resolve(strict=True)==folder and folder.lstat().st_uid==0 and
                stat.S_ISDIR(folder.lstat().st_mode),"unsealed synthetic runtime")
        result=hash_bytes(canonical({key:hash_bytes(sealed(folder/key)) for key in self.fixed+self.change}))
        require(self.pins.get(target)==result,"unapproved synthetic module bytes")
        return result

    @contextmanager
    def generation_lock(self):
        fd=os.open(self.admin/"generation.lock",os.O_RDWR|os.O_NOFOLLOW)
        try:
            st=os.fstat(fd);require(st.st_uid==0 and stat.S_IMODE(st.st_mode)==0o600,"unsealed generation lock")
            fcntl.flock(fd,fcntl.LOCK_EX)
            yield
        finally:os.close(fd)

    def publish(self,record):
        with self.generation_lock():
            require(self.approval()==self.approved and record["epoch"]==self.approved.epoch and
                    record["job"]==self.approved.job and record["pin"]==self.verified_pin(record["target"]),
                    "stale synthetic generation")
            write(self.admin/"admission.json",canonical(record),self.uid,0o640)
            self.phases.append(record["phase"])

    def _service_probe(self,op,*args):
        # Caller may not pass files, command names or a real service identity.
        require(op in ("ack","idle","identity"),"unrecognized synthetic probe")
        with subprocess.Popen([self.node,self.probe_script,str(self.root),op,*args],
                user=self.uid,group=self.uid,extra_groups=[],umask=0o077,stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,cwd=str(self.root),
                env={"PATH":"/usr/bin:/bin","HOME":str(self.root/"data")}) as child:
            try:
                deadline=time.monotonic()+8
                data=bytearray()
                while True:
                    remaining=deadline-time.monotonic()
                    require(remaining>0,"synthetic helper timeout")
                    ready,_,_=select.select([child.stdout],[],[],remaining)
                    require(bool(ready),"synthetic helper timeout")
                    block=os.read(child.stdout.fileno(),4097-len(data))
                    if not block:break
                    data.extend(block)
                    require(len(data)<=4096,"synthetic helper output exceeds bound")
                require(child.wait(timeout=max(.1,deadline-time.monotonic()))==0,"synthetic helper failed")
                return bytes(data)
            except BaseException:
                child.kill()
                child.wait(timeout=5)
                raise

    def acknowledgment(self):
        try:return json.loads(self._service_probe("ack"))
        except (OSError,ValueError,RuntimeError,subprocess.SubprocessError):return {}

    def preflight(self):
        try:return self._service_probe("idle")==b"yes"
        except (OSError,ValueError,RuntimeError,subprocess.SubprocessError):return False

    def probe(self):
        n=self.pid()
        require(n,"fixture worker absent")
        result=self._service_probe("identity",str(n)).decode()
        require(re.fullmatch("[a-f0-9]{64}",result) and self.pid()==n,"stale fixture identity")
        return result

    def retire_current(self):
        n=self.pid()
        if n:
            require(command("/bin/launchctl","kill","SIGTERM",self.target).returncode==0,
                    "fixture rotation failed")

    def invalidate(self):
        with self.generation_lock():
            try:
                (self.admin/"generation.json").unlink(missing_ok=True)
                sync(self.admin)
            finally:
                write(self.admin/"admission.json",b'{"phase":"stop"}',self.uid,0o640)

    def unload(self):
        for _ in range(8):
            result,n=self._loaded()
            if n is None:return
            if n:
                proc=self._process(n)
                if not (proc.returncode==0 and process_context(proc.stdout,self.uid,self.argv)):
                    if self._raced(n,proc):
                        time.sleep(.1)
                        continue
                    self.diagnostic("stable unverified stop worker",proc)
                    raise RuntimeError("stable fixture PID unverified")
                self.processes.add(n)
            else:
                text=result.stdout
                require(str(self.job).encode() in text and str(self.node).encode() in text and
                        b"_mufflyrehearsal" in text,"unidentified fixture job in backoff")
            require(command("/bin/launchctl","bootout",self.target).returncode==0 or
                    self._loaded()[1] is None,"fixture bootout failed")
            break
        else:
            raise RuntimeError("fixture PID did not stabilize")
        deadline=time.monotonic()+25
        while time.monotonic()<deadline:
            if self.stopped():return
            time.sleep(.2)
        raise RuntimeError("fixture worker did not exit")

    def stopped(self):
        if self._loaded()[1] is not None:return False
        if any(self._same_process(pid) for pid in self.processes):return False
        # Dedicated disposable account must not have any remaining Node child.
        return all(command("/usr/bin/pgrep",flag,str(self.uid),".*").returncode==1
                   for flag in ("-U","-u"))
