"""Forced SSH command on the disposable worker. One full export per connection."""
import fcntl
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import time

# Python runs in isolated mode. Only the root-owned renderer directory is trusted.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from heic import render_heic


def render(stream):
    ext, n, size = stream.readline(80).decode('ascii').split()
    if ext not in ('arw','dng','heic','heif','jpg','jpeg') or not (0 < int(n) < 8192 and 0 < int(size) <= 50*1024**2):
        raise ValueError('input')
    with TemporaryDirectory() as tmp:
        directory = Path(tmp)
        source = 'input.' + ext
        if ((directory/'edit.xmp').write_bytes(stream.read(int(n))) != int(n) or
                (directory/source).write_bytes(stream.read(int(size))) != int(size)):
            raise ValueError('short input')
        # Serialize OpenCL work and kernel cache writes. Other connections can
        # upload and return their files while this process holds the device.
        with (Path.home()/'.render.lock').open('a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX)
            start = time.monotonic()
            target = directory/'out.heic'
            render_heic(directory,source,target,[],gpu=True)
            elapsed = round(1000*(time.monotonic()-start))
        return elapsed,target.read_bytes()


if __name__=='__main__':
    os.umask(0o077)
    try:
        ms,data = render(sys.stdin.buffer)
        sys.stdout.buffer.write(f'{ms} {len(data)}\n'.encode()+data)
    except Exception:
        sys.exit(1)
