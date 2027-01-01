"""Private VPS trial. Explicitly enabled catalogs only, no selection side effects."""
import argparse
import json
import os
import re
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import subprocess
from uuid import UUID

from curate import account
from develop import sandbox
from worker import configure_database, db


def ask(owner, batch, catalog, subject, targets, *, crops=False):
    # The operator supplies coordinates, never an object path or preview digest.
    owner, batch, catalog = map(UUID, map(str, (owner, batch, catalog)))
    if subject not in ('eye','face','texture','overview') or not isinstance(targets,list):
        raise ValueError('Invalid request')
    for target in targets:
        keys = {'frame'} if subject == 'overview' else {'frame','x','y'}
        if not isinstance(target,dict) or set(target) != keys or not all(type(v) is int for v in target.values()):
            raise ValueError('Expected integer frame and, for detail only, normalized x and y')
    data = json.dumps(targets).encode().hex()
    include = 'true' if crops else 'false'
    return json.loads(db(f"""select photos.ask_evidence('{owner}','{batch}','{catalog}','{subject}',
                       convert_from(decode('{data}','hex'),'utf8')::jsonb,{include})"""))['request']


def read(owner, batch, catalog, request):
    owner, batch, catalog, request = map(UUID, map(str,(owner,batch,catalog,request)))
    result = db(f"""select coalesce(answer::text,'pending') from photos.current_evidence('{owner}','{batch}')
                    where catalog='{catalog}' and page->>'request'='{request}'""")
    if not result:
        raise ValueError('Inactive request')
    return None if result == 'pending' else json.loads(result)


def checked_jpeg(data):
    # Accept only one baseline scan with the phone's dimensions. No trailing
    # data, second image, APP metadata or comments. Decode separately below.
    if (not 32 <= len(data) <= 65536 or not data.startswith(b'\xff\xd8')
            or not data.endswith(b'\xff\xd9')):
        raise ValueError('Invalid crop')
    offset, frame = 2, False
    while offset+4 <= len(data) and data[offset]==255:
        kind = data[offset+1]
        end = offset+2+int.from_bytes(data[offset+2:offset+4],'big')
        if not offset+4 <= end <= len(data):
            break
        if kind==0xc0:
            if frame or end != offset+19 or data[offset+4:offset+10]!=bytes([8,0,192,0,192,3]):
                break
            frame = True
        elif kind==0xda and frame:
            scan = data[end:-2]
            if scan and not re.search(b'\xff(?![\x00\xd0-\xd7])',scan):
                return
            break
        elif kind not in (0xc4,0xdb,0xdd):
            break
        offset = end
    raise ValueError('Unsupported crop')


def image(item):
    # The phone response is untrusted. Decode and strip in the existing sandbox.
    from base64 import b64decode
    data = b64decode(item['jpeg'],validate=True)
    checked_jpeg(data)
    with TemporaryDirectory() as temp:
        command = sandbox(Path(temp)) + ['convert','-regard-warnings','-limit','memory','32MiB','-limit','disk','32MiB',
                                         '-limit','width','192','-limit','height','192','jpeg:-[0]',
                                         '-strip','-format','%wx%h','-write','info:/work/crop.size',
                                         '-quality','95','jpeg:-']
        result = subprocess.run(command,input=data,check=True,capture_output=True,timeout=10)
        if (Path(temp)/'crop.size').read_bytes()!=b'192x192' or not 32 <= len(result.stdout) <= 65536:
            raise ValueError('Unexpected decoded size')
        return result.stdout


def summary(items):
    # Report cost for the entire requested set. No automatic ranking or cap.
    result = dict(state='pending' if items is None else 'available' if items else 'unknown', items=items)
    if items:
        for item in items:
            item['hasCrop'] = item.pop('jpeg',None) is not None
        rates = {i.get('confirmedBps') for i in items}
        rate = rates.pop() if len(rates) == 1 else None
        total = sum(i['bytes'] for i in items)
        result.update(originalBytes=total, secondsAtConfirmedRate=round(total/rate,2) if rate else None)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--owner',required=True)
    parser.add_argument('--batch',type=UUID,required=True)
    parser.add_argument('--catalog',type=UUID,required=True)
    choose = parser.add_mutually_exclusive_group(required=True)
    choose.add_argument('--ask',choices=['overview','eye','face','texture'])
    choose.add_argument('--read',type=UUID)
    parser.add_argument('--frame',type=int)
    parser.add_argument('--crops',action='store_true')
    args = parser.parse_args()
    if args.crops and args.ask not in ('eye','face','texture'):
        parser.error('Request matched points before asking for crops')
    configure_database()
    try:
        owner = account(args.owner)
        if args.ask:
            if args.frame is not None or sys.stdin.isatty():
                parser.error('Pass a frame list as JSON on stdin')
            print(ask(owner,args.batch,args.catalog,args.ask,json.load(sys.stdin),crops=args.crops))
            return
        items = read(owner,args.batch,args.catalog,args.read)
        if args.frame is None:
            print(json.dumps(summary(items)))
        elif items and not sys.stdout.isatty():
            match, = [item for item in items if item['frame']==args.frame]
            sys.stdout.buffer.write(image(match))
        else:
            parser.error('Require a ready crop and redirect output to a private file')
    except (ValueError,KeyError,OSError,subprocess.SubprocessError):
        parser.error('Check the current catalog, request, frame and private trial availability')


if __name__ == '__main__':
    os.umask(0o077)
    main()
