"""Reproduce the exact already-reviewed merged remote-only overlay as inert bytes."""
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import sys
import tarfile

REVISION = '778b1e309c45023eb844092b802ad3c00bc5926f'
ARCHIVE_SHA = '48559b86ea3506685bcbdc3601d9abbacfce241666fff36ac398e2743093d6d3'
ARCHIVE_SIZE = 60600257
OVERLAY = {'remote-transport.js': 'app/transport.js', 'remote-authorize.js': 'app/authorize.js', 'remote-known-key.js': 'app/known-key.js', 'remote-serve.js': 'app/serve.js', 'remote-controlled.mjs': 'app/controlled.mjs', 'remote-locked.plist': 'com.muffly.lighting.plist', 'remote-revision': 'REVISION', 'remote-README.md': 'app/README.md', 'remote-PROTOCOL.md': 'app/PROTOCOL.md'}
EXPECTED = {'remote-transport.js': '4c0835cf6850c3efc3d50c00902ee0cc59efba761888185b57c271da72fd82ff', 'remote-authorize.js': '36d0f07b8b946f8a3890f8841604f956b75c22e5ad2dc00662fece9b8534e974', 'remote-known-key.js': '8ec20612f267539963b339a018fcbf4ee534a0ee77a7ac3e33dc572d241eebab', 'remote-serve.js': '0deae63fda95ff085bb1dc2d9ca8528901be042cce4bc7785096819d089cc2f7', 'remote-controlled.mjs': '2c34c195cdf57fb896400dcc3277250f9c1b9ae0e42438b3eb941cd399c43f43', 'remote-locked.plist': '56c575388244e2e008968de37baa985c7d1708bd2ae10b6ab5403bc52ecb93ab', 'remote-revision': '7c4024a0cff30019cd8a4453e7582d920025a401bf924411a2cabc7c03c7578b', 'remote-README.md': '454b20a8917b3c8dab766d79f61df0090ea2c125114fd9f56f8ed60b7cb2cd2a', 'remote-PROTOCOL.md': '7c153ffc78026a38f6ef5e8bbc1a40eb3feeb0dcb50a773e26e962e44c20a596'}

def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def assemble(archive, destination):
    require(os.geteuid() != 0, "review assembly must be unprivileged")
    fd = os.open(archive, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        st = os.fstat(stream.fileno())
        require(stat.S_ISREG(st.st_mode) and st.st_size == ARCHIVE_SIZE, "unexpected archive")
        raw = stream.read(ARCHIVE_SIZE + 1)
    require(len(raw) == ARCHIVE_SIZE and digest(raw) == ARCHIVE_SHA, "exact approved archive required")
    data = {}
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:gz") as tar:
        for key, name in OVERLAY.items():
            member = tar.getmember(name)
            require(member.isfile() and 0 < member.size <= 512 * 1024, "unexpected overlay member")
            data[key] = tar.extractfile(member).read()
            require(digest(data[key]) == EXPECTED[key], "reviewed member differs")
    require(data["remote-revision"] == (REVISION + "\n").encode(), "wrong merged revision")
    destination.mkdir(mode=0o700)
    for key, blob in data.items():
        with (destination / key).open("xb") as f:
            f.write(blob)
    print("Exact merged remote overlay", REVISION, json.dumps(EXPECTED, sort_keys=True))


if __name__ == "__main__":
    require(len(sys.argv) == 3, "Usage: reviewed-code-only-archive new-overlay-directory")
    assemble(Path(sys.argv[1]), Path(sys.argv[2]))
