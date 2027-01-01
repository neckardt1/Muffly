"""Exercise the real worker error boundary with synthetic input and no live services."""
from contextlib import redirect_stdout, redirect_stderr
import io
import json
import struct
import subprocess
from unittest.mock import patch
from uuid import uuid4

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
