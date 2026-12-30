"""Owner-authorized integrated remote baseline and compatible updater bootstrap.

Normal installation verifies the signed release as the restricted verifier,
then checks readiness, stops, and takes a local protected snapshot before
explicit stopped publication and separate physical consent.
"""
import ast
from contextlib import contextmanager
import fcntl
import grp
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
import uuid

CODE = Path("/Library/Application Support/MufflyLighting")
ADMIN = CODE.parent / "MufflyLightingUpdater"
PYTHON_SOURCE = Path("/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9")
PYTHON = ADMIN / "python/bin/python3.9"
PYTHON_INVENTORY = "6679031929002e7e7e40b5ee14e0a7974bb471a2e171348cf4384255e507c778"
CONTROL_MANAGER = Path("/private/var/db/muffly-lighting/manage.py")
STAGE = CODE.parent / "MufflyLightingUpdater.review"
JOB = Path("/Library/LaunchDaemons/com.muffly.lighting.plist")
SUPERVISOR = "com.muffly.lighting.supervisor"
JOB_LABEL = "com.muffly.lighting"
ABI = "macos-arm64/node24.22.3/manual-remote-v3"
PRIOR_BASE = "e62a719a463a3b49bda1bd11028a8c70e936c841"
PRIOR_OPERATOR = "d860c94061abe0bb23fa24b8d0f091547415d8ba0b1e48945045345d143dee49"
PRIOR_INVENTORY = "c6762964994887a146895d618d4777a0a77641bb61123921d255147127751bdd"
REMOTE_INVENTORY = "695363f3e43cc83748e9339ce914c509aceb5790f9693d5c4dda9fed3cf0c92f"
OFF_JOB = "bc08238afae31bb2ffdfe895813cf423500fb73b28d5ef74b085795d715b5971"
OFF_ENTRY = "c8fa38d19b88eb90c9ee70ce7437b7d7d9a4218a4cb61513ea70f3a66330d3da"
ON_ENTRY = "7dd89bab9aa0b720448885c56722d4896c2c246dfe7473288f35173f22ef414d"
ROOTS_HASH = "b751601b8a079b8cbacff365715fa4f4dd769f90aed105cf517debc3903fcd91"
GH_HASH = "c4e10bba44aa5b8cc93233174b03479b85c9bb312c415d9757bac1dfbc51ad70"
ENV = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"}
MAX_FILE = 128 * 1024 * 1024
MODULES = frozenset({
    "update.py", "host.py", "release.py", "verify.py", "release.yml", "ci.yml",
    "health.mjs", "checkpoint.mjs", "gate.py", "manager.py", "selector.py",
    "supervisor.py", "installed.py", "entry.mjs", "authority.mjs", "guarded.mjs",
    "production.py", "host_manager.py", "supervisor_job.py", "host_probe.mjs",
    "remote-consent-check.mjs",
})
# These independently reviewed files are inert bytes, never imported by
# administrator Python. The original Manual code inventory is still checked
# before applying them to the disposable staged copy.
OVERLAY = {
    "remote-transport.js": "app/transport.js",
    "remote-authorize.js": "app/authorize.js",
    "remote-known-key.js": "app/known-key.js",
    "remote-serve.js": "app/serve.js",
    "remote-controlled.mjs": "app/controlled.mjs",
    "remote-locked.plist": "com.muffly.lighting.plist",
    "remote-revision": "REVISION",
    "remote-README.md": "app/README.md",
    "remote-PROTOCOL.md": "app/PROTOCOL.md",
}
NEW_OVERLAY = frozenset({"remote-known-key.js"})
PACKET = MODULES | frozenset(OVERLAY)
TRUST = frozenset({"gh", "roots.jsonl"})
PIN_FIELDS = {
    "manager": "host_manager.py", "entry": "entry.mjs", "authority": "authority.mjs",
    "guarded": "guarded.mjs", "checkpoint": "checkpoint.mjs", "selector": "selector.py",
}


def need(ok, why):
    if not ok:
        raise ValueError(why)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def canonical(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":")).encode()


def sealed_read(path, maximum=MAX_FILE, owner=None):
    """Read one bounded regular file, not a link; validate the bytes actually read."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        st = os.fstat(stream.fileno())
        need(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and 0 <= st.st_size <= maximum,
             "unexpected input file")
        if owner is not None:
            need(st.st_uid == owner and not st.st_mode & 0o022, "mutable sealed input")
        data = stream.read(maximum + 1)
        end = os.fstat(stream.fileno())
        need(len(data) == st.st_size and (st.st_size, st.st_mtime_ns, st.st_ctime_ns) ==
             (end.st_size, end.st_mtime_ns, end.st_ctime_ns), "input changed while reading")
        return data


def approved_bundle(directory, expected):
    """The expected manifest digest must come from the independent review."""
    need(re.fullmatch("[a-f0-9]{64}", expected), "missing independent manifest digest")
    raw = sealed_read(directory / "review.json", 65536)
    need(digest(raw) == expected, "reviewed manifest differs")
    pins = json.loads(raw)
    need(type(pins) is dict and set(pins) in (PACKET, PACKET | TRUST),
         "unexpected bootstrap inputs")
    # Exact key count rejects duplicate JSON keys even if a decoder would pick the last.
    pairs = json.loads(raw, object_pairs_hook=lambda values: values)
    need(len(pairs) == len(pins), "ambiguous bootstrap manifest")
    blobs = {}
    for name, pin in pins.items():
        need(type(pin) is str and re.fullmatch("[a-f0-9]{64}", pin), "invalid reviewed pin")
        data = sealed_read(directory / name, MAX_FILE if name == "gh" else 512 * 1024)
        need(digest(data) == pin, "reviewed payload differs: " + name)
        blobs[name] = data
    if TRUST <= pins.keys():
        need(pins["gh"] == GH_HASH and pins["roots.jsonl"] == ROOTS_HASH, "unexpected verifier trust inputs")
    return pins, blobs


def reviewed_profile(bundle):
    # Inspect the independently pinned release recipe as data, never import
    # or evaluate it as administrator. Require exact static literals.
    raw = bundle["remote-revision"]
    need(re.fullmatch(rb"[0-9a-f]{40}\n", raw), "invalid reviewed remote revision")
    revision = raw.decode("ascii").strip()
    tree = ast.parse(bundle["release.py"])
    literals = {}
    for name in ("BASE", "ABI", "PROVISIONAL"):
        matches = [node.value for node in tree.body if isinstance(node, ast.Assign) and
                   len(node.targets) == 1 and isinstance(node.targets[0], ast.Name) and
                   node.targets[0].id == name]
        need(len(matches) == 1 and isinstance(matches[0], ast.Constant),
             "missing static reviewed release profile")
        literals[name] = matches[0].value
    need(literals["BASE"] == revision, "release baseline differs from reviewed remote revision")
    need(literals["ABI"] == ABI and type(literals["PROVISIONAL"]) is bool, "invalid reviewed release profile")
    return revision, literals["PROVISIONAL"]


def reviewed_revision(bundle):
    return reviewed_profile(bundle)[0]


def require_final_profile(bundle):
    # A deterministic synthetic baseline is useful to validate staging but
    # is not a merged, approved Git commit. Never allow an administrator path
    # against a provisional profile, including stage or rollback.
    need(reviewed_profile(bundle)[1] is False, "provisional remote profile; no administrator action")

def check_locked_overlay(prior, new):
    old_job, job = plistlib.loads(prior), plistlib.loads(new)
    need(type(old_job) is dict and type(job) is dict, "unexpected locked launch definitions")
    argv = job.get("ProgramArguments")
    prefix = [str(CODE / "bin/node"), str(CODE / "app/serve.js"), "serve"]
    need(argv == prefix + ["--relay"] and
         job.get("Label") == JOB_LABEL and job.get("UserName") == "_mufflylighting" and
         job.get("GroupName") == "_mufflylighting",
         "remote locked job would run a different principal or program")
    # No launchd authority, environment, restart or filesystem settings can
    # change through this narrowly approved transport overlay.
    need({k: v for k, v in old_job.items() if k != "ProgramArguments"} ==
         {k: v for k, v in job.items() if k != "ProgramArguments"},
         "remote locked job changed more than reviewed arguments")


def overlay_blobs(admin, owner):
    return {key: sealed_read(admin / key, 512 * 1024, owner)
            for key in (*OVERLAY, "release.py")}


def check_overlay_tree(code, runtime, bundle, owner):
    for key, path in OVERLAY.items():
        need(sealed_read(code / path, 512 * 1024, owner) == bundle[key],
             "staged remote code differs: " + key)
        if path.startswith("app/"):
            need(sealed_read(runtime / path.removeprefix("app/"), 512 * 1024, owner) == bundle[key],
                 "staged remote runtime differs: " + key)


def acl_free(paths):
    # macOS extended ACLs can grant write access despite safe mode bits.
    for offset in range(0, len(paths), 80):
        batch = paths[offset:offset + 80]
        result = subprocess.run(["/bin/ls", "-lde", *batch], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                env=ENV, timeout=30, check=True)
        lines = result.stdout.splitlines()
        need(len(lines) == len(batch) and all(b"+" not in row.split()[0] for row in lines),
             "unexpected ACL; stop for review")


def admin_directory(path, owner, check_acl):
    st = path.lstat()
    need(path.resolve(strict=True) == path and stat.S_ISDIR(st.st_mode) and
         st.st_uid == owner and not st.st_mode & 0o022, "untrusted code parent")
    check_acl([path])


def inventory(root, owner, check_acl=lambda paths: None):
    """Match the original Manual inventory encoding; also reject unsafe descendants."""
    admin_directory(root, owner, check_acl)
    entries = {}
    checked = [root]
    for path in sorted(root.rglob("*")):
        st = path.lstat()
        need(st.st_uid == owner, "unknown code owner")
        if stat.S_ISLNK(st.st_mode):
            need(root in path.resolve(strict=True).parents, "external or dangling code link")
            item = "->" + os.readlink(path)
            need(not os.path.isabs(os.readlink(path)), "absolute code link")
        elif stat.S_ISDIR(st.st_mode):
            need(not st.st_mode & 0o022, "writable code directory")
            checked.append(path)
            item = "/"
        else:
            checked.append(path)
            item = digest(sealed_read(path, owner=owner))
        entries[str(path.relative_to(root))] = item
    check_acl(checked)
    return digest(canonical(entries))


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def put(path, data, uid, gid, mode):
    with path.open("xb") as stream:
        stream.write(data)
        stream.flush()
        os.fchown(stream.fileno(), uid, gid)
        os.fchmod(stream.fileno(), mode)
        os.fsync(stream.fileno())
    sync_dir(path.parent)


def seal_link(path, uid, gid, mode):
    target = os.readlink(path)
    os.lchown(path, uid, gid)
    if sys.platform == "darwin":
        os.lchmod(path, mode)
    st = path.lstat()
    need(stat.S_ISLNK(st.st_mode) and (st.st_uid, st.st_gid) == (uid, gid)
         and os.readlink(path) == target
         and (sys.platform != "darwin" or stat.S_IMODE(st.st_mode) == mode),
         "copied link ownership or mode changed")

def seal_copy(root, uid, gid):
    for path in [*root.rglob("*"), root]:
        if path.is_symlink():
            seal_link(path, uid, gid, 0o550)
            continue
        st = path.lstat()
        need(stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode), "unknown copied object")
        os.chown(path, uid, gid)
        os.chmod(path, 0o550 if path.is_dir() or st.st_mode & 0o111 else 0o440)


def check_python_signatures(root):
    for p in (root / "bin/python3.9", root / "Python3"):
        result = subprocess.run(["/usr/bin/codesign","--verify","--strict","-R=anchor apple",str(p)],
                                env=ENV,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL,timeout=30)
        need(result.returncode == 0, "Apple Python runtime signature not verified")


def verify_python_source(source=PYTHON_SOURCE, owner=0, expected=PYTHON_INVENTORY,
                         check_acl=acl_free, signature=check_python_signatures,
                         ancestors=True):
    # Protected CLT is a code-only source, not /Applications (admin-writable
    # ancestor). Pin exact reviewed complete framework, not mutable xcrun.
    if ancestors:
        for path in (source,*source.parents):
            admin_directory(path,owner,check_acl)
    need(inventory(source,owner,check_acl)==expected,"protected Python runtime inventory changed")
    executable=source/"bin/python3.9"
    st=executable.lstat()
    need(stat.S_ISREG(st.st_mode) and st.st_uid==owner and st.st_mode&0o111,
         "missing exact direct Python runtime")
    signature(source)


def seal_python_copy(source,destination,uid,gid,expected=PYTHON_INVENTORY,
                     source_owner=0,check_acl=acl_free,signature=check_python_signatures,
                     ancestors=True):
    verify_python_source(source,source_owner,expected,check_acl,signature,ancestors)
    shutil.copytree(source,destination,symlinks=True)
    # Public executable/code only; both the two distinct restricted UIDs
    # need access. The root-owned directory and every file are immutable.
    for p in [*destination.rglob("*"),destination]:
        st=p.lstat()
        if stat.S_ISLNK(st.st_mode):
            seal_link(p,uid,gid,0o555)
        else:
            need(stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode),"unexpected Python runtime object")
            os.chown(p,uid,gid)
            os.chmod(p,0o555 if stat.S_ISDIR(st.st_mode) or st.st_mode&0o111 else 0o444)
    need(inventory(destination,uid,check_acl)==expected and
         inventory(source,source_owner,check_acl)==expected,"Python runtime copy changed")
    signature(destination)
    return expected


def supervisor_plist():
    return plistlib.dumps({
        "Label": SUPERVISOR,
        "ProgramArguments": [str(PYTHON), "-ISB", str(ADMIN / "supervisor_job.py")],
        "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 30, "Umask": 0o077,
        "WorkingDirectory": "/private/var/empty",
        "EnvironmentVariables": ENV,
        "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null",
    }, sort_keys=True)


def stage_code(stage, source, original_operator, bundle, manifest, uid, gid,
               *, original_inventory=PRIOR_INVENTORY, original_operator_pin=PRIOR_OPERATOR,
               off_job=OFF_JOB, off_entry=OFF_ENTRY, on_entry=ON_ENTRY, verifier=None,
               expected_remote_inventory=REMOTE_INVENTORY,
               python_source=PYTHON_SOURCE, expected_python_inventory=PYTHON_INVENTORY,
               python_source_owner=0, python_signature=check_python_signatures,
               python_ancestors=True, check_acl=lambda paths: None):
    """Build a wholly inactive replacement tree; no writes to source or controller."""
    need(set(bundle) == set(manifest) and set(bundle) in (PACKET, PACKET | TRUST),
         "incomplete approved payload")
    need(all(digest(data) == manifest[name] for name, data in bundle.items()),
         "approved payload changed")
    need(inventory(source, uid, check_acl) == original_inventory, "unknown Manual installation")
    original = sealed_read(original_operator, 512 * 1024, uid)
    need(digest(original) == original_operator_pin, "unknown Manual manager")
    need(digest(sealed_read(source / "com.muffly.lighting.plist", 16384, uid)) == off_job and
         digest(sealed_read(source / "app/serve.js", owner=uid)) == off_entry and
         digest(sealed_read(source / "app/controlled.mjs", owner=uid)) == on_entry,
         "unknown launch or consent inputs")
    check_acl([original_operator])
    revision = reviewed_revision(bundle)
    need(sealed_read(source / "REVISION", 128, uid) == (PRIOR_BASE + "\n").encode(),
         "original Manual revision changed")
    check_locked_overlay(sealed_read(source / "com.muffly.lighting.plist", 16384, uid),
                         bundle["remote-locked.plist"])
    if verifier is not None:
        need(TRUST <= bundle.keys() and type(verifier) is tuple and len(verifier) == 2 and
             all(type(i) is int and 400 <= i < 500 for i in verifier) and
             verifier[0] == verifier[1] and verifier[0] != gid,
             "unexpected verifier identity")
    stage.mkdir(mode=0o700)
    os.chown(stage, uid, gid)
    safe_code, safe_admin = stage / "code", stage / "admin"
    safe_admin.mkdir(mode=0o700)
    os.chown(safe_admin, uid, gid)
    python_pin=seal_python_copy(python_source,safe_admin/"python",uid,gid,expected_python_inventory,
                               python_source_owner,check_acl,python_signature,python_ancestors)
    shutil.copytree(source, safe_code, symlinks=True)
    seal_copy(safe_code, uid, gid)
    need(inventory(safe_code, uid, check_acl) == original_inventory, "baseline copy differs")
    # Apply only the named overlay to the disposable copy before sealing
    # the runtime. The original Manual tree remains bit-identical.
    os.chmod(safe_code, 0o750)
    os.chmod(safe_code / "app", 0o750)
    for key, path in OVERLAY.items():
        dst = safe_code / path
        if key in NEW_OVERLAY:
            need(not os.path.lexists(dst), "new reviewed QR module already exists")
        else:
            need(stat.S_ISREG(dst.lstat().st_mode), "unexpected old overlay target")
            dst.unlink()
        put(dst, bundle[key], uid, gid, 0o440)
    os.chmod(safe_code / "app", 0o550)
    os.chmod(safe_code, 0o550)
    if expected_remote_inventory is not None:
        need(inventory(safe_code, uid, check_acl) == expected_remote_inventory,
             "remote baseline differs from exact reviewed standalone inventory")
    runtime = safe_admin / "runtime"
    shutil.copytree(safe_code / "app", runtime, symlinks=True)
    seal_copy(runtime, uid, gid)
    runtime_pin = inventory(runtime, uid, check_acl)
    check_overlay_tree(safe_code, runtime, bundle, uid)
    # Only the staged copy is writable during preparation; installed files untouched.
    os.chmod(safe_code, 0o750)
    os.chmod(safe_code / "app", 0o750)
    for dst, key in [
        (safe_code / "app/run.js", "entry.mjs"),
        (safe_code / "app/authority.mjs", "authority.mjs"),
        (safe_code / "app/guarded.mjs", "guarded.mjs"),
        (safe_code / "checkpoint.mjs", "checkpoint.mjs"),
    ]:
        if key == "entry.mjs":
            dst.unlink()
        put(dst, bundle[key], uid, gid, 0o440)
    os.chmod(safe_code / "app", 0o550)
    os.chmod(safe_code, 0o550)
    public_verifier_inputs = {"verify.py", "release.py", "release.yml", "ci.yml", "roots.jsonl"}
    for key, data in bundle.items():
        # The verifier has a distinct UID/GID and must not join Lighting's
        # group. These pinned public source/trust files contain no credentials.
        mode = 0o555 if key == "gh" else 0o444 if key in public_verifier_inputs else 0o440
        put(safe_admin / key, data, uid, gid, mode)
    put(safe_admin / "manual-operator.py", original, uid, gid, 0o440)
    for name, mode in [("update.lock", 0o600), ("generation.lock", 0o600), ("trial.lock", 0o640)]:
        put(safe_admin / name, b"", uid, gid, mode)
    put(safe_admin / "release-state.json", canonical(initial_journal(revision)), uid, gid, 0o640)
    put(safe_admin / "admission.json", b'{"phase":"stop"}', uid, gid, 0o640)
    (safe_admin / "versions").mkdir(mode=0o550)
    os.chown(safe_admin / "versions", uid, gid)
    os.chmod(safe_admin / "versions", 0o550)
    version_dir=(safe_admin/"versions").lstat()
    need(stat.S_ISDIR(version_dir.st_mode) and (version_dir.st_uid,version_dir.st_gid,stat.S_IMODE(version_dir.st_mode))==(uid,gid,0o550),
         "version directory ownership or mode changed")
    (safe_admin / "app").symlink_to("runtime")
    seal_link(safe_admin / "app", uid, gid, 0o550)
    pins = {key: manifest[name] for key, name in PIN_FIELDS.items()}
    put(safe_admin / "bootstrap.json", canonical(pins), uid, gid, 0o400)
    job_bytes = supervisor_plist()
    put(safe_admin / "supervisor-job.plist", job_bytes, uid, gid, 0o400)
    info = dict(code_inventory=inventory(safe_code, uid, check_acl),
                runtime_inventory=runtime_pin, python_inventory=python_pin, admin_pins={
                    **manifest,
                    "supervisor-job.plist": digest(job_bytes),
                    "manual-operator.py": original_operator_pin,
                })
    put(safe_admin / "inventory.json", canonical(info), uid, gid, 0o400)
    put(safe_admin / "installation.json", canonical(info), uid, gid, 0o400)
    if verifier is not None:
        put(safe_admin / "verifier.json", canonical(dict(uid=verifier[0], gid=verifier[1])),
            uid, gid, 0o400)
    put(stage / "manage.py", bundle["host_manager.py"], uid, gid, 0o500)
    put(stage / "supervisor.plist.review", job_bytes, uid, gid, 0o400)
    # Readable by service identity after a separately authorized atomic install;
    # stage ancestor remains root-only. Grant no membership or new account.
    os.chmod(safe_admin, 0o755)
    sync_dir(safe_admin)
    sync_dir(stage)
    need(inventory(source, uid, check_acl) == original_inventory, "source changed during staging")
    return info


def move(source, destination):
    need(not os.path.lexists(destination), "transaction destination already exists")
    os.rename(source, destination)
    sync_dir(source.parent)
    if source.parent != destination.parent:
        sync_dir(destination.parent)


def initial_journal(revision):
    return dict(abi=ABI, high=0, sha=revision, active="runtime", previous=None, pending=None)


def transaction_record(stage, raw, uid, gid):
    # Write-ahead phase record; rollback also checks actual rename locations
    # because a crash can occur before the next phase record reaches disk.
    scratch = stage / "transaction.next"
    if scratch.exists():
        scratch.unlink()
    put(scratch, canonical(raw), uid, gid, 0o400)
    os.replace(scratch, stage / "transaction.json")
    sync_dir(stage)


def read_info(admin, owner, manifest, check_acl):
    admin_directory(admin, owner, check_acl)
    info = json.loads(sealed_read(admin / "inventory.json", 262144, owner))
    expected = {
        **manifest,
        "supervisor-job.plist": digest(supervisor_plist()),
        "manual-operator.py": PRIOR_OPERATOR,
    }
    need(set(info) == {"code_inventory", "runtime_inventory", "python_inventory", "admin_pins"} and
         info["admin_pins"] == expected and info["python_inventory"] == PYTHON_INVENTORY and
         all(re.fullmatch("[a-f0-9]{64}", info[name]) for name in ("code_inventory", "runtime_inventory")),
         "staged inventory receipt differs")
    for name, pin in expected.items():
        need(digest(sealed_read(admin / name, owner=owner)) == pin, "staged code differs")
    expected_bootstrap = {key: manifest[name] for key, name in PIN_FIELDS.items()}
    need(json.loads(sealed_read(admin / "bootstrap.json", 4096, owner)) == expected_bootstrap,
         "staged bootstrap receipt differs")
    need(inventory(admin / "runtime", owner, check_acl) == info["runtime_inventory"],
         "staged runtime differs")
    need(inventory(admin/"python",owner,check_acl)==PYTHON_INVENTORY,"staged Python runtime differs")
    reviewed_revision(overlay_blobs(admin, owner))
    return info


def require_unexposed(admin, owner):
    for marker in ("generation.json", "exposure.json", "last-poll.json"):
        need(not os.path.lexists(admin / marker), "worker generation may have existed; no simple rollback")
    need(json.loads(sealed_read(admin / "admission.json", 4096, owner)) == {"phase": "stop"} and
         json.loads(sealed_read(admin / "release-state.json", 4096, owner)) == initial_journal(reviewed_revision(overlay_blobs(admin, owner))),
         "updater state changed; no simple rollback")
    need(os.readlink(admin / "app") == "runtime" and not any((admin / "versions").iterdir()),
         "updater already used; no simple rollback")


@contextmanager
def original_operator_lock(manager_parent):
    # Original operator locks its root-owned state parent directory. No private
    # files are opened; prevent a competing original local manager action.
    fd = os.open(manager_parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def tty_confirm(phrase):
    need(sys.stdout.isatty(), "private local administrator terminal required")
    with open("/dev/tty", "r") as tty:
        print("Type " + phrase + " to continue. Anything else cancels.", flush=True)
        need(tty.readline(100).rstrip("\n") == phrase, "cancelled")


def publish_stage(stage, source_code, live_admin, manager, manifest, owner, gid,
                  stopped_check, confirm, check_acl=lambda paths: None):
    """Stopped-state code publication draft. Never starts or installs a job."""
    admin_directory(stage, owner, check_acl)
    need(stat.S_IMODE(stage.stat().st_mode) == 0o700, "stage is not private")
    need(not os.path.lexists(live_admin) and not os.path.lexists(stage / "transaction.json") and
         not os.path.lexists(stage / "before"), "existing installation or transaction")
    with original_operator_lock(manager.parent):
        stopped_check()
        need(inventory(source_code, owner, check_acl) == PRIOR_INVENTORY and
             digest(sealed_read(manager, owner=owner)) == PRIOR_OPERATOR,
             "original code or manager changed")
        replacement = stage / "admin"
        info = read_info(replacement, owner, manifest, check_acl)
        require_unexposed(replacement, owner)
        check_overlay_tree(stage / "code", replacement / "runtime", overlay_blobs(replacement, owner), owner)
        need(inventory(stage / "code", owner, check_acl) == info["code_inventory"] and
             digest(sealed_read(stage / "manage.py", owner=owner)) == manifest["host_manager.py"],
             "staged replacement changed")
        need(len({path.stat().st_dev for path in [stage, source_code.parent, manager.parent]}) == 1,
             "publication requires one filesystem for atomic renames")
        confirm("INSTALL UPDATER KEEP STOPPED")
        stopped_check()
        before = stage / "before"
        before.mkdir(mode=0o700)
        os.chown(before, owner, gid)
        sync_dir(stage)
        record = dict(phase="prepared", code=info["code_inventory"],
                      manager=manifest["host_manager.py"], runtime=info["runtime_inventory"],
                      manifest=digest(canonical(manifest)))
        transaction_record(stage, record, owner, gid)
        # Preserve the updater lock inode across the rename. The new manager
        # cannot publish a new generation before this transaction completes.
        with (replacement / "update.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for src, dst, phase in [
                (source_code, before / "code", "old-code-retained"),
                (stage / "code", source_code, "new-code-selected"),
                (replacement, live_admin, "admin-selected"),
                (manager, before / "manage.py", "old-manager-retained"),
                (stage / "manage.py", manager, "new-manager-selected"),
            ]:
                move(src, dst)
                transaction_record(stage, {**record, "phase": phase}, owner, gid)
            stopped_check()
            need(inventory(source_code, owner, check_acl) == info["code_inventory"] and
                 digest(sealed_read(manager, owner=owner)) == manifest["host_manager.py"] and
                 read_info(live_admin, owner, manifest, check_acl) == info,
                 "publication verification failed; keep stopped")
            require_unexposed(live_admin, owner)
            check_overlay_tree(source_code, live_admin / "runtime", overlay_blobs(live_admin, owner), owner)
            transaction_record(stage, {**record, "phase": "committed-stopped"}, owner, gid)
    return record


def rollback_stage(stage, source_code, live_admin, manager, manifest, owner, gid,
                   stopped_check, confirm, check_acl=lambda paths: None):
    """Restore code only from an interrupted, never-exposed bootstrap."""
    admin_directory(stage, owner, check_acl)
    record = json.loads(sealed_read(stage / "transaction.json", 4096, owner))
    need(record["manifest"] == digest(canonical(manifest)) and
         record["manager"] == manifest["host_manager.py"], "unexpected transaction")
    before = stage / "before"
    admin_directory(before, owner, check_acl)
    with original_operator_lock(manager.parent):
        stopped_check()
        options = [p for p in (stage / "admin", live_admin, stage / "retired-admin")
                   if os.path.lexists(p)]
        need(len(options) == 1, "ambiguous administrator tree")
        admin = options[0]
        info = read_info(admin, owner, manifest, check_acl)
        require_unexposed(admin, owner)
        need(record["code"] == info["code_inventory"] and record["runtime"] == info["runtime_inventory"],
             "transaction inventory mismatch")
        # Never claim rollback after an authorized generation was exposed, even
        # when its process is gone. Operator must durably write exposure.json
        # before start/enable/enrollment and leave it across stop/reboot.
        with (admin / "update.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            require_unexposed(admin, owner)
            old = before / "code"
            old_manager = before / "manage.py"
            if os.path.lexists(old):
                need(inventory(old, owner, check_acl) == PRIOR_INVENTORY, "original code changed")
                if os.path.lexists(source_code):
                    need(inventory(source_code, owner, check_acl) == record["code"], "unknown live code")
            else:
                need(inventory(source_code, owner, check_acl) == PRIOR_INVENTORY, "original code lost")
            if os.path.lexists(old_manager):
                need(digest(sealed_read(old_manager, owner=owner)) == PRIOR_OPERATOR, "original manager changed")
                if os.path.lexists(manager):
                    need(digest(sealed_read(manager, owner=owner)) == record["manager"], "unknown live manager")
            else:
                need(digest(sealed_read(manager, owner=owner)) == PRIOR_OPERATOR, "original manager lost")
            confirm("ROLL BACK UPDATER KEEP STOPPED")
            stopped_check()
            if os.path.lexists(old_manager):
                if os.path.lexists(manager):
                    move(manager, stage / "retired-manager.py")
                move(old_manager, manager)
            if os.path.lexists(live_admin):
                move(live_admin, stage / "retired-admin")
            if os.path.lexists(old):
                if os.path.lexists(source_code):
                    move(source_code, stage / "retired-code")
                move(old, source_code)
            stopped_check()
            need(inventory(source_code, owner, check_acl) == PRIOR_INVENTORY and
                 digest(sealed_read(manager, owner=owner)) == PRIOR_OPERATOR and
                 not os.path.lexists(live_admin), "rollback verification failed; keep stopped")
            transaction_record(stage, {**record, "phase": "rolled-back-stopped"}, owner, gid)


def stopped(service_uid):
    """Refuse staging unless established jobs are absent; never stop one ourselves."""
    for label in (JOB_LABEL, SUPERVISOR):
        result = subprocess.run(["/bin/launchctl", "print", "system/" + label],
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env=ENV, timeout=10)
        need(result.returncode == 113, "job state not proven absent; stop via original operator")
    need(not os.path.lexists(JOB) and
         not os.path.lexists(Path("/Library/LaunchDaemons") / (SUPERVISOR + ".plist")),
         "job configuration still present; stop via original operator")
    # Interactive enrollment is not a launch job. The dedicated service UID
    # must have no processes before and after the copy.
    for match in ("-U", "-u"):
        process = subprocess.run(["/usr/bin/pgrep", match, str(service_uid), ".*"],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, env=ENV, timeout=10)
        need(process.returncode == 1, "service identity still has a process")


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


def verifier_account(service_gid):
    try:
        record = pwd.getpwnam("_mufflyupdate")
    except KeyError:
        return None
    need(400 <= record.pw_uid < 500 and record.pw_uid == record.pw_gid and
         record.pw_uid != service_gid and record.pw_shell == "/usr/bin/false" and
         restricted_memberships(record.pw_name, record.pw_gid, service_gid),
         "unexpected verifier account; no privilege change attempted")
    return record.pw_uid, record.pw_gid


def dscl(*args):
    return subprocess.run(["/usr/bin/dscl", ".", *args], env=ENV,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, timeout=20, check=True).stdout


def choose_uid(used, service_gid, uid_lookup=pwd.getpwuid, gid_lookup=grp.getgrgid):
    for candidate in range(499, 399, -1):
        if candidate == service_gid or candidate in used:
            continue
        try:
            uid_lookup(candidate)
            continue
        except KeyError:
            pass
        try:
            gid_lookup(candidate)
            continue
        except KeyError:
            return candidate
    raise ValueError("No unused restricted local UID/GID")


def provision_verifier(service_gid):
    # Invoked only by explicit, exact-digest-checked local administrator setup.
    # Reuse an exact validated existing account; never overwrite a partial or
    # conflicting entry. No password, SSH, admin group, home directory or key.
    existing = verifier_account(service_gid)
    if existing is not None:
        account, group = pwd.getpwnam("_mufflyupdate"), grp.getgrnam("_mufflyupdate")
        need(account.pw_dir == "/var/empty" and group.gr_gid == existing[1] and
             not group.gr_mem and b";DisabledUser;" in dscl("-read", "/Users/_mufflyupdate", "AuthenticationAuthority"),
             "existing verifier is not the reviewed disabled identity")
        return existing
    try:
        grp.getgrnam("_mufflyupdate")
        raise ValueError("Verifier group already exists; no overwrite")
    except KeyError:
        pass
    used = set()
    for table, field in (("Users", "UniqueID"), ("Users", "PrimaryGroupID"), ("Groups", "PrimaryGroupID")):
        for line in dscl("-list", "/" + table, field).splitlines():
            parts = line.split()
            need(len(parts) >= 2 and parts[-1].lstrip(b"-").isdigit(), "unexpected local directory record")
            used.add(int(parts[-1]))
    uid = choose_uid(used, service_gid)
    def create(record, fields):
        dscl("-create", record)
        for attr, value in fields:
            dscl("-create", record, attr, value)
    create("/Groups/_mufflyupdate", [("GeneratedUID", str(uuid.uuid4()).upper()),
           ("PrimaryGroupID", str(uid)), ("Password", "*")])
    create("/Users/_mufflyupdate", [("Password", "*"), ("AuthenticationAuthority", ";DisabledUser;"),
           ("IsHidden", "1"), ("UserShell", "/usr/bin/false"), ("NFSHomeDirectory", "/var/empty"),
           ("PrimaryGroupID", str(uid)), ("GeneratedUID", str(uuid.uuid4()).upper()), ("UniqueID", str(uid))])
    # Recheck that creation was isolated; on any failure, do not publish code or
    # silently delete or modify directory records. Operator can inspect locally.
    need(verifier_account(service_gid) == (uid, uid), "restricted verifier provisioning unconfirmed")
    return provision_verifier(service_gid)


def require_green_main_policy(bundle):
    tree = ast.parse(bundle["verify.py"])
    values = [node.value for node in tree.body if isinstance(node, ast.Assign) and
              len(node.targets) == 1 and isinstance(node.targets[0], ast.Name) and
              node.targets[0].id == "REVIEW_POLICY" and isinstance(node.value, ast.Constant)]
    need(len(values) == 1 and values[0].value == "green-tested-main" and TRUST <= bundle.keys(),
         "exact green-main authority and verified trust inputs required")


SMOKE_WORKER = """import {writeFileSync} from 'node:fs';
const [root,expected] = process.argv.slice(2);
if(process.getuid()!==Number(expected)||process.getgid()!==Number(expected))process.exit(9);
writeFileSync(root+'/private/ack-'+process.pid,JSON.stringify({pid:process.pid,uid:process.getuid()}),{flag:'wx',mode:0o600});
// No hardware/network module, no controller path. Even a killed installer
// cannot leave a permanent worker: never KeepAlive, bounded self-exit.
setTimeout(()=>process.exit(0),30000);
"""


def smoke_plist(label, scratch, uid):
    return plistlib.dumps(dict(
        Label=label, UserName="_mufflyupdate", GroupName="_mufflyupdate",
        ProgramArguments=[str(scratch / "node"), str(scratch / "smoke.mjs"), str(scratch), str(uid)],
        WorkingDirectory=str(scratch), RunAtLoad=True, KeepAlive=False, ExitTimeOut=5,
        Umask=0o077, StandardOutPath="/dev/null", StandardErrorPath="/dev/null",
    ))


def smoke_pid(result):
    need(result.returncode in (0, 113), "system launchd status not confirmed")
    if result.returncode == 113:
        return None
    if not re.search(rb"(?m)^\s*state = running$", result.stdout):
        return 0
    pids = re.findall(rb"(?m)^\s*pid = ([1-9][0-9]*)$", result.stdout)
    need(len(pids) == 1, "ambiguous test process")
    return int(pids[0])


def smoke_absent(cmd, status, uid, label, loaded, timeout=15):
    target = "system/" + label
    if loaded:
        # Attempt bootout even if launchctl status itself is broken.
        try:
            cmd("/bin/launchctl", "bootout", target)
        except BaseException:
            pass
    end = time.monotonic() + timeout
    while True:
        try:
            if status() is None and all(cmd("/usr/bin/pgrep", flag, str(uid), ".*").returncode == 1
                                        for flag in ("-U", "-u")):
                return
        except BaseException:
            pass
        if time.monotonic() >= end:
            raise ValueError("Local synthetic launchd cleanup unconfirmed; do not retry or install. Test label: " + label)
        time.sleep(.1)


def smoke_process_context(raw,uid,argv):
    expected=" ".join(argv).encode()
    return re.fullmatch(rb"[ \t]*"+str(uid).encode()+rb"[ \t]+"+
                        re.escape(expected)+rb"[ \t]*(?:\r?\n)?",raw) is not None


def mini_system_smoke(uid):
    # Isolated local OS compatibility smoke, NOT the full hosted rehearsal.
    # No production jobs, state/fabric paths, network writes, credentials or
    # privileged renderer. Copy an already pinned root-owned Node binary.
    need(os.geteuid() == 0 and uid != 0 and 400 <= uid < 500,
         "explicit local administrator smoke requires restricted verifier")
    node = sealed_read(CODE / "bin/node", owner=0)
    label = "local.muffly.installer-smoke." + secrets.token_hex(16)
    target = "system/" + label
    def cmd(*args):
        return subprocess.run(args, env=ENV, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=30)
    def status():
        return smoke_pid(cmd("/bin/launchctl", "print", target))
    need(status() is None, "test label unexpectedly exists")
    need(all(cmd("/usr/bin/pgrep", flag, str(uid), ".*").returncode == 1 for flag in ("-U", "-u")),
         "Verifier identity already has a process; no smoke")
    scratch = Path(tempfile.mkdtemp(prefix="muffly-installer-smoke-",dir="/private/var/tmp"))
    loaded = False
    try:
        os.chown(scratch,0,uid)
        scratch.chmod(0o750)
        (scratch/"private").mkdir(mode=0o700)
        os.chown(scratch/"private",uid,uid)
        put(scratch/"node",node,0,uid,0o550)
        put(scratch/"smoke.mjs",SMOKE_WORKER.encode(),0,uid,0o440)
        put(scratch/"job.plist",smoke_plist(label,scratch,uid),0,uid,0o640)
        need(cmd("/usr/bin/plutil","-lint",str(scratch/"job.plist")).returncode==0,"invalid local smoke plist")
        def wait_for(previous=None):
            end=time.monotonic()+20
            while time.monotonic()<end:
                n=status()
                if n and n != previous:
                    ack=scratch/"private"/("ack-"+str(n))
                    if ack.exists():
                        p=cmd("/bin/ps","-ww","-p",str(n),"-o","uid=,command=")
                        argv=[str(scratch/"node"),str(scratch/"smoke.mjs"),str(scratch),str(uid)]
                        # Match full UID/argv, then confirm launchd still reports
                        # this PID. A changed or disappearing PID is never accepted.
                        if (p.returncode==0 and smoke_process_context(p.stdout,uid,argv)
                            and json.loads(sealed_read(ack,128,uid))=={"pid":n,"uid":uid}
                            and status()==n):
                            return n
                time.sleep(.1)
            raise ValueError("Restricted system launchd smoke did not start")
        loaded = True  # bootstrap may publish before returning nonzero
        need(cmd("/bin/launchctl","bootstrap","system",str(scratch/"job.plist")).returncode==0,
             "system-domain fixture bootstrap failed")
        first=wait_for()
        need(cmd("/bin/launchctl","kickstart","-k",target).returncode==0,
             "system-domain fixture rotation failed")
        second=wait_for(first)
        need(second != first,"fixture PID did not rotate")
    finally:
        smoke_absent(cmd,status,uid,label,loaded)
        # No links/paths provided by service UID are followed; unlink temp tree
        # after verified absence. This path never contains controller material.
        shutil.rmtree(scratch)
    print("Verified isolated local system launchd start, restricted UID, restart and stop.")


def expected_release(raw,sha,layer_digest):
    # External independently verified public release pin; root only validates
    # bounded returned bytes from the fixed restricted verifier, never executes them.
    need(re.fullmatch("[a-f0-9]{40}",sha) and re.fullmatch("[a-f0-9]{64}",layer_digest),
         "missing independently verified initial release pins")
    need(0<len(raw)<=512*1024 and digest(raw)==layer_digest,"initial signed release differs")
    layer=json.loads(raw)
    need(type(layer) is dict and layer.get("sha")==sha,"initial release source differs")


def verifier_quiet(uid,timeout=0):
    end=time.monotonic()+timeout
    while True:
        if all(subprocess.run(["/usr/bin/pgrep",flag,str(uid),".*"],env=ENV,
                    stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,timeout=5).returncode==1 for flag in ("-U","-u")):
            return
        need(time.monotonic()<end,"restricted verifier process may remain; preserve scratch and do not install")
        time.sleep(.2)


def prove_initial_release(bundle,uid,sha,layer_digest):
    # This is performed after explicit owner trust and account provisioning,
    # while the old Lighting service is still running. No root network parser
    # or root execution of network code. Pinned verifier source and public
    # trust bytes are copied into root-owned restricted scratch.
    need(os.geteuid()==0 and 400<=uid<500 and TRUST<=bundle.keys(),
         "restricted release proof required")
    need(re.fullmatch("[a-f0-9]{40}",sha) and re.fullmatch("[a-f0-9]{64}",layer_digest),
         "missing independently verified initial release pins")
    verifier_quiet(uid)
    scratch=Path(tempfile.mkdtemp(prefix="muffly-release-proof-",dir="/private/var/tmp"))
    try:
        os.chown(scratch,0,uid);scratch.chmod(0o750)
        for name in ("verify.py","release.py","release.yml","ci.yml","roots.jsonl","gh"):
            put(scratch/name,bundle[name],0,uid,0o550 if name=="gh" else 0o440)
        result=subprocess.run([PYTHON_SOURCE/"bin/python3.9","-ISB",scratch/"verify.py","0",
                               reviewed_revision(bundle)],
                              cwd=scratch,env={**ENV,"HOME":"/var/empty"},user=uid,group=uid,
                              extra_groups=[],umask=0o077,start_new_session=True,stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=240)
        # All output from the fixed verifier is a bounded canonical layer.
        need(result.returncode==0,"initial signed release verification failed; old service unchanged")
        expected_release(result.stdout,sha,layer_digest)
    finally:
        # subprocess.run reaps its direct child on timeout; any fixed curl/gh
        # helper has its own bounded timeout. Wait for both real/effective UID
        # absence before deletion. Unknown preserves scratch, fails closed.
        verifier_quiet(uid,35)
        shutil.rmtree(scratch)
    print("Verified exact initial Muffly signed release under restricted verifier UID.")


def verified_snapshot_helper():
    # Only the already-installed exact root-owned predecessor; execute no
    # packet or network code as administrator.
    import runpy
    need(digest(sealed_read(CONTROL_MANAGER,owner=0))==PRIOR_OPERATOR,"unknown prior snapshot helper")
    acl_free([CONTROL_MANAGER])
    old=runpy.run_path(str(CONTROL_MANAGER))
    target=CONTROL_MANAGER.parent/"updater-preinstall-snapshot"
    need(not os.path.lexists(target),"prior private snapshot exists; local review required")
    old["vault"]()
    return old,target


def protected_snapshot(account):
    # Reuse the verified installed predecessor's already reviewed snapshot
    # and FileVault checks only after worker absence and read-only idle proof.
    # No content or digest is emitted, no external copy or automatic restore.
    stopped(account.pw_uid)
    old,target=verified_snapshot_helper()
    state=CONTROL_MANAGER.parent/"controller"
    old["private_tree"](state,account.pw_uid)
    old["snapshot"](state,target,account.pw_uid)
    old["private_tree"](target,0)
    need(old["inventory"](state,account.pw_uid)==old["inventory"](target,0),
         "protected snapshot changed; leave stopped")
    for directory in [p for p in target.rglob("*") if p.is_dir()]+[target,target.parent]:
        sync_dir(directory)
    stopped(account.pw_uid)
    print("Created protected local pre-updater controller snapshot; never automatically restored.")


def original_stop_and_verify(account):
    # Execute only the already installed, verified old root operator. This
    # potentially stops an active routine, exactly as the requested local stop;
    # new service activation can never happen if private readiness is uncertain.
    need(inventory(CODE, 0, acl_free) == PRIOR_INVENTORY and
         digest(sealed_read(CONTROL_MANAGER, owner=0)) == PRIOR_OPERATOR,
         "unknown predecessor; no stop or install")
    acl_free([CONTROL_MANAGER])
    subprocess.run([PYTHON_SOURCE / "bin/python3.9", "-ISB", CONTROL_MANAGER, "stop"],
                   env=ENV, timeout=60, check=True)
    stopped(account.pw_uid)


def private_readiness_metadata(uid,stopped_already=False):
    suffix="; leave stopped" if stopped_already else "; old service unchanged"
    controller = CONTROL_MANAGER.parent / "controller"
    for path in (controller, controller / "lighting"):
        st=path.lstat()
        need(stat.S_ISDIR(st.st_mode) and st.st_uid==uid and stat.S_IMODE(st.st_mode)==0o700,
             "Untrusted private directory"+suffix)
    need(not any(f.name.endswith(("-journal", "-wal", "-shm"))
                 for f in (controller / "lighting").iterdir()), "Interrupted database transaction"+suffix)


def preflight_idle(bundle, uid,stopped_already=False):
    private_readiness_metadata(uid,stopped_already)
    suffix="; leave stopped" if stopped_already else "; old service unchanged"
    # Fixed CHECK from the already-reviewed standalone package. Run only as
    # the restricted service UID: local read-only validation, no secret output.
    raw = bundle["remote-consent-check.mjs"]
    p = subprocess.run([CODE / "bin/node", "--input-type=module", "-e", raw.decode()],
                       env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "MINI_CONTROLLER": str(CONTROL_MANAGER.parent / "controller"),
                            "HOME": str(CONTROL_MANAGER.parent / "controller"), "LC_ALL": "C", "TOKIO_WORKER_THREADS": "2"},
                       cwd=CODE / "app", user=uid, group=uid, extra_groups=[], umask=0o077,
                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=20)
    need(p.returncode == 0 and len(p.stdout) <= 128, "Private readiness unconfirmed"+suffix)
    rows = json.loads(p.stdout)
    need(type(rows) is list and len(rows) == 4 and type(rows[0]) is int and rows[0] > 0 and
         type(rows[1]) is int and 0 <= rows[1] <= 4 and type(rows[2]) is bool and rows[3] is True,
         "Lighting has uncertain, active or imminent work"+suffix)


def assemble_review(destination, source, overlay, trust=None):
    """Assemble public code inputs for independent review; run as ordinary user."""
    need(os.geteuid() != 0, "assemble review as ordinary user")
    source = source.resolve(strict=True)
    repo = source.parent.parent.parent
    blobs = {}
    for key in MODULES:
        path = source / key
        if not path.exists():
            path = source.parent / key
        if key == "ci.yml":
            path = repo / ".github/workflows/ci.yml"
        blobs[key] = sealed_read(path, 512 * 1024)
    need(set(path.name for path in overlay.iterdir()) == set(OVERLAY), "overlay has unexpected or missing files")
    for key in OVERLAY:
        blobs[key] = sealed_read(overlay / key, 512 * 1024)
    reviewed_revision(blobs)
    if trust is not None:
        binary, roots = trust
        blobs["gh"] = sealed_read(binary)
        blobs["roots.jsonl"] = sealed_read(roots, 512 * 1024)
        need(digest(blobs["gh"]) == GH_HASH and digest(blobs["roots.jsonl"]) == ROOTS_HASH, "unexpected approved trust files")
    destination.mkdir(mode=0o700)
    pins = {key: digest(data) for key, data in blobs.items()}
    for key, data in blobs.items():
        put(destination / key, data, os.geteuid(), os.getegid(), 0o500 if key == "gh" else 0o600)
    manifest = canonical(pins)
    put(destination / "review.json", manifest, os.geteuid(), os.getegid(), 0o600)
    print("Review packet manifest SHA-256", digest(manifest))
    print("Bootstrap source SHA-256", digest(sealed_read(source / "bootstrap.py", 512 * 1024)))


def admin_action(args):
    return ((len(args)==4 and args[1] in ("stage","install","publish","rollback")) or
            (len(args)==6 and args[1]=="install-and-enable" and
             re.fullmatch("[a-f0-9]{40}",args[4]) and re.fullmatch("[a-f0-9]{64}",args[5])))


def main():
    if len(sys.argv) in (4, 6) and sys.argv[1] == "assemble":
        trust = (Path(sys.argv[4]), Path(sys.argv[5])) if len(sys.argv) == 6 else None
        return assemble_review(Path(sys.argv[2]), Path(__file__).resolve().parent, Path(sys.argv[3]), trust)
    need(sys.platform == "darwin" and os.geteuid() == 0 and sys.flags.isolated and
         sys.flags.no_site and admin_action(sys.argv),
         "independently pinned administrator invocation required")
    os.umask(0o077)
    pins, bundle = approved_bundle(Path(sys.argv[2]), sys.argv[3])
    require_final_profile(bundle)
    # No downloaded release code executes as root. Publication/rollback occur stopped;
    # normal combined install has separate owner trust, proof and physical consent.
    for path in [CODE.parent, CONTROL_MANAGER.parent, JOB.parent]:
        admin_directory(path, 0, acl_free)
    account = pwd.getpwnam("_mufflylighting")
    need(400 <= account.pw_uid < 500 and account.pw_gid == account.pw_uid and
         account.pw_shell == "/usr/bin/false", "unexpected service identity")
    action = sys.argv[1]
    verifier = None
    if action in ("stage","install","install-and-enable"):
        # Verify the protected reviewed source before any production stop or
        # new account. If Apple updated it since approval, do not migrate.
        verify_python_source()
    if action == "install-and-enable":
        require_green_main_policy(bundle)
        need(not os.path.lexists(ADMIN) and not os.path.lexists(STAGE), "prior staging or installation exists")
        tty_confirm("AUTHORIZE TESTED MAIN AND REMOTE LIGHTING")
        # Verify old immutable code before copying Node or provision; production
        # worker is still running. Smoke uses only a separate non-Lighting UID.
        need(inventory(CODE,0,acl_free)==PRIOR_INVENTORY and
             digest(sealed_read(CONTROL_MANAGER,owner=0))==PRIOR_OPERATOR,
             "unknown predecessor; no smoke or install")
        verifier = provision_verifier(account.pw_gid)
        mini_system_smoke(verifier[0])
        prove_initial_release(bundle,verifier[0],sys.argv[4],sys.argv[5])
        # Preflight while old service remains live to avoid knowingly stopping
        # an active fade. The previous operator has no maintenance admission
        # fence, so avoid concurrent phone commands during this local ceremony.
        preflight_idle(bundle,account.pw_uid)
        verified_snapshot_helper()  # fail FileVault/existing snapshot before stopping
        original_stop_and_verify(account)
        preflight_idle(bundle,account.pw_uid,True)
        protected_snapshot(account)
    else:
        stopped(account.pw_uid)
    if action in ("stage", "install", "install-and-enable"):
        need(not os.path.lexists(ADMIN) and not os.path.lexists(STAGE), "prior staging or installation exists")
        if action != "install-and-enable":
            verifier = verifier_account(account.pw_gid) if TRUST <= bundle.keys() else None
        stage_code(STAGE, CODE, CONTROL_MANAGER, bundle, pins, 0, account.pw_gid,
                   verifier=verifier, check_acl=acl_free)
        stopped(account.pw_uid)
        print("Staged code only; live installation unchanged. Independent installation/rehearsal still required.")
        if verifier is None:
            print("No separately approved restricted verifier identity and trust bundle; updates remain unavailable.")
    if action in ("install", "publish", "rollback", "install-and-enable"):
        fn = rollback_stage if action == "rollback" else publish_stage
        fn(STAGE, CODE, ADMIN, CONTROL_MANAGER, pins, 0, account.pw_gid,
           lambda: stopped(account.pw_uid), tty_confirm, acl_free)
        print("Code transaction complete; Lighting and updater remain stopped.")
    if action == "install-and-enable":
        # Publication has completed and verified the new fixed manager bytes.
        # It owns the separate physical consent ceremony; cancellation leaves
        # no generation or installed jobs. No release code runs as root.
        need(digest(sealed_read(CONTROL_MANAGER, owner=0)) == pins["host_manager.py"],
             "new manager pin changed")
        subprocess.run([PYTHON, "-ISB", CONTROL_MANAGER, "enable"],
                       env=ENV, timeout=120, check=True)


if __name__ == "__main__":
    main()
