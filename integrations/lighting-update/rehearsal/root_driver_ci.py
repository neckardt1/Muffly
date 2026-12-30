"""Disposable hosted Apple virtual Mac only. Independent packet and driver pins required."""
import hashlib, io, json, os, pathlib, plistlib, pwd, grp, re, secrets, shutil, stat, subprocess, sys, signal, tarfile, tempfile, time, posixpath
P=pathlib.Path
def need(ok,msg):
    if not ok: raise RuntimeError(msg)
def digest(b):return hashlib.sha256(b).hexdigest()
SOURCE_PINS={'authority.mjs': 'a071b6d14ee59b98e5c07eb015da535217696ee8a06fc7a292195eceabd5987e', 'checkpoint.mjs': '60fbddd0c15da209768e7b06ba7d5c22bd687c3526c6182bebdc5a4ad083099a', 'fake.js': '37ba4e0011e7e94608d90c46f98b3352d04b8fca117efeb6129aaedc56408db3', 'fixture_selector.py': '7bacd7da4ea0bdcff8276957a8895b3ea17be505ba7870985159f95713deaec7', 'gate.py': '7d93281168582b6d37d9dc73a3e43be7c9e9b8f88a6f27ea14590752c408b94d', 'guarded.mjs': '066914ac780c5bedce956df5f9523ccd70dc0410f2d73b2994fb9c645b5b3fc6', 'release.py': '2dc4988ad50155f98fa9259b153439b695d655d4b6903a6ef5a46d824300e241', 'supervisor.py': '023046668113beae1254d695fd8fb78894e24f6fec35527d78eded5aedb8b113', 'system_fixture_probe.mjs': 'c7617a635acc400e2d0a8b65768ba56a99240149840b07922c7b8d1c5ce517da', 'system_fixture_worker.mjs': '2bda6cc2e5d431fde01835a903bc0c9486c1f1552b703c96e85c9c9641825df7', 'system_integration_port.py': 'd4ac2d4df64f2b09ac31f989e1ac0d86dc533a46b941492e0ff6ef0be4ae5050', 'update.py': 'db5125e57bc7ea05c3282d8b50ed1899d9ab86dc9869c2739d064c60290238e3', 'production_shape.py': '05956786e8ed629b1f43f14653e2af3ca982e3b69d98536df4b20b8bb5631d71', 'production-shape-pins.json': '5373c9faf1b04e51b12c85363c67ed6398b7b643dea263290b8ce08ce2623969', 'prodshape_authority.mjs': 'a071b6d14ee59b98e5c07eb015da535217696ee8a06fc7a292195eceabd5987e', 'prodshape_checkpoint.mjs': '60fbddd0c15da209768e7b06ba7d5c22bd687c3526c6182bebdc5a4ad083099a', 'prodshape_entry.mjs': '806e4cc4d91a22495d5431e1fb439d022ee2b59845c65b5316e36ec90c183123', 'prodshape_gate.py': '7d93281168582b6d37d9dc73a3e43be7c9e9b8f88a6f27ea14590752c408b94d', 'prodshape_guarded.mjs': '066914ac780c5bedce956df5f9523ccd70dc0410f2d73b2994fb9c645b5b3fc6', 'prodshape_host_manager.py': '1839f5d01bc1f82403fd209fac01ffc498908ea4e1254b396b4b73cdf5c2f8ef', 'prodshape_host_probe.mjs': 'bcc416fa1f96f193c86764335f0dc7b1b795bb0da9ca90c9df8f4760ab2bdcfb', 'prodshape_installed.py': '18d42c2e366d7fd44df3c7110efadbf7d0dd5cc8d7e1b4aac04d3cacf0e03d6a', 'prodshape_manager.py': '85a5031789e07af4e14df77f71cc79c4f52d1b0e5f24e9c5a540b93083e5f0d7', 'prodshape_production.py': '8b0c4f15ea3c3b526b46eec46ced587d6cc1c97c1a449abe8adf2a8516feb5cd', 'prodshape_release.py': '2dc4988ad50155f98fa9259b153439b695d655d4b6903a6ef5a46d824300e241', 'prodshape_remote-consent-check.mjs': '9332938db96ecae109fe47f8cfccc83974d17c94e61e5193d6c2bfa7a7db6e0f', 'prodshape_selector.py': '47988a4b1f6da4b568e68cdc314318156a8890ab1d96dbb38dcf2af253e89de5', 'prodshape_supervisor.py': '023046668113beae1254d695fd8fb78894e24f6fec35527d78eded5aedb8b113', 'prodshape_supervisor_job.py': 'ac2df34906f3f58a9e4659544236a583f127cc6f2a38ea450028ed1329a804e9', 'prodshape_update.py': 'db5125e57bc7ea05c3282d8b50ed1899d9ab86dc9869c2739d064c60290238e3'}
RUNTIME_PINS={'authorize.js': '36d0f07b8b946f8a3890f8841604f956b75c22e5ad2dc00662fece9b8534e974', 'botan.js': 'f8549f3f70ad9d11a03a3ecf566885abbe26610c8497092627f15f2bd3380d70', 'checkpoints.js': '1ebaa7a39a0164dd759338a44f2e8aec2a11cfcfc66369fe0a541ae46b6a18e6', 'code.js': '05ea0e2f60c0670f8030b89df7fac185db6fb53aaff18a2ee76db84216d33e5d', 'files.js': '6dd4270367cb5d0c5103f53884063dbf379a06e36f314228c9d5e5e84ca8f1e7', 'inspect.js': 'f17d405e650e988b18986aadaf64ac4228d96eed2e05826cc56960be4eba72f8', 'local-route.js': '0d4a24db9bf2e48b4219396e5d8762b380a7a9b58687bc2e8cc8ab73d9448f8b', 'matter.js': '03b71fd7f1dbeb4ab0964f8de360ca4f61d5d1f2d518029b7ab3fc4707cff7cb', 'operator.js': '1790efc9ddd7ddab30d6e8a0b733be1375114551e3542e343b876d5d91d0f91f', 'package.json': '3496541d7a5f1ac2ed177e095982495fa3ee325e538c75ff893f47697ca95cb7', 'pairing.js': '6dbb37189388964f6a9211e5087910303908b569b48b8e2418b1c6fcae8b094a', 'pnpm-lock.yaml': 'f7ebabe5e627dc54841a0015113db426351019dee0d9feb3b7d525135783d753', 'run.js': 'b1bcfd5f766fbb11a2c82d73f399277214d68317edb05763d09618adc85ae1e8', 'schedule.js': '5366dc01534768494dfa59aa5d4af01b976912ebe541aebfaeee729c506ab4a0', 'scheduler.js': '279fcc5e0309d4816d03c22a9c51d76c41e6140eaa76fdbd4f223b2d46f2bd4b', 'serve.js': '0deae63fda95ff085bb1dc2d9ca8528901be042cce4bc7785096819d089cc2f7', 'transport.js': '4c0835cf6850c3efc3d50c00902ee0cc59efba761888185b57c271da72fd82ff', 'actions.js': '87cdccfbb48cdf2ee67db0a6db5e3465f10e750255fff3ff99411f3c28de7d36', 'observations.js': '5b1fa0cda919eacc9a454869ebb30844002620388dd9650eebad45b941344334', 'known-key.js': '8ec20612f267539963b339a018fcbf4ee534a0ee77a7ac3e33dc572d241eebab'}
NODE_PIN="ba7073582822078d8c90bca3facacc46690bc5366fab4b815aeef9148cd6e854"
def canonical(o):return json.dumps(o,sort_keys=True,separators=(',',':')).encode()
def cmd(*a):
    return subprocess.run(a,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=30,env={'PATH':'/usr/bin:/bin:/usr/sbin:/sbin','HOME':'/var/empty'},cwd='/private/var/empty')
def run(*a):
    need(cmd(*a).returncode==0,'fixture account operation failed')
def gate():
    need(sys.platform=='darwin' and os.geteuid()==0 and sys.flags.isolated and sys.flags.no_site and
         os.environ.get('RUNNER_ENVIRONMENT')=='github-hosted' and os.environ.get('RUNNER_ARCH')=='ARM64','GitHub-hosted ARM64 macOS VM only')
    need(re.fullmatch(rb'VirtualMac[0-9]+,[0-9]+\s*',cmd('/usr/sbin/sysctl','-n','hw.model').stdout),'not an Apple virtual Mac')
    need(not any(os.path.lexists(x) for x in ('/Library/Application Support/MufflyLighting','/Library/Application Support/MufflyLightingUpdater','/private/var/db/muffly-lighting','/Library/LaunchDaemons/com.muffly.lighting.plist','/Library/LaunchDaemons/com.muffly.lighting.supervisor.plist')),'production path sentinel')
    for label in ('com.muffly.lighting','com.muffly.lighting.supervisor'):
        need(cmd('/bin/launchctl','print','system/'+label).returncode==113,'production label sentinel')
def account():
    name='_mufflyrehearsal'
    need(not any(x.pw_name==name for x in pwd.getpwall()) and not any(x.gr_name==name for x in grp.getgrall()),'fixture account already exists')
    used={x.pw_uid for x in pwd.getpwall()}|{x.pw_gid for x in pwd.getpwall()}|{x.gr_gid for x in grp.getgrall()}
    uid=next((n for n in range(499,399,-1) if n not in used),None)
    need(uid is not None,'no disposable UID')
    ds='/usr/bin/dscl'; group='/Groups/'+name; user='/Users/'+name
    for path,opts in ((group,{'PrimaryGroupID':str(uid),'RealName':'Disposable lighting test'}),(user,{'UniqueID':str(uid),'PrimaryGroupID':str(uid),'UserShell':'/usr/bin/false','NFSHomeDirectory':'/var/empty','Password':'*','AuthenticationAuthority':';DisabledUser;','RealName':'Disposable lighting test','IsHidden':'1'})):
        run(ds,'.','-create',path)
        for k,v in opts.items():run(ds,'.','-create',path,k,v)
    return uid
PROTECTED_PYTHON=P("/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/bin/python3.9")


def root_protected(path):
    if path.resolve(strict=True)!=path:return False
    for part in (path,*path.parents):
        st=part.lstat()
        if st.st_uid!=0 or st.st_mode&0o022:return False
        r=cmd("/bin/ls","-lde",str(part))
        if r.returncode!=0 or not r.stdout.split() or b"+" in r.stdout.split()[0]:return False
    return True


def python_inventory(root):
    need(root.resolve(strict=True)==root,"indirect Python runtime root")
    entries={};acl_paths=[]
    for p in sorted([root,*root.rglob("*")]):
        st=p.lstat()
        need(st.st_uid==0,"non-root Python runtime entry")
        if stat.S_ISLNK(st.st_mode):
            need(not os.path.isabs(os.readlink(p)) and root in p.resolve(strict=True).parents,"external Python runtime link")
            item="->"+os.readlink(p)
        elif stat.S_ISDIR(st.st_mode):
            acl_paths.append(p)
            need(not st.st_mode&0o022,"writable Python runtime directory");item="/"
        else:
            acl_paths.append(p)
            need(stat.S_ISREG(st.st_mode) and st.st_nlink==1 and not st.st_mode&0o022 and st.st_size<=64*1024*1024,
                 "unsafe Python runtime file")
            item=[digest(p.read_bytes()),bool(st.st_mode&0o111)]
        entries[str(p.relative_to(root))]=item
    for off in range(0,len(acl_paths),80):
        batch=acl_paths[off:off+80]
        r=cmd("/bin/ls","-lde",*map(str,batch))
        lines=r.stdout.splitlines()
        need(r.returncode==0 and len(lines)==len(batch) and all(b"+" not in line.split()[0] for line in lines),
             "unexpected Python runtime ACL")
    return digest(canonical(entries))


def check_python_signature(path):
    for item in (path,path.parent.parent/"Python3"):
        need(cmd("/usr/bin/codesign","--verify","--strict","-R=anchor apple",str(item)).returncode==0,
             "Python runtime Apple code signature not verified")


def prepare_direct_python(root,uid):
    # Prefer the already protected CLT framework on the disposable VM. If not
    # present, use the root-started interpreter's real framework and seal its
    # exact snapshot inside this root-private synthetic fixture (no upload).
    if PROTECTED_PYTHON.exists() and root_protected(PROTECTED_PYTHON):
        source=PROTECTED_PYTHON.parent.parent
        check_python_signature(PROTECTED_PYTHON)
        inventory=python_inventory(source)
        path=PROTECTED_PYTHON
    else:
        actual=P(sys.executable).resolve(strict=True)
        source=actual.parent.parent
        need(actual.name=="python3.9" and actual.parent.name=="bin" and source.name=="3.9" and
             source.parent.name=="Versions" and source.parent.parent.name=="Python3.framework",
             "unexpected direct Apple Python layout")
        # Copy fallback only if the actual root-started binary has a fully
        # protected source ancestry too; never copy from an admin-writable
        # application parent. Standard hosted macOS includes protected CLT.
        need(root_protected(actual),"no fully protected direct Apple Python source")
        check_python_signature(actual)
        inventory=python_inventory(source)
        dest=root/"python";shutil.copytree(source,dest,symlinks=True)
        for p in [dest,*dest.rglob("*")]:
            st=p.lstat()
            if stat.S_ISLNK(st.st_mode):seal_link(p,uid)
            else:seal(p,uid,0o550 if stat.S_ISDIR(st.st_mode) or st.st_mode&0o111 else 0o440)
        need(root_protected(actual) and python_inventory(dest)==inventory==python_inventory(source),
             "Python runtime copy changed")
        path=dest/"bin/python3.9"
        check_python_signature(path)
    install(root/"python.json",canonical({"path":str(path),"inventory":inventory}),uid,0o440)
    print("Verified direct Apple Python runtime (protected CLT or sealed fixture copy)",inventory,flush=True)
    return path


def run_restricted_child(argv,uid,timeout):
    # A new, tracked session prevents a timed-out developer shim/helper from
    # lingering. Signal only the still-owned child group after actual UID,
    # PGID and SID verification. Unknown cleanup is handled by the outer
    # disposal guard; do not race a stale/reused PID.
    p=subprocess.Popen(argv,user=uid,group=uid,extra_groups=[],start_new_session=True,
                       umask=0o077,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,
                       env={"PATH":"/usr/bin:/bin","HOME":"/var/empty"},cwd="/private/var/empty")
    try:
        out,_=p.communicate(timeout=timeout)
        return p.returncode,out
    except subprocess.TimeoutExpired:
        signaled=False
        if p.poll() is None:
            try:
                actual=cmd("/bin/ps","-p",str(p.pid),"-o","uid=")
                if (actual.returncode==0 and actual.stdout.strip()==str(uid).encode() and
                        os.getpgid(p.pid)==p.pid and os.getsid(p.pid)==p.pid and p.poll() is None):
                    os.killpg(p.pid,signal.SIGKILL);signaled=True
            except (OSError,subprocess.SubprocessError):
                pass
        if signaled:
            try:p.wait(timeout=5)
            except subprocess.TimeoutExpired:pass
        raise RuntimeError("Synthetic direct interpreter timed out; tracked group signal="+str(signaled)+
                           "; preserve fixture unless absence confirmed")
    finally:
        # No context-manager implicit wait on a potentially unknown child group.
        if p.stdout is not None:p.stdout.close()


def credential_dir(fixture_root,uid):
    root=fixture_root/"credentials"
    root.mkdir(mode=0o700)
    # umask 077 masks mkdir's group bits; seal explicitly after chown.
    seal(root,uid,0o750)
    need(stat.S_IMODE(root.stat().st_mode)==0o750,"fixture credential directory mode differs")
    return root


def verify_actual_child(uid,fixture_root,python):
    # macOS Python os.getgroups() uses DARWIN_EXTSN and reports the directory
    # user's access list, not the setgroups() process credential. The legacy,
    # unversioned libc symbol invokes the actual kernel getgroups(2).
    # https://github.com/apple-oss-distributions/Libc/blob/main/include/unistd.h#L449
    # https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/kern_prot.c
    check = """
import ctypes, json, os, pathlib, sys
u=int(sys.argv[1]); root=pathlib.Path(sys.argv[2])
f=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True).getgroups
f.argtypes=[ctypes.c_int,ctypes.POINTER(ctypes.c_uint32)]
f.restype=ctypes.c_int
a=(ctypes.c_uint32*64)();n=f(len(a),a)
if not 1<=n<=len(a):sys.exit(9)
groups=list(a[:n])
own=(root/'own-group').read_bytes()==b'fixture'
try:
    (root/'wheel-only').read_bytes()
    denied=False
except PermissionError:
    denied=True
readable=os.readlink(root/'own-link')=='own-group'
try:
    os.readlink(root/'root-only-link')
    link_denied=False
except PermissionError:
    link_denied=True
def rdwr(name):
    fd=os.open(root/name,os.O_RDWR|os.O_NOFOLLOW)
    os.close(fd)
rdwr('stderr-readable')
try:
    rdwr('stderr-write-only')
    stdio_denied=False
except PermissionError:
    stdio_denied=True
ids=[os.getuid(),os.geteuid(),os.getgid(),os.getegid()]
print(json.dumps([*ids,groups,own,denied,readable,link_denied,stdio_denied]),flush=True)
sys.exit(not (ids==[u]*4 and set(groups)=={u} and own and denied and readable and link_denied and stdio_denied))
"""
    # Disposable root-owned positive and negative permission controls. The
    # restricted child only reads these fake bytes, not any real filesystem data.
    root=credential_dir(fixture_root,uid)
    install(root/"own-group",b"fixture",uid,0o440)
    install(root/"wheel-only",b"fixture",0,0o440)
    # launchd.plist(5): StandardErrorPath is opened readable AND writable.
    # Prove the exact synthetic UID can O_RDWR mode 0660 but not mode 0620.
    install(root/"stderr-readable",b"",uid,0o660)
    install(root/"stderr-write-only",b"",uid,0o620)
    (root/"own-link").symlink_to("own-group")
    seal_link(root/"own-link",uid)
    (root/"root-only-link").symlink_to("own-group")
    seal_link(root/"root-only-link",uid,0o700)
    returncode,out=run_restricted_child([str(python),"-ISB","-c",check,str(uid),str(root)],uid,45)
    need(0<len(out)<=512,"actual synthetic child privilege-drop evidence absent")
    result=json.loads(out)
    need(type(result) is list and len(result)==10 and all(type(x) is int for x in result[:4]) and
         type(result[4]) is list and all(type(x) is int for x in result[4]) and
         all(type(x) is bool for x in result[5:]),"invalid synthetic child evidence")
    print("Synthetic child kernel UID/GID/groups and fixture read/denial",result,flush=True)
    need(returncode==0 and result[:4]==[uid]*4 and set(result[4])=={uid} and result[5:] == [True,True,True,True,True],
         "actual child credential drop or group boundary failed")
    print("PASS actual synthetic child UID/GID, kernel groups, own-group read/wheel denial positive/negative link access and launchd stderr O_RDWR boundary",flush=True)


def remove_account():
    for path in ('/Users/_mufflyrehearsal','/Groups/_mufflyrehearsal'):
        run('/usr/bin/dscl','.','-delete',path)
def unpack_packet(path,pin,stage):
    need(re.fullmatch('[a-f0-9]{64}',pin),'independent packet pin required')
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(fd,'rb') as f:
        s=os.fstat(f.fileno());need(stat.S_ISREG(s.st_mode) and s.st_size<100*1024*1024,'invalid packet')
        raw=f.read(100*1024*1024)
    need(digest(raw)==pin,'packet does not match independent pin')
    names=set(SOURCE_PINS)|{'runtime.tar.gz','source-pins.json'}
    with tarfile.open(fileobj=io.BytesIO(raw),mode='r:') as tar:
        seen=set()
        for item in tar:
            need(item.isfile() and item.name in names and item.name not in seen and item.size<80*1024*1024,'invalid packet member')
            seen.add(item.name);(stage/item.name).write_bytes(tar.extractfile(item).read())
        need(seen==names,'packet missing inputs')
    expected=json.loads((stage/'source-pins.json').read_bytes())
    need(set(expected)==names-{'source-pins.json'} and all(digest((stage/n).read_bytes())==p for n,p in expected.items()) and {n:p for n,p in expected.items() if n!='runtime.tar.gz'}==SOURCE_PINS,'source pins differ')
def unpack_runtime(source,dest):
    # Hosted-only fixture archive generated by frozen lockfile install; not a production package.
    with tarfile.open(source,'r:gz') as tar:
        members={}; total=0
        for t in tar:
            n=t.name;total+=t.size
            need(not n.startswith('/') and all(x not in ('','.','..') for x in n.split('/')) and n not in members and len(members)<40000 and (t.isdir() or t.isfile() or t.issym()) and 0<=t.size<=128*1024*1024 and total<=1024*1024*1024,'unsafe runtime archive')
            members[n]=t
        for n,t in members.items():
            parents=n.split('/')[:-1]
            need(all('/'.join(parents[:i]) in members and members['/'.join(parents[:i])].isdir() for i in range(1,len(parents)+1)),'unsafe archive parent')
            if t.issym():need(not posixpath.isabs(t.linkname) and posixpath.normpath(posixpath.join(posixpath.dirname(n),t.linkname)) in members,'unsafe archive link')
        dest.mkdir()
        for n,t in sorted(members.items(),key=lambda kv:kv[0].count('/')):
            if t.isdir():(dest/n).mkdir()
        for n,t in members.items():
            if t.isfile():
                with (dest/n).open('xb') as out:shutil.copyfileobj(tar.extractfile(t),out)
        for n,t in members.items():
            if t.issym():(dest/n).symlink_to(t.linkname)
        for p in dest.rglob('*'):
            if p.is_symlink():need(dest.resolve() in p.resolve(strict=True).parents,'archive link escapes')
        for n,pin in RUNTIME_PINS.items():
            p=dest/'app'/n
            need(p.is_file() and not p.is_symlink() and digest(p.read_bytes())==pin,'baseline source differs')
        p=dest/'bin/node'
        need(p.is_file() and not p.is_symlink() and digest(p.read_bytes())==NODE_PIN,'exact reviewed Node binary required')
def seal_link(path,gid,mode=0o550):
    target=os.readlink(path)
    os.lchown(path,0,gid)
    os.lchmod(path,mode)
    st=path.lstat()
    need(stat.S_ISLNK(st.st_mode) and (st.st_uid,st.st_gid,stat.S_IMODE(st.st_mode))==(0,gid,mode)
         and os.readlink(path)==target,"fixture link seal failed")
def seal(p,uid,mode):
    os.chown(p,0,uid);p.chmod(mode)
def install(p,b,uid,mode=0o440):
    p.write_bytes(b);seal(p,uid,mode)
def wait(fn,seconds=90):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        val=fn()
        if val:return val
        time.sleep(.15)
    raise RuntimeError('fixture wait expired')
def direct_worker_preflight(port):
    # Exactly the sealed worker and approved receipt, but bypass launchd once
    # inside this disposable guest to distinguish worker/layout from spawning.
    # Existing synthetic UID only; no production paths or renderer.
    from system_integration_port import process_context
    need(port.pid() is None and port.stopped(),"fixture must be idle before direct preflight")
    log=port.root/"worker.stderr"
    with log.open("ab") as stderr:
        child=subprocess.Popen(port.argv,user=port.uid,group=port.uid,extra_groups=[],
            start_new_session=True,umask=0o077,stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,stderr=stderr,cwd=str(port.root),
            env={"PATH":"/usr/bin:/bin","HOME":"/var/empty"})
        try:
            def ready():
                need(child.poll() is None,"direct synthetic worker exited before acknowledgment")
                result=port._process(child.pid)
                need(result.returncode==0 and process_context(result.stdout,port.uid,port.argv),
                     "direct worker identity mismatch")
                ack=port.acknowledgment()
                return ack.get("pid")==child.pid and ack.get("phase")=="open"
            wait(ready,45)
            print("PASS exact sealed direct synthetic UID worker OPEN",flush=True)
        except BaseException:
            port.diagnostic("direct synthetic worker preflight failed")
            raise
        finally:
            # Popen owns this direct child until reaped. No arbitrary PID or
            # process-group signal. Any surviving fixture UID process is a
            # hard failure and the outer disposal guard preserves the guest.
            if child.poll() is None:child.terminate()
            try:child.wait(timeout=15)
            except subprocess.TimeoutExpired:
                child.kill();child.wait(timeout=5)
            need(port.stopped(),"direct worker quiescence unconfirmed")
    need(child.returncode==0 and not any(os.path.lexists(port.root/"data"/n)
                                         for n in ("endpoint.json","loader-status.json")),
         "direct synthetic worker exit or acknowledgment cleanup unconfirmed")
    print("PASS direct synthetic worker clean exit and absent acknowledgment",flush=True)


def exercise(root,stage,uid):
    admin=root/'admin';admin.mkdir();seal(admin,uid,0o750)
    src=stage/'baseline';unpack_runtime(stage/'runtime.tar.gz',src)
    shutil.move(src/'app',admin/'runtime');runtime=admin/'runtime'
    shutil.move(src/'bin/node',root/'node');seal(root/'node',uid,0o550)
    # Explicit test-only substitutions. No real Matter path has an executable implementation.
    (runtime/'matter.js').write_text('throw Error("Fixture has no Matter support");\n')
    shutil.copyfile(stage/'fake.js',runtime/'fake.js')
    for p in [runtime,*runtime.rglob('*')]:
        if p.is_symlink():seal_link(p,uid)
        else:seal(p,uid,0o550 if p.is_dir() or p.parent==runtime/'.local' else 0o440)
    files='actions.js authorize.js botan.js checkpoints.js code.js files.js inspect.js known-key.js local-route.js matter.js observations.js operator.js package.json pairing.js pnpm-lock.yaml run.js schedule.js scheduler.js serve.js transport.js'.split()
    change=('observations.js','scheduler.js'); fixed=[x for x in files if x not in change]
    hashes={x:digest((runtime/x).read_bytes()) for x in files}
    baseline=digest(canonical(hashes));fixedpin=digest(canonical({x:hashes[x] for x in fixed}))
    def substitute(raw,key,pin):
        pattern=rb'(?m)^((?:export const |const )?'+key.encode()+rb' = ")[a-f0-9]{64}(")'
        out,n=re.subn(pattern,lambda m:m[1]+pin.encode()+m[2],raw)
        need(n==1,'fixture pin substitution mismatch');return out
    release=substitute((stage/'release.py').read_bytes(),'FIXED_PIN',fixedpin)
    authority=substitute(substitute((stage/'authority.mjs').read_bytes(),'BASELINE',baseline),'FIXED',fixedpin)
    for n,b in [('release.py',release),('authority.mjs',authority)]:install(admin/n,b,uid)
    for n in ('update.py','gate.py','supervisor.py','guarded.mjs','system_integration_port.py','checkpoint.mjs'):
        install(admin/n,(stage/n).read_bytes(),uid)
    for src,n in [('checkpoint.mjs','checkpoint.mjs'),('system_fixture_worker.mjs','worker.mjs'),('system_fixture_probe.mjs','probe.mjs'),('fixture_selector.py','selector.py')]:
        install(root/n,(stage/src).read_bytes(),uid)
    data=root/'data';data.mkdir();os.chown(data,uid,uid);data.chmod(0o700)
    # Root does not read synthetic service-owned state; the bounded service UID probe does.
    (admin/'versions').mkdir();seal(admin/'versions',uid,0o550)
    st=(admin/'versions').lstat()
    need(stat.S_ISDIR(st.st_mode) and (st.st_uid,st.st_gid,stat.S_IMODE(st.st_mode))==(0,uid,0o550),"fixture versions directory seal failed")
    (admin/'app').symlink_to('runtime')
    seal_link(admin/'app',uid)
    for n,m in [('generation.lock',0o600),('update.lock',0o600),('trial.lock',0o640)]:install(admin/n,b'',uid,m)
    sys.path.insert(0,str(admin))
    from system_integration_port import SystemPort,write
    import supervisor as sup
    from update import Publisher,initial
    from release import ABI,BASE,REPO_ID,PIN
    label='local.muffly.vm-integration.'+root.name.rsplit('-',1)[1]
    # Per launchd.plist(5), stderr is opened O_RDWR as the service identity.
    # Root-owned fixed file in a root-only-writable directory; only synthetic
    # fixture group may read/write, not any other local identity.
    install(root/"worker.stderr",b"",uid,0o660)
    job=plistlib.dumps(dict(Label=label,ProgramArguments=[str(root/'node'),str(root/'worker.mjs'),str(root)],WorkingDirectory=str(root),UserName='_mufflyrehearsal',GroupName='_mufflyrehearsal',KeepAlive=True,RunAtLoad=True,ThrottleInterval=2,ExitTimeOut=5,Umask=0o077,StandardOutPath='/dev/null',StandardErrorPath=str(root/"worker.stderr")))
    install(root/'worker.plist',job,uid,0o644)
    need(cmd("/usr/bin/plutil","-lint",str(root/"worker.plist")).returncode==0,"invalid synthetic launchd property list")
    approval=sup.Approval('enabled',secrets.token_hex(16),sup.OPERATOR,digest(job),digest((root/'worker.mjs').read_bytes()))
    # Fixture-only approval descriptor pins; no production operator pin modified.
    sup.PINS={'enabled':(approval.job,approval.entry)}
    install(admin/'fixture-pins.json',canonical({'job':approval.job,'entry':approval.entry}),uid,0o640)
    write(admin/'generation.json',canonical({'mode':'enabled','epoch':approval.epoch}),uid,0o400)
    write(admin/'release-state.json',canonical(initial()),uid,0o640)
    pins={'runtime':baseline};layers=[]
    for i in (1,2):
        sha=str(i)*40
        changed={x:(runtime/x).read_text()+'\n// disposable fixture release '+str(i)+'\n' for x in change}
        target=f'versions/{i}-{sha}';pins[target]=digest(canonical({**hashes,**{x:digest(v.encode()) for x,v in changed.items()}}))
        layers.append(canonical(dict(abi=ABI,base=BASE,pin=PIN,repo=REPO_ID,sha=sha,serial=i,run=i,files=changed)))
    port=SystemPort(root,label,approval,fixed,change,pins)
    class FixturePublisher(Publisher):
        def __init__(self,service):
            self.code=self.admin=admin;self.service=service;self.gid=uid;self.fetch=lambda high,sha:layers[high] if high<len(layers) else None
    service=sup.Supervisor(port,approval)
    first=dict(abi=ABI,manager=sup.OPERATOR,mode='enabled',job=approval.job,epoch=approval.epoch,nonce=secrets.token_hex(16),phase='open',target='runtime',pin=baseline)
    port.publish(first)
    try:
        direct_worker_preflight(port)
        port.boot()
        pid=wait(lambda:port.pid() and port.acknowledgment().get('pid')==port.pid() and port.pid())
        identity=service.health(pid,'runtime')
        publisher=FixturePublisher(service)
        need(service.poll(publisher)=='updated','commit not confirmed')
        committed=port.journal()['active']
        need(committed.startswith('versions/1-') and port.journal()['pending'] is None and port.pid()!=pid and service.health(port.pid(),committed)==identity,'commit invariant')
        print('PASS actual system-domain commit, fresh PID, stable loopback identity',flush=True)
        probe=port.probe
        def fail_trial():
            measured=probe()
            if port.acknowledgment().get('phase')=='trial':return '0'*64 if measured!='0'*64 else '1'*64
            return measured
        port.probe=fail_trial
        try:service.poll(publisher)
        except Exception:pass
        else:raise RuntimeError('failed release unexpectedly committed')
        port.probe=probe
        journal=port.journal()
        need(journal['active']==committed and journal['pending'] is None and not journal.get('hold') and journal['high']==2 and service.health(port.pid(),committed)==identity,'rollback invariant')
        need('trial' in port.phases and 'recovery' in port.phases,'missing real trial/recovery')
        print('PASS actual system-domain failed trial, rollback and fresh open identity',flush=True)
        port.invalidate()
        need(not service.watchdog() and port.stopped(),'withdrawal failed')
        print('PASS actual system-domain withdrawal and verified absent worker',flush=True)
    except BaseException:
        port.diagnostic("core fixture failed")
        raise
    finally:
        try:port.invalidate()
        finally:
            port.unload();need(port.stopped(),'cleanup failed')
def shape_source(stage):
    # Every flat member was matched to an independently pinned source in
    # unpack_packet; extension repeats its own sealed-source pins before import.
    p=stage/'production-shape-source'
    p.mkdir(mode=0o700)
    manifest=json.loads((stage/'production-shape-pins.json').read_bytes())
    need(len(manifest)==16 and all(re.fullmatch(r'[A-Za-z0-9_.-]+',n) and
         SOURCE_PINS.get('prodshape_'+n)==pin for n,pin in manifest.items()),"unexpected shape source set")
    for n in manifest:
        (p/n).write_bytes((stage/('prodshape_'+n)).read_bytes())
        (p/n).chmod(0o400)
    return p


def read_fixture_python(root):
    cfg=root/"python.json";st=cfg.lstat()
    need(stat.S_ISREG(st.st_mode) and st.st_uid==0 and st.st_nlink==1 and not st.st_mode&0o022 and
         0<st.st_size<=512,"unsealed fixture Python receipt")
    data=json.loads(cfg.read_bytes())
    need(set(data)=={"path","inventory"} and re.fullmatch("[a-f0-9]{64}",data["inventory"]),
         "unknown fixture interpreter receipt")
    python=P(data["path"])
    need(python in (PROTECTED_PYTHON,root/"python/bin/python3.9"),"unknown direct Python path")
    source=python.parent.parent
    need(python_inventory(source)==data["inventory"],"fixture Python runtime changed")
    check_python_signature(python)
    return python,source,data["inventory"]


def exercise_production_shape(root,stage,uid):
    src=shape_source(stage)
    python,py_source,py_pin=read_fixture_python(root)
    # Fresh direct interpreter: first fixture imported modules under its
    # different synthetic constants. The second fixture verifies the first
    # exact Python inventory again, then copies/seals its own mapped runtime.
    code="""import runpy,sys,pathlib
P=pathlib.Path
root,stage,src=map(P,sys.argv[1:4]);u=int(sys.argv[4]);py=P(sys.argv[5]);pin=sys.argv[6]
gate=runpy.run_path(str(root/'admin/system_integration_port.py'))['vm_gate']
shape=runpy.run_path(str(stage/'production_shape.py'))
shape['rehearse'](root,root/'admin/runtime',root/'node',src,u,gate,py,pin)
"""
    p=subprocess.run([str(python),"-ISB","-c",code,str(root),str(stage),str(src),str(uid),str(py_source),py_pin],
                     stdin=subprocess.DEVNULL,timeout=500,
                     env={"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","HOME":"/var/empty",
                          "RUNNER_ENVIRONMENT":"github-hosted","RUNNER_ARCH":"ARM64"},
                     cwd="/private/var/empty")
    need(p.returncode==0,"production-shaped synthetic child failed")


def destroy_all_fixtures(root,stage,uid):
    import runpy
    # This exact source was independently pinned before any root import.
    # Checks both prodshape labels, original label and real/effective UID
    # process absence; on unknown state leave scratch/account for VM disposal.
    destroy=runpy.run_path(str(stage/'production_shape.py'))["destroy_fixture"]
    destroy(root,uid,cmd,remove_account)


def main():
    gate()
    need(len(sys.argv)==3,'usage: independently pinned root driver PACKET PACKET_SHA')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='fixture-sealed-',dir='/private/var/tmp') as stage:
        stage=P(stage);unpack_packet(P(sys.argv[1]),sys.argv[2],stage)
        uid=account()
        root=None
        try:
            root=P('/private/var/tmp/muffly-system-integration-'+secrets.token_hex(16));root.mkdir();seal(root,uid,0o750)
            python=prepare_direct_python(root,uid)
            verify_actual_child(uid,root,python)
            exercise(root,stage,uid)
            exercise_production_shape(root,stage,uid)
        finally:
            if root is not None:
                destroy_all_fixtures(root,stage,uid)
            else:
                need(all(cmd('/usr/bin/pgrep',flag,str(uid),'.*').returncode==1 for flag in ('-U','-u')),
                     'fixture process remains; destroy guest')
                remove_account()
if __name__=='__main__':main()
