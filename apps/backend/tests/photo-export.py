"""Exercise the real worker error boundary with synthetic input and no live services."""
from contextlib import redirect_stdout, redirect_stderr
import io
import json
import struct
import subprocess
from unittest.mock import patch

import report
import worker


def check(expected, fail='', stdout=b'', stderr=b''):
    secret = b'private-fixture'
    job = dict(stage='developing', ticket='private-ticket', prefix='private-path/',
               raw='private-path/private-file.arw', result='private-path/result.heic',
               batch_edit=True, direction=dict(ev=0.2))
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


check('RawDecodeError', 'darktable-cli', stdout=b'[rawspeed] (input) I/O error: ')
check('UnsupportedCameraError', 'darktable-cli', stderr=b'[rawspeed] Unsupported camera model for ')
check('RawDecodeError', 'darktable-cli', stdout=b'[rawspeed] input corrupt: no decoder ')
check('RawDecodeError', 'darktable-cli', stderr=b'[libraw_open] detected unsupported image ')
check('DarktableError', 'darktable-cli', stdout=b'[rawspeed] warning ', stderr=b'unspecified failure ')
check('PngExportError', 'darktable-cli', stderr=b'libpng error: ')
check('PngExportError', 'png')
check('HeicEncodeError', 'heif-enc', stderr=b'[rawspeed] Unsupported camera model for ')
check('HeicMetadataError', '-overwrite_original')
check('HeicValidationError', '-j')
check('HeicValidationError', stdout=b'invalid private-json')
check('HeicProfileError', stdout=b'[{"ProfileDescription":"private-profile"}]')
check('HeicValidationError', stdout=b'[{"ProfileDescription":"sRGB","MajorBrand":"invalid"}]')
