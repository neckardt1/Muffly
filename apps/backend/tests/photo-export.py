"""Exercise the real worker error boundary with synthetic input and no live services."""
from contextlib import redirect_stdout, redirect_stderr
import io
import json
import struct
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import uuid4

import heic
import metrics
import report
import worker


def check(expected, fail='', stdout=b'', stderr=b'', retry=False):
    secret = b'private-fixture'
    job = dict(stage='developing', retry=retry, ticket='private-ticket', prefix='private-path/',
               raw='private-path/private-file.arw', result='private-path/result.heic',
               owner='private-owner', batch='private-batch', frame=4, batch_edit=True, direction=dict(ev=0.2))
    updates = []

    def db(query):
        if query.startswith('select'):
            return '[]'
        updates.append(query)
        return '1'

    def command(args, cwd, **kwargs):
        assert kwargs['capture_output'] and kwargs['check']
        if args[0] == fail or (fail in ('-overwrite_original', '-j') and fail in args):
            raise subprocess.CalledProcessError(1, args, output=stdout+secret, stderr=stderr+secret)
        if args[0] == 'darktable-cli':
            header = b'\x89PNG\r\n\x1a\n'+bytes(8)+struct.pack('>II',6000,4000)+b'\x10\x02'
            (cwd/'export.png').write_bytes(secret if fail=='png' else header)
        elif args[0] == 'heif-enc':
            (cwd/'result.heic').write_bytes(secret)
        elif '-j' in args:
            return subprocess.CompletedProcess(args, 0, stdout=stdout)
        return subprocess.CompletedProcess(args, 0)

    output, errors = io.StringIO(), io.StringIO()
    with patch.object(worker, 'db', db), patch.object(worker, 'storage', return_value=secret) as storage, \
         patch('develop.sandbox', return_value=[]), patch.object(subprocess, 'run', command), \
         redirect_stdout(output), redirect_stderr(errors):
        worker.run_job(json.dumps(job))
        lines = output.getvalue().splitlines()
        summary = io.StringIO()
        with redirect_stdout(summary):
            report.summarize(lines, 5)
    storage.assert_called_once_with(job, job['raw'])
    assert sum("stage='failed'" in sql for sql in updates)==1
    assert 'ticket=null,until_at=null' in updates[-1]
    assert 'private' not in output.getvalue() and not errors.getvalue()
    events = [json.loads(line[6:]) for line in lines]
    assert [(e['phase'], e['error']) for e in events if 'error' in e] == [
        ('darktable_export', expected), ('edit', expected)]
    assert expected in summary.getvalue() and 'private' not in summary.getvalue()
    assert all(e['trace']==metrics.batch_tag(job['owner'],job['batch']) and e['frame']==4 for e in events)
    assert all(e['codec']=='HEIC' for e in events)
    return lines


first = check('RawDecodeError', 'darktable-cli', stdout=b'[rawspeed] (input) I/O error: ')
check('UnsupportedCameraError', 'darktable-cli', stderr=b'[rawspeed] Unsupported camera model for ')
check('RawDecodeError', 'darktable-cli', stdout=b'[rawspeed] input corrupt: no decoder ')
check('RawDecodeError', 'darktable-cli', stderr=b'[libraw_open] detected unsupported image ')
check('DarktableError', 'darktable-cli', stdout=b'[rawspeed] warning ', stderr=b'unspecified failure ')
check('PngExportError', 'darktable-cli', stderr=b'libpng error: ')
check('PngExportError', 'png')
check('HeicEncodeError', 'heif-enc', stderr=b'[rawspeed] Unsupported camera model for ')
second = check('HeicMetadataError', '-overwrite_original')
check('HeicValidationError', '-j')
check('HeicValidationError', stdout=b'invalid private-json')
check('HeicProfileError', stdout=b'[{"ProfileDescription":"private-profile"}]')
check('HeicValidationError', stdout=b'[{"ProfileDescription":"sRGB","MajorBrand":"invalid"}]')


# A second owner can supply the very same batch UUID. Never join by age or size.
owner,other,batch = map(str,(uuid4(),uuid4(),uuid4()))
def scoped(lines, actor):
    return [line.replace(metrics.batch_tag('private-owner','private-batch'),
                         metrics.batch_tag(actor,batch)) for line in lines]


foreign = scoped(second,other)
again = check('RawDecodeError', 'darktable-cli', stderr=b'[rawspeed] input corrupt: ', retry=True)
lines = scoped(first,owner)+foreign+scoped(again,owner)
lines.append('photo '+json.dumps(dict(attempt='0123456789ab', trace=metrics.batch_tag(owner,batch),
    phase='edit',error='private/path',bytes='private',message='private')))
journal = subprocess.CompletedProcess([],0,stdout='\n'.join(lines),stderr='')
with patch.object(report,'db',return_value='{}'), patch.object(subprocess,'run',return_value=journal):
    out = io.StringIO()
    with redirect_stdout(out):
        report.batch_report(owner,batch,15)
    starts = [e for e in map(json.loads,out.getvalue().splitlines()) if e.get('phase')=='start']
    assert [(e['codec'],e['retry']) for e in starts]==[('HEIC',False),('HEIC',True)]
    assert out.getvalue().count('RawDecodeError')==4
    assert 'HeicMetadataError' not in out.getvalue() and owner not in out.getvalue() and 'private' not in out.getvalue()
with patch.object(report,'db',return_value=''), patch.object(subprocess,'run') as journal_reader:
    try:
        report.batch_report(other,batch,15)
        raise AssertionError('expected missing owner/batch to stop')
    except SystemExit:
        journal_reader.assert_not_called()

# Local ARW compatibility is a second decoder attempt under the same claim,
# never a different format or a generic retry of failed subprocesses.
def decoder_case(source, failure, expected, *, installed=True, sandboxed=True, fail_again=False):
    with TemporaryDirectory() as temp:
        root = Path(temp)
        cli = root/'compat/usr/bin/darktable-cli'
        if installed:
            cli.parent.mkdir(parents=True)
            cli.touch()
        output = root/'export.png'
        box = ['bwrap','--unshare-all'] if sandboxed else []
        options = ['--icc-type','sRGB','--core','--conf','plugins/imageio/format/png/bpp=16','--disable-opencl']
        calls = []

        stops = []
        def command(args, **kwargs):
            if args[0]=='systemctl':
                assert kwargs['capture_output'] and args[1:3]==['--user','stop']
                stops.append(args[-1])
                return subprocess.CompletedProcess(args,0)
            calls.append(args)
            assert kwargs['cwd']==root and kwargs['capture_output'] and kwargs['check']
            if len(calls)==1:
                assert args==box+['darktable-cli',source,'edit.xmp',output.name,*options]
                if failure:
                    output.write_bytes(b'partial')
                    raise subprocess.CalledProcessError(1,args,output=failure+b' private')
            else:
                assert len(calls)==2 and not output.exists()
                assert args[0]=='systemd-run' and '--property=MemoryMax=2650M' in args
                assert args[args.index('--')+1:args.index('--ro-bind')]==box
                assert args[args.index('--ro-bind')+1:args.index('--ro-bind')+3]==[str(root/'compat'),'/opt/dt']
                assert args[args.index('/opt/dt/usr/bin/darktable-cli')+1:]==calls[0][len(box)+1:]+['--conf','resourcelevel=small']
                assert '--property=RuntimeMaxSec=180s' in args and '--property=TimeoutStopSec=2s' in args
                if fail_again=='timeout':
                    raise subprocess.TimeoutExpired(args,180)
                if fail_again:
                    raise subprocess.CalledProcessError(1,args,stderr=failure+b' private')
            return subprocess.CompletedProcess(args,0)

        with patch.object(heic,'COMPAT',root/'compat'),patch.object(subprocess,'run',command):
            try:
                heic.darktable(root,source,output.name,box,options)
                assert expected is None
            except ValueError as error:
                assert type(error) is expected and 'private' not in str(error)
        if fail_again:
            assert len(stops)==1 and '--unit='+stops[0] in calls[-1] and stops[0].endswith('.scope')
        else:
            assert not stops
        return len(calls)


unsupported = b'[rawspeed] Unsupported camera model for'
assert decoder_case('input.arw',unsupported,None)==2
assert decoder_case('input.arw',b'[rawspeed] unsupported compression 32766',None)==2
assert decoder_case('input.arw',unsupported,heic.UnsupportedCameraError,fail_again=True)==2
assert decoder_case('input.arw',unsupported,heic.DarktableError,fail_again='timeout')==2
assert decoder_case('input.arw',unsupported,heic.UnsupportedCameraError,installed=False)==1
assert decoder_case('input.arw',unsupported,heic.UnsupportedCameraError,sandboxed=False)==1
assert decoder_case('input.arw',b'[rawspeed] corrupt',heic.RawDecodeError)==1
assert decoder_case('input.arw',b'generic error',heic.DarktableError)==1
assert decoder_case('input.dng',unsupported,heic.UnsupportedCameraError)==1
for supported in ['input.arw','input.dng','phone.heic','phone.jpg']:
    assert decoder_case(supported,None,None)==1


# Simulate two slow predecessors consuming more than a whole lease, without
# sleeping or claiming a real row. Exercise the production worker's guarded SQL.
def queued(cancel=None):
    job = dict(stage='developing', ticket='fixture', prefix='job/', raw='job/test.arw',
               result='job/result.heic', direction={}, batch_edit=True, review='job/review.jpg')
    now, expiry = 0, 1800
    writes, uploads = [], []

    class Slot:
        locked = False
        def acquire(self, timeout):
            nonlocal now
            assert timeout == 300
            if now < 2100:
                now += timeout
                return False
            self.locked = True
            return True

        def release(self):
            assert self.locked
            self.locked = False

    slot = Slot()
    def db(sql):
        nonlocal expiry
        if sql.startswith('select'):
            return '["job/review.jpg"]'
        assert "where ticket='fixture' and until_at>now()" in sql
        if now >= expiry or (cancel=='waiting' and now==600) or (cancel=='acquired' and slot.locked):
            return ''
        if "interval '30 minutes'" in sql:
            expiry = now + 1800
        writes.append(sql)
        return '1'

    def export(folder, source, target, sandbox, *, progress):
        nonlocal now
        assert slot.locked and cancel not in ('waiting','acquired')
        now += 1801 if cancel=='expired' else 360
        progress('Encoding HEIC')
        target.write_bytes(b'fixture')

    def storage(job, path, method='GET', data=None):
        if method=='POST':
            uploads.append(path)
        return b'fixture'

    with TemporaryDirectory() as folder, patch('develop.render_slot',slot), \
            patch('develop.render_heic',export), patch.object(worker,'db',db), patch.object(worker,'storage',storage):
        result = worker.process(job,Path(folder))
    assert not slot.locked
    if cancel:
        assert result=='cancelled' and not uploads and not any('ticket=null' in q for q in writes)
    else:
        assert result is None and uploads==[job['result']]
        assert sum("Waiting for renderer" in q for q in writes)==7
        assert 'rendered=true' in writes[-1] and 'ticket=null' in writes[-1]


for cancellation in (None,'waiting','acquired','expired'):
    queued(cancellation)
