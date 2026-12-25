"""Turn an ordered, source-verified outline into private renderer input.

Run python3 ops/prepare-audiobook.py outline.json NAME.json before either voice.
Provide one {title,text} per real heading in reading order, including spoken
Part headings. Preserve the actual source titles. Text includes any heading to
read aloud. Never re-split an existing narration or commit these private files.
"""
import json
import os
from pathlib import Path
import re
import sys


def requests(outline, limit=3600):
    for section in outline:
        title, text = section['title'].strip(), section['text'].strip()
        if not title or not text:
            raise ValueError('Each section needs a source title and narration text')
        while len(text) > limit:
            # Prefer a sentence boundary. Only break between words for long sentences.
            cut = max((m.start() for m in re.finditer(r'(?<=[.!?])\s+', text[:limit+1])), default=0)
            if not cut:
                cut = max((m.start() for m in re.finditer(r'\s+', text[:limit+1])), default=0)
            if not cut:
                raise ValueError('No safe narration break')
            yield dict(title=title, text=text[:cut])
            text = text[cut:].lstrip()
        yield dict(title=title, text=text)


if __name__ == '__main__':
    os.umask(0o077)
    source, destination = map(Path, sys.argv[1:])
    rows = list(requests(json.loads(source.read_text())))
    if not rows:
        raise ValueError('Empty outline')
    with destination.open('x') as output:
        json.dump(rows, output, ensure_ascii=False)
