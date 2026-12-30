"""Test-only production-shaped adapter. No standalone entrypoint or real installer."""
import hashlib, json, os, pathlib, plistlib, re, select, shutil, stat, subprocess, sys, time
P=pathlib.Path
SOURCE_PINS = {"authority.mjs":"a071b6d14ee59b98e5c07eb015da535217696ee8a06fc7a292195eceabd5987e","checkpoint.mjs":"60fbddd0c15da209768e7b06ba7d5c22bd687c3526c6182bebdc5a4ad083099a","entry.mjs":"806e4cc4d91a22495d5431e1fb439d022ee2b59845c65b5316e36ec90c183123","gate.py":"7d93281168582b6d37d9dc73a3e43be7c9e9b8f88a6f27ea14590752c408b94d","guarded.mjs":"066914ac780c5bedce956df5f9523ccd70dc0410f2d73b2994fb9c645b5b3fc6","host_manager.py":"1839f5d01bc1f82403fd209fac01ffc498908ea4e1254b396b4b73cdf5c2f8ef","host_probe.mjs":"bcc416fa1f96f193c86764335f0dc7b1b795bb0da9ca90c9df8f4760ab2bdcfb","installed.py":"18d42c2e366d7fd44df3c7110efadbf7d0dd5cc8d7e1b4aac04d3cacf0e03d6a","manager.py":"85a5031789e07af4e14df77f71cc79c4f52d1b0e5f24e9c5a540b93083e5f0d7","production.py":"8b0c4f15ea3c3b526b46eec46ced587d6cc1c97c1a449abe8adf2a8516feb5cd","release.py":"2dc4988ad50155f98fa9259b153439b695d655d4b6903a6ef5a46d824300e241","remote-consent-check.mjs":"9332938db96ecae109fe47f8cfccc83974d17c94e61e5193d6c2bfa7a7db6e0f","selector.py":"47988a4b1f6da4b568e68cdc314318156a8890ab1d96dbb38dcf2af253e89de5","supervisor.py":"023046668113beae1254d695fd8fb78894e24f6fec35527d78eded5aedb8b113","supervisor_job.py":"ac2df34906f3f58a9e4659544236a583f127cc6f2a38ea450028ed1329a804e9","update.py":"db5125e57bc7ea05c3282d8b50ed1899d9ab86dc9869c2739d064c60290238e3"}
def need(v,m):
    if not v: raise RuntimeError(m)
def digest(b):return hashlib.sha256(b).hexdigest()
def canonical(o):return json.dumps(o,sort_keys=True,separators=(',',':'),ensure_ascii=False).encode()
def put(p,b,gid=0,mode=0o440):
    p.write_bytes(b if isinstance(b,bytes) else b.encode());os.chown(p,0,gid);p.chmod(mode)
def folder(p,gid=0,mode=0o750):
    p.mkdir();os.chown(p,0,gid);p.chmod(mode)
    st=p.lstat();need(stat.S_ISDIR(st.st_mode) and (st.st_uid,st.st_gid,stat.S_IMODE(st.st_mode))==(0,gid,mode),"fixture directory seal failed")
def seal_link(path,gid,mode=0o550):
    target=os.readlink(path)
    os.lchown(path,0,gid);os.lchmod(path,mode)
    st=path.lstat()
    need(stat.S_ISLNK(st.st_mode) and (st.st_uid,st.st_gid,stat.S_IMODE(st.st_mode))==(0,gid,mode)
         and os.readlink(path)==target,"fixture link seal failed")
def checked_sub(s,old,new):
    need(old in s,"production source no longer matches mapped fixture");return s.replace(old,new)
def until(fn,timeout=50):
    end=time.monotonic()+timeout
    while time.monotonic()<end:
        v=fn()
        if v:return v
        time.sleep(.2)
    raise RuntimeError("production-shaped fixture wait timed out")
def cleanup_verified(root,uid,command):
    # This is a refusal-only test. 113 is confirmed absent; pgrep 1 is no match.
    # Check both real and effective UID on *all* commands, not merely Node.
    need(root.parent==P("/private/var/tmp") and
         re.fullmatch(r"muffly-system-integration-[a-f0-9]{32}",root.name) and
         type(uid) is int and 400<=uid<500,"invalid fixture cleanup context")
    ident=root.name.rsplit("-",1)[1]
    labels=("local.muffly.prodshape."+ident,"local.muffly.prodshape."+ident+".supervisor",
            "local.muffly.vm-integration."+ident)
    checks=[command("/bin/launchctl","print","system/"+label).returncode==113 for label in labels]
    checks += [command("/usr/bin/pgrep",flag,str(uid),".*").returncode==1 for flag in ("-U","-u")]
    need(all(checks),"cleanup unconfirmed; preserve scratch and account, destroy disposable VM")
    return True
def destroy_fixture(root,uid,command,remove_account):
    # Root wrapper must call this instead of unconditional rmtree/account removal.
    # No cleanup is attempted when labels/processes cannot be confirmed absent.
    need(os.geteuid()==0 and root.lstat().st_uid==0 and not root.is_symlink(),
         "sealed authorized fixture cleanup required")
    cleanup_verified(root,uid,command)
    shutil.rmtree(root)
    remove_account()

def worker_kernel_groups_valid(uid,actual,allowed):
    # Kernel group vector must include actual effective GID and contain only
    # the root-measured restricted account directory memberships.
    return (type(uid) is int and 400<=uid<500 and uid in actual and uid in allowed
            and actual<=allowed and not allowed&{0,20,80}
            and not any(400<=g<500 and g!=uid for g in allowed))

# This exact fixture-only helper runs as an inherited child of the actual
# launchd Node worker. No subprocess user/group/extra_groups arguments.
WORKER_CREDENTIAL_HELPER = r'''import ctypes, errno, json, os, sys
from pathlib import Path
UID = %d
ALLOWED = %r
OWN = %r
OTHER = %r
def need(ok):
    if not ok: raise RuntimeError("fixture launchd credentials rejected")
need(sys.platform=="darwin" and sys.flags.isolated and sys.flags.no_site and
     len(sys.argv)==2 and sys.argv[1].isdigit() and int(sys.argv[1])==os.getppid())
pid=int(sys.argv[1])
need(os.getuid()==os.geteuid()==os.getgid()==os.getegid()==UID and 400<=UID<500)
# Darwin Python os.getgroups() is the extended directory-membership view,
# not the actual inherited process credential. Read unversioned XNU ABI.
f=ctypes.CDLL("/usr/lib/libSystem.B.dylib",use_errno=True).getgroups
f.argtypes=[ctypes.c_int,ctypes.POINTER(ctypes.c_uint32)]
f.restype=ctypes.c_int
buf=(ctypes.c_uint32*64)()
n=f(len(buf),buf)
need(1<=n<=len(buf))
groups=set(buf[:n])
need(UID in groups and UID in ALLOWED and groups<=set(ALLOWED) and not set(ALLOWED)&{0,20,80}
     and not any(400<=g<500 and g!=UID for g in ALLOWED))
# These are root-owned, read-only synthetic controls in fixed fixture CODE.
# O_NOFOLLOW forbids any alias, no mutation attempt or outside path.
def read(p):
    fd=os.open(p,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    try:return os.read(fd,64)
    finally:os.close(fd)
need(read(OWN)==b"fixture-own-group")
try:read(OTHER)
except OSError as e:need(e.errno in (errno.EACCES,errno.EPERM))
else:raise RuntimeError("fixture other-group access was not denied")
sys.stdout.write(json.dumps({"pid":pid,"uid":UID,"gid":UID,"groups":sorted(groups),
                            "ownReadable":True,"otherDenied":True},separators=(",",":")))
'''

PROTECTED_PYTHON_SOURCE=P("/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9")
def python_tree_inventories(root):
    # Two distinct contracts: #241 root/exec-bit manifest and operational
    # RootHost descendant path, link/dir marker and plain file SHA manifest.
    st=root.lstat()
    need(root.resolve(strict=True)==root and stat.S_ISDIR(st.st_mode) and st.st_uid==0 and not st.st_mode&0o022,
         "unsafe Python runtime root")
    first={};production={};acl_paths=[]
    for p in sorted([root,*root.rglob("*")]):
        st=p.lstat()
        need(st.st_uid==0,"unexpected Python file owner")
        if stat.S_ISLNK(st.st_mode):
            link=os.readlink(p)
            need(not os.path.isabs(link) and root in p.resolve(strict=True).parents,"unsafe Python link")
            value=first_value="->"+link
        elif stat.S_ISDIR(st.st_mode):
            acl_paths.append(p)
            need(not st.st_mode&0o022,"writable Python directory");value=first_value="/"
        else:
            acl_paths.append(p)
            need(stat.S_ISREG(st.st_mode) and st.st_nlink==1 and not st.st_mode&0o022 and st.st_size<=64*1024*1024,
                 "unsafe Python file")
            value=digest(p.read_bytes())
            first_value=[value,bool(st.st_mode&0o111)]
        rel=str(p.relative_to(root));first[rel]=first_value
        if p!=root:production[rel]=value
    for off in range(0,len(acl_paths),80):
        batch=acl_paths[off:off+80]
        r=subprocess.run(["/bin/ls","-lde",*map(str,batch)],
                         env={"PATH":"/usr/bin:/bin","HOME":"/var/empty"},stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL,timeout=30)
        lines=r.stdout.splitlines()
        need(r.returncode==0 and len(lines)==len(batch) and all(line.split() and b"+" not in line.split()[0] for line in lines),
             "unexpected Python runtime ACL")
    inherited=digest(json.dumps(first,sort_keys=True,separators=(",",":")).encode())
    return inherited,digest(canonical(production))

def seal_fixture_python(root,source,dest,expected):
    # The caller supplies the independently approved first-fixture runtime
    # inventory, never a checksum freshly computed from an untrusted input.
    need(os.geteuid()==0 and re.fullmatch(r"[a-f0-9]{64}",expected) and
         (source==PROTECTED_PYTHON_SOURCE or source==root/"python") and
         source.resolve(strict=True)==source and not dest.exists(),"unexpected Python source")
    for p in (source,*source.parents):
        if root in source.parents and p==root:break
        st=p.lstat()
        need(stat.S_ISDIR(st.st_mode) and st.st_uid==0 and not st.st_mode&0o022,
             "unsafe Python source ancestor")
        acl=subprocess.run(["/bin/ls","-lde",str(p)],env={"PATH":"/usr/bin:/bin","HOME":"/var/empty"},
                           stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=10)
        need(acl.returncode==0 and len(acl.stdout.splitlines())==1 and b"+" not in acl.stdout.split()[0],
             "unexpected Python source ancestor ACL")
    def signature(path):
        for binary in (path/"bin/python3.9",path/"Python3"):
            st=binary.lstat()
            need(stat.S_ISREG(st.st_mode) and st.st_uid==0 and st.st_mode&0o111,"invalid direct Python binary")
            r=subprocess.run(["/usr/bin/codesign","--verify","--strict","-R=anchor apple",str(binary)],
                             env={"PATH":"/usr/bin:/bin","HOME":"/var/empty"},stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=30)
            need(r.returncode==0,"Apple Python code signature failed")
    inherited,pin=python_tree_inventories(source)
    need(inherited==expected,"approved #241 Python inventory differs")
    signature(source)
    shutil.copytree(source,dest,symlinks=True)
    for p in [dest,*dest.rglob("*")]:
        st=p.lstat()
        if stat.S_ISLNK(st.st_mode):
            seal_link(p,0,0o555)
            need(dest in p.resolve(strict=True).parents,"copied Python link escaped")
        else:
            need(stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode),"unexpected copied Python type")
            os.chown(p,0,0);p.chmod(0o555 if stat.S_ISDIR(st.st_mode) or st.st_mode&0o111 else 0o444)
    need(python_tree_inventories(dest)==(expected,pin) and python_tree_inventories(source)==(expected,pin),
         "Python runtime changed during copy")
    signature(dest)
    return pin

def bounded_worker_diagnostic(path,uid):
    # Disposable Fake worker only. The fixed log resides outside immutable
    # CODE under root-owned scratch. No controller read or arbitrary path.
    try:
        fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
        with os.fdopen(fd,"rb") as f:
            st=os.fstat(f.fileno())
            need(stat.S_ISREG(st.st_mode) and st.st_uid==0 and st.st_gid==uid and
                 st.st_nlink==1 and stat.S_IMODE(st.st_mode)==0o660,"unsealed fixture log")
            f.seek(max(0,st.st_size-4096))
            text=f.read(4096).decode("utf8","replace")
        # Only bounded error summaries, not stack traces, keys or arbitrary
        # fixture output. Long tokens/control characters are scrubbed.
        errors=[]
        for line in text.splitlines():
            if not re.match(r"^(?:[A-Za-z]*Error|Error|AssertionError|SyntaxError): ",line):continue
            cleaned=re.sub(r"[^ -~]","?",line)
            cleaned=re.sub(r"[A-Za-z0-9_+/=-]{24,}","[redacted]",cleaned)
            errors.append(cleaned[:192])
        if errors:print("Synthetic worker stderr error:", " | ".join(errors[-3:]),flush=True)
        else:print("Synthetic worker stderr: no bounded error summary",flush=True)
    except (OSError,ValueError,RuntimeError):
        print("Synthetic worker stderr unavailable",flush=True)

def bounded_launchd_log(label):
    need(re.fullmatch(r"local\.muffly\.prodshape\.[a-f0-9]{32}(?:\.supervisor)?",label),
         "unknown synthetic diagnostic label")
    try:
        r=subprocess.run(["/usr/bin/log","show","--last","3m","--style","compact","--predicate",
                         'process == "launchd" AND eventMessage CONTAINS[c] "'+label+'"'],
                         stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=20,
                         env={"PATH":"/usr/bin:/bin","HOME":"/var/empty"})
        for line in [x for x in r.stdout[-8192:].decode(errors="replace").splitlines()
                     if label in x][-10:]:
            line=re.sub(r"[A-Fa-f0-9]{32,}","[synthetic id]",line)
            print("Synthetic shape launchd log:","".join(c if c.isprintable() else " " for c in line)[:320],flush=True)
        print("Synthetic shape launchd log rc:",r.returncode,flush=True)
    except (OSError,subprocess.SubprocessError):
        print("Synthetic shape launchd log unavailable",flush=True)

def rehearse(root, runtime_source, node_source, source, uid, vm_gate, python_source, python_inventory):
    # Must be called only by the independently sealed #239 hosted driver
    # after packet source verification and before any synthetic job startup.
    need(vm_gate()==uid and os.geteuid()==0 and
         root.parent==P("/private/var/tmp") and
         re.fullmatch(r"muffly-system-integration-[a-f0-9]{32}",root.name),"gated hosted fixture required")
    st=root.lstat();need(st.st_uid==0 and stat.S_IMODE(st.st_mode)==0o750,"unsealed fixture root")
    need(root in runtime_source.resolve(strict=True).parents and root in node_source.resolve(strict=True).parents and
         runtime_source.lstat().st_uid==0 and node_source.lstat().st_uid==0 and
         digest(node_source.read_bytes())=="ba7073582822078d8c90bca3facacc46690bc5366fab4b815aeef9148cd6e854",
         "fixture runtime outside sealed scratch")
    need(source.lstat().st_uid==0 and not source.lstat().st_mode & 0o022,
         "production source packet not root sealed")
    for n in SOURCE_PINS:
        src=source/n;st=src.lstat()
        need(stat.S_ISREG(st.st_mode) and st.st_uid==0 and st.st_nlink==1 and not st.st_mode & 0o022 and st.st_size<512*1024,"unsealed production source")
    raw={n:(source/n).read_bytes() for n in SOURCE_PINS}
    need(all(digest(b)==SOURCE_PINS[n] for n,b in raw.items()),"production source pin drift")
    base=root/"production-shape";folder(base,uid)
    code=base/"MufflyLighting";admin=base/"MufflyLightingUpdater"
    control=base/"control";jobs=base/"jobs";state=control/"controller"
    for p in (code,admin,control,jobs):folder(p,uid)
    python_home=admin/"python"
    python_pin=seal_fixture_python(root,python_source,python_home,python_inventory)
    python=python_home/"bin/python3.9"
    folder(code/"app",uid);folder(code/"bin",uid);folder(admin/"versions",uid,0o550)
    folder(state,uid);os.chown(state,uid,uid);state.chmod(0o700)
    data=state/"lighting";folder(data,uid);os.chown(data,uid,uid);data.chmod(0o700)
    runtime=admin/"runtime";shutil.copytree(runtime_source,runtime,symlinks=True)
    # Runtime input is the independently verified #239 fixture-only package.
    # It may be root sealed but copytree preserves source modes, which are
    # normalized before any worker executes. No real Matter implementation.
    (runtime/"matter.js").write_text('throw Error("No hardware in disposable rehearsal");\n')
    for p in [runtime,*runtime.rglob("*")]:
        if not p.is_symlink():
            os.chown(p,0,uid);p.chmod(0o550 if p.is_dir() or p.parent==runtime/".local" else 0o440)
        else:
            need(runtime.resolve() in p.resolve(strict=True).parents,"unsafe runtime link")
            seal_link(p,uid)
    shutil.copytree(runtime,code/"app",symlinks=True,dirs_exist_ok=True)
    for p in [code/"app",*(code/"app").rglob("*")]:
        if not p.is_symlink():
            os.chown(p,0,uid);p.chmod(0o550 if p.is_dir() or p.parent==code/"app/.local" else 0o440)
        else:
            need(code/"app" in p.resolve(strict=True).parents,"unsafe CODE app link")
            seal_link(p,uid)
    shutil.copyfile(node_source,code/"bin/node");os.chown(code/"bin/node",0,uid);(code/"bin/node").chmod(0o550)
    ident=root.name.rsplit("-",1)[1];label="local.muffly.prodshape."+ident;sup=label+".supervisor"
    job=jobs/(label+".plist");sj=jobs/(sup+".plist")
    worker_stderr=base/"worker.stderr"
    put(worker_stderr,b"",uid,0o660)  # launchd opens stderr O_RDWR; fixed root-owned, fixture group only
    st=worker_stderr.lstat();need(stat.S_ISREG(st.st_mode) and st.st_uid==0 and st.st_gid==uid
                                and st.st_nlink==1 and stat.S_IMODE(st.st_mode)==0o660,"unsealed synthetic stderr")

    for n in (label,sup):
        p=subprocess.run(["/bin/launchctl","print","system/"+n],capture_output=True)
        need(p.returncode==113,"fixture label already loaded")
    fixed="actions.js authorize.js botan.js checkpoints.js code.js files.js inspect.js known-key.js local-route.js matter.js operator.js package.json pairing.js pnpm-lock.yaml run.js schedule.js serve.js transport.js".split()
    files=fixed+["observations.js","scheduler.js"]
    hashes={n:digest((runtime/n).read_bytes()) for n in files}
    baseline=digest(canonical(hashes));fixedpin=digest(canonical({n:hashes[n] for n in fixed}))
    # Synthetic manual operator shim: deliberately does not simulate real
    # operator consent. This fixture has no actuator or private information.
    old=("""from pathlib import Path
import stat
STATE=Path(%r)
APP_ENV={"PATH":"/usr/bin:/bin","HOME":str(STATE),"MINI_CONTROLLER":str(STATE),"TOKIO_WORKER_THREADS":"2"}
def vault():pass
def quiet():pass
def private_tree(root,uid):
    for p in [root,*root.rglob("*")]:
        s=p.lstat()
        assert s.st_uid==uid and not s.st_mode&0o077 and (stat.S_ISDIR(s.st_mode) or (stat.S_ISREG(s.st_mode) and s.st_nlink==1))
def inventory(root,uid):
    private_tree(root,uid)
    return tuple(sorted((str(p.relative_to(root)),p.lstat().st_size,p.lstat().st_mtime_ns) for p in [root,*root.rglob("*")]))
def confirm(phrase):
    assert phrase=="ENABLE REMOTE 2", "synthetic fixture consent mismatch"
def svc(*a):return b'No unresolved write'
"""%str(state)).encode()
    managerpin=digest(old)
    put(admin/"manual-operator.py",old)
    # Fake wrappers preserve the exact operational argv/environment and use
    # fixed loader entry. Locked and enabled both exist; no Matter import.
    wrapper="""import { run } from './run.js';
import { Fake } from %s;
import { trusted } from %s;
import { replace } from %s;
import { execFileSync } from 'node:child_process';
const dir=%s, device=new Fake();
const expectedUid=%d;
if(process.getuid()!==expectedUid||process.geteuid()!==expectedUid||process.getgid()!==expectedUid||process.getegid()!==expectedUid)
 throw Error('fixture launchd worker identity mismatch');
const proof=JSON.parse(execFileSync(%s,['-ISB',%s,String(process.pid)],{env:{PATH:'/usr/bin:/bin'},timeout:5000,maxBuffer:1024,encoding:'utf8',stdio:['ignore','pipe','ignore']}));
if(proof.pid!==process.pid||proof.uid!==expectedUid||proof.gid!==expectedUid||proof.ownReadable!==true||proof.otherDenied!==true)throw Error('fixture inherited credentials unproved');
replace(dir+'/worker-credential-proof.json',proof);

device.controlEnabled=%s; device.close=async()=>{};
await run({dir,handoff:dir,device,loopback:true,relay:false,port:47581,allowed:id=>trusted(dir).includes(id)});
"""
    for n,enabled in (("serve.js",False),("controlled.mjs",True)):
        put(code/"app"/n,wrapper%(json.dumps(str(runtime/"fake.js")),json.dumps(str(runtime/"authorize.js")),json.dumps(str(runtime/"files.js")),json.dumps(str(data)),uid,json.dumps(str(python)),json.dumps(str(code/"worker-credentials.py")),str(enabled).lower()),uid)
    put(code/"app/package.json",(runtime/"package.json").read_bytes(),uid)
    def plist(enabled):
        a=[str(code/"bin/node"),str(code/"app"/("controlled.mjs" if enabled else "serve.js"))]
        if not enabled:a+=["serve","--relay"]
        return plistlib.dumps(dict(Label=label,ProgramArguments=a,UserName="_mufflyrehearsal",GroupName="_mufflyrehearsal",KeepAlive=True,RunAtLoad=True,ThrottleInterval=2,ExitTimeOut=5,Umask=0o077,WorkingDirectory=str(state),EnvironmentVariables={"HOME":str(state),"MINI_CONTROLLER":str(state)},StandardOutPath="/dev/null",StandardErrorPath=str(worker_stderr)))
    locked,enabled=plist(False),plist(True)
    put(code/job.name,locked)
    supervisor_plist=plistlib.dumps(dict(Label=sup,ProgramArguments=[str(python),"-ISB",str(admin/"supervisor_job.py")],KeepAlive=True,RunAtLoad=True,ThrottleInterval=2,ExitTimeOut=5,WorkingDirectory="/private/var/empty",Umask=0o077,StandardOutPath="/dev/null",StandardErrorPath="/dev/null"))
    for raw_plist in (locked,enabled,supervisor_plist):
        lint=subprocess.run(["/usr/bin/plutil","-lint","-"],input=raw_plist,
                            stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=10,
                            env={"PATH":"/usr/bin:/bin","HOME":"/var/empty"})
        need(lint.returncode==0,"invalid synthetic launchd plist")
    put(admin/"supervisor-job.plist",supervisor_plist,0,0o400)
    mapping={
        "/Library/Application Support/MufflyLightingUpdater":str(admin),
        "/Library/Application Support/MufflyLighting":str(code),
        "/Library/LaunchDaemons/com.muffly.lighting.plist":str(job),
        "/Library/LaunchDaemons":str(jobs),
        "/private/var/db/muffly-lighting":str(control),
        "com.muffly.lighting.supervisor":sup,"com.muffly.lighting":label,
        "_mufflylighting":"_mufflyrehearsal", "_mufflyupdate":"_mufflytestverify",
        "d860c94061abe0bb23fa24b8d0f091547415d8ba0b1e48945045345d143dee49":managerpin,
        "77c3f64809664b72fe7c84bea955a5da67e9bd613b1c2d5f97371834184fb9e6":baseline,
        "f8c8b24a51ab0eb93e0b748eb5d93671d71f82d2112bd5a136782a1937d782ed":fixedpin,
        "6679031929002e7e7e40b5ee14e0a7974bb471a2e171348cf4384255e507c778":python_pin,
        "56c575388244e2e008968de37baa985c7d1708bd2ae10b6ab5403bc52ecb93ab":digest(locked),
        "832dc36e81d0264d920cc3615bc06aba85660cf71c06f7824c8b6d901b357ccf":digest(enabled),
        "0deae63fda95ff085bb1dc2d9ca8528901be042cce4bc7785096819d089cc2f7":digest((code/"app/serve.js").read_bytes()),
        "2c34c195cdf57fb896400dcc3277250f9c1b9ae0e42438b3eb941cd399c43f43":digest((code/"app/controlled.mjs").read_bytes()),
    }
    def transform(n):
        s=raw[n].decode()
        for old,new in mapping.items():s=s.replace(old,new)
        if n=="release.py":
            # Only in ephemeral fixture copy, not the production recipe.
            s=checked_sub(s,"PROVISIONAL = True","PROVISIONAL = False")
        if n=="entry.mjs":
            for old,new in (("options.loopback === false","options.loopback === true"),("options.device.mode === \"matter\"","options.device.mode === \"fixture\""),("options.relay === true","options.relay === false")):
                s=checked_sub(s,old,new)
        if n=="host_probe.mjs":s=checked_sub(s,'ep.mode === "matter"','ep.mode === "fixture"')
        return s
    for n in raw:
        if n=="entry.mjs":p=code/"app/run.js"
        elif n in ("authority.mjs","guarded.mjs"):p=code/"app"/n
        elif n=="host_manager.py":p=control/"manage.py"
        else:p=admin/n
        put(p,transform(n),uid)
    put(code/"checkpoint.mjs",raw["checkpoint.mjs"],uid)
    # Node runtime already fixture-pinned. Create synthetic grants only as
    # service account; root probes return bounded metadata, not keys.
    seed=runtime/"seed-fixture.mjs"
    put(seed,"""import { SecretKey } from '@number0/iroh';import { update } from './authorize.js';import { replace } from './files.js';import { join, dirname } from 'node:path';import { Checkpoints } from './checkpoints.js';
const dir=process.argv[2];
for(let i=0;i<2;i++){const key=SecretKey.generate();update(dir,'trust',key.public().toString());if(i===0)replace(join(dir,'fixture-phone.json'),Buffer.from(key.toBytes()).toString('hex'));}
replace(join(dir,'identity.json'),Buffer.from(SecretKey.generate().toBytes()).toString('hex'));
replace(join(dirname(dir),'rooms.json'),Object.fromEntries(['office','living-room','bedroom-1','bedroom-2'].map((id,i)=>[id,{peer:'synthetic-'+i}])));
new Checkpoints(dir);

""",uid)
    queued=runtime/"queued-fixture.mjs"
    put(queued,"""import { EndpointTicket, SecretKey } from '@number0/iroh';
import { bind, ALPN } from './transport.js';
import { readPrivate } from './files.js';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
const [dir,admin]=process.argv.slice(2);
const load=(n)=>JSON.parse(readPrivate(join(dir,n)));
const phone=await bind({secret:SecretKey.fromBytes(Buffer.from(load('fixture-phone.json'),'hex'))});
try{
 const ep=load('endpoint.json'), addr=EndpointTicket.fromString(ep.ticket).endpointAddr();
 if(addr.relayUrl()||!addr.directAddresses().every(a=>/^(127\\.0\\.0\\.1|\\[::1\\]):[0-9]+$/.test(a)))throw Error('nonloopback');
 const conn=await phone.connect(addr,ALPN);
 async function rpc(req){
  const stream=await conn.openBi();
  await stream.send.writeAll(Buffer.from(JSON.stringify(req)));await stream.send.finish();
  return JSON.parse(Buffer.from(await stream.recv.readToEnd(65536)).toString());
 }
 function checkedState(reply,id){
  const state=reply?.state;
  if(reply?.ok!==true||reply.id!==id||state?.mode!=='fixture'||state.controlEnabled!==true||
     state.recovery||!Number.isSafeInteger(state.revision)||state.revision<0||
     !Array.isArray(state.rooms)||!state.rooms.some(r=>r.id==='office')||
     !Array.isArray(state.lights)||!state.lights.some(r=>r.id==='office'))throw Error('invalid OPEN state');
  return state;
 }
 const query=async()=>checkedState(await rpc({v:1,op:'getState',id:'check'}),'check');
 const baseline=await query();
 function action(id,state){return {v:1,op:'setLights',id,revision:state.revision,roomIds:['office'],brightness:41}}
 // Positive control: identical request shape, actual observed revision, real
 // authenticated OPEN path. Await the persisted receipt AND settled Fake
 // action before starting the second mutation. No invalid/conflict ambiguity.
 const control=action('open-fixture-control',baseline);
 const accepted=checkedState(await rpc(control),control.id);
 if(accepted.revision!==baseline.revision+1)throw Error('OPEN mutation did not advance revision');
 const settledBy=Date.now()+12000;
 let current;
 while(true){
  current=await query();
  if(current.revision!==accepted.revision)throw Error('unexpected concurrent write');
  const office=current.lights.find(r=>r.id==='office');
  if(office.action?.id===control.id&&office.action.status==='completed')break;
  if(Date.now()>settledBy)throw Error('OPEN control did not settle');
  await wait(100);
 }
 const before=load('schedule.json');
 if(before.revision!==current.revision||!before.receipts?.some(r=>r.id===control.id&&!r.uncertain))throw Error('missing settled OPEN receipt');
 const queued=action('queued-fixture',current);
 const stream=await conn.openBi();await stream.send.writeAll(Buffer.from(JSON.stringify(queued)));
 process.stdout.write('ready\\n');
 const end=Date.now()+15000;
 while(JSON.parse(readFileSync(join(admin,'admission.json'))).phase!=='drain'){if(Date.now()>end)throw Error('no fence');await wait(10)}
 let response;
 try{await stream.send.finish();response=JSON.parse(Buffer.from(await stream.recv.readToEnd(65536)).toString())}catch{}
 if(response?.ok===true)throw Error('late accepted mutation response');
 const after=load('schedule.json');
 if(after.revision!==current.revision||!after.receipts?.some(r=>r.id===control.id&&!r.uncertain)||
    after.receipts.some(r=>r.id===queued.id))throw Error('late or lost receipt');
 process.stdout.write('fenced\\n');
}finally{await phone.close()}
""",uid)
    # Load actual mapped production helpers as root from sealed fixture only.
    # Use a separate process from #239 to avoid import cache aliasing.
    for key in ("production","installed","release","supervisor","update"):
        need(key not in sys.modules,"production shape needs fresh process")
    sys.path.insert(0,str(admin))
    from production import measure_tree,RootHost,RootPublisher,operator,restricted_memberships
    need(restricted_memberships("_mufflyrehearsal",uid),"fixture identity has unexpected inherited or direct membership")
    import pwd
    account=pwd.getpwnam("_mufflyrehearsal")
    allowed_groups=set(os.getgrouplist(account.pw_name,uid))
    need(worker_kernel_groups_valid(uid,{uid},allowed_groups),"invalid fixture kernel group expectation")
    own=code/"credential-own-group";other=code/"credential-other-group"
    put(own,b"fixture-own-group",uid,0o040)
    put(other,b"fixture-other-group",0,0o040)
    put(code/"worker-credentials.py",WORKER_CREDENTIAL_HELPER%(uid,sorted(allowed_groups),str(own),str(other)),uid)
    proof_reader=runtime/"read-worker-credential-proof.mjs"
    put(proof_reader,"""import { readPrivate } from './files.js';import { join } from 'node:path';
const [dir,pid]=process.argv.slice(2), report=JSON.parse(readPrivate(join(dir,'worker-credential-proof.json')));
if(report.pid!==Number(pid))throw Error('stale fixture worker proof');
process.stdout.write(JSON.stringify(report));
""",uid)
    from update import initial
    from release import BASE,ABI,PIN,REPO_ID
    from supervisor import Supervisor
    put(code/"REVISION",BASE+"\n",uid)
    (admin/"app").symlink_to("runtime")
    seal_link(admin/"app",uid)
    for n,mode in (("generation.lock",0o600),("update.lock",0o600),("trial.lock",0o640)):put(admin/n,b"",uid,mode)
    put(admin/"release-state.json",canonical(initial()),uid,0o640);put(admin/"admission.json",b'{"phase":"stop"}',uid,0o640)
    bp={"manager":control/"manage.py","entry":code/"app/run.js","authority":code/"app/authority.mjs","guarded":code/"app/guarded.mjs","checkpoint":code/"checkpoint.mjs","selector":admin/"selector.py"}
    put(admin/"bootstrap.json",canonical({k:digest(p.read_bytes()) for k,p in bp.items()}),0,0o400)
    inv={"code_inventory":measure_tree(code),"runtime_inventory":measure_tree(runtime),"python_inventory":measure_tree(python_home),"admin_pins":{p.name:digest(p.read_bytes()) for p in admin.iterdir() if p.is_file() and not p.is_symlink() and p.name not in ("generation.lock","update.lock","trial.lock","release-state.json","admission.json")}}
    need(inv["python_inventory"]==python_pin,"mapped Python inventory differs")
    put(admin/"inventory.json",canonical(inv),0,0o400)
    host=RootHost()
    host.service_child(code/"bin/node",seed,str(data))
    def verify_worker_credentials():
        pid=host.managed_pid()
        need(pid and host.worker_ack().get("pid")==pid,"worker proof PID unverified")
        result=json.loads(host.service_child(code/"bin/node",proof_reader,str(data),str(pid),limit=1024))
        need(set(result)=={"pid","uid","gid","groups","ownReadable","otherDenied"} and
             result["pid"]==pid and result["uid"]==result["gid"]==uid and
             type(result["groups"]) is list and all(type(g) is int for g in result["groups"]) and
             worker_kernel_groups_valid(uid,set(result["groups"]),allowed_groups) and
             result["ownReadable"] is True and result["otherDenied"] is True and host.managed_pid()==pid,
             "actual launchd worker inherited credentials unverified")
        return pid
    def manager(op):
        r=host.command(str(python),"-ISB",control/"manage.py",op,timeout=80)
        need(r.returncode==0,"mapped actual manager failed: "+op)
    def sup_pid():
        r=host.command("/bin/launchctl","print","system/"+sup)
        if r.returncode==113:return None
        need(r.returncode==0,"supervisor launchctl print failed")
        p=re.search(rb"(?m)^\s*pid = ([1-9][0-9]*)$",r.stdout)
        return int(p[1]) if p else 0
    try:
        manager("enable")
        sp=until(sup_pid);wp=until(host.managed_pid);identity=host.verified_identity()
        need(host.worker_ack().get("phase")=="open","worker not open")
        need(verify_worker_credentials()==wp,"worker credential proof changed")
        print("PASS actual launchd worker inherited kernel UID/GID/groups and read-only group controls",flush=True)
        print("PASS mapped actual manager, worker, and supervisor system jobs",flush=True)
        print("OBSERVATION first publisher poll already recorded:",(admin/"last-poll.json").exists(),flush=True)
        # Supervisor disappearance while stable locally approved OPEN. The
        # worker may stay usable; no new generation is created. KeepAlive
        # should recover supervisor without replacing the established worker.
        need(host.command("/bin/launchctl","kill","SIGKILL","system/"+sup).returncode==0,"supervisor crash injection failed")
        new=until(lambda:(p:=sup_pid()) and p!=sp and p)
        need(new!=sp and host.managed_pid()==wp and host.verified_identity()==identity,"stable worker changed unexpectedly")
        need(verify_worker_credentials()==wp,"stable worker credential proof changed")
        def poll_result():
            try:return json.loads((admin/"last-poll.json").read_bytes()).get("result")
            except (OSError,ValueError):return None
        until(lambda:poll_result()=="current")
        print("PASS supervisor KeepAlive restart with stable authorized open worker and actual publisher poll",flush=True)
        # Recover a precise durable crash point: actual RootPublisher stages
        # candidate, persists pending, selects it; no live trial POSIX lease.
        # Stop supervisor to make the injection deterministic. Root does not
        # modify worker private data. Actual launch job handles recovery.
        need(host.command("/bin/launchctl","bootout","system/"+sup,timeout=35).returncode==0,"pause fixture supervisor failed")
        approved=operator(host).approval()
        publisher=RootPublisher(host,Supervisor(operator(host),approved))
        sha="9"*40
        changes={n:(runtime/n).read_text()+"\n// synthetic crash fixture\n" for n in ("observations.js","scheduler.js")}
        layer=dict(abi=ABI,base=BASE,pin=PIN,repo=REPO_ID,sha=sha,serial=1,run=1,files=changes)
        target=publisher.stage(layer)
        candidate_pin=digest(canonical({**hashes,**{k:digest(v.encode()) for k,v in changes.items()}}))
        put(admin/("pin-"+target.removeprefix("versions/")),candidate_pin,0,0o400)
        old=json.loads((admin/"release-state.json").read_bytes())
        publisher.persist(dict(old,high=1,sha=sha,pending=dict(target=target,health=identity,mode="enabled")))
        publisher.select(target)
        need(host.command("/bin/launchctl","bootstrap","system",sj,timeout=20).returncode==0,"recovery supervisor bootstrap failed")
        def recovered():
            j=json.loads((admin/"release-state.json").read_bytes())
            return j["active"]=="runtime" and j["high"]==1 and j["pending"] is None and not j.get("hold") and host.worker_ack().get("phase")=="open" and host.managed_pid()
        until(recovered,140)
        need(host.verified_identity()==identity and os.readlink(admin/"app")=="runtime","recovery identity/pointer differs")
        verify_worker_credentials()
        print("PASS actual supervisor launch-job recovery of injected durable pending checkpoint",flush=True)
        # Real system-domain worker, actual guarded RPC and Supervisor drain.
        # Freeze a complete synthetic phone frame just before FIN; use only
        # bounded stdout handshake from the restricted test UID.
        need(host.command("/bin/launchctl","bootout","system/"+sup,timeout=35).returncode==0,"pause supervisor for queued differential test failed")
        svcport=operator(host);service=Supervisor(svcport,svcport.approval())
        child=subprocess.Popen([code/"bin/node",queued,str(data),str(admin)],cwd="/private/var/empty",env={"PATH":"/usr/bin:/bin","HOME":str(state)},user=uid,group=uid,extra_groups=[],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        try:
            ready,_,_=select.select([child.stdout],[],[],15)
            need(ready and child.stdout.readline(32)==b"ready\n","queued fixture did not reach pre-FIN barrier")
            with service.maintenance(host.managed_pid(),"runtime") as quiet:
                need(quiet,"drain failed to quiesce")
                ready,_,_=select.select([child.stdout],[],[],15)
                need(ready and child.stdout.readline(32)==b"fenced\n" and child.wait(timeout=5)==0,"queued mutation fence not confirmed")
            need(host.worker_ack().get("phase")=="open" and host.verified_identity()==identity,"fresh worker did not reopen after drain")
            verify_worker_credentials()
        finally:
            if child.poll() is None:child.kill();child.wait(timeout=5)
        print("PASS queued synthetic mutation fenced before dispatch across actual launchd worker drain",flush=True)
        # Actual local operator withdrawal while supervisor is absent.
        need(sup_pid() is None,"supervisor still loaded")
        manager("stop")
        need(host.job_absent_and_worker_gone() and sup_pid() is None and not (admin/"generation.json").exists(),"withdrawal incomplete")
        print("PASS actual mapped manager withdrawal with supervisor absent",flush=True)
    except BaseException:
        bounded_worker_diagnostic(worker_stderr,uid)
        bounded_launchd_log(label);bounded_launchd_log(sup)
        raise
    finally:
        manager("stop")
        need(host.job_absent_and_worker_gone() and sup_pid() is None,"fixture cleanup unconfirmed")
        cleanup_verified(root,uid,host.command)
