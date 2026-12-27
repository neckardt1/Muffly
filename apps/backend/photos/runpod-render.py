"""Forced SSH command on the disposable worker. One full export per connection."""
import fcntl
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import time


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
            p = subprocess.run(['darktable-cli',source,'edit.xmp','out.jpg','--core','--library',':memory:',
                '--conf','plugins/imageio/format/jpeg/quality=95','--conf','opencl=true',
                '--conf','opencl_device_priority=*/*/*/*/*','-d','perf'],cwd=directory,
                env=dict(os.environ,OMP_NUM_THREADS='2',OMP_THREAD_LIMIT='2',OPENBLAS_NUM_THREADS='1'),
                capture_output=True,timeout=160,check=True)
            elapsed = round(1000*(time.monotonic()-start))
        if not any(b'processed' in line and b'on GPU' in line for line in (p.stdout+p.stderr).splitlines()):
            raise RuntimeError('OpenCL inactive')
        return elapsed,(directory/'out.jpg').read_bytes()


if __name__=='__main__':
    os.umask(0o077)
    try:
        ms,data = render(sys.stdin.buffer)
        sys.stdout.buffer.write(f'{ms} {len(data)}\n'.encode()+data)
    except Exception:
        sys.exit(1)
