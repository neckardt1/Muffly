"""Private operator inbox. Scope every lookup to one verified account and one import."""
import argparse
import json
import os
import re
import subprocess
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


def apply(owner, batch, catalog, action, picks):
    # Only local operator input. Never interpolate free-form editorial text into SQL.
    data = json.dumps(picks, allow_nan=False).encode().hex()
    if action not in ('select','reedit','final'):
        raise ValueError('Unsupported action')
    db(f"""select photos.direct('{UUID(owner)}','{batch}','{catalog}','{action}',
        convert_from(decode('{data}','hex'),'utf8')::jsonb)""")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--owner',required=True)
    parser.add_argument('--batch',type=UUID)
    option = parser.add_mutually_exclusive_group()
    option.add_argument('--sheet',choices=['previews','edits'])
    option.add_argument('--highlight',type=int,nargs='*',metavar='FRAME')
    option.add_argument('--apply',choices=['select','reedit','final'],help='Read frame list as JSON from stdin')
    parser.add_argument('--catalog',type=UUID,help='Required with --apply. Use the current catalog ID.')
    page = parser.add_mutually_exclusive_group()
    page.add_argument('--page',type=int,default=1)
    page.add_argument('--frame',type=int)
    args = parser.parse_args()
    configure_database()
    owner = account(args.owner)
    if not args.batch:
        if args.sheet or args.highlight is not None or args.apply:
            parser.error('Choose a batch first.')
        print(db(f"""select json_build_object('batch',id,'stage',coalesce(waiting,phase),
            'since',coalesce(waiting_since,ready_at,created))
          from photos.batches where owner_id='{owner}' and (directed or phase='ready')
          order by waiting is not null desc, coalesce(waiting_since,ready_at,created) desc limit 30""") or '[]')
        return
    key = f"owner_id='{owner}' and id='{args.batch}'"
    if args.apply:
        if not args.catalog or sys.stdin.isatty():
            parser.error('Pass the inspected --catalog ID and a JSON list on stdin.')
        try:
            apply(owner,args.batch,args.catalog,args.apply,json.load(sys.stdin))
        except (ValueError,subprocess.CalledProcessError):
            parser.error('Check the current account, catalog, frame numbers and decision format.')
    record = db(f"""select json_build_object('phase',phase,'waiting',waiting,'previews',preview_set,
        'edits',edit_set,'directed',directed,'focus_note',focus_note,'auto_save_tenths',case when directed then auto_save_tenths end)
        from photos.batches where {key}""")
    if not record:
        raise SystemExit('Batch unavailable.')
    state = json.loads(record)
    folder = directory(owner,str(args.batch))

    def current(path):
        return path.is_file() and ((state['directed'] and state['phase']!='ready') or
                                   path.stat().st_mtime>time.time()-WEEK)

    pages = {kind:[p for p in sorted(folder.glob(f'{UUID(state[kind])}-sheet-*.jpg')) if current(p)]
                   if state[kind] else [] for kind in ('previews','edits')}
    if args.sheet:
        images = pages[args.sheet]
        if args.frame is not None and images:
            path = folder/f'{UUID(state[args.sheet])}-{args.frame}.jpg'
        else:
            path = images[args.page-1] if 1<=args.page<=len(images) else None
        if not path or not current(path) or sys.stdout.isatty():
            raise SystemExit('Choose an available page or frame and redirect to a private file.')
        sys.stdout.buffer.write(path.read_bytes())
        return
    if args.highlight is not None:
        selected = set(args.highlight)
        where = f"""owner_id='{owner}' and batch_id='{args.batch}' and stage in ('ready','saved')
            and verdict->>'decision'='review' and choice is null"""
        if selected:
            ids = ','.join(map(str,sorted(selected)))
            sql = f"""with requested as (select array_agg(id) ids from photos.jobs where {where}
                  and frame in ({ids}) having count(*)={len(selected)})
              update photos.batches set focus=requested.ids from requested where {key} and phase='ready' returning 1"""
        else:
            sql = f"update photos.batches set focus=null where {key} and phase='ready' returning 1"
        if db(sql)!='1':
            raise SystemExit('Only review alternatives from this batch can be highlighted.')
    print(json.dumps(dict(stage=state['waiting'] or state['phase'],
        auto_save_tenths=state['auto_save_tenths'], focus_note=state['focus_note'],
        catalog=state[state['phase']] if state['waiting'] else None,
        pages={kind:len(files) for kind,files in pages.items()})))
    if state['phase']=='previews':
        print(db(f"""select json_build_object('first', 1+sum(cardinality(formats)) over(order by part)
          -cardinality(formats),'count',cardinality(formats),'formats',formats,'stage',stage) from photos.jobs
          where owner_id='{owner}' and batch_id='{args.batch}' and part is not null order by part""") or '[]')
    else:
        print(db(f"""select json_build_object('frame',j.frame,'job',j.id,'stage',j.stage,
          'format',j.formats[1],'original_copy',photos.original_copy(j),
          'direction',j.direction,'edition',j.edition,'decision',j.verdict->>'decision',
          'score',(j.verdict->>'score_tenths')::numeric/10,'highlighted',coalesce(j.id=any(b.focus),false),
          'available_on_phone',j.available_at,'choice',j.choice,'receipt',j.receipt,'confirmed',j.confirmed_at)
          from photos.jobs j join photos.batches b on b.owner_id=j.owner_id and b.id=j.batch_id
          where j.owner_id='{owner}' and j.batch_id='{args.batch}' and j.frame is not null order by j.frame""") or '[]')


if __name__ == '__main__':
    os.umask(0o077)
    main()
