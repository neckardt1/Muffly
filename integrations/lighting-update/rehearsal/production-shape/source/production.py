"""Fixed host adapter and root-only publisher. No CLI, installer or authority creation."""
from contextlib import contextmanager
import fcntl
import grp
import json
import os
from pathlib import Path
import pwd
import re
import select
import signal
import stat
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from release import PROVISIONAL, ABI, BASE, CHANGE, FIXED, FIXED_PIN, MAX, canonical, decode, digest, need, regular
from update import Publisher, JOURNAL, sync_dir, version, write
from installed import ADMIN, CODE, CONTROL, JOB, BASELINE, Bootstrap, InstalledPort, sealed
from supervisor import OPERATOR, PINS, Supervisor, UnsafeStop

LABEL = "com.muffly.lighting"
TARGET = "system/" + LABEL
STATE = CONTROL / "controller"
ENV = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/empty", "LC_ALL": "C"}
GEN = "generation.json"
PYTHON = ADMIN / "python/bin/python3.9"
PYTHON_INVENTORY = "6679031929002e7e7e40b5ee14e0a7974bb471a2e171348cf4384255e507c778"

def installed_context():
    need(not PROVISIONAL, "provisional composite is not deployable")
    need(os.geteuid() == 0 and sys.platform == "darwin" and sys.flags.isolated
         and sys.flags.no_site and HERE == ADMIN, "independent installed bootstrap required")

def measure_tree(root):
    records = {}
    need(root.resolve(strict=True) == root and stat.S_ISDIR(root.lstat().st_mode)
         and root.lstat().st_uid == 0 and not root.lstat().st_mode & 0o022, "unsafe tree")
    for p in root.rglob("*"):
        st = p.lstat()
        need(st.st_uid == 0, "unexpected file owner")
        if stat.S_ISLNK(st.st_mode):
            need(stat.S_IMODE(st.st_mode) in (0o550,0o555) and
                 not os.path.isabs(os.readlink(p)) and root in p.resolve(strict=True).parents, "unsafe link")
            value = "->" + os.readlink(p)
        elif stat.S_ISDIR(st.st_mode):
            need(not st.st_mode & 0o022, "writable directory")
            value = "/"
        else:
            need(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and not st.st_mode & 0o022, "unsafe file")
            value = digest(p.read_bytes())
        records[str(p.relative_to(root))] = value
    return digest(canonical(records))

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


def verified_uid(name):
    entry = pwd.getpwnam(name)
    need(400 <= entry.pw_uid < 500 and entry.pw_gid == entry.pw_uid
         and entry.pw_shell == "/usr/bin/false", "unexpected service identity")
    return entry.pw_uid

def launchd_pid(installed, result):
    if not installed:
        need(result.returncode == 113, "unconfirmed job absence")
        return None
    need(result.returncode == 0, "launchd unavailable")
    if not re.search(rb"(?m)^\s*state = running$", result.stdout):
        return 0
    ids = re.findall(rb"(?m)^\s*pid = ([1-9][0-9]*)$", result.stdout)
    need(len(ids) == 1, "ambiguous managed PID")
    return int(ids[0])

def process_context(raw, uid, entry):
    # ps displays argv unescaped; the executable and entry are fixed absolute paths.
    command = f"{CODE}/bin/node {CODE}/app/{entry}"
    if entry == "serve.js":
        command += " serve --relay"
    return bool(re.fullmatch(r"\s*" + str(uid) + r"\s+" + re.escape(command) + r"\s*", raw.decode()))

def fixed_loaded_job(raw):
    # Used only for a loaded label without a currently verifiable process.
    # launchctl's concrete system-domain formatting must be rehearsed before activation.
    program = re.escape(str(CODE / "bin/node")).encode()
    path = re.escape(str(JOB)).encode()
    return (
        re.search(rb"(?m)^\s*path = " + path + rb"$", raw) is not None
        and re.search(rb"(?m)^\s*program = " + program + rb"$", raw) is not None
        and b"_mufflylighting" in raw
        and any(str(CODE / "app" / entry).encode() in raw for entry in ("serve.js", "controlled.mjs"))
    )


def bounded_read(child, limit, timeout):
    """Read bounded output from the one newly spawned child, never a device PID."""
    deadline = time.monotonic() + timeout
    output = bytearray()
    while True:
        remaining = deadline - time.monotonic()
        need(remaining > 0, "child timed out")
        ready, _, _ = select.select([child.stdout], [], [], remaining)
        need(bool(ready), "child timed out")
        block = os.read(child.stdout.fileno(), min(65536, limit + 1 - len(output)))
        if not block:
            break
        output.extend(block)
        need(len(output) <= limit, "child output exceeds bound")
    need(child.wait(timeout=max(0.1, deadline - time.monotonic())) == 0, "child failed")
    return bytes(output)


class RootHost:
    def __init__(self, verify=True):
        installed_context()
        self.uid = verified_uid("_mufflylighting")
        self.retired = set()
        if verify:
            self.bootstrap = Bootstrap(**json.loads(sealed(ADMIN / "bootstrap.json", 4096, 0o400)))
            self.inventory = json.loads(sealed(ADMIN / "inventory.json", 262144, 0o400))
            self.check_static()

    def command(self, *args, timeout=5):
        return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              env=ENV, cwd="/private/var/empty", timeout=timeout)

    def check_static(self):
        need(measure_tree(CODE) == self.inventory["code_inventory"], "installed code drift")
        need(measure_tree(ADMIN / "runtime") == self.inventory["runtime_inventory"], "runtime drift")
        need(measure_tree(ADMIN/"python")==self.inventory["python_inventory"]==PYTHON_INVENTORY,
             "sealed Python runtime drift")
        for path, sha in self.inventory["admin_pins"].items():
            need(re.fullmatch("[A-Za-z0-9._-]+", path) and digest(sealed(ADMIN / path, 128*1024*1024)) == sha,
                 "operator code drift")
        # No extended ACLs on ancestors or immutable directories. The sealed bootstrap audits
        # all descendants before publication; any administrator reconfiguration requires review.
        for p in [CODE.parent, CODE, CODE / "app", ADMIN, ADMIN / "runtime", ADMIN / "versions", ADMIN / "python", CONTROL, JOB.parent]:
            st = p.lstat()
            need(stat.S_ISDIR(st.st_mode) and st.st_uid == 0 and not st.st_mode & 0o022, "unsafe parent")
            acl = self.command("/bin/ls", "-lde", str(p))
            need(acl.returncode == 0 and len(acl.stdout.splitlines()) == 1 and b"+" not in acl.stdout.split()[0],
                 "unexpected parent ACL")

    def installation_verified(self):
        # Full hashes are checked once at startup. Static files and ancestors live under the
        # approved root-only tree. Short approval check never scans private controller contents.
        for p in (CODE, CODE / "app", ADMIN, ADMIN / "runtime", ADMIN / "versions", ADMIN/"python"):
            st = p.lstat()
            if st.st_uid != 0 or not stat.S_ISDIR(st.st_mode) or st.st_mode & 0o022:
                return False
        return True

    @contextmanager
    def generation_lock(self):
        with (ADMIN / "generation.lock").open("rb+") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            yield

    def authorized_generation(self):
        g = json.loads(sealed(ADMIN / GEN, 4096, 0o400))
        need(set(g) == {"mode", "epoch"} and g["mode"] in PINS and re.fullmatch("[0-9a-f]{32}", g["epoch"]),
             "no authorized generation")
        return g["mode"], g["epoch"]

    def revoke_generation(self):
        (ADMIN / GEN).unlink(missing_ok=True)
        sync_dir(ADMIN)

    def approved_artifact_pin(self, target):
        if target == "runtime":
            return BASELINE
        need(version(target), "unknown target")
        root = ADMIN / target
        st = root.lstat()
        need(root.resolve(strict=True) == root and st.st_uid == 0 and st.st_gid == self.uid
             and stat.S_ISDIR(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o550,
             "unsafe selected directory")
        need(set(p.name for p in root.iterdir()) == set(FIXED + CHANGE + ["node_modules", ".local"]),
             "unexpected selected runtime inputs")
        for key in ("node_modules", ".local"):
            link = root / key
            info = link.lstat()
            need(stat.S_ISLNK(info.st_mode) and info.st_uid == 0 and info.st_gid == self.uid
                 and stat.S_IMODE(info.st_mode) == 0o550 and os.readlink(link) == str(ADMIN / "runtime" / key), "unsafe selected dependency link")
        name = target.removeprefix("versions/")
        value = sealed(ADMIN / ("pin-" + name), 128, 0o400).decode()
        need(re.fullmatch("[0-9a-f]{64}", value), "no verified release pin")
        return value

    def job_mode(self):
        if not os.path.lexists(JOB):
            return None
        sha = digest(sealed(JOB, 16384, 0o644))
        mode = next((k for k,v in PINS.items() if v[0] == sha), None)
        need(mode is not None, "unknown managed job")
        return mode

    def ps(self, pid):
        need(type(pid) is int and pid > 0, "invalid PID")
        return self.command("/bin/ps", "-ww", "-p", str(pid), "-o", "uid=,command=")

    def pid_raced(self,pid,proc):
        # launchctl and ps are separate observations. Never admit a new
        # unverified PID; only classify a documented absence/change as retry.
        loaded=self.command("/bin/launchctl","print",TARGET)
        need(loaded.returncode in (0,113),"unconfirmed launchd state")
        if loaded.returncode==113:return True
        current=launchd_pid(True,loaded)
        return current!=pid or (proc.returncode==1 and not proc.stdout.strip())

    def managed_pid(self):
        mode=self.job_mode()
        result=self.command("/bin/launchctl","print",TARGET)
        pid=launchd_pid(mode is not None,result)
        if pid:
            p=self.ps(pid)
            if not (p.returncode==0 and process_context(p.stdout,self.uid,
                    "controlled.mjs" if mode=="enabled" else "serve.js")):
                need(self.job_mode()==mode,"managed job consent changed")
                if self.pid_raced(pid,p):return 0
                raise ValueError("wrong stable managed process")
        return pid

    def service_child(self, *args, timeout=8, uid=None, limit=4096):
        who = self.uid if uid is None else uid
        need(who != 0, "privileged child prohibited")
        child=subprocess.Popen(args,env=ENV,cwd="/private/var/empty",user=who,group=who,
                               extra_groups=[],start_new_session=True,stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        try:
            return bounded_read(child,limit,timeout)
        except BaseException:
            # Only signal the newly spawned, still-owned restricted session.
            # If the parent is gone or identity uncertain, leave it alone;
            # verifier admission and stop checks fail closed on remaining UIDs.
            signaled=False
            if child.poll() is None:
                try:
                    p=self.command("/bin/ps","-p",str(child.pid),"-o","uid=")
                    if (p.returncode==0 and p.stdout.strip()==str(who).encode() and
                            os.getpgid(child.pid)==child.pid and os.getsid(child.pid)==child.pid
                            and child.poll() is None):
                        os.killpg(child.pid,signal.SIGKILL);signaled=True
                except (OSError,ValueError,subprocess.SubprocessError):
                    pass
            if signaled:
                try:child.wait(timeout=5)
                except subprocess.TimeoutExpired:pass
            raise
        finally:
            if child.stdout is not None:child.stdout.close()

    def probe(self, op, *args):
        return self.service_child(CODE / "bin/node", ADMIN / "host_probe.mjs", op, *args)

    def worker_ack(self):
        try:
            ack = json.loads(self.probe("ack"))
            return ack if type(ack) is dict and len(ack) <= 9 else {}
        except (OSError, ValueError, subprocess.SubprocessError):
            return {}

    def worker_idle(self):
        try:
            return self.probe("idle") == b"yes"
        except (OSError, ValueError, subprocess.SubprocessError):
            return False

    def verified_identity(self):
        pid = self.managed_pid()
        need(pid, "missing managed worker")
        identity = self.probe("identity", str(pid)).decode()
        need(re.fullmatch("[0-9a-f]{64}", identity) and self.managed_pid() == pid, "stale worker")
        return identity

    def retire_managed_worker(self):
        pid = self.managed_pid()
        if pid:
            self.retired.add(pid)
            result = self.command("/bin/launchctl", "kill", "SIGTERM", TARGET)
            need(result.returncode == 0, "managed restart failed")

    def unload_and_terminate_managed_worker(self):
        # Stop-time evidence is separate from normal admission: the approved
        # plist can have been removed before withdrawal is observed.
        for _ in range(8):
            loaded=self.command("/bin/launchctl","print",TARGET)
            need(loaded.returncode in (0,113),"launchd status unavailable")
            if loaded.returncode==113:break
            pid=launchd_pid(True,loaded)
            if pid:
                proc=self.ps(pid)
                if not (proc.returncode==0 and any(process_context(proc.stdout,self.uid,entry)
                        for entry in ("serve.js","controlled.mjs"))):
                    if self.pid_raced(pid,proc):
                        time.sleep(.1)
                        continue
                    raise ValueError("unidentified stable loaded service")
                self.retired.add(pid)
            else:
                need(fixed_loaded_job(loaded.stdout),"unidentified loaded job in backoff")
            result=self.command("/bin/launchctl","bootout",TARGET,timeout=35)
            need(result.returncode==0 or self.command("/bin/launchctl","print",TARGET).returncode==113,
                 "unconfirmed bootout")
            break
        else:
            raise UnsafeStop("Managed PID did not stabilize; withdrawal remains fenced")
        if os.path.lexists(JOB):
            self.job_mode()  # Refuse removal of an unknown replacement.
            JOB.unlink(missing_ok=True)
            sync_dir(JOB.parent)
        end = time.monotonic() + 25
        while time.monotonic() < end:
            if self.job_absent_and_worker_gone():
                return
            time.sleep(0.2)
        raise UnsafeStop("Cannot establish stopped state")

    def job_absent_and_worker_gone(self):
        if os.path.lexists(JOB) or self.command("/bin/launchctl", "print", TARGET).returncode != 113:
            return False
        # Check every service-owned fixed process. No process PID originates in a worker receipt.
        for pid in list(self.retired):
            result = self.ps(pid)
            if result.returncode == 0 and any(process_context(result.stdout, self.uid, x) for x in ("serve.js", "controlled.mjs")):
                return False
            self.retired.discard(pid)
        # Confirm no other service-owned Node worker survives an interrupted
        # bootout. Do not kill an interactive enrollment or unrelated process.
        return all(self.command("/usr/bin/pgrep", flag, str(self.uid), ".*").returncode == 1
                   for flag in ("-U", "-u"))

    def fetch(self, floor, sha):
        # No configured independent release authority: return no release rather than trust main implicitly.
        if not os.path.lexists(ADMIN / "verifier.json"):
            return b""
        configured = json.loads(sealed(ADMIN / "verifier.json", 256, 0o400))
        uid = verified_uid("_mufflyupdate")
        need(configured == {"uid": uid, "gid": uid} and uid != self.uid
             and restricted_memberships("_mufflyupdate", uid, self.uid), "wrong verifier principal")
        need(all(self.command("/usr/bin/pgrep",flag,str(uid),".*").returncode==1 for flag in ("-U","-u")),
             "Previous verifier children may remain; no release")
        raw = self.service_child(PYTHON, "-ISB", ADMIN / "verify.py", str(floor), sha,
                                 timeout=240, uid=uid, limit=MAX)
        if raw:
            layer = decode(raw)
            name = str(layer["serial"]) + "-" + layer["sha"]
            fixed = {k: digest(sealed(ADMIN / "runtime" / k, MAX)) for k in FIXED}
            need(digest(canonical(fixed)) == FIXED_PIN, "wrong runtime profile")
            expected = digest(canonical({**fixed, **{k: digest(layer["files"][k].encode()) for k in CHANGE}}))
            path = ADMIN / ("pin-" + name)
            if os.path.lexists(path):
                need(sealed(path, 128, 0o400) == expected.encode(), "release pin changed")
            else:
                write(ADMIN, path.name, expected.encode(), 0, 0o400)
        return raw

class RootPublisher(Publisher):
    def __init__(self, host, supervisor):
        installed_context()
        # The generic fixture publisher explicitly denies root; only this fixed
        # adapter can select the sealed installed version store, never CODE/app.
        self.code = self.admin = ADMIN
        self.service, self.fetch, self.gid = supervisor, host.fetch, host.uid

def operator(host):
    return InstalledPort(host.bootstrap, host)
