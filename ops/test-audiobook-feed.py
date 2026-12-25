"""Offline checks for paid request boundaries and retries."""
import json
from pathlib import Path
import os
import runpy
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
    with patch('urllib.request.urlopen') as call:
        def run(end=7400):
            return render('sample',0,7200,end,'fixture')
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

prepare = runpy.run_path(str(Path(feed['ROOT'])/'ops'/'prepare-audiobook.py'))['requests']
outline = [dict(title='Preface', text='First. Second. Third.'), dict(title='Part One', text='Part One.'),
           dict(title='Tides', text='Low tide. High tide.')]
for limit in (10, 100):
    parts = list(prepare(outline, limit))
    for section in outline:
        assert ' '.join(p['text'] for p in parts if p['title']==section['title']) == section['text']
    assert all(len(p['text'])<=limit for p in parts)
