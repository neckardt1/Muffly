"""One optional, prepaid Secure Cloud renderer per selected owner's import."""
from base64 import b64encode
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from http.client import HTTPSConnection
from ipaddress import ip_address
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
from threading import Event, Lock, Thread
import time
from uuid import UUID, uuid4

from heic import complete_export
from metrics import emit, timed

CONFIG = Path.home()/'.config/runpod'
STATE = Path.home()/'.local/state/muffly-render'
GPU = 'NVIDIA RTX A5000'
PRICE = 0.30
LEASE = 75*60
IDLE = 45
# Padded for startup, provider shutdown grace and 10 GB of ephemeral disk.
BUDGET = 1.00


def require(ok):
    if not ok:
        raise ValueError('GPU unavailable')


def private(path):
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_uid==os.getuid() and st.st_nlink==1 and stat.S_IMODE(st.st_mode)==0o600)
    return path.read_text().strip()


def api(path, method='GET', body=None, once=None):
    # A fixed origin, no redirects, no credentials in arguments, files or logs.
    client = HTTPSConnection('api.runpod.io',timeout=30 if once else 12)
    try:
        headers = {'Authorization':'Bearer '+private(CONFIG/'api-key'),'Content-Type':'application/json'}
        if once:
            headers['Idempotency-Key'] = once
        client.request(method,'/v2/'+path,body=None if body is None else json.dumps(body),headers=headers)
        response = client.getresponse()
        data = response.read()
        if response.status==404 and method=='GET' and path.startswith('pods/'):
            return None
        require(response.status in (200,201,204))
        result = json.loads(data) if data else {}
        if path=='billing/balance':
            require(abs(parsedate_to_datetime(response.getheader('Date')).timestamp()-time.time())<10)
        return result
    finally:
        client.close()


def inventory(name):
    result = api('pods')
    require(not result.get('pagination',{}).get('hasNextPage'))
    matches = [p for p in result['pods'] if p['name']==name]
    require(len(matches)<=1)
    return matches[0]['id'] if matches else None


def preflight():
    require((PRICE+.01)*(LEASE+300)/3600 < BUDGET)
    balance = api('billing/balance')
    require(balance['billingMode']=='PREPAID' and balance['balanceAmount']>=BUDGET)
    catalog = api('catalog/gpus?include=AVAILABILITY&product=POD&count=1&cloud=SECURE')
    require(any(g['id']==GPU and g['secure'] and g.get('availability') in ('LOW','MEDIUM','HIGH')
                and 0<g['price']['secure']<=PRICE for g in catalog['gpus']))


def cleanup(folder):
    """Only delete the pod matching our durable random name and recorded ID."""
    record = folder/'active'
    if not record.exists():
        return True
    name = private(record)
    require(re.fullmatch(r'muffly-[0-9a-f]{32}',name))
    (folder/'identity').unlink(missing_ok=True)
    ident = folder/'id'
    pid = private(ident) if ident.exists() else inventory(name)
    if pid:
        require(re.fullmatch(r'[a-zA-Z0-9_-]{4,80}',pid))
        pod = api('pods/'+pid)
        if pod:
            require(pod['name']==name and pod['id']==pid and pod['cloud']=='SECURE' and pod['gpu']['id']==GPU)
            api('pods/'+pid,'DELETE')
        if api('pods/'+pid) is not None:
            return False
    # A lost POST reply may precede listing visibility. Keep the watchdog and
    # retry on restart instead of declaring an unknown creation cleaned up.
    if not pid and time.time()-record.stat().st_mtime < 120:
        return False
    if inventory(name):
        return False
    record.unlink(missing_ok=True)
    print('Photo GPU release verified',flush=True)
    return True


def recover(folder):
    try:
        return cleanup(folder)
    except Exception:
        return False


class Lease:
    def __init__(self, folder):
        self.folder = folder
        self.name = 'muffly-'+uuid4().hex
        self.stop = Event()
        self.deadline = time.monotonic()+LEASE
        self.last = time.monotonic()
        self.ssh = None
        self.streaming = set()
        self.thread = Thread(target=self.start,daemon=True)

    def start(self):
        try:
            preflight()
            f = self.folder
            require(not self.stop.is_set() and not inventory(self.name))
            subprocess.run(['ssh-keygen','-q','-t','ed25519','-N','','-C','ephemeral',
                            '-f',str(f/'identity')],check=True,capture_output=True,timeout=10)
            public = ' '.join((f/'identity.pub').read_text().split()[:2])
            code = b64encode(Path(__file__).with_name('runpod-render.py').read_bytes()).decode()
            encoder = b64encode(Path(__file__).with_name('heic.py').read_bytes()).decode()
            script = (Path(__file__).with_name('runpod-boot.sh').read_text().replace('RENDER_CODE',code)
                      .replace('ENCODER_CODE',encoder).replace('RENDER_PUBLIC',public))
            # Independent of this process, armed before creating billable resources.
            subprocess.run(['systemd-run','--user','--quiet','--unit='+self.name,'--on-active='+str(LEASE)+'s',
                '--timer-property=AccuracySec=1s','--property=RuntimeMaxSec=450',
                sys.executable,'-B',str(Path(__file__).resolve()),'cleanup',f.name],
                capture_output=True,timeout=10,check=True)
            subprocess.run(['systemctl','--user','is-active','--quiet',self.name+'.timer'],
                           capture_output=True,timeout=8,check=True)
            require(not self.stop.is_set())
            (f/'active').write_text(self.name)
            deadline = int(time.time()+LEASE+60)
            body = dict(name=self.name,image='ubuntu:26.04',cloud='SECURE',gpu=dict(id=GPU,count=1),
                disk=10,ports=['2222/tcp'],mounts={},startJupyter=False,startSsh=False,globalNetworking=False,
                env={'NVIDIA_DRIVER_CAPABILITIES':'compute,utility,graphics'},
                entrypoint=['/usr/bin/timeout','-k','3',str(LEASE),'/bin/bash','-c'],cmd=[script],
                stopAt=datetime.fromtimestamp(deadline,timezone.utc).isoformat().replace('+00:00','Z'),
                restarts={'policy':'NEVER','terminateOnExit':True})
            p = api('pods','POST',body,self.name)
            require(p['name']==self.name and re.fullmatch(r'[a-zA-Z0-9_-]{4,80}',p['id']))
            (f/'id').write_text(p['id'])
            require(p['cloud']=='SECURE' and p['gpu']['count']==1 and p['gpu']['id']==GPU and p['disk']==10
                    and not p.get('locked') and not any((p.get('mounts') or {}).values()) and 0<p['cost']<=PRICE+.004
                    and datetime.fromisoformat(p['stopAt'].replace('Z','+00:00')).timestamp()<=deadline+1
                    and p['restarts']['policy']=='NEVER' and p['restarts']['terminateOnExit'] is True)
            print('Photo GPU leased, USD/hour',p['cost'],flush=True)
            self.connect(p['id'])
        except Exception:
            self.stop.set()
            print('Photo GPU unavailable, using local export',flush=True)
            self.release()

    def connect(self, pid):
        for _ in range(48):
            if self.stop.wait(5):
                return
            p = api('pods/'+pid)
            require(p and p['name']==self.name and p['status'] not in ('EXITED','TERMINATED','FAILED'))
            port = next((v for v in (p.get('runtime') or {}).get('ports',[]) if v['private']==2222 and v['type']=='tcp'),None)
            if not port:
                continue
            require(ip_address(port['ip']).is_global and 0<int(port['public'])<=65535)
            # Pin the ephemeral worker's host key through the authenticated control plane.
            try:
                status = api('pods/'+pid+'/exec','POST',dict(command=['/bin/cat','/run/photo-ready'],timeoutSeconds=8))
            except Exception:
                continue
            if status.get('exitCode')!=0:
                continue
            key = status['stdout'].split()
            require(key[0]=='ssh-ed25519' and re.fullmatch(r'[a-zA-Z0-9+/=]{60,120}',key[1]))
            host = self.folder/'host'
            host.write_text(self.name+' ssh-ed25519 '+key[1]+'\n')
            self.ssh = ['ssh','-F','/dev/null','-oBatchMode=yes','-oIdentitiesOnly=yes','-oIdentityAgent=none',
                        '-oConnectTimeout=6','-oStrictHostKeyChecking=yes','-oHostKeyAlias='+self.name,
                        '-oUserKnownHostsFile='+str(host),'-i',str(self.folder/'identity'),
                        '-p',str(port['public']),'renderphoto@'+port['ip'],'render']
            print('Photo GPU ready',flush=True)
            return
        raise TimeoutError()

    def release(self):
        for file in ('identity','identity.pub','host'):
            (self.folder/file).unlink(missing_ok=True)
        if recover(self.folder):
            subprocess.run(['systemctl','--user','stop',self.name+'.timer'],capture_output=True,timeout=8)
        else:
            print('Photo GPU cleanup pending, watchdog armed',flush=True)

    def close(self):
        self.stop.set()
        self.thread.join()
        self.release()

    def export(self, source, xmp, target):
        """Concurrent streams, one file per session. Check the framed HEVC still returned by the shared renderer."""
        if self.stop.is_set() or not self.ssh or time.monotonic()+200>=self.deadline:
            return False
        self.streaming.add(source)
        try:
            image = source.read_bytes()
            settings = xmp.read_bytes()
            header = f'{source.suffix[1:]} {len(settings)} {len(image)}\n'.encode()
            with timed('gpu_export',bytes=len(image)) as stats:
                p = subprocess.run(self.ssh,input=header+settings+image,timeout=190,capture_output=True,check=True)
                info, data = p.stdout.split(b'\n',1)
                ms,size = map(int,info.split())
                require(0<ms<165000 and size==len(data) and complete_export(data))
                stats.update(render_ms=ms,returned=size)
                target.write_bytes(data)
            return True
        except Exception as error:
            emit('gpu_fallback',ms=0,error=type(error).__name__)
            self.stop.set()
            return False
        finally:
            self.last = time.monotonic()
            self.streaming.discard(source)


class Renderer:
    """The VPS keeps rendering while a batch warms up. No waiting across decisions."""
    def __init__(self):
        self.lock = Lock()
        self.lease = None
        self.owner = None
        try:
            # Only the systemd worker owns this state. A new process cannot
            # reuse a crashed predecessor's key or accidentally renew its spend.
            for key in STATE.glob('*/identity'):
                key.unlink(missing_ok=True)
            for marker in STATE.glob('*/active'):
                if not recover(marker.parent):
                    return
            path = CONFIG/'photo-owner'
            owner = str(UUID(private(path)))
            self.enabled_at = path.stat().st_mtime
            self.owner = owner
        except (OSError,ValueError):
            pass  # No operator opt-in, or recovery in progress.

    def for_job(self, job):
        try:
            if not self.owner or self.owner!=job.get('owner') or not job.get('directed_since'):
                return None
            if job['directed_since']<=self.enabled_at or job.get('direction') is None:
                return None
            if not job['direction'] and Path(job['raw']).suffix not in ('.arw','.dng'):
                return None  # Original phone copies stay local.
            folder = STATE/str(UUID(job['batch']))
            with self.lock:
                if not self.lease:
                    # A cold boot takes roughly ten local exports. Keep shorter
                    # queues local. This directory reserves one lease across restarts.
                    if not job.get('large_batch') or folder.exists() or any(STATE.glob('*/active')):
                        return None
                    folder.mkdir(mode=0o700,parents=True)
                    lease = Lease(folder)
                    lease.thread.start()
                    self.lease = lease
                if folder==self.lease.folder:
                    self.lease.last = time.monotonic()
                    return self.lease.export
        except Exception as error:
            emit('gpu_fallback',ms=0,error=type(error).__name__)
        return None

    def tick(self, finished=None):
        with self.lock:
            lease = self.lease
            if not lease:
                return False
            now = time.monotonic()
            if not (lease.stop.is_set() or finished==lease.folder.name or
                    now>=lease.deadline or (not lease.streaming and now-lease.last>IDLE)):
                return True
            self.close()
        return False

    def close(self):
        if self.lease:
            lease,self.lease = self.lease,None
            try:
                lease.close()
            except Exception:
                print('Photo GPU cleanup deferred to watchdog',flush=True)


if __name__=='__main__':
    os.umask(0o077)
    if len(sys.argv)!=3 or sys.argv[1]!='cleanup':
        sys.exit(2)
    folder = STATE/str(UUID(sys.argv[2]))
    for _ in range(12):
        if recover(folder):
            sys.exit(0)
        time.sleep(10)
    sys.exit(1)
