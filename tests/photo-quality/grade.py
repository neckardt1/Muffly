"""Score the independently shuffled arms only after all answers are recorded."""
from pathlib import Path
import sys

folder = Path(sys.argv[1])
answers = Path(sys.argv[2]).read_text().splitlines() if len(sys.argv) > 2 else []
seed, *rows = (folder/'key.txt').read_text().splitlines()
print(seed)
assert len(rows) == 54 and len(answers) in (0, 3)
for arm, line in zip(['thumb', 'scores', 'crops'], answers):
    name, *votes = line.split()
    assert name == arm and len(votes) == 18
    top, broad, soft, detail = 0, 0, 0, {}
    for row in rows:
        mode, index, kind, design, target = row.split()
        if mode != arm:
            continue
        vote = votes[int(index)-1]
        assert len(vote) == 2 and len(set(vote)) == 2 and set(vote) <= set('123')
        top += vote[0] == target
        broad += target in vote
        soft += kind in ('intentional', 'portrait') and target not in vote
        detail[kind] = detail.get(kind, 0) + (vote[0] == target)
    print(arm, 'first', top, 'top two', broad, 'soft omitted', soft, 'first by condition', detail)

# Diagnostic only. An evidence-only policy must abstain on incomplete rows.
scores = (folder/'scores.txt').read_text().splitlines()
eligible = hits = soft = omitted = 0
for row in rows:
    arm, index, kind, design, target = row.split()
    if arm != 'scores':
        continue
    raw = [v.split('/')[-1] for v in scores[int(index)-1].split()[-3:]]
    if '-' in raw:
        continue
    values = list(map(int, raw))
    value = values[int(target)-1]
    if kind in ('portrait', 'intentional'):
        soft += 1
        omitted += sum(x > value for x in values) >= 2
    else:
        eligible += 1
        hits += value == max(values) and values.count(value) == 1
print('Focus alone, unique best for technical briefs', hits, '/', eligible,
      'soft omitted by top two', omitted, '/', soft)
