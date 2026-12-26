"""Offline checks for paid request boundaries and retries."""
import json
from pathlib import Path
import os
import runpy
from email.message import Message
from tempfile import TemporaryDirectory
from unittest.mock import patch
from io import BytesIO

feed = runpy.run_path(str(Path(__file__).with_name('audiobook-feed.py')))
render = feed['render']
with TemporaryDirectory() as tmp:
    os.chdir(tmp)
    Path('matilda/sample').mkdir(parents=True)
    Path('sample.json').write_text(json.dumps([dict(text='x'*1000,title='Example')]))
    Path('matilda/sample.manifest').write_text(json.dumps(dict(next_index=0,parts=[])))
    marker = Path('matilda/sample/0000.request')
    with patch('urllib.request.urlopen') as call, patch.dict(render.__globals__,db=lambda sql: 'default'):
        def run(end=7400):
            return render('sample','audio-sample',0,7200,end,'fixture')
        marker.write_text('ambiguous')
        assert run() == 'paused'
        call.assert_not_called()
        marker.unlink()
        call.return_value = BytesIO(b'{"data":{"total_credits":1,"total_usage":1}}')
        assert run() == 'credits'
        assert not marker.exists()
        call.return_value = BytesIO(b'{"data":{"total_credits":10,"total_usage":1}}')
        assert run(7210) == 'ready'
        assert not marker.exists()
        assert all(c.args[0].full_url.endswith('/credits') for c in call.call_args_list)
        call.side_effect = [BytesIO(b'{"data":{"total_credits":10,"total_usage":1}}'),TimeoutError()]
        try:
            run()
        except TimeoutError:
            pass
        assert marker.exists()
        assert run() == 'paused'
        assert sum(c.args[0].full_url.endswith('/speech') for c in call.call_args_list)==1
print('No duplicate spend after an ambiguous reply, exhausted credit or full buffer.')

def reply(data):
    return BytesIO(json.dumps(dict(data=data)).encode())


with TemporaryDirectory() as tmp:
    os.chdir(tmp)
    Path('matilda/sample').mkdir(parents=True)
    full, turbo = feed['FULL'],feed['TURBO']
    models = [turbo, full, full, turbo, full, turbo, 'default']
    manifest = Path('matilda/sample.manifest')
    manifest.write_text(json.dumps(dict(next_index=0,parts=[])))
    Path('sample.json').write_text(json.dumps([dict(text='x'*1000,title='Shared title')]*len(models)))
    requested = []
    price = 0.00009
    mismatch = True
    def router(req,timeout):
        if isinstance(req,str):
            assert req.endswith('/endpoints')
            return reply(dict(endpoints=[dict(pricing=dict(prompt=price,completion=0))]))
        if req.full_url.endswith('/credits'):
            return reply(dict(total_credits=10,total_usage=0))
        if req.full_url.endswith('/audio/speech'):
            payload = json.loads(req.data)
            assert payload['voice']=='matilda' and payload['response_format']=='mp3'
            requested.append(payload['model'])
            mp3 = BytesIO(b'synthetic')
            mp3.headers = Message()
            mp3.headers['Content-Type'] = 'audio/mpeg'
            mp3.headers['x-generation-id'] = 'test'
            return mp3
        assert req.full_url.endswith('/generation?id=test')
        return reply(dict(model=full if mismatch else requested[-1]+'-20260930'))

    def run(idx):
        def db(sql):
            assert f"reserve_narration('audio-sample',{idx}," in sql
            return models[idx]
        with patch.dict(render.__globals__,db=db):
            return render('sample','audio-sample',idx,7200+60*idx,9000,'fixture')
    with patch('urllib.request.urlopen',side_effect=router), \
            patch('subprocess.check_output',return_value=b'\x00\x04'*480000):
        assert run(0)=='paused' and not requested  # Increased rate.
        price = 0.00004
        assert run(0)=='paused' and requested==[turbo]  # Wrong receipt.
        assert json.loads(manifest.read_text())['parts']==[]
        mismatch = False
        for idx in range(len(models)):
            assert run(idx)=='queued'
        assert requested == models[:-1]+[turbo]  # Receipt retry reused the MP3.
        parts = json.loads(manifest.read_text())['parts']
        assert [p['model'] for p in parts] == requested
        assert [p['start'] for p in parts] == [7200+60*i for i in range(len(parts))]
print('Full and Turbo verified before publishing. Default Turbo resumes after six sections.')

with TemporaryDirectory() as tmp:
    os.chdir(tmp)
    Path('matilda/sample').mkdir(parents=True)
    Path('matilda/sample.manifest').write_text(json.dumps(dict(next_index=1,parts=[dict(seconds=7200)])))
    source = Path('sample.json')
    source.write_text(json.dumps([dict(text='Example')]*7))
    def offer(eligible):
        statements = []
        def db(sql):
            statements.append(sql)
            return '{"heard":0,"count":1}'
        with patch.dict(render.__globals__,db=db), patch('urllib.request.urlopen') as call:
            feed['ingest']('sample','audio-sample')
            call.assert_not_called()
        assert ('else 1 end' if eligible else 'else null end') in statements[-1]
    offer(True)
    marker = Path('matilda/sample/0001.request')
    marker.write_text('in-flight')
    offer(False)
    marker.unlink()
    source.write_text(json.dumps([dict(text='x'*4001)]*7))
    offer(False)
    source.write_text(json.dumps([dict(text='Example')]*6))
    offer(False)

prepare = runpy.run_path(str(Path(feed['ROOT'])/'ops'/'prepare-audiobook.py'))['requests']
outline = [dict(title='Preface', text='First. Second. Third.'), dict(title='Part One', text='Part One.'),
           dict(title='Tides', text='Low tide. High tide.')]
for limit in (10, 100):
    parts = list(prepare(outline, limit))
    for section in outline:
        assert ' '.join(p['text'] for p in parts if p['title']==section['title']) == section['text']
    assert all(len(p['text'])<=limit for p in parts)
