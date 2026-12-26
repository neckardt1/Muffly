"""Private operator inbox. Scope every lookup to one verified account and one import."""
import argparse
import json
import os
import re
import sys
import time
from uuid import UUID

from editorial import WEEK, directory
from worker import configure_database, db


def account(address):
    if not re.fullmatch(r'[A-Za-z0-9_.+-]+@[A-Za-z0-9.-]+',address):
        raise SystemExit('Use the confirmed account email.')
    rows = db(f"""select id from auth.users where lower(email)=lower('{address}')
        and email_confirmed_at is not null and not is_anonymous and deleted_at is null""").splitlines()
    if len(rows)!=1:
        raise SystemExit('Account unavailable.')
    return str(UUID(rows[0]))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--owner',required=True)
    parser.add_argument('--batch',type=UUID)
    option = parser.add_mutually_exclusive_group()
    option.add_argument('--sheet',choices=['previews','edits'])
    option.add_argument('--highlight',type=int,nargs='*',metavar='FRAME')
    parser.add_argument('--page',type=int,default=1)
    args = parser.parse_args()
    configure_database()
    owner = account(args.owner)
    if not args.batch:
        if args.sheet or args.highlight is not None:
            parser.error('Choose a batch first.')
        print(db(f"""select json_build_object('batch',id,'ready',ready_at,'delivery',coalesce(delivery,'inbox'))
          from photos.batches where owner_id='{owner}' and phase='ready' order by ready_at desc limit 30""") or '[]')
        return
    key = f"owner_id='{owner}' and id='{args.batch}' and phase='ready'"
    sets = db(f"select json_build_array(preview_set,edit_set) from photos.batches where {key}")
    if not sets:
        raise SystemExit('Batch unavailable.')
    folder = directory(owner,str(args.batch))
    pages = {kind:[p for p in sorted(folder.glob(f'{UUID(token)}-sheet-*.jpg'))
                  if p.stat().st_mtime>time.time()-WEEK] if token else []
             for kind,token in zip(['previews','edits'],json.loads(sets))}
    if args.sheet:
        images = pages[args.sheet]
        if args.page<1 or args.page>len(images) or sys.stdout.isatty():
            raise SystemExit('Choose an available page and redirect to a private file.')
        sys.stdout.buffer.write(images[args.page-1].read_bytes())
        return
    if args.highlight is not None:
        selected = set(args.highlight)
        where = f"owner_id='{owner}' and batch_id='{args.batch}' and stage in ('ready','saved') and verdict->>'decision'='review'"
        if selected:
            ids = ','.join(map(str,sorted(selected)))
            sql = f"""with requested as (select array_agg(id) ids from photos.jobs where {where}
                  and frame in ({ids}) having count(*)={len(selected)})
              update photos.batches set focus=requested.ids from requested where {key} returning 1"""
        else:
            sql = f"update photos.batches set focus=null where {key} returning 1"
        if db(sql)!='1':
            raise SystemExit('Only review alternatives from this batch can be highlighted.')
    print(json.dumps({kind:len(files) for kind,files in pages.items()}))
    print(db(f"""select json_build_object('frame',j.frame,'decision',coalesce(j.verdict->>'decision',j.stage),
      'score',(j.verdict->>'score_tenths')::numeric/10,'highlighted',coalesce(j.id=any(b.focus),false))
      from photos.jobs j join photos.batches b on b.owner_id=j.owner_id and b.id=j.batch_id
      where j.owner_id='{owner}' and j.batch_id='{args.batch}' and j.frame is not null order by j.frame""") or '[]')


if __name__ == '__main__':
    os.umask(0o077)
    main()
